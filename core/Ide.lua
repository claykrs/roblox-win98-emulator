--!strict
-- Ide.lua -- primary IDE channel: ATA-2 PIO hard disk + ATAPI CD-ROM.
--
-- The controller exposes the classic task-file ports (0x1F0-0x1F7, 0x3F6)
-- with a master HDD and slave CD-ROM. Commands complete synchronously; PIO
-- data sits in a one-command buffer and IRQ14 is raised when DRQ/DRDY is ready.
-- The drive images are host-supplied buffers (core never touches the
-- filesystem).

const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift

const Ide = {}
Ide.__index = Ide

const DATA = 0x1F0
const ALT_STATUS = 0x3F6
const IRQ = 14
const IRQ_SECONDARY = 15
const BM_CMD_START = 0x01
const BM_CMD_MEMWRITE = 0x08
const BM_STATUS_ACTIVE = 0x01
const BM_STATUS_ERROR = 0x02
const BM_STATUS_INT = 0x04
const BM_STATUS_DMA_CAP = 0x20

const ST_ERR = 0x01
const ST_DRQ = 0x08
const ST_DSC = 0x10
const ST_DRDY = 0x40
const ST_BSY = 0x80

const ATA_IDENTIFY = 0xEC
const ATA_READ = 0x20
const ATA_READ_NORETRY = 0x21
const ATA_WRITE = 0x30
const ATA_WRITE_NORETRY = 0x31
const ATA_VERIFY = 0x40
const ATA_VERIFY_NORETRY = 0x41
const ATA_CHECK_POWER = 0xE5
const ATA_READ_DMA = 0xC8
const ATA_WRITE_DMA = 0xCA
const ATA_READ_DMA_EXT = 0x25
const ATA_WRITE_DMA_EXT = 0x35
const ATA_FLUSH = 0xE7
const ATA_SET_FEATURES = 0xEF
const ATA_IDENTIFY_PACKET = 0xA1
const ATA_DEVICE_RESET = 0x08
const ATA_PACKET = 0xA0
const ATA_DIAGNOSTIC = 0x90
const ATA_INIT_PARAMS = 0x91
const ATA_NOP = 0x00

const ERR_ABRT = 0x04
const ERR_IDNF = 0x10
-- Diagnostic code: device 0 passed, device 1 passed or is not present. It is
-- what the error register holds after power-on, SRST, EXECUTE DEVICE
-- DIAGNOSTIC and DEVICE RESET.
const DIAG_PASSED = 0x01

-- Default CHS translation, as IDENTIFY reports it.
const DEFAULT_HEADS = 16
const DEFAULT_SECTORS = 63

-- Largest byte count of one ATAPI PIO data block (the limit must be even).
const MAX_BYTE_COUNT = 0xFFFE

const SENSE_NOT_READY = 0x02
const SENSE_ILLEGAL_REQUEST = 0x05
const SENSE_UNIT_ATTENTION = 0x06
const ASC_PARAMETER_LENGTH = 0x1A
const ASC_INVALID_OPCODE = 0x20
const ASC_LBA_OUT_OF_RANGE = 0x21
const ASC_INVALID_FIELD = 0x24
const ASC_MEDIUM_CHANGED = 0x28
const ASC_COMMAND_SEQUENCE = 0x2C
const ASC_SAVING_UNSUPPORTED = 0x39
const ASC_MEDIUM_NOT_PRESENT = 0x3A
const ASC_MEDIA_REMOVAL_PREVENTED = 0x53
const ASC_WRONG_TRACK_MODE = 0x64
const MAX_ATAPI_SECTORS = 2048

-- An audio sector: 1/75 s of 44.1 kHz 16-bit stereo.
const RAW_SECTOR = 2352
const SECTORS_PER_COUNT = 75 / 1193182 -- per PIT input clock

-- Audio status codes of READ SUB-CHANNEL.
const AUDIO_PLAYING = 0x11
const AUDIO_PAUSED = 0x12
const AUDIO_COMPLETED = 0x13
const AUDIO_NONE = 0x15

-- Mode page 0Eh after power-on: Immed set, 75 sectors/s, channel 0 on output
-- port 0 and channel 1 on port 1, both at full volume.
const AUDIO_PAGE = { 0x04, 0, 0, 0, 0, 75, 1, 0xFF, 2, 0xFF, 0, 0, 0, 0 }
const AUDIO_PAGE_MASK = { 0, 0, 0, 0, 0, 0, 3, 0xFF, 3, 0xFF, 0, 0, 0, 0 }

-- A real device stays busy for a short period after the host hands over the
-- last word of a PIO write (committing the sector) before signalling
-- completion with DRDY + INTRQ. Guests drive the whole channel state machine
-- off that interrupt, so completing the write instantly at the last data
-- write makes the completion observable through the status register BEFORE
-- the interrupt and double-signals the event. The delay is counted in
-- advance() cycles (machine steps).
const WRITE_COMPLETION_DELAY = 200

export type Partition = {
	index: number,
	status: number,
	kind: number,
	lba: number,
	sectors: number,
}

export type Track = {
	lba: number, -- its index 1
	audio: boolean,
}

-- A CD with an explicit table of contents (core/CueSheet.lua builds one). Data
-- tracks sit in `image` at lba * 2048; `audio` holds the 2352-byte sectors from
-- `audioStart` to the end of the last audio track.
export type Disc = {
	image: buffer?,
	audio: buffer?,
	audioStart: number,
	sectors: number, -- the lead-out's LBA
	tracks: { Track },
}

-- Sound the guest plays from the CD; same shape as Sb16's Format.
export type AudioFormat = {
	source: string,
	rate: number,
	channels: number,
	bits: number,
	left: number,
	right: number,
}

export type Drive = {
	present: boolean,
	kind: string, -- "hdd" | "cdrom"
	image: buffer?,
	status: number,
	error: number,
	model: string,
	-- True while the task file still holds the power-on signature (ATAPI
	-- 0x14/0xEB in the cylinder registers); DOS ATAPI drivers detect the CD
	-- by reading it. Any register write or command hands the file to the guest.
	sig: boolean,
	-- CHS translation set by INITIALIZE DEVICE PARAMETERS (nil = default).
	heads: number?,
	sectors: number?,
	disc: Disc?, -- the CD in the drive; its data tracks are also `image`
}

export type Transfer = {
	buffer: buffer,
	pos: number,
	length: number,
	write: boolean,
	lba: number,
	-- ATAPI PIO data moves in DRQ blocks of at most `limit` bytes; the current
	-- block is [blockStart, blockEnd). Without them it is one block.
	limit: number?,
	blockStart: number?,
	blockEnd: number?,
}

-- A DMA command the drive has accepted but whose data waits for the host to
-- set the bus master's START bit.
export type DmaCommand = {
	read: boolean,
	drive: Drive,
	lba: number,
	count: number,
	data: buffer?, -- ATAPI reply or parameter list; nil for a disk command
}

export type Config = {
	hdd: buffer?,
	cdrom: (buffer | Disc)?, -- a buffer is a disc with one data track
	audioSink: ((samples: buffer, format: AudioFormat) -> ())?,
	base: number?,
	altBase: number?,
	irq: number?,
	bmBase: number?,
	mem: any?,
}

export type Ide = typeof(setmetatable(
	{} :: {
		master: Drive,
		slave: Drive,
		selected: Drive,
		selectedIndex: number,
		base: number,
		altBase: number,
		irq: number,
		bmBase: number,
		mem: any?,
		bmCmd: number,
		bmStatus: number,
		bmPrdt: number,
		lba: number,
		sectorCount: number,
		driveHead: number,
		deviceControl: number,
		transfer: Transfer?,
		packet: buffer,
		packetPos: number,
		pktCdb: boolean,
		pktData: boolean,
		-- ATAPI interrupt-reason phase: 1 = CDB accept (CoD=1), 2 = data
		-- transfer (I/O=1), 3 = command completed (CoD=1, I/O=1). 0 = idle.
		packetPhase: number,
		features: number,
		atapiDma: boolean,
		byteLimit: number,
		dmaCommand: DmaCommand?,
		irqPending: boolean,
		-- Optional host hook, called before a hard-disk read or write touches
		-- drive.image (byte offset, length), so a host can fill a lazily
		-- loaded image on demand (the Studio test streams it from localhost).
		fetchHook: ((drive: any, offset: number, length: number) -> ())?,
		lastError: number,
		senseKey: number,
		senseAsc: number,
		senseAscq: number,
		mediaLocked: boolean,
		audioSink: ((samples: buffer, format: AudioFormat) -> ())?,
		audioFormat: AudioFormat,
		audioPage: { number }, -- parameters of mode page 0Eh (routing, volume)
		audioStatus: number,
		playing: boolean,
		playLba: number, -- the sector playing now, or where play stopped
		playEnd: number,
		playDue: number, -- sectors owed by the clock
		trayOpen: boolean, -- ejected: `disc` lies in the open tray
		discChanged: boolean, -- the next command reports a UNIT ATTENTION
		insertCd: (self: Ide, disc: buffer | Disc) -> (),
		advanceAudio: (self: Ide, counts: number) -> (),
		commandCount: number,
		lastCommand: number,
		identifyCount: number,
		packetCount: number,
		dirty: boolean,
		dirtyFirstSector: number?,
		dirtyLastSector: number?,
		-- Cycles left before a pending PIO write completion goes DRDY.
		writeDoneCycles: number,
		diskDirty: (self: Ide) -> boolean,
		clearDiskDirty: (self: Ide) -> (),
		dirtySectorRange: (self: Ide) -> (number?, number?),
		in8: (self: Ide, port: number) -> number,
		out8: (self: Ide, port: number, value: number) -> (),
		in16: (self: Ide, port: number) -> number,
		out16: (self: Ide, port: number, value: number) -> (),
		bmIn8: (self: Ide, port: number) -> number,
		bmOut8: (self: Ide, port: number, value: number) -> (),
		bmIn16: (self: Ide, port: number) -> number,
		bmOut16: (self: Ide, port: number, value: number) -> (),
		bmIn32: (self: Ide, port: number) -> number,
		bmOut32: (self: Ide, port: number, value: number) -> (),
		advance: (self: Ide) -> (),
		takeIrq: (self: Ide) -> boolean,
		reset: (self: Ide) -> (),
	},
	Ide
))

