--!nonstrict
-- SystemTests.lua -- 386/486 flat protected mode, paging, V86 and chipset state.

const band, bor, rshift = bit32.band, bit32.bor, bit32.rshift

const Memory = require("../core/Memory")
const Cpu = require("../core/Cpu")
const Vga = require("../core/Vga")
const Pic = require("../core/Pic")
const Pit = require("../core/Pit")
const Cmos = require("../core/Cmos")
const Machine = require("../core/Machine")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function freshMachine()
	return Machine.new({
		Memory = Memory,
		Cpu = Cpu,
		Vga = Vga,
		Pic = Pic,
		Pit = Pit,
		Cmos = Cmos,
	}, { memorySize = 16 * 1024 * 1024, cpu = { cpuLevel = "486" } })
end

local function putCode(m, addr, bytes)
	for index = 1, #bytes do
		m.mem:write8(addr + index - 1, bytes[index])
	end
end

local function writeDescriptor(m, addr, base, limit, access, flags)
	m.mem:write16(addr, band(limit, 0xFFFF))
	m.mem:write16(addr + 2, band(base, 0xFFFF))
	m.mem:write8(addr + 4, band(rshift(base, 16), 0xFF))
	m.mem:write8(addr + 5, access)
	m.mem:write8(addr + 6, bor(band(rshift(limit, 16), 0x0F), band(flags, 0xF0)))
	m.mem:write8(addr + 7, band(rshift(base, 24), 0xFF))
end

local function flat32(m)
	const cpu = m.cpu
	cpu.cr0 = 1
	cpu.cr[0] = 1
	cpu.cs, cpu.ds, cpu.es, cpu.ss = 8, 0x10, 0x10, 0x10
	for _, reg in ipairs({ "cs", "ds", "es", "ss" }) do
		cpu.segBase[reg] = 0
		cpu.segSel[reg] = cpu[reg]
		cpu.segLimit[reg] = 0xFFFFFFFF
		cpu.segFlags[reg] = 0x40
	end
	cpu.segSel.cs = 8
	cpu.segFlags.cs = 0x40
	cpu.ip = 0x1000
	cpu.flags = 2
	cpu:setSP(0x8000)
	-- GDT with null, flat code and flat data descriptors at 0x3000.
	writeDescriptor(m, 0x3000 + 8, 0, 0xFFFFF, 0x9A, 0xCF)
	writeDescriptor(m, 0x3000 + 16, 0, 0xFFFFF, 0x92, 0xCF)
	cpu.gdtr = { base = 0x3000, limit = 0x1F }
end

T("flat32_alu_addressing", function(expect)
	const m = freshMachine()
	flat32(m)
	putCode(m, 0x1000, {
		0xB8,
		0x00,
		0x00,
		0x01,
		0x00, -- MOV EAX,0x10000
		0x05,
		0x56,
		0x34,
		0x02,
		0x00, -- ADD EAX,0x23456
		0xC1,
		0xE0,
		0x04, -- SHL EAX,4
		0xBB,
		0x03,
		0x00,
		0x00,
		0x00, -- MOV EBX,3
		0xF7,
		0xE3, -- MUL EBX
		0x89,
		0x43,
		0x04, -- MOV [EBX+4],EAX
		0x8B,
		0x4B,
		0x04, -- MOV ECX,[EBX+4]
		0xF4,
	})
	m:run(8)
	expect(m.cpu:rr32(0) == 0x99D020, string.format("EAX=%08X", m.cpu:rr32(0)))
	expect(m.cpu:rr32(2) == 0, string.format("EDX=%08X", m.cpu:rr32(2)))
	expect(m.cpu:rr32(1) == 0x99D020, string.format("ECX=%08X", m.cpu:rr32(1)))
	expect(m.mem:read32(7) == 0x99D020, "SIB/displacement store")
end)

T("paging_translation", function(expect)
	const m = freshMachine()
	flat32(m)
	m.mem.a20 = true
	-- PDE0: 4 MiB identity page for code/stack/GDT.
	-- PDE1: virtual 0x400000 -> physical 0x800000 (both 4 MiB aligned).
	m.mem:write32(0x2000, 0x00000083)
	m.mem:write32(0x2004, 0x00800083)
	m.mem:write32(0x00800000, 0xAABBCCDD)
	const cpu = m.cpu
	cpu.cr3 = 0x2000
	cpu.cr[3] = 0x2000
	cpu.cr0 = bor(1, 0x80000000)
	cpu.cr[0] = cpu.cr0
	putCode(m, 0x1000, {
		0xA1,
		0x00,
		0x00,
		0x40,
		0x00, -- MOV EAX,[0x400000]
		0xA3,
		0x04,
		0x00,
		0x40,
		0x00, -- MOV [0x400004],EAX
		0x8B,
		0x0D,
		0x04,
		0x00,
		0x40,
		0x00, -- MOV ECX,[0x400004]
		0xF4,
	})
	m:run(5)
	expect(m.cpu:rr32(0) == 0xAABBCCDD, string.format("EAX=%08X", m.cpu:rr32(0)))
	expect(m.cpu:rr32(1) == 0xAABBCCDD, string.format("ECX=%08X", m.cpu:rr32(1)))
	expect(m.mem:read32(0x00800004) == 0xAABBCCDD, "physical alias write")
	expect(m.cpu.pageFaults == 0, "unexpected page fault")
end)

T("paging_page_fault", function(expect)
	const m = freshMachine()
	flat32(m)
	m.mem.a20 = true
	m.mem:write32(0x2000, 0x00000083) -- PDE0 identity
	m.mem:write32(0x2008, 0x00000000) -- PDE2 (virtual 0x800000) not present
	const cpu = m.cpu
	cpu.cr3 = 0x2000
	cpu.cr[3] = 0x2000
	cpu.cr0 = bor(1, 0x80000000)
	cpu.cr[0] = cpu.cr0
	-- IDT gate 14 -> 32-bit interrupt gate, selector 8, offset 0x6000.
	cpu.idtr = { base = 0x5000, limit = 0x7FF }
	const gate = 0x5000 + 14 * 8
	m.mem:write16(gate, 0x6000)
	m.mem:write16(gate + 2, 8)
	m.mem:write8(gate + 4, 0)
	m.mem:write8(gate + 5, 0x8E)
	m.mem:write16(gate + 6, 0)
	-- Handler records delivery then returns.
	putCode(m, 0x6000, {
		0xC7,
		0x05,
		0x00,
		0x40,
		0x00,
		0x00,
		0x34,
		0x12,
		0x00,
		0x00, -- MOV DWORD [0x4000],0x1234
		0x58, -- POP EAX: discard the #PF error code
		0xCF, -- IRETD
	})
	putCode(m, 0x1000, {
		0xA1,
		0x00,
		0x00,
		0x80,
		0x00, -- MOV EAX,[0x800000]
		0xF4,
	})
	m.cpu:step() -- fault delivery
	expect(cpu.pageFaults == 1, "pageFaults=" .. cpu.pageFaults)
	expect(cpu.lastPageFault ~= nil, "no lastPageFault")
	expect(cpu.lastPageFault and cpu.lastPageFault.errorCode == 0, "errorCode")
	expect(cpu.ip == 0x6000, string.format("handler ip=%X", cpu.ip))
	m.cpu:step() -- handler MOV
	expect(m.mem:read32(0x4000) == 0x1234, "handler did not run")
	m.cpu:step() -- POP error code
	m.cpu:step() -- IRETD
	expect(cpu.ip == 0x1000 or cpu.ip == 0x1005, string.format("return ip=%X", cpu.ip))
end)

T("v86_entry_and_execution", function(expect)
	const m = freshMachine()
	flat32(m)
	const cpu = m.cpu
	-- IRETD frame: GS FS DS ES SS ESP EFLAGS CS EIP
	cpu:push32(0) -- GS
	cpu:push32(0) -- FS
	cpu:push32(0) -- DS
	cpu:push32(0) -- ES
	cpu:push32(0x2000) -- SS
	cpu:push32(0xFFFE) -- ESP
	cpu:push32(0x00020202) -- EFLAGS, VM=1, IF=1
	cpu:push32(0x1000) -- CS
	cpu:push32(0x00000000) -- EIP
	putCode(m, 0x1000, { 0xCF }) -- IRETD
	putCode(m, 0x10000, { 0xB8, 0x34, 0x12, 0xF4 }) -- MOV AX,0x1234; HLT
	m.cpu:step()
	expect(cpu:isV86(), "not in V86")
	expect(cpu:cpl() == 3, "CPL=" .. cpu:cpl())
	expect(cpu.cs == 0x1000, string.format("CS=%04X", cpu.cs))
	expect(cpu.segBase.cs == 0x10000, string.format("CS base=%X", cpu.segBase.cs))
	expect(cpu.ip == 0, string.format("EIP=%X", cpu.ip))
	m.cpu:step()
	expect(cpu.r[1] == 0x1234, string.format("AX=%04X", cpu.r[1]))
end)

