--!native
--!optimize 2
--!strict
-- CirrusVideo.lua -- the CL-GD5446's hardware video window.
--
-- Shows a rectangle of video memory in its own pixel format (YUV 4:2:2, AccuPak,
-- 8-bit palette or RGB 5:5:5/5:6:5) on top of the desktop, zoomed to any size
-- and cut out by a colour key. DirectDraw programs reach it as an overlay
-- surface. core/Cirrus.lua owns the registers (CR31-CR3F, CR58-CR5E, GRC, GRD,
-- GR1C-GR1F) and calls draw() while it renders a frame. Register meanings are
-- from the CL-GD5446 Technical Reference Manual (November 1996), chapter 6 and
-- sections 9.2.7.4 and 9.5.
--
-- Not modelled: the V-Port (video capture and the buffer switching it drives)
-- and AccuPak's error diffusion.

const band, bor, bxor, lshift, rshift =
	bit32.band, bit32.bor, bit32.bxor, bit32.lshift, bit32.rshift
const readu8, readu16, readu32 = buffer.readu8, buffer.readu16, buffer.readu32
const writeu16, writeu32 = buffer.writeu16, buffer.writeu32

const CirrusVideo = {}

export type Window = {
	x: number, -- on the screen, in graphics pixels
	y: number,
	width: number,
	height: number,
	start: number, -- top left pixel in video memory
	pitch: number,
	zoomX: number, -- source pixels per screen pixel, times 256
	zoomY: number,
	format: number, -- CR3E[3:1]
	planar: boolean, -- CR3F[4]: YUV bytes in the order the video aperture stores them
	occluded: boolean,
	replicate: boolean, -- repeat lines instead of blending them
}

-- CR3E[3:1]
const FORMAT_YUV422 = 0
const FORMAT_ACCUPAK = 1
const FORMAT_PALETTE = 2
const FORMAT_RGB555 = 4
const FORMAT_RGB565 = 5

const MAX_WIDTH = 2048

-- Red by Y * 256 + V and blue by Y * 256 + U, as parts of an RGBA word; made
-- when the first YUV line is decoded.
local redOf: buffer?, blueOf: buffer? = nil, nil

-- One decoded source line each: RGBA words, 0 where the chroma key matches.
const lineA = buffer.create(MAX_WIDTH * 4)
const lineB = buffer.create(MAX_WIDTH * 4)
const lineMixed = buffer.create(MAX_WIDTH * 4)
-- The screen line made of them, and for each of its pixels the source column
-- times 8 plus the share, in quarters, of the column to the right.
const lineScaled = buffer.create(MAX_WIDTH * 4)
const columns = buffer.create(MAX_WIDTH * 2)

