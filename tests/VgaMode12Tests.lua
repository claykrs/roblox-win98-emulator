--!nonstrict
-- VgaMode12Tests.lua -- mode 12h planar register behaviour and VBE banked window.
--
-- Deliberately not added to tools/run.lua yet; the lead wires the suite.

const Memory = require("../core/Memory")
const Vga = require("../core/Vga")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function fresh()
	return Vga.new(Memory.new(16 * 1024 * 1024))
end

local function writeSeq(vga, index, value)
	vga:out8(0x3C4, index)
	vga:out8(0x3C5, value)
end

local function writeGfx(vga, index, value)
	vga:out8(0x3CE, index)
	vga:out8(0x3CF, value)
end

local function writeCrtc(vga, index, value)
	vga:out8(0x3D4, index)
	vga:out8(0x3D5, value)
end

local function writeAttr(vga, index, value)
	-- Bit 5 keeps the attribute-controller video output enabled.
	vga:out8(0x3C0, bit32.bor(index, 0x20))
	vga:out8(0x3C0, value)
end

local function writePlane(vga, plane, offset, value)
	writeSeq(vga, 2, bit32.lshift(1, plane))
	vga:write8(0xA0000 + offset, value)
	writeSeq(vga, 2, 0x0F)
end

local function readPlane(vga, plane, offset)
	writeGfx(vga, 4, plane)
	return vga:read8(0xA0000 + offset)
end

local function pixelRGBA(pixels, x, y, width)
	const offset = (y * width + x) * 4
	return buffer.readu8(pixels, offset),
		buffer.readu8(pixels, offset + 1),
		buffer.readu8(pixels, offset + 2),
		buffer.readu8(pixels, offset + 3)
end

local function expectPixel(expect, pixels, x, y, width, red, green, blue, label)
	const r, g, b, a = pixelRGBA(pixels, x, y, width)
	expect(
		r == red and g == green and b == blue and a == 255,
		("%s got %d,%d,%d,%d"):format(label, r, g, b, a)
	)
end

local function writeVbeReg(vga, index, value)
	vga:out16(0x1CE, index)
	vga:out16(0x1CF, value)
end

local function readVbeReg(vga, index)
	vga:out16(0x1CE, index)
	return vga:in16(0x1CF)
end

local function setVbe(vga, width, height, bpp, flags)
	writeVbeReg(vga, Vga.VBE_DISPI_INDEX_XRES, width)
	writeVbeReg(vga, Vga.VBE_DISPI_INDEX_YRES, height)
	writeVbeReg(vga, Vga.VBE_DISPI_INDEX_BPP, bpp)
	writeVbeReg(vga, Vga.VBE_DISPI_INDEX_ENABLE, flags or 0x41)
end

T("mode12_geometry_and_register_defaults", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	expect(vga:width() == 640 and vga:height() == 480, "geometry")
	const info = vga:modeInfo()
	expect(info.kind == "planar" and info.bitsPerPixel == 4, "mode info")
	expect(info.rowBytes == 80, "row bytes " .. tostring(info.rowBytes))

	expect(vga:readSeq(2) == 0x0F, "map mask")
	expect(vga:readSeq(4) == 0x06, "sequencer memory mode")
	expect(not vga:isChain4(), "chain-4 unexpectedly enabled")
	expect(not vga:isOddEven(), "odd/even unexpectedly enabled")
	expect(vga:readGfx(5) == 0x00, "graphics mode")
	expect(vga:readGfx(8) == 0xFF, "bit mask")
	expect(vga:readAttr(0x10) == 0x01, "attribute mode")
	expect(vga:readAttr(0x12) == 0x0F, "plane enable")
	expect(vga:readAttr(0x14) == 0x00, "colour select")
	expect(vga:readAttr(5) == 0x05, "palette entry 5")
	expect(vga:readAttr(6) == 0x14, "palette entry 6 is brown")
	expect(vga:readAttr(7) == 0x07, "palette entry 7")
	expect(vga:readAttr(8) == 0x38 and vga:readAttr(15) == 0x3F, "bright palette entries")

	local red, green, blue = vga:paletteColor(0x14)
	expect(red == 170 and green == 85 and blue == 0, "brown DAC expansion")
	red, green, blue = vga:paletteColor(0x38)
	expect(red == 85 and green == 85 and blue == 85, "dark grey DAC expansion")
	red, green, blue = vga:paletteColor(0x3F)
	expect(red == 255 and green == 255 and blue == 255, "white DAC expansion")

	const initial = vga:consumeDirty()
	expect(initial ~= nil and initial.width == 640 and initial.height == 480, "set-mode dirty")
	const pixels = vga:snapshotRGBA()
	expect(buffer.len(pixels) == 640 * 480 * 4, "RGBA size")
end)

T("mode12_detected_from_guest_ports", function(expect)
	const vga = fresh()
	-- SeaVGABIOS programs controllers through the I/O ports rather than calling
	-- setMode. Reproduce the mode 12h register writes that matter to detection.
	writeCrtc(vga, 0x11, 0x0C) -- unlock CRTC 0..7
	writeSeq(vga, 1, 0x01)
	writeSeq(vga, 2, 0x0F)
	writeSeq(vga, 4, 0x06)
	writeGfx(vga, 5, 0x00)
	writeGfx(vga, 6, 0x05)
	writeGfx(vga, 8, 0xFF)
	writeAttr(vga, 0x10, 0x01)
	writeAttr(vga, 0x12, 0x0F)
	writeCrtc(vga, 0x01, 0x4F)
	writeCrtc(vga, 0x07, 0x3E)
	writeCrtc(vga, 0x09, 0x40)
	writeCrtc(vga, 0x12, 0xDF)
	writeCrtc(vga, 0x13, 0x28)
	writeCrtc(vga, 0x14, 0x00) -- byte addressing
	writeCrtc(vga, 0x17, 0xE3)
	writeCrtc(vga, 0x11, 0x8C) -- restore write protect

	expect(not vga:isTextMode(), "guest mode 12 still text")
	expect(vga:width() == 640 and vga:height() == 480, "guest mode 12 geometry")
	expect(vga:mode() == 0x12, "guest mode 12 number")
	expect(vga:modeInfo().kind == "planar", "guest mode 12 kind")
	expect(vga:modeInfo().rowBytes == 80, "guest mode 12 row bytes")
	vga:consumeDirty()
	vga:write8(0xA0000, 0xFF)
	const pixels = vga:snapshotRGBA()
	expect(buffer.len(pixels) == 640 * 480 * 4, "guest mode 12 RGBA size")
	expectPixel(expect, pixels, 0, 0, 640, 255, 255, 255, "guest mode 12 pixel")
end)

-- Unchained 256-colour (mode X, the Win9x 320x400 boot logo): pixel x is
-- plane x & 3 at byte x >> 2, not four-bit planar.
T("unchained_256_colour_renders_mode_x", function(expect)
	const vga = fresh()
	writeCrtc(vga, 0x11, 0x0C)
	writeSeq(vga, 1, 0x01)
	writeSeq(vga, 2, 0x0F)
	writeSeq(vga, 4, 0x06) -- chain-4 off
	writeGfx(vga, 5, 0x40)
	writeGfx(vga, 6, 0x05)
	writeGfx(vga, 8, 0xFF)
	writeAttr(vga, 0x10, 0x41)
	writeAttr(vga, 0x12, 0x0F)
	writeCrtc(vga, 0x01, 0x4F)
	writeCrtc(vga, 0x07, 0x1F)
	writeCrtc(vga, 0x09, 0x40) -- no scan doubling: 400 lines
	writeCrtc(vga, 0x12, 0x8F)
	writeCrtc(vga, 0x13, 0x28)
	writeCrtc(vga, 0x14, 0x00)
	writeCrtc(vga, 0x17, 0xE3) -- byte mode
	writeCrtc(vga, 0x11, 0x8E)

	expect(vga:width() == 320 and vga:height() == 400, "mode X geometry")
	expect(not vga:isChain4(), "mode X unchained")
	writePlane(vga, 1, 0, 0x0F)
	writePlane(vga, 2, 1, 0x0F)
	writePlane(vga, 0, 80, 0x0F)
	const pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 320, 0, 0, 0, "mode X pixel 0")
	expectPixel(expect, pixels, 1, 0, 320, 255, 255, 255, "mode X pixel 1 (plane 1)")
	expectPixel(expect, pixels, 6, 0, 320, 255, 255, 255, "mode X pixel 6 (plane 2 byte 1)")
	expectPixel(expect, pixels, 0, 1, 320, 255, 255, 255, "mode X row 1 (byte 80)")
