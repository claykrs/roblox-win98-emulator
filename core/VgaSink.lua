--!strict
-- VgaSink.lua -- dirty-rectangle presenter for a Vga device.
--
-- The core owns no Roblox types. A host supplies present(pixels, width, height,
-- rect); the Roblox adapter turns that into an EditableImage write, while the
-- Lune harness can save a PPM or inspect the buffer.

const VgaSink = {}
VgaSink.__index = VgaSink

export type Rect = {
	x: number,
	y: number,
	width: number,
	height: number,
}

export type Present = (pixels: buffer, width: number, height: number, rect: Rect) -> ()

export type VgaSink = typeof(setmetatable(
	{} :: {
		vga: any,
		present: Present,
		frames: number,
		lastRect: Rect?,
		lastPixels: buffer?,
		poll: (self: VgaSink, force: boolean?) -> boolean,
		invalidate: (self: VgaSink) -> (),
	},
	VgaSink
))

function VgaSink.new(vga: any, present: Present?): VgaSink
	local self = setmetatable({
		vga = vga,
		present = present
			or function(_pixels: buffer, _width: number, _height: number, _rect: Rect) end,
		frames = 0,
		lastRect = nil,
		lastPixels = nil,
	}, VgaSink) :: any
	return self
end

function VgaSink.invalidate(self: VgaSink)
	self.vga:markAllDirty()
end

-- Present only when the VGA has dirty rectangles, or the whole frame when force
-- is set. The region snapshot preserves pixels outside a rectangle from prior
-- frames. present runs once per rectangle.
function VgaSink.poll(self: VgaSink, force: boolean?): boolean
	const vga = self.vga
	-- Text writes bypass the VGA; rendering is what finds the changed cells.
	const text: buffer? = if vga:isTextMode() then vga:snapshotRGBA() else nil
	const width: number = vga:width()
	const height: number = vga:height()
	local rects: { Rect } = vga:consumeDirtyRects()
	if force then
		rects = { { x = 0, y = 0, width = width, height = height } }
	end
	if #rects == 0 then
		return false
	end
	for _, rect in rects do
		const pixels = text or vga:snapshotRegionRGBA(rect.x, rect.y, rect.width, rect.height)
		self.present(pixels, width, height, rect)
		self.lastRect = rect
		self.lastPixels = pixels
	end
	self.frames += 1
	return true
end

return VgaSink
