--!strict
-- Ne2000.lua -- DP8390-compatible NE2000 Ethernet controller.
--
-- The guest sees the classic 16-bit ISA card at 0x300/IRQ3: 16 register
-- bytes, a remote-DMA data port, a reset port, the station address PROM at 0
-- and 16 KiB of packet memory at 4000h-7FFFh (receive/transmit ring). The host injects and receives
-- Ethernet frames through callbacks, so the core stays environment-pure.

const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift

const Ne2000 = {}
Ne2000.__index = Ne2000

Ne2000.BASE = 0x300
-- IRQ3: what Windows 98 assigns a detected NE2000 (the probe finds no line,
-- so it takes the first free one); IRQ10/11 carry the PCI PIRQs.
Ne2000.IRQ = 3
Ne2000.DATA_OFFSET = 0x10
Ne2000.RESET_OFFSET = 0x18 -- 18h-1Fh all decode to the reset port
Ne2000.PROM_SIZE = 32
Ne2000.MEM_SIZE = 0x8000
Ne2000.PMEM_START = 0x4000
Ne2000.MAX_FRAME = 1514

-- Page-0 command bits.
const CR_STOP = 0x01
const CR_TXP = 0x04
const CR_RREAD = 0x08
const CR_RWRITE = 0x10
const CR_NODMA = 0x20
const CR_PAGE1 = 0x40
const CR_PAGE2 = 0x80

const ISR_RX = 0x01
const ISR_TX = 0x02
const ISR_TX_ERR = 0x08
const ISR_OVER = 0x10 -- receive ring full (OVW)
const ISR_RDC = 0x40
const ISR_RESET = 0x80

const TSR_PTX = 0x01

const RSR_PRX = 0x01 -- received intact
const RSR_MPA = 0x10 -- missed packet: no ring space
const RSR_PHY = 0x20 -- multicast or broadcast destination

const PAGE_SIZE = 256
const RING_HEADER = 4 -- status, next page, byte count
const CRC_SIZE = 4 -- stored after the frame and included in the byte count
const MIN_FRAME = 60 -- Ethernet minimum without the CRC; shorter ones are padded

export type Config = {
	mac: string?,
	base: number?,
	irq: number?,
	transmit: ((frame: buffer) -> ())?,
}

export type Ne2000 = typeof(setmetatable(
	{} :: {
		base: number,
		irq: number,
		mem: buffer,
		cmd: number,
		start: number,
		stop: number,
		boundary: number,
		curpag: number,
		tsr: number,
		tpsr: number,
		tcnt: number,
		rsar: number,
		rcnt: number,
		rsr: number,
		rxcr: number,
		txcr: number,
		isr: number,
		dcfg: number,
		imr: number,
		prom: { number }, -- station address burned into the card
		phys: { number },
		mult: { number },
		transmit: ((frame: buffer) -> ())?,
		-- Host hook: receive ring space may have appeared.
		ready: (() -> ())?,
		irqLine: boolean,
		new: (config: Config?) -> Ne2000,
		reset: (self: Ne2000) -> (),
		in8: (self: Ne2000, port: number) -> number,
		out8: (self: Ne2000, port: number, value: number) -> (),
		in16: (self: Ne2000, port: number) -> number,
		out16: (self: Ne2000, port: number, value: number) -> (),
		irqPending: (self: Ne2000) -> boolean,
		takeIrq: (self: Ne2000) -> boolean,
		canReceive: (self: Ne2000, length: number) -> boolean,
		receive: (self: Ne2000, frame: buffer) -> boolean,
		macString: (self: Ne2000) -> string,
	},
	Ne2000
))

local function parseMac(text: string?): { number }
	const source = text or "52:54:00:12:34:56"
	const out = { 0x52, 0x54, 0, 0x12, 0x34, 0x56 }
	local index = 0
	for part in string.gmatch(source, "[^:%-]+") do
		if index < 6 then
			out[index + 1] = band(tonumber(part, 16) or 0, 0xFF)
			index += 1
		end
	end
	return out
end

local function macText(phys: { number }): string
	return string.format(
		"%02X:%02X:%02X:%02X:%02X:%02X",
		phys[1],
		phys[2],
		phys[3],
		phys[4],
		phys[5],
		phys[6]
	)
end

