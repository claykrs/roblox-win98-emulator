--!nonstrict
-- KbcTests.lua -- 8042 keyboard/mouse queues, set-1 codes and IRQ lines.

const band, bor = bit32.band, bit32.bor
const Kbc = require("../core/Kbc")
const Pic = require("../core/Pic")
const Memory = require("../core/Memory")
const Cpu = require("../core/Cpu")
const Machine = require("../core/Machine")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

T("self_test_and_config", function(expect)
	const kbc = Kbc.new()
	kbc:out8(0x64, 0xAA)
	expect(kbc:in8(0x60) == 0x55, "self-test response")
	kbc:out8(0x64, 0x20)
	expect(kbc:in8(0x60) == 0x45, "default config")
	kbc:out8(0x64, 0x60)
	kbc:out8(0x60, 0x01)
	kbc:out8(0x64, 0x20)
	expect(kbc:in8(0x60) == 0x01, "config write")
end)

T("keyboard_set1_and_irq1", function(expect)
	const kbc = Kbc.new()
	kbc:out8(0x64, 0x60)
	kbc:out8(0x60, 0x01) -- keyboard IRQ on, mouse IRQ off
	kbc:pressKey(0x1E) -- 'A' make
	expect(band(kbc:in8(0x64), 0x01) ~= 0, "OBF not set")
	expect(kbc:takeIrq1(), "IRQ1 not pending")
	expect(kbc:in8(0x60) == 0x1E, "make code")
	expect(not kbc:takeIrq1(), "IRQ1 leaked after drain")
	kbc:releaseKey(0x1E)
	expect(kbc:in8(0x60) == 0x9E, "break code")
	expect(not kbc:takeIrq12(), "mouse IRQ with keyboard data")
end)

T("mouse_packet_and_irq12", function(expect)
	const kbc = Kbc.new()
	kbc:out8(0x64, 0x60)
	kbc:out8(0x60, 0x03) -- both IRQs on
	kbc:out8(0x64, 0xD4)
	kbc:out8(0x60, 0xF4) -- enable data reporting
	expect(kbc:in8(0x60) == 0xFA, "enable ACK")
	kbc:mouseMove(10, -5, 1)
	expect(kbc:takeIrq12(), "IRQ12 not pending")
	const flags = kbc:in8(0x60)
	const dx = kbc:in8(0x60)
	const dy = kbc:in8(0x60)
	expect(band(flags, 0x08) ~= 0, "PS/2 always-1 bit")
	expect(band(flags, 0x01) ~= 0, "left button")
	expect(band(flags, 0x20) ~= 0, "negative Y sign")
	expect(dx == 10, "dx=" .. dx)
	expect(dy == 0xFB, string.format("dy=%02X", dy))
	expect(not kbc:takeIrq12(), "IRQ12 leaked after drain")
end)

T("mouse_enable_command", function(expect)
	const kbc = Kbc.new()
	kbc:out8(0x64, 0xD4)
	kbc:out8(0x60, 0xF4)
	expect(kbc:in8(0x60) == 0xFA, "mouse ACK")
	expect(not kbc:takeIrq1(), "mouse ACK leaked to IRQ1")
end)

