--!strict
-- Speaker.lua -- the PC speaker.
--
-- PIT channel 2 drives the cone while port 61h bit 1 lets it through, so a
-- guest plays square waves (mode 3), toggles bit 1 itself or modulates pulse
-- widths. A sample is the share of its 24 PIT counts the cone was driven, which
-- gives 49716 Hz, the OPL3's rate. The machine calls `advance` just before the
-- PIT's own, and only while the speaker is on or `ringing`.

const SAMPLE_COUNTS = 24
const RATE = 14318180 / 12 / SAMPLE_COUNTS
const BLOCK = 512 -- frames per sink call, about 10 ms
const DRIVE = 8192 -- a square wave ends up at half of this either side of 0
const DC_BLOCK = 0.0025 -- share of the offset removed per sample (20 Hz high-pass)

-- The fields of Sb16.Format. The table is reused, so a sink must not keep it.
export type Format = {
	source: string,
	rate: number,
	channels: number,
	bits: number,
	left: number,
	right: number,
}
type Sink = (samples: buffer, format: Format) -> ()

const Speaker = {}
Speaker.__index = Speaker
Speaker.RATE = RATE

export type Speaker = typeof(setmetatable(
	{} :: {
		sink: Sink?,
		format: Format,
		block: buffer,
		frames: number, -- samples waiting in `block`
		audible: boolean, -- one of them is not 0
		counts: number, -- PIT counts into the current sample
		driven: number, -- how many of them drove the cone
		offset: number, -- the DC the high-pass has settled on
		ringing: boolean, -- the high-pass is still settling
	},
	Speaker
))

function Speaker.new(sink: Sink?): Speaker
	const self = setmetatable({}, Speaker) :: any
	self.sink = sink
	self.format = { source = "speaker", rate = RATE, channels = 1, bits = 16, left = 1, right = 1 }
	self:reset()
	return self
end

function Speaker.reset(self: Speaker)
	self.block = buffer.create(BLOCK * 2)
	self.frames = 0
	self.audible = false
	self.counts = 0
	self.driven = 0
	self.offset = 0
	self.ringing = false
end

local function flush(self: Speaker)
	const sink = self.sink
	if sink and self.audible then
		const samples = buffer.create(self.frames * 2)
		buffer.copy(samples, 0, self.block, 0, self.frames * 2)
		sink(samples, self.format)
	end
	self.frames = 0
	self.audible = false
end

-- Plays the next `counts` PIT counts of channel 2; `enabled` is port 61h bit 1.
function Speaker.advance(self: Speaker, counts: number, pit: any, enabled: boolean)
	const channel = pit.channels[3]
	const mode: number = channel.mode
	local period: number = pit:period(2)
	const periodic = (mode == 2 or mode == 3) and pit.gate2 and not channel.waiting
	local newCount: number | false = periodic and channel.next
	-- The count at which a periodic output goes low.
	local split = if mode == 3 then period // 2 else 1
	local counter: number = channel.counter
	local output: boolean = pit:output(2)
	local pending = channel.done == false and (pit.gate2 or mode == 1)
	while counts > 0 do
		local run = math.min(counts, SAMPLE_COUNTS - self.counts)
		if periodic then
			output = counter > split
			run = math.min(run, if output then counter - split else counter)
		elseif pending then
			run = math.min(run, counter)
		end
		counts -= run
		counter -= run
		self.counts += run
		if output and enabled then
			self.driven += run
		end
		if newCount and (counter <= 0 or mode == 3 and counter == split) then
			-- A new count starts with the next half of the wave.
			const ended = counter <= 0
			period = if newCount > 0 then newCount elseif channel.bcd then 10000 else 0x10000
			split = if mode == 3 then period // 2 else 1
			counter = if ended then period else math.max(1, split)
			newCount = false
		elseif counter <= 0 then
			if periodic then
				counter = period
			elseif pending then
				pending = false
				output = true
			end
		end
		if self.counts == SAMPLE_COUNTS then
			const level = self.driven / SAMPLE_COUNTS * DRIVE
			self.offset += (level - self.offset) * DC_BLOCK
			const value = math.round(level - self.offset)
			buffer.writei16(self.block, self.frames * 2, value)
			self.audible = self.audible or value ~= 0
			self.frames += 1
			self.counts = 0
			self.driven = 0
			if self.frames == BLOCK then
				flush(self)
			end
		end
	end
	self.ringing = enabled or self.driven > 0 or self.offset >= 0.5
	if not self.ringing then
		flush(self)
		self.offset = 0
		self.counts = 0
	end
end

return Speaker
