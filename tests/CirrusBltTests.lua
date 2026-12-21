--!nonstrict
-- CirrusBltTests.lua -- CL-GD5446 BitBLT engine: copies, fills, ROPs,
-- colour expansion, patterns, system-memory sources, left clip and wrap.

const CirrusBlt = require("../core/CirrusBlt")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

const SIZE = 0x10000
const MASK = SIZE - 1

local function vram()
	return buffer.create(SIZE)
end

-- Registers for a w x h (bytes x rows) blit; overrides replace fields.
local function regs(overrides)
	const r = {
		width = 1,
		height = 1,
		dstPitch = 0,
		srcPitch = 0,
		dstAddr = 0,
		srcAddr = 0,
		mode = 0,
		modeExt = 0,
		rop = CirrusBlt.ROP.SRC,
		fgColor = 0,
		bgColor = 0,
		transColor = 0,
		dstLeftClip = 0,
	}
	for k, v in overrides do
		r[k] = v
	end
	return r
end

local function bytes(v, addr, count)
	const out = {}
	for i = 0, count - 1 do
		out[#out + 1] = string.format("%02X", buffer.readu8(v, addr + i))
	end
	return table.concat(out, " ")
end

local function poke(v, addr, list)
	for i, b in list do
		buffer.writeu8(v, addr + i - 1, b)
	end
end

local function feedAll(state, list)
	local done = false
	for i, b in list do
		done = CirrusBlt.feedByte(state, b)
		if done and i < #list then
			return "finished early at byte " .. i
		end
	end
	return done
end

T("forward copy moves a rectangle row by row", function(e)
	const v = vram()
	poke(v, 0x100, { 1, 2, 3, 4 })
	poke(v, 0x110, { 5, 6, 7, 8 })
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 4,
			height = 2,
			srcAddr = 0x100,
			srcPitch = 0x10,
			dstAddr = 0x200,
			dstPitch = 0x20,
		})
	)
	e(bytes(v, 0x200, 4) == "01 02 03 04", bytes(v, 0x200, 4))
	e(bytes(v, 0x220, 4) == "05 06 07 08", bytes(v, 0x220, 4))
end)

T("forward overlapping copy to a lower address", function(e)
	const v = vram()
	poke(v, 0x10, { 1, 2, 3, 4, 5, 6 })
	CirrusBlt.start(v, MASK, regs({ width = 6, srcAddr = 0x10, dstAddr = 0x0E }))
	e(bytes(v, 0x0E, 8) == "01 02 03 04 05 06 05 06", bytes(v, 0x0E, 8))
end)

T("backward overlapping copy to a higher address", function(e)
	const v = vram()
	-- Two rows of 4 at pitch 4 (0x10..0x17) moved down one row (+4), so the
	-- rows overlap; backward starts from the last byte of the last row.
	poke(v, 0x10, { 1, 2, 3, 4, 5, 6, 7, 8 })
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 4,
			height = 2,
			srcPitch = 4,
			dstPitch = 4,
			srcAddr = 0x17,
			dstAddr = 0x1B,
			mode = 0x01,
		})
	)
	e(bytes(v, 0x10, 12) == "01 02 03 04 01 02 03 04 05 06 07 08", bytes(v, 0x10, 12))
end)

T("backward copy with a non-SRC rop walks downwards", function(e)
	const v = vram()
	poke(v, 0x20, { 0x0F, 0xF0, 0x00 })
	poke(v, 0x31, { 0xFF, 0xFF, 0xFF })
	CirrusBlt.start(
		v,
		MASK,
		regs({ width = 3, srcAddr = 0x22, dstAddr = 0x33, mode = 0x01, rop = 0x59 })
	)
	e(bytes(v, 0x31, 3) == "F0 0F FF", bytes(v, 0x31, 3))
end)