end)

T("mode13_detected_from_guest_ports", function(expect)
	const vga = fresh()
	writeCrtc(vga, 0x11, 0x0C)
	writeSeq(vga, 1, 0x01)
	writeSeq(vga, 2, 0x0F)
	writeSeq(vga, 4, 0x0E) -- chain-4
	writeGfx(vga, 5, 0x40) -- 256-colour shift
	writeGfx(vga, 6, 0x05)
	writeGfx(vga, 8, 0xFF)
	writeAttr(vga, 0x10, 0x41)
	writeAttr(vga, 0x12, 0x0F)
	writeCrtc(vga, 0x01, 0x4F)
	writeCrtc(vga, 0x07, 0x1F)
	writeCrtc(vga, 0x09, 0x41)
	writeCrtc(vga, 0x12, 0x8F)
	writeCrtc(vga, 0x13, 0x28)
	writeCrtc(vga, 0x14, 0x40) -- doubleword addressing
	writeCrtc(vga, 0x17, 0xA3)
	writeCrtc(vga, 0x11, 0x8E)

	expect(not vga:isTextMode(), "guest mode 13 still text")
	expect(vga:width() == 320 and vga:height() == 200, "guest mode 13 geometry")
	expect(vga:mode() == 0x13, "guest mode 13 number")
	expect(vga:isChain4(), "guest mode 13 chain-4")
	vga:consumeDirty()
	vga:write8(0xA0000, 0x0F)
	const pixels = vga:snapshotRGBA()
	expect(buffer.len(pixels) == 320 * 200 * 4, "guest mode 13 RGBA size")
	expectPixel(expect, pixels, 0, 0, 320, 255, 255, 255, "guest mode 13 pixel")

	-- Switching the graphics/alpha bits back reports text mode again.
	writeGfx(vga, 6, 0x0E)
	writeAttr(vga, 0x10, 0x0C)
	expect(vga:isTextMode(), "guest text mode not detected")
	expect(vga:width() == 640 and vga:height() == 400, "guest text geometry")
end)

T("text_font_loading_does_not_switch_mode", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x03), "mode 3 rejected")
	-- SeaVGABIOS get_font_access: plane 2 window at A0000 with alpha enabled.
	writeSeq(vga, 0, 0x01)
	writeSeq(vga, 2, 0x04)
	writeSeq(vga, 4, 0x07)
	writeSeq(vga, 0, 0x03)
	writeGfx(vga, 4, 0x02)
	writeGfx(vga, 5, 0x00)
	writeGfx(vga, 6, 0x04)
	expect(vga:isTextMode(), "font access flipped to graphics")
	vga:write8(0xA0000, 0x5A)
	expect(readPlane(vga, 2, 0) == 0x5A, "font byte not written to plane 2")

	-- release_font_access restores the text register set.
	writeSeq(vga, 2, 0x03)
	writeSeq(vga, 4, 0x02)
	writeGfx(vga, 6, 0x0E)
	writeGfx(vga, 5, 0x10)
	expect(vga:isTextMode(), "text mode lost after font load")
	expect(vga:width() == 640 and vga:height() == 400, "text geometry changed")
end)

T("crtc_write_protect", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	-- Mode 12h leaves CRTC 0x11 bit 7 set, protecting registers 0..7.
	const before = vga:readCrtc(0x01)
	writeCrtc(vga, 0x01, 0x00)
	expect(vga:readCrtc(0x01) == before, "protected CRTC write ignored")
	writeCrtc(vga, 0x11, 0x0C)
	writeCrtc(vga, 0x01, 0x00)
	expect(vga:readCrtc(0x01) == 0x00, "unlocked CRTC write accepted")
end)

T("dac_read_state_and_6bit_expansion", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")

	vga:out8(0x3C8, 2)
	vga:out8(0x3C9, 0x3F)
	vga:out8(0x3C9, 0x15)
	vga:out8(0x3C9, 0x00)
	expect(vga:in8(0x3C7) == 0x00, "DAC write state")
	local red, green, blue = vga:paletteColor(2)
	expect(red == 255 and green == 85 and blue == 0, "6-bit DAC expansion")

	vga:out8(0x3C7, 2)
	expect(vga:in8(0x3C7) == 0x03, "DAC read state")
	expect(vga:in8(0x3C9) == 0x3F, "DAC red component")
	expect(vga:in8(0x3C9) == 0x15, "DAC green component")
	expect(vga:in8(0x3C9) == 0x00, "DAC blue component")
	expect(vga:in8(0x3C9) == 0x00, "DAC read index advanced")
end)

T("mode12_plane_writes_palette_and_rows", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	vga:consumeDirty()

	-- One pixel per plane at byte zero: bits 7, 6, 5, 4 select colours 1, 2,
	-- 4 and 8 respectively.
	writePlane(vga, 0, 0, 0x80)
	writePlane(vga, 1, 0, 0x40)
	writePlane(vga, 2, 0, 0x20)
	writePlane(vga, 3, 0, 0x10)

	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 0, 0, 170, "plane 0 blue")
	expectPixel(expect, pixels, 1, 0, 640, 0, 170, 0, "plane 1 green")
	expectPixel(expect, pixels, 2, 0, 640, 170, 0, 0, "plane 2 red")
	expectPixel(expect, pixels, 3, 0, 640, 85, 85, 85, "plane 3 dark grey")
	expectPixel(expect, pixels, 4, 0, 640, 0, 0, 0, "unwritten pixel")

	-- A byte on the next scanline uses CRTC offset 0x13 (80 bytes).
	writeSeq(vga, 2, 0x0F)
	vga:write8(0xA0000 + 80, 0xFF)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 1, 640, 255, 255, 255, "row 1 white")
	expectPixel(expect, pixels, 7, 1, 640, 255, 255, 255, "row 1 last bit")
	expectPixel(expect, pixels, 0, 0, 640, 0, 0, 170, "row 0 preserved")

	-- Partial-region conversion writes only the requested rectangle.
	vga:snapshotRegionRGBA(0, 1, 8, 1)
	expectPixel(expect, pixels, 0, 1, 640, 255, 255, 255, "region row 1")
	expectPixel(expect, pixels, 8, 1, 640, 0, 0, 0, "region leaves byte 1 alone")
	expectPixel(expect, pixels, 0, 2, 640, 0, 0, 0, "region leaves row 2 alone")
end)

T("mode12_bit_mask_uses_latches", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	expect(vga:read8(0xA0000) == 0, "initial latch")

	-- Low nibble only; the high nibble comes from the zero latches.
	writeGfx(vga, 8, 0x0F)
	vga:write8(0xA0000, 0xFF)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 0, 0, 0, "mask leaves pixel 0")
	expectPixel(expect, pixels, 4, 0, 640, 255, 255, 255, "mask sets pixel 4")

	-- No read in between: hardware still holds zero latches, so the high
	-- nibble comes from the latches rather than the just-written destination.
	writeGfx(vga, 8, 0xF0)
	vga:write8(0xA0000, 0xFF)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 255, 255, 255, "high nibble set")
	expectPixel(expect, pixels, 4, 0, 640, 0, 0, 0, "low nibble from latch")

	-- Refresh the latches and check that a zero source preserves the high
	-- nibble while masking the low nibble.
	writeGfx(vga, 8, 0x0F)
	expect(vga:read8(0xA0000) == 0xF0, "latch 0xF0")
	vga:write8(0xA0000, 0x00)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 255, 255, 255, "latch keeps pixel 0")
	expectPixel(expect, pixels, 4, 0, 640, 0, 0, 0, "source zero clears pixel 4")
end)

