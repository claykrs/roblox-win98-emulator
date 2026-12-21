--!nonstrict
-- UartTests.lua -- 8250 COM1 register, loopback and IRQ behaviour.

const band = bit32.band
const Uart = require("../core/Uart")
const Memory = require("../core/Memory")
const Cpu = require("../core/Cpu")
const Pic = require("../core/Pic")
const Machine = require("../core/Machine")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

T("divisor_latch_and_scratch", function(expect)
	const uart = Uart.new(Uart.loopbackBackend())
	uart:out8(0x3FB, 0x80) -- DLAB
	uart:out8(0x3F8, 0x01)
	uart:out8(0x3F9, 0x00)
	expect(uart:in8(0x3F8) == 0x01, "DLL")
	expect(uart:in8(0x3F9) == 0x00, "DLM")
	uart:out8(0x3FB, 0x03)
	uart:out8(0x3FF, 0xA5)
	expect(uart:in8(0x3FF) == 0xA5, "scratch")
end)

T("loopback_tx_rx", function(expect)
	const uart = Uart.new(Uart.loopbackBackend())
	uart:out8(0x3F8, string.byte("R"))
	uart:out8(0x3F8, string.byte("V"))
	uart:poll()
	expect(uart:rxAvailable(), "RX not available")
	expect(uart:readByte() == string.byte("R"), "first byte")
	expect(uart:readByte() == string.byte("V"), "second byte")
	expect(not uart:rxAvailable(), "RX queue not drained")
end)

T("internal_loopback_isolates_host_input", function(expect)
	const uart = Uart.new(Uart.loopbackBackend())
	uart:out8(0x3F8, 0x41) -- waiting at the backend
	uart:out8(0x3FC, 0x18) -- LOOP + OUT2
	uart:out8(0x3F9, 0x01)
	expect(not uart:takeIrq(), "host input raised IRQ4 during loopback")
	expect(band(uart:in8(0x3FD), 1) == 0, "host input visible in LSR")
	uart:out8(0x3F8, 0x55)
	expect(uart:takeIrq(), "missing internal RX interrupt")
	expect(uart:in8(0x3F8) == 0x55, "host byte displaced diagnostic byte")
	expect(not uart:takeIrq(), "loopback did not drain")
	uart:out8(0x3FC, 0x08)
	expect(uart:takeIrq(), "missing host RX interrupt after loopback")
	expect(uart:in8(0x3F8) == 0x41, "host byte lost")
	expect(not uart:rxAvailable(), "diagnostic byte leaked to backend")
end)

T("rx_irq_and_iir", function(expect)
	const uart = Uart.new(Uart.loopbackBackend())
	uart:out8(0x3FC, 0x0B) -- DTR, RTS, OUT2
	uart:out8(0x3F9, 0x01) -- received-data interrupt
	uart:pushByte(0x5A)
	expect(uart:irqPending(), "IRQ not pending")
	expect(band(uart:in8(0x3FA), 0x0E) == 0x04, "IIR source")
	expect(uart:readByte() == 0x5A, "RX byte")
	expect(not uart:irqPending(), "IRQ still pending after drain")
end)

T("modem_loopback", function(expect)
	const uart = Uart.new(Uart.loopbackBackend())
	uart:out8(0x3FC, 0x1B) -- loopback + RTS + DTR + OUT2
	expect(uart:modemStatus() == 0xB0, "modem loopback bits")
end)

T("modem_loopback_crosses_rts_and_dtr", function(expect)
	const uart = Uart.new()
	uart:out8(0x3FC, 0x11) -- loopback + DTR
	expect(uart:in8(0x3FE) == 0x29, "DSR high, CTS and DCD changed")
	uart:out8(0x3FC, 0x12) -- loopback + RTS
	expect(uart:in8(0x3FE) == 0x13, "CTS high, CTS and DSR changed")
end)

T("modem_changes_latch_until_msr_read", function(expect)
	const uart = Uart.new()
	uart:out8(0x3FC, 0x1F) -- all outputs high in loopback
	expect(uart:in8(0x3FE) == 0xF0, "rising RI is not a trailing edge")
	uart:out8(0x3FC, 0x19) -- RI and CTS fall
	uart:out8(0x3FC, 0x1B) -- CTS returns
	expect(not uart:takeIrq(), "masked modem IRQ")
	uart:out8(0x3F9, 0x0A) -- THRE and modem
	expect(uart:takeIrq(), "missing IRQ4")
	expect(uart:in8(0x3FA) == 2, "THRE takes priority")
	expect(uart:in8(0x3FA) == 0, "modem status pending")
	expect(uart:irqPending() and not uart:takeIrq(), "IIR must leave IRQ asserted")
	expect(uart:in8(0x3FE) == 0xB5, "latched CTS and trailing RI")
	expect(uart:in8(0x3FE) == 0xB0 and not uart:irqPending(), "MSR acknowledges changes")
	uart:out8(0x3FC, 0x18)
	expect(uart:takeIrq(), "next modem edge")
	uart:reset()
	expect(uart:in8(0x3FE) == 0xB0, "reset clears deltas")
end)