T("solid fill at 8 bpp", function(e)
	const v = vram()
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 5,
			height = 2,
			dstAddr = 0x40,
			dstPitch = 8,
			modeExt = 0x04,
			mode = 0xC0,
			fgColor = 0x1234AB,
		})
	)
	e(bytes(v, 0x40, 6) == "AB AB AB AB AB 00", bytes(v, 0x40, 6))
	e(bytes(v, 0x48, 6) == "AB AB AB AB AB 00", bytes(v, 0x48, 6))
end)

T("solid fill at 16 bpp", function(e)
	const v = vram()
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 6,
			height = 3,
			dstAddr = 0x40,
			dstPitch = 8,
			modeExt = 0x04,
			mode = 0xD0,
			fgColor = 0xF81F,
		})
	)
	for y = 0, 2 do
		e(bytes(v, 0x40 + y * 8, 8) == "1F F8 1F F8 1F F8 00 00", bytes(v, 0x40 + y * 8, 8))
	end
end)

T("solid fill at 32 bpp", function(e)
	const v = vram()
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 8,
			height = 2,
			dstAddr = 0x80,
			dstPitch = 16,
			modeExt = 0x04,
			mode = 0xF0,
			fgColor = 0x11223344,
		})
	)
	e(bytes(v, 0x80, 8) == "44 33 22 11 44 33 22 11", bytes(v, 0x80, 8))
	e(bytes(v, 0x90, 8) == "44 33 22 11 44 33 22 11", bytes(v, 0x90, 8))
end)

T("solid fill through a ROP", function(e)
	const v = vram()
	poke(v, 0, { 0xF0, 0x0F })
	CirrusBlt.start(
		v,
		MASK,
		regs({ width = 2, modeExt = 0x04, rop = CirrusBlt.ROP.SRC_OR_DST, fgColor = 0x01 })
	)
	e(bytes(v, 0, 2) == "F1 0F", bytes(v, 0, 2))
end)

T("ROP INVERT ignores the source", function(e)
	const v = vram()
	poke(v, 0x10, { 0x00, 0x5A, 0xFF })
	CirrusBlt.start(
		v,
		MASK,
		regs({ width = 3, srcAddr = 0x80, dstAddr = 0x10, rop = CirrusBlt.ROP.NOTDST })
	)
	e(bytes(v, 0x10, 3) == "FF A5 00", bytes(v, 0x10, 3))
end)

T("ROP XOR combines source and destination", function(e)
	const v = vram()
	poke(v, 0x10, { 0xFF, 0x0F, 0x00 })
	poke(v, 0x80, { 0x0F, 0x0F, 0xAA })
	CirrusBlt.start(
		v,
		MASK,
		regs({ width = 3, srcAddr = 0x80, dstAddr = 0x10, rop = CirrusBlt.ROP.SRC_XOR_DST })
	)
	e(bytes(v, 0x10, 3) == "F0 00 AA", bytes(v, 0x10, 3))
end)

T("ROP table matches the 5446 codes", function(e)
	const d, s = 0xCC, 0xAA
	const want = {
		[0x00] = 0x00,
		[0x05] = 0x88,
		[0x06] = 0xCC,
		[0x09] = 0x22,
		[0x0B] = 0x33,
		[0x0D] = 0xAA,
		[0x0E] = 0xFF,
		[0x50] = 0x44,
		[0x59] = 0x66,
		[0x6D] = 0xEE,
		[0x90] = 0x77,
		[0x95] = 0x99,
		[0xAD] = 0xBB,
		[0xD0] = 0x55,
		[0xD6] = 0xDD,
		[0xDA] = 0x11,
	}
	for rop, value in want do
		const got = CirrusBlt.applyRop(rop, d, s)
		e(got == value, ("rop %02X gave %02X, want %02X"):format(rop, got, value))
	end
	e(CirrusBlt.applyRop(0x42, d, s) == d, "unknown rop leaves the destination")
end)