T("mode12_set_reset_and_logical_ops", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	vga:consumeDirty()

	-- Set/reset planes 0 and 2; CPU data is ignored.
	writeGfx(vga, 0, 0x05)
	writeGfx(vga, 1, 0x0F)
	writeGfx(vga, 3, 0x00)
	vga:write8(0xA0000, 0x00)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 170, 0, 170, "set/reset magenta")

	-- Write 0xAA into all planes, latch it, then AND with set/reset enabled.
	writeGfx(vga, 1, 0x00)
	vga:write8(0xA0001, 0xAA)
	expect(vga:read8(0xA0001) == 0xAA, "latch 0xAA")
	writeGfx(vga, 0, 0x0F)
	writeGfx(vga, 1, 0x0F)
	writeGfx(vga, 3, 0x08) -- logical AND
	vga:write8(0xA0001, 0x00)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 8, 0, 640, 255, 255, 255, "AND keeps bit 7")
	expectPixel(expect, pixels, 9, 0, 640, 0, 0, 0, "AND clears bit 6")
	expectPixel(expect, pixels, 10, 0, 640, 255, 255, 255, "AND keeps bit 5")

	-- Data rotate right by one moves bit 7 to bit 6.
	writeGfx(vga, 1, 0x00)
	writeGfx(vga, 3, 0x01)
	vga:write8(0xA0002, 0x80)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 16, 0, 640, 0, 0, 0, "rotate leaves bit 7 clear")
	expectPixel(expect, pixels, 17, 0, 640, 255, 255, 255, "rotate moves bit 7 to bit 6")
end)

T("mode12_write_modes_2_and_3", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	vga:read8(0xA0000)

	-- Write mode 2 expands host bits 0..3 into planes 0..3. Set/reset must be
	-- ignored in this mode.
	writeGfx(vga, 5, 0x02)
	writeGfx(vga, 0, 0x0F)
	writeGfx(vga, 1, 0x0F)
	vga:write8(0xA0000, 0x05)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 170, 0, 170, "write mode 2 magenta")
	vga:write8(0xA0001, 0x02)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 8, 0, 640, 0, 170, 0, "write mode 2 ignores set/reset")

	-- Write mode 2 still runs the logical operation against the latches.
	writeGfx(vga, 5, 0x00)
	writeGfx(vga, 1, 0x00)
	writeGfx(vga, 3, 0x00)
	vga:write8(0xA0002, 0x0F)
	expect(vga:read8(0xA0002) == 0x0F, "latch 0x0F")
	writeGfx(vga, 5, 0x02)
	writeGfx(vga, 3, 0x10) -- logical OR
	vga:write8(0xA0002, 0x01)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 16, 0, 640, 0, 0, 170, "write mode 2 OR plane 0")
	expectPixel(expect, pixels, 20, 0, 640, 255, 255, 255, "write mode 2 OR latch bits")

	-- Write mode 3 uses set/reset regardless of Enable Set/Reset and takes
	-- preserved bits from the latches.
	writeGfx(vga, 5, 0x00)
	writeGfx(vga, 3, 0x00)
	vga:write8(0xA0003, 0x00)
	expect(vga:read8(0xA0003) == 0, "zero latch")
	writeGfx(vga, 0, 0x0A) -- planes 1 and 3
	writeGfx(vga, 1, 0x00) -- must be ignored in mode 3
	writeGfx(vga, 5, 0x03)
	writeGfx(vga, 8, 0xFF)
	vga:write8(0xA0003, 0x0F)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 24, 0, 640, 0, 0, 0, "write mode 3 latch stays black")
	expectPixel(expect, pixels, 28, 0, 640, 85, 255, 85, "write mode 3 bright green")

	-- A second mode-3 write must preserve the latch bits, not the previous
	-- destination bits. Latches are still zero because no read happened.
	writeGfx(vga, 8, 0xF0)
	vga:write8(0xA0003, 0xFF)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 24, 0, 640, 85, 255, 85, "mode 3 high nibble set")
	expectPixel(expect, pixels, 28, 0, 640, 0, 0, 0, "mode 3 low nibble from latch")

	-- Write mode 3 rotates the CPU byte before it becomes the mask.
	writeGfx(vga, 0, 0x0F)
	writeGfx(vga, 3, 0x01)
	writeGfx(vga, 8, 0xFF)
	vga:write8(0xA0004, 0x80) -- rotated to 0x40: bit 6, not bit 7
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 32, 0, 640, 0, 0, 0, "mode 3 rotate clears bit 7")
	expectPixel(expect, pixels, 33, 0, 640, 255, 255, 255, "mode 3 rotate sets bit 6")

	-- Write mode 2 uses the unrotated low nibble (0x01 selects plane 0).
	writeGfx(vga, 5, 0x02)
	writeGfx(vga, 3, 0x01)
	vga:write8(0xA0005, 0x01)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 40, 0, 640, 0, 0, 170, "mode 2 ignores rotate")

	-- Write mode 3 still runs the logical operation (Bochs/QEMU behaviour).
	-- The latches are still zero, so AND with set/reset produces no pixels.
	writeGfx(vga, 5, 0x03)
	writeGfx(vga, 3, 0x08)
	writeGfx(vga, 8, 0xFF)
	vga:write8(0xA0006, 0xFF)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 48, 0, 640, 0, 0, 0, "mode 3 AND with zero latch")
end)

T("mode12_read_mode_0_and_1", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")

	writePlane(vga, 0, 0, 0xAA)
	writePlane(vga, 1, 0, 0xCC)
	writePlane(vga, 2, 0, 0x00)
	writePlane(vga, 3, 0, 0x00)

	expect(readPlane(vga, 0, 0) == 0xAA, "read map 0")
	expect(readPlane(vga, 1, 0) == 0xCC, "read map 1")
	expect(readPlane(vga, 2, 0) == 0x00, "read map 2")
	expect(readPlane(vga, 3, 0) == 0x00, "read map 3")

	-- Read mode 1: colour compare with all planes considered.
	writeGfx(vga, 5, 0x08)
	writeGfx(vga, 2, 0x00)
	writeGfx(vga, 7, 0x0F)
	expect(vga:read8(0xA0000) == 0x11, "colour compare 0x11")

	-- Compare only planes 2 and 3; both are zero so every pixel matches.
	writeGfx(vga, 7, 0x0C)
	expect(vga:read8(0xA0000) == 0xFF, "colour compare plane mask")

	-- Read mode 0 latches all four planes, and write mode 1 copies them.
	writeGfx(vga, 5, 0x00)
	writePlane(vga, 0, 1, 0x12)
	writePlane(vga, 1, 1, 0x34)
	writePlane(vga, 2, 1, 0x56)
	writePlane(vga, 3, 1, 0x78)
	vga:read8(0xA0001)
	writeGfx(vga, 5, 0x01) -- write mode 1
	vga:write8(0xA0002, 0x00)
	expect(readPlane(vga, 0, 2) == 0x12, "write mode 1 plane 0")
	expect(readPlane(vga, 1, 2) == 0x34, "write mode 1 plane 1")
	expect(readPlane(vga, 2, 2) == 0x56, "write mode 1 plane 2")
	expect(readPlane(vga, 3, 2) == 0x78, "write mode 1 plane 3")
end)

T("crtc_latch_readback_alias", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	writePlane(vga, 0, 0, 0x12)
	writePlane(vga, 1, 0, 0x34)
	writePlane(vga, 2, 0, 0x56)
	writePlane(vga, 3, 0, 0x78)
	vga:read8(0xA0000) -- load all four latches

	writeGfx(vga, 4, 2)
	vga:out8(0x3D4, 0x22)
	expect(vga:in8(0x3D5) == 0x56, "CRTC 0x22 latch readback")
	expect(vga:readCrtc(0x22) == 0x56, "readCrtc latch alias")
	writeGfx(vga, 4, 3)
	expect(vga:in8(0x3D5) == 0x78, "latch alias follows read map")
end)

T("mode12_odd_even_host_addressing", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	-- Clear O/E Disable (bit 2) while keeping extended memory and chain-4 off.
	writeSeq(vga, 4, 0x02)
	expect(vga:isOddEven(), "odd/even mode not enabled")

	-- Even host addresses touch planes 0/2, odd addresses planes 1/3, and the
	-- A0 bit is not part of the plane byte address.
	vga:write8(0xA0002, 0xAA)
	vga:write8(0xA0003, 0xCC)
	expect(vga:read8(0xA0002) == 0xAA, "even read plane 0")
	expect(vga:read8(0xA0003) == 0xCC, "odd read plane 1")
	writeGfx(vga, 4, 2)
	expect(vga:read8(0xA0002) == 0xAA, "even read plane 2")
	expect(vga:read8(0xA0003) == 0xCC, "odd read plane 3")

	-- Writing only one group leaves the other plane group untouched.
	writeSeq(vga, 2, 0x0F)
	writeGfx(vga, 4, 0)
	writeGfx(vga, 5, 0x00)
	vga:write8(0xA0002, 0x00)
	expect(readPlane(vga, 0, 2) == 0x00, "even byte clears plane 0")
	expect(readPlane(vga, 2, 2) == 0x00, "even byte clears plane 2")
	expect(readPlane(vga, 1, 3) == 0xCC, "odd plane 1 preserved")
	expect(readPlane(vga, 3, 3) == 0xCC, "odd plane 3 preserved")
end)