T("vga_modes_12_13_and_text", function(expect)
	const m = freshMachine()
	const vga = m.vga
	expect(vga:setMode(0x12), "mode 12 rejected")
	expect(vga:width() == 640 and vga:height() == 480, "mode 12 geometry")
	vga:write8(0xA0000, 0x0F)
	expect(vga:read8(0xA0000) == 0x0F, "planar write/read")
	const planar = vga:snapshotRGBA()
	expect(buffer.len(planar) == 640 * 480 * 4, "mode 12 RGBA size")

	expect(vga:setMode(0x13), "mode 13 rejected")
	expect(vga:width() == 320 and vga:height() == 200, "mode 13 geometry")
	vga:write8(0xA0000, 0x0F)
	expect(vga:read8(0xA0000) == 0x0F, "linear write/read")
	const linear = vga:snapshotRGBA()
	expect(buffer.len(linear) == 320 * 200 * 4, "mode 13 RGBA size")

	expect(vga:setMode(0x03), "mode 3 rejected")
	expect(vga:isTextMode(), "mode 3 not text")
	vga:writeText(0, 0, "RVPC", 0x0F)
	expect(m.mem:read8(0xB8000) == string.byte("R"), "text cell")
end)

T("pic_ocw3_selects_irr_or_isr_and_polls", function(expect)
	const pic = Pic.new()
	pic:out8(0x20, 0x11)
	pic:out8(0x21, 0x20)
	pic:out8(0x21, 0x04)
	pic:out8(0x21, 0x01)
	pic:out8(0x21, 0x00) -- unmask everything
	pic:raise(3)
	pic:out8(0x20, 0x0A) -- OCW3: read IRR
	expect(pic:in8(0x20) == 0x08, "IRR read after OCW3 0Ah")
	pic:out8(0x20, 0x0B) -- OCW3: read ISR
	expect(pic:in8(0x20) == 0x00, "ISR read after OCW3 0Bh")
	pic:out8(0x20, 0x0C) -- OCW3: poll
	expect(pic:in8(0x20) == 0x83, "poll returns 80h | level")
	pic:out8(0x20, 0x0B)
	expect(pic:in8(0x20) == 0x08, "poll acknowledged the request")
	pic:out8(0x20, 0x0C)
	expect(pic:in8(0x20) == 0x00, "poll with nothing pending")
end)

T("pic_program_and_eoi", function(expect)
	const pic = Pic.new()
	-- Master: ICW1 edge, ICW2 base 0x20, ICW3 cascade IRQ2, ICW4 8086 mode.
	pic:out8(0x20, 0x11)
	pic:out8(0x21, 0x20)
	pic:out8(0x21, 0x04)
	pic:out8(0x21, 0x01)
	pic:out8(0xA0, 0x11)
	pic:out8(0xA1, 0x28)
	pic:out8(0xA1, 0x02)
	pic:out8(0xA1, 0x01)
	expect(pic.master.vectorBase == 0x20, "master base")
	expect(pic.slave.vectorBase == 0x28, "slave base")
	pic:out8(0x21, 0xFA) -- unmask IRQ0 and the IRQ2 cascade, mask IRQ1
	pic:raise(0)
	expect(pic:nextPending() == 0x20, "IRQ0 vector")
	const vector, irq = pic:acknowledge()
	expect(vector == 0x20 and irq == 0, "ack IRQ0")
	expect(pic.master.isr == 0x01, "ISR")
	pic:eoi(nil)
	expect(pic.master.isr == 0, "EOI did not clear ISR")
	pic:raise(1)
	expect(pic:nextPending() == nil, "masked IRQ1 delivered")
	pic:out8(0xA1, 0xFE) -- unmask slave IRQ0
	pic:raise(8)
	expect(pic:nextPending() == 0x28, "slave IRQ8 vector")
	const v2 = pic:acknowledge()
	expect(v2 == 0x28, "ack IRQ8")
	pic:eoi(8)
	expect(pic.slave.isr == 0 and pic.master.isr == 4, "slave EOI leaves the master's IR2")
	pic:eoi(nil)
	expect(pic.master.isr == 0, "master EOI")
end)

T("pit_counter_and_irq", function(expect)
	const pit = Pit.new()
	pit:out8(0x43, 0x34) -- channel 0, LSB/MSB, mode 2, binary
	pit:out8(0x40, 0xE8)
	pit:out8(0x40, 0x03) -- divisor 1000
	expect(pit.channels[1].reload == 1000, "reload")
	const before = pit.channels[1].counter
	pit:advance(10)
	const after = pit.channels[1].counter
	expect(after ~= before, "counter did not advance")
	expect(not pit:advance(100), "IRQ before wrap")
	expect(pit:advance(2000), "IRQ on wrap")
	expect(pit.irqPending, "irqPending")
end)

T("pit_mode_3_counts_down_by_two_twice_per_period", function(expect)
	const pit = Pit.new()
	pit:out8(0x43, 0x36) -- channel 0, LSB/MSB, mode 3
	pit:out8(0x40, 0xE8)
	pit:out8(0x40, 0x03) -- divisor 1000
	const function count()
		pit:out8(0x43, 0x00)
		const low = pit:in8(0x40)
		return low + pit:in8(0x40) * 256
	end
	expect(count() == 1000, "loaded")
	pit:advance(10)
	expect(count() == 980, "10 clocks later")
	pit:advance(489)
	expect(count() == 2, "end of the first half")
	pit:advance(1)
	expect(count() == 1000 and not pit.irqPending, "second half")
	expect(not pit:advance(499) and count() == 2, "end of the period")
	expect(pit:advance(1) and count() == 1000, "IRQ and reload")
	pit:out8(0x43, 0x36)
	pit:out8(0x40, 0)
	pit:out8(0x40, 0) -- the BIOS default, 65536
	expect(count() == 0, "65536 reads as 0")
	pit:advance(3)
	expect(count() == 0xFFFA, "65536 less 6")
end)

-- What a guest reads after latching a channel's count.
local function pitCount(pit, index)
	pit:out8(0x43, index * 64)
	const low = pit:in8(0x40 + index)
	return low + pit:in8(0x40 + index) * 256
end