local function newDrive(kind: string, image: buffer?, present: boolean): Drive
	return {
		present = present,
		kind = kind,
		image = image,
		status = if present then bor(ST_DRDY, ST_DSC) else 0,
		error = DIAG_PASSED,
		model = if kind == "hdd" then "RVPC VIRTUAL HDD" else "RVPC VIRTUAL CD",
		sig = true,
	}
end

local function asDisc(disc: buffer | Disc): Disc
	if typeof(disc) == "buffer" then
		return {
			image = disc,
			audioStart = 0,
			sectors = buffer.len(disc) // 2048,
			tracks = { { lba = 0, audio = false } },
		}
	end
	return disc :: Disc
end

-- Task-file signature bytes a device reports after reset: sector count 0x01,
-- sector number 0x01, cylinder low/high 0x14/0xEB for ATAPI, 0x00/0x00 for ATA.
local function sigRegister(drive: Drive, offset: number): number
	if drive.kind == "cdrom" then
		if offset == 4 then
			return 0x14
		elseif offset == 5 then
			return 0xEB
		end
	end
	if offset == 2 or offset == 3 then
		return 0x01
	end
	return 0x00
end

function Ide.new(config: Config?): Ide
	const cfg = (config or {}) :: Config
	local self = setmetatable({}, Ide) :: any
	self.master = newDrive("hdd", cfg.hdd, cfg.hdd ~= nil)
	const disc = if cfg.cdrom then asDisc(cfg.cdrom) else nil
	self.slave = newDrive("cdrom", if disc then disc.image else nil, disc ~= nil)
	self.slave.disc = disc
	self.selected = self.master
	self.selectedIndex = 0
	self.base = cfg.base or DATA
	self.altBase = cfg.altBase or ALT_STATUS
	self.irq = cfg.irq or IRQ
	self.bmBase = cfg.bmBase or 0xC000
	self.mem = cfg.mem
	self.bmCmd = 0
	self.bmStatus = BM_STATUS_DMA_CAP
	self.bmPrdt = 0
	self.lba = 0
	self.sectorCount = 0
	self.driveHead = 0
	self.deviceControl = 0
	self.transfer = nil
	self.packet = buffer.create(16)
	self.packetPos = 0
	self.pktCdb = false
	self.pktData = false
	self.packetPhase = 0
	self.features = 0
	self.atapiDma = false
	self.byteLimit = MAX_BYTE_COUNT
	self.dmaCommand = nil
	self.irqPending = false
	self.lastError = 0
	self.senseKey = 0
	self.senseAsc = 0
	self.senseAscq = 0
	self.mediaLocked = false
	self.audioSink = cfg.audioSink
	self.audioFormat = { source = "cd", rate = 44100, channels = 2, bits = 16, left = 1, right = 1 }
	self.audioPage = table.clone(AUDIO_PAGE)
	self.audioStatus = AUDIO_NONE
	self.playing = false
	self.playLba = 0
	self.playEnd = 0
	self.playDue = 0
	self.trayOpen = false
	self.discChanged = false
	self.commandCount = 0
	self.lastCommand = 0
	self.identifyCount = 0
	self.packetCount = 0
	self.dirty = false
	self.dirtyFirstSector = nil
	self.dirtyLastSector = nil
	self.writeDoneCycles = 0
	return self
end

local function stopAudio(self: Ide, status: number)
	self.playing = false
	self.audioStatus = status
end

-- Swaps the disc in the CD drive. The guest learns of it from the UNIT
-- ATTENTION its next command gets.
function Ide.insertCd(self: Ide, disc: buffer | Disc)
	const drive = self.slave
	assert(drive.present, "no CD drive on this channel")
	const inserted = asDisc(disc)
	drive.disc = inserted
	drive.image = inserted.image
	stopAudio(self, AUDIO_NONE)
	self.playLba = 0
	self.mediaLocked = false
	self.trayOpen = false
	self.discChanged = true
end

-- ATA SRST (device control bit 2) resets both devices on the channel. The
-- host's drive-select register and the nIEN bit are not part of the device
-- reset, so the selected drive and deviceControl are preserved by this helper.
local function softReset(self: Ide)
	self.transfer = nil
	self.packetPos = 0
	self.pktCdb = false
	self.pktData = false
	self.packetPhase = 0
	self.features = 0
	self.atapiDma = false
	self.dmaCommand = nil
	self.irqPending = false
	self.writeDoneCycles = 0
	self.master.status = if self.master.present then bor(ST_DRDY, ST_DSC) else 0
	self.slave.status = if self.slave.present then bor(ST_DRDY, ST_DSC) else 0
	self.master.error = DIAG_PASSED
	self.slave.error = DIAG_PASSED
	self.master.sig = true
	self.slave.sig = true
	self.senseKey = 0
	self.senseAsc = 0
	self.senseAscq = 0
	self.mediaLocked = false
end

function Ide.reset(self: Ide)
	self.selected = self.master
	self.selectedIndex = 0
	self.deviceControl = 0
	self.writeDoneCycles = 0
	softReset(self)
	for _, drive in { self.master, self.slave } do
		drive.heads = nil
		drive.sectors = nil
	end
	stopAudio(self, AUDIO_NONE)
	self.audioPage = table.clone(AUDIO_PAGE)
	self.bmCmd = 0
	self.bmStatus = BM_STATUS_DMA_CAP
	self.bmPrdt = 0
end

local function putWord(buf: buffer, index: number, value: number)
	buffer.writeu16(buf, index * 2, band(value, 0xFFFF))
end

local function putScsiString(buf: buffer, byteOffset: number, text: string, length: number)
	for index = 0, length - 1 do
		const byte = if index < #text then string.byte(text, index + 1) :: number else 32
		buffer.writeu8(buf, byteOffset + index, byte)
	end
end

-- ATA IDENTIFY stores the first character of each pair in the high byte of
-- the word; SCSI INQUIRY uses plain byte order.
local function putAtaString(buf: buffer, byteOffset: number, text: string, length: number)
	for index = 0, length - 1 do
		const byte = if index < #text then string.byte(text, index + 1) :: number else 32
		const wordOffset = byteOffset + math.floor(index / 2) * 2
		buffer.writeu8(buf, wordOffset + (if index % 2 == 0 then 1 else 0), byte)
	end
end

local function capacitySectors(drive: Drive, blockSize: number): number
	const image = drive.image
	if not image then
		return 0
	end
	return math.floor(buffer.len(image) / blockSize)
end

local function finalizeIdentify(out: buffer)
	-- Word 255 is the two's-complement checksum of words 0..254. Some OS
	-- drivers (including Windows 9x) validate it before trusting the rest.
	local sum = 0
	for index = 0, 254 do
		sum += buffer.readu16(out, index * 2)
	end
	putWord(out, 255, band(0x10000 - band(sum, 0xFFFF), 0xFFFF))
end

