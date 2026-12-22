--!native
--!optimize 2
--!strict
-- Opl3.lua -- Yamaha YMF262 (OPL3) FM synthesizer.
--
-- 36 operators in 18 two-operator channels, up to six four-operator channels,
-- the five-voice rhythm section, stereo output bits and the two AdLib timers.
-- Written from the public register and signal-path documentation of the chip.
--
-- Samples are made in blocks of at most BLOCK frames, aligned to the 64-sample
-- tremolo clock. Tremolo, vibrato and every register are constant inside a
-- block, so each operator first gets its attenuation curve written to `att`
-- and then runs a tight loop over it. Operators are numbered 1..36 so that
-- channel c (1..18) owns operators 2c-1 (modulator) and 2c (carrier).

const band, bor, bxor = bit32.band, bit32.bor, bit32.bxor
const lshift, rshift = bit32.lshift, bit32.rshift
const readu8, writeu8 = buffer.readu8, buffer.writeu8
const readu16, writeu16 = buffer.readu16, buffer.writeu16
const readi16, writei16 = buffer.readi16, buffer.writei16
const readf64, writef64 = buffer.readf64, buffer.writef64

const SAMPLE_RATE = 49716 -- 14.318 MHz / 288
const OPERATORS = 36
const CHANNELS = 18
const BLOCK = 64

const TIMER1_TICK = 80e-6
const TIMER2_TICK = 320e-6
const STATUS_IRQ = 0x80
const STATUS_TIMER1 = 0x40
const STATUS_TIMER2 = 0x20

-- Envelope stages.
const OFF, ATTACK, DECAY, SUSTAIN, RELEASE = 0, 1, 2, 3, 4
const ENV_MAX = 511 -- 9 bits of 0.1875 dB
-- The chip shuts an operator off at 1F8h. Output is already zero from 72 dB, so
-- 1F0h sounds the same and also catches notes held at sustain level 15.
const ENV_OFF = 0x1F0

const KEY_CHANNEL = 1 -- operator keyed by register B0h
const KEY_DRUM = 2 -- operator keyed by register BDh

-- Rhythm-mode operators (channels 7-9).
const HIHAT, SNARE, TOM, CYMBAL = 15, 16, 17, 18

-- Regions of the `work` buffer, each BLOCK f64 samples. The buses are indexed
-- by the output bits: nowhere, left, right, both.
const REGION = BLOCK * 8
const NO_MOD = 0
const MOD_A = REGION
const MOD_B = 2 * REGION
const MOD_C = 3 * REGION
const BUS = 4 * REGION
const WORK_SIZE = 8 * REGION

-- Attenuations below are in log2/256 units, the resolution of the sine ROM. One
-- envelope step (0.1875 dB) is 8 of them.
const SILENT = 0x1000
const INAUDIBLE = 0x0C00 -- 12 octaves down: every 12-bit sample truncates to 0
const NEGATIVE = 0x2000 -- sign flag carried along with the attenuation

const MULTIPLIERS = { 1, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 20, 24, 24, 30, 30 } -- halves
const KSL_ROM = { 0, 32, 40, 45, 48, 51, 53, 55, 56, 58, 59, 60, 61, 62, 63, 64 }
const KSL_SCALE = { 0, 1 / 2, 1 / 4, 1 } -- off, 3, 1.5 and 6 dB per octave

-- Eight waveforms of 1024 log-attenuation entries, u16.
local function buildWaves(): buffer
	const waves = buffer.create(8 * 1024 * 2)
	local function logSine(phase: number): number
		const quarter = band(phase, 0xFF)
		const index = band(phase, 0x100) ~= 0 and 255 - quarter or quarter
		return math.round(-math.log(math.sin((index + 0.5) * math.pi / 512), 2) * 256)
	end
	for phase = 0, 1023 do
		const second = phase >= 512
		const sine = logSine(phase)
		const double = logSine(phase * 2)
		const doubleSign = band(phase, 0x100) ~= 0 and NEGATIVE or 0
		const half = band(phase, 0x1FF)
		const values = {
			second and sine + NEGATIVE or sine, -- sine
			second and SILENT or sine, -- half sine
			sine, -- absolute sine
			band(phase, 0x100) ~= 0 and SILENT or sine, -- quarter-sine pulses
			second and SILENT or double + doubleSign, -- double-speed sine, half the time
			second and SILENT or double, -- the same, rectified
			second and NEGATIVE or 0, -- square
			second and (511 - half) * 8 + NEGATIVE or half * 8, -- exponential sawtooth
		}
		for wave, value in values do
			writeu16(waves, ((wave - 1) * 1024 + phase) * 2, value)
		end
	end
	return waves
