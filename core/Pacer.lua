--!strict
-- Pacer.lua -- keep the guest's clock at real time.
--
-- A machine counts guest time in instructions: timerDivisor of them are one PIT
-- count. With a fixed divisor the guest's clock runs too fast on a fast host, and
-- a program that needs a certain number of instructions per second (a software
-- synthesizer) starves although the host could run them. The pacer measures how
-- many instructions the host runs and sets the divisor so that they fill a second
-- of guest time, and tells the host when the guest has caught up.
--
-- The core has no clock, so the host passes the times. What a guest does then
-- depends on the speed of the host: leave the pacer out for repeatable runs.

const PIT_HZ = 14318180 / 12
const WINDOW_SECONDS = 0.25 -- between two changes of the divisor
const MIN_STEPS = 50000 -- fewer in a window say nothing about the speed
const HITCH_SECONDS = 0.25 -- a frame this long is a loading host, not a slow one
const MAX_LAG = 0.1 * PIT_HZ -- time the guest may catch up; the rest is lost
const HEADROOM = 0.95 -- of the measured speed, so that a lag can shrink
const GRAIN = 4 -- divisors are multiples of 1/4, exact in binary
const MIN_DIVISOR = 1
const MAX_DIVISOR = 16

const Pacer = {}
Pacer.__index = Pacer

-- The part of core/Machine.lua the pacer uses.
export type Guest = { clock: number, idleSteps: number, timerDivisor: number }

export type Pacer = typeof(setmetatable(
	{} :: {
		machine: Guest,
		target: number, -- machine.clock at which the guest has caught up
		speed: number, -- instructions a second, 0 until measured
		wall: number, -- sums since the last change of the divisor
		allowed: number,
		used: number,
		steps: number,
		idleMark: number,
	},
	Pacer
))

function Pacer.new(machine: Guest): Pacer
	return setmetatable({
		machine = machine,
		target = machine.clock,
		speed = 0,
		wall = 0,
		allowed = 0,
		used = 0,
		steps = 0,
		idleMark = machine.idleSteps,
	}, Pacer)
end

-- `dt` seconds of real time have passed: the guest may run as many more.
function Pacer.advance(self: Pacer, dt: number)
	const clock = self.machine.clock
	self.target = math.clamp(self.target + dt * PIT_HZ, clock - MAX_LAG, clock + MAX_LAG)
end

function Pacer.caughtUp(self: Pacer): boolean
	return self.machine.clock >= self.target
end

-- After a frame of `dt` seconds in which the machine was given `allowed` seconds
-- and ran `steps` steps in `used` seconds.
function Pacer.measure(self: Pacer, dt: number, allowed: number, used: number, steps: number)
	if dt > HITCH_SECONDS then
		return
	end
	self.wall += dt
	self.allowed += math.min(allowed, dt)
	self.used += used
	self.steps += steps
	if self.wall < WINDOW_SECONDS then
		return
	end
	const machine = self.machine
	const busy = self.steps - (machine.idleSteps - self.idleMark)
	if busy >= MIN_STEPS and self.used > 0 then
		const speed = busy / self.used * (self.allowed / self.wall)
		self.speed = if self.speed == 0 then speed else (self.speed + speed) / 2
		const divisor = self.speed * HEADROOM / PIT_HZ
		machine.timerDivisor =
			math.clamp(math.round(divisor * GRAIN) / GRAIN, MIN_DIVISOR, MAX_DIVISOR)
	end
	self.wall, self.allowed, self.used, self.steps = 0, 0, 0, 0
	self.idleMark = machine.idleSteps
end

return Pacer
