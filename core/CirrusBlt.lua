--!strict
-- CirrusBlt.lua -- Cirrus Logic CL-GD5446 2D BitBLT engine.
--
-- Self-contained: the VGA core decodes GR20-GR35 into a Regs table and calls
-- start(). Video-to-video blits, solid fills, pattern copies and colour
-- expansion finish immediately. A system-memory source (GR30 bit 1) returns a
-- CpuSource; the CPU's writes are fed to it byte by byte until the blit ends.
-- Behaviour follows the 5446 as Windows 98's Cirrus driver drives it (QEMU's
-- cirrus_vga.c served as the behaviour reference).

const band, bor, bxor, rshift = bit32.band, bit32.bor, bit32.bxor, bit32.rshift
const readu8, writeu8 = buffer.readu8, buffer.writeu8

const CirrusBlt = {}

export type Regs = {
	width: number, -- bytes per row
	height: number, -- rows
	dstPitch: number,
	srcPitch: number,
	dstAddr: number,
	srcAddr: number,
	mode: number, -- GR30
	modeExt: number, -- GR33
	rop: number, -- GR32
	fgColor: number,
	bgColor: number,
	transColor: number,
	dstLeftClip: number, -- GR2F
}

type RopFn = (number, number) -> number

-- Everything one blit needs, resolved once from the registers.
type Job = {
	vram: buffer,
	mask: number,
	bpp: number,
	width: number,
	height: number,
	dstPitch: number,
	srcAddr: number,
	rop: number,
	fn: RopFn,
	fg: number,
	bg: number,
	onColor: number, -- colour drawn for a set bit under transparency
	transparent: boolean,
	invert: boolean,
	transColor: number,
	srcSkip: number, -- left clip in source bits / pattern pixels
	dstSkip: number, -- left clip in destination bytes
}

export type CpuSource = {
	job: Job,
	kind: "copy" | "expand" | "pattern",
	expandPattern: boolean,
	row: buffer,
	rowBytes: number,
	fill: number,
	total: number,
	rowsLeft: number,
	dst: number,
	finished: boolean,
}

-- GR30 bits.
CirrusBlt.MODE_BACKWARD = 0x01
CirrusBlt.MODE_MEMSYSSRC = 0x02
CirrusBlt.MODE_MEMSYSDEST = 0x04
CirrusBlt.MODE_TRANSPARENT = 0x08
CirrusBlt.MODE_PATTERN = 0x40
CirrusBlt.MODE_COLOREXPAND = 0x80
-- GR33 bits.
CirrusBlt.MODEEXT_DWORD = 0x01
CirrusBlt.MODEEXT_INVERT = 0x02
CirrusBlt.MODEEXT_SOLIDFILL = 0x04

-- GR32 raster operations (s = source, d = destination).
CirrusBlt.ROP = {
	ZERO = 0x00,
	SRC_AND_DST = 0x05,
	NOP = 0x06,
	SRC_AND_NOTDST = 0x09,
	NOTDST = 0x0B,
	SRC = 0x0D,
	ONE = 0x0E,
	NOTSRC_AND_DST = 0x50,
	SRC_XOR_DST = 0x59,
	SRC_OR_DST = 0x6D,
	NOTSRC_OR_NOTDST = 0x90,
	SRC_NOTXOR_DST = 0x95,
	SRC_OR_NOTDST = 0xAD,
	NOTSRC = 0xD0,
	NOTSRC_OR_DST = 0xD6,
	NOTSRC_AND_NOTDST = 0xDA,
}

const ROP_SRC = 0x0D

local function ropNop(d: number, _s: number): number
	return d
end

const ROP_FNS: { [number]: RopFn } = {
	[0x00] = function(_d, _s)
		return 0
	end,
	[0x05] = function(d, s)
		return band(s, d)
	end,
	[0x06] = ropNop,
	[0x09] = function(d, s)
		return band(s, bxor(d, 0xFF))
	end,
	[0x0B] = function(d, _s)
		return bxor(d, 0xFF)
	end,
	[0x0D] = function(_d, s)
		return s
	end,
	[0x0E] = function(_d, _s)
		return 0xFF
	end,
	[0x50] = function(d, s)
		return band(bxor(s, 0xFF), d)
	end,
	[0x59] = function(d, s)
		return bxor(s, d)
	end,
	[0x6D] = function(d, s)
		return bor(s, d)
	end,
	[0x90] = function(d, s)
		return bxor(band(s, d), 0xFF)
	end,
	[0x95] = function(d, s)
		return bxor(bxor(s, d), 0xFF)
	end,
	[0xAD] = function(d, s)
		return bor(s, bxor(d, 0xFF))
	end,
	[0xD0] = function(_d, s)
		return bxor(s, 0xFF)
	end,
	[0xD6] = function(d, s)
		return bor(bxor(s, 0xFF), d)
	end,
	[0xDA] = function(d, s)
		return bxor(bor(s, d), 0xFF)
	end,
}

