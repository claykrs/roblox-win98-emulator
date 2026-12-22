--!native
--!strict
-- Machine.lua -- 486/Pentium-class PC skeleton for RVPC.
--
-- Owns 32-bit physical memory, the CPU, VGA, the 8259/8254/CMOS chipset and
-- optional serial/parallel ports. Host services are injected through deps; this
-- module never requires Roblox or the filesystem.

const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift

const Machine = {}
Machine.__index = Machine

const PIC_MASTER_CMD = 0x20
const PIC_MASTER_DATA = 0x21
const PIC_SLAVE_CMD = 0xA0
const PIC_SLAVE_DATA = 0xA1
const PIT_BASE = 0x40
const CMOS_INDEX = 0x70
const CMOS_DATA = 0x71
const PORT_A20 = 0x92
-- Instructions between device passes: at most DEVICE_BATCH after a port access or
-- while a device is busy, up to QUIET_BATCH when no device can want anything before.
const DEVICE_BATCH = 32
const QUIET_BATCH = 1024
const PCI_ADDRESS = 0xCF8
const PCI_DATA = 0xCFC
-- The ISP side must not share the guest NIC's default MAC (52:54:00:12:34:56).
const DEFAULT_ISP_MAC = "52:54:00:12:34:57"

export type Deps = {
	Memory: any,
	Cpu: any,
	Vga: any?,
	Cirrus: any?,
	Pic: any?,
	Pit: any?,
	Cmos: any?,
	FwCfg: any?,
	Ide: any?,
	Kbc: any?,
	Fpu: any?,
	Dma: any?,
	Sb16: any?,
	Opl3: any?, -- the FM chip of the Sound Blaster
	Speaker: any?, -- needs Pit
	Fdc: any?,
	Ne2000: any?,
	Isp: any?,
	Xms: any?,
	Uart: any?,
	Lpt: any?,
	Gameport: any?,
}

export type NetworkConfig = {
	mac: string?,
	ispMac: string?,
	ip: string?,
	enabled: boolean?,
}

export type FloppyConfig = {
	image: buffer?, -- nil: the drive is there, without a disk in it
	writeProtected: boolean?,
	dirty: ((drive: number, lba: number, count: number) -> ())?,
}

export type Config = {
	memorySize: number?,
	-- Keep SeaBIOS's "$PnP" installation header visible (default false: it is
	-- hidden). SeaBIOS's PnP BIOS answers every node call with
	-- FUNCTION_NOT_SUPPORTED, so a guest that finds it (Win9x) trusts it to
	-- report the PCI bus, gets nothing, and never enumerates PCI. Without the
	-- header Win9x falls back to legacy detection, which finds the PCI bus.
	pnpBios: boolean?,
	cpu: any?,
	serial: any?,
	printer: any?,
	timerInterval: number?,
	rom: buffer?,
	vgaRom: buffer?,
	-- "cirrus" swaps the Bochs stdvga for a CL-GD5446 (needs deps.Cirrus and
	-- vgabios-cirrus.bin); anything else keeps the stdvga.
	video: string?,
	hdd: buffer?,
	cdrom: any?, -- a buffer (one data track) or an Ide.Disc
	hdd2: buffer?,
	cdrom2: any?,
	floppy: FloppyConfig?,
	floppy1: FloppyConfig?,
	network: NetworkConfig?,
	-- See Sb16.Format for the second argument.
	audioSink: ((samples: buffer, format: any) -> ())?,
	-- What the guest can record; see Sb16.Microphone.
	microphone: ((frames: number, rate: number) -> buffer?)?,
	-- What is plugged into the Sound Blaster's MIDI port; see Sb16.Midi.
	midi: any?,
}

export type Machine = typeof(setmetatable(
	{} :: {
		mem: any,
		cpu: any,
		vga: any?,
		cirrus: any?,
		cirrusBar0: number,
		cirrusBar1: number,
		pic: any?,
		pit: any?,
		cmos: any?,
		rtcState: any?,
		fwcfg: any?,
		ide: any?,
		ide2: any?,
		kbc: any?,
		fpu: any?,
		dma: any?,
		sb16: any?,
		speaker: any?,
		fdc: any?,
		ne2000: any?,
		isp: any?,
		xms: any?,
		uart: any?,
		lpt: any?,
		gameport: any?,
		exitCode: number?,
		config: Config,
		pciAddress: number,
		vgaBar: number,
		vgaCommand: number,
		vgaLatency: number,
		vgaRomBar: number,
		vgaRomBarProbe: boolean,
		vgaInterruptLine: number,
		ideBars: { number },
		ideBarProbe: { boolean },
		ideCommand: number,
		ideLatency: number,
		-- PIIX3 IDETIM (0x40 primary, 0x42 secondary) and SIDETIM (0x44): bit 15
		-- of each IDETIM word is the channel's IDE decode enable.
		ideTiming: number,
		ideSlaveTiming: number,
		isaConfig: { [number]: number },
		isaCommand: number,
		elcrMaster: number,
		elcrSlave: number,
		sb16Clock: number,
		ppi: number,
		lastInPort: number,
		lastOutPort: number,
		lastOutValue: number,
		irqCount: number,
		int19Count: number,
		-- Guest instructions retired per PIT/RTC clock tick (1 = the historic
		-- one-instruction-per-timer-cycle pacing, ~1 MIPS against the 1.19 MHz
		-- PIT). Win98 SETUP benchmarks IDIV against PIT channel 2 and refuses
		-- CPUs below 66 MHz, so hosts running it set 2 or more. It may be a
		-- fraction and may change between run() calls: see core/Pacer.lua.
		timerDivisor: number,
		clock: number, -- guest time since power-on, in PIT counts
		idleSteps: number, -- steps run() spent in a halted CPU
		devPhase: number,
		-- Set while run() is active: a port access brings the devices up to date.
		onPort: ((port: number) -> ())?,
		portTouched: boolean, -- core/Fast.lua: a device pass is due soon
		timerPhase: number,
		atResetVector: boolean,
		booted: boolean,
		debugLog: { string },
		run: (self: Machine, maxSteps: number?) -> number,
		reset: (self: Machine) -> (),
		outputText: (self: Machine) -> string,
		debugText: (self: Machine) -> string,
		bootPc: (self: Machine) -> string,
		deliverInterrupt: (self: Machine) -> boolean,
		pressKey: (self: Machine, scancode: number) -> (),
		releaseKey: (self: Machine, scancode: number) -> (),
		mouseMove: (self: Machine, dx: number, dy: number, buttons: number?) -> (),
		pressExtendedKey: (self: Machine, scancode: number) -> (),
		releaseExtendedKey: (self: Machine, scancode: number) -> (),
		injectBdaKey: (self: Machine, scan: number, ascii: number) -> boolean,
	},
	Machine
))

-- A tiny 440FX host bridge so SeaBIOS's northbridge probe finds something
-- plausible. There is no real PCI device behind it yet; absent devices read as
-- all-ones, which is what the configuration mechanism reports on an empty bus.
local function hostBridgeDword(machine: any, offset: number): number
	if offset == 0x00 then
		return 0x12378086 -- Intel 440FX, vendor 8086 device 1237
	elseif offset == 0x04 then
		return 0x00000006 -- I/O + memory space enabled
	elseif offset == 0x08 then
		return 0x06000002 -- host bridge, revision 2
	elseif offset == 0x0C then
		return 0x00000000 -- type 0 header
	elseif offset == 0x2C then
		return 0x11001AF4 -- Red Hat/QEMU subsystem, as SeaBIOS expects
	end
	-- PAM/PAM shadow-control bytes are written by SeaBIOS's
	-- make_bios_writable/make_bios_readonly paths.
	return machine.hostConfig[offset] or 0
end

-- Bochs/QEMU stdvga-compatible PCI VGA device at 00:02.0. The VGA BIOS option
-- ROM at C0000 is what installs INT 10h; the legacy VGA register model lives in
-- core/Vga.lua. BAR0 is intentionally absent (no linear framebuffer yet).
local function configDword(config: { [number]: number }, offset: number): number
	local value = 0
	for index = 0, 3 do
		value = bor(value, lshift(band(config[offset + index] or 0, 0xFF), index * 8))
	end
	return value
