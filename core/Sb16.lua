--!strict
-- Sb16.lua -- practical ISA Sound Blaster 16 subset.
--
-- DSP reset/commands, mixer registers, FM register latches and 8- and 16-bit
-- DMA playback are modelled. FM synthesis and audio mixing are host concerns;
-- the injected sink receives each block as unsigned 8-bit samples. Playback is
-- pumped synchronously or by the machine's periodic tick.

const band, bor, lshift = bit32.band, bit32.bor, bit32.lshift

const DEFAULT_BASE = 0x220
const DEFAULT_IRQ = 5
const DEFAULT_DMA = 1
const DEFAULT_DMA16 = 5
const COPYRIGHT = "COPYRIGHT (C) CREATIVE TECHNOLOGY LTD, 1992."
-- Bytes of a DSP 4.05's internal RAM that drivers read with F9h (the rest
-- read 0), as DOSBox-X answers them.
const DSP_RAM: { [number]: number } = { [0x0E] = 0xFF, [0x0F] = 0x07, [0x37] = 0x38 }

const PARAM_COUNTS: { [number]: number } = {
	[0x05] = 2, -- ASP codec parameter
	[0x0E] = 2, -- ASP register write
	[0x0F] = 1, -- ASP register read
	[0xF9] = 1, -- DSP internal RAM read
	[0x10] = 1, -- direct DAC
	[0x14] = 2, -- single-cycle 8-bit DMA
	[0x80] = 2, -- silence
	[0xE0] = 1, -- identification: answers the complement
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

-- The machine calls tick() once per this many PIT input clocks.
const TICK_SECONDS = 1024 / 1193182

export type Config = {
	base: number?,
	irq: number?,
	dma: any?,
	dmaChannel: number?,
	dma16Channel: number?,
	sink: ((samples: buffer) -> ())?,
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
		sink: (samples: buffer) -> (),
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
		fmAddress: number,
		fmRegs: { [number]: number },
		speakerOn: boolean,
		timeConstant: number,
		sampleRate: number,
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
		elapsed: number, -- seconds since the current block started
		testRegister: number,
		aspRegs: { [number]: number }, -- the DSP's ASP register file (0Eh/0Fh)
		lastCommand: number,
		lastDac: number,
		in8: (self: Sb16, port: number) -> number,
		out8: (self: Sb16, port: number, value: number) -> (),
		resetDsp: (self: Sb16) -> (),
		executeCommand: (self: Sb16, command: number, params: { number }) -> (),
		takeIrq: (self: Sb16) -> boolean,
		pump: (self: Sb16) -> number,
		tick: (self: Sb16) -> number,
	},
	Sb16
))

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
	self.fmRegs = {}
	self.fmAddress = 0
	self.lastCommand = 0
	self.testRegister = 0
	-- Power-on ASP registers as a DSP 4.05 reports them; a DSP reset keeps them.
	self.aspRegs = { [0x05] = 0x01, [0x09] = 0xF8 }
	self.lastDac = 0
	self:resetDsp()
	return self
end

function Sb16.resetDsp(self: Sb16)
	clearQueue(self)
	self.resetHeld = false
	self.pendingCommand = nil
	self.pendingParams = {}
	self.pendingNeeded = 0
	self.speakerOn = false
	self.timeConstant = 0
	self.sampleRate = 0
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
	self.elapsed = 0
	self.lastDac = 0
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

local function raiseIrq(self: Sb16, sixteen: boolean)
	self.irqPending = true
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

local function dspWrite(self: Sb16, value: number)
	value = band(value, 0xFF)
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

local function startPlayback(
	self: Sb16,
	blockSize: number,
	autoinit: boolean,
	sixteen: boolean?,
	mode: number?
)
	-- Mode byte (DSP 4 commands): bit 4 signed samples, bit 5 stereo.
	const stereo = mode ~= nil and band(mode, 0x20) ~= 0
	self.sixteen = sixteen == true
	self.signed = mode ~= nil and band(mode, 0x10) ~= 0
	self.frameBytes = (if self.sixteen then 2 else 1) * (if stereo then 2 else 1)
	self.blockSize = blockSize
	self.autoinit = autoinit
	self.remaining = blockSize
	self.active = true
	self.paused = false
	self.irqPending = false
	self.elapsed = 0
	if self.dma then
		self.dma:request(transferChannel(self), true)
	end
	self:pump()
end

