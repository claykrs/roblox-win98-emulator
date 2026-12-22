--!strict
-- Sb16.lua -- practical ISA Sound Blaster 16 subset.
--
-- DSP commands, mixer registers, 8- and 16-bit PCM and ADPCM DMA playback, the
-- direct DAC and ADC, the OPL3 FM chip (core/Opl3.lua, injected) and the MIDI
-- port (an MPU-401 in UART mode at 330h, and the DSP's own MIDI commands). The
-- sink receives what the guest plays as WAV samples with a Format saying where
-- they come from and how the mixer's volumes and tone controls are set;
-- Sb16.mixdown applies that, and adding the streams up is left to the host. DMA
-- moves in guest time, driven by the machine's periodic tick.
-- Recording takes what the mixer's input switches select: the CD, the FM chip
-- and a microphone the host may supply.

const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift

const DEFAULT_BASE = 0x220
const MPU_BASE = 0x330 -- data; status and commands are one up
const DEFAULT_IRQ = 5
const DEFAULT_DMA = 1
const DEFAULT_DMA16 = 5
const COPYRIGHT = "COPYRIGHT (C) CREATIVE TECHNOLOGY LTD, 1992."
-- Bytes of a DSP 4.05's internal RAM that drivers read with F9h (the rest
-- read 0), as DOSBox-X answers them.
const DSP_RAM: { [number]: number } = { [0x0E] = 0xFF, [0x0F] = 0x07, [0x37] = 0x38 }

const PARAM_COUNTS: { [number]: number } = {
	[0x04] = 1, -- ASP mode
	[0x05] = 2, -- ASP codec parameter
	[0x08] = 1, -- ASP version
	[0x0E] = 2, -- ASP register write
	[0x0F] = 1, -- ASP register read
	[0xF9] = 1, -- DSP internal RAM read
	[0x10] = 1, -- direct DAC
	[0x14] = 2, -- single-cycle 8-bit DMA
	[0x16] = 2, -- single-cycle ADPCM, see ADPCM
	[0x17] = 2,
	[0x24] = 2, -- single-cycle 8-bit recording
	[0x38] = 1, -- MIDI output
	[0x74] = 2,
	[0x75] = 2,
	[0x76] = 2,
	[0x77] = 2,
	[0x80] = 2, -- silence
	[0xE0] = 1, -- identification: answers the complement
	[0xE2] = 1, -- DMA identification
	[0xE4] = 1, -- write test register
	[0x40] = 1, -- time constant
	[0x41] = 2, -- output sample rate
	[0x42] = 2, -- input sample rate
	[0x48] = 2, -- block size
}

-- Bxh (16-bit) and Cxh (8-bit) DMA commands take a mode byte and a length.
local function paramCount(command: number): number
	if command >= 0xB0 and command <= 0xCF then
		return 3
	end
	return PARAM_COUNTS[command] or 0
end

-- Creative's ADPCM: a code is a sign and a magnitude, coded as steps that grow
-- after magnitudes of `up` or more and shrink after a 0. `units` holds half the
-- step of each size after the first, whose step is 1.
type Adpcm = { shifts: { number }, sign: number, up: number, units: { number } }
const ADPCM_4: Adpcm = { shifts = { 4, 0 }, sign = 8, up = 5, units = { 1, 2, 4 } }
const ADPCM_3: Adpcm = { shifts = { 5, 2, -1 }, sign = 4, up = 3, units = { 1, 2, 4, 5 } }
const ADPCM_2: Adpcm = { shifts = { 6, 4, 2, 0 }, sign = 2, up = 1, units = { 1, 2, 4, 8, 16 } }
-- The commands that play it. With `reference` the first byte is a plain sample
-- the codes build on, and not heard.
const ADPCM: { [number]: { codec: Adpcm, reference: boolean, autoinit: boolean } } = {
	[0x16] = { codec = ADPCM_2, reference = false, autoinit = false },
	[0x17] = { codec = ADPCM_2, reference = true, autoinit = false },
	[0x1F] = { codec = ADPCM_2, reference = true, autoinit = true },
	[0x74] = { codec = ADPCM_4, reference = false, autoinit = false },
	[0x75] = { codec = ADPCM_4, reference = true, autoinit = false },
	[0x76] = { codec = ADPCM_3, reference = false, autoinit = false },
	[0x77] = { codec = ADPCM_3, reference = true, autoinit = false },
	[0x7D] = { codec = ADPCM_4, reference = true, autoinit = true },
	[0x7F] = { codec = ADPCM_3, reference = true, autoinit = true },
}

-- E2h answers by DMA: each bit of its parameter adds or subtracts its own
-- value, with signs that change from call to call, and so does a constant.
const IDENTIFICATION_SEED = 0xAA
const IDENTIFICATION_NEGATIVE: { number } = { 0x96, 0xA5, 0x69, 0x5A }
const IDENTIFICATION_CONSTANT: { number } = { -106, 165, -151, 90 }

-- The machine calls tick() once per this many PIT input clocks.
const COUNT_SECONDS = 1 / 1193182
const TICK_COUNTS = 1024
const TICK_SECONDS = TICK_COUNTS * COUNT_SECONDS

-- DMA is moved in slices of this length, short enough for the DMA counters to
-- serve as a play position.
const SLICE_SECONDS = 1 / 250
-- FM is rendered at the latest after this many frames.
const FM_FRAMES = 512
-- The direct DAC (10h) holds its level until the next one: a frame per this many
-- PIT counts, in blocks of DAC_BLOCK. It falls silent DAC_TICKS after the last.
const DAC_COUNTS = 24
const DAC_BLOCK = 512
const DAC_TICKS = math.ceil(0.1 / TICK_SECONDS)
-- Direct ADC (20h) reads further apart than this do not belong together.
const ADC_LIMIT = 0.1 / COUNT_SECONDS
-- A MIDI cable carries 3125 bytes per second.
const MIDI_BYTES = 3125 * TICK_SECONDS
const MPU_ACK = 0xFE
-- A source is recorded this much later than it plays, because it arrives in
-- blocks (a CD sector is 13 ms), and at most INPUT_LIMIT of it waits.
const INPUT_DELAY = 0.02
const INPUT_LIMIT = 0.1