end

-- CL-GD5446 header differences (QEMU pci_cirrus_vga): vendor 1013 device
-- 00B8 revision 0, BAR0 32 MiB prefetchable (LFB + blit window), BAR1 4 KiB
-- MMIO. A BAR holding its all-ones probe value reads back as the size mask.
local function cirrusDword(machine: any, offset: number): number?
	if offset == 0x00 then
		return 0x00B81013
	elseif offset == 0x08 then
		return 0x03000000
	elseif offset == 0x10 then
		return bor(machine.cirrusBar0, 0x08)
	elseif offset == 0x14 then
		return machine.cirrusBar1
	end
	return nil
end

local function cirrusBarWrite(machine: any, offset: number, value: number)
	if offset == 0x10 then
		machine.cirrusBar0 = band(value, 0xFE000000)
	else
		machine.cirrusBar1 = band(value, 0xFFFFF000)
	end
	const bar0, bar1 = machine.cirrusBar0, machine.cirrusBar1
	machine.cirrus:setBars(bar0, bar1)
	-- Route the span of both BARs to the VGA aperture; addresses below 1 MiB
	-- (unassigned or probing BARs) are never part of it.
	local low, high = 0, 0
	for _, range in { { bar0, 0x2000000 }, { bar1, 0x1000 } } do
		if range[1] >= 0x100000 then
			low = if high == 0 then range[1] else math.min(low, range[1])
			high = math.max(high, range[1] + range[2])
		end
	end
	machine.mem.highStart = low
	machine.mem.highEnd = high
end

local function vgaDword(machine: any, offset: number): number
	if machine.cirrus then
		const value = cirrusDword(machine, offset)
		if value then
			return value
		end
	end
	if offset == 0x00 then
		return 0x11111234 -- Bochs VGA, vendor 1234 device 1111
	elseif offset == 0x04 then
		return bor(band(machine.vgaCommand or 7, 0xFFFF), 0x02000000)
	elseif offset == 0x08 then
		return 0x03000001 -- VGA controller, revision 1
	elseif offset == 0x0C then
		return 0x00000000 -- type 0 header
	elseif offset == 0x10 then
		return machine.vgaBar
	elseif offset == 0x2C then
		return 0x11001AF4
	elseif offset == 0x30 then
		if machine.vgaRomBarProbe then
			return 0xFFFFF800
		end
		return machine.vgaRomBar or 0
	elseif offset == 0x3C then
		-- Route VGA through the slot's INTC link (PIRQD on this PIIX3 table)
		-- so the $PIR link and the VGA interrupt line both resolve to IRQ 11.
		return bor(band(machine.vgaInterruptLine or 11, 0xFF), 0x0300)
	elseif offset == 0x40 then
		return band(machine.vgaLatency or 0, 0xFF)
	end
	return 0
end

-- PIIX3 topology: ISA bridge at 00:01.0 (multifunction), IDE at 00:01.1.
-- The IDE function advertises bus-master capability (prog_if 0x80) while both
-- channels remain in legacy mode, so SeaBIOS and the Win98 PIIX3 driver use
-- 0x1F0/0x3F6/IRQ14 and 0x170/0x376/IRQ15.
const IDE_BAR_DEFAULTS = { 0x1F0, 0x3F6, 0x170, 0x376, 0xC000 }
const IDE_BAR_SIZES = { 8, 2, 8, 2, 16 }

local function isaBridgeDword(machine: any, offset: number): number
	if offset == 0x00 then
		return 0x70008086 -- Intel PIIX3 ISA bridge
	elseif offset == 0x04 then
		return bor(band(machine.isaCommand or 0x0007, 0xFFFF), 0x02000000)
	elseif offset == 0x08 then
		return 0x06010000 -- ISA bridge, revision 0
	elseif offset == 0x0C then
		return 0x00800000 -- header type 0x80: multifunction device
	elseif offset == 0x2C then
		return 0x11001AF4 -- Red Hat/QEMU subsystem
	end
	return configDword(machine.isaConfig or {}, offset)
end

local function ideBarMask(index: number): number
	return bit32.bnot(IDE_BAR_SIZES[index] - 1)
end

local function ideBarDword(machine: any, index: number): number
	const mask = ideBarMask(index)
	if machine.ideBarProbe[index] then
		return bor(mask, 1)
	end
	const base = machine.ideBars[index] or IDE_BAR_DEFAULTS[index]
	return bor(band(base, mask), 1)
end

local function ideDword(machine: any, offset: number): number
	if offset == 0x00 then
		return 0x70108086 -- Intel PIIX3 IDE
	elseif offset == 0x04 then
		return bor(band(machine.ideCommand or 0x00000007, 0xFFFF), 0x02800000)
	elseif offset == 0x08 then
		return 0x01018000 -- IDE controller, bus-master programming interface
	elseif offset == 0x0C then
		return 0x00000000 -- type 0 header, single function
	elseif offset >= 0x10 and offset <= 0x20 and band(offset, 3) == 0 then
		const index = math.floor((offset - 0x10) / 4) + 1
		return ideBarDword(machine, index)
	elseif offset == 0x2C then
		return 0x11001AF4
	elseif offset == 0x3C then
		return 0x0000010E -- interrupt line 14, INTA#
	elseif offset == 0x40 then
		return machine.ideTiming or 0
	elseif offset == 0x44 then
		return band(machine.ideSlaveTiming or 0, 0xFF)
	end
	return 0
end

local function pciRead(machine: any, address: number): number
	if band(address, 0x80000000) == 0 then
		return 0xFFFFFFFF
	end
	const bus = band(rshift(address, 16), 0xFF)
	const device = band(rshift(address, 11), 0x1F)
	const functionNumber = band(rshift(address, 8), 0x07)
	const offset = band(address, 0xFC)
	if bus == 0 then
		if device == 0 and functionNumber == 0 then
			return hostBridgeDword(machine, offset)
		elseif device == 1 and functionNumber == 0 then
			return isaBridgeDword(machine, offset)
		elseif device == 1 and functionNumber == 1 then
			return ideDword(machine, offset)
		elseif device == 2 and functionNumber == 0 then
			return vgaDword(machine, offset)
		end
	end
	return 0xFFFFFFFF
end

local function pciWrite(machine: any, address: number, value: number)
	if band(address, 0x80000000) == 0 then
		return
	end
	const bus = band(rshift(address, 16), 0xFF)
	const device = band(rshift(address, 11), 0x1F)
	const functionNumber = band(rshift(address, 8), 0x07)
	const offset = band(address, 0xFC)
	if bus == 0 and device == 2 and functionNumber == 0 then
		if offset == 0x04 then
			machine.vgaCommand = band(value, 0xFFFF)
		elseif machine.cirrus and (offset == 0x10 or offset == 0x14) then
			cirrusBarWrite(machine, offset, value)
		elseif offset == 0x10 then
			-- VGA LFB BAR0: 4 MiB memory BAR at 0xE0000000.
			if value == 0xFFFFFFFF then
				machine.vgaBar = 0xFFC00000
			else
				machine.vgaBar = band(value, 0xFFC00000)
			end
		elseif offset == 0x30 then
			if value == 0xFFFFFFFF then
				machine.vgaRomBarProbe = true
			else
				machine.vgaRomBarProbe = false
				machine.vgaRomBar = bor(band(value, 0xFFFFF800), band(value, 1))
			end
		elseif offset == 0x3C then
			machine.vgaInterruptLine = band(value, 0xFF)
		elseif offset == 0x40 then
			machine.vgaLatency = band(value, 0xFF)
		end
		return
	end
	if bus == 0 and device == 1 and functionNumber == 0 then
		if offset == 0x04 then
			machine.isaCommand = band(value, 0xFFFF)
		elseif offset == 0x3C then
			machine.isaConfig[0x3C] = band(value, 0xFF)
		elseif offset >= 0x40 then
			for index = 0, 3 do
				machine.isaConfig[offset + index] = band(rshift(value, index * 8), 0xFF)
			end
		end
		return
	end
	if bus == 0 and device == 1 and functionNumber == 1 then
		if offset == 0x04 then
			machine.ideCommand = band(value, 0xFFFFFFFF)
			return
		end
		if offset >= 0x10 and offset <= 0x20 and band(offset, 3) == 0 then
			const index = math.floor((offset - 0x10) / 4) + 1
			const mask = ideBarMask(index)
			if value == 0xFFFFFFFF then
				machine.ideBarProbe[index] = true
				return
			end
			machine.ideBarProbe[index] = false
			const base = band(value, mask)
			machine.ideBars[index] = base
			if index == 5 then
				if machine.ide then
					machine.ide.bmBase = base
				end
				if machine.ide2 then
					machine.ide2.bmBase = base + 8
				end
			end
			return
		end
		if offset == 0x40 then
			machine.ideTiming = band(value, 0xFFFFFFFF)
		elseif offset == 0x44 then
			machine.ideSlaveTiming = band(value, 0xFF)
		end
		return
	end
	if bus ~= 0 or device ~= 0 or functionNumber ~= 0 then
		return
	end
	if offset == 0x58 or offset == 0x5C then
		machine.hostConfig[offset] = band(value, 0xFFFFFFFF)
		Machine.applyPam(machine)
	end
