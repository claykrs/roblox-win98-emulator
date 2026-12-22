--!nonstrict
-- PacerTests.lua -- the guest's clock follows real time on hosts of any speed.

const Memory = require("../core/Memory")
const Cpu = require("../core/Cpu")
const Pic = require("../core/Pic")
const Pit = require("../core/Pit")
const Sb16 = require("../core/Sb16")
const Machine = require("../core/Machine")
const Pacer = require("../core/Pacer")

const PIT_HZ = 14318180 / 12
const FRAME = 1 / 60
const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

-- A guest that is busy for `load` of its instructions and halted for the rest,
-- in frames of a host that runs `speed` instructions a second and gives the guest
-- `share` of each frame. Returns guest seconds per real second after a settling
-- time, and the host time used.
local function play(guest, pacer, speed, share, need)
	const seconds, settle = 4, 2
	local from, usedTotal = 0, 0
	for frame = 1, seconds / FRAME do
		if frame == settle / FRAME + 1 then
			from, usedTotal = guest.clock, 0
		end
		pacer:advance(FRAME)
		local used, steps = 0, 0
		repeat
			-- A tenth of a millisecond of guest time.
			const counts = PIT_HZ / 10000
			const all = counts * guest.timerDivisor
			const busy = math.min(all, need and need / 10000 or all)
			guest.clock += counts
			guest.idleSteps += all - busy
			steps += all
			used += busy / speed
		until used >= FRAME * share or pacer:caughtUp()
		usedTotal += used
		pacer:measure(FRAME, FRAME * share, used, steps)
	end
	return (guest.clock - from) / PIT_HZ / (seconds - settle), usedTotal / (seconds - settle)
end

local function guestOf()
	return { clock = 0, idleSteps = 0, timerDivisor = 1 }
end

T("a_busy_guest_keeps_real_time_at_any_speed", function(expect)
	for _, case in { { 2.4e6, 0.8 }, { 3e6, 0.9 }, { 5e6, 0.5 }, { 6e6, 1 }, { 12e6, 0.85 } } do
		const guest = guestOf()
		const rate = play(guest, Pacer.new(guest), case[1], case[2])
		expect(math.abs(rate - 1) < 0.03, ("%g: guest time runs at %.3f"):format(case[1], rate))
		-- The guest gets what the host can run, less the headroom and one step
		-- of the divisor.
		const most = case[1] * case[2] / PIT_HZ
		expect(
			guest.timerDivisor <= most and guest.timerDivisor >= most * 0.95 - 0.25,
			("%g: divisor %g of %.2f"):format(case[1], guest.timerDivisor, most)
		)
	end
end)

T("an_idle_guest_does_not_run_ahead", function(expect)
	const guest = guestOf()
	const rate, used = play(guest, Pacer.new(guest), 5e6, 0.8, 300000)
	expect(math.abs(rate - 1) < 0.03, ("guest time runs at %.3f"):format(rate))
	expect(used < 0.1, ("%.2f host seconds a second for a nearly idle guest"):format(used))
	expect(
		math.abs(guest.timerDivisor - 5e6 * 0.8 * 0.95 / PIT_HZ) <= 0.25,
		"skipped steps count as speed: divisor " .. guest.timerDivisor
	)
end)

T("a_slow_host_gives_the_least_divisor", function(expect)
	const guest = guestOf()
	guest.timerDivisor = 4
	const rate = play(guest, Pacer.new(guest), 0.6e6, 1)
	expect(guest.timerDivisor == 1, "divisor " .. guest.timerDivisor)
	expect(math.abs(rate - 0.5) < 0.03, ("guest time runs at %.3f"):format(rate))
end)

T("the_speed_is_followed_when_it_changes", function(expect)
	const guest = guestOf()
	const pacer = Pacer.new(guest)
	play(guest, pacer, 6e6, 1)
	const fast = guest.timerDivisor
	const rate = play(guest, pacer, 2.5e6, 1)
	expect(fast > 4 and guest.timerDivisor < 2.1, ("%g, %g"):format(fast, guest.timerDivisor))
	expect(math.abs(rate - 1) < 0.03, ("guest time runs at %.3f"):format(rate))
end)