local function identify(drive: Drive): buffer
	const out = buffer.create(512)
	if drive.kind == "cdrom" then
		putWord(out, 0, 0x85C0) -- ATAPI packet device
		putWord(out, 1, 0)
		putWord(out, 49, 0x0300) -- DMA + LBA supported
		putWord(out, 53, 0x0002) -- words 54-58 (model) valid
		putWord(out, 63, 0x0007) -- multiword DMA modes 0-2
		putWord(out, 80, 0x0004) -- ATA/ATAPI-2
		putWord(out, 82, 0x0100) -- DMA
		putAtaString(out, 54, "RVPC VIRTUAL CD", 40)
		finalizeIdentify(out)
		return out
	end
	putWord(out, 0, 0x0040)
	const total = capacitySectors(drive, 512)
	-- Report a CHS geometry that matches the image size instead of the old
	-- fixed 16383/16/63 (which described an 8 GiB disk on every image). LBA28
	-- remains authoritative; CHS is only the INT13 fallback geometry.
	const heads = DEFAULT_HEADS
	const sectorsPerTrack = DEFAULT_SECTORS
	const cylinders = math.max(1, math.min(16383, math.floor(total / (heads * sectorsPerTrack))))
	putWord(out, 1, cylinders) -- cylinders
	putWord(out, 3, heads) -- heads
	putWord(out, 6, sectorsPerTrack) -- sectors/track
	putWord(out, 49, 0x0300) -- DMA + LBA
	putWord(out, 51, 0x0200) -- PIO data transfer cycle timing mode 2
	putWord(out, 53, 0x0007) -- words 54-58, 64-70 and 88 are valid
	-- Current CHS translation (words 54-58). Leaving these zero while a
	-- driver reads them makes the disk look empty: Win98's ESDI_506 then
	-- never claims it and blocks the BIOS path to the channel instead.
	const currentHeads = drive.heads or heads
	const currentSectors = drive.sectors or sectorsPerTrack
	const currentCylinders = math.max(1, math.min(16383, total // (currentHeads * currentSectors)))
	const currentCapacity = currentCylinders * currentHeads * currentSectors
	putWord(out, 54, currentCylinders)
	putWord(out, 55, currentHeads)
	putWord(out, 56, currentSectors)
	putWord(out, 57, band(currentCapacity, 0xFFFF))
	putWord(out, 58, band(rshift(currentCapacity, 16), 0xFFFF))
	putWord(out, 60, band(total, 0xFFFF))
	putWord(out, 61, band(rshift(total, 16), 0xFFFF))
	putWord(out, 63, 0x0007) -- multiword DMA modes 0-2
	putWord(out, 64, 0x0003) -- advanced PIO modes 3 and 4
	putWord(out, 65, 0x0078) -- 120 ns minimum multiword DMA cycle
	putWord(out, 66, 0x0078)
	putWord(out, 67, 0x0078) -- 120 ns minimum PIO cycle without flow control
	putWord(out, 68, 0x0078)
	putWord(out, 80, 0x0004) -- ATA-2
	putWord(out, 82, 0x4100) -- DMA + LBA
	putAtaString(out, 54, "RVPC VIRTUAL HDD", 40)
	finalizeIdentify(out)
	return out
end

local function finish(self: Ide, status: number)
	self.selected.status = status
	self.transfer = nil
	self.pktCdb = false
	self.pktData = false
	if self.packetPhase ~= 0 then
		self.packetPhase = 3
	end
	self.irqPending = true
end

local runDmaCommand: (self: Ide) -> ()

-- Start the next DRQ block of a transfer at its current position.
local function startBlock(transfer: Transfer)
	transfer.blockStart = transfer.pos
	transfer.blockEnd =
		math.min(transfer.length, transfer.pos + (transfer.limit or transfer.length))
end

-- Hand `data` to the host: by bus-master DMA for a PACKET command with the DMA
-- feature bit, else by PIO in DRQ blocks of at most `limit` bytes. Every block
-- raises INTRQ.
local function beginRead(self: Ide, data: buffer, limit: number?)
	const length = buffer.len(data)
	if length == 0 then
		finish(self, bor(ST_DRDY, ST_DSC))
		return
	end
	if self.atapiDma then
		self.atapiDma = false
		self.dmaCommand = { read = true, drive = self.selected, lba = 0, count = 0, data = data }
		runDmaCommand(self)
		return
	end
	const transfer: Transfer = {
		buffer = data,
		pos = 0,
		length = length,
		write = false,
		lba = self.lba,
		limit = limit,
	}
	startBlock(transfer)
	self.transfer = transfer
	self.selected.status = bor(ST_DRDY, ST_DSC, ST_DRQ)
	self.irqPending = true
end

local function beginWrite(self: Ide, lba: number, length: number)
	self.transfer = {
		buffer = buffer.create(length),
		pos = 0,
		length = length,
		write = true,
		lba = lba,
	}
	self.selected.status = bor(ST_DRDY, ST_DSC, ST_DRQ)
end

-- Track guest writes so a host harness can decide whether the backing image
-- needs to be persisted. The range is a conservative union: non-contiguous
-- writes are reported as one span from the first to the last touched sector.
local function markDiskDirty(self: Ide, lba: number, sectors: number)
	if sectors <= 0 then
		return
	end
	self.dirty = true
	const last = lba + sectors - 1
	if not self.dirtyFirstSector or lba < self.dirtyFirstSector then
		self.dirtyFirstSector = lba
	end
	if not self.dirtyLastSector or last > self.dirtyLastSector then
		self.dirtyLastSector = last
	end
end

local modeSelect: (self: Ide, data: buffer) -> ()

local function completeWrite(self: Ide, transfer: Transfer)
	if self.packetPhase ~= 0 then
		modeSelect(self, transfer.buffer) -- the one PACKET command that sends data
		return
	end
	-- Only the hard disk accepts writes, and it is always device 0; the host
	-- may have selected the other device since.
	const drive = self.master
	if drive.image then
		if self.fetchHook then
			self.fetchHook(drive, transfer.lba * 512, transfer.length)
		end
		buffer.copy(drive.image, transfer.lba * 512, transfer.buffer, 0, transfer.length)
		markDiskDirty(self, transfer.lba, math.floor(transfer.length / 512))
	end
	-- The device received all sector data; hold BSY for the media-commit
	-- period before signalling completion (see WRITE_COMPLETION_DELAY).
	self.transfer = nil
	self.pktCdb = false
	self.pktData = false
	self.writeDoneCycles = WRITE_COMPLETION_DELAY
	drive.status = ST_BSY
end

local function completeCommit(self: Ide)
	self.writeDoneCycles = 0
	self.master.status = bor(ST_DRDY, ST_DSC)
	self.irqPending = true
end

function Ide.diskDirty(self: Ide): boolean
	return self.dirty
end

function Ide.clearDiskDirty(self: Ide)
	self.dirty = false
	self.dirtyFirstSector = nil
	self.dirtyLastSector = nil
end

-- Inclusive sector range touched since the last clearDiskDirty(), or nil when
-- the image is clean.
function Ide.dirtySectorRange(self: Ide): (number?, number?)
	return self.dirtyFirstSector, self.dirtyLastSector
end

-- BDMA helpers. The bus-master engine walks the guest's PRDT in physical
-- memory and moves whole ATA sectors. Memory access is injected through the
-- host-owned Memory object; the IDE core never touches a filesystem.
local function memRead32(mem: any, addr: number): number
	return mem:read32(addr)
end

local function memCopyTo(mem: any, addr: number, length: number): buffer
	return mem:copyTo(addr, length)
end

local function memCopyFrom(mem: any, addr: number, data: buffer)
	mem:copyFrom(addr, data)
end

local function dmaReady(self: Ide, read: boolean): boolean
	if not self.mem or self.bmPrdt == 0 or band(self.bmCmd, BM_CMD_START) == 0 then
		return false
	end
	return (band(self.bmCmd, BM_CMD_MEMWRITE) ~= 0) == read
end

local function dmaBufferToGuest(self: Ide, data: buffer): boolean
	const mem = self.mem
	if not mem then
		return false
	end
	local address = self.bmPrdt
	local offset = 0
	const total = buffer.len(data)
	local entries = 0
	while offset < total and entries < 4096 do
		const bufferAddress = memRead32(mem, address)
		const sizeWord = memRead32(mem, address + 4)
		local count = band(sizeWord, 0xFFFE)
		if count == 0 then
			count = 0x10000
		end
		const last = band(sizeWord, 0x80000000) ~= 0
		const chunk = math.min(count, total - offset)
		if chunk == total then
			memCopyFrom(mem, bufferAddress, data)
		else
			const piece = buffer.create(chunk)
			buffer.copy(piece, 0, data, offset, chunk)
			memCopyFrom(mem, bufferAddress, piece)
		end
		offset += chunk
		address += 8
		entries += 1
		if last then
			break
		end
	end
	return offset == total
end

local function dmaGuestToBuffer(self: Ide, data: buffer): boolean
	const mem = self.mem
	if not mem then
		return false
	end
	local address = self.bmPrdt
	local offset = 0
	const total = buffer.len(data)
	local entries = 0
	while offset < total and entries < 4096 do
		const bufferAddress = memRead32(mem, address)
		const sizeWord = memRead32(mem, address + 4)
		local count = band(sizeWord, 0xFFFE)
		if count == 0 then
			count = 0x10000
		end
		const last = band(sizeWord, 0x80000000) ~= 0
		const chunk = math.min(count, total - offset)
		if chunk > 0 then
			const piece = memCopyTo(mem, bufferAddress, chunk)
			buffer.copy(data, offset, piece, 0, chunk)
			offset += chunk
		end
		address += 8
		entries += 1
		if last then
			break
		end
	end
	return offset == total
end

local function dmaFinish(self: Ide, ok: boolean)
	if ok then
		self.selected.status = bor(ST_DRDY, ST_DSC)
		self.bmStatus = bor(
			band(self.bmStatus, bit32.bnot(bor(BM_STATUS_ACTIVE, BM_STATUS_ERROR))),
			BM_STATUS_INT
		)
	else
		self.selected.error = ERR_ABRT
		self.lastError = ERR_ABRT
		self.selected.status = bor(ST_DRDY, ST_ERR)
		self.bmStatus =
			bor(band(self.bmStatus, bit32.bnot(BM_STATUS_ACTIVE)), BM_STATUS_ERROR, BM_STATUS_INT)
	end
	self.transfer = nil
	if self.packetPhase ~= 0 then
		self.packetPhase = 3
	end
	self.irqPending = true
end

local function dmaRead(self: Ide, drive: Drive, lba: number, count: number)
	const image = drive.image
	if not image then
		dmaFinish(self, false)
		return
	end
	const data = buffer.create(count * 512)
	if self.fetchHook then
		self.fetchHook(drive, lba * 512, count * 512)
	end
	buffer.copy(data, 0, image, lba * 512, count * 512)
	dmaFinish(self, dmaBufferToGuest(self, data))
end

local function dmaWrite(self: Ide, drive: Drive, lba: number, count: number)
	const image = drive.image
	if not image then
		dmaFinish(self, false)
		return
	end
	const data = buffer.create(count * 512)
	if not dmaGuestToBuffer(self, data) then
		dmaFinish(self, false)
		return
	end
	if self.fetchHook then
		self.fetchHook(drive, lba * 512, count * 512)
	end
	buffer.copy(image, lba * 512, data, 0, count * 512)
	markDiskDirty(self, lba, count)
	dmaFinish(self, true)
end

-- Drivers usually issue the DMA command first and set the bus master's START
-- bit afterwards, so a command that finds the engine stopped waits with BSY
-- set; bmOut8 runs it when START is written.
function runDmaCommand(self: Ide)
	const pending = self.dmaCommand
	if not pending then
		return
	end
	if not dmaReady(self, pending.read) then
		pending.drive.status = ST_BSY
		return
	end
	self.dmaCommand = nil
	self.bmStatus =
		bor(band(self.bmStatus, bit32.bnot(bor(BM_STATUS_ERROR, BM_STATUS_INT))), BM_STATUS_ACTIVE)
	if pending.data and not pending.read then
		if dmaGuestToBuffer(self, pending.data) then
			dmaFinish(self, true)
			modeSelect(self, pending.data)
		else
			dmaFinish(self, false)
		end
	elseif pending.data then
		dmaFinish(self, dmaBufferToGuest(self, pending.data))
	elseif pending.read then
		dmaRead(self, pending.drive, pending.lba, pending.count)
	else
		dmaWrite(self, pending.drive, pending.lba, pending.count)
	end
end

local function failCommand(self: Ide, errorCode: number)
	self.selected.error = errorCode
	self.lastError = errorCode
	self.selected.status = bor(ST_DRDY, ST_ERR)
	self.transfer = nil
	self.pktCdb = false
	self.pktData = false
	if self.packetPhase ~= 0 then
		self.packetPhase = 3
	end
	self.irqPending = true
end

local function readBE32(buf: buffer, offset: number): number
	return bor(
		lshift(buffer.readu8(buf, offset), 24),
		lshift(buffer.readu8(buf, offset + 1), 16),
		lshift(buffer.readu8(buf, offset + 2), 8),
		buffer.readu8(buf, offset + 3)
	)
end

local function readBE16(buf: buffer, offset: number): number
	return bor(lshift(buffer.readu8(buf, offset), 8), buffer.readu8(buf, offset + 1))
end

local function putBE32(buf: buffer, offset: number, value: number)
	buffer.writeu8(buf, offset, band(rshift(value, 24), 0xFF))
	buffer.writeu8(buf, offset + 1, band(rshift(value, 16), 0xFF))
	buffer.writeu8(buf, offset + 2, band(rshift(value, 8), 0xFF))
	buffer.writeu8(buf, offset + 3, band(value, 0xFF))
end

local function putBE16(buf: buffer, offset: number, value: number)
	buffer.writeu8(buf, offset, band(rshift(value, 8), 0xFF))
	buffer.writeu8(buf, offset + 1, band(value, 0xFF))
end

local function failAtapi(self: Ide, senseKey: number, asc: number, ascq: number?)
	self.senseKey = senseKey
	self.senseAsc = asc
	self.senseAscq = ascq or 0
	-- ATAPI error register: sense key in bits 7-4, ABRT in bit 2.
	failCommand(self, bor(lshift(senseKey, 4), ERR_ABRT))
end

local function atapiReply(self: Ide, data: buffer, allocation: number)
	const length = math.max(0, math.min(buffer.len(data), allocation))
	if length < buffer.len(data) then
		const sliced = buffer.create(length)
		if length > 0 then
			buffer.copy(sliced, 0, data, 0, length)
		end
		data = sliced
	end
	self.packetPhase = 2
	beginRead(self, data, self.byteLimit)
end

-- The number of the track that holds `lba`.
local function trackAt(disc: Disc, lba: number): number
	local number = 1
	for index, track in disc.tracks do
		if track.lba <= lba then
			number = index
		end
	end
	return number
end

local function atapiRange(self: Ide, lba: number, count: number): boolean
	const total = (self.selected.disc :: Disc).sectors
	if lba < 0 or count > MAX_ATAPI_SECTORS or lba >= total or lba + count > total then
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_LBA_OUT_OF_RANGE)
		return false
	end
	return true
end

-- Checks that a span is inside the disc and wholly of one kind of track.
local function atapiTrackRange(self: Ide, lba: number, count: number, audio: boolean): boolean
	if not atapiRange(self, lba, count) then
		return false
	end
	const disc = self.selected.disc :: Disc
	for track = trackAt(disc, lba), trackAt(disc, lba + count - 1) do
		if disc.tracks[track].audio ~= audio then
			failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_WRONG_TRACK_MODE)
			return false
		end
	end
	return true