function Ne2000.new(config: Config?): Ne2000
	const cfg: Config = config or {}
	local self = setmetatable({}, Ne2000) :: any
	self.base = cfg.base or Ne2000.BASE
	self.irq = cfg.irq or Ne2000.IRQ
	self.mem = buffer.create(Ne2000.MEM_SIZE)
	self.prom = parseMac(cfg.mac)
	self.phys = table.clone(self.prom)
	self.mult = { 0, 0, 0, 0, 0, 0, 0, 0 }
	self.transmit = cfg.transmit
	self.irqLine = false
	self:reset()
	return self
end

function Ne2000.reset(self: Ne2000)
	self.cmd = bor(CR_STOP, CR_NODMA)
	self.start = 0x46 * 256
	self.stop = 0x80 * 256
	self.boundary = 0x46
	self.curpag = 0x46
	self.tsr = 0
	self.tpsr = 0
	self.tcnt = 0
	self.rsar = 0
	self.rcnt = 0
	self.rsr = 0
	self.rxcr = 0
	self.txcr = 0
	self.dcfg = 0
	self.imr = 0
	self.isr = ISR_RESET
	buffer.fill(self.mem, 0, Ne2000.MEM_SIZE, 0)
	-- The 16-byte PROM (address, then 57h 57h marking a 16-bit card) sits on
	-- the low byte lane, so every byte reads back twice.
	for index = 0, 15 do
		const value = if index < 6 then self.prom[index + 1] elseif index >= 14 then 0x57 else 0
		buffer.writeu16(self.mem, index * 2, value * 0x0101)
	end
	self.irqLine = false
end

function Ne2000.macString(self: Ne2000): string
	return macText(self.phys)
end

local function updateIrq(self: Ne2000)
	-- irqLine is the edge/latched state consumed by Machine.takeIrq. A new
	-- pending bit does not set it; takeIrq raises it once, and clearing ISR
	-- through the mask arms it for the next interrupt.
	if band(self.isr, self.imr) == 0 then
		self.irqLine = false
	end
end

function Ne2000.irqPending(self: Ne2000): boolean
	return band(self.isr, self.imr) ~= 0
end

-- One-shot line read for a machine that raises the IRQ on a rising edge.
function Ne2000.takeIrq(self: Ne2000): boolean
	if not self:irqPending() then
		self.irqLine = false
		return false
	end
	if self.irqLine then
		return false
	end
	self.irqLine = true
	return true
end

local function page(self: Ne2000): number
	return band(self.cmd, 0xC0)
end

local function localIndex(pageNumber: number): number
	return band(pageNumber, 0x7F) * 256
end

local function ringNext(self: Ne2000, pageNumber: number): number
	local nextPage = pageNumber + 1
	if nextPage >= rshift(self.stop, 8) then
		nextPage = rshift(self.start, 8)
	end
	return nextPage
end

local function transmitPacket(self: Ne2000)
	const index = localIndex(self.tpsr)
	self.cmd = band(self.cmd, bit32.bnot(CR_TXP))
	if self.tcnt == 0 or self.tcnt > Ne2000.MAX_FRAME or index + self.tcnt > Ne2000.MEM_SIZE then
		self.tsr = 0x20 -- FIFO underrun
		self.isr = bor(self.isr, ISR_TX_ERR)
		updateIrq(self)
		return
	end
	local frame = buffer.create(self.tcnt)
	buffer.copy(frame, 0, self.mem, index, self.tcnt)
	self.tsr = TSR_PTX
	self.isr = bor(self.isr, ISR_TX)
	if band(self.txcr, 0x06) ~= 0 then
		-- Model all loopback paths at frame level, without a physical transceiver.
		self:receive(frame)
	elseif self.transmit then
		self.transmit(frame)
	end
	updateIrq(self)
end

-- Pages a frame takes in the ring: header, frame and CRC, rounded up.
local function pagesFor(length: number): number
	const bytes = RING_HEADER + math.max(length, MIN_FRAME) + CRC_SIZE
	return math.ceil(bytes / PAGE_SIZE)
end

-- Reception stops at BNRY, the page the driver reads next. CURR == BNRY means
-- an empty ring, so a frame that would make them meet does not fit.
local function hasRoom(self: Ne2000, length: number): boolean
	const size = rshift(self.stop, 8) - rshift(self.start, 8)
	local free = self.boundary - self.curpag
	if free <= 0 then
		free += size
	end
	return pagesFor(length) < free
end

-- False while the ring cannot take a frame of `length` bytes, so the host end
-- of the link can hold it back instead of losing it.
function Ne2000.canReceive(self: Ne2000, length: number): boolean
	return band(self.cmd, CR_STOP) == 0 and hasRoom(self, length)
end