T("mode12_crtc_start_and_offset", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")

	-- 160 bytes per plane row.
	writeCrtc(vga, 0x13, 80)
	vga:write8(0xA0000 + 2 * 160 + 3, 0xFF)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 24, 2, 640, 255, 255, 255, "offset row pixel")
	expectPixel(expect, pixels, 0, 2, 640, 0, 0, 0, "offset row starts black")

	-- Start address 0x0140. Mode 12h is CRTC byte-address mode, so this is a
	-- 0x0140-byte offset within each plane (not a word offset like text mode).
	writeCrtc(vga, 0x0C, 0x01)
	writeCrtc(vga, 0x0D, 0x40)
	vga:write8(0xA0000 + 0x140 + 3, 0xFF)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 24, 0, 640, 255, 255, 255, "start address pan")

	-- Dirty rectangles use the same byte-unit start address.
	vga:consumeDirty()
	vga:write8(0xA0000 + 0x140 + 5 * 160 + 2, 0xFF)
	const rect = vga:consumeDirty()
	expect(rect ~= nil, "panned write not dirty")
	if rect then
		expect(rect.x == 16 and rect.y == 5, ("panned rect at %d,%d"):format(rect.x, rect.y))
		expect(rect.width == 8 and rect.height == 1, "panned rect size")
	end
end)

T("mode12_dirty_rects_and_region_snapshot", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	local initial = vga:consumeDirty()
	expect(initial ~= nil and initial.width == 640 and initial.height == 480, "initial dirty")

	vga:write8(0xA0000, 0xFF)
	local rect = vga:consumeDirty()
	expect(rect ~= nil, "byte write not dirty")
	if rect then
		expect(rect.x == 0 and rect.y == 0, ("byte rect at %d,%d"):format(rect.x, rect.y))
		expect(rect.width == 8 and rect.height == 1, "byte rect size")
	end

	vga:write8(0xA0000 + 10 * 80 + 5, 0xFF)
	rect = vga:consumeDirty()
	expect(rect ~= nil, "row write not dirty")
	if rect then
		expect(rect.x == 40 and rect.y == 10, ("row rect at %d,%d"):format(rect.x, rect.y))
		expect(rect.width == 8 and rect.height == 1, "row rect size")
	end

	-- Union of a byte at the end of row 0 and a byte at the start of row 1.
	vga:write8(0xA0000 + 79, 0xFF)
	vga:write8(0xA0000 + 80, 0xFF)
	rect = vga:consumeDirty()
	expect(rect ~= nil, "row-crossing write not dirty")
	if rect then
		expect(rect.x == 0 and rect.y == 0, "union origin")
		expect(rect.width == 640 and rect.height == 2, "union size")
	end

	-- DAC writes invalidate the whole frame.
	vga:out8(0x3C8, 1)
	vga:out8(0x3C9, 0x3F)
	vga:out8(0x3C9, 0x00)
	vga:out8(0x3C9, 0x00)
	rect = vga:consumeDirty()
	expect(rect ~= nil and rect.width == 640 and rect.height == 480, "palette dirty")

	-- Full snapshot, then a partial region must leave pixels outside the
	-- rectangle at their previous values.
	vga:snapshotRGBA()
	vga:write8(0xA0000 + 20 * 80, 0xFF)
	vga:consumeDirty()
	const pixels = vga:snapshotRegionRGBA(0, 20, 8, 1)
	expectPixel(expect, pixels, 0, 20, 640, 255, 255, 255, "region written")
	expectPixel(expect, pixels, 8, 20, 640, 0, 0, 0, "outside region untouched")
	expectPixel(expect, pixels, 0, 19, 640, 0, 0, 0, "previous row untouched")
end)

T("mode12_fill_helpers", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	vga:fillRect(0, 0, 8, 8, 1)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 0, 0, 170, "fillRect blue")
	expectPixel(expect, pixels, 8, 0, 640, 0, 0, 0, "fillRect stops at byte edge")

	vga:fillTestPattern()
	pixels = vga:snapshotRGBA()
	expect(buffer.len(pixels) == 640 * 480 * 4, "test pattern RGBA size")
	expectPixel(expect, pixels, 0, 0, 640, 255, 255, 255, "test pattern border")
	expectPixel(expect, pixels, 10, 100, 640, 0, 0, 0, "test pattern colour bar 0")
	expectPixel(expect, pixels, 40, 100, 640, 0, 0, 170, "test pattern colour bar 1")
end)

T("mode3_text_regression", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x03), "mode 3 rejected")
	expect(vga:isTextMode(), "mode 3 not text")
	expect(vga:width() == 640 and vga:height() == 400, "text geometry")
	vga:writeText(0, 0, "R", 0x0F)
	expect(vga.mem:read8(0xB8000) == string.byte("R"), "text cell")
	local pixels = vga:snapshotRGBA()
	expect(buffer.len(pixels) == 640 * 400 * 4, "text RGBA size")
	-- 'R' row 1 is 0x3C; the renderer converts one glyph row into two scanlines.
	expectPixel(expect, pixels, 2, 2, 640, 255, 255, 255, "text foreground")
	expectPixel(expect, pixels, 0, 2, 640, 0, 0, 0, "text background")

	-- Text-mode CRTC start addresses are in words (2 bytes).
	vga.mem:write8(0xB9000, string.byte("A"))
	vga.mem:write8(0xB9001, 0x0F)
	writeCrtc(vga, 0x0C, 0x08)
	writeCrtc(vga, 0x0D, 0x00)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 3, 2, 640, 255, 255, 255, "text start address")
end)

-- Repaints what consumeDirtyRects reports, then compares with a full redraw.
local function expectDirtyComplete(expect, vga, label)
	const width, height = vga:width(), vga:height()
	for _, rect in vga:consumeDirtyRects() do
		vga:snapshotRegionRGBA(rect.x, rect.y, rect.width, rect.height)
	end
	const partial = buffer.tostring(vga.rgba)
	const full = buffer.tostring(vga:snapshotRGBA())
	expect(#full == width * height * 4 and partial == full, label .. ": a change was not marked")
end

-- Mode 0Dh (320x200x16) as the VGA BIOS programs it, 44 bytes per row.
local function setModeD(vga)
	vga:setMode(0x12)
	writeSeq(vga, 1, 0x09)
	writeCrtc(vga, 0x11, 0x0E)
	for index, value in { 0x2D, 0x27, 0x28, 0x90, 0x2B, 0x80, 0xBF, 0x1F, 0x00, 0xC0 } do
		writeCrtc(vga, index - 1, value)
	end
	writeCrtc(vga, 0x12, 0x8F)
	writeCrtc(vga, 0x13, 22)
end

local function setCga(vga, high)
	vga:setMode(0x12)
	writeCrtc(vga, 0x11, 0x0E)
	writeCrtc(vga, 0x01, if high then 0x4F else 0x27)
	writeCrtc(vga, 0x07, 0x1F)
	writeCrtc(vga, 0x09, 0xC1)
	writeCrtc(vga, 0x12, 0x8F)
	writeCrtc(vga, 0x13, if high then 0x28 else 0x14)
	writeCrtc(vga, 0x17, if high then 0xC2 else 0xA2)
	writeSeq(vga, 4, if high then 0x06 else 0x02)
	writeGfx(vga, 5, if high then 0x00 else 0x30)
	writeGfx(vga, 6, if high then 0x0D else 0x0F)
end

T("pel_panning_planar", function(expect)
	const vga = fresh()
	setModeD(vga)
	expect(vga:mode() == 0x0D, "mode 0Dh")
	vga:write8(0xA0000, 0x10) -- pixel 3
	vga:write8(0xA0000 + 40, 0x80) -- pixel 320: first one past the right edge
	writeAttr(vga, 0x13, 3)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 320, 255, 255, 255, "panned to the left edge")
	expectPixel(expect, pixels, 317, 0, 320, 255, 255, 255, "hidden byte comes in on the right")
	expectPixel(expect, pixels, 316, 0, 320, 0, 0, 0, "only one pixel of it")
	expectPixel(expect, pixels, 0, 1, 320, 0, 0, 0, "next line untouched")
	for _, offset in { 1, 39, 40, 41, 43, 44, 84, 199 * 44 + 40, 65535 } do
		vga:write8(0xA0000 + offset, 0xA5)
		expectDirtyComplete(expect, vga, "panned write at " .. offset)
	end
	-- A pitch of exactly one screen: the byte after a line starts the next.
	writeCrtc(vga, 0x13, 20)
	vga:snapshotRGBA()
	vga:consumeDirtyRects()
	for _, offset in { 40, 80, 81, 8000 } do
		vga:write8(0xA0000 + offset, 0x81)
		expectDirtyComplete(expect, vga, "panned write at a line start, " .. offset)
	end
	writeCrtc(vga, 0x08, 0x20)
	writeAttr(vga, 0x13, 0)
	vga:write8(0xA0001, 0xFF)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 320, 255, 255, 255, "byte panning")
