--!nonstrict
-- GameportTests.lua -- the joystick port at 201h: axis timers and buttons.

const band = bit32.band
const Cpu = require("../core/Cpu")
const Gameport = require("../core/Gameport")
const Machine = require("../core/Machine")
const Memory = require("../core/Memory")
const Pit = require("../core/Pit")

const TESTS = {}
local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

-- PIT counts until bit `axis` of the port goes low after a write.
local function timed(port, axis)
	port:fire(0)
	for now = 0, 3000 do
		if band(port:read(now), bit32.lshift(1, axis)) == 0 then
			return now
		end
	end
	return nil
end

T("nothing_plugged_in_reads_ff", function(expect)
	const port = Gameport.new()
	expect(port:read(0) == 0xFF, "before a write")
	port:fire(0)
	expect(port:read(1e6) == 0xFF, "long after a write")
	port:set({ 0, 0 }, 3)
	port:set(nil, 3)
	expect(port:read(1e6) == 0xFF, "after unplugging")
end)

-- 24.2 us + 11 us per kOhm at 1.193182 MHz.
T("axis_time_follows_the_position", function(expect)
	const port = Gameport.new()
	for _, case in { { -1, 29 }, { 0, 686 }, { 1, 1342 }, { 5, 1342 } } do
		port:set({ case[1], 0 }, 0)
		port:reset()
		const counts = timed(port, 0)
		expect(counts == case[2], ("%g: %s counts"):format(case[1], tostring(counts)))
	end
	port:reset()
	port:set({ -1, 1 }, 0)
	expect(timed(port, 0) == 29, "x beside y")
	port:reset()
	expect(timed(port, 1) == 1342, "y beside x")
	expect(port:read(5000) == 0xFC, "axes 3 and 4 have no potentiometer")
end)

T("a_running_timer_ignores_a_write", function(expect)
	const port = Gameport.new()
	port:set({ -1, 1 }, 0)
	port:fire(0)
	port:fire(1000)
	expect(port:read(1001) == 0xFF, "x did not start again")
	expect(port:read(1100) == 0xFE, "x")
	expect(port:read(1342) == 0xFC, "y started again")
end)

T("pressed_buttons_read_zero", function(expect)
	const port = Gameport.new()
	port:set({ 0, 0, 0, 0 }, 0x05)
	expect(port:read(0) == 0xA0, ("%02X"):format(port:read(0)))
end)

-- The usual DOS loop: count reads until the axis bit drops.
local function loopCount(position, divisor, base)
	const m = Machine.new(
		{ Memory = Memory, Cpu = Cpu, Pit = Pit, Gameport = Gameport },
		{ cpu = { cpuLevel = "486" } }
	)
	m.timerDivisor = divisor
	m:setJoystick({ position, 0 })
	const code = string.char(
		0xBA,
		base % 256,
		base // 256, -- mov dx, base
		0x31,
		0xC9, -- xor cx, cx
		0xEE, -- out dx, al
		0xEC, -- in al, dx
		0x41, -- inc cx
		0xA8,
		0x01, -- test al, 1
		0x75,
		0xFA, -- jnz in
		0xEB,
		0xFE -- jmp $
	)
	for i = 1, #code do
		m.mem:write8(0x1000 + i - 1, string.byte(code, i))
	end
	m.cpu:loadSeg("cs", 0)
	m.cpu.ip = 0x1000
	m.cpu.halted = false
	m:run(20000)
	return band(m.cpu:rr32(1), 0xFFFF), m.cpu.ip
end

T("a_polling_loop_sees_guest_time", function(expect)
	for _, case in { { -1, 1, 0x201 }, { 0, 1, 0x201 }, { 1, 1, 0x201 }, { 1, 2, 0x207 } } do
		const count, ip = loopCount(case[1], case[2], case[3])
		const want = (24.2e-6 + (case[1] + 1) / 2 * 1100e-6) * 14318180 / 12 * case[2] / 4
		expect(ip == 0x100C, ("%g: loop did not end"):format(case[1]))
		expect(
			math.abs(count - 1 - want) <= 1,
			("%g: %d reads, not 1 + %.1f"):format(case[1], count, want)
		)
	end
end)

return TESTS