end

local function atapiRead(self: Ide, lba: number, count: number)
	if count == 0 then
		finish(self, bor(ST_DRDY, ST_DSC))
		return
	end
	if not atapiTrackRange(self, lba, count, false) then
		return
	end
	-- The one laser is needed elsewhere: a data read ends audio play.
	stopAudio(self, AUDIO_NONE)
	const image = self.selected.image :: buffer
	const data = buffer.create(count * 2048)
	buffer.copy(data, 0, image, lba * 2048, count * 2048)
	self.packetPhase = 2
	beginRead(self, data, self.byteLimit)
end

local function atapiVerify(self: Ide, lba: number, count: number)
	if count == 0 or atapiRange(self, lba, count) then
		finish(self, bor(ST_DRDY, ST_DSC))
	end
end

local function msfParts(lba: number): (number, number, number)
	const frames = lba + 150
	return math.floor(frames / 75 / 60), math.floor(frames / 75) % 60, frames % 75
end

local function putMsf3(buf: buffer, offset: number, lba: number)
	const minute, second, frame = msfParts(lba)
	buffer.writeu8(buf, offset, minute)
	buffer.writeu8(buf, offset + 1, second)
	buffer.writeu8(buf, offset + 2, frame)
end

local function putTocEntry(
	buf: buffer,
	offset: number,
	control: number,
	track: number,
	lba: number,
	msf: boolean
)
	buffer.writeu8(buf, offset, 0)
	buffer.writeu8(buf, offset + 1, control)
	buffer.writeu8(buf, offset + 2, track)
	buffer.writeu8(buf, offset + 3, 0)
	if msf then
		buffer.writeu8(buf, offset + 4, 0)
		putMsf3(buf, offset + 5, lba)
	else
		putBE32(buf, offset + 4, lba)
	end
end

-- One 11-byte entry of the full TOC; `lba` nil leaves PMIN alone to carry a
-- track number.
local function putFullTocEntry(
	buf: buffer,
	offset: number,
	control: number,
	point: number,
	trackNumber: number,
	lba: number?
)
	buffer.writeu8(buf, offset, 1) -- session number
	buffer.writeu8(buf, offset + 1, control)
	buffer.writeu8(buf, offset + 3, point)
	if lba then
		putMsf3(buf, offset + 8, lba)
	else
		buffer.writeu8(buf, offset + 8, trackNumber)
	end
end

-- ADR 1 with the control nibble: 4 marks a data track.
local function trackControl(track: Track): number
	return if track.audio then 0x10 else 0x14
end

local function atapiReadToc(self: Ide, allocation: number)
	const msf = band(buffer.readu8(self.packet, 1), 0x02) ~= 0
	local format = band(buffer.readu8(self.packet, 2), 0x0F)
	if format == 0 then
		-- Legacy ATAPI put the format in the top two bits of byte 9.
		format = rshift(buffer.readu8(self.packet, 9), 6)
	end
	const startTrack = buffer.readu8(self.packet, 6)
	const disc = self.selected.disc :: Disc
	const tracks = disc.tracks
	const last = #tracks
	const lastControl = trackControl(tracks[last])
	if format == 0 then
		if startTrack > last and startTrack ~= 0xAA then
			failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_INVALID_FIELD)
			return
		end
		const first = math.max(1, startTrack)
		const count = math.max(0, last - first + 1)
		const data = buffer.create(4 + 8 * (count + 1))
		putBE16(data, 0, 2 + 8 * (count + 1))
		buffer.writeu8(data, 2, 1)
		buffer.writeu8(data, 3, last)
		for index = 1, count do
			const track = tracks[first + index - 1]
			const offset = 4 + (index - 1) * 8
			putTocEntry(data, offset, trackControl(track), first + index - 1, track.lba, msf)
		end
		putTocEntry(data, 4 + count * 8, lastControl, 0xAA, disc.sectors, msf)
		atapiReply(self, data, allocation)
	elseif format == 1 then
		const data = buffer.create(12)
		putBE16(data, 0, 10)
		buffer.writeu8(data, 2, 1) -- first complete session
		buffer.writeu8(data, 3, 1) -- last complete session
		buffer.writeu8(data, 5, trackControl(tracks[1]))
		buffer.writeu8(data, 6, 1) -- first track in last session
		if msf then
			putMsf3(data, 9, tracks[1].lba)
		else
			putBE32(data, 8, tracks[1].lba)
		end
		atapiReply(self, data, allocation)
	elseif format == 2 then
		const length = 4 + 11 * (3 + last)
		const data = buffer.create(length)
		putBE16(data, 0, length - 2)
		buffer.writeu8(data, 2, 1)
		buffer.writeu8(data, 3, 1)
		putFullTocEntry(data, 4, trackControl(tracks[1]), 0xA0, 1)
		putFullTocEntry(data, 15, lastControl, 0xA1, last)
		putFullTocEntry(data, 26, lastControl, 0xA2, 0, disc.sectors)
		for index, track in tracks do
			putFullTocEntry(data, 26 + 11 * index, trackControl(track), index, 0, track.lba)
		end
		atapiReply(self, data, allocation)
	else
		-- PMA/ATIP are not populated; return a valid empty response.
		const data = buffer.create(4)
		putBE16(data, 0, 0)
		atapiReply(self, data, allocation)
	end
end

local function makeModePage(code: number, values: { number }): buffer
	const data = buffer.create(2 + #values)
	buffer.writeu8(data, 0, code)
	buffer.writeu8(data, 1, #values)
	for index, value in ipairs(values) do
		buffer.writeu8(data, 1 + index, value)
	end
	return data
end

local function concatPages(pages: { buffer }): buffer
	local total = 0
	for _, page in ipairs(pages) do
		total += buffer.len(page)
	end
	const data = buffer.create(total)
	local offset = 0
	for _, page in ipairs(pages) do
		buffer.copy(data, offset, page, 0, buffer.len(page))
		offset += buffer.len(page)
	end
	return data
end

const MODE_PAGE_ORDER = { 0x01, 0x0E, 0x2A }
const MODE_PAGES: { [number]: { number } } = {
	[0x01] = { 0x00, 0x05, 0x00, 0x00, 0x00, 0x00 },
	-- Capabilities: plays audio, CD-DA through READ CD with an exact position,
	-- separate volume (256 levels) and mute per channel, 4x speed.
	[0x2A] = {
		0x3B,
		0x00,
		0x71,
		0x63,
		0x29,
		0x03,
		0x02,
		0xC0,
		0x01,
		0x00,
		0x02,
		0x00,
		0x02,
		0xC0,
		0x00,
		0x00,
		0x00,
		0x00,
		0x00,
		0x00,
	},
}

-- What the page control field asks for: 0 current values, 1 a mask of the
-- changeable bits, 2 defaults. Only the audio page can be changed.
local function modePageValues(self: Ide, page: number, control: number): { number }
	if page == 0x0E then
		return if control == 0
			then self.audioPage
			elseif control == 1 then AUDIO_PAGE_MASK
			else AUDIO_PAGE
	end
	return if control == 1 then table.create(#MODE_PAGES[page], 0) else MODE_PAGES[page]
end

local function modeSensePages(self: Ide, code: number, control: number): buffer?
	const pages: { buffer } = {}
	for _, page in MODE_PAGE_ORDER do
		if code == page or code == 0x3F then
			pages[#pages + 1] = makeModePage(page, modePageValues(self, page, control))
		end
	end
	return if #pages > 0 then concatPages(pages) else nil
end

local function atapiModeSense(self: Ide, ten: boolean, allocation: number)
	const control = rshift(buffer.readu8(self.packet, 2), 6)
	if control == 3 then
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_SAVING_UNSUPPORTED)
		return
	end
	const code = band(buffer.readu8(self.packet, 2), 0x3F)
	const pages = modeSensePages(self, code, control)
	if not pages then
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_INVALID_FIELD)
		return
	end
	const header = if ten then 8 else 4
	const data = buffer.create(header + buffer.len(pages))
	if ten then
		putBE16(data, 0, buffer.len(data) - 2)
	else
		buffer.writeu8(data, 0, buffer.len(data) - 1)
	end
	buffer.copy(data, header, pages, 0, buffer.len(pages))
	atapiReply(self, data, allocation)
end

-- MODE SELECT: asks the host for the parameter list.
local function atapiModeSelect(self: Ide, length: number)
	if length == 0 then
		finish(self, bor(ST_DRDY, ST_DSC))
		return
	end
	if self.atapiDma then
		self.atapiDma = false
		self.dmaCommand = {
			read = false,
			drive = self.selected,
			lba = 0,
			count = 0,
			data = buffer.create(length),
		}
		runDmaCommand(self)
		return
	end
	beginWrite(self, 0, length)
	self.irqPending = true
end

-- Takes the parameter list of a MODE SELECT. Only the audio page has anything
-- to change; the others are accepted.
function modeSelect(self: Ide, data: buffer)
	const length = buffer.len(data)
	const ten = buffer.readu8(self.packet, 0) == 0x55
	local offset = if ten then 8 else 4
	if length >= offset then
		-- Block descriptors, which a CD-ROM ignores.
		offset += if ten then readBE16(data, 6) else buffer.readu8(data, 3)
	end
	while offset + 2 <= length do
		const code = band(buffer.readu8(data, offset), 0x3F)
		const size = buffer.readu8(data, offset + 1)
		if offset + 2 + size > length then
			failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_PARAMETER_LENGTH)
			return
		end
		if code == 0x0E then
			for index = 7, math.min(size, 10) do
				self.audioPage[index] = buffer.readu8(data, offset + 1 + index)
			end
		end
		offset += 2 + size
	end
	finish(self, bor(ST_DRDY, ST_DSC))
end

local function atapiGetConfiguration(self: Ide, allocation: number)
	const startFeature = readBE16(self.packet, 2)
	if startFeature ~= 0 then
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_INVALID_FIELD)
		return
	end
	const data = buffer.create(16)
	putBE32(data, 0, 12)
	putBE16(data, 6, 0x0008) -- current profile: CD-ROM
	putBE16(data, 8, 0x0000) -- profile list feature
	buffer.writeu8(data, 10, 0x03) -- current + persistent
	buffer.writeu8(data, 11, 4)
	putBE16(data, 12, 0x0008)
	buffer.writeu8(data, 14, 0x01) -- profile is current
	atapiReply(self, data, allocation)
