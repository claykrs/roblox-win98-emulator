--!strict
-- Fdc.lua -- Intel 82077AA-style floppy disk controller.
--
-- The controller exposes the classic PC/AT ports 0x3F0-0x3F5 and 0x3F7,
-- two 3.5" 1.44 MB drives (80 cylinders, 2 heads), IRQ6 and 8237 DMA channel
-- 2. The drives take 720 KB, 1.44 MB and DMF (1.68 MB) disks: the size of an
-- image tells its sectors per track. Drive images are host-provided buffers; write-back and
-- persistence remain the caller's job through the optional dirty callback.

const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift

const Fdc = {}
Fdc.__index = Fdc

Fdc.BASE = 0x3F0
Fdc.IRQ = 6
Fdc.DMA_CHANNEL = 2
Fdc.CYLINDERS = 80
Fdc.HEADS = 2
Fdc.SECTORS = 18 -- per track of a 1.44 MB disk
Fdc.SECTOR_SIZE = 512
Fdc.DRIVE_SIZE = Fdc.CYLINDERS * Fdc.HEADS * Fdc.SECTORS * Fdc.SECTOR_SIZE

-- Sectors per track by image size; any other size is laid out as a 1.44 MB disk.
const SECTORS_BY_SIZE: { [number]: number } = {
	[368640] = 9, -- a 360 KB disk's files copied to the first half of a 720 KB disk
	[737280] = 9,
	[1720320] = 21, -- DMF, Microsoft's distribution disks
}
-- Data rate codes (CCR and DSR bits 0-1): 9 sectors per track are recorded at
-- 250 kbps, 18 and 21 at 500 kbps. At another rate the controller sees no marks.
const RATE_500K = 0
const RATE_250K = 2

const REG_SRA = 0
const REG_SRB = 1
const REG_DOR = 2
const REG_TDR = 3
const REG_MSR = 4
const REG_FIFO = 5
const REG_DIR = 7

const DOR_DRIVE_MASK = 0x03
const DOR_RESET = 0x04
const DOR_DMA = 0x08
const DOR_MOTOR_A = 0x10
const DOR_MOTOR_B = 0x20

const CMD_READ_TRACK = 0x02
const CMD_SPECIFY = 0x03
const CMD_SENSE_DRIVE = 0x04
const CMD_WRITE = 0x05
const CMD_READ = 0x06
const CMD_RECALIBRATE = 0x07
const CMD_SENSE_INT = 0x08
const CMD_WRITE_DELETED = 0x09
const CMD_READ_ID = 0x0A
const CMD_READ_DELETED = 0x0C
const CMD_FORMAT_TRACK = 0x0D
const CMD_DUMPREG = 0x0E
const CMD_SEEK = 0x0F
const CMD_VERSION = 0x10
const CMD_SCAN_EQUAL = 0x11
const CMD_PERPENDICULAR = 0x12
const CMD_CONFIGURE = 0x13
const CMD_LOCK = 0x14
const CMD_VERIFY = 0x16
const CMD_SCAN_LOW = 0x19
const CMD_SCAN_HIGH = 0x1D

const PARAM_COUNTS: { [number]: number } = {
	[CMD_READ_TRACK] = 8,
	[CMD_SPECIFY] = 2,
	[CMD_SENSE_DRIVE] = 1,
	[CMD_WRITE] = 8,
	[CMD_READ] = 8,
	[CMD_RECALIBRATE] = 1,
	[CMD_SENSE_INT] = 0,
	[CMD_WRITE_DELETED] = 8,
	[CMD_READ_ID] = 1,
	[CMD_READ_DELETED] = 8,
	[CMD_FORMAT_TRACK] = 5,
	[CMD_DUMPREG] = 0,
	[CMD_SEEK] = 2,
	[CMD_VERSION] = 0,
	[CMD_SCAN_EQUAL] = 8,
	[CMD_PERPENDICULAR] = 1,
	[CMD_CONFIGURE] = 3,
	[CMD_LOCK] = 0,
	[CMD_VERIFY] = 8,
	[CMD_SCAN_LOW] = 8,
	[CMD_SCAN_HIGH] = 8,
}

const ST0_ABNTERM = 0x40
const ST0_INVCMD = 0x80
const ST0_RDYCHG = 0xC0
const ST1_MA = 0x01
const ST1_NW = 0x02
const ST1_ND = 0x04 -- no data: the track has no such sector
const ST1_OR = 0x10 -- overrun: DMA did not serve the request
const CMD_MT = 0x80 -- multi-track bit of READ, WRITE and VERIFY
const SPECIFY_ND = 0x01 -- non-DMA mode
-- With a clock (the machine calls advance) commands take time, in PIT counts of
-- 1/1193182 s. A real 1.44 MB drive passes a sector in 11 ms and steps in 3 ms;
-- this one is four times as fast. Without any delay the interrupt comes before
-- Windows 98's floppy driver starts waiting for it, and the driver gives up.
const SECTOR_COUNTS = 3300
const SEEK_COUNTS = 900
const SEARCH_SECTORS = 2 * Fdc.SECTORS
const MAX_SENSE = 4 -- the four drives' pending interrupts

