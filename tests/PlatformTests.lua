--!nonstrict
-- PlatformTests.lua -- PCI PIIX3 config, PIRQ routing, ELCR and ROM BAR.

const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift
const Memory = require("../core/Memory")
const Cpu = require("../core/Cpu")
const Machine = require("../core/Machine")
const Vga = require("../core/Vga")
const Cirrus = require("../core/Cirrus")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function fresh()
	return Machine.new({ Memory = Memory, Cpu = Cpu }, {
		memorySize = 1024 * 1024,
		cpu = { cpuLevel = "486" },
	})
end

local function selectConfig(m, device, fn, offset)
	m.cpu.io.out32(0xCF8, bor(0x80000000, lshift(device, 11), lshift(fn, 8), band(offset, 0xFC)))
end

local function read32(m, device, fn, offset)
	selectConfig(m, device, fn, offset)
	return m.cpu.io.in32(0xCFC)
end

local function read8(m, device, fn, offset)
	selectConfig(m, device, fn, offset)
	return m.cpu.io.in8(0xCFC + band(offset, 3))
end

local function write32(m, device, fn, offset, value)
	selectConfig(m, device, fn, offset)
	m.cpu.io.out32(0xCFC, value)
end

local function write8(m, device, fn, offset, value)
	selectConfig(m, device, fn, offset)
	m.cpu.io.out8(0xCFC + band(offset, 3), value)
end

T("pci_ids_and_headers", function(expect)
	const m = fresh()
	expect(read32(m, 0, 0, 0x00) == 0x12378086, "host bridge ID")
	expect(read32(m, 1, 0, 0x00) == 0x70008086, "ISA bridge ID")
	expect(read32(m, 1, 1, 0x00) == 0x70108086, "IDE ID")
	expect(read32(m, 2, 0, 0x00) == 0x11111234, "VGA ID")
	expect(read32(m, 1, 0, 0x08) == 0x06010000, "ISA class")
	expect(read32(m, 1, 0, 0x0C) == 0x00800000, "ISA multifunction header")
	expect(read32(m, 1, 1, 0x08) == 0x01018000, "IDE class")
	expect(read32(m, 1, 1, 0x0C) == 0, "IDE single-function header")
	expect(read32(m, 2, 0, 0x08) == 0x03000001, "VGA class")
	expect(read32(m, 2, 0, 0x0C) == 0, "VGA header")
end)

T("pirq_defaults_and_byte_writes", function(expect)
	const m = fresh()
	for offset = 0x60, 0x63 do
		expect(read8(m, 1, 0, offset) == 0x80, string.format("PIRQ %02X default", offset))
	end
	write8(m, 1, 0, 0x60, 0x0A)
	write8(m, 1, 0, 0x61, 0x0A)
	write8(m, 1, 0, 0x62, 0x0B)
	write8(m, 1, 0, 0x63, 0x0B)
	expect(read8(m, 1, 0, 0x60) == 0x0A, "PIRQA byte")
	expect(read8(m, 1, 0, 0x61) == 0x0A, "PIRQB byte")
	expect(read8(m, 1, 0, 0x62) == 0x0B, "PIRQC byte")
	expect(read8(m, 1, 0, 0x63) == 0x0B, "PIRQD byte")
	expect(read32(m, 1, 0, 0x60) == 0x0B0B0A0A, "PIRQ dword")
	write8(m, 1, 0, 0x55, 0x12)
	write8(m, 1, 0, 0x56, 0x34)
	expect(read8(m, 1, 0, 0x55) == 0x12, "reg 0x55")
	expect(read8(m, 1, 0, 0x56) == 0x34, "reg 0x56")
end)

T("elcr_read_write", function(expect)
	const m = fresh()
	expect(m.cpu.io.in8(0x4D0) == 0, "ELCR master default")
	expect(m.cpu.io.in8(0x4D1) == 0, "ELCR slave default")
	m.cpu.io.out8(0x4D0, 0x00)
	m.cpu.io.out8(0x4D1, 0x0C)
	expect(m.cpu.io.in8(0x4D0) == 0x00, "ELCR master value")
	expect(m.cpu.io.in8(0x4D1) == 0x0C, "ELCR slave value")
end)