end

local function atapiInquiry(self: Ide, allocation: number)
	if band(buffer.readu8(self.packet, 1), 0x01) ~= 0 then
		const page = buffer.readu8(self.packet, 2)
		if page == 0 then
			const data = buffer.create(5)
			buffer.writeu8(data, 0, 0x05)
			buffer.writeu8(data, 3, 1)
			atapiReply(self, data, allocation)
		else
			failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_INVALID_FIELD)
		end
		return
	end
	const data = buffer.create(36)
	buffer.writeu8(data, 0, 0x05) -- CD-ROM
	buffer.writeu8(data, 1, 0x80) -- removable
	buffer.writeu8(data, 3, 0x21) -- ATAPI-2
	buffer.writeu8(data, 4, 31)
	putScsiString(data, 8, "RVPC", 8)
	putScsiString(data, 16, "VIRTUAL CD", 16)
	putScsiString(data, 32, "1.0", 4)
	atapiReply(self, data, allocation)
end

local function atapiReadHeader(self: Ide, allocation: number)
	const lba = readBE32(self.packet, 2)
	if not atapiRange(self, lba, 1) then
		return
	end
	const data = buffer.create(8)
	buffer.writeu8(data, 0, 0x01) -- CD-ROM mode 1
	if band(buffer.readu8(self.packet, 1), 0x02) ~= 0 then
		putMsf3(data, 5, lba)
	else
		putBE32(data, 4, lba)
	end
	atapiReply(self, data, allocation)
end

-- PLAY AUDIO of the sectors from `first` up to `last` (exclusive).
local function atapiPlay(self: Ide, first: number, last: number)
	const disc = self.selected.disc :: Disc
	if first > last then
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_INVALID_FIELD)
		return
	end
	if first < last then
		if not atapiRange(self, first, 1) then
			return
		end
		if not disc.tracks[trackAt(disc, first)].audio then
			failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_WRONG_TRACK_MODE)
			return
		end
		self.playLba = first
		self.playEnd = math.min(last, disc.sectors)
		self.playDue = 0
		self.playing = true
		self.audioStatus = AUDIO_PLAYING
	end
	finish(self, bor(ST_DRDY, ST_DSC))
end

-- An M:S:F address in the packet; FF:FF:FF is the current position.
local function packetMsf(self: Ide, offset: number): number
	const minute = buffer.readu8(self.packet, offset)
	const second = buffer.readu8(self.packet, offset + 1)
	const frame = buffer.readu8(self.packet, offset + 2)
	if minute == 0xFF and second == 0xFF and frame == 0xFF then
		return self.playLba
	end
	return (minute * 60 + second) * 75 + frame - 150
end

local function atapiPlayLba(self: Ide, count: number)
	const lba = readBE32(self.packet, 2)
	const first = if lba == 0xFFFFFFFF then self.playLba else lba
	atapiPlay(self, first, first + count)
end

local function atapiPlayTracks(self: Ide)
	const disc = self.selected.disc :: Disc
	const first = disc.tracks[buffer.readu8(self.packet, 4)]
	const after = disc.tracks[buffer.readu8(self.packet, 7) + 1]
	if not first then
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_INVALID_FIELD)
		return
	end
	atapiPlay(self, first.lba, if after then after.lba else disc.sectors)
end

local function atapiPauseResume(self: Ide)
	const resume = band(buffer.readu8(self.packet, 8), 0x01) ~= 0
	if self.audioStatus ~= AUDIO_PLAYING and self.audioStatus ~= AUDIO_PAUSED then
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_COMMAND_SEQUENCE)
		return
	end
	self.playing = resume
	self.audioStatus = if resume then AUDIO_PLAYING else AUDIO_PAUSED
	finish(self, bor(ST_DRDY, ST_DSC))
end

local function atapiReadSubChannel(self: Ide, allocation: number)
	const msf = band(buffer.readu8(self.packet, 1), 0x02) ~= 0
	const wantsQ = band(buffer.readu8(self.packet, 2), 0x40) ~= 0
	const format = buffer.readu8(self.packet, 3)
	if wantsQ and (format < 1 or format > 3) then
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_INVALID_FIELD)
		return
	end
	const data = buffer.create(if not wantsQ then 4 elseif format == 1 then 16 else 24)
	buffer.writeu8(data, 1, self.audioStatus)
	putBE16(data, 2, buffer.len(data) - 4)
	if self.audioStatus == AUDIO_COMPLETED then
		self.audioStatus = AUDIO_NONE -- completion is reported once
	end
	if wantsQ then
		buffer.writeu8(data, 4, format)
	end
	-- Formats 2 and 3 (catalogue number, ISRC) stay zero: not recorded.
	if wantsQ and format == 1 then
		const disc = self.selected.disc :: Disc
		const number = trackAt(disc, self.playLba)
		const track = disc.tracks[number]
		buffer.writeu8(data, 5, trackControl(track))
		buffer.writeu8(data, 6, number)
		buffer.writeu8(data, 7, 1) -- index
		const relative = self.playLba - track.lba
		if msf then
			putMsf3(data, 9, self.playLba)
			putMsf3(data, 13, relative - 150) -- no 2-second lead-in offset
		else
			putBE32(data, 8, self.playLba)
			putBE32(data, 12, relative)
		end
	end
	atapiReply(self, data, allocation)
end