export type DirtyCallback = (drive: number, lba: number, count: number) -> ()

export type Config = {
	floppy: buffer?,
	floppy1: buffer?,
	writeProtected: boolean?,
	writeProtected1: boolean?,
	dirty: DirtyCallback?,
	dirty1: DirtyCallback?,
	dma: any?,
	irq: number?,
	clocked: boolean?, -- the owner calls advance(); otherwise commands end at once
}

export type Drive = {
	index: number,
	image: buffer?,
	sectors: number, -- per track, as the disk is formatted now
	writeProtected: boolean,
	dirtyCallback: DirtyCallback?,
	track: number,
	head: number,
	sector: number,
	motor: boolean,
	mediaChanged: boolean,
	dirty: boolean,
	dirtyFirstSector: number?,
	dirtyLastSector: number?,
}

type SenseEntry = {
	st0: number,
	pcn: number,
}

type Pending = {
	kind: string,
	driveIndex: number,
	lba: number,
	count: number,
	track: number,
	head: number,
	sector: number,
	sectorSize: number,
	fill: number,
	formatSectors: number,
	eot: number?,
	multiTrack: boolean?,
	format: number?, -- FORMAT TRACK: sectors per track the disk will have
	diskGone: boolean?, -- the host took the disk out meanwhile
	incomplete: boolean?, -- the track ended before the transfer did
}

export type Fdc = typeof(setmetatable(
	{} :: {
		drives: { Drive },
		current: number,
		dor: number,
		tdr: number,
		dsr: number,
		phase: string,
		command: number,
		params: { number },
		paramIndex: number,
		paramCount: number,
		results: { number },
		resultIndex: number,
		dataBuffer: buffer?,
		dataPos: number,
		dataLength: number,
		irqPending: boolean,
		clocked: boolean,
		busyCounts: number, -- time left of the command being executed
		seekSense: SenseEntry?, -- what a seek in progress will report
		irq: number,
		dma: any?,
		dirty: boolean,
		lock: boolean,
		perpendicular: number,
		config: number, -- CONFIGURE byte 2: EIS, EFIFO, POLL, FIFOTHR
		precomp: number, -- CONFIGURE byte 3
		stepRate: number, -- SPECIFY byte 1: SRT, HUT
		headLoad: number, -- SPECIFY byte 2: HLT, ND
		lastEot: number,
		senseQueue: { SenseEntry },
		pending: Pending?,
		lastStatus: { number },
		reset: (self: Fdc) -> (),
		in8: (self: Fdc, port: number) -> number,
		out8: (self: Fdc, port: number, value: number) -> (),
		advance: (self: Fdc, counts: number) -> (),
		takeIrq: (self: Fdc) -> boolean,
		insertFloppy: (self: Fdc, index: number, image: buffer, writeProtected: boolean?) -> (),
		ejectFloppy: (self: Fdc, index: number) -> (),
		floppyImage: (self: Fdc, index: number) -> string?,
		driveDirty: (self: Fdc, index: number) -> boolean,
		clearDriveDirty: (self: Fdc, index: number) -> (),
	},
	Fdc
))

local function sectorsOf(image: buffer?): number
	return image and SECTORS_BY_SIZE[buffer.len(image)] or Fdc.SECTORS
end

local function newDrive(
	index: number,
	image: buffer?,
	writeProtected: boolean?,
	callback: DirtyCallback?
): Drive
	return {
		index = index,
		image = image,
		sectors = sectorsOf(image),
		writeProtected = writeProtected == true,
		dirtyCallback = callback,
		track = 0,
		head = 0,
		sector = 1,
		motor = false,
		mediaChanged = image ~= nil,
		dirty = false,
		dirtyFirstSector = nil,
		dirtyLastSector = nil,
	}
end

function Fdc.new(config: Config?): Fdc
	const cfg: Config = config or {}
	local self = setmetatable({}, Fdc) :: any
	self.drives = {
		newDrive(0, cfg.floppy, cfg.writeProtected, cfg.dirty),
		newDrive(1, cfg.floppy1, cfg.writeProtected1, cfg.dirty1),
	}
	self.current = 0
	self.dor = bor(DOR_RESET, DOR_DMA)
	self.tdr = 0
	self.dsr = 0
	self.irq = cfg.irq or Fdc.IRQ
	self.clocked = cfg.clocked == true
	self.dma = cfg.dma
	self.dirty = false
	self.lock = false
	self.perpendicular = 0
	self.config = 0
	self.precomp = 0
	self.stepRate = 0
	self.headLoad = 0
	self.lastEot = 0
	self.phase = "command"
	self.command = 0
	self.params = {}
	self.paramIndex = 0
	self.paramCount = 0
	self.results = {}
	self.resultIndex = 0
	self.dataBuffer = nil
	self.dataPos = 0
	self.dataLength = 0
	self.irqPending = false
	self.senseQueue = {}
	self.pending = nil
	self.lastStatus = { 0, 0, 0 }
	self:reset()
	return self