end)

T("pel_panning_256_colours", function(expect)
	const vga = fresh()
	vga:setMode(0x13)
	vga:write8(0xA0002, 0x0F)
	writeAttr(vga, 0x13, 4)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 320, 255, 255, 255, "mode 13h panned by two pixels")
	vga:consumeDirtyRects()
	for _, offset in { 1, 319, 320, 321, 322, 63999, 64000, 64001, 64002 } do
		vga:write8(0xA0000 + offset, 0x0E)
		expectDirtyComplete(expect, vga, "mode 13h panned write at " .. offset)
	end
	writeSeq(vga, 4, 0x06)
	writeCrtc(vga, 0x14, 0x00)
	writeCrtc(vga, 0x17, 0xE3)
	writeSeq(vga, 2, 0x04)
	vga:write8(0xA0000 + 80, 0x04)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 1, 320, 170, 0, 0, "mode X panned by two pixels")
	vga:consumeDirtyRects()
	vga:write8(0xA0000 + 160, 0x04)
	expectDirtyComplete(expect, vga, "mode X panned write")
end)

T("line_compare_split_screen", function(expect)
	const vga = fresh()
	setModeD(vga)
	writeCrtc(vga, 0x0C, 0x20) -- playfield at 2000h
	writeCrtc(vga, 0x18, 0x3F) -- scanline 319 is the last of the playfield
	writeCrtc(vga, 0x09, 0x80)
	writeAttr(vga, 0x13, 2)
	vga:write8(0xA0000, 0xFF)
	vga:write8(0xA2000, 0x20)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 320, 255, 255, 255, "playfield, panned")
	expectPixel(expect, pixels, 1, 0, 320, 0, 0, 0, "playfield background")
	expectPixel(expect, pixels, 0, 159, 320, 0, 0, 0, "last playfield row")
	expectPixel(expect, pixels, 0, 160, 320, 255, 255, 255, "status bar starts at address 0")
	expectPixel(expect, pixels, 6, 160, 320, 0, 0, 0, "status bar pans too")
	writeAttr(vga, 0x10, 0x21)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 7, 160, 320, 255, 255, 255, "status bar held still")
	expectPixel(expect, pixels, 0, 0, 320, 255, 255, 255, "playfield still panned")
	vga:consumeDirtyRects()
	for _, offset in { 1, 39 * 44 + 39, 40 * 44, 0x2000 + 159 * 44 + 40, 0x2000 + 160 * 44 } do
		vga:write8(0xA0000 + offset, 0x3C)
		expectDirtyComplete(expect, vga, "split write at " .. offset)
	end
	const label = "row below the split shows the row it is"
	vga:write8(0xA0000 + 5 * 44 + 2, 0xFF)
	expectPixel(expect, vga:snapshotRGBA(), 16, 165, 320, 255, 255, 255, label)
end)

T("cga_graphics_modes", function(expect)
	const vga = fresh()
	setCga(vga, false)
	expect(vga:mode() == 0x04 and vga:modeInfo().kind == "cga", "mode 4")
	expect(vga:width() == 320 and vga:height() == 200, "mode 4 geometry")
	expect(not vga:isTextMode(), "mode 4 is not text")
	vga:snapshotRGBA()
	vga:consumeDirtyRects()
	expect(#vga:consumeDirtyRects() == 0, "nothing changed")
	vga.mem:write8(0xB8000, 0x1B) -- pixels 0 1 2 3
	vga.mem:write8(0xBA000 + 80 + 79, 0x02) -- last pixel of line 3
	const rects = vga:consumeDirtyRects()
	expect(#rects == 1 and rects[1].y == 0 and rects[1].height == 4, "changed lines marked")
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 320, 0, 0, 0, "colour 0")
	expectPixel(expect, pixels, 1, 0, 320, 0, 0, 170, "colour 1")
	expectPixel(expect, pixels, 2, 0, 320, 0, 170, 0, "colour 2")
	expectPixel(expect, pixels, 3, 0, 320, 0, 170, 170, "colour 3")
	expectPixel(expect, pixels, 319, 3, 320, 0, 170, 0, "odd bank")
	writeCrtc(vga, 0x0D, 40) -- one row pair down: words
	expectPixel(expect, vga:snapshotRGBA(), 319, 1, 320, 0, 170, 0, "start address")

	setCga(vga, true)
	expect(vga:mode() == 0x06 and vga:width() == 640 and vga:height() == 200, "mode 6")
	vga.mem:write8(0xB8000 + 80, 0x01)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 7, 2, 640, 0, 0, 170, "mode 6 pixel")
	expectPixel(expect, pixels, 6, 2, 640, 0, 0, 0, "mode 6 background")
end)

T("text_geometry_follows_the_crtc", function(expect)
	const vga = fresh()
	vga:setMode(0x03)
	vga:writeText(0, 0, "R", 0x0F)
	writeCrtc(vga, 0x09, 0x47) -- 8-line font: 50 rows
	expect(vga:width() == 640 and vga:height() == 400, "80x50 geometry")
	expect(vga:modeInfo().label == "text 80x50", vga:modeInfo().label)
	vga.mem:write16(0xB8000 + 49 * 160 + 158, 0x0F52)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 2, 1, 640, 255, 255, 255, "8-line glyph")
	expectPixel(expect, pixels, 79 * 8 + 2, 49 * 8 + 1, 640, 255, 255, 255, "last cell")
	writeCrtc(vga, 0x12, 0x5D) -- 350 lines: 43 rows
	expect(vga:height() == 344, "80x43 geometry")
	writeCrtc(vga, 0x12, 0x8F)

	writeCrtc(vga, 0x09, 0x4F)
	writeCrtc(vga, 0x11, 0x0E)
	writeCrtc(vga, 0x01, 0x27)
	writeCrtc(vga, 0x13, 0x14)
	expect(vga:mode() == 0x01 and vga:width() == 320 and vga:height() == 400, "40x25 geometry")
	vga.mem:write16(0xB8000 + 80, 0x0F52)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 2, 18, 320, 255, 255, 255, "40-column second row")

	writeGfx(vga, 6, 0x0A)
	vga.mem:write16(0xB0000 + 80, 0x0F52)
	vga.mem:write16(0xB8000 + 80, 0x0F20)
	expect(vga:mode() == 0x07, "mono mode")
	expectPixel(expect, vga:snapshotRGBA(), 2, 18, 320, 255, 255, 255, "mono text at B0000")
end)

T("mode13_linear_regression", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x13), "mode 13 rejected")
	expect(vga:width() == 320 and vga:height() == 200, "mode 13 geometry")
	expect(vga:isChain4(), "chain-4 not enabled")
	vga:consumeDirty()

	vga:write8(0xA0000, 0x0F)
	vga:consumeDirty()
	vga:write8(0xA0000 + 100 * 320 + 5, 0x04)
	const rect = vga:consumeDirty()
	expect(rect ~= nil, "linear write not dirty")
	if rect then
		expect(rect.x == 5 and rect.y == 100, "linear rect origin")
		expect(rect.width == 1 and rect.height == 1, "linear rect size")
	end
	local pixels = vga:snapshotRGBA()
	expect(buffer.len(pixels) == 320 * 200 * 4, "linear RGBA size")
	expectPixel(expect, pixels, 0, 0, 320, 255, 255, 255, "linear white")
	expectPixel(expect, pixels, 5, 100, 320, 170, 0, 0, "linear red")
	expectPixel(expect, pixels, 1, 0, 320, 0, 0, 0, "linear black")
	expect(vga:read8(0xA0000) == 0x0F, "linear readback")

	-- Mode 13h uses CRTC doubleword addressing, so start=1 is byte 4.
	writeCrtc(vga, 0x0C, 0x00)
	writeCrtc(vga, 0x0D, 0x01)
	vga:write8(0xA0004, 0x0F)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 320, 255, 255, 255, "mode 13h start address")

	-- Chain-4 writes honour the map mask selected by the low address bits.
	writeSeq(vga, 2, 0x01)
	vga:write8(0xA0008, 0x0F) -- offset 8 is plane 0: allowed
	vga:write8(0xA0009, 0x0F) -- offset 9 is plane 1: masked
	writeSeq(vga, 2, 0x0F)
	expect(vga:read8(0xA0008) == 0x0F, "chain4 map mask allows plane 0")
	expect(vga:read8(0xA0009) == 0x00, "chain4 map mask blocks plane 1")