T("transparent copy skips the key colour at 8 bpp", function(e)
	const v = vram()
	poke(v, 0x10, { 9, 9, 9, 9 })
	poke(v, 0x80, { 1, 7, 2, 7 })
	CirrusBlt.start(
		v,
		MASK,
		regs({ width = 4, srcAddr = 0x80, dstAddr = 0x10, mode = 0x08, transColor = 0x07 })
	)
	e(bytes(v, 0x10, 4) == "01 09 02 09", bytes(v, 0x10, 4))
end)

T("transparent copy compares whole pixels at 16 bpp", function(e)
	const v = vram()
	poke(v, 0x10, { 9, 9, 9, 9, 9, 9 })
	poke(v, 0x80, { 0x34, 0x12, 0x34, 0x00, 0x00, 0x12 })
	CirrusBlt.start(
		v,
		MASK,
		regs({ width = 6, srcAddr = 0x80, dstAddr = 0x10, mode = 0x18, transColor = 0x1234 })
	)
	e(bytes(v, 0x10, 6) == "09 09 34 00 00 12", bytes(v, 0x10, 6))
end)

T("colour expand draws fg for 1 bits and bg for 0 bits", function(e)
	const v = vram()
	poke(v, 0x100, { 0xA5, 0x80 }) -- row 0 (8 px): 10100101, row 1: 1.......
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 8,
			height = 2,
			srcAddr = 0x100,
			dstAddr = 0,
			dstPitch = 16,
			mode = 0x80,
			fgColor = 0xFF,
			bgColor = 0x11,
		})
	)
	e(bytes(v, 0, 8) == "FF 11 FF 11 11 FF 11 FF", bytes(v, 0, 8))
	e(bytes(v, 16, 8) == "FF 11 11 11 11 11 11 11", bytes(v, 16, 8))
end)

T("colour expand packs rows on byte boundaries at 16 bpp", function(e)
	const v = vram()
	-- 10 pixels per row take two bytes per row.
	poke(v, 0x100, { 0x80, 0x40, 0x01, 0x00 })
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 20,
			height = 2,
			srcAddr = 0x100,
			dstPitch = 32,
			mode = 0x90,
			fgColor = 0xBEEF,
			bgColor = 0,
		})
	)
	e(bytes(v, 0, 4) == "EF BE 00 00", bytes(v, 0, 4))
	e(bytes(v, 18, 2) == "EF BE", "pixel 9 of row 0 " .. bytes(v, 18, 2))
	e(bytes(v, 32 + 14, 2) == "EF BE", "pixel 7 of row 1 " .. bytes(v, 46, 2))
end)

T("transparent colour expand leaves 0 bits alone", function(e)
	const v = vram()
	poke(v, 0, { 5, 5, 5, 5 })
	poke(v, 0x100, { 0x50 }) -- 0101
	CirrusBlt.start(
		v,
		MASK,
		regs({ width = 4, srcAddr = 0x100, mode = 0x88, fgColor = 0xEE, bgColor = 0x11 })
	)
	e(bytes(v, 0, 4) == "05 EE 05 EE", bytes(v, 0, 4))
end)

T("colour expand invert flag flips the bits", function(e)
	const v = vram()
	poke(v, 0x100, { 0x50 })
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 4,
			srcAddr = 0x100,
			mode = 0x80,
			modeExt = 0x02,
			fgColor = 0xEE,
			bgColor = 0x11,
		})
	)
	e(bytes(v, 0, 4) == "EE 11 EE 11", "opaque " .. bytes(v, 0, 4))
	poke(v, 0, { 5, 5, 5, 5 })
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 4,
			srcAddr = 0x100,
			mode = 0x88,
			modeExt = 0x02,
			fgColor = 0xEE,
			bgColor = 0x11,
		})
	)
	e(bytes(v, 0, 4) == "11 05 11 05", "transparent " .. bytes(v, 0, 4))
end)

