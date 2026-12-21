--!nonstrict
-- VgaSinkTests.lua -- dirty-region presentation for text, linear and planar VGA.

const fs = require("@lune/fs")
const luau = require("@lune/luau")
const Memory = require("../core/Memory")
const Vga = require("../core/Vga")
const VgaSink = require("../core/VgaSink")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function fresh()
	const mem = Memory.new(16 * 1024 * 1024)
	const vga = Vga.new(mem)
	const presented = {}
	const sink = VgaSink.new(vga, function(pixels, width, height, rect)
		presented[#presented + 1] = { pixels = pixels, width = width, height = height, rect = rect }
	end)
	return vga, sink, presented
end

T("text_mode_present", function(expect)
	const vga, sink, presented = fresh()
	expect(vga:setMode(0x03), "mode 3")
	vga:writeText(0, 0, "RVPC", 0x0F)
	expect(sink:poll(), "text frame not presented")
	expect(#presented == 1, "present count")
	if #presented == 1 then
		expect(presented[1].width == 640 and presented[1].height == 400, "text geometry")
		expect(buffer.len(presented[1].pixels) == 640 * 400 * 4, "text RGBA size")
	end
	expect(not sink:poll(), "clean frame presented twice")
end)

T("mode13_dirty_pixel_and_force", function(expect)
	const vga, sink, presented = fresh()
	expect(vga:setMode(0x13), "mode 13")
	sink.vga:markAllDirty()
	expect(sink:poll(), "mode 13 full frame")
	vga:write8(0xA0000, 0x0F)
	expect(sink:poll(), "pixel did not dirty")
	const rect = presented[#presented].rect
	expect(rect.width == 1 and rect.height == 1, "dirty rect")
	expect(not sink:poll(), "clean pixel repeated")
	expect(sink:poll(true), "forced present")
	expect(sink.frames == 3, "frame count=" .. sink.frames)
end)

T("mode12_planar_region", function(expect)
	const vga, sink, presented = fresh()
	expect(vga:setMode(0x12), "mode 12")
	vga:write8(0xA0000, 0xFF)
	expect(sink:poll(), "planar frame not presented")
	if #presented > 0 then
		const frame = presented[#presented]
		expect(frame.width == 640 and frame.height == 480, "planar geometry")
		expect(buffer.len(frame.pixels) == 640 * 480 * 4, "planar RGBA size")
	end
end)

T("text_presents_only_changed_cells", function(expect)
	const vga, sink, presented = fresh()
	expect(sink:poll(), "first frame")
	expect(not sink:poll(), "idle text frame presented")
	vga:writeText(10, 20, "Z", 0x0F)
	expect(sink:poll(), "changed cell not presented")
	const rect = presented[#presented].rect
	expect(
		rect.x == 160 and rect.y == 160 and rect.width == 8 and rect.height == 16,
		("cell rect %d,%d %dx%d"):format(rect.x, rect.y, rect.width, rect.height)
	)
	vga:tickBlink(16) -- the cursor at cell 0 goes dark; nothing else blinks
	expect(sink:poll(), "cursor blink not presented")
	const cursor = presented[#presented].rect
	expect(cursor.x == 0 and cursor.y == 0 and cursor.width == 8, "cursor rect")
end)

T("text_redraws_after_blanking", function(expect)
	const vga, sink, presented = fresh()
	vga:writeText(0, 0, string.char(219) .. "AAAA", 0x0F)
	sink:poll()
	const before = buffer.tostring(presented[#presented].pixels)
	vga:out8(0x3C0, 0x00) -- PAS off: the display is blank
	expect(sink:poll(), "blank frame")
	const blank = buffer.tostring(presented[#presented].pixels)
	expect(blank ~= before and string.find(blank, "[^%z\255]") == nil, "not black")
	vga:in8(0x3DA)
	vga:out8(0x3C0, 0x20)
	expect(sink:poll(), "unblanked frame")
	expect(buffer.tostring(presented[#presented].pixels) == before, "text did not come back")
end)

-- The Roblox presenter, against a fake engine.
local function loadRoblox(path, extra)
	const environment = {
		Color3 = { new = function() end, fromRGB = function() end },
		Vector2 = {
			new = function(x, y)
				return { X = x, Y = y }
			end,
		},
		UDim2 = {
			new = function(xs, xo, ys, yo)
				return { xs, xo, ys, yo }
			end,
			fromScale = function(x, y)
				return { x, 0, y, 0 }
			end,
			fromOffset = function(x, y)
				return { 0, x, 0, y }
			end,
		},
		Enum = setmetatable({}, {
			__index = function()
				return setmetatable({}, {
					__index = function(_, name)
						return name
					end,
				})
			end,
		}),
		require = function(module)
			return module
		end,
	}
	for key, value in extra or {} do
		environment[key] = value
	end
	return luau.load(fs.readFile(path), { debugName = path, environment = environment })()
end

T("roblox_view_uploads_changes_and_follows_its_parent", function(expect)
	const writes = {}
	const view = loadRoblox("roblox/ui/VgaView.lua", {
		Content = {
			fromObject = function(image)
				return image
			end,
		},
		Instance = {
			new = function(class)
				const item = { ClassName = class, Destroy = function() end }
				item.FindFirstChild = function() end
				return item
			end,
		},
		game = {
			GetService = function()
				return {
					CreateEditableImage = function()
						return {
							Destroy = function() end,
							WritePixelsBuffer = function(_, position, size, pixels)
								table.insert(writes, { position, size, buffer.len(pixels) })
							end,
						}
					end,
				}
			end,
		},
		script = { Parent = { Parent = { Rvpc = { VgaSink = VgaSink } } } },
	})
	local resized = nil
	local connected = false
	const parent = {
		AbsoluteSize = { X = 1300, Y = 1000 },
		IsA = function()
			return true
		end,
		GetPropertyChangedSignal = function(_, name)
			return {
				Connect = function(_, fn)
					resized = if name == "AbsoluteSize" then fn else nil
					connected = true
					return {
						Disconnect = function()
							connected = false
						end,
					}
				end,
			}
		end,
	}
	const vga = Vga.new(Memory.new(1024 * 1024))
	vga:setMode(0x12)
	const screen = view.new(vga, parent, { integerScale = true, integerScaleY = 0.56 })
	expect(#writes == 1 and writes[1][3] == 640 * 480 * 4, "first upload")
	expect(screen.Frame.Size[2] == 1280 and screen.Frame.Size[4] == 960, "doubled")
	expect(screen.Frame.Position[4] + 480 <= 1000, "bottom of the screen is cut off")

	parent.AbsoluteSize = { X = 700, Y = 500 }
	expect(resized ~= nil, "does not watch the parent size")
	if resized then
		resized()
	end
	expect(screen.Frame.Size[2] == 640, "did not follow the parent")

	screen:Poll()
	expect(#writes == 1, "idle upload")
	vga:write8(0xA0000 + 80 + 1, 0xFF)
	screen:Poll()
	expect(#writes == 2 and writes[2][3] == 8 * 4, "one-byte change uploads 8 pixels")
	screen:Destroy()
	expect(not connected, "resize connection leaked")
end)

T("roblox_view_tiles_modes_wider_than_1024", function(expect)
	-- Roblox refuses an EditableImage over 1024 pixels on a side.
	const images = {}
	const view = loadRoblox("roblox/ui/VgaView.lua", {
		Content = {
			fromObject = function(image)
				return image
			end,
		},
		Instance = {
			new = function(class)
				const item = { ClassName = class, Destroy = function() end }
				item.FindFirstChild = function() end
				return item
			end,
		},
		game = {
			GetService = function()
				return {
					CreateEditableImage = function(_, options)
						assert(options.Size.X <= 1024 and options.Size.Y <= 1024, "image too large")
						const image = { size = options.Size, writes = {} }
						image.Destroy = function()
							image.destroyed = true
						end
						image.WritePixelsBuffer = function(_, position, size, pixels)
							assert(buffer.len(pixels) == size.X * size.Y * 4, "buffer length")
							assert(
								position.X + size.X <= options.Size.X,
								"write past the right edge"
							)
							table.insert(image.writes, { position, size })
						end
						table.insert(images, image)
						return image
					end,
				}
			end,
		},
		script = { Parent = { Parent = { Rvpc = { VgaSink = VgaSink } } } },
	})
	const vga = Vga.new(Memory.new(1024 * 1024))
	vga:setMode(0x12)
	const screen = view.new(vga, {
		IsA = function()
			return false
		end,
	}, {})
	expect(#images == 1, "one image for 640x480")
	vga:setVbeMode(1280, 1024, 32, true)
	screen:Poll()
	expect(#images == 3 and images[1].destroyed, "1280x1024 did not make two tiles")
	expect(images[2].size.X == 640 and images[3].size.X == 640, "tile widths")
	expect(#images[2].writes == 1 and #images[3].writes == 1, "each tile gets the first frame")
	expect(images[3].writes[1][1].X == 0 and images[3].writes[1][2].X == 640, "right tile write")
	vga:setMode(0x12)
	screen:Poll()
	expect(#images == 4 and images[2].destroyed and images[3].destroyed, "tiles not released")
	screen:Destroy()
end)

T("frame_budget_adapts", function(expect)
	const FrameBudget = loadRoblox("roblox/client/FrameBudget.lua")
	-- A 60 Hz display: a frame is late when the rest of the game (`other`) and
	-- the emulator together miss the refresh.
	local function play(budget, frames, other, refresh)
		local late = 0
		local dt = refresh
		for _ = 1, frames do
			const spent = budget:Step(dt)
			dt = math.ceil((other + spent) / refresh - 1e-6) * refresh
			if dt > refresh then
				late += 1
			end
		end
		return late / frames
	end
	const light = FrameBudget.new({})
	local late = play(light, 1200, 0.002, 1 / 60)
	expect(light.Budget > 0.0115, ("light game: budget %.4f"):format(light.Budget))
	expect(late < 0.03, ("light game: %.3f late"):format(late))
	const heavy = FrameBudget.new({})
	late = play(heavy, 1200, 0.009, 1 / 60)
	expect(heavy.Budget > 0.005 and heavy.Budget < 0.008, "heavy game: " .. heavy.Budget)
	expect(late < 0.03, ("heavy game: %.3f late"):format(late))
	const capped = FrameBudget.new({})
	play(capped, 800, 0.002, 1 / 30)
	expect(capped.Budget > 0.02, ("30 Hz display: budget %.4f"):format(capped.Budget))
end)

return TESTS