local function pitWrite(pit, index, count)
	pit:out8(0x40 + index, band(count, 0xFF))
	pit:out8(0x40 + index, count // 256)
end

local function nullCount(pit, index)
	pit:out8(0x43, 0xE0 + 2 ^ (index + 1)) -- read-back, status only
	return band(pit:in8(0x40 + index), 0x40) ~= 0
end

T("pit_counts_in_bcd", function(expect)
	const pit = Pit.new()
	pit:out8(0x43, 0x35) -- channel 0, mode 2, BCD
	pitWrite(pit, 0, 0x1000)
	expect(pitCount(pit, 0) == 0x1000, "count as written")
	pit:advance(1)
	expect(pitCount(pit, 0) == 0x0999, ("borrow: %04X"):format(pitCount(pit, 0)))
	expect(pit:stepsToIrq0() == 999, "steps to IRQ0")
	expect(not pit:advance(998) and pit:advance(1), "period of 1000")
	pit:out8(0x43, 0x35)
	pitWrite(pit, 0, 0)
	expect(pitCount(pit, 0) == 0, "10000 reads as 0")
	expect(not pit:advance(9999) and pit:advance(1), "0 stands for 10000")
	pit:out8(0x43, 0x37) -- mode 3 by two
	pitWrite(pit, 0, 0x0100)
	pit:advance(10)
	expect(pitCount(pit, 0) == 0x0080, "mode 3")
	pit:out8(0x43, 0x31) -- mode 0 runs on from 9999
	pitWrite(pit, 0, 0x0005)
	expect(pit:advance(5), "terminal count")
	pit:advance(1)
	expect(pitCount(pit, 0) == 0x9999, ("after 0: %04X"):format(pitCount(pit, 0)))
end)

T("pit_new_count_waits_for_the_period", function(expect)
	for _, batch in { 1, 7, 1000 } do
		const pit = Pit.new()
		-- Counts until the next IRQ0, in steps of at most `batch`.
		local function untilIrq()
			local counts = 0
			while true do
				const steps = math.min(batch, pit:stepsToIrq0())
				counts += steps
				if pit:advance(steps) then
					return counts
				end
			end
		end
		pit:out8(0x43, 0x34) -- mode 2: after the whole period
		pitWrite(pit, 0, 1000)
		pit:advance(300)
		pitWrite(pit, 0, 200)
		expect(nullCount(pit, 0), "null count while the old count runs")
		expect(untilIrq() == 700, "mode 2 cut the period short")
		expect(not nullCount(pit, 0), "null count after the reload")
		expect(untilIrq() == 200, "mode 2 kept the old count")
		pit:out8(0x43, 0x36) -- mode 3: after half of it
		pitWrite(pit, 0, 1000)
		pit:advance(300)
		pitWrite(pit, 0, 200)
		expect(untilIrq() == 200 + 100, "mode 3, first half")
		pit:advance(150)
		pitWrite(pit, 0, 600)
		expect(untilIrq() == 50, "mode 3, second half")
		expect(untilIrq() == 600, "mode 3 kept the old count")
	end
end)

T("pit_wrap_between_the_two_bytes_keeps_the_old_count", function(expect)
	const pit = Pit.new()
	pit:out8(0x43, 0x34)
	pitWrite(pit, 0, 0x0400)
	pit:out8(0x40, 0x02) -- half of 0x0102
	pit:in8(0x40) -- reads and writes keep their own byte order
	expect(pit:advance(0x0400) and pit:stepsToIrq0() == 0x0400, "loaded half a count")
	pit:out8(0x40, 0x01)
	expect(pit:advance(0x0400) and pit:stepsToIrq0() == 0x0102, "whole count lost")
end)

T("pit_control_word_stops_the_channel", function(expect)
	const pit = Pit.new()
	pit:out8(0x43, 0x34)
	expect(nullCount(pit, 0) and not pit:advance(200000), "IRQ without a count")
	pit:out8(0x40, 0x10)
	expect(not pit:advance(200000), "IRQ after one byte of two")
	pit:out8(0x40, 0)
	expect(not nullCount(pit, 0) and pit:advance(16), "count did not start it")
	-- In mode 0 the first byte stops a running count.
	pit:out8(0x43, 0x30)
	pitWrite(pit, 0, 100)
	pit:advance(90)
	pit:out8(0x40, 50)
	expect(not pit:advance(1000), "mode 0 ran on after the first byte")
	pit:out8(0x40, 0)
	expect(not pit:advance(49) and pit:advance(1), "mode 0 after the second")
end)

T("pit_readback_latches_status_then_count", function(expect)
	const pit = Pit.new()
	pit:out8(0x43, 0xB0) -- channel 2, LSB/MSB, mode 0, binary
	pit:out8(0x42, 0xFF)
	pit:out8(0x42, 0xFF)
	pit:advance(0x0123)
	pit:out8(0x43, 0xC8) -- read-back: latch count AND status of channel 2
	const status = pit:in8(0x42)
	expect(band(status, 0x3E) == 0x30, string.format("status access/mode=%02X", status))
	const low = pit:in8(0x42)
	const high = pit:in8(0x42)
	const count = high * 256 + low
	expect(count == 0xFFFF - 0x0123, string.format("count=%04X", count))
	pit:advance(50) -- a latched count must not follow the live counter
	pit:out8(0x43, 0xD8) -- count only (bit 4 set): no status byte this time
	expect(
		pit:in8(0x42) == band(0xFFFF - 0x0123 - 50, 0xFF),
		"count-only latch returned a status byte"
	)
end)

T("timer_divisor_scales_pit_against_instructions", function(expect)
	const slow = freshMachine()
	const fast = freshMachine()
	fast.timerDivisor = 4
	for _, m in { slow, fast } do
		m.pit:out8(0x43, 0x34) -- channel 0, LSB/MSB, mode 2
		m.pit:out8(0x40, 0x00)
		m.pit:out8(0x40, 0x00) -- reload 0x10000
		putCode(m, 0xF0000, { 0xEB, 0xFE }) -- JMP $
		m.cpu:loadSeg("cs", 0xF000)
		m.cpu.ip = 0
		m.cpu.cs = 0xF000
	end
	const before = slow.pit.channels[1].counter
	slow:run(400)
	fast:run(400)
	const slowTicks = before - slow.pit.channels[1].counter
	const fastTicks = before - fast.pit.channels[1].counter
	expect(slowTicks == 400, "default divisor ticks=" .. slowTicks)
	expect(fastTicks == 100, "divisor 4 ticks=" .. fastTicks)
end)

T("pit_channel0_divisor_slows_irq0_only", function(expect)
	const m = freshMachine()
	m.pit.channel0Divisor = 8
	for _, port in { 0x40, 0x42 } do
		m.pit:out8(0x43, if port == 0x40 then 0x34 else 0xB4)
		m.pit:out8(port, 0x00)
		m.pit:out8(port, 0x00)
	end
	const before0 = m.pit.channels[1].counter
	const before2 = m.pit.channels[3].counter
	for _ = 1, 400 do
		m.pit:advance(1)
	end
	expect(
		before0 - m.pit.channels[1].counter == 50,
		"ch0 ticks=" .. (before0 - m.pit.channels[1].counter)
	)
	expect(
		before2 - m.pit.channels[3].counter == 400,
		"ch2 ticks=" .. (before2 - m.pit.channels[3].counter)
	)
end)

T("cmos_memory_and_shutdown", function(expect)
	const cmos = Cmos.new({ memorySize = 32 * 1024 * 1024 })
	cmos:out8(0x70, 0x30)
	const low = cmos:in8(0x71)
	cmos:out8(0x70, 0x31)
	const high = cmos:in8(0x71)
	expect(low == 0x00 and high == 0x7C, string.format("extmem=%02X%02X", high, low))
	cmos:out8(0x70, 0x0F)
	cmos:out8(0x71, 0x0A)
	cmos:out8(0x70, 0x0F)
	expect(cmos:in8(0x71) == 0x0A, "shutdown byte")
	cmos:out8(0x70, 0x0B)
	expect(cmos:in8(0x71) == 0x02, "status B")
end)

-- Win98's ESDI_506 claims a legacy-controller disk only when CMOS 0x12 lists
-- it; the layout matches QEMU's (type 0xF -> 47 in 0x19, params at 0x1B).
T("cmos_rtc_date_config", function(expect)
	const cmos = Cmos.new({ rtcDate = { year = 1999, month = 6, day = 1 } })
	local function reg(index)
		cmos:out8(0x70, index)
		return cmos:in8(0x71)
	end
	expect(reg(0x09) == 0x99 and reg(0x08) == 0x06 and reg(0x07) == 0x01, "BCD date 99-06-01")
	expect(reg(0x32) == 0x19, "century 19")
	expect(reg(0x06) == 3, "1999-06-01 is a Tuesday")
	cmos:setDate(2026, 1, 1)
	expect(reg(0x06) == 5, "2026-01-01 is a Thursday")
end)

T("cmos_fixed_disk_type_47", function(expect)
	const cmos = Cmos.new({ hardDisks = { { cylinders = 1040, heads = 16, sectors = 63 } } })
	local function reg(index)
		cmos:out8(0x70, index)
		return cmos:in8(0x71)
	end
	expect(reg(0x12) == 0xF0, string.format("0x12=%02X", reg(0x12)))
	expect(reg(0x19) == 47 and reg(0x1A) == 0, "extended types")
	expect(
		reg(0x1B) == 0x10 and reg(0x1C) == 0x04 and reg(0x1D) == 16 and reg(0x23) == 63,
		"type 47 params"
	)
	local sum = 0
	for index = 0x10, 0x2D do
		sum += reg(index)
	end
	expect(reg(0x2E) * 256 + reg(0x2F) == sum, "checksum")
	expect(Cmos.new():in8(0x71) ~= nil, "no-disk construction")
	const bare = Cmos.new()
	bare:out8(0x70, 0x12)
	expect(bare:in8(0x71) == 0, "no disks -> 0x12 = 0")
end)

T("rtc_periodic_irq8_status_c", function(expect)
	const m = freshMachine()
	const io = m.cpu.io
	-- SeaBIOS programs status A=0x26 (1024 Hz periodic) and then enables
	-- PIE in status B when INT 15h/AH=86h arms a user timer.
	io.out8(0x70, 0x0A)
	io.out8(0x71, 0x26)
	io.out8(0x70, 0x0B)
	io.out8(0x71, 0x42) -- 24-hour + periodic interrupt enable
	io.out8(0x70, 0x0B)
	expect(io.in8(0x71) == 0x42, "status B readback")
	io.out8(0x70, 0x0C)
	expect(io.in8(0x71) == 0x00, "status C initially clear")
	-- IF=0 so the IRQ stays pending in the PIC and is observable.
	putCode(m, 0x1000, { 0x90, 0xEB, 0xFD }) -- NOP; JMP $
	m.cpu.cs = 0
	m.cpu.segBase.cs = 0
	m.cpu.segSel.cs = 0
	m.cpu.segLimit.cs = 0xFFFF
	m.cpu.segFlags.cs = 0
	m.cpu.ip = 0x1000
	m.cpu.flags = 2
	m:run(1300)
	expect(band(m.pic.slave.irr, 1) ~= 0, "RTC periodic did not set slave IRQ0")
	io.out8(0x70, 0x0C)
	expect(band(io.in8(0x71), 0x40) ~= 0, "status C PF not set")
	expect(io.in8(0x71) == 0x00, "status C did not clear on read")
end)

-- Hardware task switches: task A runs flat-32 at selector 8 with its TSS
-- pre-loaded into TR (LTR ran earlier in a real guest). Task B's TSS holds a
-- register image; the tests verify save/restore, back-link/NT nesting and the
-- busy-bit bookkeeping in both directions.
const NT_FLAG = 0x4000

local function taskSwitchSetup(m)
	flat32(m)
	const cpu = m.cpu
	-- Task A TSS at 0x4000 (selector 0x28, busy like LTR leaves it), task B
	-- TSS at 0x5000 (selector 0x20, available).
	writeDescriptor(m, 0x3028, 0x4000, 0x67, 0x8B, 0)
	writeDescriptor(m, 0x3020, 0x5000, 0x67, 0x89, 0)
	cpu.gdtr = { base = 0x3000, limit = 0x37 }
	-- B's register image: resume at 0x2000 with EAX=0xBEEF, stack at 0x7000.
	m.mem:write32(0x5000 + 0x1C, 0)
	m.mem:write32(0x5000 + 0x20, 0x2000)
	m.mem:write32(0x5000 + 0x24, 2)
	m.mem:write32(0x5000 + 0x28, 0xBEEF)
	m.mem:write32(0x5000 + 0x38, 0x7000)
	m.mem:write32(0x5000 + 0x48, 0x10)
	m.mem:write32(0x5000 + 0x4C, 8)
	m.mem:write32(0x5000 + 0x50, 0x10)
	m.mem:write32(0x5000 + 0x54, 0x10)
	m.mem:write32(0x5000 + 0x58, 0)
	m.mem:write32(0x5000 + 0x5C, 0)
	cpu.tr = 0x28
	cpu.trBase = 0x4000
	cpu.trLimit = 0x67
	cpu.tr32 = true
	-- IDT with one task gate for INT 0x80 pointing at B's TSS.
	cpu.idtr = { base = 0x6000, limit = 0x7FF }
	writeDescriptor(m, 0x6400, 0, 0x20, 0x85, 0)
	m.mem:write16(0x6400 + 2, 0x20)
	putCode(m, 0x1000, {
		0xB8,
		0x11,
		0x11,
		0x00,
		0x00, -- MOV EAX,0x1111
	})
	putCode(m, 0x2000, {
		0xBB,
		0x22,
		0x22,
		0x00,
		0x00, -- MOV EBX,0x2222
		0xF4, -- HLT
	})
	return cpu
end

T("task_gate_interrupt", function(expect)
	const m = freshMachine()
	const cpu = taskSwitchSetup(m)
	putCode(m, 0x1005, { 0xCD, 0x80, 0xF4 }) -- INT 0x80; HLT
	m:run(40)
	expect(cpu:rr32(3) == 0x2222, string.format("EBX=%08X", cpu:rr32(3)))
	expect(cpu:rr32(0) == 0xBEEF, string.format("EAX=%08X", cpu:rr32(0)))
	expect(cpu.tr == 0x20, string.format("TR=%04X", cpu.tr))
	expect(band(cpu.flags, NT_FLAG) ~= 0, "NT set in the new task")
	expect(m.mem:read16(0x5000) == 0x28, string.format("back-link=%04X", m.mem:read16(0x5000)))
	expect(m.mem:read32(0x4000 + 0x20) == 0x1007, "A saved EIP after INT")
	expect(m.mem:read32(0x4000 + 0x28) == 0x1111, "A saved EAX")
	expect(m.mem:read32(0x4000 + 0x4C) == 8, "A saved CS")
	expect(m.mem:read8(0x3020 + 5) == 0x8B, "B marked busy")
	expect(m.mem:read8(0x3028 + 5) == 0x8B, "A stays busy on a nested switch")
end)

T("task_switch_iret_backlink", function(expect)
	const m = freshMachine()
	const cpu = taskSwitchSetup(m)
	putCode(m, 0x1005, { 0xCD, 0x80, 0xB9, 0x33, 0x33, 0x00, 0x00, 0xF4 }) -- INT 0x80; MOV ECX,0x3333; HLT
	putCode(m, 0x2000, { 0xCF, 0xF4 }) -- IRET (task switch); HLT
	m:run(60)
	expect(cpu:rr32(1) == 0x3333, string.format("ECX=%08X", cpu:rr32(1)))
	expect(cpu:rr32(0) == 0x1111, string.format("EAX=%08X", cpu:rr32(0)))
	expect(cpu.tr == 0x28, string.format("TR=%04X", cpu.tr))
	expect(cpu.ip == 0x100D, string.format("EIP=%04X", cpu.ip))
	expect(m.mem:read8(0x3028 + 5) == 0x8B, "resumed task stays busy")
	expect(m.mem:read8(0x3020 + 5) == 0x89, "returning task unbusies")
end)

T("task_switch_far_jmp", function(expect)
	const m = freshMachine()
	const cpu = taskSwitchSetup(m)
	-- Far JMP to the TSS: no nesting, so no back-link, no NT, and A unbusies.
	putCode(m, 0x1005, { 0xEA, 0x00, 0x00, 0x00, 0x00, 0x20, 0x00, 0xF4 })
	m:run(40)
	expect(cpu:rr32(3) == 0x2222, string.format("EBX=%08X", cpu:rr32(3)))
	expect(cpu:rr32(0) == 0xBEEF, string.format("EAX=%08X", cpu:rr32(0)))
	expect(cpu.tr == 0x20, string.format("TR=%04X", cpu.tr))
	expect(band(cpu.flags, NT_FLAG) == 0, "no NT on a JMP switch")
	expect(m.mem:read16(0x5000) == 0, "no back-link on a JMP switch")
	expect(m.mem:read8(0x3020 + 5) == 0x8B, "B marked busy")
	expect(m.mem:read8(0x3028 + 5) == 0x89, "A unbusies on a JMP switch")
end)

-- CWSDPMI starts its client with a far JMP to a TSS whose segments are in the
-- LDT that the TSS names.
T("task_switch_loads_ldt", function(expect)
	const m = freshMachine()
	const cpu = taskSwitchSetup(m)
	writeDescriptor(m, 0x3030, 0x7800, 0x1F, 0x82, 0) -- 30: an LDT
	writeDescriptor(m, 0x7808, 0x9000, 0xFFFF, 0x92, 0x40) -- 0C: data
	writeDescriptor(m, 0x7810, 0, 0xFFFFF, 0x9A, 0xC0) -- 14: code
	m.mem:write16(0x5000 + 0x60, 0x30)
	m.mem:write32(0x5000 + 0x4C, 0x14)
	m.mem:write32(0x5000 + 0x54, 0x0C)
	putCode(m, 0x1005, { 0xEA, 0x00, 0x00, 0x00, 0x00, 0x20, 0x00, 0xF4 })
	putCode(m, 0x2000, { 0xC6, 0x05, 0x10, 0, 0, 0, 0x5A, 0xF4 }) -- MOV byte [10h],5Ah; HLT
	m:run(40)
	expect(cpu.ldtr == 0x30, string.format("LDTR=%04X", cpu.ldtr))
	expect(cpu.cs == 0x14, string.format("CS=%04X", cpu.cs))
	expect(m.mem:read8(0x9010) == 0x5A, "DS from the new LDT")
	expect(band(cpu.cr0, 8) ~= 0, "a task switch sets CR0.TS")
end)

T("task_switch_bad_ldt", function(expect)
	const m = freshMachine()
	const cpu = taskSwitchSetup(m)
	m.mem:write16(0x5000 + 0x60, 0x10) -- a data segment
	writeDescriptor(m, 0x6000 + 10 * 8, 8, 0x1800, 0x8E, 0) -- #TS handler
	putCode(m, 0x1800, { 0x59, 0xF4 }) -- POP ECX; HLT
	putCode(m, 0x1005, { 0xEA, 0x00, 0x00, 0x00, 0x00, 0x20, 0x00, 0xF4 })
	m:run(40)
	expect(cpu:rr32(1) == 0x10, string.format("#TS error code %X", cpu:rr32(1)))
	expect(cpu.tr == 0x20, "the fault belongs to the new task")
	expect(m.mem:read32(0x6FF4) == 0x2000, string.format("EIP=%X", m.mem:read32(0x6FF4)))
end)

T("task_switch_to_v86", function(expect)
	const m = freshMachine()
	const cpu = taskSwitchSetup(m)
	m.mem:write32(0x5000 + 0x20, 0x10)
	m.mem:write32(0x5000 + 0x24, 0x23002) -- VM, IOPL 3
	m.mem:write32(0x5000 + 0x38, 0x100)
	m.mem:write32(0x5000 + 0x4C, 0x200)
	m.mem:write32(0x5000 + 0x50, 0x700)
	m.mem:write32(0x5000 + 0x54, 0x900)
	putCode(m, 0x1005, { 0xEA, 0x00, 0x00, 0x00, 0x00, 0x20, 0x00, 0xF4 })
	putCode(m, 0x2010, { 0xC6, 0x06, 0x10, 0x00, 0x5A, 0xEB, 0xFE }) -- MOV byte [10h],5Ah; JMP $
	m:run(40)
	expect(cpu:isV86(), "VM taken from the TSS")
	expect(m.mem:read8(0x9010) == 0x5A, "DS is a paragraph")
end)

-- A far CALL or JMP may name a task gate instead of the TSS itself. The gate's
-- DPL decides who may use it, not the TSS's.
T("task_gate_far_transfer", function(expect)
	for _, op in { 0x9A, 0xEA } do
		const m = freshMachine()
		const cpu = taskSwitchSetup(m)
		writeDescriptor(m, 0x3030, 0, 0, 0x85, 0)
		m.mem:write16(0x3032, 0x20)
		putCode(m, 0x1005, { op, 0, 0, 0, 0, 0x30, 0, 0xB9, 0x33, 0x33, 0, 0, 0xF4 })
		if op == 0x9A then
			putCode(m, 0x2000, { 0xCF }) -- IRET
		end
		m:run(40)
		if op == 0x9A then
			expect(cpu:rr32(1) == 0x3333, string.format("back after CALL, ECX=%X", cpu:rr32(1)))
			expect(m.mem:read16(0x5000) == 0x28, "CALL writes the back-link")
			expect(m.mem:read8(0x3025) == 0x89, "B is free again")
		else
			expect(cpu:rr32(3) == 0x2222, string.format("JMP, EBX=%X", cpu:rr32(3)))
			expect(cpu.tr == 0x20, string.format("TR=%X", cpu.tr))
			expect(band(cpu.flags, NT_FLAG) == 0, "no NT after JMP")
			expect(m.mem:read8(0x302D) == 0x89, "A is free after JMP")
		end
	end
end)

T("task_switch_far_faults", function(expect)
	-- { vector, error code, selector, TSS access, gate access, the gate's TSS }
	for index, case in
		{
			{ 13, 0x20, 0x20, 0x8B, 0x85, 0x20 }, -- a busy TSS
			{ 13, 0x20, 0x30, 0x8B, 0x85, 0x20 }, -- the same through a gate
			{ 13, 0x10, 0x30, 0x89, 0x85, 0x10 }, -- the gate names a data segment
			{ 13, 0x24, 0x30, 0x89, 0x85, 0x24 }, -- a TSS is never in the LDT
			{ 11, 0x20, 0x30, 0x09, 0x85, 0x20 }, -- the TSS is not present
			{ 11, 0x30, 0x30, 0x89, 0x05, 0x20 }, -- the gate is not present
			{ 13, 0x30, 0x33, 0x89, 0x85, 0x20 }, -- RPL 3 on a gate for ring 0
			{ 13, 0x20, 0x23, 0x89, 0x85, 0x20 }, -- and on the TSS
		}
	do
		const m = freshMachine()
		const cpu = taskSwitchSetup(m)
		m.mem:write8(0x3025, case[4])
		writeDescriptor(m, 0x3030, 0, 0, case[5], 0)
		m.mem:write16(0x3032, case[6])
		writeDescriptor(m, 0x6000 + case[1] * 8, 8, 0x1800, 0x8E, 0)
		putCode(m, 0x1800, { 0x59, 0x5A, 0xF4 }) -- POP ECX; POP EDX; HLT
		putCode(m, 0x1005, { 0xEA, 0, 0, 0, 0, case[3], 0, 0xF4 })
		m:run(40)
		expect(cpu:rr32(1) == case[2], string.format("case %d: code %X", index, cpu:rr32(1)))
		expect(cpu:rr32(2) == 0x1005, string.format("case %d: EIP %X", index, cpu:rr32(2)))
		expect(cpu.tr == 0x28, string.format("case %d: TR %X", index, cpu.tr))
	end
end)

T("task_gate_exception", function(expect)
	const m = freshMachine()
	const cpu = taskSwitchSetup(m)
	-- #GP through a task gate: the error code goes on the new stack, and the
	-- old task restarts at the instruction that faulted.
	writeDescriptor(m, 0x6000 + 13 * 8, 0, 0x20, 0x85, 0)
	m.mem:write16(0x6000 + 13 * 8 + 2, 0x20)
	putCode(m, 0x1005, { 0xB8, 0x50, 0, 0, 0, 0x8E, 0xD8, 0xF4 }) -- MOV EAX,50h; MOV DS,AX; HLT
	putCode(m, 0x2000, { 0x5B, 0xCF }) -- POP EBX; IRET
	m.mem:write32(0x5000 + 0x24, 2)
	local steps = 0
	while cpu.tr ~= 0x20 and steps < 40 do
		steps += m:run(1)
	end
	expect(cpu.tr == 0x20, "switched to the handler's task")
	expect(m.mem:read32(0x4000 + 0x20) == 0x100A, "EIP of the MOV DS")
	m:run(1)
	expect(cpu:rr32(3) == 0x50, string.format("error code %X", cpu:rr32(3)))
	m:run(1)
	expect(cpu.tr == 0x28 and cpu.ip == 0x100A, string.format("back at %X", cpu.ip))
	expect(band(m.mem:read32(0x5000 + 0x24), NT_FLAG) == 0, "IRET saves NT clear")
end)

T("ppi_timer2_output_drives_bit5", function(expect)
	const m = freshMachine()
	const pit = m.pit
	pit:out8(0x43, 0xB0) -- channel 2, LSB/MSB, mode 0, binary
	pit:out8(0x42, 0x00)
	pit:out8(0x42, 0x08) -- divisor 0x0800
	expect(band(m.cpu.io.in8(0x61), 0x20) == 0, "PPI bit5 high before terminal count")
	pit:advance(0x7FF)
	expect(band(m.cpu.io.in8(0x61), 0x20) == 0, "PPI bit5 high one count early")
	pit:advance(1)
	expect(band(m.cpu.io.in8(0x61), 0x20) ~= 0, "PPI bit5 did not follow PIT2 terminal count")
	pit:advance(0x800)
	expect(band(m.cpu.io.in8(0x61), 0x20) ~= 0, "mode 0 output did not stay high")
end)

T("halted_cpu_advances_tsc", function(expect)
	const m = freshMachine()
	m.cpu.flags = 2 -- IF=0: no interrupt delivery while we measure idle time
	m.cpu.halted = true
	const before = m.cpu.tsc
	const steps = m:run(100_000)
	expect(steps == 100_000, string.format("steps=%d", steps))
	expect(m.cpu.tsc - before >= 100_000, string.format("tsc=%d before=%d", m.cpu.tsc, before))
	expect(m.cpu.halted, "idle CPU unexpectedly woke without an interrupt")
end)

local function cmosRead(cmos, index)
	cmos:out8(0x70, band(index, 0x7F))
	return cmos:in8(0x71)
end

local function cmosWrite(cmos, index, value)
	cmos:out8(0x70, band(index, 0x7F))
	cmos:out8(0x71, band(value, 0xFF))
end

local function toBcd(value)
	return math.floor(value / 10) * 16 + value % 10
end

local function fromBcd(value)
	return math.floor(value / 16) * 10 + value % 16
end

T("rtc_bcd_binary_and_12_24_hour", function(expect)
	const cmos = Cmos.new()
	-- Deterministic epoch: 2026-01-01 12:00:00, Thursday (Sunday = 1).
	expect(cmosRead(cmos, 0x00) == 0x00, "seconds")
	expect(cmosRead(cmos, 0x02) == 0x00, "minutes")
	expect(cmosRead(cmos, 0x04) == 0x12, "noon in BCD 24-hour")
	expect(cmosRead(cmos, 0x06) == 0x05, "day of week")
	expect(cmosRead(cmos, 0x07) == 0x01, "day")
	expect(cmosRead(cmos, 0x08) == 0x01, "month")
	expect(cmosRead(cmos, 0x09) == 0x26, "year")
	expect(cmosRead(cmos, 0x32) == 0x20, "century")

	cmosWrite(cmos, 0x0B, 0x06) -- binary, 24-hour
	expect(cmosRead(cmos, 0x04) == 12, "binary hour")
	expect(cmosRead(cmos, 0x06) == 5, "binary day of week")
	expect(cmosRead(cmos, 0x09) == 26, "binary year")
	expect(cmosRead(cmos, 0x32) == 20, "binary century")

	cmosWrite(cmos, 0x0B, 0x00) -- BCD, 12-hour
	expect(cmosRead(cmos, 0x04) == 0x92, "BCD 12-hour noon carries PM")
	cmosWrite(cmos, 0x0B, 0x04) -- binary, 12-hour
	expect(cmosRead(cmos, 0x04) == 0x8C, "binary 12-hour noon carries PM")

	-- Midnight is 12 AM in 12-hour mode.
	cmosWrite(cmos, 0x04, 0x0C)
	cmosWrite(cmos, 0x0B, 0x00)
	expect(cmosRead(cmos, 0x04) == 0x12, "BCD midnight is 12 AM")
	cmosWrite(cmos, 0x0B, 0x04)
	expect(cmosRead(cmos, 0x04) == 0x0C, "binary midnight is 12 AM")

	-- 1 PM round-trips through the 12-hour and 24-hour views.
	cmosWrite(cmos, 0x04, 0x81)
	cmosWrite(cmos, 0x0B, 0x02)
	expect(cmosRead(cmos, 0x04) == 0x13, "1 PM in BCD 24-hour")

	-- Invalid values are ignored rather than corrupting the fields.
	cmosWrite(cmos, 0x00, 0x6A)
	expect(cmosRead(cmos, 0x00) == 0x00, "invalid BCD seconds ignored")
	cmosWrite(cmos, 0x00, 0x07)
	expect(cmosRead(cmos, 0x00) == 0x07, "valid seconds accepted")
end)

T("rtc_set_time_date_rollover_and_leap", function(expect)
	const cmos = Cmos.new()
	cmosWrite(cmos, 0x0B, 0x02) -- BCD, 24-hour
	-- 1999-12-31 23:59:59, Friday.
	cmosWrite(cmos, 0x00, 0x59)
	cmosWrite(cmos, 0x02, 0x59)
	cmosWrite(cmos, 0x04, 0x23)
	cmosWrite(cmos, 0x06, 0x05)
	cmosWrite(cmos, 0x07, 0x31)
	cmosWrite(cmos, 0x08, 0x12)
	cmosWrite(cmos, 0x09, 0x99)
	cmosWrite(cmos, 0x32, 0x19)
	expect(cmosRead(cmos, 0x09) == 0x99 and cmosRead(cmos, 0x32) == 0x19, "1999 readback")

	cmos:advanceSeconds(1)
	expect(cmosRead(cmos, 0x00) == 0x00 and cmosRead(cmos, 0x02) == 0x00, "midnight time")
	expect(cmosRead(cmos, 0x04) == 0x00, "midnight hour")
	expect(cmosRead(cmos, 0x07) == 0x01 and cmosRead(cmos, 0x08) == 0x01, "year rollover date")
	expect(cmosRead(cmos, 0x09) == 0x00 and cmosRead(cmos, 0x32) == 0x20, "century rollover")
	expect(cmosRead(cmos, 0x06) == 0x06, "day of week rolls forward")

	-- 30-day month rollover.
	cmosWrite(cmos, 0x07, 0x30)
	cmosWrite(cmos, 0x08, 0x04)
	cmosWrite(cmos, 0x09, 0x26)
	cmosWrite(cmos, 0x32, 0x20)
	cmosWrite(cmos, 0x04, 0x23)
	cmosWrite(cmos, 0x02, 0x59)
	cmosWrite(cmos, 0x00, 0x59)
	cmos:advanceSeconds(1)
	expect(cmosRead(cmos, 0x07) == 0x01 and cmosRead(cmos, 0x08) == 0x05, "April 30 -> May 1")

	-- 2000 is a leap year: February 29 exists.
	cmosWrite(cmos, 0x07, 0x28)
	cmosWrite(cmos, 0x08, 0x02)
	cmosWrite(cmos, 0x09, 0x00)
	cmosWrite(cmos, 0x32, 0x20)
	cmosWrite(cmos, 0x04, 0x23)
	cmosWrite(cmos, 0x02, 0x59)
	cmosWrite(cmos, 0x00, 0x59)
	cmos:advanceSeconds(1)
	expect(cmosRead(cmos, 0x07) == 0x29 and cmosRead(cmos, 0x08) == 0x02, "2000 leap day")
	cmos:advanceSeconds(86400)
	expect(cmosRead(cmos, 0x07) == 0x01 and cmosRead(cmos, 0x08) == 0x03, "February 29 -> March 1")

	-- 1900 is not a leap year.
	cmosWrite(cmos, 0x07, 0x28)
	cmosWrite(cmos, 0x08, 0x02)
	cmosWrite(cmos, 0x09, 0x00)
	cmosWrite(cmos, 0x32, 0x19)
	cmosWrite(cmos, 0x04, 0x23)
	cmosWrite(cmos, 0x02, 0x59)
	cmosWrite(cmos, 0x00, 0x59)
	cmos:advanceSeconds(1)
	expect(cmosRead(cmos, 0x07) == 0x01 and cmosRead(cmos, 0x08) == 0x03, "1900 is not leap")
end)

T("rtc_uip_and_set_bit", function(expect)
	const cmos = Cmos.new()
	expect(band(cmosRead(cmos, 0x0A), 0x7F) == 0x26, "status A divider/rate")
	cmos:advance(cmos.stepsPerSecond - cmos.uipSteps - 1)
	expect(band(cmosRead(cmos, 0x0A), 0x80) == 0, "UIP before update window")
	cmos:advance(1)
	expect(band(cmosRead(cmos, 0x0A), 0x80) ~= 0, "UIP inside update window")
	cmos:advance(cmos.uipSteps)
	expect(cmosRead(cmos, 0x00) == 0x01, "second advanced at update")
	expect(band(cmosRead(cmos, 0x0A), 0x80) == 0, "UIP cleared after update")

	cmosWrite(cmos, 0x0B, 0x82) -- SET, 24-hour, BCD
	expect(band(cmosRead(cmos, 0x0A), 0x80) == 0, "SET suppresses UIP")
	const before = cmosRead(cmos, 0x00)
	cmos:advance(cmos.stepsPerSecond * 2)
	expect(cmosRead(cmos, 0x00) == before, "SET froze the clock")
	cmosWrite(cmos, 0x0B, 0x02) -- clear SET
	cmos:advance(cmos.stepsPerSecond)
	expect(cmosRead(cmos, 0x00) == toBcd(2), "clock resumed after SET")
end)

T("rtc_status_c_periodic_update_alarm", function(expect)
	const cmos = Cmos.new()
	expect(cmos.rtc.period == 1165, "default 1024 Hz periodic period")
	cmosWrite(cmos, 0x0A, 0x36) -- divider bits are stored
	expect(band(cmosRead(cmos, 0x0A), 0x70) == 0x30, "divider readback")
	cmosWrite(cmos, 0x0A, 0x20) -- rate zero disables the periodic timer
	expect(cmos.rtc.period == 0, "rate zero period")
	cmosWrite(cmos, 0x0A, 0x26)
	cmosWrite(cmos, 0x0B, 0x42) -- 24-hour, BCD, PIE
	expect(cmosRead(cmos, 0x0C) == 0x00, "status C initially clear")
	cmos:advance(cmos.rtc.period)
	expect(cmosRead(cmos, 0x0C) == 0xC0, "periodic PF and IRQF")
	cmosWrite(cmos, 0x0B, 0x02) -- PIE off
	cmos:advance(cmos.rtc.period * 2)
	expect(
		cmosRead(cmos, 0x0C) == 0x40,
		"PF is set at the periodic rate with PIE off, without IRQF"
	)
	expect(cmosRead(cmos, 0x0C) == 0x00, "status C read clears PF")

	cmosWrite(cmos, 0x0B, 0x12) -- UIE
	cmos.rtc.clockTicks = cmos.stepsPerSecond - 1
	cmos:advance(1)
	expect(cmosRead(cmos, 0x0C) == 0x90, "update UF and IRQF")
	cmosWrite(cmos, 0x0B, 0x02) -- UIE off
	cmos.rtc.clockTicks = cmos.stepsPerSecond - 1
	cmos:advance(1)
	expect(cmosRead(cmos, 0x0C) == 0x10, "update UF without IRQF")

	-- Alarm seconds matching with minute/hour wildcards.
	local second = fromBcd(cmosRead(cmos, 0x00))
	cmosWrite(cmos, 0x01, toBcd((second + 1) % 60))
	cmosWrite(cmos, 0x03, 0xC0)
	cmosWrite(cmos, 0x05, 0xC0)
	cmosWrite(cmos, 0x0B, 0x22) -- AIE
	cmos:advanceSeconds(1)
	expect(cmosRead(cmos, 0x0C) == 0xB0, "alarm AF, UF and IRQF")
	second = fromBcd(cmosRead(cmos, 0x00))
	cmosWrite(cmos, 0x01, toBcd((second + 1) % 60))
	cmosWrite(cmos, 0x0B, 0x02) -- AIE off
	cmos:advanceSeconds(1)
	expect(cmosRead(cmos, 0x0C) == 0x30, "alarm AF without IRQF")
end)

T("rtc_update_and_alarm_raise_irq8", function(expect)
	const m = freshMachine()
	const io = m.cpu.io
	putCode(m, 0x1000, { 0x90, 0xEB, 0xFD }) -- NOP; JMP $
	m.cpu.cs = 0
	m.cpu.segBase.cs = 0
	m.cpu.segSel.cs = 0
	m.cpu.segLimit.cs = 0xFFFF
	m.cpu.segFlags.cs = 0
	m.cpu.ip = 0x1000
	m.cpu.flags = 2
	m.cpu:setSP(0x8000)

	-- An update sets UF even with UIE off and must not raise IRQ8.
	io.out8(0x70, 0x0B)
	io.out8(0x71, 0x02) -- UIE off
	m.cmos.rtc.clockTicks = m.cmos.stepsPerSecond - 1
	m:run(1)
	expect(band(m.pic.slave.irr, 1) == 0, "UF without UIE raised IRQ8")
	-- Enabling UIE with UF already pending raises IRQ8 immediately.
	io.out8(0x70, 0x0B)
	io.out8(0x71, 0x12) -- UIE
	expect(band(m.pic.slave.irr, 1) ~= 0, "enabling UIE with UF pending did not raise IRQ8")
	io.out8(0x70, 0x0C)
	expect(band(io.in8(0x71), 0x10) ~= 0, "status C UF")
	m.pic.slave.irr = 0
	m.pic:syncCascade()

	-- Alarm interrupt at the next second.
	io.out8(0x70, 0x00)
	const second = fromBcd(io.in8(0x71))
	io.out8(0x70, 0x01)
	io.out8(0x71, toBcd((second + 1) % 60))
	io.out8(0x70, 0x03)
	io.out8(0x71, 0xC0)
	io.out8(0x70, 0x05)
	io.out8(0x71, 0xC0)
	io.out8(0x70, 0x0B)
	io.out8(0x71, 0x22) -- AIE
	m.cmos.rtc.clockTicks = m.cmos.stepsPerSecond - 1
	m:run(1)
	expect(band(m.pic.slave.irr, 1) ~= 0, "alarm did not raise IRQ8")
	io.out8(0x70, 0x0C)
	const flags = io.in8(0x71)
	expect(band(flags, 0x20) ~= 0, "status C AF")
	expect(band(flags, 0x10) ~= 0, "status C UF with alarm")
end)

T("rtc_periodic_wait_terminates_like_int15_ah86", function(expect)
	const m = freshMachine()
	const cpu = m.cpu
	-- Unmask the IRQ2 cascade and slave IRQ0; default vectors are 08h/70h.
	m.pic:out8(0x21, 0xFA)
	m.pic:out8(0xA1, 0xFE)
	-- INT 70h: bump [2000], acknowledge status C, EOI both PICs, IRET.
	putCode(m, 0x1200, {
		0xFE,
		0x06,
		0x00,
		0x20, -- INC byte [2000]
		0x50, -- PUSH AX
		0xB0,
		0x0C,
		0xE6,
		0x70, -- MOV AL,0Ch; OUT 70h,AL
		0xE4,
		0x71, -- IN AL,71h (clear status C)
		0xB0,
		0x20,
		0xE6,
		0xA0, -- MOV AL,20h; OUT A0h,AL
		0xE6,
		0x20, -- OUT 20h,AL
		0x58, -- POP AX
		0xCF, -- IRET
	})
	m.mem:write16(0x70 * 4, 0x0200)
	m.mem:write16(0x70 * 4 + 2, 0x0100)
	-- Wait for three RTC ticks, then stop.
	putCode(m, 0x1000, {
		0xFB, -- STI
		0x80,
		0x3E,
		0x00,
		0x20,
		0x03, -- CMP byte [2000],3
		0x72,
		0xF8, -- JB 1000
		0xFA, -- CLI
		0xF4, -- HLT
		0xEB,
		0xFD, -- JMP $
	})
	cpu:loadSeg("cs", 0x0100)
	cpu:loadSeg("ds", 0x0100)
	cpu:loadSeg("ss", 0x0100)
	cpu.ip = 0
	cpu.r[5] = 0xFFFE
	cpu.flags = 2
	cpu.halted = false

	const io = m.cpu.io
	io.out8(0x70, 0x0A)
	io.out8(0x71, 0x26) -- 1024 Hz periodic
	io.out8(0x70, 0x0B)
	io.out8(0x71, 0x42) -- PIE
	m:run(10000)
	expect(m.mem:read8(0x3000) >= 3, "periodic IRQ8 did not drive the wait")
	expect(cpu.halted, "periodic wait did not terminate")
end)

-- Audit 2026-12-03: a counter latch keeps the channel's programming, and a
-- one-byte read consumes the latch.
T("pit_counter_latch_keeps_mode_and_one_byte_reads_release_it", function(expect)
	const pit = Pit.new()
	pit:out8(0x43, 0xB6) -- channel 2, LSB/MSB, mode 3
	pit:out8(0x42, 0x00)
	pit:out8(0x42, 0x10)
	pit:out8(0x43, 0x80) -- latch channel 2
	const ch = pit.channels[3]
	expect(
		ch.mode == 3 and ch.access == 3,
		("mode %d access %d after latch"):format(ch.mode, ch.access)
	)
	pit:in8(0x42)
	pit:in8(0x42)
	expect(ch.latched == nil, "two-byte read released the latch")
	pit:out8(0x43, 0x90) -- channel 2, LSB only, mode 0
	pit:out8(0x42, 0x40)
	pit:out8(0x43, 0x80)
	pit:in8(0x42)
	expect(ch.latched == nil, "LSB-only read released the latch")
end)

T("rtc_periodic_flag_runs_while_set_holds_the_clock", function(expect)
	const cmos = Cmos.new()
	cmosWrite(cmos, 0x0B, 0xD2) -- SET + PIE + UIE
	expect(cmosRead(cmos, 0x0B) == 0xC2, "SET did not clear UIE")
	expect(cmos:advance(cmos.rtc.period), "no periodic interrupt during SET")
	expect(cmosRead(cmos, 0x0C) == 0xC0, "PF and IRQF")
	-- PF pending from polling: enabling PIE interrupts at once.
	cmosWrite(cmos, 0x0B, 0x02)
	expect(not cmos:advance(cmos.rtc.period), "interrupt with PIE off")
	cmos:out8(0x70, 0x0B)
	expect(cmos:out8(0x71, 0x42), "enabling PIE with PF set raised nothing")
end)

T("rtc_alarm_matches_bcd_seconds_past_39", function(expect)
	const cmos = Cmos.new()
	cmosWrite(cmos, 0x0B, 0x22) -- AIE, BCD
	cmosWrite(cmos, 0x00, 0x57)
	cmosWrite(cmos, 0x01, 0x59)
	cmosWrite(cmos, 0x03, 0xFF)
	cmosWrite(cmos, 0x05, 0xFF)
	expect(not cmos:advanceSeconds(1), "alarm a second early")
	expect(cmos:advanceSeconds(1), "no alarm at :59")
	expect(cmosRead(cmos, 0x0C) == 0xB0, "AF, UF and IRQF")
end)

T("pit_one_shot_modes_interrupt_once_per_load", function(expect)
	for _, mode in { 0, 4 } do
		const pit = Pit.new()
		pit:out8(0x43, 0x30 + mode * 2)
		pit:out8(0x40, 100)
		pit:out8(0x40, 0)
		expect(not pit:advance(99), "early IRQ")
		expect(pit:advance(1), "no IRQ at terminal count")
		for _ = 1, 40 do
			expect(not pit:advance(5000), ("mode %d fired again"):format(mode))
		end
		pit:out8(0x40, 100)
		pit:out8(0x40, 0)
		expect(pit:advance(100), "no IRQ after a new count")
	end
end)

T("pit_mode_0_from_an_old_checkpoint_keeps_reloading", function(expect)
	const pit = Pit.new()
	const channel = pit.channels[1] -- as restored: no `done` field
	channel.mode, channel.reload, channel.counter, channel.output = 0, 5965, 100, true
	expect(pit:advance(100), "first IRQ")
	expect(not pit:advance(5964) and pit:advance(1), "period lost")
	pit:out8(0x40, 100)
	pit:out8(0x40, 0)
	expect(pit:advance(100) and not pit:advance(60000), "one-shot after a new count")
end)

T("pit_count_takes_effect_after_both_bytes", function(expect)
	const pit = Pit.new()
	pit:out8(0x43, 0x34)
	pit:out8(0x40, 0x01)
	expect(not pit:advance(8), "IRQ between the low and the high byte")
	pit:out8(0x40, 0x10)
	expect(pit:stepsToIrq0() == 0x1001, "count after the high byte")
	-- A tiny period must not cost a loop turn per wrap.
	pit:out8(0x40, 0x01)
	pit:out8(0x40, 0x00)
	const started = os.clock()
	for _ = 1, 2000 do
		pit:advance(65535)
	end
	expect(os.clock() - started < 0.5, "slow short-period advance")
end)

T("pic_icw1_clears_the_mask_and_selects_irr", function(expect)
	const pic = Pic.new()
	pic:out8(0x20, 0x0B) -- read ISR
	pic:out8(0x20, 0x11)
	pic:out8(0x21, 0x08)
	pic:out8(0x21, 0x04)
	pic:out8(0x21, 0x01)
	expect(pic:in8(0x21) == 0, "ICW1 left the mask set")
	pic:raise(3)
	expect(pic:in8(0x20) == 0x08, "ICW1 did not select IRR")
end)

T("guest_stores_reach_the_vbe_linear_framebuffer", function(expect)
	const m = freshMachine()
	flat32(m)
	const vga = m.vga
	for _, reg in { { 1, 800 }, { 2, 600 }, { 3, 32 }, { 4, 0x41 } } do
		vga:out16(0x1CE, reg[1])
		vga:out16(0x1CF, reg[2])
	end
	const at = 0xE0000000 + (20 * 800 + 10) * 4
	putCode(m, 0x1000, {
		0xBF, -- MOV EDI,at
		band(at, 0xFF),
		band(rshift(at, 8), 0xFF),
		band(rshift(at, 16), 0xFF),
		rshift(at, 24),
		0xB8, -- MOV EAX,0x00123456
		0x56,
		0x34,
		0x12,
		0x00,
		0x89, -- MOV [EDI],EAX
		0x07,
		0x8B, -- MOV EBX,[EDI]
		0x1F,
		0x83, -- ADD EDI,4
		0xC7,
		0x04,
		0xB9, -- MOV ECX,8
		0x08,
		0x00,
		0x00,
		0x00,
		0xF3, -- REP STOSD
		0xAB,
		0xF4,
	})
	m:run(40)
	expect(m.cpu:rr32(3) == 0x00123456, ("EBX=%08X"):format(m.cpu:rr32(3)))
	const pixels = vga:snapshotRGBA()
	for x = 10, 18 do
		const o = (20 * 800 + x) * 4
		const r, g, b =
			buffer.readu8(pixels, o), buffer.readu8(pixels, o + 1), buffer.readu8(pixels, o + 2)
		expect(
			r == 0x12 and g == 0x34 and b == 0x56,
			("pixel %d = %02X%02X%02X"):format(x, r, g, b)
		)
	end
	const o = (20 * 800 + 19) * 4
	expect(buffer.readu8(pixels, o) == 0, "pixel past the string")
end)

T("pam_read_only_segments_drop_writes_to_option_roms", function(expect)
	const m = freshMachine()
	const io = m.cpu.io
	-- Before the lock the C0000 window is plain RAM (SeaBIOS copies option ROMs there).
	m.mem:write8(0xC0000, 0x55)
	expect(m.mem:read8(0xC0000) == 0x55, "C0000 not writable before the lock")
	-- SeaBIOS make_bios_readonly with a 40 KiB VGA BIOS: PAM1 = 11h (C0000-C7FFF),
	-- PAM2 = 31h (C8000-CBFFF read-only, CC000-CFFFF RAM), PAM0 = 10h (F-segment).
	io.out32(0xCF8, 0x80000058)
	io.out8(0xCFE, 0x11)
	io.out8(0xCFF, 0x31)
	io.out8(0xCFD, 0x10)
	for _, addr in { 0xC0000, 0xC4000, 0xC8000, 0xCBFFF, 0xF0000, 0xFFFF0 } do
		const before = m.mem:read8(addr)
		m.mem:write8(addr, bit32.bxor(before, 0xFF))
		m.mem:write16(addr, 0x1234)
		m.mem:write32(addr, 0x12345678)
		expect(m.mem:read8(addr) == before, string.format("%05X written while read-only", addr))
	end
	for _, addr in { 0xCC000, 0xE0000, 0xEA1EC } do
		m.mem:write8(addr, 0x5A)
		expect(m.mem:read8(addr) == 0x5A, string.format("%05X should stay writable", addr))
	end
	-- Bus-master DMA (copyFrom) into a locked segment is dropped too.
	const before = m.mem:read8(0xC2000)
	const dma = buffer.create(16)
	buffer.fill(dma, 0, bit32.bxor(before, 0xFF))
	m.mem:copyFrom(0xC2000, dma)
	expect(m.mem:read8(0xC2000) == before, "DMA wrote a read-only segment")
	-- make_bios_writable (33h everywhere) unlocks it again.
	io.out32(0xCFC, 0x33333300)
	m.mem:write8(0xC0000, 0x66)
	expect(m.mem:read8(0xC0000) == 0x66, "C0000 still locked after PAM1 = 33h")
end)

return TESTS