end

local function clearPending(self: Fdc)
	self.command = 0
	self.params = {}
	self.paramIndex = 0
	self.paramCount = 0
	self.results = {}
	self.resultIndex = 0
	self.dataBuffer = nil
	self.dataPos = 0
	self.dataLength = 0
	self.pending = nil
	self.busyCounts = 0
end

local function toCommand(self: Fdc)
	clearPending(self)
	self.phase = "command"
end

function Fdc.reset(self: Fdc)
	self.phase = "command"
	self.seekSense = nil
	self.irqPending = false
	self.senseQueue = {}
	self.lastStatus = { 0, 0, 0 }
	self.lock = false
	self.perpendicular = 0
	self.config = 0
	self.precomp = 0
	self.stepRate = 0
	self.headLoad = 0
	self.lastEot = 0
	self.tdr = 0
	self.current = 0
	self.dor = bor(DOR_RESET, DOR_DMA)
	for _, drive in ipairs(self.drives) do
		drive.track = 0
		drive.head = 0
		drive.sector = 1
		drive.motor = false
		drive.mediaChanged = drive.image ~= nil
	end
	clearPending(self)
end

-- Units 2 and 3 have no drive behind them; they answer as an empty one.
local function driveAt(self: Fdc, index: number): Drive
	return self.drives[index + 1] or newDrive(index, nil, false, nil)
end

local function activeDrive(self: Fdc): Drive
	return driveAt(self, self.current)
end

-- Main status: RQM 80h, DIO 40h (controller to host), NDMA 20h (PIO execution
-- phase), CB 10h (command in progress).
local function msrValue(self: Fdc): number
	if band(self.dor, DOR_RESET) == 0 then
		return 0
	elseif self.phase == "result" then
		return 0xD0
	elseif self.phase == "read" then
		return 0xF0
	elseif self.phase == "write" then
		return 0xB0
	elseif self.phase == "busy" then
		return 0x10
	elseif self.seekSense then
		return bor(0x80, lshift(1, band(self.seekSense.st0, 0x03)))
	end
	return if self.command ~= 0 then 0x90 else 0x80
end

local function statusA(self: Fdc): number
	local value = if self.irqPending then 0x80 else 0
	if not self.drives[2].image then
		value = bor(value, 0x40)
	end
	const drive = activeDrive(self)
	if drive.track == 0 then
		value = bor(value, 0x10)
	end
	if drive.head == 1 then
		value = bor(value, 0x08)
	end
	if drive.writeProtected then
		value = bor(value, 0x02)
	end
	return value
end

local function statusB(self: Fdc): number
	local value = 0xC0
	for index = 1, 2 do
		if self.drives[index].motor then
			value = bor(value, lshift(1, index - 1))
		end
	end
	if self.current == 0 then
		value = bor(value, 0x20)
	end
	return value
end

local function dirValue(self: Fdc): number
	const drive = activeDrive(self)
	-- The line stays active while there is no disk in the drive.
	return if drive.mediaChanged or not drive.image then 0x80 else 0x00
end