-- Samples are WAV-style: unsigned 8-bit or signed 16-bit little-endian,
-- interleaved. The table is reused, so a sink must not keep it.
export type Format = {
	source: string, -- "dsp" or "fm"; "cd" and "speaker" from Ide and Speaker
	rate: number, -- frames per second; 0 when the guest set none
	channels: number,
	bits: number,
	left: number, -- gain the mixer gives it on each output; can exceed 1
	right: number,
	tone: Tone?, -- the bass and treble controls; nil while they are in the middle
}
-- Per output (left, right): the gain at either end, and where a source's filters
-- stand, so its blocks must go through Sb16.mixdown once each, in order.
export type Tone = {
	bass: { number },
	treble: { number },
	low: { number },
	mid: { number },
}

-- Sound on its way to the recording DMA: samples since `position` (in frames,
-- from 0) are still to be recorded.
type Input = { rate: number, left: { number }, right: { number }, position: number }

-- The host's microphone: the next `frames` signed 16-bit mono samples at `rate`,
-- or nil for silence.
export type Microphone = (frames: number, rate: number) -> buffer?

-- What is plugged into the MIDI port, a synthesizer or a keyboard, byte by byte.
export type Midi = {
	writeByte: ((self: any, value: number) -> ())?,
	readByte: ((self: any) -> number?)?, -- nil: nothing was played
}

export type Config = {
	midi: Midi?,
	fm: any?, -- an Opl3
	microphone: Microphone?,
	base: number?,
	irq: number?,
	dma: any?,
	dmaChannel: number?,
	dma16Channel: number?,
	sink: ((samples: buffer, format: Format) -> ())?,
}

const Sb16 = {}
Sb16.__index = Sb16

export type Sb16 = typeof(setmetatable(
	{} :: {
		base: number,
		irq: number,
		dma: any?,
		dmaChannel: number,
		dma16Channel: number?, -- nil: 16-bit transfers use the 8-bit channel
		sink: (samples: buffer, format: Format) -> (),
		format: Format,
		fmFormat: Format,
		fm: any?,
		audible: boolean, -- the host listens; without it FM is not rendered
		tickCounts: number, -- PIT counts since the last tick, kept by the machine
		fmCounts: number, -- how many of them the FM timers have seen
		fmFrames: number, -- FM frames due but not rendered yet
		resetHeld: boolean,
		readQueue: { number },
		readHead: number,
		pendingCommand: number?,
		pendingParams: { number },
		pendingNeeded: number,
		versionMajor: number,
		versionMinor: number,
		mixerAddress: number,
		mixerRegs: { [number]: number },
		speakerOn: boolean,
		sampleRate: number,
		rateIsBytes: boolean, -- set by a time constant, which counts both channels
		blockSize: number,
		remaining: number,
		active: boolean,
		autoinit: boolean,
		paused: boolean,
		irqPending: boolean,
		irqStatus8: boolean, -- mixer 82h bit 0, cleared by reading 22Eh
		irqStatus16: boolean, -- mixer 82h bit 1, cleared by reading 22Fh
		sixteen: boolean, -- the current transfer moves 16-bit samples
		signed: boolean,
		frameBytes: number, -- bytes per sample frame of the current transfer
		due: number, -- bytes the sample clock owes the current transfer
		recording: boolean, -- the last transfer was a recording
		inputs: { [string]: Input }, -- by source: "fm", "cd"
		microphone: Microphone?,
		silent: boolean, -- 80h: a block without DMA
		adpcm: number?, -- the command that plays ADPCM, a key of ADPCM
		adpcmReference: boolean, -- the next byte is the reference
		adpcmSample: number,
		adpcmStep: number, -- 0 or an index into the codec's units
		clock: number, -- PIT counts up to the last tick
		dacFormat: Format,
		dacBlock: buffer,
		dacFrames: number, -- frames waiting in dacBlock
		dacCounts: number, -- how far into this tick they reach
		dacTicks: number, -- ticks until the direct DAC stops; 0: it has
		adcTime: number, -- clock of the last direct ADC read
		lastAdc: number,
		identification: number, -- E2h: the running value, and the calls so far
		identifications: number,
		midi: Midi?,
		midiDue: number, -- bytes the cable could have brought by now
		midiUart: boolean, -- 34h-37h: every byte is MIDI until a reset
		midiInput: number?, -- the command (30h-37h) that has the DSP receive MIDI
		midiClock: number, -- clock when it began, for time stamps
		mpuUart: boolean, -- 3Fh: the MPU-401 passes bytes on
		mpuQueue: { number }, -- bytes to read at 330h
		irqStatusMpu: boolean, -- mixer 82h bit 2, cleared by reading 330h
		testRegister: number,
		aspRegs: { [number]: number }, -- the DSP's ASP register file (0Eh/0Fh)
		lastCommand: number,
		lastDac: number,
		in8: (self: Sb16, port: number) -> number,
		out8: (self: Sb16, port: number, value: number) -> (),
		resetDsp: (self: Sb16) -> (),
		executeCommand: (self: Sb16, command: number, params: { number }) -> (),
		takeIrq: (self: Sb16) -> boolean,
		pump: (self: Sb16, limit: number?) -> number,
		tick: (self: Sb16) -> number,
		reset: (self: Sb16) -> (),
		gains: (self: Sb16, source: string) -> (number, number),
		mix: (self: Sb16, format: any) -> (),
		capture: (self: Sb16, samples: buffer, format: any) -> (),
	},
	Sb16
))

local function word(low: number, high: number): number
	return bor(low, lshift(high, 8))
end

local function clearQueue(self: Sb16)
	self.readQueue = {}
	self.readHead = 1
end