function Ne2000.receive(self: Ne2000, frame: buffer): boolean
	const length = buffer.len(frame)
	if length < 14 or length > Ne2000.MAX_FRAME or band(self.cmd, CR_STOP) ~= 0 then
		return false
	end
	if not hasRoom(self, length) then
		self.rsr = RSR_MPA
		self.isr = bor(self.isr, ISR_OVER)
		updateIrq(self)
		return false
	end
	const status = if band(buffer.readu8(frame, 0), 1) ~= 0 then bor(RSR_PRX, RSR_PHY) else RSR_PRX
	const count = math.max(length, MIN_FRAME) + CRC_SIZE
	const pages = pagesFor(length)
	const image = buffer.create(pages * PAGE_SIZE) -- padding and CRC stay zero
	buffer.copy(image, RING_HEADER, frame, 0, length)

	local pageNumber = self.curpag
	for index = 0, pages - 1 do
		const address = localIndex(pageNumber)
		if address >= Ne2000.PMEM_START then
			buffer.copy(self.mem, address, image, index * PAGE_SIZE, PAGE_SIZE)
		end
		pageNumber = ringNext(self, pageNumber)
	end
	const header = localIndex(self.curpag)
	if header >= Ne2000.PMEM_START then
		buffer.writeu8(self.mem, header, status)
		buffer.writeu8(self.mem, header + 1, pageNumber)
		buffer.writeu16(self.mem, header + 2, count)
	end
	self.curpag = pageNumber
	self.rsr = status
	self.isr = bor(self.isr, ISR_RX)
	updateIrq(self)
	return true
end

-- Advance the remote DMA: the address wraps from PSTOP to PSTART, so a frame
-- that crosses the end of the ring can be read in one go.
local function dmaStep(self: Ne2000)
	self.rsar = band(self.rsar + 1, 0xFFFF)
	if self.rsar == self.stop then
		self.rsar = self.start
	end
	self.rcnt -= 1
	if self.rcnt == 0 then
		self.isr = bor(self.isr, ISR_RDC)
		updateIrq(self)
	end
end

local function dmaReadByte(self: Ne2000): number
	if band(self.cmd, CR_RREAD) == 0 or self.rcnt == 0 then
		return 0xFF
	end
	local value = 0xFF
	const address = self.rsar
	if
		address < Ne2000.PROM_SIZE or (address >= Ne2000.PMEM_START and address < Ne2000.MEM_SIZE)
	then
		value = buffer.readu8(self.mem, address)
	end
	dmaStep(self)
	return value
end

local function dmaWriteByte(self: Ne2000, value: number)
	if band(self.cmd, CR_RWRITE) == 0 or self.rcnt == 0 then
		return
	end
	if self.rsar >= Ne2000.PMEM_START and self.rsar < Ne2000.MEM_SIZE then
		buffer.writeu8(self.mem, self.rsar, band(value, 0xFF))
	end
	dmaStep(self)
end

local function readRegister(self: Ne2000, offset: number): number
	const current = page(self)
	if offset == 0 then
		return self.cmd
	end
	if current == 0 then
		if offset == 1 then
			return band(self.rsar, 0xFF)
		elseif offset == 2 then
			return band(rshift(self.rsar, 8), 0xFF)
		elseif offset == 3 then
			return self.boundary
		elseif offset == 4 then
			return self.tsr
		elseif offset == 5 then
			return 0
		elseif offset == 6 then
			return 0
		elseif offset == 7 then
			return self.isr
		elseif offset == 8 then
			return band(self.rsar, 0xFF)
		elseif offset == 9 then
			return band(rshift(self.rsar, 8), 0xFF)
		elseif offset == 10 then
			return band(self.rcnt, 0xFF)
		elseif offset == 11 then
			return band(rshift(self.rcnt, 8), 0xFF)
		elseif offset == 12 then
			return self.rsr
		elseif offset == 13 or offset == 14 or offset == 15 then
			return 0
		end
	elseif current == CR_PAGE1 then
		if offset >= 1 and offset <= 6 then
			return self.phys[offset]
		elseif offset == 7 then
			return self.curpag
		elseif offset >= 8 and offset <= 15 then
			return self.mult[offset - 7]
		end
	elseif current == CR_PAGE2 then
		if offset == 1 then
			return band(rshift(self.start, 8), 0xFF)
		elseif offset == 2 then
			return band(rshift(self.stop, 8), 0xFF)
		elseif offset == 13 then
			return self.txcr
		end
	end
	return 0
end

local function notifyReady(self: Ne2000)
	if self.ready and band(self.cmd, CR_STOP) == 0 then
		self.ready()
	end
end

