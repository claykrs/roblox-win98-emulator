--!strict
-- Uart.lua -- 16550A COM1 at 0x3F8-0x3FF, IRQ4.
--
-- The core only models the registers a DOS/Windows serial driver touches. Byte
-- I/O goes through an injected host backend so the module stays environment
-- pure: the Roblox client can wire a terminal, Lune tests use a loopback.

const band, bor, lshift = bit32.band, bit32.bor, bit32.lshift

const Uart = {}
Uart.__index = Uart

Uart.BASE = 0x3F8
Uart.RX_CAPACITY = 16

export type Backend = {
	writeByte: ((backend: any, value: number) -> ())?,
	readByte: ((backend: any) -> number?)?,
}

export type Uart = {
	backend: Backend?,
	rx: { number },
	overrun: boolean,
	threPending: boolean,
	ier: number,
	lcr: number,
	mcr: number,
	modemDelta: number,
	fcr: number,
	divisorLow: number,
	divisorHigh: number,
	scratch: number,
	irqLine: boolean,
	new: (backend: Backend?) -> Uart,
	reset: (self: Uart) -> (),
	poll: (self: Uart) -> (),
	pushByte: (self: Uart, value: number) -> (),
	rxAvailable: (self: Uart) -> boolean,
	readByte: (self: Uart) -> number?,
	writeByte: (self: Uart, value: number) -> (),
	writeText: (self: Uart, text: string) -> (),
	irqPending: (self: Uart) -> boolean,
	takeIrq: (self: Uart) -> boolean,
	interruptId: (self: Uart) -> number,
	lineStatus: (self: Uart) -> number,
	modemStatus: (self: Uart) -> number,
	in8: (self: Uart, port: number) -> number,
	out8: (self: Uart, port: number, value: number) -> (),
}

function Uart.new(backend: Backend?): Uart
	const self = setmetatable({}, Uart) :: any
	self.backend = backend
	self:reset()
	return self
end

function Uart.reset(self: Uart)
	self.rx = {}
	self.overrun = false
	self.threPending = true -- THR starts empty
	self.ier = 0
	self.lcr = 0x03 -- 8N1
	self.mcr = 0
	self.modemDelta = 0
	self.fcr = 0
	self.divisorLow = 12 -- 9600 with a 1.8432 MHz clock
	self.divisorHigh = 0
	self.scratch = 0
	self.irqLine = false
end