local function queueSense(self: Fdc, st0: number, pcn: number)
	if #self.senseQueue >= MAX_SENSE then
		table.remove(self.senseQueue, 1)
	end
	self.senseQueue[#self.senseQueue + 1] = { st0 = st0, pcn = pcn }
end

local function raiseIrq(self: Fdc)
	self.irqPending = true
end

-- `sectors` is how many sectors pass under the head before the results are in.
local function finishResult(self: Fdc, results: { number }, irq: boolean, sectors: number?)
	self.results = results
	self.resultIndex = 0
	if self.clocked and sectors then
		self.phase = "busy"
		self.busyCounts = sectors * SECTOR_COUNTS
		return
	end
	self.phase = "result"
	if irq then
		raiseIrq(self)
	end
end

local function finishSeek(self: Fdc)
	const sense = self.seekSense
	if sense then
		self.seekSense = nil
		queueSense(self, sense.st0, sense.pcn)
		raiseIrq(self)
	end
end

-- Moves the head. The controller takes commands again at once; the end of the
-- seek is reported by SENSE INTERRUPT.
local function startSeek(self: Fdc, drive: Drive, st0: number, track: number)
	finishSeek(self)
	const steps = math.abs(track - drive.track)
	drive.track = track
	drive.sector = 1
	drive.mediaChanged = false
	toCommand(self)
	self.seekSense = { st0 = st0, pcn = track }
	if self.clocked then
		self.busyCounts = (steps + 1) * SEEK_COUNTS
	else
		finishSeek(self)
	end
end

function Fdc.advance(self: Fdc, counts: number)
	if self.busyCounts <= 0 then
		return
	end
	self.busyCounts -= counts
	if self.busyCounts > 0 then
		return
	end
	self.busyCounts = 0
	if self.phase == "busy" then
		self.phase = "result"
		raiseIrq(self)
	else
		finishSeek(self)
	end
end

-- The controller gives up a search when the index hole has come by twice. In
-- an empty drive it never does: the driver has to time out and reset, which
-- Windows 98 reports as "Not ready".
local function failTransfer(self: Fdc, drive: Drive, st1: number)
	if self.clocked and not drive.image then
		self.phase = "busy"
		self.busyCounts = math.huge
		return
	end
	self.lastStatus = { 0, st1, 0 }
	finishResult(self, {
		bor(ST0_ABNTERM, band(drive.index, 0x03), if drive.head == 1 then 0x04 else 0),
		st1,
		0,
		drive.track,
		drive.head,
		drive.sector,
		2,
	}, true, if st1 == ST1_MA or st1 == ST1_ND then SEARCH_SECTORS else 1)
end

local function successTransfer(self: Fdc, drive: Drive, sectors: number?)
	self.lastStatus = { 0, 0, 0 }
	finishResult(self, {
		bor(band(drive.index, 0x03), if drive.head == 1 then 0x04 else 0),
		0,
		0,
		drive.track,
		drive.head,
		drive.sector,
		2,
	}, true, sectors)
end

local function chsToLba(drive: Drive, track: number, head: number, sector: number): number
	return ((track * Fdc.HEADS) + head) * drive.sectors + (sector - 1)
end

-- Whether the selected data rate is the one the disk was recorded at.
local function rateMatches(self: Fdc, drive: Drive): boolean
	return band(self.dsr, 0x03) == (if drive.sectors == 9 then RATE_250K else RATE_500K)
end

local function sectorCount(drive: Drive): number
	const image = drive.image
	if not image then
		return 0
	end
	return math.floor(buffer.len(image) / Fdc.SECTOR_SIZE)
end

local function readSector(drive: Drive, lba: number): buffer
	const out = buffer.create(Fdc.SECTOR_SIZE)
	const image = drive.image
	if image and lba >= 0 and (lba + 1) * Fdc.SECTOR_SIZE <= buffer.len(image) then
		buffer.copy(out, 0, image, lba * Fdc.SECTOR_SIZE, Fdc.SECTOR_SIZE)
	end
	return out
end

local function writeSector(drive: Drive, lba: number, data: buffer)
	const image = drive.image
	if not image or lba < 0 or (lba + 1) * Fdc.SECTOR_SIZE > buffer.len(image) then
		return false
	end
	buffer.copy(image, lba * Fdc.SECTOR_SIZE, data, 0, Fdc.SECTOR_SIZE)
	return true
end

local function markDirty(self: Fdc, drive: Drive, lba: number, count: number)
	drive.dirty = true
	self.dirty = true
	const last = lba + count - 1
	if not drive.dirtyFirstSector or lba < drive.dirtyFirstSector then
		drive.dirtyFirstSector = lba
	end
	if not drive.dirtyLastSector or last > drive.dirtyLastSector then
		drive.dirtyLastSector = last
	end
	if drive.dirtyCallback then
		drive.dirtyCallback(drive.index, lba, count)
	end
end

local function useDma(self: Fdc): boolean
	return band(self.dor, DOR_DMA) ~= 0 and band(self.headLoad, SPECIFY_ND) == 0 and self.dma ~= nil
end

local function dmaToMemory(self: Fdc, data: buffer): boolean
	if not self.dma then
		return false
	end
	self.dma:request(Fdc.DMA_CHANNEL, true)
	const written = self.dma:write(Fdc.DMA_CHANNEL, data)
	self.dma:request(Fdc.DMA_CHANNEL, false)
	return written == buffer.len(data)
end

local function dmaFromMemory(self: Fdc, length: number): buffer?
	if not self.dma then
		return nil
	end
	self.dma:request(Fdc.DMA_CHANNEL, true)
	const data = self.dma:read(Fdc.DMA_CHANNEL, length)
	self.dma:request(Fdc.DMA_CHANNEL, false)
	if not data or buffer.len(data) ~= length then
		return nil
	end
	return data
end

-- Sectors READ, WRITE or VERIFY reaches from (head, sector) without a terminal
-- count: to EOT, and with MT on through side 1.
local function sectorsToEnd(head: number, sector: number, eot: number, multiTrack: boolean): number
	local count = math.max(1, eot - sector + 1)
	if multiTrack and head == 0 then
		count += eot
	end
	return count
end

-- Image sector of the index-th sector of a transfer. With MT the sector after
-- EOT on side 0 is sector 1 of side 1.
local function transferLba(
	drive: Drive,
	track: number,
	head: number,
	sector: number,
	eot: number,
	index: number
): number
	const onFirstSide = math.max(1, eot - sector + 1)
	if index < onFirstSide then
		return chsToLba(drive, track, head, sector + index)
	end
	return chsToLba(drive, track, head + 1, index - onFirstSide + 1)
end

-- Leave the C/H/R a finished transfer reports: the sector after the last one,
-- by the 82077AA's table for MT and EOT. The head stays on its cylinder.
local function successAfter(
	self: Fdc,
	drive: Drive,
	track: number,
	head: number,
	sector: number,
	eot: number,
	multiTrack: boolean,
	count: number
)
	const lba = transferLba(drive, track, head, sector, eot, count - 1)
	const lastHead = math.floor(lba / drive.sectors) % Fdc.HEADS
	local c, h, r = track, lastHead, lba % drive.sectors + 2
	if r > eot then
		r = 1
		if multiTrack and lastHead == 0 then
			h = 1
		else
			c += 1
			if multiTrack then
				h = 0
			end
		end
	end
	drive.track = track
	drive.head = lastHead
	drive.sector = r
	successTransfer(self, drive, count)
	self.results[4] = c
	self.results[5] = h
end

-- Validates the address bytes shared by READ, WRITE and VERIFY; reports the
-- failure itself and returns nil when the sectors do not exist.
local function locate(self: Fdc, write: boolean, limit: number?): Pending?
	const driveIndex = band(self.params[1], 0x03)
	const head = band(rshift(self.params[1], 2), 0x01)
	const track = self.params[2]
	-- READ TRACK starts at the index hole, whatever sector it names.
	const sector = if band(self.command, 0x1F) == CMD_READ_TRACK then 1 else self.params[4]
	const eot = self.params[6]
	const multiTrack = band(self.command, CMD_MT) ~= 0
	const drive = driveAt(self, driveIndex)
	self.lastEot = eot
	drive.head = head
	if not drive.image or track >= Fdc.CYLINDERS or not rateMatches(self, drive) then
		failTransfer(self, drive, ST1_MA)
		return nil
	end
	if write and drive.writeProtected then
		failTransfer(self, drive, ST1_NW)
		return nil
	end
	local count = sectorsToEnd(head, sector, eot, multiTrack)
	if limit then
		count = math.min(count, limit)
	end
	-- A transfer that runs past the end of a track moves the sectors that are
	-- there first. Windows reads 18 sectors of any disk and sees by the missing
	-- ones that it is a 720 KB one.
	const onFirstSide = math.min(count, math.max(1, eot - sector + 1))
	const onTrack = if sector < 1 then 0 else math.max(0, drive.sectors - sector + 1)
	const asked = count
	if onTrack < onFirstSide then
		count = onTrack
	else
		count = math.min(count, onFirstSide + drive.sectors)
	end
	if count == 0 then
		drive.sector = sector
		failTransfer(self, drive, ST1_ND)
		return nil
	end
	const lba = chsToLba(drive, track, head, sector)
	if transferLba(drive, track, head, sector, eot, count - 1) >= sectorCount(drive) then
		failTransfer(self, drive, ST1_MA)
		return nil
	end
	drive.track = track
	drive.sector = sector
	return {
		kind = if write then "write" else "read",
		driveIndex = driveIndex,
		lba = lba,
		count = count,
		track = track,
		head = head,
		sector = sector,
		sectorSize = Fdc.SECTOR_SIZE,
		fill = 0,
		formatSectors = 0,
		eot = eot,
		multiTrack = multiTrack,
		incomplete = count < asked,
	}
end

local function pendingLba(drive: Drive, pending: Pending, index: number): number
	return transferLba(
		drive,
		pending.track,
		pending.head,
		pending.sector,
		pending.eot or drive.sectors,
		index
	)
end

local function finishTransfer(self: Fdc, pending: Pending)
	const drive = driveAt(self, pending.driveIndex)
	self.pending = nil
	if pending.incomplete then
		drive.head = math.floor(pendingLba(drive, pending, pending.count - 1) / drive.sectors)
			% Fdc.HEADS
		drive.sector = drive.sectors + 1
		failTransfer(self, drive, ST1_ND)
		return
	end
	successAfter(
		self,
		drive,
		pending.track,
		pending.head,
		pending.sector,
		pending.eot or drive.sectors,
		pending.multiTrack == true,
		pending.count
	)
end

local function storeSectors(self: Fdc, pending: Pending, data: buffer)
	const drive = driveAt(self, pending.driveIndex)
	for index = 0, pending.count - 1 do
		const piece = buffer.create(Fdc.SECTOR_SIZE)
		const offset = index * Fdc.SECTOR_SIZE
		-- A terminal count inside a sector leaves the rest of it zero.
		const size = math.min(Fdc.SECTOR_SIZE, buffer.len(data) - offset)
		buffer.copy(piece, 0, data, offset, size)
		const lba = pendingLba(drive, pending, index)
		writeSector(drive, lba, piece)
		markDirty(self, drive, lba, 1)
	end
end

-- The 8237's terminal count ends a DMA transfer, not EOT: BIOSes and drivers
-- program EOT as the track's last sector and the length as the DMA count.
local function startReadWrite(self: Fdc, write: boolean)
	const usesDma = useDma(self)
	local dmaBytes = 0
	local limit: number? = nil
	if usesDma then
		dmaBytes = self.dma:getChannel(Fdc.DMA_CHANNEL).currentCount + 1
		limit = math.ceil(dmaBytes / Fdc.SECTOR_SIZE)
	end
	const pending = locate(self, write, limit)
	if not pending then
		return
	end
	const drive = driveAt(self, pending.driveIndex)
	const full = pending.count * Fdc.SECTOR_SIZE
	if write and not usesDma then
		self.pending = pending
		self.dataBuffer = buffer.create(full)
		self.dataPos = 0
		self.dataLength = full
		self.phase = "write"
		return
	end
	if write then
		const data = dmaFromMemory(self, math.min(full, dmaBytes))
		if not data then
			failTransfer(self, drive, ST1_OR)
			return
		end
		storeSectors(self, pending, data)
		finishTransfer(self, pending)
		return
	end
	const length = if usesDma then math.min(full, dmaBytes) else full
	const data = buffer.create(length)
	for index = 0, pending.count - 1 do
		const offset = index * Fdc.SECTOR_SIZE
		const piece = readSector(drive, pendingLba(drive, pending, index))
		buffer.copy(data, offset, piece, 0, math.min(Fdc.SECTOR_SIZE, length - offset))
	end
	if not usesDma then
		self.pending = pending
		self.dataBuffer = data
		self.dataPos = 0
		self.dataLength = length
		self.phase = "read"
	elseif dmaToMemory(self, data) then
		finishTransfer(self, pending)
	else
		failTransfer(self, drive, ST1_OR)
	end
end

-- VERIFY reads the sectors without transferring them. With EC set the eighth
-- parameter counts the sectors; otherwise it runs to EOT.
local function startVerify(self: Fdc)
	const usesCount = band(self.params[1], 0x80) ~= 0
	const pending = locate(self, false, if usesCount then math.max(1, self.params[8]) else nil)
	if pending then
		finishTransfer(self, pending)
	end
end

local function completePendingWrite(self: Fdc)
	const pending = self.pending
	const data = self.dataBuffer
	if not pending or not data then
		toCommand(self)
		return
	end
	const drive = driveAt(self, pending.driveIndex)
	if pending.diskGone then
		self.pending = nil
		failTransfer(self, drive, ST1_MA)
		return
	end
	if pending.kind == "format" then
		drive.sectors = pending.format or drive.sectors
		local offset = 0
		const fill = buffer.create(Fdc.SECTOR_SIZE)
		buffer.fill(fill, 0, pending.fill, Fdc.SECTOR_SIZE)
		for _ = 0, pending.formatSectors - 1 do
			const c = buffer.readu8(data, offset)
			const h = buffer.readu8(data, offset + 1)
			const r = buffer.readu8(data, offset + 2)
			offset += 4
			if c < Fdc.CYLINDERS and h < Fdc.HEADS and r >= 1 and r <= drive.sectors then
				const lba = chsToLba(drive, c, h, r)
				writeSector(drive, lba, fill)
				markDirty(self, drive, lba, 1)
			end
		end
		self.pending = nil
		successTransfer(self, drive)
		return
	end
	storeSectors(self, pending, data)
	finishTransfer(self, pending)
end

local function startFormat(self: Fdc)
	const driveIndex = band(self.params[1], 0x03)
	const head = band(rshift(self.params[1], 2), 0x01)
	const sectors = band(self.params[3], 0xFF)
	const fill = band(self.params[5], 0xFF)
	const drive = driveAt(self, driveIndex)
	if not drive.image then
		failTransfer(self, drive, ST1_MA)
		return
	end
	if drive.writeProtected then
		failTransfer(self, drive, ST1_NW)
		return
	end
	-- A disk is formatted from its first track, which sets the format of all of
	-- them. An image of a 720 KB disk has no room for more: a real one has no
	-- high-density coating.
	const rate = band(self.dsr, 0x03)
	const format = if rate == RATE_250K then 9 elseif sectors > Fdc.SECTORS then 21 else Fdc.SECTORS
	if format ~= drive.sectors or not rateMatches(self, drive) then
		const size = format * Fdc.HEADS * Fdc.CYLINDERS * Fdc.SECTOR_SIZE
		if
			(rate ~= RATE_250K and rate ~= RATE_500K)
			or drive.track ~= 0
			or size > buffer.len(drive.image)
		then
			failTransfer(self, drive, ST1_MA)
			return
		end
	end
	const length = sectors * 4
	self.pending = {
		kind = "format",
		driveIndex = driveIndex,
		lba = 0,
		count = 0,
		track = drive.track,
		head = head,
		sector = 1,
		sectorSize = Fdc.SECTOR_SIZE,
		fill = fill,
		formatSectors = sectors,
		format = format,
	}
	if length == 0 then
		self.pending = nil
		successTransfer(self, drive)
		return
	end
	if useDma(self) then
		const data = dmaFromMemory(self, length)
		if not data then
			failTransfer(self, drive, ST1_OR)
			return
		end
		self.dataBuffer = data
		completePendingWrite(self)
	else
		self.dataBuffer = buffer.create(length)
		self.dataPos = 0
		self.dataLength = length
		self.phase = "write"
	end
end

local function executeCommand(self: Fdc)
	const op = band(self.command, 0x1F)
	if op == CMD_VERSION then
		finishResult(self, { 0x90 }, false)
	elseif op == CMD_SPECIFY or op == CMD_CONFIGURE or op == CMD_PERPENDICULAR then
		if op == CMD_CONFIGURE then
			self.config = self.params[2]
			self.precomp = self.params[3]
		elseif op == CMD_PERPENDICULAR then
			self.perpendicular = self.params[1]
		else
			self.stepRate = self.params[1]
			self.headLoad = self.params[2]
		end
		toCommand(self)
	elseif op == CMD_LOCK then
		-- LOCK (94h) and UNLOCK (14h) differ in bit 7 and echo the new state.
		self.lock = band(self.command, 0x80) ~= 0
		finishResult(self, { if self.lock then 0x10 else 0 }, false)
	elseif op == CMD_SENSE_INT then
		const entry = table.remove(self.senseQueue, 1)
		if entry then
			finishResult(self, { entry.st0, entry.pcn }, false)
		else
			-- No interrupt to report: an invalid command, one result byte.
			finishResult(self, { ST0_INVCMD }, false)
		end
	elseif op == CMD_SENSE_DRIVE then
		const driveIndex = band(self.params[1], 0x03)
		const head = band(rshift(self.params[1], 2), 0x01)
		const drive = driveAt(self, driveIndex)
		local st3 = band(driveIndex, 0x03)
		if head == 1 then
			st3 = bor(st3, 0x04)
		end
		if drive.image then
			st3 = bor(st3, 0x08, 0x20) -- two-sided, ready
		end
		if drive.track == 0 then
			st3 = bor(st3, 0x10)
		end
		if drive.writeProtected then
			st3 = bor(st3, 0x40)
		end
		finishResult(self, { st3 }, false)
	elseif op == CMD_RECALIBRATE then
		const driveIndex = band(self.params[1], 0x03)
		const drive = driveAt(self, driveIndex)
		drive.head = 0
		startSeek(self, drive, bor(0x20, driveIndex), 0)
	elseif op == CMD_SEEK then
		const driveIndex = band(self.params[1], 0x03)
		const head = band(rshift(self.params[1], 2), 0x01)
		const track = band(self.params[2], 0xFF)
		const drive = driveAt(self, driveIndex)
		drive.head = head
		startSeek(self, drive, bor(0x20, driveIndex, if head == 1 then 0x04 else 0), track)
	elseif op == CMD_READ_ID then
		const driveIndex = band(self.params[1], 0x03)
		const head = band(rshift(self.params[1], 2), 0x01)
		const drive = driveAt(self, driveIndex)
		drive.head = head
		if not drive.image or not rateMatches(self, drive) then
			failTransfer(self, drive, ST1_MA)
			return
		end
		-- Each READ ID sees the next header pass under the head.
		const id = if drive.sector < 1 or drive.sector > drive.sectors then 1 else drive.sector
		drive.sector = id % drive.sectors + 1
		finishResult(self, {
			bor(band(driveIndex, 0x03), if head == 1 then 0x04 else 0),
			0,
			0,
			drive.track,
			head,
			id,
			2,
		}, true, 1)
	elseif op == CMD_READ or op == CMD_READ_DELETED or op == CMD_READ_TRACK then
		startReadWrite(self, false)
	elseif op == CMD_WRITE or op == CMD_WRITE_DELETED then
		startReadWrite(self, true)
	elseif op == CMD_FORMAT_TRACK then
		startFormat(self)
	elseif op == CMD_DUMPREG then
		finishResult(self, {
			self.drives[1].track,
			self.drives[2].track,
			0, -- units 2 and 3
			0,
			self.stepRate,
			self.headLoad,
			self.lastEot,
			bor(if self.lock then 0x80 else 0, band(self.perpendicular, 0x3F)),
			self.config,
			self.precomp,
		}, false)
	elseif op == CMD_VERIFY then
		startVerify(self)
	else
		finishResult(self, { ST0_INVCMD }, false)
	end
end

function Fdc.in8(self: Fdc, port: number): number
	const offset = band(port - Fdc.BASE, 0x07)
	if offset == REG_SRA then
		return statusA(self)
	elseif offset == REG_SRB then
		return statusB(self)
	elseif offset == REG_DOR then
		return bor(self.dor, band(self.current, 0x03))
	elseif offset == REG_TDR then
		return self.tdr
	elseif offset == REG_MSR then
		return msrValue(self)
	elseif offset == REG_FIFO then
		if self.phase == "result" then
			if self.resultIndex < #self.results then
				const value = self.results[self.resultIndex + 1]
				self.resultIndex += 1
				if self.resultIndex >= #self.results then
					toCommand(self)
				end
				return band(value, 0xFF)
			end
			toCommand(self)
			return 0xFF
		elseif self.phase == "read" and self.dataBuffer then
			if self.dataPos < self.dataLength then
				const value = buffer.readu8(self.dataBuffer, self.dataPos)
				self.dataPos += 1
				if self.dataPos >= self.dataLength then
					if self.pending then
						finishTransfer(self, self.pending)
					else
						successTransfer(self, activeDrive(self))
					end
				end
				return value
			end
			return 0xFF
		end
		return 0xFF
	elseif offset == REG_DIR then
		return dirValue(self)
	end
	return 0xFF
end

-- Leaving reset (DOR bit 2, or the self-clearing DSR bit 7) raises IRQ6 and
-- leaves one "ready changed" interrupt status per drive to be sensed. The
-- drives' disk-change lines are not the controller's to touch.
local function softReset(self: Fdc)
	clearPending(self)
	self.phase = "command"
	self.senseQueue = {}
	self.seekSense = nil
	if not self.lock then
		self.config = 0
		self.precomp = 0
	end
	for _, drive in ipairs(self.drives) do
		drive.track = 0
		drive.head = 0
		drive.sector = 1
	end
	for index = 0, 3 do
		queueSense(self, bor(ST0_RDYCHG, index), 0)
	end
	raiseIrq(self)
end

function Fdc.out8(self: Fdc, port: number, value: number)
	value = band(value, 0xFF)
	const offset = band(port - Fdc.BASE, 0x07)
	if offset == REG_DOR then
		const wasReset = band(self.dor, DOR_RESET) == 0
		self.dor = value
		self.current = band(value, DOR_DRIVE_MASK)
		self.drives[1].motor = band(value, DOR_MOTOR_A) ~= 0
		self.drives[2].motor = band(value, DOR_MOTOR_B) ~= 0
		if band(value, DOR_RESET) == 0 then
			self.phase = "command"
			self.busyCounts = 0
			self.seekSense = nil
			self.irqPending = false
		elseif wasReset then
			softReset(self)
		end
	elseif offset == REG_TDR then
		self.tdr = band(value, 0x0C)
	elseif offset == REG_MSR then
		self.dsr = value
		if band(value, 0x80) ~= 0 then
			softReset(self)
		end
	elseif offset == REG_FIFO then
		if band(self.dor, DOR_RESET) == 0 then
			return
		end
		if self.phase == "command" then
			if self.paramIndex == 0 and self.command == 0 then
				self.command = value
				self.params = {}
				self.paramIndex = 0
				self.paramCount = PARAM_COUNTS[band(value, 0x1F)] or 0
				if self.paramCount == 0 then
					executeCommand(self)
				end
			else
				self.params[#self.params + 1] = value
				self.paramIndex += 1
				if self.paramIndex >= self.paramCount then
					executeCommand(self)
				end
			end
		elseif self.phase == "write" and self.dataBuffer then
			if self.dataPos < self.dataLength then
				buffer.writeu8(self.dataBuffer, self.dataPos, value)
				self.dataPos += 1
				if self.dataPos >= self.dataLength then
					completePendingWrite(self)
				end
			end
		end
	elseif offset == REG_DIR then
		self.dsr = band(self.dsr, 0xFC)
		self.dsr = bor(self.dsr, band(value, 0x03))
	end
end

function Fdc.takeIrq(self: Fdc): boolean
	if not self.irqPending then
		return false
	end
	self.irqPending = false
	return true
end

local function removeDisk(self: Fdc, index: number)
	const pending = self.pending
	if pending and pending.driveIndex == index then
		pending.diskGone = true
	end
	self.drives[index + 1].image = nil
	self:clearDriveDirty(index)
end

-- Puts a disk in the drive, in place of the one that is there. The controller
-- reads and writes `image` itself.
function Fdc.insertFloppy(self: Fdc, index: number, image: buffer, writeProtected: boolean?)
	removeDisk(self, index)
	const drive = self.drives[index + 1]
	drive.image = image
	drive.sectors = sectorsOf(image)
	drive.writeProtected = writeProtected == true
	drive.sector = 1
	drive.mediaChanged = true
end

function Fdc.ejectFloppy(self: Fdc, index: number)
	removeDisk(self, index)
end

-- The disk's contents for an image file. A 1.44 MB disk the guest formatted to
-- 720 KB fills only the first half of its buffer.
function Fdc.floppyImage(self: Fdc, index: number): string?
	const drive = self.drives[index + 1]
	const image = drive.image
	if not image then
		return nil
	end
	const size = drive.sectors * Fdc.HEADS * Fdc.CYLINDERS * Fdc.SECTOR_SIZE
	return buffer.readstring(image, 0, math.min(size, buffer.len(image)))
end

function Fdc.driveDirty(self: Fdc, index: number): boolean
	const drive = self.drives[index + 1]
	return drive ~= nil and drive.dirty
end

function Fdc.clearDriveDirty(self: Fdc, index: number)
	const drive = self.drives[index + 1]
	if drive then
		drive.dirty = false
		drive.dirtyFirstSector = nil
		drive.dirtyLastSector = nil
	end
end

return Fdc