-- The window as the registers describe it, or nil while it shows nothing.
function CirrusVideo.window(cr: { number }, bpp: number): Window?
	const control = cr[0x3E]
	const format = band(rshift(control, 1), 0x07)
	if
		band(control, 0x01) == 0
		or bpp == 0
		or bpp == 32 -- not supported by the card
		or format == 3
		or format > FORMAT_RGB565
	then
		return nil
	end
	-- Positions count bytes of graphics data: dwords plus CR5D's 0-3 bytes.
	const pixelBytes = if bpp == 8 then 1 elseif bpp == 24 then 3 else 2
	const high = cr[0x36]
	const align = cr[0x5D]
	const left = bor(cr[0x33], lshift(band(high, 0x03), 8)) * 4 + band(align, 0x03)
	const wide = bor(cr[0x34], lshift(band(high, 0x0C), 6)) * 4 + band(rshift(align, 4), 0x03)
	const top = bor(cr[0x37], lshift(band(cr[0x39], 0x03), 8))
	const bottom = bor(cr[0x38], lshift(band(cr[0x39], 0x0C), 6))
	const width = math.min(wide // pixelBytes, MAX_WIDTH)
	if width == 0 or bottom < top then
		return nil
	end
	-- CR5E[5:4] = 01 shows video buffer 2.
	const second = band(cr[0x5E], 0x30) == 0x10
	const low, middle, upper =
		if second then cr[0x59] else cr[0x3A],
		if second then cr[0x5A] else cr[0x3B],
		if second then cr[0x58] else cr[0x3C]
	return {
		x = left // pixelBytes,
		y = top,
		width = width,
		height = bottom - top + 1,
		start = bor(
			band(rshift(align, 2), 0x03),
			lshift(low, 2),
			lshift(middle, 10),
			lshift(band(upper, 0x0F), 18)
		),
		pitch = bor(lshift(cr[0x3D], 3), lshift(band(cr[0x3C], 0x20), 6)),
		-- A zoom code of 0 is 1:1.
		zoomX = if cr[0x31] == 0 then 256 else cr[0x31],
		zoomY = if cr[0x32] == 0 then 256 else cr[0x32],
		format = format,
		planar = format == FORMAT_YUV422 and band(cr[0x3F], 0x10) ~= 0,
		occluded = band(control, 0x80) ~= 0,
		replicate = band(control, 0x90) ~= 0, -- blending and occlusion exclude each other
	}
end

-- Lines of the source that are on the screen.
function CirrusVideo.sourceRows(window: Window): number
	return (window.height - 1) * window.zoomY // 256 + 1
end

-- The screen lines (first, count) that show source lines first..last.
function CirrusVideo.screenRows(window: Window, first: number, last: number): (number, number)
	-- A blended line also takes from the source line below it.
	const from = math.max(0, (first - 1) * 256 // window.zoomY)
	const to = math.min(window.height, math.ceil((last + 1) * 256 / window.zoomY))
	return window.y + from, to - from
end

-- Where a byte written at `offset` of the fourth 4 MiB aperture lands in video
-- memory, or nil if the card drops it. With CR3F[4] the aperture packs a
-- decoder's separate Y, V and U planes into dwords of Y0 Y1 V U, or halves RGB
-- video horizontally by leaving out every second word.
function CirrusVideo.apertureOffset(cr: { number }, offset: number): number?
	if band(cr[0x3F], 0x10) == 0 then
		return offset
	elseif band(cr[0x3E], 0x0E) ~= 0 then
		if band(offset, 0x02) ~= 0 then
			return nil
		end
		const page = lshift(band(cr[0x3F], 0x01), 21)
		return bor(page, lshift(band(rshift(offset, 2), 0xFFFFF), 1), band(offset, 0x01))
	end
	const area = band(offset, 0x300000)
	const within = band(offset, 0xFFFFF)
	if within < 0x80000 then
		return bor(area, lshift(band(within, 0x7FFFE), 1), band(within, 0x01))
	end
	const plane = if within < 0xC0000 then 2 else 3
	return bor(area, lshift(band(within, 0x3FFFF), 2), plane)
end

local function clampByte(value: number): number
	return math.clamp(value // 1, 0, 255)
end

-- CCIR 601, with luminance 16-235 and chrominance around 128. Green depends on
-- all three and is left to decodeLine.
local function yuvTables(): (buffer, buffer)
	if redOf and blueOf then
		return redOf, blueOf
	end
	const red, blue = buffer.create(0x40000), buffer.create(0x40000)
	for y = 0, 255 do
		const luma = (y - 16) * 1.164 + 0.5
		for chroma = 0, 255 do
			const at = (y * 256 + chroma) * 4
			writeu32(red, at, bor(clampByte(luma + 1.596 * (chroma - 128)), 0xFF000000))
			writeu32(blue, at, lshift(clampByte(luma + 2.018 * (chroma - 128)), 16))
		end
	end
	redOf = red
	blueOf = blue
	return red, blue
end

-- `count` pixels of a source line as RGBA words. `key` holds GRC, GRD and
-- GR1C-GR1F when the chroma key is on: pixels inside all three ranges become 0.
local function decodeLine(
	line: buffer,
	vram: buffer,
	mask: number,
	at: number,
	count: number,
	window: Window,
	palette: buffer,
	brightness: number,
	key: { number }?
)
	const format = window.format
	local function keyed(a: number, b: number, c: number): boolean
		return key ~= nil
			and a >= key[1]
			and a <= key[2]
			and b >= key[3]
			and b <= key[4]
			and c >= key[5]
			and c <= key[6]
	end

	if format == FORMAT_YUV422 or format == FORMAT_ACCUPAK then
		const accuPak = format == FORMAT_ACCUPAK
		const planar = window.planar
		const step = if accuPak then 4 else 2
		const reds, blues = yuvTables()
		for x = 0, count - 1, step do
			const word = readu32(vram, band(at, mask - 3))
			at += 4
			-- Four 5-bit Y, then 6-bit U and V; or UYVY; or Y0 Y1 V U.
			const u = if accuPak
				then band(rshift(word, 4), 0xFC)
				elseif planar then rshift(word, 24)
				else band(word, 0xFF)
			const v = if accuPak then band(lshift(word, 2), 0xFC) else band(rshift(word, 16), 0xFF)
			const green = -0.813 * (v - 128) - 0.391 * (u - 128)
			for index = 0, math.min(step, count - x) - 1 do
				const y = if accuPak
					then band(rshift(word, 9 + index * 5), 0xF8)
					elseif planar then band(rshift(word, index * 8), 0xFF)
					else band(rshift(word, 8 + index * 16), 0xFF)
				if key and keyed(y, u, v) then
					writeu32(line, (x + index) * 4, 0)
					continue
				end
				const luma = math.min(y + brightness, 255)
				writeu32(
					line,
					(x + index) * 4,
					bor(
						readu32(reds, (luma * 256 + v) * 4),
						lshift(math.clamp(((luma - 16) * 1.164 + 0.5 + green) // 1, 0, 255), 8),
						readu32(blues, (luma * 256 + u) * 4)
					)
				)
			end
		end
		return
	end

	for x = 0, count - 1 do
		local color
		if format == FORMAT_PALETTE then
			color = readu32(palette, readu8(vram, band(at + x, mask)) * 4)
		else
			const value = readu16(vram, band(at + x * 2, mask - 1))
			const blue = band(value, 0x1F)
			const green = if format == FORMAT_RGB555
				then band(rshift(value, 5), 0x1F) * 2
				else band(rshift(value, 5), 0x3F)
			const red = band(rshift(value, if format == FORMAT_RGB555 then 10 else 11), 0x1F)
			color = bor(
				bor(lshift(red, 3), rshift(red, 2)),
				lshift(bor(lshift(green, 2), rshift(green, 4)), 8),
				lshift(bor(lshift(blue, 3), rshift(blue, 2)), 16),
				0xFF000000
			)
		end
		if
			key
			and keyed(
				band(color, 0xFF),
				band(rshift(color, 8), 0xFF),
				band(rshift(color, 16), 0xFF)
			)
		then
			color = 0
		end
		writeu32(line, x * 4, color)
	end
end

-- Two RGBA words mixed in quarters: the card has five levels, ends included.
local function mix(a: number, b: number, weight: number): number
	const keep = 4 - weight
	const even = band(rshift(band(a, 0xFF00FF) * keep + band(b, 0xFF00FF) * weight, 2), 0xFF00FF)
	const green = band(rshift(band(a, 0xFF00) * keep + band(b, 0xFF00) * weight, 2), 0xFF00)
	return bor(even, green, 0xFF000000)
end

-- Draws the window into rows y0..y1-1, columns x0..x1-1 of the RGBA frame, over
-- the graphics that are already there.
function CirrusVideo.draw(
	cirrus: any,
	window: Window,
	x0: number,
	y0: number,
	x1: number,
	y1: number
)
	const vga = cirrus.vga
	const cr: { number }, gr: { number } = cirrus.cr, cirrus.gr
	const vram: buffer, target: buffer = vga.vbeFramebuffer, vga.rgba
	const mask = buffer.len(vram) - 1
	const frameWidth = vga.widthPx
	const left = math.max(x0, window.x)
	const right = math.min(x1, window.x + window.width, frameWidth)
	const top = math.max(y0, window.y)
	const bottom = math.min(y1, window.y + window.height, vga.heightPx)
	if right <= left or bottom <= top then
		return
	end

	const palette = vga:ensurePalette().palette
	const brightness = band(cr[0x5B], 0x1F)
	const chroma = window.occluded and band(cr[0x1D], 0x20) ~= 0
	const key = if chroma
		then { gr[0x0C], gr[0x0D], gr[0x1C], gr[0x1D], gr[0x1E], gr[0x1F] }
		else nil
	-- Colour key on the graphics (CR1D[4:3]): 0 = 8 bits under a mask, 1 = 16
	-- bits, 3 = bit 15 only. The video shows where it matches.
	const colorKey = window.occluded and not chroma
	const compare = band(rshift(cr[0x1D], 3), 0x03)
	const graphicsBytes = if cirrus:bpp() == 8 then 1 elseif cirrus:bpp() == 24 then 3 else 2
	const keyMask = if compare == 1
		then 0xFFFF
		elseif compare == 3 then 0x8000
		else bxor(gr[0x0D], 0xFF)
	const keyValue =
		band(if compare == 0 then gr[0x0C] else bor(gr[0x0C], lshift(gr[0x0D], 8)), keyMask)

	const count = (window.width - 1) * window.zoomX // 256 + 1
	const lastRow = CirrusVideo.sourceRows(window) - 1
	const lastColumn = count - 1
	const first, last = left - window.x, right - window.x - 1
	const zoomed = window.zoomX ~= 256
	if zoomed then
		for x = first, last do
			const source = x * window.zoomX
			const column = source // 256
			-- 4 quarters are the next column alone, unless the chroma key hides it.
			const weight = if column < lastColumn then rshift(band(source, 0xFF) + 32, 6) else 0
			writeu16(columns, x * 2, column * 8 + weight)
		end
	end

	local above, below = lineA, lineB
	local aboveRow, belowRow, shownWeight = -1, -1, -1
	local line = lineA
	local function fetch(target: buffer, row: number)
		const at = window.start + row * window.pitch
		decodeLine(target, vram, mask, at, count, window, palette, brightness, key)
	end

	for y = top, bottom - 1 do
		const position = (y - window.y) * window.zoomY
		const row = position // 256
		const weight = if window.replicate or row >= lastRow
			then 0
			else rshift(band(position, 0xFF) + 32, 6)
		if row ~= aboveRow or weight ~= shownWeight then
			if row ~= aboveRow then
				above, below = below, above
				if row ~= belowRow then
					fetch(above, row)
				end
				aboveRow = row
				belowRow = -1
			end
			shownWeight = weight
			line = above
			if weight > 0 then
				if belowRow < 0 then
					fetch(below, row + 1)
					belowRow = row + 1
				end
				for at = 0, lastColumn * 4, 4 do
					writeu32(lineMixed, at, mix(readu32(above, at), readu32(below, at), weight))
				end
				line = lineMixed
			end
			if zoomed then
				for x = first, last do
					const entry = readu16(columns, x * 2)
					const at = rshift(band(entry, 0xFFF8), 1)
					const beside = band(entry, 0x07)
					local color = readu32(line, at)
					if beside > 0 and color ~= 0 then
						const other = readu32(line, at + 4)
						if other ~= 0 then
							color = mix(color, other, beside)
						end
					end
					writeu32(lineScaled, x * 4, color)
				end
				line = lineScaled
			end
		end

		local dest = (y * frameWidth + left) * 4
		if not window.occluded then
			buffer.copy(target, dest, line, first * 4, (right - left) * 4)
			continue
		end
		local graphics = vga.vbeStartAddr + y * vga.vbeLineOffset + left * graphicsBytes
		for at = first * 4, last * 4, 4 do
			local shown = true
			if colorKey then
				const value = if graphicsBytes == 1 or compare == 0
					then readu8(vram, band(graphics, mask))
					else readu16(vram, band(graphics, mask - 1))
				shown = band(value, keyMask) == keyValue
				graphics += graphicsBytes
			end
			if shown then
				const color = readu32(line, at)
				if color ~= 0 then
					writeu32(target, dest, color)
				end
			end
			dest += 4
		end
	end
end

return CirrusVideo