end

-- i440FX PAM0-PAM6 (config 59h-5Fh): two bits per 16 KiB segment of
-- C0000-EFFFF (PAM1 low nibble = C0000, ... PAM6 high nibble = EC000) and one
-- field for F0000-FFFFF (PAM0 bits 5:4). Read-enable without write-enable
-- (01) is SeaBIOS's make_bios_readonly state: writes there are dropped.
-- Other encodings keep the segment writable RAM.
function Machine.applyPam(machine: any)
	const lo = machine.hostConfig[0x58] or 0
	const hi = machine.hostConfig[0x5C] or 0
	local mask = 0
	if band(rshift(lo, 12), 3) == 1 then
		mask = 0xF000
	end
	for segment = 0, 11 do
		const pam = segment // 2 + 1 -- PAM1..PAM6 at 5Ah..5Fh
		const byteIndex = pam + 1 -- byte within the 58h/5Ch dwords pair
		const byte = if byteIndex < 4
			then band(rshift(lo, byteIndex * 8), 0xFF)
			else band(rshift(hi, (byteIndex - 4) * 8), 0xFF)
		const field = band(rshift(byte, (segment % 2) * 4), 3)
		if field == 1 then
			mask = bor(mask, lshift(1, segment))
		end
	end
	machine.mem:setLowRomLockMask(mask)
end

-- Overwrite the signature of every PnP BIOS installation header ("$PnP",
-- paragraph aligned, version 1.0, length 0x21) in buf[start, start+length).
-- Returns how many headers were hidden.
function Machine.hidePnpHeader(buf: buffer, start: number, length: number): number
	local hidden = 0
	local offset = start + -start % 16
	while offset + 0x21 <= start + length do
		if
			buffer.readu32(buf, offset) == 0x506E5024 -- "$PnP"
			and buffer.readu8(buf, offset + 4) == 0x10
			and buffer.readu8(buf, offset + 5) == 0x21
		then
			buffer.writeu32(buf, offset, 0x506F4E24) -- "$NoP"
			hidden += 1
		end
		offset += 16
	end
	return hidden
end

-- SeaBIOS's VGA BIOS keeps the current mode in bytes of its own, 40:BA (mode)
-- and 40:BC (offset of its mode table entry). Windows 9x gives each DOS box its
-- own copy of the standard mode byte 40:49 but knows nothing of those two, so
-- once the desktop has set its mode, text output of a DOS box in a window goes
-- to the desktop's frame buffer. This code runs before INT 10h and sets both
-- from 40:49 when that holds a standard mode:
--
--	entry1: call sync / jmp <INT 10h entry>		entry2: the same for the second one
--	sync:	if [40:49] <= 13h and [40:BA] & 3FFFh ~= [40:49] then
--			find the entry of mode [40:49] in the table (44 bytes per entry)
--			[40:BA] = mode, [40:BC] = entry + 2
local function hex(text: string): string
	return (
		string.gsub(string.gsub(text, "%s", ""), "%x%x", function(byte)
			return string.char(tonumber(byte, 16) :: number)
		end)
	)
end
const VGA_MODE_SYNC = hex([[
	E8 09 00  E9 00 00  E8 03 00  E9 00 00
	9C 1E 50 56  B8 40 00  8E D8  A0 49 00  30 E4  3C 13  77 28  8B 36 BA 00
	81 E6 FF 3F  39 F0  74 1C  BE 00 00  2E 3B 04  74 0B  83 C6 2C
	81 FE 00 00  72 F2  EB 09  A3 BA 00  46 46  89 36 BC 00
	5E 58 1F 9D C3
]])
const VGA_MODE_ENTRY = 44
-- The start of mode 0's table entry: the mode, then text, 40 by 25, 4 bpp.
const VGA_MODE_TABLE = hex("00 00 00 00 28 00 19 00 04")
-- The BIOS puts "mov eax, entry" in front of this, which stores it at 0:40.
const VGA_SET_INT10 = hex("00 00 66 0F B7 C0 66 09 D0 66 31 D2 8E C2 26 66 A3 40 00")