T("colour pattern tiles 8x8 at 8 bpp", function(e)
	const v = vram()
	for y = 0, 7 do
		for x = 0, 7 do
			buffer.writeu8(v, 0x400 + y * 8 + x, y * 16 + x)
		end
	end
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 10,
			height = 9,
			srcAddr = 0x400,
			dstAddr = 0x1000,
			dstPitch = 16,
			mode = 0x40,
		})
	)
	e(bytes(v, 0x1000, 10) == "00 01 02 03 04 05 06 07 00 01", bytes(v, 0x1000, 10))
	e(bytes(v, 0x1000 + 3 * 16, 2) == "30 31", bytes(v, 0x1030, 2))
	e(bytes(v, 0x1000 + 8 * 16, 2) == "00 01", "row 8 wraps " .. bytes(v, 0x1080, 2))
end)

T("colour pattern at 16 bpp uses 16-byte rows", function(e)
	const v = vram()
	for y = 0, 7 do
		for x = 0, 7 do
			buffer.writeu16(v, 0x400 + y * 16 + x * 2, 0x100 * y + x)
		end
	end
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 20,
			height = 2,
			srcAddr = 0x400,
			dstAddr = 0x1000,
			dstPitch = 32,
			mode = 0x50,
		})
	)
	e(buffer.readu16(v, 0x1000 + 9 * 2) == 0x0001, "pixel 9 row 0")
	e(buffer.readu16(v, 0x1020 + 2 * 2) == 0x0102, "pixel 2 row 1")
end)

T("colour-expanded pattern fill", function(e)
	const v = vram()
	poke(v, 0x400, { 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55 })
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 4,
			height = 2,
			srcAddr = 0x400,
			dstPitch = 8,
			mode = 0xC0,
			fgColor = 0xFF,
			bgColor = 0x00,
		})
	)
	e(bytes(v, 0, 4) == "FF 00 FF 00", bytes(v, 0, 4))
	e(bytes(v, 8, 4) == "00 FF 00 FF", bytes(v, 8, 4))
	-- srcAddr & 7 picks the starting pattern row.
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 4,
			srcAddr = 0x401,
			dstAddr = 0x20,
			mode = 0xC0,
			fgColor = 0xFF,
			bgColor = 0x00,
		})
	)
	e(bytes(v, 0x20, 4) == "00 FF 00 FF", "row offset " .. bytes(v, 0x20, 4))
end)

T("system-memory copy takes dword-padded rows", function(e)
	const v = vram()
	const state = CirrusBlt.start(
		v,
		MASK,
		regs({ width = 3, height = 2, dstAddr = 0x10, dstPitch = 8, mode = 0x02 })
	)
	e(state ~= nil, "returns a CpuSource")
	const done = feedAll(state, { 1, 2, 3, 0xEE, 4, 5, 6, 0xEE })
	e(done == true, tostring(done))
	e(bytes(v, 0x10, 4) == "01 02 03 00", bytes(v, 0x10, 4))
	e(bytes(v, 0x18, 4) == "04 05 06 00", bytes(v, 0x18, 4))
end)

T("system-memory colour expand with dword granularity", function(e)
	const v = vram()
	-- 12 pixels need 2 bytes; GR33 bit 0 pads each row to 4.
	const state = CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 12,
			height = 2,
			dstPitch = 16,
			mode = 0x82,
			modeExt = 0x01,
			fgColor = 0x77,
			bgColor = 0x00,
		})
	)
	const done = feedAll(state, { 0x80, 0x10, 0xFF, 0xFF, 0x01, 0x00, 0xFF, 0xFF })
	e(done == true, tostring(done))
	e(bytes(v, 0, 12) == "77 00 00 00 00 00 00 00 00 00 00 77", bytes(v, 0, 12))
	e(bytes(v, 16, 12) == "00 00 00 00 00 00 00 77 00 00 00 00", bytes(v, 16, 12))
end)

