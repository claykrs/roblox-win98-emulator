--!nonstrict
-- CirrusTests.lua -- CL-GD5446 PCI header, extension registers, banking,
-- linear framebuffer, extended mode decode and the SeaVGABIOS Cirrus boot.

const fs = require("@lune/fs")
const band = bit32.band
const Memory = require("../core/Memory")
const Cpu = require("../core/Cpu")
const Vga = require("../core/Vga")
const Cirrus = require("../core/Cirrus")
const Pic = require("../core/Pic")
const Pit = require("../core/Pit")
const Cmos = require("../core/Cmos")
const FwCfg = require("../core/FwCfg")
const Ide = require("../core/Ide")
const Kbc = require("../core/Kbc")
const Fpu = require("../core/Fpu")
const Dma = require("../core/Dma")
const Fdc = require("../core/Fdc")
const Machine = require("../core/Machine")
const Snapshot = require("../core/Snapshot")

const BIOS_PATH = "roms/bios-256k.bin"
const CIRRUS_ROM_PATH = "roms/vgabios-cirrus.bin"

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

const DEPS = {
	Memory = Memory,
	Cpu = Cpu,
	Vga = Vga,
	Cirrus = Cirrus,
	Pic = Pic,
	Pit = Pit,
	Cmos = Cmos,
	FwCfg = FwCfg,
	Ide = Ide,
	Kbc = Kbc,
	Fpu = Fpu,
	Dma = Dma,
	Fdc = Fdc,
}

local function machine(config)
	config = config or {}
	config.video = "cirrus"
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Vga = Vga, Cirrus = Cirrus }, config)
	-- the BARs sit above 1 MiB with bit 20 set; a bare machine starts with A20 off
	m.mem.a20 = true
	return m
end

local function pciRead(m, offset)
	m.cpu.io.out32(0xCF8, 0x80000000 + 2 * 0x800 + offset)
	return m.cpu.io.in32(0xCFC)
end

local function pciWrite(m, offset, value)
	m.cpu.io.out32(0xCF8, 0x80000000 + 2 * 0x800 + offset)
	m.cpu.io.out32(0xCFC, value)
end

local function seq(vga, index, value)
	vga:out8(0x3C4, index)
	vga:out8(0x3C5, value)
end

local function gfx(vga, index, value)
	vga:out8(0x3CE, index)
	vga:out8(0x3CF, value)
end

local function crtc(vga, index, value)
	vga:out8(0x3D4, index)
	vga:out8(0x3D5, value)
end

local function hiddenDac(vga, value)
	vga:out8(0x3C6, 0)
	for _ = 1, 4 do
		vga:in8(0x3C6)
	end
	vga:out8(0x3C6, value)
	vga:out8(0x3C6, 0xFF)
end

