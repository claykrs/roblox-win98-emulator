--!strict
-- Pit.lua -- 8254 programmable interval timer.
--
-- Machine advances all three counters once per emulated instruction. Channel 0
-- raises IRQ0 every reload; channel 1 is the refresh timer and channel 2 drives
-- the PC speaker. The BIOS uses channel 0 both for the system tick and as a
-- calibrated delay source, so reads must return a changing count.

const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift

const Pit = {}
Pit.__index = Pit

const CHANNELS = 3

type Channel = {
	reload: number,
	counter: number,
	access: number, -- 1 LSB, 2 MSB, 3 LSB-then-MSB
	mode: number,
	bcd: boolean,
	flipFlop: number,
	latched: number?,
	statusLatched: number?, -- read-back status byte, returned before the count
	output: boolean, -- of the one-shot modes; Pit.output knows them all
	-- One-shot modes (0, 1, 4, 5): false from a count write to its terminal
	-- count, then true until the next one. nil in checkpoints from before the
	-- field: those may hold mode 0 for a periodic channel (a counter latch used
	-- to reset the mode), so they keep reloading until a count is written.
	done: boolean?,
}

export type Pit = typeof(setmetatable(
	{} :: {
		channels: { Channel },
		irqPending: boolean,
		channel0Divisor: number,
		channel0Phase: number,
		gate2: boolean, -- channel 2's gate input, port 61h bit 0
		in8: (self: Pit, port: number) -> number,
		out8: (self: Pit, port: number, value: number) -> (),
		advance: (self: Pit, cycles: number) -> boolean,
		reset: (self: Pit) -> (),
		output: (self: Pit, index: number) -> boolean,
		setGate2: (self: Pit, high: boolean) -> (),
	},
	Pit
))

local function newChannel(): Channel
	return {
		reload = 0,
		counter = 0x10000,
		access = 3,
		mode = 3,
		bcd = false,
		flipFlop = 0,
		latched = nil,
		statusLatched = nil,
		output = false,
	}
end

function Pit.new(): Pit
	local self = setmetatable({}, Pit) :: any
	self.channels = { newChannel(), newChannel(), newChannel() }
	self.irqPending = false
	-- Channel 0 (IRQ0) advances once per `channel0Divisor` advance() calls so a
	-- host can keep channel 2 fast (speed benchmarks) without flooding guests
	-- with timer IRQs far above real-time rate.
	self.channel0Divisor = 1
	self.channel0Phase = 0
	-- High until the guest first writes port 61h.
	self.gate2 = true
	return self
end

function Pit.reset(self: Pit)
	self.channels = { newChannel(), newChannel(), newChannel() }
	self.irqPending = false
	self.gate2 = true
end