-- Pull one byte from the host backend. Called from the IRQ pump and on a
-- register read so polled and interrupt-driven guests both see input.
function Uart.poll(self: Uart)
	-- Internal loopback disconnects the external receiver.
	if band(self.mcr, 0x10) ~= 0 or #self.rx >= Uart.RX_CAPACITY then
		return
	end
	const backend = self.backend
	if not backend or not backend.readByte then
		return
	end
	const value = backend.readByte(backend)
	if value ~= nil then
		self.rx[#self.rx + 1] = band(value, 0xFF)
	end
end

function Uart.pushByte(self: Uart, value: number)
	self:poll()
	if #self.rx >= Uart.RX_CAPACITY then
		self.overrun = true
		return
	end
	self.rx[#self.rx + 1] = band(value, 0xFF)
end

function Uart.rxAvailable(self: Uart): boolean
	self:poll()
	return #self.rx > 0
end

function Uart.readByte(self: Uart): number?
	self:poll()
	if #self.rx == 0 then
		return nil
	end
	return table.remove(self.rx, 1)
end

-- A real 8250 in loopback returns TX to RX without touching the line. The
-- backend is only called for normal (non-loopback) transmission.
function Uart.writeByte(self: Uart, value: number)
	const byte = band(value, 0xFF)
	if band(self.mcr, 0x10) ~= 0 then
		self:pushByte(byte)
	else
		const backend = self.backend
		if backend and backend.writeByte then
			backend.writeByte(backend, byte)
		end
	end
	self.threPending = true
end

function Uart.writeText(self: Uart, text: string)
	for index = 1, #text do
		self:writeByte(string.byte(text, index) :: number)
	end
end

-- OUT2 (MCR bit 3) gates the card's IRQ line on a real PC.
function Uart.irqPending(self: Uart): boolean
	if band(self.mcr, 0x08) == 0 then
		return false
	end
	if band(self.ier, 0x04) ~= 0 and self.overrun then
		return true
	end
	if band(self.ier, 0x01) ~= 0 then
		self:poll()
		if #self.rx > 0 then
			return true
		end
	end
	if band(self.ier, 0x02) ~= 0 and self.threPending then
		return true
	end
	return band(self.ier, 0x08) ~= 0 and self.modemDelta ~= 0
end

-- IRQ4 is edge triggered: report each rise of the interrupt line once. `irqLine`
-- is the level last reported; register accesses that lower the line clear it.
function Uart.takeIrq(self: Uart): boolean
	const was = self.irqLine
	self.irqLine = self:irqPending()
	return self.irqLine and not was
end

-- IIR: bit 0 = 0 means pending; bits 3-1 are the highest-priority source.
-- Reading IIR acknowledges a pending THRE interrupt. Bits 7-6 read 1 while the
-- FIFOs are enabled, interrupt pending or not (how drivers spot a 16550A).
function Uart.interruptId(self: Uart): number
	const fifo = if band(self.fcr, 0x01) ~= 0 then 0xC0 else 0
	const value = (function(): number
		if band(self.ier, 0x04) ~= 0 and self.overrun then
			return bor(fifo, 0x06) -- receiver line status
		end
		if band(self.ier, 0x01) ~= 0 then
			self:poll()
			if #self.rx > 0 then
				return bor(fifo, 0x04) -- received data available
			end
		end
		if band(self.ier, 0x02) ~= 0 and self.threPending then
			return bor(fifo, 0x02) -- transmitter holding register empty
		end
		if band(self.ier, 0x08) ~= 0 and self.modemDelta ~= 0 then
			return fifo -- modem status
		end
		return bor(fifo, 0x01)
	end)()
	if band(value, 0x0F) == 0x02 then
		self.threPending = false
	end
	return value
end

function Uart.lineStatus(self: Uart): number
	self:poll()
	local status = 0x60 -- THRE and TEMT
	if #self.rx > 0 then
		status = bor(status, 0x01)
	end
	if self.overrun then
		status = bor(status, 0x02)
	end
	return status
end

function Uart.modemStatus(self: Uart): number
	if band(self.mcr, 0x10) ~= 0 then
		-- Loopback: CTS/DSR/RI/DCD (bits 4-7) mirror RTS/DTR/OUT1/OUT2.
		return bor(
			if band(self.mcr, 0x02) ~= 0 then 0x10 else 0,
			if band(self.mcr, 0x01) ~= 0 then 0x20 else 0,
			lshift(band(self.mcr, 0x0C), 4)
		)
	end
	return 0xB0 -- DCD, DSR and CTS asserted; no delta bits
end

local function readRegister(self: Uart, offset: number): number
	if offset == 0 then
		if band(self.lcr, 0x80) ~= 0 then
			return self.divisorLow
		end
		const value = self:readByte() or 0
		if band(self.fcr, 0x01) == 0 then
			-- With one receive register the line drops between bytes, so a queued
			-- byte is a new interrupt. FIFO drivers drain until LSR says empty.
			self.irqLine = false
		end
		return value
	elseif offset == 1 then
		if band(self.lcr, 0x80) ~= 0 then
			return self.divisorHigh
		end
		return self.ier
	elseif offset == 2 then
		return self:interruptId()
	elseif offset == 3 then
		return self.lcr
	elseif offset == 4 then
		return self.mcr
	elseif offset == 5 then
		const status = self:lineStatus()
		self.overrun = false
		return status
	elseif offset == 6 then
		const status = bor(self:modemStatus(), self.modemDelta)
		self.modemDelta = 0
		return status
	elseif offset == 7 then
		return self.scratch
	end
	return 0
end

function Uart.in8(self: Uart, port: number): number
	const value = readRegister(self, band(port - Uart.BASE, 0xFF))
	if self.irqLine and not self:irqPending() then
		self.irqLine = false
	end
	return value
end

local function writeRegister(self: Uart, offset: number, byte: number)
	if offset == 0 then
		if band(self.lcr, 0x80) ~= 0 then
			self.divisorLow = byte
		else
			self:writeByte(byte) -- THR
			-- THRE fell and rose again: the byte is already gone.
			self.irqLine = false
		end
	elseif offset == 1 then
		if band(self.lcr, 0x80) ~= 0 then
			self.divisorHigh = byte
		else
			if band(byte, 0x02) ~= 0 and band(self.ier, 0x02) == 0 then
				-- Enabling ETBEI with the transmitter empty interrupts at once;
				-- drivers start sending this way.
				self.threPending = true
			end
			self.ier = band(byte, 0x0F)
		end
	elseif offset == 2 then
		-- Changing FIFO enable resets the receiver even without an explicit clear.
		const modeChanged = band(bit32.bxor(self.fcr, byte), 1) ~= 0
		self.fcr = byte
		if modeChanged or band(byte, 0x02) ~= 0 then
			self.rx = {}
			self.overrun = false
		end
	elseif offset == 3 then
		self.lcr = byte
	elseif offset == 4 then
		const previous = self:modemStatus()
		self.mcr = byte
		-- CTS, DSR and DCD latch either edge. RI latches only a falling edge.
		const changed = bit32.bxor(previous, self:modemStatus())
		const edges = band(changed, bor(0xB0, previous))
		self.modemDelta = bor(self.modemDelta, bit32.rshift(edges, 4))
	elseif offset == 7 then
		self.scratch = byte
	end
end

function Uart.out8(self: Uart, port: number, value: number)
	writeRegister(self, band(port - Uart.BASE, 0xFF), band(value, 0xFF))
	if self.irqLine and not self:irqPending() then
		self.irqLine = false
	end
end

-- In-memory loopback backend: transmitted bytes come back as received bytes.
-- Tests use this, and it is a useful default for a host with no terminal.
function Uart.loopbackBackend(): Backend
	const queue: { number } = {}
	return {
		writeByte = function(_backend: any, value: number)
			queue[#queue + 1] = band(value, 0xFF)
		end,
		readByte = function(_backend: any): number?
			return table.remove(queue, 1)
		end,
	}
end

return Uart