end)

T("vbe_banked_8bpp_window", function(expect)
	const vga = fresh()
	setVbe(vga, 640, 480, 8, 0x01) -- banked window, no LFB flag
	expect(vga:isVbeEnabled(), "VBE not enabled")
	expect(vga:width() == 640 and vga:height() == 480, "VBE geometry")
	vga:consumeDirty()

	vga:out8(0x3C8, 1)
	vga:out8(0x3C9, 0x3F)
	vga:out8(0x3C9, 0x00)
	vga:out8(0x3C9, 0x00)

	writeVbeReg(vga, Vga.VBE_DISPI_INDEX_BANK, 0)
	vga:write8(0xA0000, 1)
	vga:consumeDirty()
	writeVbeReg(vga, Vga.VBE_DISPI_INDEX_BANK, 1)
	expect(readVbeReg(vga, Vga.VBE_DISPI_INDEX_BANK) == 1, "bank readback")
	-- Bank 1 starts at 0x10000; 0x10000 / 640 = row 102, column 256.
	vga:write8(0xA0000, 1)
	expect(vga:read8(0xA0000) == 1, "banked readback")
	const rect = vga:consumeDirty()
	expect(rect ~= nil, "banked write not dirty")
	if rect then
		expect(rect.x == 256 and rect.y == 102, ("banked rect at %d,%d"):format(rect.x, rect.y))
		expect(rect.width == 1 and rect.height == 1, "banked rect size")
	end
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 255, 0, 0, "bank 0 pixel")
	expectPixel(expect, pixels, 256, 102, 640, 255, 0, 0, "bank 1 pixel")

	-- The LFB remains independent of the DISPI bank register.
	vga:write8(Vga.FRAMEBUFFER_BASE + 50 * 640 + 10, 1)
	expect(vga:read8(Vga.FRAMEBUFFER_BASE + 50 * 640 + 10) == 1, "LFB readback")
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 10, 50, 640, 255, 0, 0, "LFB pixel")
end)

T("vbe_banked_16bpp_window", function(expect)
	const vga = fresh()
	setVbe(vga, 640, 480, 16, 0x41)
	vga:consumeDirty()

	writeVbeReg(vga, Vga.VBE_DISPI_INDEX_BANK, 0)
	vga:write16(0xA0000, 0xF800) -- red at (0,0)
	vga:consumeDirty()
	writeVbeReg(vga, Vga.VBE_DISPI_INDEX_BANK, 1)
	const offset = 100 * 1280 + 10 * 2 - 0x10000
	vga:write16(0xA0000 + offset, 0x07E0) -- green at (10,100)
	expect(vga:read16(0xA0000 + offset) == 0x07E0, "banked 16bpp readback")
	const rect = vga:consumeDirty()
	expect(rect ~= nil, "banked 16bpp write not dirty")
	if rect then
		expect(rect.x == 10 and rect.y == 100, ("16bpp rect at %d,%d"):format(rect.x, rect.y))
		expect(rect.width == 1 and rect.height == 1, "16bpp rect size")
	end

	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 255, 0, 0, "16bpp bank 0")
	expectPixel(expect, pixels, 10, 100, 640, 0, 255, 0, "16bpp bank 1")

	-- LFB write over the same visible pixel, with bank still 1.
	vga:write16(Vga.FRAMEBUFFER_BASE + 100 * 1280 + 10 * 2, 0x001F)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 10, 100, 640, 0, 0, 255, "16bpp LFB overrides bank")
end)

T("vbe_banked_32bpp_window", function(expect)
	const vga = fresh()
	setVbe(vga, 640, 480, 32, 0x41)
	vga:consumeDirty()

	writeVbeReg(vga, Vga.VBE_DISPI_INDEX_BANK, 0)
	vga:write32(0xA0000 + 10 * 2560 + 5 * 4, 0x00123456)
	writeVbeReg(vga, Vga.VBE_DISPI_INDEX_BANK, 1)
	const offset = 40 * 2560 + 5 * 4 - 0x10000
	vga:write32(0xA0000 + offset, 0x00ABCDEF)
	expect(vga:read32(0xA0000 + offset) == 0x00ABCDEF, "banked 32bpp readback")

	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 5, 10, 640, 0x12, 0x34, 0x56, "32bpp bank 0")
	expectPixel(expect, pixels, 5, 40, 640, 0xAB, 0xCD, 0xEF, "32bpp bank 1")

	vga:write32(Vga.FRAMEBUFFER_BASE + 50 * 2560 + 5 * 4, 0x00FEDCBA)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 5, 50, 640, 0xFE, 0xDC, 0xBA, "32bpp LFB writable")
end)

T("attribute_controller_colour_select", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")

	-- AR14 bits 2-3 add bank bits to the six-bit attribute palette entry.
	vga:out8(0x3C8, 0x41)
	vga:out8(0x3C9, 0x3F)
	vga:out8(0x3C9, 0x00)
	vga:out8(0x3C9, 0x00)
	writeAttr(vga, 0x14, 0x04)
	writeAttr(vga, 1, 0x01) -- colour 1 now selects DAC 0x41
	writePlane(vga, 0, 0, 0x80) -- one pixel of colour 1
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 255, 0, 0, "AR14 palette bank")

	-- AR10 bit 7 selects the 16-bank mode, where AR14's low nibble is the
	-- bank and the attribute entry supplies the low four bits.
	vga:out8(0x3C8, 0x25)
	vga:out8(0x3C9, 0x00)
	vga:out8(0x3C9, 0x3F)
	vga:out8(0x3C9, 0x00)
	writeAttr(vga, 0x10, 0x81)
	writeAttr(vga, 0x14, 0x02)
	writeAttr(vga, 1, 0x05)
	writePlane(vga, 0, 1, 0x80) -- colour 1 at pixel 8
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 8, 0, 640, 0, 255, 0, "AR10 internal palette bank")

	expect(vga:in8(0x3C0) == 0x21, "attribute index/PAS readback")
	expect(vga:in8(0x3C1) == 0x05, "attribute data readback")
end)

T("text_cursor_shape_location_and_enable", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x03), "mode 3 rejected")
	-- Standard mode-3 underline: scanlines 13..14 at cell 0,0.
	writeCrtc(vga, 0x0A, 0x0D)
	writeCrtc(vga, 0x0B, 0x0E)
	writeCrtc(vga, 0x0E, 0x00)
	writeCrtc(vga, 0x0F, 0x00)
	vga:writeText(0, 0, " ", 0x0F)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 13, 640, 255, 255, 255, "cursor scanline 13")
	expectPixel(expect, pixels, 7, 14, 640, 255, 255, 255, "cursor scanline 14")
	expectPixel(expect, pixels, 0, 12, 640, 0, 0, 0, "pixel above cursor")
	pixels = vga:snapshotRegionRGBA(0, 13, 8, 2)
	expectPixel(expect, pixels, 0, 13, 640, 255, 255, 255, "region cursor scanline")

	-- Cursor location 1 moves it to displayed cell 0,1.
	vga:writeText(0, 1, " ", 0x0F)
	writeCrtc(vga, 0x0F, 0x01)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 13, 640, 0, 0, 0, "old cursor cell cleared")
	expectPixel(expect, pixels, 8, 13, 640, 255, 255, 255, "cursor cell 1")

	-- Single-scanline shape.
	writeCrtc(vga, 0x0B, 0x0D)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 8, 13, 640, 255, 255, 255, "single-line cursor top")
	expectPixel(expect, pixels, 8, 14, 640, 0, 0, 0, "single-line cursor bottom")

	-- Cursor disable bit 0x0A bit 5.
	writeCrtc(vga, 0x0A, 0x2D)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 8, 13, 640, 0, 0, 0, "disabled cursor still drawn")