-- READ CD: raw sectors, how a program copies an audio track. A data sector is
-- put together from the parts the flags ask for; its EDC/ECC bytes read 0.
local function atapiReadCd(self: Ide, lba: number, count: number)
	const expected = band(rshift(buffer.readu8(self.packet, 1), 2), 0x07)
	const flags = band(buffer.readu8(self.packet, 9), 0xF8)
	if band(buffer.readu8(self.packet, 10), 0x07) ~= 0 then -- sub-channel data
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_INVALID_FIELD)
		return
	end
	if count == 0 or flags == 0 then
		finish(self, bor(ST_DRDY, ST_DSC))
		return
	end
	if not atapiRange(self, lba, count) then
		return
	end
	const disc = self.selected.disc :: Disc
	const audio = disc.tracks[trackAt(disc, lba)].audio
	if (expected == 1 and not audio) or (expected > 1 and audio) then
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_WRONG_TRACK_MODE)
		return
	end
	if not atapiTrackRange(self, lba, count, audio) then
		return
	end
	stopAudio(self, AUDIO_NONE)
	local data: buffer
	if audio then
		const length = count * RAW_SECTOR
		data = buffer.create(length)
		const from = (lba - disc.audioStart) * RAW_SECTOR
		buffer.copy(data, 0, disc.audio :: buffer, from, length)
	else
		const sync = if band(flags, 0x80) ~= 0 then 12 else 0
		const header = if band(flags, 0x20) ~= 0 then 4 else 0
		const user = if band(flags, 0x10) ~= 0 then 2048 else 0
		const size = sync + header + user + (if band(flags, 0x08) ~= 0 then 288 else 0)
		data = buffer.create(count * size)
		for index = 0, count - 1 do
			local offset = index * size
			if sync > 0 then
				buffer.fill(data, offset + 1, 0xFF, 10)
				offset += sync
			end
			if header > 0 then
				const minute, second, frame = msfParts(lba + index)
				for part, value in { minute, second, frame } do
					buffer.writeu8(data, offset + part - 1, value // 10 * 16 + value % 10) -- BCD
				end
				buffer.writeu8(data, offset + 3, 1) -- mode 1
				offset += header
			end
			if user > 0 then
				const image = self.selected.image :: buffer
				buffer.copy(data, offset, image, (lba + index) * 2048, 2048)
			end
		end
	end
	self.packetPhase = 2
	beginRead(self, data, self.byteLimit)
end

-- Gain of an output port for each input channel (mode page 0Eh).
local function portGain(self: Ide, port: number): (number, number)
	const select = self.audioPage[7 + port * 2]
	const gain = self.audioPage[8 + port * 2] / 255
	return if band(select, 1) ~= 0 then gain else 0, if band(select, 2) ~= 0 then gain else 0
end

local function mix(left: number, right: number): number
	return math.clamp(math.round(left + right), -32768, 32767)
end

local function playSectors(self: Ide, sink: (buffer, AudioFormat) -> (), count: number)
	const disc = self.slave.disc :: Disc
	const audio = disc.audio
	const length = count * RAW_SECTOR
	const samples = buffer.create(length)
	const from = (self.playLba - disc.audioStart) * RAW_SECTOR
	-- A data track inside the span has no sound to give.
	if audio and from >= 0 and from + length <= buffer.len(audio) then
		buffer.copy(samples, 0, audio, from, length)
	end
	const ll, lr = portGain(self, 0)
	const rl, rr = portGain(self, 1)
	if ll ~= 1 or lr ~= 0 or rl ~= 0 or rr ~= 1 then
		for offset = 0, length - 4, 4 do
			const left = buffer.readi16(samples, offset)
			const right = buffer.readi16(samples, offset + 2)
			buffer.writei16(samples, offset, mix(left * ll, right * lr))
			buffer.writei16(samples, offset + 2, mix(left * rl, right * rr))
		end
	end
	sink(samples, self.audioFormat)
end

-- Plays the CD for `counts` PIT input clocks of guest time.
function Ide.advanceAudio(self: Ide, counts: number)
	if not self.playing then
		return
	end
	self.playDue += counts * SECTORS_PER_COUNT
	const count = math.min(math.floor(self.playDue), self.playEnd - self.playLba)
	if count > 0 then
		self.playDue -= count
		if self.audioSink then
			playSectors(self, self.audioSink, count)
		end
		self.playLba += count
	end
	if self.playLba >= self.playEnd then
		stopAudio(self, AUDIO_COMPLETED)
	end
end

-- What a drive answers without a disc: INQUIRY, MODE SELECT and SENSE, START
-- STOP UNIT, PREVENT/ALLOW MEDIUM REMOVAL, GET CONFIGURATION, SET CD SPEED.
const NO_DISC_COMMANDS: { [number]: boolean } = {
	[0x12] = true,
	[0x15] = true,
	[0x1A] = true,
	[0x1B] = true,
	[0x1E] = true,
	[0x46] = true,
	[0x55] = true,
	[0x5A] = true,
	[0xBB] = true,
}

local function atapiPacket(self: Ide)
	const drive = self.selected
	self.pktCdb = false
	self.pktData = true
	if drive.kind ~= "cdrom" then
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_INVALID_OPCODE)
		return
	end
	const savedKey = self.senseKey
	const savedAsc = self.senseAsc
	const savedAscq = self.senseAscq
	self.senseKey = 0
	self.senseAsc = 0
	self.senseAscq = 0
	const op = buffer.readu8(self.packet, 0)
	if op == 0x03 then -- REQUEST SENSE
		const allocation = buffer.readu8(self.packet, 4)
		const data = buffer.create(18)
		buffer.writeu8(data, 0, 0xF0)
		buffer.writeu8(data, 2, band(savedKey, 0x0F))
		buffer.writeu8(data, 7, 10)
		buffer.writeu8(data, 12, savedAsc)
		buffer.writeu8(data, 13, savedAscq)
		atapiReply(self, data, allocation)
		return
	end
	if (not drive.disc or self.trayOpen) and not NO_DISC_COMMANDS[op] then
		failAtapi(self, SENSE_NOT_READY, ASC_MEDIUM_NOT_PRESENT, if self.trayOpen then 2 else 1)
		return
	end
	const disc = drive.disc :: Disc -- nil only for NO_DISC_COMMANDS
	if self.discChanged and not self.trayOpen and op ~= 0x12 then
		self.discChanged = false
		failAtapi(self, SENSE_UNIT_ATTENTION, ASC_MEDIUM_CHANGED)
		return
	end
	if op == 0x00 or op == 0xBB then -- TEST UNIT READY / SET CD SPEED
		finish(self, bor(ST_DRDY, ST_DSC))
	elseif op == 0x12 then -- INQUIRY
		atapiInquiry(self, buffer.readu8(self.packet, 4))
	elseif op == 0x1A then -- MODE SENSE(6)
		atapiModeSense(self, false, buffer.readu8(self.packet, 4))
	elseif op == 0x5A then -- MODE SENSE(10)
		atapiModeSense(self, true, readBE16(self.packet, 7))
	elseif op == 0x15 then -- MODE SELECT(6)
		atapiModeSelect(self, buffer.readu8(self.packet, 4))
	elseif op == 0x55 then -- MODE SELECT(10)
		atapiModeSelect(self, readBE16(self.packet, 7))
	elseif op == 0x1B then -- START STOP UNIT
		const start = band(buffer.readu8(self.packet, 4), 0x01) ~= 0
		const loej = band(buffer.readu8(self.packet, 4), 0x02) ~= 0
		const powerCondition = band(buffer.readu8(self.packet, 4), 0xF0)
		if powerCondition == 0 and loej and not start and self.mediaLocked then
			failAtapi(self, SENSE_NOT_READY, ASC_MEDIA_REMOVAL_PREVENTED, 2)
		else
			if powerCondition == 0 and not start then
				stopAudio(self, AUDIO_NONE)
			end
			if powerCondition == 0 and loej and (self.trayOpen == true) == start then
				self.trayOpen = not start
				self.discChanged = start -- closing it loads the disc anew
			end
			finish(self, bor(ST_DRDY, ST_DSC))
		end
	elseif op == 0x1E then -- PREVENT/ALLOW MEDIUM REMOVAL
		self.mediaLocked = band(buffer.readu8(self.packet, 4), 0x01) ~= 0
		finish(self, bor(ST_DRDY, ST_DSC))
	elseif op == 0x25 then -- READ CAPACITY(10)
		const data = buffer.create(8)
		putBE32(data, 0, math.max(0, disc.sectors - 1))
		putBE32(data, 4, 2048)
		atapiReply(self, data, 8)
	elseif op == 0x28 then -- READ(10)
		atapiRead(self, readBE32(self.packet, 2), readBE16(self.packet, 7))
	elseif op == 0xA8 then -- READ(12)
		atapiRead(self, readBE32(self.packet, 2), readBE32(self.packet, 6))
	elseif op == 0x88 then -- READ(16)
		const high = readBE32(self.packet, 2)
		const low = readBE32(self.packet, 6)
		const count = readBE32(self.packet, 10)
		if high ~= 0 then
			failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_LBA_OUT_OF_RANGE)
		else
			atapiRead(self, low, count)
		end
	elseif op == 0x2F then -- VERIFY(10)
		atapiVerify(self, readBE32(self.packet, 2), readBE16(self.packet, 7))
	elseif op == 0x2B then -- SEEK(10)
		const lba = readBE32(self.packet, 2)
		if atapiRange(self, lba, 1) then
			stopAudio(self, AUDIO_NONE)
			finish(self, bor(ST_DRDY, ST_DSC))
		end
	elseif op == 0x42 then -- READ SUB-CHANNEL
		atapiReadSubChannel(self, readBE16(self.packet, 7))
	elseif op == 0x45 then -- PLAY AUDIO(10)
		atapiPlayLba(self, readBE16(self.packet, 7))
	elseif op == 0xA5 then -- PLAY AUDIO(12)
		atapiPlayLba(self, readBE32(self.packet, 6))
	elseif op == 0x47 then -- PLAY AUDIO MSF
		atapiPlay(self, packetMsf(self, 3), packetMsf(self, 6))
	elseif op == 0x48 then -- PLAY AUDIO TRACK INDEX
		atapiPlayTracks(self)
	elseif op == 0x4B then -- PAUSE / RESUME
		atapiPauseResume(self)
	elseif op == 0x4E then -- STOP PLAY / SCAN
		stopAudio(self, AUDIO_NONE)
		finish(self, bor(ST_DRDY, ST_DSC))
	elseif op == 0xBE then -- READ CD
		const count = band(readBE32(self.packet, 5), 0xFFFFFF)
		atapiReadCd(self, readBE32(self.packet, 2), count)
	elseif op == 0xB9 then -- READ CD MSF
		const first = packetMsf(self, 3)
		atapiReadCd(self, first, packetMsf(self, 6) - first)
	elseif op == 0x43 then -- READ TOC/PMA/ATIP
		atapiReadToc(self, readBE16(self.packet, 7))
	elseif op == 0x44 then -- READ HEADER
		atapiReadHeader(self, readBE16(self.packet, 7))
	elseif op == 0x46 then -- GET CONFIGURATION
		atapiGetConfiguration(self, readBE16(self.packet, 7))
	elseif op == 0x51 then -- READ DISC INFORMATION
		const allocation = readBE16(self.packet, 7)
		const data = buffer.create(34)
		buffer.writeu8(data, 1, 32)
		buffer.writeu8(data, 2, 0x0E)
		buffer.writeu8(data, 3, 1)
		buffer.writeu8(data, 4, 1)
		buffer.writeu8(data, 5, 1)
		buffer.writeu8(data, 6, #disc.tracks)
		buffer.writeu8(data, 7, 0x20)
		atapiReply(self, data, allocation)
	else
		failAtapi(self, SENSE_ILLEGAL_REQUEST, ASC_INVALID_OPCODE)
	end
end

-- ATAPI PACKET normally carries 12-byte CDBs; READ(16) is the one command
-- that needs the 16-byte packet form.
local function packetReady(self: Ide): boolean
	if self.packetPos >= 16 then
		return true
	end
	return self.packetPos == 12 and buffer.readu8(self.packet, 0) ~= 0x88
end

type MediaCommand = { kind: "read" | "write" | "verify", dma: boolean }

const TRANSFER_COMMANDS: { [number]: MediaCommand } = {
	[ATA_READ] = { kind = "read", dma = false },
	[ATA_READ_NORETRY] = { kind = "read", dma = false },
	[ATA_READ_DMA] = { kind = "read", dma = true },
	[ATA_READ_DMA_EXT] = { kind = "read", dma = true },
	[ATA_WRITE] = { kind = "write", dma = false },
	[ATA_WRITE_NORETRY] = { kind = "write", dma = false },
	[ATA_WRITE_DMA] = { kind = "write", dma = true },
	[ATA_WRITE_DMA_EXT] = { kind = "write", dma = true },
	[ATA_VERIFY] = { kind = "verify", dma = false },
	[ATA_VERIFY_NORETRY] = { kind = "verify", dma = false },
}

-- First sector a media command addresses: the LBA registers when the drive/head
-- register's L bit is set, else cylinder/head/sector in the current
-- translation. nil when the CHS address does not exist.
local function startSector(self: Ide, drive: Drive): number?
	if band(self.driveHead, 0x40) ~= 0 then
		return self.lba
	end
	const heads = drive.heads or DEFAULT_HEADS
	const sectors = drive.sectors or DEFAULT_SECTORS
	const head = band(self.driveHead, 0x0F)
	const sector = band(self.lba, 0xFF)
	if head >= heads or sector == 0 or sector > sectors then
		return nil
	end
	return (band(rshift(self.lba, 8), 0xFFFF) * heads + head) * sectors + sector - 1
end

-- READ / WRITE / READ VERIFY SECTORS and the DMA forms.
local function mediaCommand(self: Ide, drive: Drive, op: MediaCommand)
	const image = drive.image
	if drive.kind ~= "hdd" or not image or (op.dma and not self.mem) then
		failCommand(self, ERR_ABRT)
		return
	end
	const lba = startSector(self, drive)
	if lba == nil then
		failCommand(self, ERR_IDNF)
		return
	end
	const count = if self.sectorCount == 0 then 256 else self.sectorCount
	if lba + count > capacitySectors(drive, 512) then
		failCommand(self, ERR_ABRT)
		return
	end
	if op.kind == "verify" then
		finish(self, bor(ST_DRDY, ST_DSC))
	elseif op.dma then
		self.dmaCommand = { read = op.kind == "read", drive = drive, lba = lba, count = count }
		runDmaCommand(self)
	elseif op.kind == "read" then
		const data = buffer.create(count * 512)
		if self.fetchHook then
			self.fetchHook(drive, lba * 512, count * 512)
		end
		buffer.copy(data, 0, image, lba * 512, count * 512)
		beginRead(self, data, 512) -- one interrupt per sector
	else
		-- The first DRQ of a PIO write is polled for; interrupts follow each
		-- sector written.
		beginWrite(self, lba, count * 512)
	end
end

local function command(self: Ide, cmd: number)
	-- A guest should not issue commands while the device is busy committing a
	-- write; if it does, the commit completes immediately first.
	if self.writeDoneCycles > 0 then
		completeCommit(self)
	end
	self.commandCount += 1
	self.lastCommand = cmd
	self.packetPhase = 0
	const drive = self.selected
	if not drive.present then
		-- Unreachable through Ide.out8 (empty positions swallow command
		-- writes), but keep the position inert if a command ever lands here:
		-- no device means no status change, no error register and no IRQ.
		self.transfer = nil
		self.irqPending = false
		return
	end
	self.transfer = nil
	self.dmaCommand = nil
	self.atapiDma = false
	drive.error = 0
	drive.sig = false
	self.lastError = 0
	if cmd == ATA_IDENTIFY then
		self.identifyCount += 1
		if drive.kind ~= "hdd" then
			failCommand(self, ERR_ABRT)
			-- ATAPI devices keep the reset signature (0x14/0xEB in the
			-- cylinder registers) after an aborted IDENTIFY DEVICE. DOS
			-- ATAPI probes use ABRT + this signature pair to distinguish a
			-- CD-ROM from an ATA disk.
			if drive.kind == "cdrom" then
				drive.sig = true
			end
			return
		end
		beginRead(self, identify(drive))
	elseif cmd == ATA_IDENTIFY_PACKET then
		self.identifyCount += 1
		if drive.kind ~= "cdrom" then
			failCommand(self, ERR_ABRT)
			return
		end
		beginRead(self, identify(drive))
	elseif TRANSFER_COMMANDS[cmd] then
		mediaCommand(self, drive, TRANSFER_COMMANDS[cmd])
	elseif cmd == ATA_PACKET then
		self.packetCount += 1
		if drive.kind ~= "cdrom" then
			failCommand(self, ERR_ABRT)
			return
		end
		self.packetPos = 0
		self.pktCdb = true
		self.pktData = false
		self.packetPhase = 1
		self.atapiDma = band(self.features, 0x01) ~= 0 and self.mem ~= nil
		-- The cylinder registers hold the byte count limit of one PIO data
		-- block. 0 and FFFFh stand for the maximum; an odd limit rounds down.
		const limit = band(rshift(self.lba, 8), MAX_BYTE_COUNT)
		self.byteLimit = if limit == 0 then MAX_BYTE_COUNT else limit
		drive.status = bor(ST_DRDY, ST_DSC, ST_DRQ)
	elseif
		cmd == ATA_FLUSH
		or cmd == ATA_SET_FEATURES
		or cmd == ATA_NOP
		or (cmd >= 0xE0 and cmd <= 0xE3) -- STANDBY / IDLE (IMMEDIATE)
		or (drive.kind == "hdd" and (band(cmd, 0xF0) == 0x10 or band(cmd, 0xF0) == 0x70))
	then
		-- 1xh RECALIBRATE and 7xh SEEK only move the (absent) heads.
		finish(self, bor(ST_DRDY, ST_DSC))
	elseif cmd == ATA_CHECK_POWER then
		self.sectorCount = 0xFF -- active or idle
		finish(self, bor(ST_DRDY, ST_DSC))
	elseif cmd == ATA_INIT_PARAMS then
		if self.sectorCount == 0 then
			failCommand(self, ERR_ABRT)
			return
		end
		drive.heads = band(self.driveHead, 0x0F) + 1
		drive.sectors = self.sectorCount
		finish(self, bor(ST_DRDY, ST_DSC))
	elseif cmd == ATA_DIAGNOSTIC then
		-- Both devices run it and reload their signatures.
		self.master.error = DIAG_PASSED
		self.slave.error = DIAG_PASSED
		self.master.sig = true
		self.slave.sig = true
		finish(self, bor(ST_DRDY, ST_DSC))
	elseif cmd == ATA_DEVICE_RESET then
		-- DEVICE RESET reloads the selected device's power-on signature into
		-- the task file. ATAPI detection in DOS drivers reads 0x14/0xEB out of
		-- the cylinder registers right after issuing it.
		drive.sig = true
		drive.error = DIAG_PASSED
		-- DEVICE RESET asserts INTRQ when the device is ready again.
		finish(self, bor(ST_DRDY, ST_DSC))
	else
		failCommand(self, ERR_ABRT)
	end
end

-- The host drained the current DRQ block: offer the next one, or complete.
local function endBlock(self: Ide, transfer: Transfer)
	if transfer.pos >= transfer.length then
		-- PACKET completion interrupts; an ATA PIO read ends silently, its last
		-- interrupt was the one that announced the last sector.
		const pendingIrq = self.irqPending or self.packetPhase ~= 0
		finish(self, bor(ST_DRDY, ST_DSC))
		self.irqPending = pendingIrq
	else
		startBlock(transfer)
		self.irqPending = true
	end
end

local function readDataByte(self: Ide): number
	const transfer = self.transfer
	if not transfer or transfer.write then
		return 0xFF
	end
	const value = buffer.readu8(transfer.buffer, transfer.pos)
	transfer.pos += 1
	if transfer.pos >= (transfer.blockEnd or transfer.length) then
		endBlock(self, transfer)
	end
	return value
end

local function readDataWord(self: Ide): number
	const transfer = self.transfer
	if not transfer or transfer.write then
		return 0xFFFF
	end
	const pos = transfer.pos
	const blockEnd = transfer.blockEnd or transfer.length
	if pos + 1 == blockEnd then
		-- An odd byte count ends in a word whose high byte is padding.
		return readDataByte(self)
	end
	const value = buffer.readu16(transfer.buffer, pos)
	transfer.pos = pos + 2
	if pos + 2 >= blockEnd then
		endBlock(self, transfer)
	end
	return value
end

local function writeDataByte(self: Ide, value: number)
	const transfer = self.transfer
	if not transfer or not transfer.write or transfer.pos >= transfer.length then
		return
	end
	buffer.writeu8(transfer.buffer, transfer.pos, band(value, 0xFF))
	transfer.pos += 1
	if transfer.pos >= transfer.length then
		completeWrite(self, transfer)
	elseif transfer.pos % 512 == 0 then
		self.irqPending = true -- ready for the next sector
	end
end

local function writeDataWord(self: Ide, value: number)
	const transfer = self.transfer
	if not transfer or not transfer.write or transfer.pos + 1 >= transfer.length then
		return
	end
	buffer.writeu16(transfer.buffer, transfer.pos, band(value, 0xFFFF))
	transfer.pos += 2
	if transfer.pos >= transfer.length then
		completeWrite(self, transfer)
	elseif transfer.pos % 512 == 0 then
		self.irqPending = true
	end
end

function Ide.out8(self: Ide, port: number, value: number)
	value = band(value, 0xFF)
	const offset = port - self.base
	if port == self.altBase then
		-- SRST is level-sensitive but the device reset occurs on the 0->1
		-- transition. Clear any stale ERR/DRQ and reload both signatures;
		-- the host's selected drive and nIEN bit survive the reset.
		if band(value, 0x04) ~= 0 and band(self.deviceControl, 0x04) == 0 then
			softReset(self)
		end
		self.deviceControl = value
		return
	end
	if offset == 6 then
		self.driveHead = value
		self.selectedIndex = if band(value, 0x10) ~= 0 then 1 else 0
		self.selected = if self.selectedIndex == 0 then self.master else self.slave
		if band(value, 0x40) ~= 0 then
			self.lba = bor(band(self.lba, 0x00FFFFFF), lshift(band(value, 0x0F), 24))
		end
		return
	end
	-- With no device at the selected position, commands and data are lost on
	-- the floating bus: nothing runs and no IRQ is raised. Answering as a live
	-- controller that rejects commands makes drivers probe phantom devices on
	-- empty channels. The registers in between are written to both devices of
	-- the cable at once, so the other one, if there is one, still gets them:
	-- Windows 98 sets up a read while the absent slave is selected and selects
	-- the master last.
	if not self.selected.present then
		const other = if self.selected == self.master then self.slave else self.master
		if not other.present or offset == 0 or offset == 7 then
			return
		end
	end
	if offset == 0 then
		if self.transfer and self.transfer.write then
			writeDataByte(self, value)
		elseif
			not self.transfer
			and self.packetPos < 16
			and band(self.selected.status, ST_DRQ) ~= 0
		then
			buffer.writeu8(self.packet, self.packetPos, value)
			self.packetPos += 1
			if packetReady(self) then
				atapiPacket(self)
			end
		end
	elseif offset == 1 then
		self.features = value
		self.selected.sig = false
	elseif offset == 2 then
		self.sectorCount = value
		self.selected.sig = false
	elseif offset == 3 then
		self.lba = bor(band(self.lba, 0xFFFFF00), value)
		self.selected.sig = false
	elseif offset == 4 then
		self.lba = bor(band(self.lba, 0xFFFF00FF), lshift(value, 8))
		self.selected.sig = false
	elseif offset == 5 then
		self.lba = bor(band(self.lba, 0xFF00FFFF), lshift(value, 16))
		self.selected.sig = false
	elseif offset == 7 then
		command(self, value)
	end
end

-- Byte count of the current data block, as the cylinder registers report it.
local function blockLength(transfer: Transfer): number
	return (transfer.blockEnd or transfer.length) - (transfer.blockStart or transfer.pos)
end

function Ide.in8(self: Ide, port: number): number
	-- An unpopulated device position leaves the task file floating: the whole
	-- register file (status, error, interrupt reason, signatures, data) reads
	-- as 0xFF, the way an empty ISA/PCI IDE bus does. Drivers treat any 0xFF
	-- status as "nothing here" and skip the position; answering with a live
	-- controller's 0x00/0x41 makes them probe phantom devices.
	if not self.selected.present then
		-- ATA: when device 1 is absent, device 0 answers its status (and
		-- alternate status) with 00h, so BSY reads clear. Floating 0xFF here
		-- made SeaBIOS wait out BSY after probing the empty slave and fail
		-- "could not read the boot disk" on a hard disk with no CD-ROM slave.
		-- Nothing answers for an absent device 0, but the host's pull-down on
		-- DD7 keeps BSY clear: 7Fh. With 00h Windows 98 took a CD-ROM alone as
		-- the slave for two drives and waited for the missing one's IDENTIFY;
		-- with FFh SeaBIOS waited out BSY.
		const other = if self.selected == self.master then self.slave else self.master
		if other.present and (port == self.base + 7 or port == self.altBase) then
			return if other == self.master then 0x00 else 0x7F
		end
		return 0xFF
	end
	const offset = port - self.base
	if offset == 0 then
		return readDataByte(self)
	elseif offset == 1 then
		return self.selected.error
	elseif offset == 2 then
		if self.selected.sig then
			return sigRegister(self.selected, 2)
		end
		-- During packet transfers the sector-count register is the interrupt
		-- reason: REL bit 2, I/O bit 1, CoD bit 0. CDB delivery is CoD=1,
		-- data-to-host is I/O=1, and command completion is CoD=1 with I/O=1.
		if self.pktCdb then
			return 0x01
		end
		if self.pktData and self.transfer ~= nil then
			return if self.transfer.write then 0x00 else 0x02
		end
		if self.packetPhase == 3 then
			return 0x03
		end
		return self.sectorCount
	elseif offset == 3 then
		if self.selected.sig then
			return sigRegister(self.selected, 3)
		end
		return band(self.lba, 0xFF)
	elseif offset == 4 then
		if self.selected.sig then
			return sigRegister(self.selected, 4)
		end
		-- Packet phases report the byte count of the current block in the
		-- cylinder registers; the CDB block is 12 bytes.
		if self.pktCdb then
			return 0x0C
		end
		if self.pktData and self.transfer ~= nil then
			return band(blockLength(self.transfer), 0xFF)
		end
		return band(rshift(self.lba, 8), 0xFF)
	elseif offset == 5 then
		if self.selected.sig then
			return sigRegister(self.selected, 5)
		end
		if self.pktCdb then
			return 0x00
		end
		if self.pktData and self.transfer ~= nil then
			return band(rshift(blockLength(self.transfer), 8), 0xFF)
		end
		return band(rshift(self.lba, 16), 0xFF)
	elseif offset == 6 then
		return self.driveHead
	elseif offset == 7 or port == self.altBase then
		-- Reading the Status register (not Alternate Status) clears INTRQ: a
		-- polled command (SeaBIOS runs with nIEN set) must not leave a stale
		-- interrupt that fires when the guest later enables the line.
		if port ~= self.altBase and band(self.deviceControl, 0x02) ~= 0 then
			self.irqPending = false
		end
		return self.selected.status
	end
	return 0xFF
end

function Ide.in16(self: Ide, port: number): number
	if port == self.base then
		return readDataWord(self)
	end
	return bor(self:in8(port), lshift(self:in8(port + 1), 8))
end

-- `bytes` at the data port at once, straight between the current block and
-- `ram` at `at`, as that many words or dwords (`size`) would move. Returns the
-- bytes moved: at most up to the end of the block or, on a write, the sector.
function Ide.block(
	self: Ide,
	input: boolean,
	ram: buffer,
	at: number,
	bytes: number,
	size: number
): number
	const transfer = self.transfer
	if not transfer or transfer.write == input then
		return 0
	end
	const pos = transfer.pos
	const stop = if input
		then transfer.blockEnd or transfer.length
		else math.min((pos // 512 + 1) * 512, transfer.length)
	const count = math.min(bytes, stop - pos) // size * size
	if count <= 0 then
		return 0
	end
	transfer.pos = pos + count
	if input then
		buffer.copy(ram, at, transfer.buffer, pos, count)
		if transfer.pos >= stop then
			endBlock(self, transfer)
		end
	else
		buffer.copy(transfer.buffer, pos, ram, at, count)
		if transfer.pos >= transfer.length then
			completeWrite(self, transfer)
		elseif transfer.pos >= stop then
			self.irqPending = true
		end
	end
	return count
end

function Ide.out16(self: Ide, port: number, value: number)
	if port == self.base then
		if self.transfer and self.transfer.write then
			writeDataWord(self, value)
		elseif
			not self.transfer
			and self.packetPos + 1 < 16
			and band(self.selected.status, ST_DRQ) ~= 0
		then
			buffer.writeu16(self.packet, self.packetPos, band(value, 0xFFFF))
			self.packetPos += 2
			if packetReady(self) then
				atapiPacket(self)
			end
		end
		return
	end
	self:out8(port, band(value, 0xFF))
	self:out8(port + 1, band(rshift(value, 8), 0xFF))
end

function Ide.bmIn8(self: Ide, port: number): number
	const offset = port - self.bmBase
	if offset == 0 then
		return self.bmCmd
	elseif offset == 2 then
		return self.bmStatus
	elseif offset >= 4 and offset <= 7 then
		return band(rshift(self.bmPrdt, (offset - 4) * 8), 0xFF)
	end
	return 0
end

function Ide.bmOut8(self: Ide, port: number, value: number)
	value = band(value, 0xFF)
	const offset = port - self.bmBase
	if offset == 0 then
		self.bmCmd = band(value, 0x09)
		if band(value, BM_CMD_START) == 0 then
			self.bmStatus = band(self.bmStatus, bit32.bnot(BM_STATUS_ACTIVE))
		else
			runDmaCommand(self)
		end
	elseif offset == 1 then
		-- Reserved.
	elseif offset == 2 then
		-- Writing 1 clears interrupt/error; command/capability bits survive.
		self.bmStatus = band(self.bmStatus, bit32.bnot(band(value, 0x06)))
	elseif offset >= 4 and offset <= 7 then
		const shift = (offset - 4) * 8
		const mask = lshift(0xFF, shift)
		self.bmPrdt =
			band(bor(band(self.bmPrdt, bit32.bnot(mask)), lshift(value, shift)), 0xFFFFFFFC)
	end
end

function Ide.bmIn16(self: Ide, port: number): number
	const offset = port - self.bmBase
	if offset == 0 then
		return self.bmCmd
	elseif offset == 2 then
		return self.bmStatus
	elseif offset >= 4 and offset <= 7 then
		return bor(self:bmIn8(port), lshift(self:bmIn8(port + 1), 8))
	end
	return 0xFFFF
end

function Ide.bmOut16(self: Ide, port: number, value: number)
	const offset = port - self.bmBase
	if offset == 0 then
		self:bmOut8(port, band(value, 0xFF))
		self:bmOut8(port + 2, band(rshift(value, 16), 0xFF))
		return
	end
	self:bmOut8(port, band(value, 0xFF))
	self:bmOut8(port + 1, band(rshift(value, 8), 0xFF))
end

function Ide.bmIn32(self: Ide, port: number): number
	const offset = port - self.bmBase
	if offset == 0 then
		return bor(self.bmCmd, lshift(self.bmStatus, 16))
	elseif offset == 4 then
		return self.bmPrdt
	end
	return 0xFFFFFFFF
end

function Ide.bmOut32(self: Ide, port: number, value: number)
	const offset = port - self.bmBase
	if offset == 0 then
		self:bmOut8(port, band(value, 0xFF))
		self:bmOut8(port + 2, band(rshift(value, 16), 0xFF))
	elseif offset == 4 then
		self.bmPrdt = band(value, 0xFFFFFFFC)
	end
end

-- One machine step: retires the pending PIO write completion when its media
-- commit period has elapsed. The host sees BSY until then and DRDY + INTRQ
-- after, matching the timing real drivers sequence their state machine on.
function Ide.advance(self: Ide)
	if self.writeDoneCycles > 0 then
		self.writeDoneCycles -= 1
		if self.writeDoneCycles == 0 then
			completeCommit(self)
		end
	end
end

function Ide.takeIrq(self: Ide): boolean
	if not self.irqPending then
		return false
	end
	if band(self.deviceControl, 0x02) ~= 0 then
		return false
	end
	self.irqPending = false
	-- PIIX: the bus-master interrupt-status bit follows every IDE interrupt,
	-- PIO ones included; Win9x's IDE driver tests it to claim the IRQ.
	self.bmStatus = bor(self.bmStatus, BM_STATUS_INT)
	return true
end

-- Parse the four primary MBR partition entries. SeaBIOS normally does this
-- itself; the helper is also used by tests and the host disk UI.
function Ide.parseMbr(image: buffer): { Partition }
	local partitions: { Partition } = {}
	if buffer.len(image) < 512 or buffer.readu16(image, 510) ~= 0xAA55 then
		return partitions
	end
	for index = 0, 3 do
		const offset = 446 + index * 16
		const kind = buffer.readu8(image, offset + 4)
		const lba = buffer.readu32(image, offset + 8)
		const sectors = buffer.readu32(image, offset + 12)
		if kind ~= 0 and sectors ~= 0 then
			partitions[#partitions + 1] = {
				index = index,
				status = buffer.readu8(image, offset),
				kind = kind,
				lba = lba,
				sectors = sectors,
			}
		end
	end
	return partitions
end

-- Return the active (status 0x80) primary partition, or nil when the MBR has
-- no boot flag. SeaBIOS does its own MBR scan; this mirrors it for tests and
-- the host disk UI.
function Ide.findBootPartition(image: buffer): Partition?
	for _, partition in ipairs(Ide.parseMbr(image)) do
		if partition.status == 0x80 then
			return partition
		end
	end
	return nil
end

Ide.IRQ = IRQ
Ide.IRQ_SECONDARY = IRQ_SECONDARY

return Ide