local function queueByte(self: Sb16, value: number)
	self.readQueue[#self.readQueue + 1] = band(value, 0xFF)
end

local function hasData(self: Sb16): boolean
	return self.readHead <= #self.readQueue
end

local function dspRead(self: Sb16): number
	if not hasData(self) then
		return 0xFF
	end
	const value = self.readQueue[self.readHead]
	self.readHead += 1
	if self.readHead > #self.readQueue then
		clearQueue(self)
	end
	return value
end

-- The CT1745 mixer. Volumes are 5 bits (D7-D3) in 2 dB steps, a left and a
-- right register each. A CT1745 powers up at -14 dB with the CD muted, which
-- its amplifier makes up for; the host has none, so everything starts at full
-- volume.
const MASTER = 0x30
const VOLUMES: { [string]: number } = { dsp = 0x32, fm = 0x34, cd = 0x36 }
const OUTPUT_SWITCHES = 0x3C -- D2 CD left, D1 CD right
const OUTPUT_GAIN = 0x41 -- D7-D6: x1, x2, x4, x8
-- What goes to the left (3Dh) and the right (3Eh) recording channel: each has a
-- switch for both sides of every source, and one for the microphone.
const INPUT_SWITCHES = 0x3D
const INPUT_LEFT: { [string]: number } = { fm = 0x40, cd = 0x04 }
const INPUT_RIGHT: { [string]: number } = { fm = 0x20, cd = 0x02 }
const INPUT_MICROPHONE = 0x01
const INPUT_GAIN = 0x3F -- D7-D6, as OUTPUT_GAIN
const MICROPHONE = 0x3A
-- D7-D4, right register next: 0-7 are -14 to 0 dB, 8-15 are 0 to 14 dB. Creative
-- does not give the filters; these are shelves below 350 Hz and above 3.5 kHz.
const TREBLE = 0x44
const BASS = 0x46
const TONE_FLAT = 0x80
const BASS_HZ = 350
const TREBLE_HZ = 3500
const MIXER_DEFAULTS: { [number]: number } = {
	[0x30] = 0xF8,
	[0x31] = 0xF8,
	[0x32] = 0xF8,
	[0x33] = 0xF8,
	[0x34] = 0xF8,
	[0x35] = 0xF8,
	[0x36] = 0xF8,
	[0x37] = 0xF8,
	[0x3A] = 0xF8,
	[0x3C] = 0x1F,
	[0x3D] = 0x15,
	[0x3E] = 0x0B,
	[TREBLE] = TONE_FLAT,
	[TREBLE + 1] = TONE_FLAT,
	[BASS] = TONE_FLAT,
	[BASS + 1] = TONE_FLAT,
}
-- Sound Blaster Pro volumes, left in the high nibble and right in the low one,
-- are another view of the same settings.
const PRO_VOLUMES: { [number]: number } =
	{ [0x04] = 0x32, [0x22] = 0x30, [0x26] = 0x34, [0x28] = 0x36, [0x2E] = 0x38 }

local function mixerRegister(self: Sb16, index: number): number
	return self.mixerRegs[index] or MIXER_DEFAULTS[index] or 0
end

local function volumeGain(self: Sb16, index: number): number
	const level = rshift(mixerRegister(self, index), 3)
	return if level == 0 then 0 else 10 ^ ((level - 31) / 10)
end

-- Left and right gain of "dsp", "fm" or "cd" (the CD drive's analog cable goes
-- to the sound card).
function Sb16.gains(self: Sb16, source: string): (number, number)
	const volume = VOLUMES[source]
	local left = volumeGain(self, volume) * volumeGain(self, MASTER)
	local right = volumeGain(self, volume + 1) * volumeGain(self, MASTER + 1)
	if source == "cd" then
		const switches = mixerRegister(self, OUTPUT_SWITCHES)
		left = if band(switches, 0x04) ~= 0 then left else 0
		right = if band(switches, 0x02) ~= 0 then right else 0
	end
	return left * 2 ^ rshift(mixerRegister(self, OUTPUT_GAIN), 6),
		right * 2 ^ rshift(mixerRegister(self, OUTPUT_GAIN + 1), 6)
end

local function toneGain(self: Sb16, index: number): number
	const level = rshift(mixerRegister(self, index), 4)
	return 10 ^ ((if level < 8 then level - 7 else level - 8) / 10)
end

-- Sets what the mixer does to a block from `format.source` (see Format).
function Sb16.mix(self: Sb16, format: Format)
	format.left, format.right = self:gains(format.source)
	const bass = { toneGain(self, BASS), toneGain(self, BASS + 1) }
	const treble = { toneGain(self, TREBLE), toneGain(self, TREBLE + 1) }
	if bass[1] == 1 and bass[2] == 1 and treble[1] == 1 and treble[2] == 1 then
		format.tone = nil
		return
	end
	const tone = format.tone or { bass = bass, treble = treble, low = { 0, 0 }, mid = { 0, 0 } }
	tone.bass = bass
	tone.treble = treble
	format.tone = tone
end

-- Coefficient of a one-pole low-pass (trapezoidal, so nothing passes at rate / 2).
local function lowPassStep(hertz: number, rate: number): number
	const g = math.tan(math.pi * math.min(hertz / rate, 0.45))
	return g / (1 + g)
end

-- What a sink got, as the card would put it out: 16-bit stereo at the mixer's
-- volume and tone.
function Sb16.mixdown(samples: buffer, format: Format): buffer
	const wide = format.bits == 16
	const channels = format.channels
	const frames = buffer.len(samples) // (channels * (if wide then 2 else 1))
	const out = buffer.create(frames * 4)
	const tone = format.tone
	const lowStep = if tone then lowPassStep(BASS_HZ, format.rate) else 0
	const midStep = if tone then lowPassStep(TREBLE_HZ, format.rate) else 0
	local function sample(index: number, gain: number, side: number): number
		local value = if wide
			then buffer.readi16(samples, index * 2)
			else (buffer.readu8(samples, index) - 128) * 256
		value *= gain
		if tone then
			const lowRise = (value - tone.low[side]) * lowStep
			const low = tone.low[side] + lowRise
			tone.low[side] = low + lowRise
			const midRise = (value - tone.mid[side]) * midStep
			const mid = tone.mid[side] + midRise
			tone.mid[side] = mid + midRise
			value += low * (tone.bass[side] - 1) + (value - mid) * (tone.treble[side] - 1)
		end
		return math.clamp(math.round(value), -32768, 32767)
	end
	for frame = 0, frames - 1 do
		const first = frame * channels
		buffer.writei16(out, frame * 4, sample(first, format.left, 1))
		buffer.writei16(out, frame * 4 + 2, sample(first + channels - 1, format.right, 2))
	end
	return out
end

-- Takes 16-bit stereo sound that reaches the card's inputs. The machine calls
-- this for the CD drives.
function Sb16.capture(self: Sb16, samples: buffer, format: any)
	if not self.recording then
		return
	end
	const rate = format.rate
	local input = self.inputs[format.source]
	if not input then
		const delay = math.ceil(rate * INPUT_DELAY)
		input = {
			rate = rate,
			left = table.create(delay, 0),
			right = table.create(delay, 0),
			position = 0,
		}
		self.inputs[format.source] = input
	end
	const left, right = input.left, input.right
	for offset = 0, buffer.len(samples) - 4, 4 do
		table.insert(left, buffer.readi16(samples, offset))
		table.insert(right, buffer.readi16(samples, offset + 2))
	end
	input.position = math.max(input.position, #left - math.ceil(rate * INPUT_LIMIT))
	const done = math.floor(input.position)
	if done >= FM_FRAMES then
		input.left = table.move(left, done + 1, #left, 1, {})
		input.right = table.move(right, done + 1, #right, 1, {})
		input.position -= done
	end
end

-- Adds the next `frames` frames of an input to `out`, resampled to `rate`.
-- `gains` are left to left, right to left, left to right and right to right.
local function addInput(
	input: Input,
	out: { number },
	frames: number,
	rate: number,
	gains: { number }
)
	const left, right = input.left, input.right
	const step = input.rate / rate
	-- Averaging over the step keeps what the lower rate cannot carry mostly out.
	const taps = math.max(1, math.round(step))
	const ll, rl, lr, rr = gains[1] / taps, gains[2] / taps, gains[3] / taps, gains[4] / taps
	for frame = 0, frames - 1 do
		for tap = 0, taps - 1 do
			const position = input.position + (frame + tap / taps) * step
			const index = math.floor(position) + 1
			const part = position - index + 1
			const l0, r0 = left[index] or 0, right[index] or 0
			const l = l0 + ((left[index + 1] or l0) - l0) * part
			const r = r0 + ((right[index + 1] or r0) - r0) * part
			out[frame * 2 + 1] += l * ll + r * rl
			out[frame * 2 + 2] += l * lr + r * rr
		end
	end
end

-- The next `length` bytes of the recording as WAV samples. A mono recording is
-- the left channel.
local function record(self: Sb16, length: number): buffer
	const wide = self.sixteen
	const channels = self.format.channels
	const rate = self.format.rate
	const samples = buffer.create(length)
	const frames = math.ceil(length / self.frameBytes)
	const out = table.create(frames * 2, 0)
	if rate > 0 then
		const leftSwitches = mixerRegister(self, INPUT_SWITCHES)
		const rightSwitches = mixerRegister(self, INPUT_SWITCHES + 1)
		const function switched(switches: number, bit: number, gain: number): number
			return if band(switches, bit) ~= 0 then gain else 0
		end
		const leftGain = 2 ^ rshift(mixerRegister(self, INPUT_GAIN), 6)
		const rightGain = 2 ^ rshift(mixerRegister(self, INPUT_GAIN + 1), 6)
		for source, input in self.inputs do
			const left = volumeGain(self, VOLUMES[source])
			const right = volumeGain(self, VOLUMES[source] + 1)
			addInput(input, out, frames, rate, {
				switched(leftSwitches, INPUT_LEFT[source], left * leftGain),
				switched(leftSwitches, INPUT_RIGHT[source], right * leftGain),
				switched(rightSwitches, INPUT_LEFT[source], left * rightGain),
				switched(rightSwitches, INPUT_RIGHT[source], right * rightGain),
			})
			input.position += frames * input.rate / rate
			if input.position >= #input.left then
				self.inputs[source] = nil -- the source has stopped
			end
		end
		const voice = if self.microphone then self.microphone(frames, rate) else nil
		if voice then
			const volume = volumeGain(self, MICROPHONE)
			const left = switched(leftSwitches, INPUT_MICROPHONE, volume * leftGain)
			const right = switched(rightSwitches, INPUT_MICROPHONE, volume * rightGain)
			for frame = 0, math.min(frames, buffer.len(voice) // 2) - 1 do
				const value = buffer.readi16(voice, frame * 2)
				out[frame * 2 + 1] += value * left
				out[frame * 2 + 2] += value * right
			end
		end
	end
	for index = 0, length // (if wide then 2 else 1) - 1 do
		const value = out[if channels == 2 then index + 1 else index * 2 + 1]
		if wide then
			buffer.writei16(samples, index * 2, math.clamp(math.round(value), -32768, 32767))
		else
			buffer.writeu8(samples, index, math.clamp(math.round(value / 256) + 128, 0, 255))
		end
	end
	return samples
end

local function emit(self: Sb16, samples: buffer, format: Format)
	self:mix(format)
	self.sink(samples, format)
end

local function resetMixer(self: Sb16)
	self.mixerRegs = {}
	self.mixerAddress = 0
end

function Sb16.new(config: Config?): Sb16
	const cfg = (config or {}) :: Config
	local self = setmetatable({}, Sb16) :: any
	self.base = cfg.base or DEFAULT_BASE
	self.irq = cfg.irq or DEFAULT_IRQ
	self.dma = cfg.dma
	self.dmaChannel = cfg.dmaChannel or DEFAULT_DMA
	self.dma16Channel = cfg.dma16Channel or DEFAULT_DMA16
	self.sink = cfg.sink or function() end
	self.versionMajor = 4
	self.versionMinor = 5
	self.mixerRegs = {}
	self.mixerAddress = 0
	self.fm = cfg.fm
	self.microphone = cfg.microphone
	self.midi = cfg.midi
	self.midiDue = 0
	self.midiClock = 0
	self.mpuUart = false
	self.mpuQueue = {}
	self.irqStatusMpu = false
	self.audible = cfg.sink ~= nil
	self.fmFrames = 0
	self.tickCounts = 0
	self.fmCounts = 0
	self.format = { source = "dsp", rate = 0, channels = 1, bits = 8, left = 1, right = 1 }
	self.fmFormat = { source = "fm", rate = 0, channels = 2, bits = 16, left = 1, right = 1 }
	self.lastCommand = 0
	self.testRegister = 0
	-- Power-on ASP registers as a DSP 4.05 reports them; a DSP reset keeps them.
	self.aspRegs = { [0x05] = 0x01, [0x09] = 0xF8 }
	self.clock = 0
	self.dacFormat = {
		source = "dsp",
		rate = 1 / (DAC_COUNTS * COUNT_SECONDS),
		channels = 1,
		bits = 8,
		left = 1,
		right = 1,
	}
	self.dacBlock = buffer.create(DAC_BLOCK)
	self:resetDsp()
	return self
end

-- The bus reset line: unlike a DSP reset it also reaches the mixer.
function Sb16.reset(self: Sb16)
	resetMixer(self)
	self:resetDsp()
	self.mpuUart = false
	self.mpuQueue = {}
	self.irqStatusMpu = false
end

function Sb16.resetDsp(self: Sb16)
	clearQueue(self)
	self.resetHeld = false
	self.pendingCommand = nil
	self.pendingParams = {}
	self.pendingNeeded = 0
	self.speakerOn = false
	self.sampleRate = 0
	self.rateIsBytes = false
	self.blockSize = 0
	self.remaining = 0
	self.active = false
	self.autoinit = false
	self.paused = false
	self.irqPending = false
	self.irqStatus8 = false
	self.irqStatus16 = false
	self.sixteen = false
	self.signed = false
	self.frameBytes = 1
	self.due = 0
	self.recording = false
	self.inputs = {}
	self.silent = false
	self.adpcm = nil
	self.adpcmReference = false
	self.adpcmSample = 0x80
	self.adpcmStep = 0
	self.lastDac = 0x80
	self.dacFrames = 0
	self.dacCounts = 0
	self.dacTicks = 0
	self.adcTime = -math.huge
	self.lastAdc = 0x80
	self.identification = IDENTIFICATION_SEED
	self.identifications = 0
	self.midiUart = false
	self.midiInput = nil
	if self.dma then
		self.dma:request(self.dmaChannel, false)
		if self.dma16Channel then
			self.dma:request(self.dma16Channel, false)
		end
	end
	queueByte(self, 0xAA)
end

function Sb16.takeIrq(self: Sb16): boolean
	if not self.irqPending then
		return false
	end
	self.irqPending = false
	return true
end

-- The three interrupt sources share one line, which stays up until the driver has
-- acknowledged each of them. The 8259 only sees it rise: a block that ends while
-- the interrupt of the one before still waits makes no new one.
local function raiseLine(self: Sb16)
	if not (self.irqStatus8 or self.irqStatus16 or self.irqStatusMpu) then
		self.irqPending = true
	end
end

local function raiseIrq(self: Sb16, sixteen: boolean)
	raiseLine(self)
	if sixteen then
		self.irqStatus16 = true
	else
		self.irqStatus8 = true
	end
end

-- The channel the current transfer uses: a 16-bit transfer goes through the
-- 16-bit channel when one is selected (mixer 81h), else through the 8-bit one.
local function transferChannel(self: Sb16): number
	if self.sixteen and self.dma16Channel then
		return self.dma16Channel
	end
	return self.dmaChannel
end

local function sendMidi(self: Sb16, value: number)
	const midi = self.midi
	if midi and midi.writeByte then
		midi:writeByte(value)
	end
end

local function queueMpu(self: Sb16, value: number)
	table.insert(self.mpuQueue, value)
	raiseLine(self)
	self.irqStatusMpu = true
end

-- The MPU-401 has only its reset and UART mode, like the one on the card.
local function mpuCommand(self: Sb16, command: number)
	const acknowledged = not self.mpuUart -- in UART mode not even the reset is
	if command == 0xFF then
		self.mpuUart = false
		self.mpuQueue = {}
	elseif command == 0x3F then
		self.mpuUart = true
	end
	if acknowledged then
		queueMpu(self, MPU_ACK)
	end
end

local function mpuRead(self: Sb16): number
	const value = table.remove(self.mpuQueue, 1) or 0xFF
	self.irqStatusMpu = #self.mpuQueue > 0
	return value
end

-- Takes what the host's MIDI device has played, at the speed of the cable.
local function receiveMidi(self: Sb16)
	const midi, input = self.midi, self.midiInput
	if not midi or not midi.readByte or not (self.mpuUart or input) then
		return
	end
	self.midiDue += MIDI_BYTES
	while self.midiDue >= 1 do
		self.midiDue -= 1
		const value = midi:readByte()
		if not value then
			self.midiDue = 0
			return
		end
		if self.mpuUart then
			queueMpu(self, value)
		end
		if input then
			-- Bit 1: with the time in milliseconds before it; bit 0: with an
			-- interrupt.
			if band(input, 2) ~= 0 then
				const time = (self.clock - self.midiClock) * COUNT_SECONDS * 1000 // 1
				queueByte(self, time)
				queueByte(self, rshift(time, 8))
				queueByte(self, rshift(time, 16))
			end
			queueByte(self, value)
			if band(input, 1) ~= 0 then
				raiseIrq(self, false)
			end
		end
	end
end

local function dspWrite(self: Sb16, value: number)
	value = band(value, 0xFF)
	if self.midiUart then
		sendMidi(self, value)
		return
	end
	if self.pendingNeeded > 0 then
		self.pendingParams[#self.pendingParams + 1] = value
		self.pendingNeeded -= 1
		if self.pendingNeeded == 0 then
			const command = self.pendingCommand
			const params = self.pendingParams
			self.pendingCommand = nil
			self.pendingParams = {}
			if command ~= nil then
				self:executeCommand(command, params)
			end
		end
		return
	end
	self.lastCommand = value
	const needed = paramCount(value)
	if needed == 0 then
		self:executeCommand(value, {})
	else
		self.pendingCommand = value
		self.pendingParams = {}
		self.pendingNeeded = needed
	end
end

local function flushDac(self: Sb16)
	if self.dacFrames > 0 then
		const samples = buffer.create(self.dacFrames)
		buffer.copy(samples, 0, self.dacBlock, 0, self.dacFrames)
		self.dacFrames = 0
		emit(self, samples, self.dacFormat)
	end
end

-- Plays the DAC's level up to `counts` into this tick.
local function advanceDac(self: Sb16, counts: number)
	local frames = (counts - self.dacCounts) // DAC_COUNTS
	self.dacCounts += frames * DAC_COUNTS
	while frames > 0 do
		const run = math.min(frames, DAC_BLOCK - self.dacFrames)
		buffer.fill(self.dacBlock, self.dacFrames, self.lastDac, run)
		self.dacFrames += run
		frames -= run
		if self.dacFrames == DAC_BLOCK then
			flushDac(self)
		end
	end
end

local function writeDac(self: Sb16, value: number)
	if self.audible then
		if self.dacTicks > 0 then
			advanceDac(self, self.tickCounts)
		else
			self.dacCounts = self.tickCounts
		end
		self.dacTicks = DAC_TICKS
	end
	self.lastDac = value
end

-- One sample, recorded over the time since the last read.
local function readAdc(self: Sb16): number
	if self.active then
		return self.lastAdc
	end
	const now = self.clock + self.tickCounts
	local elapsed = now - self.adcTime
	if elapsed <= 0 then
		return self.lastAdc
	end
	self.adcTime = now
	if not self.recording or elapsed > ADC_LIMIT then
		self.recording = true
		self.inputs = {}
		elapsed = 1
	end
	self.sixteen = false
	self.frameBytes = 1
	self.format.channels = 1
	self.format.rate = 1 / (elapsed * COUNT_SECONDS)
	self.lastAdc = buffer.readu8(record(self, 1), 0)
	return self.lastAdc
end

local function identify(self: Sb16, value: number)
	const row = self.identifications % 4 + 1
	const negative = IDENTIFICATION_NEGATIVE[row]
	local sum = self.identification + IDENTIFICATION_CONSTANT[row]
	sum += band(value, bit32.bnot(negative)) - band(value, negative)
	self.identification = band(sum, 0xFF)
	self.identifications += 1
	const dma = self.dma
	if dma then
		const answer = buffer.create(1)
		buffer.writeu8(answer, 0, self.identification)
		dma:request(self.dmaChannel, true)
		dma:write(self.dmaChannel, answer)
		dma:request(self.dmaChannel, false)
	end
end

-- Mode byte (DSP 4 commands): bit 4 signed samples, bit 5 stereo. Without one
-- the mixer's 0Eh bit 1 selects stereo, as on the Sound Blaster Pro.
local function startTransfer(
	self: Sb16,
	blockSize: number,
	autoinit: boolean,
	sixteen: boolean?,
	mode: number?,
	recording: boolean?,
	adpcm: number?
)
	const stereo = if mode
		then band(mode, 0x20) ~= 0
		else band(self.mixerRegs[0x0E] or 0, 0x02) ~= 0
	const channels = if stereo then 2 else 1
	self.sixteen = sixteen == true
	self.signed = mode ~= nil and band(mode, 0x10) ~= 0
	self.frameBytes = channels * (if self.sixteen then 2 else 1)
	self.blockSize = blockSize
	self.autoinit = autoinit
	self.remaining = blockSize
	self.active = true
	self.paused = false
	self.recording = recording == true
	self.silent = false
	self.adpcm = adpcm
	self.due = 0
	flushDac(self)
	self.dacTicks = 0
	const format = self.format
	format.rate = if self.rateIsBytes then self.sampleRate / channels else self.sampleRate
	format.channels = channels
	format.bits = if self.sixteen then 16 else 8
	if self.dma then
		self.dma:request(transferChannel(self), true)
	end
	if self.sampleRate <= 0 then
		self:pump() -- no sample clock to wait for
	end
end

-- ADPCM is always mono, and its length counts bytes.
local function startAdpcm(self: Sb16, command: number, params: { number })
	const kind = ADPCM[command]
	const length = if kind.autoinit
		then math.max(1, self.blockSize)
		else word(params[1], params[2]) + 1
	self.adpcmReference = kind.reference
	startTransfer(self, length, kind.autoinit, false, 0, false, command)
end

function Sb16.executeCommand(self: Sb16, command: number, params: { number })
	if command == 0xE1 then
		queueByte(self, self.versionMajor)
		queueByte(self, self.versionMinor)
	elseif command == 0x10 then
		writeDac(self, params[1])
	elseif ADPCM[command] then
		startAdpcm(self, command, params)
	elseif command == 0x0E then
		self.aspRegs[params[1]] = params[2]
	elseif command == 0x0F then
		-- The Windows 98 SB16 driver probes the ASP with this and waits for
		-- the answer.
		queueByte(self, self.aspRegs[params[1]] or 0)
	elseif command == 0xF9 then
		queueByte(self, DSP_RAM[params[1]] or 0)
	elseif command == 0xE3 then
		for index = 1, #COPYRIGHT do
			queueByte(self, string.byte(COPYRIGHT, index))
		end
		queueByte(self, 0)
	elseif command == 0x14 then
		startTransfer(self, word(params[1], params[2]) + 1, false)
	elseif command == 0x1C then
		-- Auto-init takes no parameters; 48h set the block size.
		startTransfer(self, math.max(1, self.blockSize), true)
	elseif command == 0x90 or command == 0x91 then
		-- The high-speed forms of 1Ch and 14h, sized by 48h.
		startTransfer(self, math.max(1, self.blockSize), command == 0x90)
	elseif command == 0x24 then
		startTransfer(self, word(params[1], params[2]) + 1, false, false, nil, true)
	elseif command == 0x2C or command == 0x98 or command == 0x99 then
		startTransfer(self, math.max(1, self.blockSize), command ~= 0x99, false, nil, true)
	elseif command == 0x20 then
		queueByte(self, readAdc(self))
	elseif command >= 0x30 and command <= 0x37 then
		-- 30h-33h only receive, and the same command again ends it.
		self.midiUart = command >= 0x34
		self.midiInput = if self.midiInput == command then nil else command
		self.midiClock = self.clock
	elseif command == 0x38 then
		sendMidi(self, params[1])
	elseif command == 0x45 or command == 0x47 then
		self.autoinit = true -- goes on after all
	elseif command == 0x80 then
		startTransfer(self, word(params[1], params[2]) + 1, false)
		self.silent = true
	elseif command >= 0xB0 and command <= 0xCF then
		-- DSP 4 DMA: Bxh 16-bit, Cxh 8-bit; bit 3 records, bit 2 is auto-init.
		-- The length counts samples.
		const sixteen = command < 0xC0
		const length = (word(params[2], params[3]) + 1) * (if sixteen then 2 else 1)
		const autoinit = band(command, 0x04) ~= 0
		startTransfer(self, length, autoinit, sixteen, params[1], band(command, 0x08) ~= 0)
	elseif command == 0xD8 then
		queueByte(self, if self.speakerOn then 0xFF else 0x00)
	elseif command == 0xE0 then
		queueByte(self, bit32.bnot(params[1]))
	elseif command == 0xE2 then
		identify(self, params[1])
	elseif command == 0xE4 then
		self.testRegister = params[1]
	elseif command == 0xE8 then
		queueByte(self, self.testRegister)
	elseif command == 0xF2 then
		raiseIrq(self, false) -- drivers find the card's IRQ with this
	elseif command == 0xF3 then
		raiseIrq(self, true)
	elseif command == 0x40 then
		self.sampleRate = math.floor(1000000 / (256 - params[1]) + 0.5)
		self.rateIsBytes = true
	elseif command == 0x41 or command == 0x42 then
		self.sampleRate = word(params[2], params[1])
		self.rateIsBytes = false
	elseif command == 0x48 then
		self.blockSize = word(params[1], params[2]) + 1
	elseif command == 0xD0 or command == 0xD5 then
		self.paused = true
	elseif command == 0xD1 then
		self.speakerOn = true
	elseif command == 0xD3 then
		self.speakerOn = false
	elseif command == 0xD4 or command == 0xD6 then
		self.paused = false
	elseif command == 0xDA or command == 0xD9 then
		self.autoinit = false -- the block in progress still completes
	end
end

-- Between the DSP's signedness and WAV's (8-bit unsigned, 16-bit signed), in place.
local function toWav(self: Sb16, samples: buffer)
	if self.sixteen == self.signed then
		return
	end
	const step = if self.sixteen then 2 else 1
	for index = step - 1, buffer.len(samples) - 1, step do
		buffer.writeu8(samples, index, bit32.bxor(buffer.readu8(samples, index), 0x80))
	end
end

-- What the ADPCM bytes in `codes` stand for, as unsigned 8-bit samples.
local function decodeAdpcm(self: Sb16, codes: buffer, codec: Adpcm): buffer
	local first = 0
	if self.adpcmReference then
		self.adpcmReference = false
		self.adpcmSample = buffer.readu8(codes, 0)
		self.adpcmStep = 0
		first = 1
	end
	const shifts, sign, units = codec.shifts, codec.sign, codec.units
	const samples = buffer.create((buffer.len(codes) - first) * #shifts)
	local level, step = self.adpcmSample, self.adpcmStep
	local cursor = 0
	for index = first, buffer.len(codes) - 1 do
		const byte = buffer.readu8(codes, index)
		for _, shift in shifts do
			-- The third code of a 2.6-bit byte has two bits, its low one is 0.
			const code = if shift < 0 then lshift(byte, 1) else rshift(byte, shift)
			const magnitude = band(code, sign - 1)
			const change = if step == 0 then magnitude else (2 * magnitude + 1) * units[step]
			level =
				math.clamp(if band(code, sign) ~= 0 then level - change else level + change, 0, 255)
			if magnitude >= codec.up then
				step = math.min(step + 1, #units)
			elseif magnitude == 0 then
				step = math.max(step - 1, 0)
			end
			buffer.writeu8(samples, cursor, level)
			cursor += 1
		end
	end
	self.adpcmSample, self.adpcmStep = level, step
	return samples
end

-- Moves up to `limit` bytes (default: the rest of the block) between the DMA
-- channel and the host. Returns the bytes moved; at the end of a block it
-- raises the interrupt.
function Sb16.pump(self: Sb16, limit: number?): number
	if not self.active or self.paused or self.remaining <= 0 then
		return 0
	end
	const dma = self.dma
	const channel = transferChannel(self)
	const wanted = math.min(self.remaining, limit or self.remaining)
	local count = wanted
	if not self.silent then
		if not dma then
			return 0
		end
		-- When nothing moves, DREQ stays up until the driver unmasks the channel.
		if self.recording then
			if dma:isMasked(channel) then
				return 0
			end
			const samples = record(self, wanted)
			toWav(self, samples) -- its own inverse
			count = dma:write(channel, samples)
			if count == 0 then
				return 0
			end
		else
			local samples = dma:read(channel, wanted)
			if not samples then
				return 0
			end
			count = buffer.len(samples)
			if self.adpcm then
				samples = decodeAdpcm(self, samples, ADPCM[self.adpcm].codec)
			end
			-- A DSP 4 does not mute its output on D3h; D1h/D3h only change what
			-- D8h reports. The Windows 98 driver never sends D1h.
			toWav(self, samples)
			emit(self, samples, self.format)
		end
	end
	self.remaining -= count
	if self.remaining <= 0 then
		raiseIrq(self, self.sixteen)
		if self.autoinit then
			self.remaining = self.blockSize
		else
			self.active = false
			if dma then
				dma:request(channel, false)
			end
		end
	end
	return count
end

-- Renders the FM frames that are due, so a register write takes effect at its
-- own time and not at the start of the next block.
local function flushFm(self: Sb16)
	const frames = math.floor(self.fmFrames)
	if frames > 0 then
		self.fmFrames -= frames
		if not self.audible and not self.recording then
			return
		end
		self.fmFormat.rate = self.fm.SAMPLE_RATE
		const samples = self.fm:render(frames)
		self:capture(samples, self.fmFormat)
		emit(self, samples, self.fmFormat)
	end
end

function Sb16.tick(self: Sb16): number
	self.clock += TICK_COUNTS
	receiveMidi(self)
	if self.dacTicks > 0 then
		advanceDac(self, TICK_COUNTS)
		self.dacCounts -= TICK_COUNTS
		self.dacTicks -= 1
		if self.dacTicks == 0 then
			flushDac(self)
		end
	end
	const fm = self.fm
	if fm then
		fm:advance((TICK_COUNTS - self.fmCounts) * COUNT_SECONDS)
		self.fmCounts = 0
		if fm:isActive() then
			self.fmFrames += TICK_SECONDS * fm.SAMPLE_RATE
			if self.fmFrames >= FM_FRAMES then
				flushFm(self)
			end
		else
			flushFm(self)
		end
	end
	if not self.active or self.paused then
		return 0
	end
	const rate = self.format.rate
	if rate <= 0 then
		return self:pump()
	end
	local bytesPerSecond = rate * self.frameBytes
	if self.adpcm then
		bytesPerSecond /= #ADPCM[self.adpcm].codec.shifts
	end
	-- A masked channel stalls the transfer; the clock does not save up for it.
	self.due = math.min(self.due + TICK_SECONDS * bytesPerSecond, bytesPerSecond / 50 + 4)
	const ready = math.floor(self.due / self.frameBytes) * self.frameBytes
	if ready < math.min(self.remaining, bytesPerSecond * SLICE_SECONDS) then
		return 0
	end
	const moved = self:pump(ready)
	self.due -= moved
	return moved
end

-- Registers 80h/81h select the IRQ and the 8- and 16-bit DMA channels in the
-- CT1745's one-bit-per-line form (IRQ5, DMA 1 and 5 after power-on); 82h
-- reports which kind of interrupt is pending.
const IRQ_BITS: { [number]: number } = { [2] = 0x01, [5] = 0x02, [7] = 0x04, [10] = 0x08 }
const IRQ_LINES: { [number]: number } = { [0x01] = 2, [0x02] = 5, [0x04] = 7, [0x08] = 10 }

local function mixerRead(self: Sb16): number
	if self.mixerAddress == 0x80 then
		return IRQ_BITS[self.irq] or 0
	elseif self.mixerAddress == 0x81 then
		const high = if self.dma16Channel then lshift(1, self.dma16Channel) else 0
		return bor(lshift(1, self.dmaChannel), high)
	elseif self.mixerAddress == 0x82 then
		-- Bit 5 marks a CT1745 (SB16) mixer.
		return bor(
			0x20,
			if self.irqStatus8 then 0x01 else 0,
			if self.irqStatus16 then 0x02 else 0,
			if self.irqStatusMpu then 0x04 else 0
		)
	end
	const volume = PRO_VOLUMES[self.mixerAddress]
	if volume then
		const right = mixerRegister(self, volume + 1)
		return bor(band(mixerRegister(self, volume), 0xF0), rshift(right, 4))
	end
	return mixerRegister(self, self.mixerAddress)
end

-- A 4-bit Pro level is the upper of the two 5-bit levels it stands for.
local function proVolume(nibble: number): number
	return if nibble == 0 then 0 else bor(lshift(nibble, 4), 0x08)
end

local function mixerWrite(self: Sb16, value: number)
	const volume = PRO_VOLUMES[self.mixerAddress]
	if self.mixerAddress == 0 then
		resetMixer(self)
	elseif self.mixerAddress == 0x80 then
		for bits, line in IRQ_LINES do
			if band(value, bits) ~= 0 then
				self.irq = line
				break
			end
		end
	elseif self.mixerAddress == 0x81 then
		for _, channel in { 0, 1, 3 } do
			if band(value, lshift(1, channel)) ~= 0 then
				self.dmaChannel = channel
				break
			end
		end
		self.dma16Channel = nil
		for _, channel in { 5, 6, 7 } do
			if band(value, lshift(1, channel)) ~= 0 then
				self.dma16Channel = channel
				break
			end
		end
	elseif volume then
		self.mixerRegs[volume] = proVolume(rshift(value, 4))
		self.mixerRegs[volume + 1] = proVolume(band(value, 0x0F))
	else
		self.mixerRegs[self.mixerAddress] = value
	end
end

-- The OPL3 answers at 388h-38Bh and base+0 to base+3; base+8 and base+9 are its
-- first register bank.
local function fmOffset(self: Sb16, port: number): number?
	if port >= 0x388 and port <= 0x38B then
		return port - 0x388
	elseif port >= self.base and port <= self.base + 3 then
		return port - self.base
	elseif port == self.base + 8 or port == self.base + 9 then
		return port - self.base - 8
	end
	return nil
end

-- Brings the FM timers up to now: AdLib detection starts an 80 us timer and
-- looks for its flag well within one tick.
local function syncFm(self: Sb16)
	self.fm:advance((self.tickCounts - self.fmCounts) * COUNT_SECONDS)
	self.fmCounts = self.tickCounts
end

function Sb16.in8(self: Sb16, port: number): number
	const offset = fmOffset(self, port)
	if offset then
		if not self.fm then
			return 0xFF
		end
		syncFm(self)
		return self.fm:in8(offset)
	end
	if port == MPU_BASE then
		return mpuRead(self)
	elseif port == MPU_BASE + 1 then
		-- Bit 7 clear: a byte waits. Bit 6 clear: ready for one.
		return if #self.mpuQueue > 0 then 0x3F else 0xBF
	elseif port == self.base + 4 then
		return self.mixerAddress
	elseif port == self.base + 5 then
		return mixerRead(self)
	elseif port == self.base + 6 then
		return 0xFF
	elseif port == self.base + 0x0C then
		return 0x7F -- DSP write status: bit 7 clear, ready for a command/data byte
	elseif port == self.base + 0x0A then
		return dspRead(self)
	elseif port == self.base + 0x0E then
		self.irqStatus8 = false -- reading 22Eh acknowledges an 8-bit interrupt
		return if hasData(self) then 0x80 else 0x00
	elseif port == self.base + 0x0F then
		self.irqStatus16 = false -- reading 22Fh acknowledges a 16-bit interrupt
		return 0xFF
	end
	return 0xFF
end

function Sb16.out8(self: Sb16, port: number, value: number)
	value = band(value, 0xFF)
	const offset = fmOffset(self, port)
	if offset then
		if self.fm then
			syncFm(self)
			flushFm(self)
			self.fm:out8(offset, value)
		end
	elseif port == self.base + 4 then
		self.mixerAddress = value
	elseif port == self.base + 5 then
		if self.fm then
			flushFm(self) -- due at the old volume
		end
		mixerWrite(self, value)
	elseif port == self.base + 6 then
		if band(value, 1) ~= 0 then
			self.resetHeld = true
			clearQueue(self)
			self.pendingCommand = nil
			self.pendingParams = {}
			self.pendingNeeded = 0
			self.active = false
			self.midiUart = false
			self.midiInput = nil
			if self.dma then
				self.dma:request(transferChannel(self), false)
			end
		elseif self.resetHeld then
			self:resetDsp()
		end
	elseif port == self.base + 0x0C then
		dspWrite(self, value)
	elseif port == MPU_BASE then
		if self.mpuUart then
			sendMidi(self, value)
		end
	elseif port == MPU_BASE + 1 then
		mpuCommand(self, value)
	end
end

return Sb16
