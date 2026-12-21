--!nonstrict
-- VgaView.lua -- Roblox EditableImage presenter for a Vga device.
--
-- The core VgaSink finds the changed rectangles and converts them to RGBA. This
-- adapter creates/recreates an EditableImage when the guest changes video mode
-- and uploads each rectangle, packed out of the retained full frame so that a
-- one-pixel change does not re-upload the entire screen.
--
-- API: VgaView.new(vga, parent, options), view:Poll(force?), view:Destroy().
-- Call Poll once per displayed frame; it does nothing when nothing changed, and
-- force repaints the whole screen. If EditableImage/Content is
-- unavailable the view keeps a diagnostic TextLabel and retries creation
-- occasionally instead of erroring every frame.

const AssetService = game:GetService("AssetService")

const VgaSink = require(script.Parent.Parent.Rvpc.VgaSink)

const VgaView = {}
VgaView.__index = VgaView

const RETRY_SECONDS = 5
const MAX_IMAGE = 1024 -- largest EditableImage side Roblox accepts
const BLINK_TICKS_PER_SECOND = 30 -- the unit of Vga.tickBlink

-- A VGA monitor shows every standard mode on the same 4:3 tube: 640x400
-- text, the 320x400 Windows boot logo and 320x200 mode 13h all stretch to
-- 4:3, so the pixel ratio alone would draw them too tall or too flat. Only an
-- unusual wide SVGA mode keeps its own ratio.
local function displayAspect(width: number, height: number): number
	const ratio = width / height
	if ratio <= 2 then
		return 4 / 3
	end
	return ratio
end

export type Options = {
	width: number?,
	height: number?,
	size: UDim2?,
	background: Color3?,
	aspect: boolean?,
	-- snap the frame to an integer multiple of the guest resolution, centered;
	-- non-integer fills blur every glyph, integer scaling keeps them crisp
	integerScale: boolean?,
	-- vertical center position (0..1 scale) for the snapped frame
	integerScaleY: number?,
}

export type VgaView = {
	Frame: Frame,
	Image: ImageLabel,
	Status: TextLabel,
	Sink: any,
	EditableImage: any?,
	Poll: (self: VgaView, force: boolean?) -> (),
	Destroy: (self: VgaView) -> (),
}

-- CreateEditableImage is the blank-image constructor. CreateEditableImageAsync
-- is for loading an existing Content and does not accept Size, so it is not a
-- fallback here.
local function createEditableImage(width: number, height: number): any?
	local ok, method = pcall(function()
		return AssetService.CreateEditableImage
	end)
	if not ok or type(method) ~= "function" then
		return nil
	end
	local okCreate, image = pcall(method, AssetService, {
		Size = Vector2.new(width, height),
	})
	if okCreate then
		return image
	end
	return nil
end