end

-- Attenuation (plus sign flag) to a signed 13-bit sample, i16.
local function buildLevels(): buffer
	const levels = buffer.create(NEGATIVE * 2 * 2)
	for attenuation = 0, NEGATIVE - 1 do
		const mantissa = 1024 + math.round((2 ^ ((255 - attenuation % 256) / 256) - 1) * 1024)
		const sample = rshift(mantissa * 2, attenuation // 256)
		writei16(levels, attenuation * 2, sample)
		writei16(levels, (attenuation + NEGATIVE) * 2, -sample)
	end
	return levels
end

-- Envelope clocking. A rate (0..63) moves the envelope every RATE_PERIOD
-- samples by the amount its eight-step pattern gives.
const RATE_PERIOD: { number } = table.create(64, 0) -- [rate + 1]; 0: never
const RATE_STEP: { number } = table.create(512, 0) -- [rate * 8 + step + 1]

local function buildRates()
	const slow = {
		{ 0, 1, 0, 1, 0, 1, 0, 1 },
		{ 0, 1, 0, 1, 1, 1, 0, 1 },
		{ 0, 1, 1, 1, 0, 1, 1, 1 },
		{ 0, 1, 1, 1, 1, 1, 1, 1 },
	}
	const fast = {
		{ 1, 1, 1, 1, 1, 1, 1, 1 },
		{ 1, 1, 1, 2, 1, 1, 1, 2 },
		{ 1, 2, 1, 2, 1, 2, 1, 2 },
		{ 1, 2, 2, 2, 1, 2, 2, 2 },
	}
	for rate = 4, 63 do
		const octave = rate // 4
		RATE_PERIOD[rate + 1] = 2 ^ math.max(12 - octave, 0)
		for step = 1, 8 do
			local amount = slow[rate % 4 + 1][step]
			if octave == 15 then
				amount = 4
			elseif octave >= 13 then
				amount = fast[rate % 4 + 1][step] * (octave - 12)
			end
			RATE_STEP[rate * 8 + step] = amount
		end
	end
end

const WAVES = buildWaves()
const LEVELS = buildLevels()
buildRates()

const Opl3 = {}
Opl3.__index = Opl3
Opl3.SAMPLE_RATE = SAMPLE_RATE

export type Opl3 = typeof(setmetatable(
	{} :: {
		regs: buffer, -- both register banks as written
		latch: number, -- selected register, bit 8 = bank
		isNew: boolean, -- 105h bit 0: OPL3 features on
		rhythm: boolean, -- BDh bit 5
		status: number,
		timer1Left: number, -- seconds to the next overflow
		timer2Left: number,
		tick: number, -- samples since reset; clocks the envelopes and LFOs
		noise: number, -- 23-bit shift register
		tremolo: number, -- current LFO values, set for each block
		vibrato: number,
		pairing: { number }, -- by channel: 0 two-op, 1 / 2 first / second half of four-op
		feedback1: { number }, -- by channel: the modulator's last two samples
		feedback2: { number },
		-- By operator, derived from the registers:
		increment: { number }, -- phase step in 1/1024 cycles
		level: { number }, -- TL + KSL in envelope steps
		attackRate: { number },
		decayRate: { number },
		sustainRate: { number },
		releaseRate: { number },
		sustainLevel: { number },
		wave: { number }, -- byte offset into WAVES
		hasTremolo: { boolean },
		hasVibrato: { boolean },
		-- By operator, running state:
		keys: { number },
		stage: { number },
		envelope: { number },
		phase: { number }, -- 0 <= phase < 1024, with fraction
		att: buffer, -- BLOCK u16 attenuations per operator
		attFlat: { number }, -- value filling the operator's whole att row, or -1
		work: buffer,
		reset: (self: Opl3) -> (),
		in8: (self: Opl3, offset: number) -> number,
		out8: (self: Opl3, offset: number, value: number) -> (),
		advance: (self: Opl3, seconds: number) -> (),
		isActive: (self: Opl3) -> boolean,
		render: (self: Opl3, frames: number) -> buffer,
	},
	Opl3
))

-- Register offset 00h-15h within an operator group to operator number.
local function operatorAt(offset: number): number?
	const column, row = offset % 8, offset // 8
	if column > 5 or row > 2 then
		return nil
	end
	return (row * 3 + column % 3) * 2 + column // 3 + 1
end

const OPERATOR_AT: { number } = table.create(32, 0) -- [offset + 1]; 0: no operator
const OFFSET_OF: { number } = table.create(OPERATORS, 0) -- [operator]; includes the bank bit
for offset = 0, 31 do
	const operator = operatorAt(offset)
	if operator then
		OPERATOR_AT[offset + 1] = operator
		OFFSET_OF[operator] = offset
		OFFSET_OF[operator + CHANNELS] = 0x100 + offset
	end
end

local function channelOffset(channel: number): number
	return channel > 9 and 0x100 + channel - 10 or channel - 1
end

-- The channel whose F-number an operator plays.
local function pitchChannel(self: Opl3, operator: number): number
	const channel = (operator + 1) // 2
	return self.pairing[channel] == 2 and channel - 3 or channel
end

local function phaseIncrement(fnum: number, block: number, multiplier: number): number
	const base = rshift(lshift(fnum, block), 1)
	-- The accumulator has 19 bits; its top 10 index the waveform.
	return rshift(base * multiplier, 1) / 512
end

-- Recompute everything the registers decide about one operator.
local function updateOperator(self: Opl3, operator: number)
	const regs = self.regs
	const at = OFFSET_OF[operator]
	const pitch = channelOffset(pitchChannel(self, operator))
	const high = readu8(regs, 0xB0 + pitch)
	const fnum = bor(readu8(regs, 0xA0 + pitch), lshift(band(high, 3), 8))
	const block = band(rshift(high, 2), 7)

	const flags = readu8(regs, 0x20 + at)
	self.hasTremolo[operator] = band(flags, 0x80) ~= 0
	self.hasVibrato[operator] = band(flags, 0x40) ~= 0
	self.increment[operator] = phaseIncrement(fnum, block, MULTIPLIERS[band(flags, 15) + 1])

	const levels = readu8(regs, 0x40 + at)
	const scaling = math.max(KSL_ROM[rshift(fnum, 6) + 1] * 4 - (8 - block) * 32, 0)
	self.level[operator] = band(levels, 0x3F) * 4
		+ math.floor(scaling * KSL_SCALE[rshift(levels, 6) + 1])

	-- Key code: block and one F-number bit, chosen by NOTE-SEL (08h bit 6).
	const split = band(readu8(regs, 0x08), 0x40) ~= 0 and 8 or 9
	const keyCode = block * 2 + band(rshift(fnum, split), 1)
	const boost = band(flags, 0x10) ~= 0 and keyCode or keyCode // 4
	local function effective(rate: number): number
		return rate == 0 and 0 or math.min(rate * 4 + boost, 63)
	end
	const attackDecay = readu8(regs, 0x60 + at)
	const sustainRelease = readu8(regs, 0x80 + at)
	const release = effective(band(sustainRelease, 15))
	self.attackRate[operator] = effective(rshift(attackDecay, 4))
	self.decayRate[operator] = effective(band(attackDecay, 15))
	self.releaseRate[operator] = release
	-- EGT holds the note at the sustain level; without it the note rings out.
	self.sustainRate[operator] = band(flags, 0x20) ~= 0 and 0 or release
	const sustain = rshift(sustainRelease, 4)
	self.sustainLevel[operator] = (sustain == 15 and 31 or sustain) * 16

	local wave = band(readu8(regs, 0xE0 + at), 7)
	if not self.isNew then
		-- OPL2 compatibility: four waveforms, enabled by 01h bit 5.
		wave = band(readu8(regs, 0x01), 0x20) ~= 0 and band(wave, 3) or 0
	end
	self.wave[operator] = wave * 1024 * 2
end

local function updateAll(self: Opl3)
	for channel = 1, CHANNELS do
		self.pairing[channel] = 0
	end
	if self.isNew then
		const connected = readu8(self.regs, 0x104)
		for bit = 0, 5 do
			if band(connected, lshift(1, bit)) ~= 0 then
				const channel = bit < 3 and bit + 1 or bit + 7 -- 1-3 and 10-12
				self.pairing[channel] = 1
				self.pairing[channel + 3] = 2
			end
		end
	end
	for operator = 1, OPERATORS do
		updateOperator(self, operator)
	end
end

local function updateChannel(self: Opl3, channel: number)
	updateOperator(self, channel * 2 - 1)
	updateOperator(self, channel * 2)
end

local function setKey(self: Opl3, operator: number, source: number, on: boolean)
	const before = self.keys[operator]
	const after = on and bor(before, source) or band(before, 3 - source)
	self.keys[operator] = after
	if before == 0 and after ~= 0 then
		self.stage[operator] = ATTACK
		self.phase[operator] = 0
	elseif before ~= 0 and after == 0 then
		self.stage[operator] = RELEASE
	end
end

local function keyChannel(self: Opl3, channel: number, on: boolean)
	setKey(self, channel * 2 - 1, KEY_CHANNEL, on)
	setKey(self, channel * 2, KEY_CHANNEL, on)
end

local function writeRhythm(self: Opl3, value: number)
	const rhythm = band(value, 0x20) ~= 0
	self.rhythm = rhythm
	setKey(self, 13, KEY_DRUM, rhythm and band(value, 0x10) ~= 0) -- bass drum: channel 7
	setKey(self, 14, KEY_DRUM, rhythm and band(value, 0x10) ~= 0)
	setKey(self, SNARE, KEY_DRUM, rhythm and band(value, 0x08) ~= 0)
	setKey(self, TOM, KEY_DRUM, rhythm and band(value, 0x04) ~= 0)
	setKey(self, CYMBAL, KEY_DRUM, rhythm and band(value, 0x02) ~= 0)
	setKey(self, HIHAT, KEY_DRUM, rhythm and band(value, 0x01) ~= 0)
end

local function timerPeriod(self: Opl3, register: number, tick: number): number
	return (256 - readu8(self.regs, register)) * tick
end

local function writeTimerControl(self: Opl3, value: number)
	if band(value, 0x80) ~= 0 then
		self.status = 0 -- IRQ reset; the other bits are ignored
		return
	end
	const started = band(value, bxor(readu8(self.regs, 0x04), 0xFF))
	writeu8(self.regs, 0x04, value)
	if band(started, 1) ~= 0 then
		self.timer1Left = timerPeriod(self, 0x02, TIMER1_TICK)
	end
	if band(started, 2) ~= 0 then
		self.timer2Left = timerPeriod(self, 0x03, TIMER2_TICK)
	end
end

local function writeRegister(self: Opl3, register: number, value: number)
	const upper = register >= 0x100
	if upper and not self.isNew and register ~= 0x105 then
		return
	end
	if register == 0x04 then
		writeTimerControl(self, value)
		return
	end
	writeu8(self.regs, register, value)
	const index = band(register, 0xFF)
	if index < 0x20 then
		if register == 0x105 then
			self.isNew = band(value, 1) ~= 0
			updateAll(self)
		elseif register == 0x104 or register == 0x01 or register == 0x08 then
			updateAll(self)
		end
	elseif index < 0xA0 or index >= 0xE0 then
		const operator = OPERATOR_AT[band(index, 0x1F) + 1]
		if operator ~= 0 then
			updateOperator(self, upper and operator + CHANNELS or operator)
		end
	elseif register == 0xBD then
		writeRhythm(self, value)
	elseif index < 0xC0 and band(index, 15) < 9 then
		const channel = band(index, 15) + (upper and 10 or 1)
		const pairing = self.pairing[channel]
		if pairing == 2 then
			return -- the first half of a four-op channel sets pitch and key
		end
		updateChannel(self, channel)
		if pairing == 1 then
			updateChannel(self, channel + 3)
		end
		if index >= 0xB0 then
			const on = band(value, 0x20) ~= 0
			keyChannel(self, channel, on)
			if pairing == 1 then
				keyChannel(self, channel + 3, on)
			end
		end
	end
end

-- Write the operator's attenuation for the next `count` samples to its att row
-- and advance the envelope. Returns the lowest attenuation in the row.
local function runEnvelope(self: Opl3, operator: number, count: number): number
	const att = self.att
	const row = (operator - 1) * BLOCK * 2
	const base = self.level[operator] + (self.hasTremolo[operator] and self.tremolo or 0)
	const start = self.tick
	local stage = self.stage[operator]
	local envelope = self.envelope[operator]
	local position = 0 -- samples written so far
	local seek = 0 -- first sample whose clock edge has not been handled
	local loudest = ENV_MAX

	while true do
		if stage == ATTACK and (envelope == 0 or self.attackRate[operator] >= 60) then
			envelope = 0
			stage = DECAY
		end
		if stage == DECAY and envelope >= self.sustainLevel[operator] then
			stage = SUSTAIN
		end
		if stage ~= ATTACK and envelope >= ENV_OFF then
			envelope = ENV_MAX
			stage = OFF
		end

		local rate = 0
		if stage == ATTACK then
			rate = self.attackRate[operator]
		elseif stage == DECAY then
			rate = self.decayRate[operator]
		elseif stage == SUSTAIN then
			rate = self.sustainRate[operator]
		elseif stage == RELEASE then
			rate = self.releaseRate[operator]
		end
		const period = RATE_PERIOD[rate + 1]
		const edge = period == 0 and count or seek + -(start + seek) % period

		const total = math.min(base + envelope, ENV_MAX)
		loudest = math.min(loudest, total)
		if edge >= count then
			if position == 0 then
				if self.attFlat[operator] ~= total then
					self.attFlat[operator] = total
					for sample = 0, BLOCK - 1 do
						writeu16(att, row + sample * 2, total * 8)
					end
				end
			else
				self.attFlat[operator] = -1
				for sample = position, count - 1 do
					writeu16(att, row + sample * 2, total * 8)
				end
			end
			break
		end
		if edge > position then
			self.attFlat[operator] = -1
			for sample = position, edge - 1 do
				writeu16(att, row + sample * 2, total * 8)
			end
			position = edge
		end
		seek = edge + 1

		const step = RATE_STEP[rate * 8 + (start + edge) // period % 8 + 1]
		if stage == ATTACK then
			-- Exponential approach to full level.
			envelope = math.max(envelope - math.ceil((envelope + 1) * step / 8), 0)
		else
			envelope += step
		end
	end

	self.stage[operator] = stage
	self.envelope[operator] = envelope
	return loudest * 8
end

-- Phase step for this block, with vibrato applied to the F-number.
local function blockIncrement(self: Opl3, operator: number): number
	if not self.hasVibrato[operator] or self.vibrato == 0 then
		return self.increment[operator]
	end
	const regs = self.regs
	const pitch = channelOffset(pitchChannel(self, operator))
	const high = readu8(regs, 0xB0 + pitch)
	const fnum = bor(readu8(regs, 0xA0 + pitch), lshift(band(high, 3), 8))
	-- Depth follows the top three F-number bits; 1 is the full +-14 cents.
	const swing = math.floor(rshift(fnum, 7) * math.abs(self.vibrato))
	const multiplier = MULTIPLIERS[band(readu8(regs, 0x20 + OFFSET_OF[operator]), 15) + 1]
	const bent = self.vibrato < 0 and fnum - swing or fnum + swing
	return phaseIncrement(bent, band(rshift(high, 2), 7), multiplier)
end

-- Run one operator for a block: modulation is read from work region `mod`,
-- samples are added to region `out`.
local function runOperator(
	self: Opl3,
	operator: number,
	mod: number,
	out: number,
	gain: number,
	count: number
)
	const loudest = runEnvelope(self, operator, count)
	const increment = blockIncrement(self, operator)
	local phase = self.phase[operator]
	if loudest >= INAUDIBLE then
		self.phase[operator] = (phase + increment * count) % 1024
		return
	end
	const work, att, waves, levels = self.work, self.att, WAVES, LEVELS
	const wave = self.wave[operator]
	const row = (operator - 1) * BLOCK * 2
	phase += 8192 -- whole cycles that keep the modulated phase positive
	for sample = 0, count - 1 do
		const at = sample * 8
		const index = band(phase + readf64(work, mod + at), 1023)
		const level = readu16(waves, wave + index * 2) + readu16(att, row + sample * 2)
		writef64(work, out + at, readf64(work, out + at) + readi16(levels, level * 2) * gain)
		phase += increment
	end
	self.phase[operator] = phase % 1024
end

-- The first operator of a channel, which can modulate itself.
local function runModulator(self: Opl3, channel: number, out: number, count: number)
	const operator = channel * 2 - 1
	const amount = band(rshift(readu8(self.regs, 0xC0 + channelOffset(channel)), 1), 7)
	if amount == 0 then
		runOperator(self, operator, NO_MOD, out, 1, count)
		return
	end
	const loudest = runEnvelope(self, operator, count)
	const increment = blockIncrement(self, operator)
	local phase = self.phase[operator]
	if loudest >= INAUDIBLE then
		self.phase[operator] = (phase + increment * count) % 1024
		self.feedback1[channel] = 0
		self.feedback2[channel] = 0
		return
	end
	const work, att, waves, levels = self.work, self.att, WAVES, LEVELS
	const wave = self.wave[operator]
	const row = (operator - 1) * BLOCK * 2
	-- Sum of the last two samples; 7 is 4 pi, each step below halves it.
	const scale = 2 ^ (amount - 9)
	local last = self.feedback1[channel]
	local previous = self.feedback2[channel]
	phase += 8192
	for sample = 0, count - 1 do
		const at = sample * 8
		-- The phase adder drops the fraction of each input separately.
		const index = band(math.floor(phase) + (last + previous) * scale, 1023)
		const level = readu16(waves, wave + index * 2) + readu16(att, row + sample * 2)
		previous = last
		last = readi16(levels, level * 2)
		writef64(work, out + at, readf64(work, out + at) + last)
		phase += increment
	end
	self.phase[operator] = phase % 1024
	self.feedback1[channel] = last
	self.feedback2[channel] = previous
end

-- Work region of the bus that a channel's output bits select.
local function busOf(self: Opl3, channel: number): number
	const pan = self.isNew and band(rshift(readu8(self.regs, 0xC0 + channelOffset(channel)), 4), 3)
		or 3
	return BUS + pan * REGION
end

local function isAdditive(self: Opl3, channel: number): boolean
	return band(readu8(self.regs, 0xC0 + channelOffset(channel)), 1) ~= 0
end

local function isLive(self: Opl3, operator: number): boolean
	-- An attack at rate 0 never leaves silence.
	return self.envelope[operator] < ENV_OFF
		or (self.stage[operator] == ATTACK and self.attackRate[operator] > 0)
end

local function runTwoOp(self: Opl3, channel: number, count: number)
	const carrier = channel * 2
	const bus = busOf(self, channel)
	if isAdditive(self, channel) then
		runModulator(self, channel, bus, count)
		runOperator(self, carrier, NO_MOD, bus, 1, count)
		return
	end
	buffer.fill(self.work, MOD_A, 0, REGION)
	runModulator(self, channel, MOD_A, count)
	runOperator(self, carrier, MOD_A, bus, 1, count)
end

-- Channels c and c+3 joined. Each half's connection bit picks the algorithm;
-- operators that reach the output use the output bits of their own half.
local function runFourOp(self: Opl3, channel: number, count: number)
	const second = channel * 2
	const third, fourth = second + 5, second + 6
	const firstBus, secondBus = busOf(self, channel), busOf(self, channel + 3)
	const lateAdditive = isAdditive(self, channel + 3)
	buffer.fill(self.work, MOD_A, 0, 3 * REGION)
	if isAdditive(self, channel) then
		runModulator(self, channel, firstBus, count)
		runOperator(self, second, NO_MOD, MOD_B, 1, count)
		if lateAdditive then -- 1 + (2 > 3) + 4
			runOperator(self, third, MOD_B, secondBus, 1, count)
			runOperator(self, fourth, NO_MOD, secondBus, 1, count)
		else -- 1 + (2 > 3 > 4)
			runOperator(self, third, MOD_B, MOD_C, 1, count)
			runOperator(self, fourth, MOD_C, secondBus, 1, count)
		end
		return
	end
	runModulator(self, channel, MOD_A, count)
	if lateAdditive then -- (1 > 2) + (3 > 4)
		runOperator(self, second, MOD_A, firstBus, 1, count)
		runOperator(self, third, NO_MOD, MOD_C, 1, count)
	else -- 1 > 2 > 3 > 4
		runOperator(self, second, MOD_A, MOD_B, 1, count)
		runOperator(self, third, MOD_B, MOD_C, 1, count)
	end
	runOperator(self, fourth, MOD_C, secondBus, 1, count)
end

-- Hi-hat, snare and cymbal do not play their own phase: it is assembled from
-- bits of the hi-hat and cymbal phase counters and the noise generator.
local function runNoiseDrums(self: Opl3, count: number)
	const hihatLoudest = runEnvelope(self, HIHAT, count)
	const snareLoudest = runEnvelope(self, SNARE, count)
	const cymbalLoudest = runEnvelope(self, CYMBAL, count)
	const hihatStep = blockIncrement(self, HIHAT)
	const cymbalStep = blockIncrement(self, CYMBAL)
	local hihatPhase, cymbalPhase = self.phase[HIHAT], self.phase[CYMBAL]
	if math.min(hihatLoudest, snareLoudest, cymbalLoudest) >= INAUDIBLE then
		self.phase[HIHAT] = (hihatPhase + hihatStep * count) % 1024
		self.phase[CYMBAL] = (cymbalPhase + cymbalStep * count) % 1024
		return
	end
	const work, att, waves, levels = self.work, self.att, WAVES, LEVELS
	const hihatWave, snareWave = self.wave[HIHAT], self.wave[SNARE]
	const cymbalWave = self.wave[CYMBAL]
	const hihatRow = (HIHAT - 1) * BLOCK * 2
	const snareRow = (SNARE - 1) * BLOCK * 2
	const cymbalRow = (CYMBAL - 1) * BLOCK * 2
	const hihatBus, cymbalBus = busOf(self, 8), busOf(self, 9)
	local noise = self.noise
	for sample = 0, count - 1 do
		const hihat, cymbal = band(hihatPhase, 1023), band(cymbalPhase, 1023)
		const ring = band(
			bor(
				bxor(rshift(hihat, 2), rshift(hihat, 7)),
				bxor(rshift(hihat, 3), rshift(cymbal, 5)),
				bxor(rshift(cymbal, 3), rshift(cymbal, 5))
			),
			1
		)
		const hiss = band(noise, 1)
		const snareBit = band(rshift(hihat, 8), 1)
		const hihatIndex = ring * 0x200 + (ring ~= hiss and 0xD0 or 0x34)
		const snareIndex = snareBit * 0x200 + (snareBit ~= hiss and 0x100 or 0)
		const cymbalIndex = ring * 0x200 + 0x80

		const at, step = sample * 8, sample * 2
		const hihatLevel = readu16(waves, hihatWave + hihatIndex * 2)
			+ readu16(att, hihatRow + step)
		const snareLevel = readu16(waves, snareWave + snareIndex * 2)
			+ readu16(att, snareRow + step)
		const cymbalLevel = readu16(waves, cymbalWave + cymbalIndex * 2)
			+ readu16(att, cymbalRow + step)
		-- Rhythm voices are added to the mix twice.
		writef64(
			work,
			hihatBus + at,
			readf64(work, hihatBus + at)
				+ (readi16(levels, hihatLevel * 2) + readi16(levels, snareLevel * 2)) * 2
		)
		writef64(
			work,
			cymbalBus + at,
			readf64(work, cymbalBus + at) + readi16(levels, cymbalLevel * 2) * 2
		)

		hihatPhase += hihatStep
		cymbalPhase += cymbalStep
		-- x^23 + x^9 + 1. The chip shifts once per operator slot; once per sample
		-- is just as white.
		const carry = band(bxor(noise, rshift(noise, 14)), 1)
		noise = bor(rshift(noise, 1), lshift(carry, 22))
	end
	self.noise = noise
	self.phase[HIHAT] = hihatPhase % 1024
	self.phase[CYMBAL] = cymbalPhase % 1024
end

local function runRhythm(self: Opl3, count: number)
	-- Bass drum: channel 7. Its additive setting mutes the modulator.
	buffer.fill(self.work, MOD_A, 0, REGION)
	runModulator(self, 7, MOD_A, count)
	runOperator(self, 14, isAdditive(self, 7) and NO_MOD or MOD_A, busOf(self, 7), 2, count)
	runOperator(self, TOM, NO_MOD, busOf(self, 9), 2, count)
	runNoiseDrums(self, count)
end

local function anyLive(self: Opl3, first: number, last: number): boolean
	for operator = first, last do
		if isLive(self, operator) then
			return true
		end
	end
	return false
end

-- Add every sounding channel to the buses for `count` samples of one block.
local function runBlock(self: Opl3, count: number)
	const depths = readu8(self.regs, 0xBD)
	-- Tremolo: a 210-step triangle, 4.8 dB deep or 1 dB.
	const ramp = self.tick // 64 % 210
	const triangle = ramp < 105 and ramp or 210 - ramp
	self.tremolo = triangle // (band(depths, 0x80) ~= 0 and 4 or 16)
	-- Vibrato: eight steps of 1024 samples, 14 cents deep or 7.
	const swing = self.tick // 1024 % 8
	local vibrato = band(swing, 3) == 0 and 0 or (band(swing, 1) ~= 0 and 0.5 or 1)
	if band(depths, 0x40) == 0 then
		vibrato /= 2
	end
	self.vibrato = swing >= 4 and -vibrato or vibrato

	for channel = 1, CHANNELS do
		const pairing = self.pairing[channel]
		const first = channel * 2 - 1
		if self.rhythm and channel >= 7 and channel <= 9 then
			if channel == 7 and anyLive(self, 13, 18) then
				runRhythm(self, count)
			end
		elseif pairing == 1 then
			if anyLive(self, first, first + 1) or anyLive(self, first + 6, first + 7) then
				runFourOp(self, channel, count)
			end
		elseif pairing == 0 and anyLive(self, first, first + 1) then
			runTwoOp(self, channel, count)
		end
	end
end

function Opl3.new(): Opl3
	const self = setmetatable({
		regs = buffer.create(0x200),
		latch = 0,
		isNew = false,
		rhythm = false,
		status = 0,
		timer1Left = 0,
		timer2Left = 0,
		tick = 0,
		noise = 1,
		tremolo = 0,
		vibrato = 0,
		pairing = table.create(CHANNELS, 0),
		feedback1 = table.create(CHANNELS, 0),
		feedback2 = table.create(CHANNELS, 0),
		increment = table.create(OPERATORS, 0),
		level = table.create(OPERATORS, 0),
		attackRate = table.create(OPERATORS, 0),
		decayRate = table.create(OPERATORS, 0),
		sustainRate = table.create(OPERATORS, 0),
		releaseRate = table.create(OPERATORS, 0),
		sustainLevel = table.create(OPERATORS, 0),
		wave = table.create(OPERATORS, 0),
		hasTremolo = table.create(OPERATORS, false),
		hasVibrato = table.create(OPERATORS, false),
		keys = table.create(OPERATORS, 0),
		stage = table.create(OPERATORS, OFF),
		envelope = table.create(OPERATORS, ENV_MAX),
		phase = table.create(OPERATORS, 0),
		att = buffer.create(OPERATORS * BLOCK * 2),
		attFlat = table.create(OPERATORS, -1),
		work = buffer.create(WORK_SIZE),
	}, Opl3) :: any
	const opl = self :: Opl3
	opl:reset()
	return opl
end

function Opl3.reset(self: Opl3)
	buffer.fill(self.regs, 0, 0)
	self.latch = 0
	self.isNew = false
	self.rhythm = false
	self.status = 0
	self.timer1Left = 0
	self.timer2Left = 0
	self.tick = 0
	self.noise = 1
	for channel = 1, CHANNELS do
		self.feedback1[channel] = 0
		self.feedback2[channel] = 0
	end
	for operator = 1, OPERATORS do
		self.keys[operator] = 0
		self.stage[operator] = OFF
		self.envelope[operator] = ENV_MAX
		self.phase[operator] = 0
	end
	updateAll(self)
end

function Opl3.in8(self: Opl3, offset: number): number
	return band(offset, 1) == 0 and self.status or 0xFF
end

function Opl3.out8(self: Opl3, offset: number, value: number)
	const byte = band(value, 0xFF)
	if band(offset, 1) == 0 then
		-- A1 is latched with the address; either data port then writes there.
		self.latch = band(offset, 2) ~= 0 and 0x100 + byte or byte
	else
		writeRegister(self, self.latch, byte)
	end
end

function Opl3.advance(self: Opl3, seconds: number)
	const control = readu8(self.regs, 0x04)
	if band(control, 1) ~= 0 then
		self.timer1Left -= seconds
		if self.timer1Left <= 0 then
			const period = timerPeriod(self, 0x02, TIMER1_TICK)
			self.timer1Left = period - -self.timer1Left % period
			if band(control, 0x40) == 0 then
				self.status = bor(self.status, STATUS_IRQ, STATUS_TIMER1)
			end
		end
	end
	if band(control, 2) ~= 0 then
		self.timer2Left -= seconds
		if self.timer2Left <= 0 then
			const period = timerPeriod(self, 0x03, TIMER2_TICK)
			self.timer2Left = period - -self.timer2Left % period
			if band(control, 0x20) == 0 then
				self.status = bor(self.status, STATUS_IRQ, STATUS_TIMER2)
			end
		end
	end
end

function Opl3.isActive(self: Opl3): boolean
	return anyLive(self, 1, OPERATORS)
end

function Opl3.render(self: Opl3, frames: number): buffer
	const output = buffer.create(frames * 4)
	const work = self.work
	const left, right, both = BUS + REGION, BUS + 2 * REGION, BUS + 3 * REGION
	local done = 0
	while done < frames do
		if not self:isActive() then
			self.tick += frames - done -- the rest stays silent
			break
		end
		const count = math.min(BLOCK - self.tick % BLOCK, frames - done)
		buffer.fill(work, BUS, 0, 4 * REGION)
		runBlock(self, count)
		for sample = 0, count - 1 do
			const at = sample * 8
			const centre = readf64(work, both + at)
			const to = (done + sample) * 4
			writei16(output, to, math.clamp(centre + readf64(work, left + at), -32768, 32767))
			writei16(output, to + 2, math.clamp(centre + readf64(work, right + at), -32768, 32767))
		end
		self.tick += count
		done += count
	end
	return output
end

return Opl3