T("vga_config_polish", function(expect)
	const m = fresh()
	expect(read32(m, 2, 0, 0x10) == 0xE0000000, "VGA BAR0 default")
	expect(band(read32(m, 2, 0, 0x04), 0xFFFF) == 0x0007, "VGA command default")
	expect(band(rshift(read32(m, 2, 0, 0x04), 16), 0x10) == 0, "VGA capability bit")
	expect(band(read32(m, 2, 0, 0x3C), 0xFF) == 11, "VGA IRQ line")
	expect(band(rshift(read32(m, 2, 0, 0x3C), 8), 0xFF) == 3, "VGA IRQ pin")
	write32(m, 2, 0, 0x04, 0x00000003)
	expect(band(read32(m, 2, 0, 0x04), 0xFFFF) == 0x0003, "VGA command write")
	write32(m, 2, 0, 0x40, 0x20)
	expect(band(read32(m, 2, 0, 0x40), 0xFF) == 0x20, "VGA latency write")
	write32(m, 2, 0, 0x30, 0xFFFFFFFF)
	expect(read32(m, 2, 0, 0x30) == 0xFFFFF800, "VGA ROM BAR size")
	write32(m, 2, 0, 0x30, 0x000C0001)
	expect(read32(m, 2, 0, 0x30) == 0x000C0001, "VGA ROM BAR base")
	write32(m, 2, 0, 0x3C, 0x0000030B)
	expect(read32(m, 2, 0, 0x3C) == 0x0000030B, "VGA IRQ readback")
end)

T("isa_ide_and_status", function(expect)
	const m = fresh()
	expect(read32(m, 1, 0, 0x04) == 0x02000007, "ISA command/status default")
	expect(read32(m, 1, 1, 0x04) == 0x02800007, "IDE command/status default")
	expect(band(read32(m, 1, 1, 0x3C), 0xFF) == 14, "IDE IRQ line")
	expect(band(rshift(read32(m, 1, 1, 0x3C), 8), 0xFF) == 1, "IDE IRQ pin")
	expect(band(rshift(read32(m, 1, 0, 0x04), 16), 0x10) == 0, "ISA capability bit")
	expect(band(rshift(read32(m, 1, 1, 0x04), 16), 0x10) == 0, "IDE capability bit")
	write32(m, 1, 0, 0x04, 0x00000001)
	expect(band(read32(m, 1, 0, 0x04), 0xFFFF) == 0x0001, "ISA command write")
	write32(m, 1, 1, 0x04, 0x00000001)
	expect(band(read32(m, 1, 1, 0x04), 0xFFFF) == 0x0001, "IDE command write")
	write32(m, 1, 1, 0x40, 0x40)
	expect(band(read32(m, 1, 1, 0x40), 0xFF) == 0x40, "IDE latency write")
	expect(read32(m, 1, 1, 0x10) == 0x000001F1, "IDE BAR0 default")
	expect(read32(m, 1, 1, 0x14) == 0x000003F7, "IDE BAR1 default")
	expect(read32(m, 1, 1, 0x18) == 0x00000171, "IDE BAR2 default")
	expect(read32(m, 1, 1, 0x1C) == 0x00000377, "IDE BAR3 default")
	expect(read32(m, 1, 1, 0x20) == 0x0000C001, "IDE BAR4 default")
end)

T("ppi_refresh_and_speaker_latch", function(expect)
	const m = fresh()
	m.cpu.tsc = 0
	const low = m.cpu.io.in8(0x61)
	m.cpu.tsc = 16
	const high = m.cpu.io.in8(0x61)
	expect(band(low, 0x10) ~= band(high, 0x10), "refresh bit did not toggle")
	m.cpu.io.out8(0x61, 0x03)
	const latched = m.cpu.io.in8(0x61)
	expect(band(latched, 0x03) == 0x03, "speaker latch not readable")
end)