function VgaView.new(vga: any, parent: Instance, options: Options?): VgaView
	const cfg = options or {}
	const self = setmetatable({}, VgaView) :: any

	-- The EditableImage must match the VGA's current geometry, which is 640x400
	-- in text mode. width/height options only size the on-screen frame hint.
	const initialWidth = vga:width()
	const initialHeight = vga:height()

	const frame = Instance.new("Frame")
	frame.Name = "VgaView"
	frame.BackgroundColor3 = cfg.background or Color3.new(0, 0, 0)
	frame.BorderSizePixel = 0
	frame.ClipsDescendants = true
	frame.Size = cfg.size
		or UDim2.fromOffset(cfg.width or initialWidth, cfg.height or initialHeight)
	frame.Parent = parent

	const imageLabel = Instance.new("ImageLabel")
	imageLabel.Name = "Screen"
	imageLabel.BackgroundTransparency = 1
	imageLabel.BorderSizePixel = 0
	imageLabel.Size = UDim2.fromScale(1, 1)
	imageLabel.ScaleType = Enum.ScaleType.Stretch
	imageLabel.ResampleMode = Enum.ResamplerMode.Pixelated
	imageLabel.Parent = frame

	local aspect = nil
	if cfg.aspect ~= false then
		aspect = Instance.new("UIAspectRatioConstraint")
		aspect.AspectRatio = displayAspect(initialWidth, initialHeight)
		aspect.AspectType = Enum.AspectType.FitWithinMaxSize
		aspect.Parent = frame
	end

	const status = Instance.new("TextLabel")
	status.Name = "Fallback"
	status.BackgroundTransparency = 1
	status.Size = UDim2.fromScale(1, 1)
	status.Font = Enum.Font.Code
	status.TextSize = 16
	status.TextColor3 = Color3.fromRGB(220, 220, 220)
	status.TextWrapped = true
	status.Text = ""
	status.Visible = false
	status.ZIndex = 2
	status.Parent = frame

	self.Frame = frame
	self.Image = imageLabel
	self.Status = status
	self.EditableImage = nil
	self.Sink = nil
	self.RetryAt = 0
	self._blinkAt = os.clock()
	self._width = initialWidth
	self._height = initialHeight
	self._destroyed = false

	-- snap the frame to an integer multiple of the guest resolution, centered:
	-- a fractional fill makes the pixelated resampler draw glyphs with uneven
	-- pixel sizes, which reads as blur on text
	local function applyIntegerScale()
		if not cfg.integerScale then
			return
		end
		if not parent:IsA("GuiObject") then
			return
		end
		local abs = parent.AbsoluteSize
		if abs.X < 1 or abs.Y < 1 then
			return
		end
		-- Whole-number scale across; the height follows the monitor's aspect, so
		-- 640x480 stays integer while 640x400 text and the 320x400 boot logo
		-- are stretched to 4:3 instead of drawn squashed or too tall.
		const aspectRatio = displayAspect(self._width, self._height)
		-- A parent smaller than the guest screen shrinks it instead of cropping.
		const fit = math.min(abs.X / self._width, abs.Y * aspectRatio / self._width)
		const scale = if fit >= 1 then math.floor(fit) else fit
		const displayWidth = math.floor(self._width * scale)
		const displayHeight = math.floor(displayWidth / aspectRatio + 0.5)
		const centerY = math.max(
			displayHeight / 2,
			math.min(abs.Y * (cfg.integerScaleY or 0.5), abs.Y - displayHeight / 2)
		)
		local holder = frame:FindFirstChild("UIAspectRatioConstraint")
		if holder then
			holder:Destroy()
		end
		frame.AnchorPoint = Vector2.new(0.5, 0.5)
		frame.Position = UDim2.new(0.5, 0, 0, centerY)
		frame.Size = UDim2.fromOffset(displayWidth, displayHeight)
	end
	local resizeConnection: RBXScriptConnection? = nil
	if cfg.integerScale and parent:IsA("GuiObject") then
		resizeConnection =
			parent:GetPropertyChangedSignal("AbsoluteSize"):Connect(applyIntegerScale)
	end

	-- Releases the current images and any extra tile labels.
	local tiles: { any } = {}
	local function releaseTiles()
		for _, tile in tiles do
			if tile.image.Destroy then
				tile.image:Destroy()
			end
			if tile.label ~= imageLabel then
				tile.label:Destroy()
			end
		end
		tiles = {}
	end

	local function attach(width: number, height: number)
		if self._destroyed then
			return
		end
		releaseTiles()
		-- An EditableImage is at most MAX_IMAGE pixels on a side, so a larger
		-- mode (1280x1024) is shown as a grid of images, each in its own label.
		const columns = math.ceil(width / MAX_IMAGE)
		const rows = math.ceil(height / MAX_IMAGE)
		const tileWidth = math.ceil(width / columns)
		const tileHeight = math.ceil(height / rows)
		local failure = nil
		for row = 0, rows - 1 do
			for column = 0, columns - 1 do
				const x = column * tileWidth
				const y = row * tileHeight
				const w = math.min(tileWidth, width - x)
				const h = math.min(tileHeight, height - y)
				const image = createEditableImage(w, h)
				if not image then
					failure = "EditableImage unavailable on this client"
					break
				end
				local label = imageLabel
				if columns * rows > 1 then
					label = Instance.new("ImageLabel")
					label.Name = "Tile"
					label.BackgroundTransparency = 1
					label.BorderSizePixel = 0
					label.Position = UDim2.fromScale(x / width, y / height)
					label.Size = UDim2.fromScale(w / width, h / height)
					label.ScaleType = Enum.ScaleType.Stretch
					label.ResampleMode = Enum.ResamplerMode.Pixelated
					label.Parent = imageLabel
				end
				table.insert(
					tiles,
					{ image = image, label = label, x = x, y = y, width = w, height = h }
				)
				const okContent = pcall(function()
					label.ImageContent = Content.fromObject(image)
				end)
				if not okContent then
					failure = "Content.fromObject unavailable on this client"
					break
				end
			end
			if failure then
				break
			end
		end
		if failure then
			releaseTiles()
			status.Text = failure
			status.Visible = true
			self.RetryAt = os.clock() + RETRY_SECONDS
			return
		end
		if columns * rows > 1 then
			pcall(function()
				imageLabel.ImageContent = Content.none
			end)
		end
		const myTiles = tiles

		status.Visible = false
		self.EditableImage = tiles[1].image
		self._width = width
		self._height = height
		self.RetryAt = 0
		if aspect then
			aspect.AspectRatio = displayAspect(width, height)
		end

		-- WritePixelsBuffer wants exactly width*height*4 bytes, so packed
		-- regions are kept per size; dirty rectangles repeat a few sizes, and
		-- this keeps a new allocation off every frame whose size changed.
		local regionBuffers: { [number]: buffer } = {}
		local regionCount = 0

		-- Copy rect (x, y, width, height in frame pixels) out of a source whose
		-- top-left pixel is (sourceX, sourceY) and rows are sourceWidth wide.
		local function packRegion(
			pixels: buffer,
			sourceWidth: number,
			sourceX: number,
			sourceY: number,
			x: number,
			y: number,
			regionWidth: number,
			regionHeight: number
		): buffer
			const regionBytes = regionWidth * regionHeight * 4
			local regionBuffer = regionBuffers[regionBytes]
			if not regionBuffer then
				if regionCount >= 16 then
					table.clear(regionBuffers)
					regionCount = 0
				end
				regionBuffer = buffer.create(regionBytes)
				regionBuffers[regionBytes] = regionBuffer
				regionCount += 1
			end
			const rowBytes = regionWidth * 4
			for row = 0, regionHeight - 1 do
				const source = ((y - sourceY + row) * sourceWidth + x - sourceX) * 4
				buffer.copy(regionBuffer, row * rowBytes, pixels, source, rowBytes)
			end
			return regionBuffer
		end

		self.Sink = VgaSink.new(
			vga,
			function(pixels: buffer, frameWidth: number, frameHeight: number, rect: any)
				if self._destroyed or tiles ~= myTiles then
					return
				end
				const regionBytes = rect.width * rect.height * 4
				const fullBytes = frameWidth * frameHeight * 4
				-- The sink hands over either the packed rectangle or the full frame.
				local sourceWidth, sourceX, sourceY
				if buffer.len(pixels) == regionBytes then
					sourceWidth, sourceX, sourceY = rect.width, rect.x, rect.y
				elseif buffer.len(pixels) == fullBytes then
					sourceWidth, sourceX, sourceY = frameWidth, 0, 0
				end
				const okWrite, err = pcall(function()
					if not sourceWidth then
						error("unexpected VGA buffer length")
					end
					for _, tile in myTiles do
						const x0 = math.max(rect.x, tile.x)
						const y0 = math.max(rect.y, tile.y)
						const x1 = math.min(rect.x + rect.width, tile.x + tile.width)
						const y1 = math.min(rect.y + rect.height, tile.y + tile.height)
						if x1 > x0 and y1 > y0 then
							const whole = sourceWidth == x1 - x0
								and sourceX == x0
								and sourceY == y0
								and buffer.len(pixels) == (x1 - x0) * (y1 - y0) * 4
							tile.image:WritePixelsBuffer(
								Vector2.new(x0 - tile.x, y0 - tile.y),
								Vector2.new(x1 - x0, y1 - y0),
								if whole
									then pixels
									else packRegion(
										pixels,
										sourceWidth,
										sourceX,
										sourceY,
										x0,
										y0,
										x1 - x0,
										y1 - y0
									)
							)
						end
					end
				end)
				if not okWrite then
					status.Text = "VGA upload failed: " .. tostring(err)
					status.Visible = true
					self.Sink = nil
					self.EditableImage = nil
					self.RetryAt = os.clock() + RETRY_SECONDS
					releaseTiles()
				end
			end
		)
		if self.Sink then
			self.Sink:poll(true)
		end
		applyIntegerScale()
	end

	attach(initialWidth, initialHeight)

	function self:Poll(force: boolean?)
		if self._destroyed then
			return
		end
		const width = vga:width()
		const height = vga:height()
		if self.Sink and (width ~= self._width or height ~= self._height) then
			self.Sink = nil
			self.EditableImage = nil
			attach(width, height)
			return
		end
		if not self.Sink then
			if os.clock() >= self.RetryAt then
				attach(width, height)
			end
			return
		end
		-- Advance the text cursor/attribute blink by elapsed time. Snapshots
		-- themselves stay phase-stable; the presenter owns the clock.
		const now = os.clock()
		const ticks = math.floor((now - self._blinkAt) * BLINK_TICKS_PER_SECOND)
		if ticks > 0 then
			self._blinkAt += ticks / BLINK_TICKS_PER_SECOND
			vga:tickBlink(ticks)
		end
		self.Sink:poll(force)
	end

	function self:Destroy()
		if self._destroyed then
			return
		end
		self._destroyed = true
		if resizeConnection then
			resizeConnection:Disconnect()
		end
		self.Sink = nil
		releaseTiles()
		self.EditableImage = nil
		frame:Destroy()
	end

	return self
end

return VgaView