end)

T("text_cursor_respects_crtc_start", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x03), "mode 3 rejected")
	-- Display starts at character word 1, so CRTC cursor word 1 is cell 0,0.
	writeCrtc(vga, 0x0C, 0x00)
	writeCrtc(vga, 0x0D, 0x01)
	writeCrtc(vga, 0x0A, 0x0D)
	writeCrtc(vga, 0x0B, 0x0E)
	writeCrtc(vga, 0x0E, 0x00)
	writeCrtc(vga, 0x0F, 0x01)
	vga:writeText(0, 1, " ", 0x0F)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 13, 640, 255, 255, 255, "cursor after start-address rebase")
	expectPixel(expect, pixels, 8, 13, 640, 0, 0, 0, "cursor not shifted by start address")
end)

T("text_blink_attribute_and_phase", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x03), "mode 3 rejected")
	writeAttr(vga, 0x10, 0x0C) -- text blink enabled
	vga:writeText(0, 0, "A", 0x9F) -- blink attribute, white on colour 1
	vga:writeText(0, 1, "A", 0x1F) -- non-blinking attribute

	local function whitePixelsInCell(column: number): number
		const pixels = vga:snapshotRGBA()
		local count = 0
		for y = 0, 15 do
			for x = column * 8, column * 8 + 7 do
				const r, g, b = pixelRGBA(pixels, x, y, 640)
				if r == 255 and g == 255 and b == 255 then
					count += 1
				end
			end
		end
		return count
	end

	expect(whitePixelsInCell(0) > 0, "blink glyph missing in visible phase")
	expect(whitePixelsInCell(1) > 0, "non-blink glyph missing")
	vga:tickBlink(16)
	expect(whitePixelsInCell(0) == 0, "blink glyph not hidden in dark phase")
	expect(whitePixelsInCell(1) > 0, "non-blink glyph changed with blink phase")
	vga:tickBlink(16)
	expect(whitePixelsInCell(0) > 0, "blink glyph did not return in visible phase")

	-- With text blink disabled, attribute bit 7 is background intensity and
	-- must not hide the glyph in the dark phase.
	writeAttr(vga, 0x10, 0x04)
	vga:tickBlink(16)
	expect(whitePixelsInCell(0) > 0, "non-blinking attribute lost glyph")
end)

T("text_cursor_blinks_and_disable_wins", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x03), "mode 3 rejected")
	-- 0x0B bit 5 requests cursor blinking; standard shape 13..14.
	writeCrtc(vga, 0x0A, 0x0D)
	writeCrtc(vga, 0x0B, 0x2E)
	writeCrtc(vga, 0x0E, 0x00)
	writeCrtc(vga, 0x0F, 0x00)
	vga:writeText(0, 0, " ", 0x0F)
	local pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 13, 640, 255, 255, 255, "cursor visible phase")
	vga:tickBlink(16)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 13, 640, 0, 0, 0, "cursor dark phase")
	vga:tickBlink(16)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 13, 640, 255, 255, 255, "cursor visible again")

	writeCrtc(vga, 0x0A, 0x2D)
	pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 13, 640, 0, 0, 0, "disabled cursor rendered")
end)

T("no_tseng_segment_select_register", function(expect)
	-- Port 3CDh is the ET3000/ET4000 segment select register. A plain VGA has
	-- nothing there; when it latched writes, Windows 98 detected a "Tseng Labs
	-- ET4000" and opened the Add New Hardware wizard on the first boot.
	const vga = fresh()
	vga:out8(0x3CD, 0x55)
	expect(vga:in8(0x3CD) == 0xFF, string.format("3CD reads %02X after writing 55", vga:in8(0x3CD)))
	vga:out8(0x3CD, 0xAA)
	expect(vga:in8(0x3CD) == 0xFF, "3CD floats")
end)

T("text_mode_draws_glyphs_from_the_plane_2_font", function(expect)
	-- The VGA BIOS loads the CP437 font into plane 2; box drawing (0xC9) must
	-- come from there instead of the built-in ASCII fallback's '?'.
	const vga = fresh()
	expect(vga:setMode(0x03), "mode 3 rejected")
	const plane = vga.planes[3]
	buffer.writeu8(plane, 65 * 32 + 3, 0x18) -- an 'A' row: a font is loaded
	for scan = 0, 15 do
		buffer.writeu8(plane, 0xC9 * 32 + scan, if scan == 5 then 0xFF else 0x80)
	end
	vga:writeText(0, 0, string.char(0xC9), 0x0F)
	const pixels = vga:snapshotRGBA()
	expectPixel(expect, pixels, 0, 0, 640, 255, 255, 255, "left edge of the box glyph")
	expectPixel(expect, pixels, 6, 5, 640, 255, 255, 255, "full row 5 of the box glyph")
	expectPixel(expect, pixels, 6, 4, 640, 0, 0, 0, "row 4 is background")
end)

T("input_status_0_is_not_misc_output", function(expect)
	const vga = fresh()
	vga:out8(0x3C2, 0x67)
	expect(vga:in8(0x3CC) == 0x67, "3CC reads Miscellaneous Output")
	expect(vga:in8(0x3C2) == 0x00, ("3C2 reads %02X"):format(vga:in8(0x3C2)))
end)

T("feature_control_readback", function(expect)
	const vga = fresh()
	vga:out8(0x3DA, 0x02)
	expect(vga:in8(0x3CA) == 0x02, "3CA reads what 3DA wrote")
end)

T("attribute_flip_flop_and_index_read", function(expect)
	const vga = fresh()
	writeAttr(vga, 3, 0x15)
	vga:in8(0x3DA)
	vga:out8(0x3C0, 0x23) -- index 3, PAS set; the flip-flop now expects data
	expect(vga:in8(0x3C0) == 0x23, "3C0 reads the index in the data phase too")
	expect(vga:in8(0x3C1) == 0x15, "3C1 reads the register")
	vga:out8(0x3C0, 0x2A)
	expect(vga:readAttr(3) == 0x2A, "reading 3C0/3C1 left the flip-flop alone")

	vga:out8(0x3C0, 0x24)
	vga:out8(0x3DA, 0) -- Feature Control: not a flip-flop reset
	vga:out8(0x3C0, 0x2B)
	expect(vga:readAttr(4) == 0x2B, "writing 3DA kept the data phase")

	vga:out8(0x3C0, 0x25)
	vga:in8(0x3DA)
	vga:out8(0x3C0, 0x06)
	expect(vga:in8(0x3C0) == 0x06, "reading 3DA reset the flip-flop; PAS clear")
end)

T("registers_keep_only_existing_bits", function(expect)
	const vga = fresh()
	writeSeq(vga, 2, 0xFF)
	expect(vga:in8(0x3C5) == 0x0F, "map mask bits")
	writeSeq(vga, 6, 0x12)
	expect(vga:in8(0x3C5) == 0x00, "no sequencer 6 (Cirrus unlock register)")
	writeGfx(vga, 4, 0xFF)
	expect(vga:in8(0x3CF) == 0x03, "read map bits")
	writeGfx(vga, 0x0B, 0x55)
	expect(vga:in8(0x3CF) == 0x00, "no graphics register 0B")
	writeCrtc(vga, 0x1F, 0x55)
	expect(vga:in8(0x3D5) == 0x00, "no CRTC register 1F")
	writeAttr(vga, 2, 0xFF)
	expect(vga:in8(0x3C1) == 0x3F, "palette bits")
end)

T("crtc_protect_leaves_line_compare_writable", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	vga:out8(0x3D4, 0x07)
	const before = vga:in8(0x3D5)
	vga:out8(0x3D5, 0x10)
	expect(vga:in8(0x3D5) == bit32.bor(before, 0x10), "only bit 4 changed while protected")
	vga:out8(0x3D5, 0x00)
	expect(vga:in8(0x3D5) == bit32.band(before, 0xEF), "bit 4 clears again")
	vga:out8(0x3D4, 0x11)
	expect(vga:in8(0x3D5) == 0x8C, "protect bit reads back")
end)