function Sb16.executeCommand(self: Sb16, command: number, params: { number })
	if command == 0xE1 then
		queueByte(self, self.versionMajor)
		queueByte(self, self.versionMinor)
	elseif command == 0x10 then
		self.lastDac = params[1] or 0
		const sample = buffer.create(1)
		buffer.writeu8(sample, 0, self.lastDac)
		self.sink(sample)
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
		startPlayback(self, bor(params[1], lshift(params[2], 8)) + 1, false)
	elseif command == 0x1C then
		-- Auto-init takes no parameters; 48h set the block size.
		startPlayback(self, math.max(1, self.blockSize), true)
	elseif command >= 0xC0 and command <= 0xCF then
		-- DSP 4 8-bit DMA: bit 3 of the command records, bit 2 is auto-init.
		-- Recording is not modelled.
		if band(command, 0x08) == 0 then
			const length = bor(params[2], lshift(params[3], 8)) + 1
			startPlayback(self, length, band(command, 0x04) ~= 0, false, params[1])
		end
	elseif command >= 0xB0 and command <= 0xBF then
		-- DSP 4 16-bit DMA: the length counts 16-bit samples.
		if band(command, 0x08) == 0 then
			const length = bor(params[2], lshift(params[3], 8)) + 1
			startPlayback(self, length * 2, band(command, 0x04) ~= 0, true, params[1])
		end
	elseif command == 0xD8 then
		queueByte(self, if self.speakerOn then 0xFF else 0x00)
	elseif command == 0xE0 then
		queueByte(self, bit32.bnot(params[1]))
	elseif command == 0xE4 then
		self.testRegister = params[1]
	elseif command == 0xE8 then
		queueByte(self, self.testRegister)
	elseif command == 0xF2 then
		raiseIrq(self, false) -- drivers find the card's IRQ with this
	elseif command == 0xF3 then
		raiseIrq(self, true)
	elseif command == 0x40 then
		self.timeConstant = params[1] or 0
		if self.timeConstant < 256 then
			self.sampleRate = math.floor(1000000 / (256 - self.timeConstant) + 0.5)
		else
			self.sampleRate = 0
		end
	elseif command == 0x41 then
		self.sampleRate = bor(lshift(params[1] or 0, 8), params[2] or 0)
	elseif command == 0x48 then
		self.blockSize = bor(params[1] or 0, lshift(params[2] or 0, 8)) + 1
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

-- The sink takes unsigned 8-bit samples: 16-bit samples keep their high
-- byte, and signed samples are re-biased.
local function toUnsigned8(self: Sb16, samples: buffer): buffer
	if not self.sixteen and not self.signed then
		return samples
	end
	const step = if self.sixteen then 2 else 1
	const out = buffer.create(buffer.len(samples) // step)
	const bias = if self.signed then 0x80 else 0
	for index = 0, buffer.len(out) - 1 do
		const byte = buffer.readu8(samples, index * step + step - 1)
		buffer.writeu8(out, index, bit32.bxor(byte, bias))
	end
	return out
end

function Sb16.pump(self: Sb16): number
	if not self.active or self.paused or not self.dma then
		return 0
	end
	if self.remaining <= 0 then
		return 0
	end
	const channel = transferChannel(self)
	const samples = self.dma:read(channel, self.remaining)
	if not samples or buffer.len(samples) == 0 then
		return 0 -- DREQ stays up until the driver unmasks the channel
	end
	const count = buffer.len(samples)
	-- A DSP 4 does not mute its output on D3h; D1h/D3h only change what D8h
	-- reports. The Windows 98 driver never sends D1h.
	self.sink(toUnsigned8(self, samples))
	self.remaining -= count
	if self.remaining <= 0 then
		raiseIrq(self, self.sixteen)
		if self.autoinit then
			self.remaining = self.blockSize
			self.dma:request(channel, true)
		else
			self.active = false
			self.dma:request(channel, false)
		end
	end
	return count
end

function Sb16.tick(self: Sb16): number
	if not self.active or self.paused then
		return 0
	end
	-- One block per block duration, not one per tick.
	self.elapsed += TICK_SECONDS
	if
		self.sampleRate > 0
		and self.elapsed < self.remaining / (self.sampleRate * self.frameBytes)
	then
		return 0
	end
	self.elapsed = 0
	return self:pump()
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
		return bor(0x20, if self.irqStatus8 then 0x01 else 0, if self.irqStatus16 then 0x02 else 0)
	end
	return self.mixerRegs[self.mixerAddress] or 0
end

local function mixerWrite(self: Sb16, value: number)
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
	else
		self.mixerRegs[self.mixerAddress] = value
	end
end

function Sb16.in8(self: Sb16, port: number): number
	if port == self.base + 4 then
		return self.mixerAddress
	elseif port == self.base + 5 then
		return mixerRead(self)
	elseif port == self.base + 6 then
		return 0xFF
	elseif port == self.base + 0x0C then
		return 0x7F -- DSP write status: bit 7 clear, ready for a command/data byte
	elseif port == self.base + 8 or port == 0x388 then
		return 0 -- FM timer status: no expired timers
	elseif port == self.base + 9 or port == 0x389 then
		return self.fmRegs[self.fmAddress] or 0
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
	if port == self.base + 4 then
		self.mixerAddress = value
	elseif port == self.base + 5 then
		mixerWrite(self, value)
	elseif port == self.base + 6 then
		if band(value, 1) ~= 0 then
			self.resetHeld = true
			clearQueue(self)
			self.pendingCommand = nil
			self.pendingParams = {}
			self.pendingNeeded = 0
			self.active = false
			if self.dma then
				self.dma:request(transferChannel(self), false)
			end
		elseif self.resetHeld then
			self:resetDsp()
		end
	elseif port == self.base + 8 or port == 0x388 then
		self.fmAddress = value
	elseif port == self.base + 9 or port == 0x389 then
		self.fmRegs[self.fmAddress] = value
	elseif port == self.base + 0x0C then
		dspWrite(self, value)
	end
end

return Sb16