-- An undefined ROP code leaves the destination alone, as on the 5446.
local function ropFn(rop: number): RopFn
	return ROP_FNS[rop] or ropNop
end

-- Applies a ROP to one destination byte and one source byte.
function CirrusBlt.applyRop(rop: number, dst: number, src: number): number
	return ropFn(rop)(band(dst, 0xFF), band(src, 0xFF))
end

-- Writes one bpp-byte pixel of colour col at addr through the ROP.
local function putPixel(job: Job, addr: number, col: number)
	const vram, mask, fn = job.vram, job.mask, job.fn
	if job.rop == ROP_SRC then
		for i = 0, job.bpp - 1 do
			writeu8(vram, band(addr + i, mask), band(rshift(col, i * 8), 0xFF))
		end
	else
		for i = 0, job.bpp - 1 do
			const a = band(addr + i, mask)
			writeu8(vram, a, fn(readu8(vram, a), band(rshift(col, i * 8), 0xFF)))
		end
	end
end

-- Copies one row of width bytes from src (lowest byte srcAt) to vram (lowest
-- byte dst). backward walks the row from its top byte down.
local function copyRow(
	job: Job,
	dst: number,
	src: buffer,
	srcAt: number,
	srcMask: number,
	backward: boolean
)
	const vram, mask, width, fn = job.vram, job.mask, job.width, job.fn
	if job.rop == ROP_SRC then
		const d, s = band(dst, mask), band(srcAt, srcMask)
		if d + width <= mask + 1 and s + width <= srcMask + 1 then
			buffer.copy(vram, d, src, s, width)
			return
		end
	end
	if backward then
		for i = width - 1, 0, -1 do
			const a = band(dst + i, mask)
			writeu8(vram, a, fn(readu8(vram, a), readu8(src, band(srcAt + i, srcMask))))
		end
	else
		for i = 0, width - 1 do
			const a = band(dst + i, mask)
			writeu8(vram, a, fn(readu8(vram, a), readu8(src, band(srcAt + i, srcMask))))
		end
	end
end

-- Like copyRow, but a pixel whose ROP result equals the transparent colour
-- leaves the destination untouched (8 and 16 bpp only).
local function copyRowTransparent(
	job: Job,
	dst: number,
	src: buffer,
	srcAt: number,
	srcMask: number,
	backward: boolean
)
	const vram, mask, fn, bpp = job.vram, job.mask, job.fn, job.bpp
	const count = (job.width + bpp - 1) // bpp
	const key0, key1 = band(job.transColor, 0xFF), band(rshift(job.transColor, 8), 0xFF)
	local first, last, step = 0, count - 1, 1
	if backward then
		first, last, step = count - 1, 0, -1
	end
	for p = first, last, step do
		const off = p * bpp
		const a0 = band(dst + off, mask)
		const r0 = fn(readu8(vram, a0), readu8(src, band(srcAt + off, srcMask)))
		if bpp == 1 then
			if r0 ~= key0 then
				writeu8(vram, a0, r0)
			end
		else
			const a1 = band(dst + off + 1, mask)
			const r1 = fn(readu8(vram, a1), readu8(src, band(srcAt + off + 1, srcMask)))
			if r0 ~= key0 or r1 ~= key1 then
				writeu8(vram, a0, r0)
				writeu8(vram, a1, r1)
			end
		end
	end
end

-- Draws one colour-expanded row: one source bit per pixel, MSB first.
local function expandRow(job: Job, dst: number, src: buffer, srcAt: number, srcMask: number)
	const width, bpp, fg, bg = job.width, job.bpp, job.fg, job.bg
	const transparent, flip = job.transparent, job.invert and 0xFF or 0
	local bitIndex = job.srcSkip
	local loaded, bits = -1, 0
	local x = job.dstSkip
	while x < width do
		const byteIndex = rshift(bitIndex, 3)
		if byteIndex ~= loaded then
			loaded = byteIndex
			bits = bxor(readu8(src, band(srcAt + byteIndex, srcMask)), flip)
		end
		if band(bits, rshift(0x80, band(bitIndex, 7))) ~= 0 then
			putPixel(job, dst + x, if transparent then job.onColor else fg)
		elseif not transparent then
			putPixel(job, dst + x, bg)
		end
		x += bpp
		bitIndex += 1
	end