-- SeaBIOS's PnP BIOS reports no device nodes; Win9x trusts a visible "$PnP"
-- header and then never enumerates PCI, so Machine hides it by default.
T("pnp_bios_header_hidden_only_when_aligned_and_well_formed", function(expect)
	const buf = buffer.create(0x100)
	buffer.writestring(buf, 0x40, "$PnP")
	buffer.writeu8(buf, 0x44, 0x10)
	buffer.writeu8(buf, 0x45, 0x21)
	buffer.writestring(buf, 0x83, "$PnP") -- code-embedded string: not aligned
	buffer.writeu8(buf, 0x87, 0x10)
	buffer.writeu8(buf, 0x88, 0x21)
	expect(Machine.hidePnpHeader(buf, 0, 0x100) == 1, "one header hidden")
	expect(buffer.readstring(buf, 0x40, 4) == "$NoP", "aligned header renamed")
	expect(buffer.readstring(buf, 0x83, 4) == "$PnP", "unaligned bytes untouched")
end)

local function hexBytes(text)
	return (
		string.gsub(string.gsub(text, "%s", ""), "%x%x", function(byte)
			return string.char(tonumber(byte, 16))
		end)
	)
end

-- An image laid out like SeaBIOS's VGA BIOS: two INT 10h entries, the code that
-- installs them, the table of standard modes and zeros at the end.
local VGA_ENTRY = 0x100
local VGA_MODES = 0x200
local function vgaBiosImage()
	const rom = buffer.create(2048)
	buffer.writestring(rom, 0, hexBytes("55 AA 04 F4"))
	for index = 0, 1 do
		const install = 0x40 + index * 0x40
		buffer.writestring(
			rom,
			install,
			hexBytes("66 B8 00 00 00 00 66 0F B7 C0 66 09 D0 66 31 D2 8E C2 26 66 A3 40 00 F4")
		)
		buffer.writeu16(rom, install + 2, VGA_ENTRY + index * 16)
		buffer.writestring(rom, VGA_ENTRY + index * 16, hexBytes("F4")) -- HLT
	end
	for index, mode in { 0, 1, 2, 3, 0x12, 0x13, 0x6A } do
		const at = VGA_MODES + (index - 1) * 44
		buffer.writeu16(rom, at, mode)
		buffer.writestring(rom, at + 4, hexBytes("28 00 19 00 04"))
	end
	return rom
end

-- Windows 98 keeps 40:49 per DOS box, but not the VGA BIOS's own mode bytes.
T("vga_bios_takes_its_mode_from_the_standard_byte", function(expect)
	const image = vgaBiosImage()
	const rom = Machine.syncVgaMode(image)
	expect(rom ~= image, "the image was not recognized")
	local sum = 0
	for offset = 0, buffer.len(rom) - 1 do
		sum += buffer.readu8(rom, offset)
	end
	expect(sum % 256 == 0, "option ROM checksum")

	-- { 40:49, 40:BA before, 40:BA after, table entry (nil: 40:BC is kept) }
	const cases = {
		{ 0x03, 0x8065, 0x03, 3 },
		{ 0x13, 0x0003, 0x13, 5 },
		{ 0x00, 0x4112, 0x00, 0 },
		{ 0x03, 0x8003, 0x8003, nil }, -- set without clearing the memory
		{ 0x65, 0x0003, 0x0003, nil }, -- not a standard mode
		{ 0x05, 0x0003, 0x0003, nil }, -- not in this table
	}
	for index = 0, 1 do
		const m = Machine.new(
			{ Memory = Memory, Cpu = Cpu },
			{ memorySize = 1024 * 1024, vgaRom = image }
		)
		const cpu = m.cpu
		const entry = m.mem:read16(0xC0000 + 0x42 + index * 0x40)
		for _, case in cases do
			const name = ("entry %d, 40:49=%02X, 40:BA=%04X: "):format(index, case[1], case[2])
			m.mem:write8(0x449, case[1])
			m.mem:write16(0x4BA, case[2])
			m.mem:write16(0x4BC, 0xBEEF)
			cpu:loadSeg("cs", 0xC000)
			cpu:loadSeg("ss", 0x1000)
			cpu:loadSeg("ds", 0x2345)
			cpu.sp = 0x800
			cpu.ax, cpu.si, cpu.flags = 0x0E41, 0x1234, 0x0203
			cpu.ip = entry
			cpu.halted = false
			m:run(200)
			expect(cpu.halted and cpu.ip == VGA_ENTRY + index * 16 + 1, name .. "the BIOS's entry")
			expect(
				cpu.ax == 0x0E41 and cpu.si == 0x1234 and cpu.sp == 0x800 and cpu.ds == 0x2345,
				name .. "registers"
			)
			expect(bit32.band(cpu.flags, 0x201) == 0x201, name .. "flags")
			expect(m.mem:read16(0x4BA) == case[3], name .. "mode")
			const offset = if case[4] then VGA_MODES + case[4] * 44 + 2 else 0xBEEF
			expect(m.mem:read16(0x4BC) == offset, name .. "table entry")
		end
	end

	buffer.writeu8(image, 2040, 1) -- no room for the code
	expect(Machine.syncVgaMode(image) == image, "an image without padding was changed")
end)