T("lost_time_is_not_made_up", function(expect)
	const guest = guestOf()
	const pacer = Pacer.new(guest)
	pacer:advance(30) -- a window dragged for half a minute
	expect(pacer.target <= 0.1 * PIT_HZ + 1, "target " .. pacer.target)
	pacer:measure(30, 1, 1, 1e9)
	expect(guest.timerDivisor == 1, "a hitch is no measurement")
	guest.clock = 1e9 -- far ahead: wait at most as long
	pacer:advance(FRAME)
	expect(not pacer:caughtUp() or pacer.target >= 1e9 - 0.1 * PIT_HZ, "far behind")
	for _ = 1, 7 do
		pacer:advance(FRAME)
	end
	expect(not pacer:caughtUp(), "still waiting after an eighth of a second")
end)

-- The machine's clock with whole and fractional divisors, changed between runs:
-- JMP $ for busy time, HLT with IRQ0 for idle time.
local function clockRun(code, divisors)
	const m = Machine.new(
		{ Memory = Memory, Cpu = Cpu, Pic = Pic, Pit = Pit, Sb16 = Sb16 },
		{ memorySize = 1024 * 1024, cpu = { cpuLevel = "486" } }
	)
	for i, byte in code do
		m.mem:write8(0x1000 + i - 1, byte)
	end
	m.mem:write16(8 * 4, 0x1100) -- IRQ0: mov al,20h; out 20h,al; inc word [500h]; iret
	m.mem:write16(8 * 4 + 2, 0)
	for i, byte in { 0xB0, 0x20, 0xE6, 0x20, 0xFF, 0x06, 0x00, 0x05, 0xCF } do
		m.mem:write8(0x1100 + i - 1, byte)
	end
	m.pic.master.offset = 8
	m.pic.master.imr = 0
	m.cpu:loadSeg("cs", 0)
	m.cpu:loadSeg("ds", 0)
	m.cpu:loadSeg("ss", 0)
	m.cpu:setSP(0x8000)
	m.cpu.ip = 0x1000
	m.cpu.halted = false
	m.pit:out8(0x43, 0x34)
	m.pit:out8(0x40, 0xE9)
	m.pit:out8(0x40, 0x03) -- every 1001 counts: no whole number of steps
	-- Every interrupt must find the CPU after a whole number of steps.
	local whole = true
	const deliver = m.deliverInterrupt
	m.deliverInterrupt = function(self)
		whole = whole and self.cpu.tsc % 1 == 0 and self.devPhase % 1 == 0
		return deliver(self)
	end
	local counts = 0
	for _, divisor in divisors do
		m.timerDivisor = divisor
		local steps = 0
		repeat
			const ran = m:run(5000)
			steps += ran
		until steps >= 100000 or ran == 0
		counts += steps / divisor
	end
	return m, counts, whole
end

T("the_clock_counts_steps_over_the_divisor", function(expect)
	for _, divisors in { { 1 }, { 2.75 }, { 1.25, 16, 4.5, 1 } } do
		for name, code in { busy = { 0xFB, 0xEB, 0xFE }, idle = { 0xFB, 0xF4, 0xEB, 0xFD } } do
			const m, counts, whole = clockRun(code, divisors)
			const what = ("%s %g: "):format(name, divisors[1])
			expect(math.abs(m.clock - counts) <= #divisors + 1, what .. m.clock .. " of " .. counts)
			const ticks = m.mem:read16(0x500)
			expect(math.abs(ticks - counts / 1001) <= 2, what .. ticks .. " interrupts")
			expect(whole and m.clock % 1 == 0, what .. "a fraction of a step")
			if name == "busy" then
				expect(m.idleSteps == 0, what .. m.idleSteps .. " idle steps")
			else
				expect(m.idleSteps > counts * divisors[#divisors] * 0.8, what .. "few idle steps")
			end
		end
	end
end)

return TESTS