end

-- Tiles an 8x8 pattern over the destination, starting at pattern row
-- srcAddr & 7. Pattern rows sit rowPitch bytes apart from base; a colour
-- expand pattern is one byte of bits per row.
local function patternFill(
	job: Job,
	dst0: number,
	src: buffer,
	base: number,
	srcMask: number,
	rowPitch: number,
	expand: boolean
)
	const width, bpp, fg, bg = job.width, job.bpp, job.fg, job.bg
	const transparent, flip = job.transparent, job.invert and 0xFF or 0
	local patternY = band(job.srcAddr, 7)
	for y = 0, job.height - 1 do
		const dst = dst0 + y * job.dstPitch
		const rowAt = base + patternY * rowPitch
		local x, px = job.dstSkip, job.srcSkip
		if expand then
			const bits = bxor(readu8(src, band(rowAt, srcMask)), flip)
			while x < width do
				if band(bits, rshift(0x80, band(px, 7))) ~= 0 then
					putPixel(job, dst + x, if transparent then job.onColor else fg)
				elseif not transparent then
					putPixel(job, dst + x, bg)
				end
				x += bpp
				px += 1
			end
		else
			while x < width do
				const at = rowAt + band(px, 7) * bpp
				local col = 0
				for i = bpp - 1, 0, -1 do
					col = col * 256 + readu8(src, band(at + i, srcMask))
				end
				putPixel(job, dst + x, col)
				x += bpp
				px += 1
			end
		end
		patternY = band(patternY + 1, 7)
	end
end

-- GR33 bit 2: every pixel takes the foreground colour; the source is unused.
local function solidFill(job: Job, dst0: number)
	const vram, mask, width, bpp, fg = job.vram, job.mask, job.width, job.bpp, job.fg
	local firstRow = -1
	for y = 0, job.height - 1 do
		const dst = dst0 + y * job.dstPitch
		const d = band(dst, mask)
		const linear = job.rop == ROP_SRC and d + width <= mask + 1
		if linear and bpp == 1 then
			buffer.fill(vram, d, band(fg, 0xFF), width)
		elseif linear and firstRow >= 0 then
			buffer.copy(vram, d, vram, firstRow, width)
		else
			for x = 0, width - 1, bpp do
				putPixel(job, dst + x, fg)
			end
			if linear and band(width, bpp - 1) == 0 and bpp ~= 3 then
				firstRow = d
			end
		end
	end
end

local function newJob(vram: buffer, vramMask: number, regs: Regs): Job
	const mode, modeExt = regs.mode, regs.modeExt
	const bpp = band(rshift(mode, 4), 3) + 1
	const transparent = band(mode, CirrusBlt.MODE_TRANSPARENT) ~= 0
	const invert = band(modeExt, CirrusBlt.MODEEXT_INVERT) ~= 0
	-- GR2F: at 24 bpp it counts destination bytes (5 bits), otherwise pixels (3 bits).
	local srcSkip, dstSkip
	if bpp == 3 then
		dstSkip = band(regs.dstLeftClip, 0x1F)
		srcSkip = dstSkip // 3
	else
		srcSkip = band(regs.dstLeftClip, 0x07)
		dstSkip = srcSkip * bpp
	end
	const colourMask = if bpp == 4 then 0xFFFFFFFF else 2 ^ (bpp * 8) - 1
	const fg, bg = band(regs.fgColor, colourMask), band(regs.bgColor, colourMask)
	return {
		vram = vram,
		mask = vramMask,
		bpp = bpp,
		width = regs.width,
		height = regs.height,
		dstPitch = regs.dstPitch,
		srcAddr = regs.srcAddr,
		rop = regs.rop,
		fn = ropFn(regs.rop),
		fg = fg,
		bg = bg,
		-- Transparent expansion with GR33 bit 1 draws the cleared source bits
		-- in the background colour.
		onColor = if transparent and invert then bg else fg,
		transparent = transparent,
		invert = invert,
		transColor = regs.transColor,
		srcSkip = srcSkip,
		dstSkip = dstSkip,
	}
end

-- Bytes per row of an 8x8 colour pattern in video memory, by bytes per pixel.
const PATTERN_PITCH = { 8, 16, 32, 32 }
-- Source buffers that are not video memory are never wrapped.
const NO_WRAP = 0x7FFFFFFF

local function pixelsPerRow(job: Job): number
	return (job.width + job.bpp - 1) // job.bpp