-- SeaBIOS's code for INT 10h/4F07h on a Cirrus: ECX is the byte offset of the page,
-- EDI the index port. Quake in 800x600 flips between three pages with it.
T("cirrus_bios_display_start_over_256k", function(expect)
	const image = vgaBiosImage()
	const at = 0x500
	buffer.writestring(
		image,
		at,
		hexBytes(
			"66 89 C8 66 C1 F8 02 66 C1 E0 08 66 83 C8 0D 66 89 FA EF 66 89 CE 66 C1 FE 0A 66 89 F0 66 C1 E0 08 66 83 C8 0C EF"
				.. " B0 1D EE 66 89 FA 9C 66 83 C2 01 9D EC 66 89 CA 66 C1 FA 06 66 81 E2 80 00 00 00 66 83 E0 7F 66 09 D0"
				.. " 66 89 FA 9C 66 83 C2 01 9D EE B0 1B 66 89 FA EE 66 89 FA 9C 66 83 C2 01 9D EC"
				.. " 66 C1 F9 09 66 83 E1 0C 66 83 E6 01 66 09 F1 66 83 E0 F2 66 09 C8 EE F4"
		)
	)
	const m = Machine.new(
		{ Memory = Memory, Cpu = Cpu, Vga = Vga, Cirrus = Cirrus },
		{ memorySize = 1024 * 1024, vgaRom = image, video = "cirrus" }
	)
	local sum = 0
	for offset = 0, buffer.len(image) - 1 do
		sum += m.mem:read8(0xC0000 + offset)
	end
	expect(sum % 256 == 0, "option ROM checksum")
	const cpu = m.cpu
	for _, start in { 0, 1000, 480000, 960000, 0x155554, 0x2AAAA8, 0x3FFFFC } do
		cpu:loadSeg("cs", 0xC000)
		cpu:loadSeg("ss", 0x1000)
		cpu.sp = 0x800
		cpu:wr32(1, start)
		cpu:wr32(7, 0x3D4)
		cpu.ip = at
		cpu.halted = false
		m:run(100)
		const cr1b, cr1d = m.cirrus.cr[0x1B], m.cirrus.cr[0x1D]
		const got = m.vga:readCrtc(0x0D)
			+ m.vga:readCrtc(0x0C) * 0x100
			+ bit32.band(cr1b, 1) * 0x10000
			+ bit32.band(cr1b, 0x0C) * 0x8000
			+ bit32.band(cr1d, 0x80) * 0x1000
		expect(got * 4 == start, ("page at %X shown from %X"):format(start, got * 4))
	end
end)

return TESTS