-- A copy of a SeaBIOS VGA BIOS image with the code above in its padding, or the
-- image itself when it is not laid out as expected.
function Machine.syncVgaMode(image: buffer): buffer
	const rom = buffer.tostring(image)
	const size = #VGA_MODE_SYNC + 1 -- and a byte that corrects the checksum
	const at = #rom - size
	const mode0 = string.find(rom, VGA_MODE_TABLE, 1, true)
	const store1 = string.find(rom, VGA_SET_INT10, 1, true)
	const store2 = if store1 then string.find(rom, VGA_SET_INT10, store1 + 1, true) else nil
	if
		not mode0
		or not store1
		or not store2
		or string.sub(rom, at + 1) ~= string.rep("\0", size)
	then
		return image
	end
	const out = buffer.create(#rom)
	buffer.copy(out, 0, image)
	buffer.writestring(out, at, VGA_MODE_SYNC)
	const modes = mode0 - 1
	local modesEnd = modes
	while modesEnd + 2 <= at and buffer.readu16(image, modesEnd) <= 0x13 do
		modesEnd += VGA_MODE_ENTRY
	end
	buffer.writeu16(out, at + 0x2B, modes)
	buffer.writeu16(out, at + 0x37, modesEnd)
	for index, store in { store1, store2 } do
		const entry = at + (index - 1) * 6
		const operand = store - 3 -- the low word of that mov's constant
		const target = buffer.readu16(image, operand)
		buffer.writeu16(out, entry + 4, band(target - (entry + 6), 0xFFFF))
		buffer.writeu16(out, operand, entry)
	end
	local sum = 0
	for offset = 0, #rom - 1 do
		sum += buffer.readu8(out, offset)
	end
	buffer.writeu8(out, #rom - 1, -sum % 256)
	return out
end

-- SeaBIOS's Cirrus code for the start of the displayed page (INT 10h/4F07h, ECX is
-- its byte offset) takes start bits 16-19 from bits 8-11. A page more than 256 KB
-- into the video memory, as in Quake at 800x600, came out garbled.
const CIRRUS_START_19 = hex("66 89 CA 66 C1 FA 06 66 81 E2 80 00 00 00 66 83 E0 7F")
const CIRRUS_START_16_18 = hex("66 C1 F9 09 66 83 E1 0C 66 83 E6 01 66 09 F1 66 83 E0 F2")
--	shr si,8  mov cx,si  add cx,cx  and cx,0Ch  and si,1  or cx,si
const CIRRUS_START_FIX = hex("C1 EE 08 89 F1 01 C9 83 E1 0C 83 E6 01 09 F1")

-- The image with that corrected, or the image itself when it has no such code.
function Machine.fixCirrusPageStart(image: buffer): buffer
	const rom = buffer.tostring(image)
	const high = string.find(rom, CIRRUS_START_19, 1, true)
	const low = string.find(rom, CIRRUS_START_16_18, 1, true)
	if not high or not low then
		return image
	end
	const out = buffer.fromstring(rom)
	buffer.writeu8(out, high - 1 + 6, 14)
	buffer.writestring(out, low - 1, CIRRUS_START_FIX)
	local sum = 0
	for offset = 0, #rom - 2 do
		sum += buffer.readu8(out, offset)
	end
	buffer.writeu8(out, #rom - 1, -sum % 256)
	return out
end

-- 1 when INT 13h has to translate a disk's geometry (see Cmos.diskTranslation).
-- Without that only the first 1024 cylinders (504 MB) are within its reach. A
-- disk partitioned with 16 heads keeps them: its boot code counts on it.
local function diskTranslation(image: buffer?): number
	if not image or buffer.len(image) // (512 * 16 * 63) <= 1024 then
		return 0
	end
	if buffer.readu16(image, 0x1FE) == 0xAA55 then
		for entry = 0x1BE, 0x1EE, 16 do
			const lastHead = buffer.readu8(image, entry + 5)
			if buffer.readu32(image, entry + 12) ~= 0 and lastHead ~= 0 then
				return if lastHead < 16 then 0 else 1
			end
		end
	end
	return 1
end

function Machine.new(deps: Deps, config: Config?): Machine
	const cfg: Config = config or {}
	local self = setmetatable({}, Machine) :: any
	self.config = cfg
	self.mem = deps.Memory.new(cfg.memorySize or (16 * 1024 * 1024))
	if cfg.rom then
		local rom = cfg.rom
		if not cfg.pnpBios then
			rom = buffer.create(buffer.len(cfg.rom))
			buffer.copy(rom, 0, cfg.rom)
			Machine.hidePnpHeader(rom, 0, buffer.len(rom))
		end
		self.mem:loadRom(rom)
	end
	const vgaRom = if cfg.vgaRom
		then Machine.fixCirrusPageStart(Machine.syncVgaMode(cfg.vgaRom))
		else nil
	if vgaRom then
		self.mem:loadOptionRom(vgaRom, 0xC0000)
	end
	if deps.Vga then
		self.vga = deps.Vga.new(self.mem)
		self.mem.aperture = self.vga
		if cfg.video == "cirrus" then
			if not deps.Cirrus then
				error('video = "cirrus" needs deps.Cirrus')
			end
			self.cirrus = deps.Cirrus.new(self.vga)
		end
	end
	if deps.Pic then
		self.pic = deps.Pic.new()
	end
	if deps.Pit then
		self.pit = deps.Pit.new()
	end
	if deps.Cmos then
		local floppyType = 0
		if cfg.floppy then
			floppyType = bor(floppyType, 0x40) -- drive A: 1.44M
		end
		if cfg.floppy1 then
			floppyType = bor(floppyType, 0x04) -- drive B: 1.44M
		end
		-- Primary master disk geometry as IDENTIFY reports it (16 heads, 63
		-- sectors, cylinders from the image size, capped at 16383).
		local hardDisks = {}
		if cfg.hdd then
			const total = math.floor(buffer.len(cfg.hdd) / 512)
			hardDisks[1] = {
				cylinders = math.max(1, math.min(16383, math.floor(total / (16 * 63)))),
				heads = 16,
				sectors = 63,
			}
		end
		const cmos = deps.Cmos.new({
			memorySize = self.mem.size,
			floppyType = floppyType,
			hardDisks = hardDisks,
			diskTranslation = diskTranslation(cfg.hdd) + 16 * diskTranslation(cfg.hdd2),
		})
		self.cmos = cmos
		self.rtcState = cmos.rtc
	end
	if deps.FwCfg then
		self.fwcfg =
			deps.FwCfg.new(self.mem.size, vgaRom, if self.cirrus then "pci1013,00b8.rom" else nil)
	end
	if deps.Ide then
		-- The drives' analog audio runs through the sound card's mixer.
		local cdSink = cfg.audioSink
		if deps.Sb16 then
			const sink = cdSink
			cdSink = function(samples: buffer, format: any)
				self.sb16:capture(samples, format)
				if sink then
					self.sb16:mix(format)
					sink(samples, format)
				end
			end
		end
		self.ide = deps.Ide.new({
			hdd = cfg.hdd,
			cdrom = cfg.cdrom,
			audioSink = cdSink,
			mem = self.mem,
			bmBase = 0xC000,
		})
		self.ide2 = deps.Ide.new({
			hdd = cfg.hdd2,
			cdrom = cfg.cdrom2,
			audioSink = cdSink,
			base = 0x170,
			altBase = 0x376,
			irq = deps.Ide.IRQ_SECONDARY or 15,
			mem = self.mem,
			bmBase = 0xC008,
		})
	end
	const network = cfg.network
	const networkEnabled = network == nil or network.enabled ~= false
	if deps.Ne2000 and networkEnabled then
		self.ne2000 = deps.Ne2000.new({ mac = if network then network.mac else nil })
	end
	if deps.Isp and networkEnabled then
		local ispMac = if network then network.ispMac else nil
		if not ispMac and self.ne2000 then
			ispMac = DEFAULT_ISP_MAC
		end
		self.isp = deps.Isp.new({ mac = ispMac, ip = if network then network.ip else nil })
		if self.ne2000 then
			self.isp:attach(self.ne2000)
		end
	end
	if deps.Kbc then
		self.kbc = deps.Kbc.new()
	end
	if deps.Fpu then
		self.fpu = deps.Fpu.new()
	end
	if deps.Dma then
		self.dma = deps.Dma.new({
			read8 = function(address: number): number
				return self.mem:read8(address)
			end,
			read16 = function(address: number): number
				return self.mem:read16(address)
			end,
			write8 = function(address: number, value: number)
				self.mem:write8(address, value)
			end,
			write16 = function(address: number, value: number)
				self.mem:write16(address, value)
			end,
		})
	end
	if deps.Fdc then
		self.fdc = deps.Fdc.new({
			floppy = cfg.floppy and cfg.floppy.image,
			floppy1 = cfg.floppy1 and cfg.floppy1.image,
			writeProtected = cfg.floppy and cfg.floppy.writeProtected,
			writeProtected1 = cfg.floppy1 and cfg.floppy1.writeProtected,
			dirty = cfg.floppy and cfg.floppy.dirty,
			dirty1 = cfg.floppy1 and cfg.floppy1.dirty,
			dma = self.dma,
			clocked = true,
		})
	end
	if deps.Sb16 then
		self.sb16 = deps.Sb16.new({
			dma = self.dma,
			dmaChannel = 1,
			irq = 5,
			fm = deps.Opl3 and deps.Opl3.new(),
			sink = cfg.audioSink,
			microphone = cfg.microphone,
			midi = cfg.midi,
		})
	end
	if deps.Speaker and deps.Pit then
		self.speaker = deps.Speaker.new(cfg.audioSink)
	end
	if deps.Uart then
		self.uart = deps.Uart.new(cfg.serial)
	end
	if deps.Lpt then
		self.lpt = deps.Lpt.new(cfg.printer)
	end
	if deps.Gameport then
		self.gameport = deps.Gameport.new()
	end
	self.pciAddress = 0
	self.vgaBar = 0xE0000000
	self.cirrusBar0 = 0
	self.cirrusBar1 = 0
	if self.cirrus then
		cirrusBarWrite(self, 0x10, 0xE0000000)
		cirrusBarWrite(self, 0x14, 0xE2000000)
	end
	self.ideBars = { 0x1F0, 0x3F6, 0x170, 0x376, 0xC000 }
	self.ideBarProbe = { false, false, false, false, false }
	self.ideCommand = 0x00000007
	self.ideLatency = 0
	-- Both channels decode, as SeaBIOS programs them (and as checkpoints taken
	-- after POST need): Win98 reads the enables to decide which channels the
	-- protected-mode IDE driver gets; with them clear it falls back to
	-- MS-DOS compatibility mode for every drive.
	self.ideTiming = 0x80008000
	self.ideSlaveTiming = 0
	self.vgaCommand = 0x00000007
	self.vgaLatency = 0
	self.vgaRomBar = 0x000C0001 -- 32 KiB option ROM in the C0000 shadow window
	self.vgaRomBarProbe = false
	self.vgaInterruptLine = 11
	self.isaCommand = 0x00000007
	self.isaConfig = {}
	for index = 0, 0xFF do
		self.isaConfig[index] = 0
	end
	-- PIIX3 reset defaults: PIRQ[A-D] disabled until the firmware routes them.
	for index = 0x60, 0x63 do
		self.isaConfig[index] = 0x80
	end
	self.isaConfig[0x4E] = 0x03
	self.isaConfig[0x4F] = 0x00
	self.isaConfig[0x69] = 0x02
	self.isaConfig[0x70] = 0x80
	self.elcrMaster = 0
	self.elcrSlave = 0
	self.sb16Clock = 0
	self.ppi = 0
	self.hostConfig = {}
	self.lastInPort = 0
	self.lastOutPort = 0
	self.lastOutValue = 0
	self.irqCount = 0
	self.int19Count = 0
	self.timerDivisor = 1
	self.clock = 0
	if self.vga then
		self.vga.clock = 0
	end
	self.idleSteps = 0
	self.devPhase = 0
	self.portTouched = false
	self.timerPhase = 0
	self.atResetVector = false
	self.booted = false
	self.debugLog = {}

	local function pciAddressByte(index: number): number
		return band(rshift(self.pciAddress, index * 8), 0xFF)
	end
	local function pciDataByte(index: number): number
		return band(rshift(pciRead(self, self.pciAddress), index * 8), 0xFF)
	end

	local io: any
	local function touch(port: number)
		const onPort = self.onPort :: ((port: number) -> ())?
		if onPort then
			onPort(port)
		end
	end
	io = {
		in8 = function(port: number): number
			touch(port)
			self.lastInPort = port
			-- First: Windows' VGA driver and DOS games write these for every byte.
			if port >= 0x3C0 and port <= 0x3DF and self.vga then
				return self.vga:in8(port)
			end
			if self.fwcfg and (port == 0x510 or port == 0x511) then
				return self.fwcfg:in8(port)
			end
			if
				self.dma
				and (
					port <= 0x0F
					or (port >= 0xC0 and port <= 0xDF)
					or port == 0x81
					or port == 0x82
					or port == 0x83
					or port == 0x87
					or port == 0x89
					or port == 0x8A
					or port == 0x8B
				)
			then
				return self.dma:in8(port)
			end
			if
				self.sb16
				and (
					(port >= 0x220 and port <= 0x22F)
					or (port >= 0x388 and port <= 0x38B)
					or port == 0x330
					or port == 0x331
				)
			then
				return self.sb16:in8(port)
			end
			if self.kbc and (port == 0x60 or port == 0x64) then
				return self.kbc:in8(port)
			end
			if self.fdc and ((port >= 0x3F0 and port <= 0x3F5) or port == 0x3F7) then
				return self.fdc:in8(port)
			end
			if self.ide and ((port >= 0x1F0 and port <= 0x1F7) or port == 0x3F6) then
				return self.ide:in8(port)
			end
			if self.ide2 and ((port >= 0x170 and port <= 0x177) or port == 0x376) then
				return self.ide2:in8(port)
			end
			const bmBase = self.ideBars[5]
			if bmBase ~= 0 and self.ide and port >= bmBase and port <= bmBase + 7 then
				return self.ide:bmIn8(port)
			end
			if bmBase ~= 0 and self.ide2 and port >= bmBase + 8 and port <= bmBase + 15 then
				return self.ide2:bmIn8(port)
			end
			if self.ne2000 and port >= self.ne2000.base and port <= self.ne2000.base + 0x1F then
				return self.ne2000:in8(port)
			end
			if self.vga and (port == 0x1CE or port == 0x1CF or port == 0x1D0) then
				return self.vga:in8(port)
			end
			if port == 0x4D0 then
				return self.elcrMaster
			elseif port == 0x4D1 then
				return self.elcrSlave
			end
			if
				self.pic
				and (
					port == PIC_MASTER_CMD
					or port == PIC_MASTER_DATA
					or port == PIC_SLAVE_CMD
					or port == PIC_SLAVE_DATA
				)
			then
				return self.pic:in8(port)
			end
			if self.pit and port >= PIT_BASE and port <= PIT_BASE + 3 then
				return self.pit:in8(port)
			end
			if self.cmos and port == CMOS_INDEX then
				return self.cmos:in8(port)
			end
			if self.cmos and port == CMOS_DATA then
				return self.cmos:in8(port)
			end
			if port == PORT_A20 then
				return if self.mem.a20 then 0x02 else 0x00
			end
			if port == 0x61 then
				-- PPI port B: bits 0/1 are the speaker gate/data latch; bit 4
				-- is the refresh toggle and bit 5 the timer-2 output. The AIC
				-- ASPI delay loop only needs bit 4 to keep changing; the BIOS
				-- TSC calibration waits on bit 5, so it must follow PIT 2.
				local tsc = self.cpu and self.cpu.tsc or 0
				return bor(
					band(self.ppi, 0x03),
					if band(rshift(tsc, 4), 1) ~= 0 then 0x10 else 0,
					if self.pit and self.pit:output(2) then 0x20 else 0
				)
			end
			if port >= PCI_ADDRESS and port <= PCI_ADDRESS + 3 then
				return pciAddressByte(port - PCI_ADDRESS)
			end
			if port >= PCI_DATA and port <= PCI_DATA + 3 then
				return pciDataByte(port - PCI_DATA)
			end
			if self.uart and port >= 0x3F8 and port <= 0x3FF then
				return self.uart:in8(port)
			end
			if self.lpt and port >= 0x378 and port <= 0x37A then
				return self.lpt:in8(port)
			end
			if self.gameport and port >= 0x200 and port <= 0x207 then
				return self.gameport:read(self.clock)
			end
			return 0xFF
		end,
		in16 = function(port: number): number
			touch(port)
			if port >= 0x3C0 and port < 0x3DF and self.vga then
				self.lastInPort = port + 1
				return self.vga:in16(port)
			end
			if self.fwcfg and port == 0x510 then
				return self.fwcfg:in16(port)
			end
			if self.ide and port == 0x1F0 then
				return self.ide:in16(port)
			end
			if self.ide2 and port == 0x170 then
				return self.ide2:in16(port)
			end
			const bmBase = self.ideBars[5]
			if bmBase ~= 0 and self.ide and port >= bmBase and port <= bmBase + 7 then
				return self.ide:bmIn16(port)
			end
			if bmBase ~= 0 and self.ide2 and port >= bmBase + 8 and port <= bmBase + 15 then
				return self.ide2:bmIn16(port)
			end
			if self.ne2000 and port >= self.ne2000.base and port <= self.ne2000.base + 0x1F then
				return self.ne2000:in16(port)
			end
			if self.vga and (port == 0x1CE or port == 0x1CF) then
				return self.vga:in16(port)
			end
			if port == PCI_ADDRESS then
				return band(self.pciAddress, 0xFFFF)
			elseif port >= PCI_DATA and port <= PCI_DATA + 2 then
				const lane = port - PCI_DATA
				return band(
					rshift(pciRead(self, band(self.pciAddress, 0xFFFFFFFC)), lane * 8),
					0xFFFF
				)
			end
			return bor(io.in8(port), lshift(io.in8(band(port + 1, 0xFFFF)), 8))
		end,
		-- REP INS/OUTS on a disk's data port; 0 when the port is another one.
		block = function(
			port: number,
			input: boolean,
			at: number,
			bytes: number,
			size: number
		): number
			touch(port)
			const ide = if port == 0x1F0 then self.ide elseif port == 0x170 then self.ide2 else nil
			return if ide then ide:block(input, self.mem.buf, at, bytes, size) else 0
		end,
		in32 = function(port: number): number
			touch(port)
			if port == PCI_ADDRESS then
				return self.pciAddress
			elseif port == PCI_DATA then
				return pciRead(self, self.pciAddress)
			end
			if self.ide and port == 0x1F0 then
				return bor(self.ide:in16(port), lshift(self.ide:in16(port), 16))
			end
			if self.ide2 and port == 0x170 then
				return bor(self.ide2:in16(port), lshift(self.ide2:in16(port), 16))
			end
			const bmBase = self.ideBars[5]
			if bmBase ~= 0 and self.ide and port >= bmBase and port <= bmBase + 7 then
				return self.ide:bmIn32(port)
			end
			if bmBase ~= 0 and self.ide2 and port >= bmBase + 8 and port <= bmBase + 15 then
				return self.ide2:bmIn32(port)
			end
			return bor(
				io.in8(port),
				lshift(io.in8(band(port + 1, 0xFFFF)), 8),
				lshift(io.in8(band(port + 2, 0xFFFF)), 16),
				lshift(io.in8(band(port + 3, 0xFFFF)), 24)
			)
		end,
		out8 = function(port: number, value: number)
			touch(port)
			self.lastOutPort = port
			self.lastOutValue = value
			if port >= 0x3C0 and port <= 0x3DF and self.vga then
				self.vga:out8(port, value)
				return
			end
			if port == 0x402 then
				-- QEMU/SeaBIOS debug console (CONFIG_DEBUG_PORT).
				self.debugLog[#self.debugLog + 1] = string.char(band(value, 0xFF))
				return
			end
			if self.fwcfg and (port == 0x510 or port == 0x511) then
				self.fwcfg:out8(port, value)
				return
			end
			if
				self.dma
				and (
					port <= 0x0F
					or (port >= 0xC0 and port <= 0xDF)
					or port == 0x81
					or port == 0x82
					or port == 0x83
					or port == 0x87
					or port == 0x89
					or port == 0x8A
					or port == 0x8B
				)
			then
				self.dma:out8(port, value)
				return
			end
			if
				self.sb16
				and (
					(port >= 0x220 and port <= 0x22F)
					or (port >= 0x388 and port <= 0x38B)
					or port == 0x330
					or port == 0x331
				)
			then
				self.sb16:out8(port, value)
				return
			end
			if self.kbc and (port == 0x60 or port == 0x64) then
				const kbc = self.kbc
				kbc:out8(port, value)
				if kbc.a20Request ~= nil then
					self.mem:setA20(kbc.a20Request)
					kbc.a20Request = nil
				end
				if kbc.resetRequested then
					kbc.resetRequested = false
					self:reset()
				end
				return
			end
			if self.fdc and ((port >= 0x3F0 and port <= 0x3F5) or port == 0x3F7) then
				self.fdc:out8(port, value)
				return
			end
			if self.ide and ((port >= 0x1F0 and port <= 0x1F7) or port == 0x3F6) then
				self.ide:out8(port, value)
				return
			end
			if self.ide2 and ((port >= 0x170 and port <= 0x177) or port == 0x376) then
				self.ide2:out8(port, value)
				return
			end
			const bmBase = self.ideBars[5]
			if bmBase ~= 0 and self.ide and port >= bmBase and port <= bmBase + 7 then
				self.ide:bmOut8(port, value)
				return
			end
			if bmBase ~= 0 and self.ide2 and port >= bmBase + 8 and port <= bmBase + 15 then
				self.ide2:bmOut8(port, value)
				return
			end
			if self.ne2000 and port >= self.ne2000.base and port <= self.ne2000.base + 0x1F then
				self.ne2000:out8(port, value)
				return
			end
			if self.vga and (port == 0x1CE or port == 0x1CF or port == 0x1D0) then
				self.vga:out8(port, value)
				return
			end
			if port == 0x4D0 then
				self.elcrMaster = band(value, 0xFF)
				return
			elseif port == 0x4D1 then
				self.elcrSlave = band(value, 0xFF)
				return
			end
			if
				self.pic
				and (
					port == PIC_MASTER_CMD
					or port == PIC_MASTER_DATA
					or port == PIC_SLAVE_CMD
					or port == PIC_SLAVE_DATA
				)
			then
				self.pic:out8(port, value)
				return
			end
			if self.pit and port >= PIT_BASE and port <= PIT_BASE + 3 then
				self.pit:out8(port, value)
				return
			end
			if self.cmos and port == CMOS_INDEX then
				self.cmos:out8(port, value)
				return
			end
			if self.cmos and port == CMOS_DATA then
				if self.cmos:out8(port, value) and self.pic then
					-- Enabling an interrupt whose status C flag is already set
					-- raises IRQ8 immediately, as on the real RTC.
					self.pic:raise(8)
				end
				return
			end
			if port == PORT_A20 then
				self.mem:setA20(band(value, 0x02) ~= 0)
				if band(value, 0x01) ~= 0 then
					self:reset()
				end
				return
			end
			if port == 0x61 then
				self.ppi = band(value, 0x03)
				if self.pit then
					self.pit:setGate2(band(value, 0x01) ~= 0)
				end
				return
			end
			if port >= PCI_ADDRESS and port <= PCI_ADDRESS + 3 then
				return
			end
			if port >= PCI_DATA and port <= PCI_DATA + 3 then
				const lane = port - PCI_DATA
				const address = band(self.pciAddress, 0xFFFFFFFC)
				const old = pciRead(self, address)
				const shift = lane * 8
				const mask = lshift(0xFF, shift)
				const updated = bor(band(old, bit32.bnot(mask)), lshift(band(value, 0xFF), shift))
				pciWrite(self, address, updated)
				return
			end
			if self.uart and port >= 0x3F8 and port <= 0x3FF then
				self.uart:out8(port, value)
				return
			end
			if self.lpt and port >= 0x378 and port <= 0x37A then
				self.lpt:out8(port, value)
				return
			end
			if self.gameport and port >= 0x200 and port <= 0x207 then
				self.gameport:fire(self.clock)
			end
		end,
		out16 = function(port: number, value: number)
			touch(port)
			if port >= 0x3C0 and port < 0x3DF and self.vga then
				self.lastOutPort = port + 1
				self.lastOutValue = band(rshift(value, 8), 0xFF)
				self.vga:out16(port, value)
				return
			end
			if self.fwcfg and port == 0x510 then
				self.fwcfg:out16(port, value)
				return
			end
			if self.ide and port == 0x1F0 then
				self.ide:out16(port, value)
				return
			end
			if self.ide2 and port == 0x170 then
				self.ide2:out16(port, value)
				return
			end
			const bmBase = self.ideBars[5]
			if bmBase ~= 0 and self.ide and port >= bmBase and port <= bmBase + 7 then
				self.ide:bmOut16(port, value)
				return
			end
			if bmBase ~= 0 and self.ide2 and port >= bmBase + 8 and port <= bmBase + 15 then
				self.ide2:bmOut16(port, value)
				return
			end
			if self.ne2000 and port >= self.ne2000.base and port <= self.ne2000.base + 0x1F then
				self.ne2000:out16(port, value)
				return
			end
			if self.vga and (port == 0x1CE or port == 0x1CF) then
				self.vga:out16(port, value)
				return
			end
			if port == PCI_ADDRESS then
				self.pciAddress = bor(band(self.pciAddress, 0xFFFF0000), band(value, 0xFFFF))
				return
			elseif port >= PCI_DATA and port <= PCI_DATA + 2 then
				const lane = port - PCI_DATA
				const address = band(self.pciAddress, 0xFFFFFFFC)
				const old = pciRead(self, address)
				const shift = lane * 8
				const mask = lshift(0xFFFF, shift)
				pciWrite(
					self,
					address,
					bor(band(old, bit32.bnot(mask)), lshift(band(value, 0xFFFF), shift))
				)
				return
			end
			io.out8(port, band(value, 0xFF))
			io.out8(band(port + 1, 0xFFFF), band(rshift(value, 8), 0xFF))
		end,
		out32 = function(port: number, value: number)
			touch(port)
			if port == PCI_ADDRESS then
				self.pciAddress = band(value, 0xFFFFFFFF)
				return
			elseif port == PCI_DATA then
				pciWrite(self, self.pciAddress, value)
				return
			end
			if self.ide and port == 0x1F0 then
				self.ide:out16(port, band(value, 0xFFFF))
				self.ide:out16(port, band(rshift(value, 16), 0xFFFF))
				return
			end
			if self.ide2 and port == 0x170 then
				self.ide2:out16(port, band(value, 0xFFFF))
				self.ide2:out16(port, band(rshift(value, 16), 0xFFFF))
				return
			end
			const bmBase = self.ideBars[5]
			if bmBase ~= 0 and self.ide and port >= bmBase and port <= bmBase + 7 then
				self.ide:bmOut32(port, value)
				return
			end
			if bmBase ~= 0 and self.ide2 and port >= bmBase + 8 and port <= bmBase + 15 then
				self.ide2:bmOut32(port, value)
				return
			end
			io.out8(port, band(value, 0xFF))
			io.out8(band(port + 1, 0xFFFF), band(rshift(value, 8), 0xFF))
			io.out8(band(port + 2, 0xFFFF), band(rshift(value, 16), 0xFF))
			io.out8(band(port + 3, 0xFFFF), band(rshift(value, 24), 0xFF))
		end,
	}
	const cpuConfig = cfg.cpu or { cpuLevel = "486" }
	if self.fpu then
		cpuConfig.fpu = self.fpu
	end
	self.cpu = deps.Cpu.new(self.mem, io, cpuConfig)
	self.cpu:reset()
	if not self.mem:hasRom() then
		-- Hypervisor fallback for the DOS-era unit tests: every vector returns
		-- until the guest installs its own handler, and XMS can hook INT 2Fh.
		self.mem:write8(0xF0000 + 0x100, 0xCF)
		for vector = 0, 255 do
			self.mem:write16(vector * 4, 0x0100)
			self.mem:write16(vector * 4 + 2, 0xF000)
		end
		if deps.Xms then
			self.xms = deps.Xms.new(self)
		end
	end
	self.exitCode = nil
	return self
end

function Machine.reset(self: Machine)
	self.cpu:reset()
	self.mem:setA20(false)
	self.mem:lockLowRom(false)
	if self.pic then
		self.pic:reset()
	end
	if self.pit then
		self.pit:reset()
	end
	if self.ide then
		self.ide:reset()
	end
	if self.ide2 then
		self.ide2:reset()
	end
	if self.ne2000 then
		self.ne2000:reset()
	end
	if self.kbc then
		self.kbc:reset()
	end
	if self.dma then
		self.dma:reset()
	end
	if self.fdc then
		self.fdc:reset()
	end
	if self.sb16 then
		self.sb16:reset()
		self.sb16.tickCounts = 0
		self.sb16.fmCounts = 0
		if self.sb16.fm then
			self.sb16.fm:reset()
		end
	end
	if self.speaker then
		self.speaker:reset()
	end
	if self.uart then
		self.uart:reset()
	end
	if self.lpt then
		self.lpt:reset()
	end
	if self.gameport then
		self.gameport:reset()
	end
	self.sb16Clock = 0
	self.ppi = 0
	self.exitCode = nil
end

function Machine.deliverInterrupt(self: Machine): boolean
	if not self.pic then
		return false
	end
	if band(self.cpu.flags, 0x200) == 0 or self.cpu.irqDelay > 0 then
		return false
	end
	const vector = self.pic:nextPending()
	if vector == nil then
		return false
	end
	self.pic:acknowledge()
	self.cpu.halted = false
	self.irqCount += 1
	self.cpu.opActive = false -- between instructions: nothing to rewind
	self.cpu:interrupt(vector, nil, false)
	return true
end

local function resetIdeChannels(self: Machine)
	if self.ide then
		self.ide:reset()
	end
	if self.ide2 then
		self.ide2:reset()
	end
end

-- Sb16.tick runs once per this many PIT counts (its TICK_SECONDS).
const SB16_TICK = 1024

local function advanceSb16(self: Machine, sb16: any, ticks: number)
	self.sb16Clock += ticks
	while self.sb16Clock >= SB16_TICK do
		self.sb16Clock -= SB16_TICK
		sb16:tick()
	end
	sb16.tickCounts = self.sb16Clock
end

function Machine.run(self: Machine, maxSteps: number?): number
	local steps = 0
	local idle = 0
	const budget = maxSteps or math.huge
	const cpu = self.cpu
	const pic = self.pic
	const pit = self.pit
	const kbc = self.kbc
	const ide = self.ide
	const ide2 = self.ide2
	const channels: { any } = {}
	if ide then
		table.insert(channels, ide)
	end
	if ide2 then
		table.insert(channels, ide2)
	end
	const ne2000 = self.ne2000
	const sb16 = self.sb16
	const vga = self.vga
	const speaker = if self.speaker and self.speaker.sink then self.speaker else nil
	const fdc = self.fdc
	const cmos = self.cmos
	const uart = self.uart
	const timerDivisor = self.timerDivisor
	local timerPhase = self.timerPhase
	local devPhase = self.devPhase -- steps since the last pass, the current one included
	local batch = DEVICE_BATCH -- devPhase of the next pass
	local passTsc = 0 -- cpu.tsc when devPhase was 1
	local ticked = 0 -- of devPhase, steps the timers already have

	-- Give the timers `count` more steps.
	local function tick(count: number)
		timerPhase += count
		if timerPhase >= timerDivisor then
			const ticks = timerPhase // timerDivisor
			timerPhase -= ticks * timerDivisor
			self.clock += ticks
			if vga then
				vga.clock = self.clock
			end
			if speaker and (speaker.ringing or band(self.ppi, 0x02) ~= 0) then
				speaker:advance(ticks, pit, band(self.ppi, 0x02) ~= 0)
			end
			if pit then
				if pit:advance(ticks) and pic then
					pic:raise(0)
				end
			end
			-- MC146818 clock and interrupt engine. The periodic tick is what
			-- SeaBIOS INT 15h/AH=86h counts down; update/alarm events raise
			-- IRQ8 through the same status C/IRQF path.
			if cmos then
				if cmos:advance(ticks) and pic then
					pic:raise(8)
				end
			end
			if fdc and fdc.busyCounts > 0 then
				fdc:advance(ticks)
			end
			if sb16 then
				advanceSb16(self, sb16, ticks)
			end
			for _, channel in channels do
				if channel.playing then
					channel:advanceAudio(ticks)
				end
			end
		end
		-- Retire pending PIO write completions (BSY -> DRDY + INTRQ) so guest
		-- drivers observe the device-busy commit period of a real device.
		for _, channel in channels do
			for _ = 1, math.min(count, channel.writeDoneCycles) do
				channel:advance()
			end
		end
	end

	-- Steps until a device may raise an interrupt by itself. Everything else that
	-- changes a device is a port access, which calls onPort.
	local function quietSteps(): number
		if fdc and fdc.busyCounts > 0 then
			return DEVICE_BATCH
		end
		for _, channel in channels do
			if channel.writeDoneCycles > 0 then
				return DEVICE_BATCH
			end
		end
		local ticks = QUIET_BATCH
		if pit then
			ticks = math.min(ticks, pit:stepsToIrq0())
		end
		if cmos then
			ticks = math.min(ticks, cmos:ticksToEvent())
		end
		if sb16 then
			ticks = math.min(ticks, SB16_TICK - self.sb16Clock)
		end
		return math.clamp(math.ceil(ticks * timerDivisor - timerPhase), DEVICE_BATCH, QUIET_BATCH)
	end

	-- cpu.tsc counts retired instructions, so between passes it tells how far the
	-- timers are behind. No port of the display depends on a timer.
	local function onPort(port: number)
		if port >= 0x3C0 and port <= 0x3DA then
			return
		end
		const elapsed = cpu.tsc - passTsc
		if elapsed > ticked and port ~= 0x1F0 and port ~= 0x170 then
			const count = elapsed - ticked
			ticked = elapsed
			tick(count)
		end
		if batch > elapsed + DEVICE_BATCH then
			batch = elapsed + DEVICE_BATCH
			self.portTouched = true
		end
	end
	self.onPort = onPort
	self.portTouched = false
	-- The step loop runs under one pcall instead of one per instruction: a
	-- guest fault that must unwind a half-executed instruction (#GP/#PF raised
	-- from a memory access) throws the CPU's abort token, which retires that
	-- instruction here and resumes the loop.
	const abortToken = cpu.abortToken
	-- Debug tools that patch or trace single instructions get the plain
	-- interpreter; everyone else the decoded-instruction cache.
	const cached = cpu.level >= 2 and not cpu.traceEnabled and rawget(cpu, "executeStep") == nil
	if cached and not cpu.fastRun then
		cpu:enableFast()
	end
	const fastRun = if cached then cpu.fastRun else nil
	local fastActive = false
	local function stepLoop()
		while steps < budget and not self.exitCode do
			devPhase += 1
			-- Devices are serviced at the latest every QUIET_BATCH steps and on the
			-- first step of each run() call; the steps since the last pass are
			-- accounted to the timers at once.
			if devPhase >= batch or steps == 0 then
				tick(math.max(devPhase - ticked, 0))
				devPhase = 0
				ticked = 0
				if pic then
					-- Each takeIrq is side-effect free unless its own pending/armed
					-- field is set, so those fields are a cheap equivalent gate.
					if kbc then
						if kbc.irq1Armed and kbc:takeIrq1() then
							pic:raise(1)
						end
						if kbc.irq12Armed and kbc:takeIrq12() then
							pic:raise(12)
						end
					end
					if ide and ide.irqPending and ide:takeIrq() then
						pic:raise(14)
					end
					if ide2 and ide2.irqPending and ide2:takeIrq() then
						pic:raise(15)
					end
					if ne2000 and (ne2000.irqLine or band(ne2000.isr, ne2000.imr) ~= 0) then
						if ne2000:takeIrq() then
							pic:raise(ne2000.irq)
						end
					end
					if sb16 and sb16.irqPending and sb16:takeIrq() then
						pic:raise(sb16.irq)
					end
					if fdc and fdc.irqPending and fdc:takeIrq() then
						pic:raise(6)
					end
					if uart and uart.ier ~= 0 and uart:takeIrq() then
						pic:raise(4)
					end
				end
				batch = quietSteps()
			end
			if cpu.halted then
				-- The TSC is a free-running counter. BIOS timer waits (notably
				-- INT 15h/AH=86h) use it to measure elapsed time; if it only
				-- advanced on retired instructions, a halted CPU would make those
				-- waits effectively infinite.
				if cpu.tsc then
					cpu.tsc += 1
				end
				batch = math.min(batch, DEVICE_BATCH)
				if devPhase > ticked then
					const count = devPhase - ticked
					ticked = devPhase
					tick(count)
				end
				self.idleSteps += 1
				if not self:deliverInterrupt() then
					idle += 1
					-- Nothing can wake the CPU before the next timer edge: skip to
					-- just before it in one go. Device service treats the skipped
					-- steps as one pending batch, exactly as it does for a burst.
					if pit then
						local counts = pit:stepsToIrq0()
						if cmos then
							counts = math.min(counts, cmos:ticksToEvent())
						end
						local leap = math.min(
							math.ceil(counts * timerDivisor - timerPhase) - 1,
							budget - steps - 1,
							65535
						)
						if sb16 and sb16.active then
							-- One sound tick at a time, so each block's IRQ is served.
							leap = math.min(leap, SB16_TICK * timerDivisor // 1)
						end
						if leap > 0 then
							steps += leap
							devPhase += leap
							idle += leap
							self.idleSteps += leap
							if cpu.tsc then
								cpu.tsc += leap
							end
						end
					end
					-- A halted CPU waits for the next timer tick; give a full 8254
					-- period (up to 65536 counts) before declaring the machine dead.
					if idle > 200000 then
						break
					end
				else
					idle = 0
				end
			else
				if
					pic
					and pic.master.irr ~= 0
					and band(cpu.flags, 0x200) ~= 0
					and cpu.irqDelay == 0
				then
					self:deliverInterrupt()
				end
				-- A faulting step counts in devPhase but not in the TSC.
				passTsc = cpu.tsc + 1 - devPhase
				if fastRun then
					-- Run to the next device pass (or to the first instruction that
					-- needs this loop: HLT, an unmasked interrupt, exit, reset
					-- vector). The extra instructions are accounted exactly as full
					-- loop iterations would account them.
					fastActive = true
					const ran = fastRun(math.min(batch - devPhase, budget - steps), self)
					fastActive = false
					steps += ran - 1
					devPhase += ran - 1
				else
					cpu:step()
				end
				idle = 0
			end
			-- A guest warm boot can re-enter the BIOS via INT 19h or the reset
			-- vector without asserting IDE SRST. Reset the channels so a stale
			-- OAKCDROM probe error cannot hide the HDD from the next boot's
			-- SeaBIOS drive scan.
			const int19 = cpu.intCounts[0x19] or 0
			if int19 > self.int19Count then
				self.int19Count = int19
				resetIdeChannels(self)
			end
			const atResetVector = cpu.ip == 0xFFF0 and cpu.cs == 0xF000
			if atResetVector or self.atResetVector then
				if self.booted and atResetVector and not self.atResetVector then
					resetIdeChannels(self)
				end
				self.atResetVector = atResetVector
			end
			if not self.booted and not atResetVector then
				self.booted = true
			end
			steps += 1
		end
	end
	while true do
		const ok, err = pcall(stepLoop)
		if ok then
			break
		end
		if err ~= abortToken then
			self.onPort = nil
			error(err, 0)
		end
		cpu.aborting = false
		cpu.opActive = false
		if fastActive then
			fastActive = false
			const ran = (cpu :: any).fastAbort()
			steps += ran
			devPhase += ran - 1
		else
			steps += 1
		end
		idle = 0
	end
	-- Flush steps still pending since the last device pass so the timers stay
	-- exact at every run() boundary (IRQs raised here deliver on the next step).
	tick(math.max(devPhase - ticked, 0))
	devPhase = 0
	self.onPort = nil
	self.timerPhase = timerPhase
	self.devPhase = devPhase
	return steps
end

function Machine.bootPc(self: Machine): string
	return ("%04X:%08X"):format(self.cpu.cs, self.cpu.ip)
end

function Machine.debugText(self: Machine): string
	return table.concat(self.debugLog)
end

function Machine.pressKey(self: Machine, scancode: number)
	if self.kbc then
		self.kbc:pressKey(scancode)
	end
end

function Machine.releaseKey(self: Machine, scancode: number)
	if self.kbc then
		self.kbc:releaseKey(scancode)
	end
end

function Machine.pressExtendedKey(self: Machine, scancode: number)
	if self.kbc then
		self.kbc:pressExtendedKey(scancode)
	end
end

function Machine.releaseExtendedKey(self: Machine, scancode: number)
	if self.kbc then
		self.kbc:releaseExtendedKey(scancode)
	end
end

function Machine.mouseMove(self: Machine, dx: number, dy: number, buttons: number?)
	if self.kbc then
		self.kbc:mouseMove(dx, dy, buttons)
	end
end

-- See Gameport.set: positions -1 to 1, or nil to unplug the joystick.
function Machine.setJoystick(self: Machine, positions: { number }?, buttons: number?)
	if self.gameport then
		self.gameport:set(positions, buttons)
	end
end

-- Diagnostic input path for harnesses that need to drive SeaBIOS before its
-- own PS/2 IRQ handler is installed. Real host input should use pressKey.
function Machine.injectBdaKey(self: Machine, scan: number, ascii: number): boolean
	const head = self.mem:read16(0x41A)
	const tail = self.mem:read16(0x41C)
	local next = tail + 2
	if next > 0x3D then
		next = 0x1E
	end
	if next == head then
		return false
	end
	self.mem:write16(0x400 + tail, bor(band(ascii, 0xFF), lshift(band(scan, 0xFF), 8)))
	self.mem:write16(0x41C, next)
	return true
end

function Machine.outputText(self: Machine): string
	const vga = self.vga
	if not vga or not vga:isTextMode() then
		return ""
	end
	const rows: { string } = {}
	local lastNonEmpty = 0
	for row = 0, 24 do
		const chars: { string } = {}
		for column = 0, 79 do
			const cell = 0xB8000 + (row * 80 + column) * 2
			const code = self.mem:read8(cell)
			chars[column + 1] = string.char(if code >= 32 and code < 127 then code else 32)
		end
		local line = table.concat(chars)
		line = string.gsub(line, "%s+$", "")
		rows[row + 1] = line
		if #line > 0 then
			lastNonEmpty = row + 1
		end
	end
	local out: { string } = {}
	for row = 1, lastNonEmpty do
		out[#out + 1] = rows[row]
	end
	return table.concat(out, "\n")
end

return Machine