T("system-memory colour expand packed rows swallow the closing pad", function(e)
	const v = vram()
	-- 8 pixels, 3 rows: 3 bytes of data, then one pad byte to the dword.
	const state = CirrusBlt.start(
		v,
		MASK,
		regs({ width = 8, height = 3, dstPitch = 8, mode = 0x82, fgColor = 0x77 })
	)
	e(CirrusBlt.feedByte(state, 0x80) == false, "row 0")
	e(CirrusBlt.feedByte(state, 0x40) == false, "row 1")
	e(CirrusBlt.feedByte(state, 0x01) == false, "last row waits for the pad")
	e(bytes(v, 16, 8) == "00 00 00 00 00 00 00 77", bytes(v, 16, 8))
	e(CirrusBlt.feedByte(state, 0xEE) == true, "pad ends the blit")
	e(bytes(v, 8, 2) == "00 77", bytes(v, 8, 2))
end)

T("system-memory colour pattern", function(e)
	const v = vram()
	const state =
		CirrusBlt.start(v, MASK, regs({ width = 9, height = 1, dstAddr = 0x40, mode = 0x42 }))
	const data = {}
	for i = 0, 63 do
		data[#data + 1] = i
	end
	e(feedAll(state, data) == true, "pattern finished")
	e(bytes(v, 0x40, 9) == "00 01 02 03 04 05 06 07 00", bytes(v, 0x40, 9))
end)

T("left clip skips leading pixels and source bits", function(e)
	const v = vram()
	poke(v, 0, { 9, 9, 9, 9, 9, 9 })
	poke(v, 0x100, { 0xF0 })
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 6,
			srcAddr = 0x100,
			mode = 0x80,
			fgColor = 0xFF,
			bgColor = 0x11,
			dstLeftClip = 2,
		})
	)
	e(bytes(v, 0, 6) == "09 09 FF FF 11 11", "expand " .. bytes(v, 0, 6))
	poke(v, 0x400, { 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80 })
	CirrusBlt.start(
		v,
		MASK,
		regs({ width = 8, srcAddr = 0x400, dstAddr = 0x20, mode = 0x50, dstLeftClip = 1 })
	)
	e(bytes(v, 0x20, 8) == "00 00 30 40 50 60 70 80", "16 bpp pattern " .. bytes(v, 0x20, 8))
end)

T("addresses wrap at the end of video memory", function(e)
	const v = vram()
	poke(v, 0x10, { 1, 2, 3, 4 })
	CirrusBlt.start(v, MASK, regs({ width = 4, srcAddr = 0x10, dstAddr = MASK - 1 }))
	e(bytes(v, MASK - 1, 2) == "01 02" and bytes(v, 0, 2) == "03 04", bytes(v, 0, 2))
	CirrusBlt.start(
		v,
		MASK,
		regs({
			width = 4,
			height = 2,
			dstPitch = 4,
			dstAddr = MASK - 3,
			modeExt = 0x04,
			fgColor = 0x5A,
		})
	)
	e(bytes(v, 0, 4) == "5A 5A 5A 5A", "fill wraps " .. bytes(v, 0, 4))
	CirrusBlt.start(v, MASK, regs({ width = 2, srcAddr = SIZE + 0x10, dstAddr = SIZE * 3 + 0x30 }))
	e(bytes(v, 0x30, 2) == "01 02", "high address bits masked " .. bytes(v, 0x30, 2))
end)

T("transparency at 32 bpp and video-to-system blits are ignored", function(e)
	const v = vram()
	poke(v, 0x80, { 1, 2, 3, 4 })
	CirrusBlt.start(v, MASK, regs({ width = 4, srcAddr = 0x80, mode = 0x38 }))
	CirrusBlt.start(v, MASK, regs({ width = 4, srcAddr = 0x80, mode = 0x04 }))
	e(bytes(v, 0, 4) == "00 00 00 00", bytes(v, 0, 4))
end)

return TESTS