T("mouse_reset_and_identify_answer_like_a_ps2_mouse", function(expect)
	-- SeaBIOS (INT 15h C2) and Windows' mouse detection reset the mouse and wait
	-- for BAT 0xAA plus device ID 0x00; with only the ACK, Windows found no mouse.
	const kbc = Kbc.new()
	local function send(byte)
		kbc:out8(0x64, 0xD4)
		kbc:out8(0x60, byte)
	end
	local function read()
		const s = kbc:in8(0x64)
		expect(band(s, 0x21) == 0x21, string.format("status=%02X not aux data", s))
		return kbc:in8(0x60)
	end
	send(0xFF)
	expect(read() == 0xFA, "reset ACK")
	expect(read() == 0xAA, "BAT passed")
	expect(read() == 0x00, "device ID after reset")
	send(0xF2)
	expect(read() == 0xFA, "identify ACK")
	expect(read() == 0x00, "standard mouse ID")
	send(0xF3)
	expect(read() == 0xFA, "set rate ACK")
	send(40)
	expect(read() == 0xFA, "rate parameter ACK")
	send(0xE9)
	expect(read() == 0xFA, "status ACK")
	expect(read() == 0x00, "reporting off after reset")
	expect(read() == 2, "default resolution")
	expect(read() == 40, "rate set to 40")
	kbc:mouseMove(3, 0, 0)
	expect(#kbc.queue == 0, "packet before reporting was enabled")
	send(0xF4)
	expect(read() == 0xFA, "enable ACK")
	kbc:out8(0x64, 0xA7) -- aux clock off
	kbc:mouseMove(3, 0, 0)
	expect(#kbc.queue == 0, "packet with the aux port disabled")
	kbc:out8(0x64, 0x20)
	expect(band(kbc:in8(0x60), 0x20) ~= 0, "config bit 5 after 0xA7")
	kbc:out8(0x64, 0xA8)
	kbc:mouseMove(3, 0, 0)
	expect(#kbc.queue == 3, "packet after 0xA8")
	kbc.queue = {}
	kbc:out8(0x64, 0xA9)
	expect(band(kbc:in8(0x64), 0x20) == 0, "aux test answer flagged as mouse data")
	expect(kbc:in8(0x60) == 0x00, "aux interface test passed")
end)

T("each_mouse_packet_byte_raises_irq12", function(expect)
	-- Windows' and SeaBIOS's IRQ12 handlers read one byte per interrupt.
	const kbc = Kbc.new()
	kbc:out8(0x64, 0x60)
	kbc:out8(0x60, 0x03)
	kbc.mouseEnabled = true
	kbc:mouseMove(1, 1, 0)
	for n = 1, 3 do
		expect(kbc:takeIrq12(), "no IRQ12 for packet byte " .. n)
		kbc:in8(0x60)
	end
	expect(not kbc:takeIrq12(), "IRQ12 after the packet")
end)

T("irq1_int9_reads_data_port", function(expect)
	const m = Machine.new({
		Memory = Memory,
		Cpu = Cpu,
		Pic = Pic,
		Kbc = Kbc,
	}, { memorySize = 1024 * 1024 })
	const cpu = m.cpu
	cpu:loadSeg("cs", 0x600)
	cpu:loadSeg("ds", 0x600)
	cpu:loadSeg("ss", 0x600)
	cpu.ip = 0x100
	cpu.r[5] = 0xFFFE
	cpu.flags = bor(cpu.flags, 0x200)
	cpu.halted = false
	-- Guest main loop: STI; HLT; JMP $
	const main = { 0xFB, 0xF4, 0xEB, 0xFE }
	for index, byte in ipairs(main) do
		m.mem:write8(0x6000 + 0x100 + index - 1, byte)
	end
	-- INT 09h: IN AL,60h; MOV [0300],AL; MOV AL,20h; OUT 20h,AL; IRET
	const handler = { 0xE4, 0x60, 0xA2, 0x00, 0x03, 0xB0, 0x20, 0xE6, 0x20, 0xCF }
	for index, byte in ipairs(handler) do
		m.mem:write8(0x6000 + 0x500 + index - 1, byte)
	end
	m.mem:write16(9 * 4, 0x0500)
	m.mem:write16(9 * 4 + 2, 0x0600)
	m.pic:out8(0x21, 0xFD) -- unmask IRQ1; default vector base is 08h
	m:pressKey(0x1E) -- 'A' make code
	m:run(40)
	expect(m.mem:read8(0x6300) == 0x1E, "INT 09 handler did not read 0x60")
	expect(#m.kbc.queue == 0, "KBC queue not drained")
end)

T("irq12_mouse_packet", function(expect)
	const m = Machine.new({
		Memory = Memory,
		Cpu = Cpu,
		Pic = Pic,
		Kbc = Kbc,
	}, { memorySize = 1024 * 1024 })
	const cpu = m.cpu
	cpu:loadSeg("cs", 0x600)
	cpu:loadSeg("ds", 0x600)
	cpu:loadSeg("ss", 0x600)
	cpu.ip = 0x100
	cpu.r[5] = 0xFFFE
	cpu.flags = bor(cpu.flags, 0x200)
	cpu.halted = false
	m.mem:write8(0x6000 + 0x100, 0xFB) -- STI
	m.mem:write8(0x6000 + 0x101, 0xF4) -- HLT
	m.mem:write8(0x6000 + 0x102, 0xEB)
	m.mem:write8(0x6000 + 0x103, 0xFE) -- JMP $
	-- INT 2Ch: read the three mouse bytes, EOI both PICs, IRET.
	const handler = {
		0xE4,
		0x60,
		0xA2,
		0x00,
		0x03,
		0xE4,
		0x60,
		0xA2,
		0x01,
		0x03,
		0xE4,
		0x60,
		0xA2,
		0x02,
		0x03,
		0xB0,
		0x20,
		0xE6,
		0xA0,
		0xE6,
		0x20,
		0xCF,
	}
	for index, byte in ipairs(handler) do
		m.mem:write8(0x6000 + 0x500 + index - 1, byte)
	end
	m.mem:write16(0x2C * 4, 0x0500)
	m.mem:write16(0x2C * 4 + 2, 0x0600)
	-- Remap/init both PICs: master 0x20 (+cascade), slave 0x28.
	for _, pair in ipairs({
		{ 0x20, 0x11 },
		{ 0x21, 0x20 },
		{ 0x21, 0x04 },
		{ 0x21, 0x01 },
		{ 0xA0, 0x11 },
		{ 0xA1, 0x28 },
		{ 0xA1, 0x02 },
		{ 0xA1, 0x01 },
	}) do
		m.pic:out8(pair[1], pair[2])
	end
	m.pic:out8(0x21, 0xFB) -- unmask cascade IRQ2
	m.pic:out8(0xA1, 0xEF) -- unmask slave IRQ4 (IRQ12)
	m.kbc:out8(0x64, 0x60)
	m.kbc:out8(0x60, 0x03) -- keyboard + mouse IRQs
	m.kbc.mouseEnabled = true -- as after the guest's 0xD4 0xF4
	m:mouseMove(10, -5, 1)
	m:run(40)
	expect(m.mem:read8(0x6300) == 0x29, "mouse flags=" .. m.mem:read8(0x6300))
	expect(m.mem:read8(0x6301) == 10, "dx=" .. m.mem:read8(0x6301))
	expect(m.mem:read8(0x6302) == 0xFB, "dy=" .. m.mem:read8(0x6302))
	expect(#m.kbc.queue == 0, "mouse queue not drained")
end)

T("output_port_read_write_and_reset_pulses", function(expect)
	const kbc = Kbc.new()
	kbc:out8(0x64, 0xD0)
	expect(kbc:in8(0x60) == 0x03, "default output port")
	kbc:out8(0x64, 0xD1)
	kbc:out8(0x60, 0xDD) -- A20 off, reset line high
	expect(kbc.a20Request == false, "D1 A20 off")
	expect(not kbc.resetRequested, "D1 with bit 0 set must not reset")
	expect(#kbc.queue == 0, "D1 data byte leaked to the keyboard")
	kbc:out8(0x64, 0xD0)
	expect(kbc:in8(0x60) == 0xDD, "output port write")
	kbc:out8(0x64, 0xFF) -- pulse nothing
	expect(not kbc.resetRequested, "0xFF pulses no lines")
	kbc:out8(0x64, 0xFE)
	expect(kbc.resetRequested, "0xFE pulses the CPU reset line")
	expect(#kbc.queue == 0, "0xFE is not acknowledged")
end)

T("pulse_reset_restarts_the_cpu", function(expect)
	for _, sequence in ipairs({
		{ 0xB0, 0xFE, 0xE6, 0x64 }, -- MOV AL,FEh ; OUT 64h,AL
		{ 0xB0, 0xD1, 0xE6, 0x64, 0xB0, 0xDE, 0xE6, 0x60 }, -- output port write with bit 0 clear
	}) do
		const m = Machine.new({
			Memory = Memory,
			Cpu = Cpu,
			Pic = Pic,
			Kbc = Kbc,
		}, { memorySize = 1024 * 1024 })
		const cpu = m.cpu
		cpu:loadSeg("cs", 0x600)
		cpu.ip = 0x100
		cpu.halted = false
		for index, byte in ipairs(sequence) do
			m.mem:write8(0x6000 + 0x100 + index - 1, byte)
		end
		m.mem:write8(0x6000 + 0x100 + #sequence, 0xEB)
		m.mem:write8(0x6000 + 0x101 + #sequence, 0xFE) -- JMP $
		m:run(#sequence // 2)
		expect(
			cpu.cs == 0xF000 and cpu.ip == 0xFFF0,
			("cpu at %04X:%04X, not the reset vector"):format(cpu.cs, cpu.ip)
		)
	end
end)

-- Audit 2026-12-03: only the byte in the output buffer may raise its IRQ.
T("interleaved_key_and_mouse_bytes_raise_only_the_front_device_irq", function(expect)
	const kbc = Kbc.new()
	kbc.config = 0x47 -- both IRQs on
	kbc.mouseEnabled = true
	kbc:mouseMove(1, 1, 1) -- three mouse bytes in front
	kbc:pressKey(0x1E) -- then a key
	expect(not kbc:takeIrq1(), "IRQ1 fired with a mouse byte in front")
	expect(kbc:takeIrq12(), "IRQ12 for the mouse packet")
	for i = 1, 3 do
		expect(band(kbc:in8(0x64), 0x20) ~= 0, "mouse byte " .. i .. " flagged aux")
		kbc:in8(0x60)
		if i < 3 then
			expect(kbc:takeIrq12(), "IRQ12 for mouse byte " .. (i + 1))
			expect(not kbc:takeIrq1(), "IRQ1 during the mouse packet")
		end
	end
	expect(kbc:takeIrq1(), "IRQ1 once the key byte reaches the buffer")
	expect(kbc:in8(0x60) == 0x1E, "key make code")
end)

T("extended_keys_send_e0_then_the_code", function(expect)
	const kbc = Kbc.new()
	kbc:pressExtendedKey(0xE048) -- up arrow
	kbc:releaseExtendedKey(0xE048)
	const bytes = {}
	for _ = 1, 4 do
		expect(kbc:takeIrq1(), "IRQ1 per byte")
		bytes[#bytes + 1] = string.format("%02X", kbc:in8(0x60))
	end
	expect(table.concat(bytes, " ") == "E0 48 E0 C8", "bytes " .. table.concat(bytes, " "))
end)

T("keyboard_identify_and_echo", function(expect)
	const kbc = Kbc.new()
	kbc:out8(0x60, 0xF2)
	expect(kbc:in8(0x60) == 0xFA and kbc:in8(0x60) == 0xAB, "identify")
	expect(kbc:in8(0x60) == 0x41, "translated MF2 id")
	kbc:out8(0x60, 0xEE)
	expect(kbc:in8(0x60) == 0xEE, "echo")
end)

T("output_queue_is_bounded_in_whole_packets", function(expect)
	const kbc = Kbc.new()
	kbc.mouseEnabled = true
	for _ = 1, 1000 do
		kbc:mouseMove(1, 1, 0)
	end
	expect(#kbc.queue == 255, "mouse bytes queued: " .. #kbc.queue)
	for _ = 1, 1000 do
		kbc:out8(0x64, 0x20)
	end
	expect(#kbc.queue == 256, "queue grew to " .. #kbc.queue)
end)

return TESTS