end

-- Runs a blit. Returns a CpuSource when the source comes from system memory.
function CirrusBlt.start(vram: buffer, vramMask: number, regs: Regs): CpuSource?
	const mode = regs.mode
	const job = newJob(vram, vramMask, regs)
	if band(regs.modeExt, CirrusBlt.MODEEXT_SOLIDFILL) ~= 0 then
		solidFill(job, regs.dstAddr)
		return nil
	end
	if band(mode, CirrusBlt.MODE_MEMSYSDEST) ~= 0 then
		return nil -- video-to-system blits are not used by the driver
	end
	const expand = band(mode, CirrusBlt.MODE_COLOREXPAND) ~= 0
	const pattern = band(mode, CirrusBlt.MODE_PATTERN) ~= 0
	if job.transparent and not expand and job.bpp > 2 then
		return nil -- the 5446 compares transparency only at 8 and 16 bpp
	end

	if band(mode, CirrusBlt.MODE_MEMSYSSRC) ~= 0 then
		local kind: "copy" | "expand" | "pattern", rowBytes, rows
		if pattern then
			kind, rows = "pattern", 1
			rowBytes = if expand then 8 else 64 * job.bpp
		elseif expand then
			kind, rows = "expand", job.height
			const pixels = pixelsPerRow(job)
			-- GR33 bit 0 starts every row on a dword; otherwise rows are packed.
			rowBytes = if band(regs.modeExt, CirrusBlt.MODEEXT_DWORD) ~= 0
				then (pixels + 31) // 32 * 4
				else (pixels + 7) // 8
		else
			kind, rows = "copy", job.height
			rowBytes = (job.width + 3) // 4 * 4
		end
		return {
			job = job,
			kind = kind,
			expandPattern = expand,
			row = buffer.create(rowBytes),
			rowBytes = rowBytes,
			fill = 0,
			total = 0,
			rowsLeft = rows,
			dst = regs.dstAddr,
			finished = false,
		}
	end

	const srcAddr = regs.srcAddr
	if pattern then
		const rowPitch = if expand then 1 else PATTERN_PITCH[job.bpp]
		const size = rowPitch * 8
		patternFill(job, regs.dstAddr, vram, srcAddr - srcAddr % size, vramMask, rowPitch, expand)
	elseif expand then
		-- Video-memory expansion data is packed: each row starts on a byte.
		const rowBytes = (pixelsPerRow(job) + 7) // 8
		for y = 0, job.height - 1 do
			expandRow(job, regs.dstAddr + y * job.dstPitch, vram, srcAddr + y * rowBytes, vramMask)
		end
	else
		const backward = band(mode, CirrusBlt.MODE_BACKWARD) ~= 0
		local dp, sp, dst, src = regs.dstPitch, regs.srcPitch, regs.dstAddr, srcAddr
		if backward then
			-- The start addresses name the last byte; rows run downwards.
			dp, sp = -dp, -sp
			dst -= job.width - 1
			src -= job.width - 1
		end
		for y = 0, job.height - 1 do
			const d, s = dst + y * dp, src + y * sp
			if job.transparent then
				copyRowTransparent(job, d, vram, s, vramMask, backward)
			else
				copyRow(job, d, vram, s, vramMask, backward)
			end
		end
	end
	return nil
end

-- Takes one byte of system-memory source data. Returns true once the last row
-- is drawn and the transfer has reached its closing dword boundary.
function CirrusBlt.feedByte(state: CpuSource, value: number): boolean
	if state.finished then
		return true
	end
	state.total += 1
	if state.rowsLeft > 0 then
		writeu8(state.row, state.fill, band(value, 0xFF))
		state.fill += 1
		if state.fill == state.rowBytes then
			const job = state.job
			state.fill = 0
			state.rowsLeft -= 1
			if state.kind == "pattern" then
				const rowPitch = if state.expandPattern then 1 else 8 * job.bpp
				patternFill(job, state.dst, state.row, 0, NO_WRAP, rowPitch, state.expandPattern)
			elseif state.kind == "expand" then
				expandRow(job, state.dst, state.row, 0, NO_WRAP)
			elseif job.transparent then
				copyRowTransparent(job, state.dst, state.row, 0, NO_WRAP, false)
			else
				copyRow(job, state.dst, state.row, 0, NO_WRAP, false)
			end
			state.dst += job.dstPitch
		end
	end
	if state.rowsLeft == 0 and band(state.total, 3) == 0 then
		state.finished = true
	end
	return state.finished
end

return CirrusBlt