-- The register words cirrus_switch_mode (clext.c) sends for a mode.
local function program(vga, seqWords, crtcWords, dac)
	seq(vga, 0x06, 0x12)
	for _, word in seqWords do
		seq(vga, word % 256, word // 256)
	end
	for _, word in { 0x0000, 0x0001, 0x0002, 0x0003, 0x0004, 0x4005, 0x0506, 0x0F07, 0xFF08 } do
		gfx(vga, word % 256, word // 256)
	end
	for _, word in { 0x0009, 0x000A, 0x000B } do
		gfx(vga, word % 256, word // 256)
	end
	for _, word in crtcWords do
		crtc(vga, word % 256, word // 256)
	end
	hiddenDac(vga, dac)
end

const SEQ_800x600x16 = {
	0x0300,
	0x2101,
	0x0F02,
	0x0003,
	0x0E04,
	0x1707,
	0x230B,
	0x230C,
	0x230D,
	0x230E,
	0x0012,
	0x0013,
	0x2017,
	0x141B,
	0x141C,
	0x141D,
	0x141E,
}
const CRTC_800x600x16 = {
	0x2311,
	0x7D00,
	0x6301,
	0x6302,
	0x8003,
	0x6B04,
	0x1A05,
	0x9806,
	0xF007,
	0x6009,
	0x000C,
	0x000D,
	0x7D10,
	0x5712,
	0xC813,
	0x4014,
	0x5715,
	0x9816,
	0xC317,
	0xFF18,
	0x001A,
	0x221B,
	0x001D,
}
const SEQ_1024x768x8 = {
	0x0300,
	0x2101,
	0x0F02,
	0x0003,
	0x0E04,
	0x1107,
	0x760B,
	0x760C,
	0x760D,
	0x760E,
	0x0012,
	0x0013,
	0x2017,
	0x341B,
	0x341C,
	0x341D,
	0x341E,
}
const CRTC_1024x768x8 = {
	0x2911,
	0xA300,
	0x7F01,
	0x7F02,
	0x8603,
	0x8304,
	0x9405,
	0x2406,
	0xF507,
	0x6009,
	0x000C,
	0x000D,
	0x0310,
	0xFF12,
	0x8013,
	0x4014,
	0xFF15,
	0x2416,
	0xC317,
	0xFF18,
	0x001A,
	0x221B,
	0x001D,
}

T("pci_header_and_bar_sizing", function(expect)
	const m = machine()
	expect(pciRead(m, 0x00) == 0x00B81013, ("vendor/device %08X"):format(pciRead(m, 0x00)))
	expect(pciRead(m, 0x08) == 0x03000000, "class 0300 revision 0")
	pciWrite(m, 0x10, 0xFFFFFFFF)
	expect(pciRead(m, 0x10) == 0xFE000008, ("BAR0 probe %08X"):format(pciRead(m, 0x10)))
	pciWrite(m, 0x14, 0xFFFFFFFF)
	expect(pciRead(m, 0x14) == 0xFFFFF000, ("BAR1 probe %08X"):format(pciRead(m, 0x14)))
	pciWrite(m, 0x10, 0xF0000000)
	pciWrite(m, 0x14, 0xF2000000)
	expect(pciRead(m, 0x10) == 0xF0000008, "BAR0 assigned")
	expect(pciRead(m, 0x14) == 0xF2000000, "BAR1 assigned")
	m.mem:write8(0xF0100000, 0x5A)
	expect(buffer.readu8(m.vga.vbeFramebuffer, 0x100000) == 0x5A, "moved BAR0 routes")
	m.mem:write8(0xF2000000 + 0x0E, 0x09) -- 3CE through BAR1
	expect(m.cirrus.grIndex == 0x09, "BAR1 aliases port 3CE")
	expect(pciRead(m, 0x30) ~= 0xFFFFFFFF, "ROM BAR still decoded")
end)

T("stdvga_default_unchanged", function(expect)
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Vga = Vga }, {})
	expect(pciRead(m, 0x00) == 0x11111234, "stdvga id")
	expect(m.cirrus == nil and m.vga.cirrus == nil, "no cirrus state")
	expect(rawget(m.vga, "read8") == nil, "no instance overrides")
	expect(m.mem.highEnd == 0, "no extra window")
end)

T("sr6_unlock_and_cr27_id", function(expect)
	const vga = machine().vga
	vga:out8(0x3C4, 0x06)
	expect(vga:in8(0x3C5) == 0x0F, "locked reads 0F")
	vga:out8(0x3C5, 0x12)
	expect(vga:in8(0x3C5) == 0x12, "unlocked reads 12")
	vga:out8(0x3C5, 0x34)
	expect(vga:in8(0x3C5) == 0x0F, "other value relocks")
	vga:out8(0x3D4, 0x27)
	expect(vga:in8(0x3D5) == 0xB8, "CR27 is the 5446 id")
	vga:out8(0x3C4, 0x0F)
	expect(vga:in8(0x3C5) == 0x98, "SR0F 4 MiB memory config")
	seq(vga, 0x02, 0x0F)
	vga:out8(0x3C4, 0x02)
	expect(vga:in8(0x3C5) == 0x0F, "standard SR2 still reaches the VGA model")
	expect(vga:in16(0x1CE) == 0xFFFF, "no Bochs DISPI")
end)

T("hidden_dac_sequence", function(expect)
	const vga = machine().vga
	vga:out8(0x3C6, 0)
	for index = 1, 4 do
		expect(vga:in8(0x3C6) ~= 0xE1, "read " .. index)
	end
	vga:out8(0x3C6, 0xE1)
	expect(vga.cirrus.hiddenDac == 0xE1, "hidden DAC written after four reads")
	vga:out8(0x3C6, 0xFF)
	expect(vga.cirrus.hiddenDac == 0xE1 and vga.dacMask == 0xFF, "next write is the pixel mask")
	for _ = 1, 4 do
		vga:in8(0x3C6)
	end
	expect(vga:in8(0x3C6) == 0xE1, "fifth read returns hidden DAC")
	vga:out8(0x3C6, 0x0F)
	expect(vga.cirrus.hiddenDac == 0xE1, "plain write does not touch hidden DAC")
end)

T("banked_write_via_gr9", function(expect)
	const vga = machine().vga
	seq(vga, 0x07, 0x01)
	gfx(vga, 0x09, 0x03) -- 4 KiB granularity: bank at 0x3000
	vga:write8(0xA0010, 0x77)
	expect(buffer.readu8(vga.vbeFramebuffer, 0x3010) == 0x77, "4K granularity")
	expect(vga:read8(0xA0010) == 0x77, "banked readback")
	gfx(vga, 0x0B, 0x20) -- 16 KiB granularity
	vga:write8(0xA0010, 0x66)
	expect(buffer.readu8(vga.vbeFramebuffer, 0xC010) == 0x66, "16K granularity")
	gfx(vga, 0x0B, 0x21) -- dual bank: A8000 uses GRA
	gfx(vga, 0x0A, 0x02)
	vga:write8(0xA8004, 0x55)
	expect(buffer.readu8(vga.vbeFramebuffer, 0x8004) == 0x55, "dual bank GRA")
	gfx(vga, 0x0B, 0x00) -- single bank: A8000 is GR9 + 32 KiB
	vga:write8(0xA8004, 0x44)
	expect(buffer.readu8(vga.vbeFramebuffer, 0x3000 + 0x8004) == 0x44, "single bank upper half")
	seq(vga, 0x07, 0x00)
	vga:out8(0x3C2, 0x63)
	vga:write8(0xA8004, 0x11)
	expect(buffer.readu8(vga.vbeFramebuffer, 0x3000 + 0x8004) == 0x44, "VGA mode skips banking")
end)

T("linear_write_via_bar0", function(expect)
	const m = machine()
	m.mem:write16(0xE0001234, 0xBEEF)
	expect(buffer.readu16(m.vga.vbeFramebuffer, 0x1234) == 0xBEEF, "16-bit LFB write")
	m.mem:write32(0xE0300000, 0x12345678)
	expect(buffer.readu32(m.vga.vbeFramebuffer, 0x300000) == 0x12345678, "32-bit LFB write")
	expect(m.mem:read32(0xE0300000) == 0x12345678, "32-bit LFB read")
	m.mem:write8(0xE03FFFFF, 0x9A)
	expect(m.mem:read8(0xE03FFFFF) == 0x9A, "last VRAM byte beyond the stdvga window")
end)

T("mode_800x600x16_565", function(expect)
	const vga = machine().vga
	program(vga, SEQ_800x600x16, CRTC_800x600x16, 0xE1)
	const info = vga:modeInfo()
	expect(info.kind == "vbe", "extended frame")
	expect(
		vga:width() == 800 and vga:height() == 600,
		("geometry %dx%d"):format(vga:width(), vga:height())
	)
	expect(
		info.bitsPerPixel == 16 and info.rowBytes == 1600,
		("bpp %d pitch %d"):format(info.bitsPerPixel, info.rowBytes)
	)
	vga:write16(0xE0000000 + 10 * 1600 + 20 * 2, 0x07E0)
	const pixels = vga:snapshotRGBA()
	const at = (10 * 800 + 20) * 4
	expect(
		buffer.readu8(pixels, at) == 0 and buffer.readu8(pixels, at + 1) == 255,
		"565 green pixel"
	)
	hiddenDac(vga, 0xF0)
	expect(vga:modeInfo().bitsPerPixel == 15, "hidden DAC 0 selects 555")
	crtc(vga, 0x0D, 0x10)
	expect(vga.vbeStartAddr == 0x40, "start address counts dwords")
	crtc(vga, 0x1B, 0x23)
	expect(
		vga.vbeStartAddr == 0x40040,
		("CR1B bit 0 is start bit 16 (dwords): %X"):format(vga.vbeStartAddr)
	)
end)

T("mode_1024x768x8", function(expect)
	const vga = machine().vga
	program(vga, SEQ_1024x768x8, CRTC_1024x768x8, 0x00)
	const info = vga:modeInfo()
	expect(
		vga:width() == 1024 and vga:height() == 768,
		("geometry %dx%d"):format(vga:width(), vga:height())
	)
	expect(info.bitsPerPixel == 8 and info.rowBytes == 1024, "8bpp pitch 1024")
	seq(vga, 0x07, 0x00)
	expect(vga:modeInfo().kind ~= "vbe", "SR7 bit 0 clear leaves the extended frame")
end)

T("blit_registers_and_start", function(expect)
	const m = machine()
	const vga = m.vga
	gfx(vga, 0x20, 0x3F)
	gfx(vga, 0x21, 0xFF)
	gfx(vga, 0x2A, 0xFF)
	vga:out8(0x3CE, 0x21)
	expect(vga:in8(0x3CF) == 0x1F, "GR21 masked")
	vga:out8(0x3CE, 0x2A)
	expect(vga:in8(0x3CF) == 0x3F, "GR2A masked")
	m.mem:write8(0xE2000100 + 0x0C, 0x40) -- BLTDESTPITCH via BAR1
	vga:out8(0x3CE, 0x24)
	expect(vga:in8(0x3CF) == 0x40, "MMIO mirror of GR24")
	expect(m.mem:read8(0xE2000100 + 0x08) == 0x3F, "MMIO read of GR20")
	const regs = vga.cirrus:blitRegs()
	expect(regs.width == 0x1F40 and regs.dstPitch == 0x40, "decoded blit regs")
	gfx(vga, 0x31, 0x02)
	vga:out8(0x3CE, 0x31)
	expect(band(vga:in8(0x3CF), 0x03) == 0, "start clears start/busy")
	expect(vga.cirrus.blitCount == 1, "startBlit called")
	m.mem:write8(0xE2000100 + 0x40, 0x02)
	expect(vga.cirrus.blitCount == 2 and m.mem:read8(0xE2000140) == 0, "MMIO start")
end)

T("blit_runs_through_registers", function(expect)
	const m = machine()
	const vga = m.vga
	const vram = vga.vbeFramebuffer
	program(vga, SEQ_1024x768x8, CRTC_1024x768x8, 0x00)
	vga:snapshotRGBA()
	vga:consumeDirtyRects()
	local function blit(width, height, dst, src, mode, rop)
		gfx(vga, 0x20, (width - 1) % 256)
		gfx(vga, 0x21, (width - 1) // 256)
		gfx(vga, 0x22, (height - 1) % 256)
		gfx(vga, 0x23, (height - 1) // 256)
		gfx(vga, 0x24, 0x00)
		gfx(vga, 0x25, 0x04) -- pitches 1024
		gfx(vga, 0x26, 0x00)
		gfx(vga, 0x27, 0x04)
		gfx(vga, 0x28, dst % 256)
		gfx(vga, 0x29, (dst // 256) % 256)
		gfx(vga, 0x2A, dst // 65536)
		gfx(vga, 0x2C, src % 256)
		gfx(vga, 0x2D, (src // 256) % 256)
		gfx(vga, 0x2E, src // 65536)
		gfx(vga, 0x30, mode)
		gfx(vga, 0x32, rop)
		gfx(vga, 0x33, 0x00)
		gfx(vga, 0x31, 0x02)
	end
	-- video-to-video copy, ROP SRC
	for i = 0, 3 do
		buffer.writeu8(vram, 0x100000 + i, 0x10 + i)
		buffer.writeu8(vram, 0x100400 + i, 0x20 + i)
	end
	blit(4, 2, 1024 * 10 + 8, 0x100000, 0x00, 0x0D)
	expect(buffer.readu8(vram, 1024 * 10 + 11) == 0x13, "copy row 0")
	expect(buffer.readu8(vram, 1024 * 11 + 8) == 0x20, "copy row 1")
	vga:out8(0x3CE, 0x31)
	expect(band(vga:in8(0x3CF), 0x03) == 0, "video blit finishes at once")
	local dirty = false
	for _, rect in vga:consumeDirtyRects() do
		if rect.y <= 10 and rect.y + rect.height > 11 then
			dirty = true
		end
	end
	expect(dirty, "blit destination marked dirty")
	-- every row of a tall blit is dirty, not only its first and last
	blit(16, 10, 1024 * 40 + 8, 0x100000, 0x00, 0x0D)
	const covered = {}
	for _, rect in vga:consumeDirtyRects() do
		if rect.x <= 8 and rect.x + rect.width >= 24 then
			for y = rect.y, rect.y + rect.height - 1 do
				covered[y] = true
			end
		end
	end
	for y = 40, 49 do
		expect(covered[y] == true, "blit row " .. y .. " marked dirty")
	end
	-- system-memory source through the BAR0 blit window: 4x2 bytes, rows padded
	-- to dwords
	blit(4, 2, 1024 * 20, 0, 0x04, 0x0D)
	vga:out8(0x3CE, 0x31)
	expect(band(vga:in8(0x3CF), 0x01) ~= 0, "busy while waiting for CPU data")
	m.mem:write32(0xE1000000, 0x44332211)
	m.mem:write32(0xE1000000, 0x88776655)
	expect(buffer.readu32(vram, 1024 * 20) == 0x44332211, "CPU source row 0")
	expect(buffer.readu32(vram, 1024 * 21) == 0x88776655, "CPU source row 1")
	vga:out8(0x3CE, 0x31)
	expect(band(vga:in8(0x3CF), 0x03) == 0, "CPU blit done")
	expect(vga.cirrus.blitSourceActive == false, "source released")
	m.mem:write8(0xE0000000 + 1024 * 30, 0x99)
	expect(buffer.readu8(vram, 1024 * 30) == 0x99, "LFB writes reach VRAM again")
end)

T("hardware_cursor_overlay", function(expect)
	const vga = machine().vga
	program(vga, SEQ_800x600x16, CRTC_800x600x16, 0xE1)
	-- palette 15 (SR12 bit 1 redirect) = white
	seq(vga, 0x12, 0x02)
	vga:out8(0x3C8, 15)
	for _ = 1, 3 do
		vga:out8(0x3C9, 0x3F)
	end
	-- 32x32 pattern 0: row 0, both planes set on the first pixel
	const base = Cirrus.VRAM_SIZE - 16 * 1024
	buffer.writeu8(vga.vbeFramebuffer, base, 0x80)
	buffer.writeu8(vga.vbeFramebuffer, base + 128, 0x80)
	seq(vga, 0x12, 0x01)
	seq(vga, 0x10, 5) -- x = 40
	seq(vga, 0x11, 2) -- y = 16
	const pixels = vga:snapshotRGBA()
	const at = (16 * 800 + 40) * 4
	expect(
		buffer.readu32(pixels, at) == 0xFFFFFFFF,
		("cursor pixel %08X"):format(buffer.readu32(pixels, at))
	)
	expect(buffer.readu32(pixels, at + 4) == 0xFF000000, "transparent cursor pixel")
end)

T("snapshot_round_trip", function(expect)
	const live = machine()
	program(live.vga, SEQ_1024x768x8, CRTC_1024x768x8, 0x00)
	gfx(live.vga, 0x09, 0x05)
	live.mem:write8(0xE0000010, 0x42)
	const blob = Snapshot.capture(live, machine(), {})
	const target = machine()
	Snapshot.apply(target, blob)
	expect(target.vga:width() == 1024 and target.vga:height() == 768, "mode restored")
	expect(
		target.vga.cirrus.gr[0x09] == 0x05 and target.vga.cirrus.bankBase[1] == 0x5000,
		"bank restored"
	)
	expect(target.mem:read8(0xE0000010) == 0x42, "VRAM restored")
	expect(rawget(target.vga, "read8") ~= nil, "handlers still installed")
end)

-- The 800x600 16bpp desktop with a video window at (100, 50), 8x4 pixels, that
-- shows video memory from 0x200000 with 64 bytes a line.
local function videoMachine(format)
	const m = machine()
	const vga = m.vga
	program(vga, SEQ_800x600x16, CRTC_800x600x16, 0xE1)
	for _, word in
		{
			0x0031,
			0x0032,
			0x3233, -- 100 pixels = 50 dwords
			0x0434, -- 8 pixels
			0x0435,
			0x0036,
			0x3237,
			0x3538, -- the last line, 53
			0x0039,
			0x003A,
			0x003B,
			0x083C,
			0x083D,
			0x005D,
		}
	do
		crtc(vga, word % 256, word // 256)
	end
	crtc(vga, 0x3E, format * 2 + 1)
	return m
end

local function pixel(vga, x, y)
	return band(buffer.readu32(vga:snapshotRGBA(), (y * 800 + x) * 4), 0xFFFFFF)
end

local function near(color, red, green, blue)
	return math.abs(color % 256 - red) <= 2
		and math.abs(color // 256 % 256 - green) <= 2
		and math.abs(color // 65536 - blue) <= 2
end

T("video_registers", function(expect)
	const vga = machine().vga
	local wrong = {}
	for index = 0x31, 0x5E do
		crtc(vga, index, 0x25)
		local want = 0x25
		if index == 0x3F then
			want = 0x21 -- status and reserved bits
		elseif index >= 0x40 and index < 0x50 then
			want = 0xFF
		end
		if vga:in8(0x3D5) ~= want then
			wrong[#wrong + 1] = ("%02X"):format(index)
		end
	end
	expect(#wrong == 0, "CR31-CR5E read back: " .. table.concat(wrong, " "))
	for _, index in { 0x0C, 0x0D, 0x1C, 0x1D, 0x1E, 0x1F } do
		gfx(vga, index, 0x40 + index)
		expect(vga:in8(0x3CF) == 0x40 + index, ("GR%02X reads back"):format(index))
	end
end)

T("video_window_position", function(expect)
	const m = videoMachine(5)
	const vga = m.vga
	for offset = 0, 4 * 64 - 4, 4 do
		m.mem:write32(0xE0200000 + offset, 0xF800F800) -- red
	end
	m.mem:write16(0xE0200000 + 64 * 3 + 14, 0x001F) -- the last pixel is blue
	expect(pixel(vga, 100, 50) == 0x0000FF, "first pixel")
	expect(pixel(vga, 107, 53) == 0xFF0000, "last pixel")
	for _, at in { { 99, 50 }, { 100, 49 }, { 108, 53 }, { 107, 54 } } do
		expect(pixel(vga, at[1], at[2]) == 0, ("graphics at %d,%d"):format(at[1], at[2]))
	end
	crtc(vga, 0x5D, 0x22) -- one pixel to the right and one wider
	expect(pixel(vga, 100, 50) == 0 and pixel(vga, 101, 50) == 0x0000FF, "CR5D moves it")
	expect(pixel(vga, 109, 50) == 0x0000FF and pixel(vga, 110, 50) == 0, "CR5D widens it")
	crtc(vga, 0x3E, 0x0A)
	expect(pixel(vga, 101, 50) == 0, "off shows the graphics")
end)

T("video_formats", function(expect)
	const m = videoMachine(0)
	const vga = m.vga
	const base = 0xE0200000
	-- U Y0 V Y1: a red and a black pixel in CCIR 601.
	m.mem:write32(base, 0x10F0515A)
	expect(near(pixel(vga, 100, 50), 255, 0, 0), ("UYVY red %06X"):format(pixel(vga, 100, 50)))
	expect(pixel(vga, 101, 50) % 256 < 200, "UYVY second luminance")
	m.mem:write32(base, 0xEB801080)
	expect(near(pixel(vga, 100, 50), 0, 0, 0), "UYVY black")
	expect(near(pixel(vga, 101, 50), 255, 255, 255), "UYVY white")
	crtc(vga, 0x5B, 0x10)
	expect(near(pixel(vga, 100, 50), 19, 19, 19), "CR5B brightens")
	crtc(vga, 0x5B, 0x00)

	crtc(vga, 0x3E, 0x03) -- AccuPak: Y3 Y2 Y1 Y0 U V, 5, 5, 5, 5, 6 and 6 bits
	m.mem:write32(base, bit32.bor(0x820, bit32.lshift(2, 12), bit32.lshift(16, 22)))
	expect(near(pixel(vga, 100, 50), 0, 0, 0), "AccuPak Y0")
	expect(near(pixel(vga, 102, 50), 130, 130, 130), "AccuPak Y2")

	crtc(vga, 0x3E, 0x05) -- palette
	vga:out8(0x3C8, 0x42)
	for _, value in { 63, 0, 63 } do
		vga:out8(0x3C9, value)
	end
	m.mem:write8(base + 1, 0x42)
	expect(pixel(vga, 101, 50) == 0xFF00FF, "8-bit palette")

	m.mem:write16(base, 0x7C1F)
	crtc(vga, 0x3E, 0x09)
	expect(pixel(vga, 100, 50) == 0xFF00FF, "RGB 5:5:5")
	crtc(vga, 0x3E, 0x07)
	expect(pixel(vga, 100, 50) == 0, "a reserved format shows nothing")
end)

T("video_zoom", function(expect)
	const m = videoMachine(5)
	const vga = m.vga
	m.mem:write32(0xE0200000, 0x0000FFFF) -- white, black
	crtc(vga, 0x31, 0x80)
	crtc(vga, 0x32, 0x80)
	crtc(vga, 0x3E, 0x1B) -- twice as large, lines repeated
	expect(pixel(vga, 100, 50) == 0xFFFFFF and pixel(vga, 102, 50) == 0, "source pixels")
	expect(pixel(vga, 101, 50) == 0x7F7F7F, "blended between two pixels")
	expect(pixel(vga, 100, 51) == 0xFFFFFF and pixel(vga, 100, 52) == 0, "repeated line")
	crtc(vga, 0x3E, 0x0B)
	expect(pixel(vga, 100, 51) == 0x7F7F7F, "blended line")
end)

T("video_lines", function(expect)
	const m = videoMachine(5)
	const vga = m.vga
	-- Source lines of one grey each: 0, 8, 16 and 24 in 5 bits.
	for line = 0, 3 do
		const grey = line * 8 * 0x0841
		for x = 0, 28, 4 do
			m.mem:write32(0xE0200000 + line * 64 + x, grey * 0x10001)
		end
	end
	crtc(vga, 0x38, 0x39) -- 8 lines, twice as high
	crtc(vga, 0x32, 0x80)
	local function rows()
		local list = {}
		for y = 50, 57 do
			list[#list + 1] = tostring(pixel(vga, 103, y) % 256)
		end
		return table.concat(list, " ")
	end
	expect(rows() == "0 33 66 99 132 165 198 198", "blended lines: " .. rows())
	crtc(vga, 0x3E, 0x1B)
	expect(rows() == "0 0 66 66 132 132 198 198", "repeated lines: " .. rows())

	-- A part of the picture is the same as in a full drawing.
	crtc(vga, 0x3E, 0x0B)
	crtc(vga, 0x31, 0x66)
	const whole = buffer.tostring(vga:snapshotRGBA())
	for y = 50, 57 do
		buffer.fill(vga.rgba, (y * 800 + 102) * 4, 0x55, 12)
	end
	vga:snapshotRegionRGBA(102, 50, 3, 3)
	vga:snapshotRegionRGBA(102, 53, 3, 5)
	expect(buffer.tostring(vga.rgba) == whole, "drawn in parts")
end)

T("video_covers_graphics", function(expect)
	const m = videoMachine(5)
	const vga = m.vga
	m.mem:write32(0xE0200000, 0xF800F800)
	const line = 0xE0000000 + 50 * 1600
	expect(pixel(vga, 100, 50) == 0x0000FF, "video")
	m.mem:write16(line + 200, 0x07E0)
	vga:snapshotRegionRGBA(100, 50, 8, 4)
	expect(pixel(vga, 100, 50) == 0x0000FF, "graphics stay hidden")
	vga:consumeDirtyRects()
	m.mem:write16(line + 198, 0x07E0)
	vga:snapshotRegionRGBA(99, 50, 9, 4)
	expect(buffer.readu32(vga.rgba, (50 * 800 + 99) * 4) == 0xFF00FF00, "graphics beside it")
	crtc(vga, 0x3E, 0x00)
	for _, rect in vga:consumeDirtyRects() do
		vga:snapshotRegionRGBA(rect.x, rect.y, rect.width, rect.height)
	end
	expect(buffer.readu32(vga.rgba, (50 * 800 + 100) * 4) == 0xFF00FF00, "shown when it is off")
end)

T("video_color_and_chroma_key", function(expect)
	const m = videoMachine(5)
	const vga = m.vga
	const line = 0xE0000000 + 50 * 1600
	m.mem:write32(0xE0200000, 0xF800F800)
	m.mem:write16(line + 200, 0x1234)
	m.mem:write16(line + 202, 0x1235)
	gfx(vga, 0x0C, 0x34)
	gfx(vga, 0x0D, 0x12)
	crtc(vga, 0x1D, 0x08) -- all 16 bits
	crtc(vga, 0x3E, 0x9B)
	expect(pixel(vga, 100, 50) == 0x0000FF, "video where the graphics have the key")
	expect(pixel(vga, 101, 50) ~= 0x0000FF, "graphics elsewhere")
	gfx(vga, 0x0D, 0x01)
	crtc(vga, 0x1D, 0x00) -- the low byte, bit 0 ignored
	expect(pixel(vga, 101, 50) == 0x0000FF, "masked key")
	crtc(vga, 0x1D, 0x20) -- chroma key: red 80-FF, green and blue 0-10
	for index, value in { [0x0C] = 0x80, [0x0D] = 0xFF, [0x1D] = 0x10, [0x1F] = 0x10 } do
		gfx(vga, index, value)
	end
	m.mem:write16(0xE0200002, 0x07E0)
	expect(pixel(vga, 100, 50) ~= 0x0000FF, "video inside the range is transparent")
	expect(pixel(vga, 101, 50) == 0x00FF00, "other video shows")
end)

T("video_apertures", function(expect)
	const m = videoMachine(0)
	const vram = m.vga.vbeFramebuffer
	m.mem:write32(0xE0000000 + 0x400000, 0x11223344)
	expect(buffer.readu32(vram, 0) == 0x22114433, "4 MiB swaps words")
	m.mem:write32(0xE0000000 + 0x800000, 0x11223344)
	expect(buffer.readu32(vram, 0) == 0x44332211, "8 MiB swaps dwords")
	m.mem:write32(0xE0000000 + 0xC00000, 0x11223344)
	expect(buffer.readu32(vram, 0) == 0x11223344, "12 MiB is plain without CR3F[4]")

	crtc(m.vga, 0x3F, 0x10)
	const area = 0xE0000000 + 0xC00000 + 0x200000
	m.mem:write32(area, 0xEBEB10EB) -- white, black, white, white
	m.mem:write16(area + 0x80000, 0x8080) -- V
	m.mem:write16(area + 0xC0000, 0x8080) -- U
	expect(buffer.readu32(vram, 0x200000) == 0x808010EB, "Y0 Y1 V U")
	expect(buffer.readu32(vram, 0x200004) == 0x8080EBEB, "next pair")
	expect(m.mem:read32(area) == 0xEBEB10EB, "reads through the aperture")
	expect(near(pixel(m.vga, 100, 50), 255, 255, 255), "planar video, first pixel")
	expect(near(pixel(m.vga, 101, 50), 0, 0, 0), "planar video, second pixel")

	crtc(m.vga, 0x3E, 0x0B) -- RGB: every second word is left out
	m.mem:write32(area, 0x1111AAAA)
	m.mem:write32(area + 4, 0x2222BBBB)
	expect(buffer.readu32(vram, 0x100000) == 0xBBBBAAAA, "decimated RGB")
end)

T("video_dirty_rows", function(expect)
	const m = videoMachine(5)
	const vga = m.vga
	vga:snapshotRGBA()
	vga:consumeDirtyRects()
	m.mem:write16(0xE0200000 + 64 * 2, 0xFFFF)
	local rects = vga:consumeDirtyRects()
	expect(#rects == 1 and rects[1].x == 100 and rects[1].width == 8, "the window's columns")
	expect(
		#rects == 1 and rects[1].y <= 52 and rects[1].y + rects[1].height == 53,
		"up to the line that changed"
	)
	m.mem:write16(0xE0200000 + 64 * 4, 0xFFFF)
	expect(#vga:consumeDirtyRects() == 0, "below the video nothing changes")
	crtc(vga, 0x3A, 0x10) -- page flip
	rects = vga:consumeDirtyRects()
	expect(#rects == 1 and rects[1].y == 50 and rects[1].height == 4, "a flip repaints it")
	crtc(vga, 0x37, 0x34)
	rects = vga:consumeDirtyRects()
	expect(
		#rects == 1 and rects[1].y == 50 and rects[1].height == 4,
		"moving repaints the old area"
	)
	crtc(vga, 0x3E, 0x00)
	expect(#vga:consumeDirtyRects() == 1, "turning it off repaints it")
end)

-- SeaBIOS + vgabios-cirrus.bin booting a one-sector floppy that calls VBE.
const BOOT_CODE = {
	0x31,
	0xC0, -- xor ax,ax
	0x8E,
	0xC0, -- mov es,ax
	0x8E,
	0xD8, -- mov ds,ax
	0xBF,
	0x00,
	0x80, -- mov di,8000h
	0xB8,
	0x00,
	0x4F, -- mov ax,4F00h
	0xCD,
	0x10, -- int 10h
	0xA3,
	0x00,
	0x7E, -- mov [7E00h],ax
	0xB8,
	0x01,
	0x4F, -- mov ax,4F01h
	0xB9,
	0x14,
	0x01, -- mov cx,0114h
	0xBF,
	0x00,
	0x82, -- mov di,8200h
	0xCD,
	0x10, -- int 10h
	0xA3,
	0x02,
	0x7E, -- mov [7E02h],ax
	0xB8,
	0x02,
	0x4F, -- mov ax,4F02h
	0xBB,
	0x14,
	0x41, -- mov bx,4114h
	0xCD,
	0x10, -- int 10h
	0xA3,
	0x04,
	0x7E, -- mov [7E04h],ax
	0xC7,
	0x06,
	0x06,
	0x7E,
	0x5A,
	0xA5, -- mov word [7E06h],A55Ah
	0xFA, -- cli
	0xF4, -- hlt
	0xEB,
	0xFD, -- jmp hlt
}

T("seabios_cirrus_vbe_boot", function(expect)
	if not (fs.isFile(BIOS_PATH) and fs.isFile(CIRRUS_ROM_PATH)) then
		print("  SKIP cirrus boot test: " .. CIRRUS_ROM_PATH .. " or " .. BIOS_PATH .. " missing")
		return
	end
	const image = buffer.create(1474560)
	for index, byte in BOOT_CODE do
		buffer.writeu8(image, index - 1, byte)
	end
	buffer.writeu16(image, 510, 0xAA55)
	const m = Machine.new(DEPS, {
		video = "cirrus",
		memorySize = 16 * 1024 * 1024,
		rom = buffer.fromstring(fs.readFile(BIOS_PATH)),
		vgaRom = buffer.fromstring(fs.readFile(CIRRUS_ROM_PATH)),
		floppy = { image = image },
	})
	local steps = 0
	while steps < 80_000_000 and m.mem:read16(0x7E06) ~= 0xA55A do
		const ran = m:run(1_000_000)
		steps += 1_000_000
		if ran == 0 and m.mem:read16(0x7E06) ~= 0xA55A then
			break
		end
	end
	expect(m.mem:read16(0x7E06) == 0xA55A, ("boot sector finished (%d steps)"):format(steps))
	expect(m.mem:read16(0x7E00) == 0x004F, ("4F00 AX=%04X"):format(m.mem:read16(0x7E00)))
	const listPtr = m.mem:read32(0x8000 + 0x0E)
	const listAddr = (listPtr // 0x10000) * 16 + listPtr % 0x10000
	expect(m.mem:read16(listAddr) ~= 0xFFFF, "mode list non-empty")
	expect(m.mem:read16(0x7E02) == 0x004F, ("4F01 AX=%04X"):format(m.mem:read16(0x7E02)))
	expect(m.mem:read16(0x7E04) == 0x004F, ("4F02 AX=%04X"):format(m.mem:read16(0x7E04)))
	const lfb = m.mem:read32(0x8200 + 0x28)
	expect(lfb == m.cirrusBar0, ("PhysBasePtr %08X BAR0 %08X"):format(lfb, m.cirrusBar0))
	expect(
		m.vga:width() == 800 and m.vga:height() == 600,
		("mode %dx%d"):format(m.vga:width(), m.vga:height())
	)
	expect(m.vga:modeInfo().bitsPerPixel == 16, "16bpp")
	m.mem:write16(lfb + 7 * 1600 + 3 * 2, 0xF800)
	const pixels = m.vga:snapshotRGBA()
	const at = (7 * 800 + 3) * 4
	expect(
		buffer.readu8(pixels, at) == 255 and buffer.readu8(pixels, at + 1) == 0,
		"LFB pixel shows red"
	)
end)

return TESTS