-- The output pin of a channel. Mode 3 is high for the first half of a period,
-- mode 2 until its last count, and a low gate holds both high.
function Pit.output(self: Pit, index: number): boolean
	const channel = self.channels[index + 1]
	const mode = channel.mode
	if mode == 2 or mode == 3 then
		if index == 2 and not self.gate2 then
			return true
		end
		const period = if channel.reload == 0 then 0x10000 else channel.reload
		return channel.counter > (if mode == 3 then period // 2 else 1)
	end
	return channel.output
end

-- Channel 2's gate: low stops the count (modes 1 and 5 run on), and the rising
-- edge restarts modes 2 and 3 and triggers modes 1 and 5.
function Pit.setGate2(self: Pit, high: boolean)
	const channel = self.channels[3]
	const mode = channel.mode
	if high and not self.gate2 and mode ~= 0 and mode ~= 4 then
		channel.counter = if channel.reload == 0 then 0x10000 else channel.reload
		channel.done = false
		channel.output = mode ~= 1
	end
	self.gate2 = high
end

local function reloadValue(channel: Channel): number
	return if channel.reload == 0 then 0x10000 else channel.reload
end

-- What a read of the count returns. Mode 3 counts down by two, once through for
-- each half of the period.
local function visibleCount(channel: Channel): number
	const counter = channel.counter
	if channel.mode ~= 3 then
		return counter
	end
	const period = reloadValue(channel)
	return band(if counter * 2 > period then counter * 2 - period else counter * 2, 0x1FFFE)
end

function Pit.advance(self: Pit, cycles: number): boolean
	local irq = false
	const channels = self.channels
	-- Channel 0 sees one count per `channel0Divisor` guest steps; batched calls
	-- (cycles > 1) carry the remainder in channel0Phase.
	local channel0Cycles = cycles
	if self.channel0Divisor > 1 then
		const total = self.channel0Phase + cycles
		channel0Cycles = total // self.channel0Divisor
		self.channel0Phase = total - channel0Cycles * self.channel0Divisor
	end
	for index = 0, CHANNELS - 1 do
		const ticks = if index == 0 then channel0Cycles else cycles
		if ticks == 0 then
			continue
		end
		const channel = channels[index + 1]
		if index == 2 and not self.gate2 and channel.mode ~= 1 and channel.mode ~= 5 then
			continue
		end
		local remaining = channel.counter - ticks
		if remaining <= 0 then
			const mode = channel.mode
			if mode == 2 or mode == 3 or channel.done == nil then
				-- Periodic: reload as often as the batch covers.
				const period = if channel.reload == 0 then 0x10000 else channel.reload
				const wraps = -remaining // period + 1
				remaining += wraps * period
				channel.output = true
				irq = irq or index == 0
			else
				-- One terminal count per load, then the counter runs on from
				-- FFFFh without effect. Mode 0 drives the output high there and
				-- leaves it high: SeaBIOS uses this on channel 2 for TSC
				-- calibration and polls PPI bit 5.
				remaining = (remaining - 1) % 0x10000 + 1
				if not channel.done then
					irq = irq or index == 0
				end
				channel.done = true
				channel.output = true
			end
		end
		channel.counter = remaining
	end
	if irq then
		self.irqPending = true
	end
	return irq
end

-- Guest steps until channel 0 next reaches terminal count (its IRQ0 edge), so
-- a halted CPU can skip straight to it.
function Pit.stepsToIrq0(self: Pit): number
	const channel = self.channels[1]
	const counts = math.max(1, channel.counter)
	if self.channel0Divisor > 1 then
		return math.max(1, counts * self.channel0Divisor - self.channel0Phase)
	end
	return counts
end

function Pit.out8(self: Pit, port: number, value: number)
	value = band(value, 0xFF)
	if port == 0x43 then
		const channelIndex = rshift(value, 6)
		if channelIndex == 3 then
			-- Read-back command (11 !COUNT !STATUS C2 C1 C0 0). Bits 1-3 select
			-- channels; a clear bit 5 latches the count, a clear bit 4 latches
			-- the status byte, which the next read returns before the count.
			-- WIN98 SETUP times IDIV with 0xC8 (channel 2, count + status).
			const latchCount = band(value, 0x20) == 0
			const latchStatus = band(value, 0x10) == 0
			for index = 0, 2 do
				if band(value, lshift(2, index)) ~= 0 then
					const target = self.channels[index + 1]
					if latchCount and target.latched == nil then
						target.latched = visibleCount(target)
					end
					if latchStatus and target.statusLatched == nil then
						target.statusLatched = bor(
							if self:output(index) then 0x80 else 0,
							lshift(target.access, 4),
							lshift(target.mode, 1),
							if target.bcd then 1 else 0
						)
					end
				end
			end
			return
		end
		const channel = self.channels[channelIndex + 1]
		if band(rshift(value, 4), 3) == 0 then
			-- Counter latch: freeze the count and keep the channel's mode,
			-- access and BCD settings (a latched channel 2 keeps toggling 61h).
			if channel.latched == nil then
				channel.latched = visibleCount(channel)
			end
			channel.flipFlop = 0
			return
		end
		channel.access = band(rshift(value, 4), 3)
		const mode = band(rshift(value, 1), 7)
		channel.mode = if mode > 5 then mode - 4 else mode -- 6 and 7 are 2 and 3
		channel.output = mode ~= 0
		channel.bcd = band(value, 1) ~= 0
		channel.flipFlop = 0
		channel.latched = nil
		return
	end
	if port >= 0x40 and port <= 0x42 then
		const channel = self.channels[port - 0x40 + 1]
		if channel.access == 1 then
			channel.reload = band(value, 0xFF)
		elseif channel.access == 2 then
			channel.reload = lshift(band(value, 0xFF), 8)
		else
			if channel.flipFlop == 0 then
				channel.reload = band(channel.reload, 0xFF00) + band(value, 0xFF)
				channel.flipFlop = 1
				return -- the count loads with its high byte
			else
				channel.reload = band(value, 0xFF) * 0x100 + band(channel.reload, 0xFF)
				channel.flipFlop = 0
			end
		end
		if channel.mode == 1 or channel.mode == 5 then
			return -- a rising gate starts these, not the count
		end
		channel.counter = reloadValue(channel)
		channel.output = channel.mode ~= 0
		channel.done = false
	end
end

function Pit.in8(self: Pit, port: number): number
	if port < 0x40 or port > 0x42 then
		return 0xFF
	end
	const channel = self.channels[port - 0x40 + 1]
	if channel.statusLatched ~= nil then
		const status = channel.statusLatched :: number
		channel.statusLatched = nil
		return status
	end
	local value
	if channel.latched ~= nil then
		value = channel.latched :: number
	else
		value = visibleCount(channel)
	end
	local result
	if channel.access == 1 then
		result = band(value, 0xFF)
		channel.latched = nil -- a one-byte read consumes the latch
	elseif channel.access == 2 then
		result = band(rshift(value, 8), 0xFF)
		channel.latched = nil
	else
		if channel.flipFlop == 0 then
			result = band(value, 0xFF)
			channel.flipFlop = 1
		else
			result = band(rshift(value, 8), 0xFF)
			channel.flipFlop = 0
			channel.latched = nil
		end
	end
	return result
end

return Pit