T("fifo_mode_changes_flush_rx_and_rearm_irq4", function(expect)
	const uart = Uart.new(nil)
	uart:out8(0x3FC, 0x08)
	uart:out8(0x3F9, 0x01)
	for _, mode in { 1, 0 } do
		uart:pushByte(0x41)
		expect(uart:takeIrq(), "missing receive edge")
		uart:out8(0x3FA, mode)
		expect(not uart:rxAvailable(), "stale byte after FIFO mode change")
		uart:pushByte(0x42)
		expect(uart:takeIrq(), "IRQ4 did not rearm")
		uart:out8(0x3FA, mode)
		expect(uart:in8(0x3F8) == 0x42, "same mode discarded data")
	end
end)

T("iir_identifies_the_fifo_when_idle", function(expect)
	const uart = Uart.new()
	expect(uart:in8(0x3FA) == 0x01, "IIR without FIFO")
	uart:out8(0x3FA, 0x01)
	expect(uart:in8(0x3FA) == 0xC1, ("IIR=%02X"):format(uart:in8(0x3FA)))
end)

T("thre_irq_fires_when_enabled_again", function(expect)
	const uart = Uart.new()
	uart:out8(0x3FC, 0x08)
	uart:out8(0x3F9, 0x02)
	expect(uart:takeIrq(), "first enable")
	expect(not uart:takeIrq(), "line reported twice")
	expect(uart:in8(0x3FA) == 0x02, "IIR THRE")
	expect(not uart:takeIrq(), "IRQ after the IIR read")
	uart:out8(0x3F9, 0x00)
	uart:out8(0x3F9, 0x02)
	expect(uart:takeIrq(), "second enable")
	uart:out8(0x3F8, 0x41)
	expect(uart:takeIrq(), "IRQ after the next byte was sent")
end)

T("overrun_raises_line_status_irq", function(expect)
	const uart = Uart.new()
	uart:out8(0x3FC, 0x08)
	uart:out8(0x3F9, 0x04)
	for _ = 1, Uart.RX_CAPACITY + 1 do
		uart:pushByte(0x41)
	end
	expect(uart:takeIrq(), "overrun IRQ")
	expect(uart:in8(0x3FA) == 0x06, "IIR line status")
	expect(uart:in8(0x3FD) == 0x63, "LSR")
	expect(not uart:irqPending(), "LSR read clears it")
end)

T("machine_raises_irq4_once_per_edge_when_out2_is_set", function(expect)
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Pic = Pic, Uart = Uart }, {
		memorySize = 1024 * 1024,
	})
	m.mem:write8(0x6100, 0xEB) -- JMP $
	m.mem:write8(0x6101, 0xFE)
	m.cpu:loadSeg("cs", 0x600)
	m.cpu.ip = 0x100
	m.cpu.halted = false
	local function irq4()
		m:run(16)
		const raised = band(m.pic.master.irr, 0x10) ~= 0
		m.pic.master.irr = 0
		return raised
	end
	const io = m.cpu.io
	io.out8(0x3F9, 0x01)
	m.uart:pushByte(0x41)
	m.uart:pushByte(0x42)
	expect(not irq4(), "IRQ4 with OUT2 clear")
	io.out8(0x3FC, 0x08)
	expect(irq4(), "no IRQ4")
	expect(not irq4(), "IRQ4 raised again without a new edge")
	expect(io.in8(0x3F8) == 0x41, "first byte")
	expect(irq4(), "no IRQ4 for the second byte")
	expect(io.in8(0x3F8) == 0x42, "second byte")
	expect(not irq4(), "IRQ4 with nothing pending")
end)

T("machine_reset_resets_the_uart", function(expect)
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Pic = Pic, Uart = Uart }, {
		memorySize = 1024 * 1024,
	})
	const io = m.cpu.io
	io.out8(0x3F9, 0x0F)
	io.out8(0x3FC, 0x0B)
	m:reset()
	expect(io.in8(0x3F9) == 0, "IER survived reset")
	expect(io.in8(0x3FC) == 0, "MCR survived reset")
end)

return TESTS
