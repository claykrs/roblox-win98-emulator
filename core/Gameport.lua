--!strict
-- Gameport.lua -- the PC joystick port at 200h-207h (the BIOS and games use 201h).
--
-- A write fires four one-shot timers. Bits 0-3 of a read stay 1 until the timer
-- of an axis runs out, after 24.2 us + 11 us per kOhm of its 0-100 kOhm
-- potentiometer. Bits 4-7 are the buttons, 0 while pressed. Nothing plugged in
-- reads as FFh: without a potentiometer a timer never runs out.

const band, bor, lshift = bit32.band, bit32.bor, bit32.lshift

const AXES = 4
const PIT_HZ = 14318180 / 12
const BASE_COUNTS = 24.2e-6 * PIT_HZ
const RANGE_COUNTS = 1100e-6 * PIT_HZ -- a full 100 kOhm

const Gameport = {}
Gameport.__index = Gameport

Gameport.BASE = 0x200

export type Gameport = typeof(setmetatable(
	{} :: {
		axes: { number }, -- PIT counts each connected axis takes, X1 Y1 X2 Y2
		buttons: number, -- pressed ones, bit 0 is button 1
		ends: { number }, -- when each axis timer runs out, in PIT counts
	},
	Gameport
))

function Gameport.new(): Gameport
	return setmetatable({ axes = {}, buttons = 0, ends = { 0, 0, 0, 0 } }, Gameport)
end

-- The stick stays where the host holds it; only the timers forget.
function Gameport.reset(self: Gameport)
	self.ends = { 0, 0, 0, 0 }
end

-- Positions run from -1 (left, up) to 1 (right, down). Two axes are one
-- joystick, four are two joysticks or one with a throttle and rudder. nil
-- unplugs it.
function Gameport.set(self: Gameport, positions: { number }?, buttons: number?)
	const axes: { number } = {}
	if positions then
		for index = 1, math.min(#positions, AXES) do
			const share = (math.clamp(positions[index], -1, 1) + 1) / 2
			axes[index] = BASE_COUNTS + share * RANGE_COUNTS
		end
	end
	self.axes = axes
	self.buttons = if positions then band(buttons or 0, 0x0F) else 0
end

-- `now` is guest time in PIT counts.
function Gameport.read(self: Gameport, now: number): number
	local value = 0xF0 - lshift(self.buttons, 4)
	for index = 1, AXES do
		if not self.axes[index] or now < self.ends[index] then
			value = bor(value, lshift(1, index - 1))
		end
	end
	return value
end

-- A timer that is still running ignores the write.
function Gameport.fire(self: Gameport, now: number)
	for index, counts in self.axes do
		if now >= self.ends[index] then
			self.ends[index] = now + counts
		end
	end
end

return Gameport