local function writeRegister(self: Ne2000, offset: number, value: number)
	value = band(value, 0xFF)
	if offset == 0 then
		self.cmd = value
		if band(value, CR_STOP) ~= 0 then
			-- Stop/reset the chip without clearing the packet RAM.
			self.tsr = 0
			self.isr = bor(self.isr, ISR_RESET)
		else
			self.isr = band(self.isr, bit32.bnot(ISR_RESET))
		end
		if band(value, bor(CR_RREAD, CR_RWRITE)) ~= 0 and self.rcnt == 0 then
			self.isr = bor(self.isr, ISR_RDC) -- nothing to move: done at once
		end
		if band(value, CR_TXP) ~= 0 then
			transmitPacket(self)
		end
		notifyReady(self)
		return
	end
	const current = page(self)
	if current == 0 then
		if offset == 1 then
			self.start = value * 256
		elseif offset == 2 then
			self.stop = value * 256
		elseif offset == 3 then
			self.boundary = value
			notifyReady(self)
		elseif offset == 4 then
			self.tpsr = value
		elseif offset == 5 then
			self.tcnt = bor(band(self.tcnt, 0xFF00), value)
		elseif offset == 6 then
			self.tcnt = bor(band(self.tcnt, 0x00FF), lshift(value, 8))
		elseif offset == 7 then
			self.isr = band(self.isr, bit32.bnot(value))
			updateIrq(self)
		elseif offset == 8 then
			self.rsar = bor(band(self.rsar, 0xFF00), value)
		elseif offset == 9 then
			self.rsar = bor(band(self.rsar, 0x00FF), lshift(value, 8))
		elseif offset == 10 then
			self.rcnt = bor(band(self.rcnt, 0xFF00), value)
		elseif offset == 11 then
			self.rcnt = bor(band(self.rcnt, 0x00FF), lshift(value, 8))
		elseif offset == 12 then
			self.rxcr = value
		elseif offset == 13 then
			self.txcr = value
		elseif offset == 14 then
			self.dcfg = value
		elseif offset == 15 then
			self.imr = band(value, 0x7F) -- RST has no interrupt
			updateIrq(self)
		end
	elseif current == CR_PAGE1 then
		if offset >= 1 and offset <= 6 then
			self.phys[offset] = value
		elseif offset == 7 then
			self.curpag = value
		elseif offset >= 8 and offset <= 15 then
			self.mult[offset - 7] = value
		end
	end
end

function Ne2000.in8(self: Ne2000, port: number): number
	const offset = band(port - self.base, 0x1F)
	if offset < Ne2000.DATA_OFFSET then
		return readRegister(self, offset)
	elseif offset < Ne2000.RESET_OFFSET then
		-- In word mode the chip moves a whole word per data-port access, so an
		-- 8-bit read gets its low byte and the address advances by 2. Windows
		-- 98's NE2000 driver reads the station address this way.
		if band(self.dcfg, 0x01) ~= 0 then
			return band(self:in16(port), 0xFF)
		end
		return dmaReadByte(self)
	end
	self:reset() -- reading the reset port pulses the chip's reset line
	return 0
end

function Ne2000.out8(self: Ne2000, port: number, value: number)
	const offset = band(port - self.base, 0x1F)
	if offset < Ne2000.DATA_OFFSET then
		writeRegister(self, offset, value)
	elseif offset < Ne2000.RESET_OFFSET then
		if band(self.dcfg, 0x01) ~= 0 then
			self:out16(port, band(value, 0xFF))
		else
			dmaWriteByte(self, value)
		end
	else
		self:reset()
	end
end

function Ne2000.in16(self: Ne2000, port: number): number
	const offset = band(port - self.base, 0x1F)
	if offset >= Ne2000.DATA_OFFSET and offset < Ne2000.RESET_OFFSET then
		if band(self.dcfg, 0x01) == 0 then
			return self:in8(port)
		end
		const low = dmaReadByte(self)
		const high = dmaReadByte(self)
		return bor(low, lshift(high, 8))
	end
	return self:in8(port)
end

function Ne2000.out16(self: Ne2000, port: number, value: number)
	const offset = band(port - self.base, 0x1F)
	if
		offset >= Ne2000.DATA_OFFSET
		and offset < Ne2000.RESET_OFFSET
		and band(self.dcfg, 0x01) ~= 0
	then
		dmaWriteByte(self, band(value, 0xFF))
		dmaWriteByte(self, band(rshift(value, 8), 0xFF))
		return
	end
	self:out8(port, band(value, 0xFF))
end

return Ne2000