T("crtc_ports_follow_misc_bit_0", function(expect)
	const vga = fresh()
	expect(vga:in8(0x3BA) == 0xFF, "no monochrome status port in colour mode")
	vga:out8(0x3B4, 0x0E)
	vga:out8(0x3B5, 0x55)
	expect(vga:readCrtc(0x0E) == 0, "3B4/3B5 ignored in colour mode")
	vga:out8(0x3C2, 0x66)
	vga:out8(0x3B4, 0x0E)
	vga:out8(0x3B5, 0x55)
	expect(vga:in8(0x3B5) == 0x55, "3B5 answers in monochrome mode")
	expect(vga:in8(0x3D5) == 0xFF, "3D5 is empty in monochrome mode")
end)

T("input_status_1_phases", function(expect)
	const vga = fresh()
	-- One cycle is 27 reads. Whatever number of times a loop reads the port per pass, every wait ends.
	for stride = 1, 4 do
		const seen = {}
		for _ = 1, 27 do
			local value = 0
			for _ = 1, stride do
				value = vga:in8(0x3DA)
			end
			seen[value] = true
		end
		expect(seen[0x00], "display active, stride " .. stride)
		expect(seen[0x01], "horizontal blank without vertical, stride " .. stride)
		expect(seen[0x09], "vertical retrace, stride " .. stride)
	end
end)

T("input_status_1_blank_before_retrace", function(expect)
	const vga = fresh()
	-- Wolfenstein 3D and Commander Keen move the screen only once they have read
	-- blank without retrace 5 and 11 times in a row.
	local run, longest = 0, 0
	for _ = 1, 200 do
		run = if vga:in8(0x3DA) == 0x01 then run + 1 else 0
		longest = math.max(longest, run)
	end
	expect(longest >= 12, ("longest blank is %d reads"):format(longest))
end)

T("input_status_1_retrace_rate", function(expect)
	-- The clock is in PIT counts; one second passes in steps of `step`.
	const function count(misc: number, step: number): number
		const vga = fresh()
		vga:out8(0x3C2, misc)
		vga.clock = 0
		repeat
			const status = vga:in8(0x3DA)
		until bit32.band(status, 0x08) ~= 0
		local retraces = 0
		local last = 0x08
		while vga.clock < 1193182 do
			vga.clock += step
			for _ = 1, 40 do
				const now = bit32.band(vga:in8(0x3DA), 0x08)
				if now ~= 0 and last == 0 then
					retraces += 1
				end
				last = now
			end
		end
		return retraces
	end
	const text, graphics = count(0x67, 100), count(0xE3, 100)
	expect(math.abs(text - 70) <= 1, ("400 lines: %d Hz"):format(text))
	expect(math.abs(graphics - 60) <= 1, ("480 lines: %d Hz"):format(graphics))
	-- A program that needs longer than a frame does not wait for the next one.
	const slow = count(0x67, 1193182 / 30)
	expect(slow >= 30, ("a 30 Hz program gets %d"):format(slow))
end)

T("dirty_rows_stay_separate", function(expect)
	const vga = fresh()
	expect(vga:setMode(0x12), "mode 12 rejected")
	vga:consumeDirtyRects()
	vga:write8(0xA0000 + 2 * 80 + 1, 0xFF)
	vga:write8(0xA0000 + 400 * 80 + 79, 0xFF)
	const rects = vga:consumeDirtyRects()
	expect(#rects == 2, "two regions, got " .. #rects)
	if #rects == 2 then
		const a, b = rects[1], rects[2]
		expect(a.x == 8 and a.y == 2 and a.width == 8 and a.height == 1, "top region")
		expect(b.x == 632 and b.y == 400 and b.width == 8 and b.height == 1, "bottom region")
	end
	expect(#vga:consumeDirtyRects() == 0, "consumed")
	writeGfx(vga, 8, 0x0F)
	writeCrtc(vga, 0x0C, 0x00)
	vga:out8(0x3C6, 0xFF)
	expect(#vga:consumeDirtyRects() == 0, "unchanged display registers do not repaint")
end)

T("string_runs_match_single_bytes", function(expect)
	-- cardFill, cardWrite, cardRead and cardMove against the same accesses one
	-- element at a time, under random registers.
	local state = 4711
	local function draw(n)
		state = state * 48271 % 2147483647
		return state // 7 % n
	end
	const whole, single = fresh(), fresh()
	const ram, copy = buffer.create(0x400), buffer.create(0x400)
	for at = 0, 0x3FF do
		buffer.writeu8(ram, at, draw(256))
	end
	local bulk = 0
	for round = 1, 600 do
		if round % 60 == 1 then
			const mode = if draw(2) == 0 then 0x12 else 0x13
			whole:setMode(mode)
			single:setMode(mode)
		end
		const setup = {
			{ writeSeq, 4, if draw(5) == 0 then 0x02 else 0x06 },
			{ writeSeq, 2, if draw(2) == 0 then 0x0F else draw(16) },
			{ writeGfx, 0, draw(16) },
			{ writeGfx, 1, if draw(2) == 0 then 0 else draw(16) },
			{ writeGfx, 2, draw(16) },
			{ writeGfx, 3, if draw(2) == 0 then 0 else draw(32) },
			{ writeGfx, 4, draw(4) },
			{
				writeGfx,
				5,
				bit32.band(whole:readGfx(5), 0x60) + draw(4) + (if draw(4) == 0 then 8 else 0),
			},
			{ writeGfx, 7, draw(16) },
			{ writeGfx, 8, if draw(2) == 0 then 0xFF else draw(256) },
			{ writeCrtc, 0x0D, if draw(3) == 0 then draw(256) else 0 },
			{ writeCrtc, 0x18, if draw(4) == 0 then draw(256) else 0xFF },
			{ writeAttr, 0x13, if draw(4) == 0 then draw(8) else 0 },
		}
		for _, vga in { whole, single } do
			for _, entry in setup do
				entry[1](vga, entry[2], entry[3])
			end
			if round % 7 ~= 0 then
				vga:consumeDirtyRects() -- else the register writes keep it all dirty
			end
		end
		const size = 2 ^ draw(3)
		const bytes = size * (2 + draw(0x3E0 // size - 1))
		const target = 0xA0000 + (if draw(4) == 0 then 0x10000 - bytes else draw(0x9000))
		const from = if draw(2) == 0
			then math.max(0xA0000, math.min(target + draw(200) - 100, 0xB0000 - bytes))
			else 0xA0000 + draw(0x9000)
		const kind = draw(4)
		if kind == 0 then
			const value = if draw(2) == 0 then draw(256) * 0x01010101 else draw(65536) * 65537 + 77
			bulk += if whole:cardFill(target, value, bytes, size) then 1 else 0
			for at = 0, bytes - 1 do
				single:write8(target + at, bit32.extract(value, at % size * 8, 8))
			end
		elseif kind == 1 then
			bulk += if whole:cardWrite(target, ram, 0, bytes) then 1 else 0
			for at = 0, bytes - 1 do
				single:write8(target + at, buffer.readu8(ram, at))
			end
		elseif kind == 2 then
			bulk += if whole:cardRead(target, copy, 0, bytes) then 1 else 0
			local same = true
			for at = 0, bytes - 1 do
				same = single:read8(target + at) == buffer.readu8(copy, at) and same
			end
			expect(same, "read back, round " .. round)
		else
			bulk += if whole:cardMove(target, from, bytes, size) then 1 else 0
			for at = 0, bytes - size, size do
				const value = {}
				for byte = 0, size - 1 do
					value[byte] = single:read8(from + at + byte)
				end
				for byte = 0, size - 1 do
					single:write8(target + at + byte, value[byte])
				end
			end
		end
		local same = true
		for plane = 0, 3 do
			same = same
				and whole.latches[plane] == single.latches[plane]
				and buffer.tostring(whole.planes[plane + 1])
					== buffer.tostring(single.planes[plane + 1])
		end
		expect(same, ("planes and latches, round %d kind %d"):format(round, kind))
		const a, b = whole:consumeDirtyRects(), single:consumeDirtyRects()
		same = #a == #b
		for index, rect in a do
			const other = b[index]
			same = same
				and rect.x == other.x
				and rect.y == other.y
				and rect.width == other.width
				and rect.height == other.height
		end
		expect(same, ("dirty rectangles, round %d kind %d"):format(round, kind))
	end
	expect(bulk == 600, "every run done by the card, " .. bulk)
	whole:setMode(0x13)
	expect(not whole:cardFill(0xA0000, 0, 16, 1), "chain-4 memory is not planar")
end)

return TESTS
