--!strict
-- Cirrus.lua -- Cirrus Logic CL-GD5446 extensions on top of core/Vga.lua.
--
-- Modelled on QEMU's hw/display/cirrus_vga.c. Cirrus.new(vga) keeps the card's
-- extended state in vga.cirrus and installs per-instance overrides of the Vga
-- port and memory handlers, so a stdvga machine never runs any of this code.
-- Standard VGA registers (SR0-4, GR0-8, CR0-18) still go to the Vga model;
-- extended display modes (SR7 bit 0) are presented through the same "vbe"
-- frame path the Bochs DISPI modes use, with vga.vbeFramebuffer as the 4 MiB
-- VRAM.
--
-- PCI layout (QEMU): BAR0 is a 32 MiB prefetchable window with the linear VRAM
-- at offset 0 and the CPU-to-video blit source window at +16 MiB; BAR1 is a
-- 4 KiB MMIO window (offsets 0-1F alias ports 3C0-3DF, 100+ the blit
-- registers). Offsets of 4 and 8 MiB swap the bytes of each word or dword, and
-- 12 MiB is the video aperture. Not modelled: byte swapping in the blit source
-- window, the B8000 MMIO alias (SR17 bit 2 with bit 6 clear) and chain-4/planar
-- VGA modes sharing VRAM with the extended modes.
--
-- BitBLT runs in core/CirrusBlt.lua: startBlit() hands it the GR20-35 state,
-- and feedBlitSource() passes on CPU writes to a system-memory blit source.
-- core/CirrusVideo.lua draws the video window (CR31-CR5E).

const CirrusBlt = require("./CirrusBlt")
const CirrusVideo = require("./CirrusVideo")

const band, bor, bxor, lshift, rshift, bnot =
	bit32.band, bit32.bor, bit32.bxor, bit32.lshift, bit32.rshift, bit32.bnot

const Cirrus = {}
Cirrus.__index = Cirrus

const VRAM_SIZE = 0x400000
const ADDR_MASK = VRAM_SIZE - 1
-- Memory-mapped blit registers in the last 256 bytes of the LFB (SR17 0x44).
const LINEAR_MMIO_MASK = VRAM_SIZE - 256
const BAR0_SIZE = 0x2000000
const BAR1_SIZE = 0x1000
const BLIT_WINDOW = 0x1000000
const VIDEO_APERTURE = 0xC00000
const DEVICE_ID = 0xB8 -- CL-GD5446, also CR27
const VENDOR_ID = 0x1013
const CURSOR_AREA = VRAM_SIZE - 16 * 1024

const BLT_BUSY = 0x01
const BLT_START = 0x02
const BLT_RESET = 0x04
const BLT_FIFOUSED = 0x10
const BLT_AUTOSTART = 0x80

Cirrus.VENDOR_ID = VENDOR_ID
Cirrus.DEVICE_ID = DEVICE_ID
Cirrus.VRAM_SIZE = VRAM_SIZE
Cirrus.BAR0_SIZE = BAR0_SIZE
Cirrus.BAR1_SIZE = BAR1_SIZE

-- MMIO blit register offsets (relative to BAR1+0x100 or LFB+0x3FFF00) -> GR
-- index. Offsets 0x00 and 0x04 are the shadow GR0/GR1 colour bytes.
const MMIO_TO_GR: { [number]: number } = {
	[0x01] = 0x10,
	[0x02] = 0x12,
	[0x03] = 0x14,
	[0x05] = 0x11,
	[0x06] = 0x13,
	[0x07] = 0x15,
	[0x08] = 0x20,
	[0x09] = 0x21,
	[0x0A] = 0x22,
	[0x0B] = 0x23,
	[0x0C] = 0x24,
	[0x0D] = 0x25,
	[0x0E] = 0x26,
	[0x0F] = 0x27,
	[0x10] = 0x28,
	[0x11] = 0x29,
	[0x12] = 0x2A,
	[0x14] = 0x2C,
	[0x15] = 0x2D,
	[0x16] = 0x2E,
	[0x17] = 0x2F,
	[0x18] = 0x30,
	[0x1A] = 0x32,
	[0x1B] = 0x33,
	[0x1C] = 0x34,
	[0x1D] = 0x35,
	[0x20] = 0x38,
	[0x21] = 0x39,
	[0x40] = 0x31,
}

export type BlitRegs = {
	width: number,
	height: number,
	dstPitch: number,
	srcPitch: number,
	dstAddr: number,
	srcAddr: number,
	mode: number,
	modeExt: number,
	rop: number,
	fgColor: number,
	bgColor: number,
	transColor: number,
	dstLeftClip: number,
}

export type Cirrus = typeof(setmetatable(
	{} :: {
		-- the owning Vga instance; any at the device seam like other modules
		vga: any,
		sr: { number },
		gr: { number },
		cr: { number },
		srIndex: number,
		grIndex: number,
		crIndex: number,
		shadowGr0: number,
		shadowGr1: number,
		hiddenDac: number,
		hiddenDacLock: number,
		hiddenPalette: buffer,
		bankBase: { number },
		bankLimit: { number },
		bar0: number,
		bar1: number,
		cursorX: number,
		cursorY: number,
		blitSourceActive: boolean,
		blitSource: any?, -- CirrusBlt.CpuSource while a CPU-to-video blit runs
		blitDirtyStart: number,
		blitDirtyLength: number,
		blitDirtyRows: number,
		blitDirtyPitch: number,
		blitCount: number,
		displayKey: string,
		-- VRAM range the video window shows, empty while it is off
		videoStart: number,
		videoEnd: number,
	},
	Cirrus
))

local function scaledOffset(self: Cirrus, offset: number): number
	const gr0b = self.gr[0x0B]
	if band(gr0b, 0x14) == 0x14 then
		offset = lshift(offset, 4)
	elseif band(gr0b, 0x02) ~= 0 then
		offset = lshift(offset, 3)
	end
	return band(offset, ADDR_MASK)
end

-- --------------------------------------------------------------- construction

function Cirrus.new(vga: any): Cirrus
	const self = setmetatable({}, Cirrus) :: any
	self.vga = vga
	self.sr = table.create(0x20, 0) :: { number }
	self.gr = table.create(0x40, 0) :: { number }
	self.cr = table.create(0x60, 0) :: { number }
	self.sr[0] = 0
	self.gr[0] = 0
	self.cr[0] = 0
	-- QEMU cirrus_reset for the 5446: locked extensions, 4 MiB 64-bit memory
	-- configuration, PCI bus type.
	self.sr[0x06] = 0x0F
	self.sr[0x0F] = 0x98
	self.sr[0x15] = 0x04
	self.sr[0x17] = 0x20
	self.sr[0x1F] = 0x2D
	self.gr[0x18] = 0x0F
	self.cr[0x27] = DEVICE_ID
	self.srIndex = 0
	self.grIndex = 0
	self.crIndex = 0
	self.shadowGr0 = 0
	self.shadowGr1 = 0
	self.hiddenDac = 0
	self.hiddenDacLock = 5
	self.hiddenPalette = buffer.create(16 * 3)
	self.bankBase = { 0, 0 }
	self.bankLimit = { 0, 0 }
	self.bar0 = 0xE0000000
	self.bar1 = 0xE2000000
	self.cursorX = 0
	self.cursorY = 0
	self.blitSourceActive = false
	self.blitSource = nil
	self.blitDirtyStart = 0
	self.blitDirtyLength = 0
	self.blitDirtyRows = 0
	self.blitDirtyPitch = 0
	self.blitCount = 0
	self.displayKey = ""
	self.videoStart = 0
	self.videoEnd = 0
	self:updateBank(0)
	self:updateBank(1)
	vga.cirrus = self
	Cirrus.install(vga)
	return self
end

-- Per-instance overrides of the Vga entry points. The base methods come from
-- the Vga metatable, so the stdvga class is untouched.
function Cirrus.install(vga: any)
	const base = getmetatable(vga).__index
	const baseIn8, baseOut8 = base.in8, base.out8
	const baseRead8, baseWrite8 = base.read8, base.write8
	const baseIn16, baseOut16 = base.in16, base.out16
	vga.in8 = function(v: any, port: number): number
		return v.cirrus:portIn(port, baseIn8)
	end
	vga.out8 = function(v: any, port: number, value: number)
		v.cirrus:portOut(port, value, baseOut8)
	end
	vga.in16 = function(v: any, port: number): number
		if port == 0x1CE or port == 0x1CF then
			return 0xFFFF -- no Bochs DISPI on this card
		end
		return baseIn16(v, port)
	end
	vga.out16 = function(v: any, port: number, value: number)
		if port == 0x1CE or port == 0x1CF then
			return
		end
		baseOut16(v, port, value)
	end
	vga.read8 = function(v: any, addr: number): number
		return v.cirrus:memRead8(addr, baseRead8)
	end
	vga.write8 = function(v: any, addr: number, value: number)
		v.cirrus:memWrite8(addr, value, baseWrite8)
	end
	vga.read16 = function(v: any, addr: number): number
		return v.cirrus:memRead16(addr)
	end
	vga.write16 = function(v: any, addr: number, value: number)
		v.cirrus:memWrite16(addr, value)
	end
	vga.direct = function(v: any, addr: number, length: number, write: boolean): (number, buffer)
		const c = v.cirrus
		if addr < 0xB0000 and not c:extendedEnabled() then
			return base.direct(v, addr, length, write)
		end
		return c:directLinearOffset(addr, length) or -1, v.vbeFramebuffer
	end
	for _, name in { "cardFill", "cardWrite", "cardRead", "cardMove" } do
		const method = base[name]
		vga[name] = function(v: any, ...: any): boolean
			return not v.cirrus:extendedEnabled() and method(v, ...)
		end
	end
	vga.noteWrite = function(v: any, offset: number, length: number, at: buffer)
		if at == v.vbeFramebuffer then
			v.cirrus:noteVramWrite(offset, length)
		else
			base.noteWrite(v, offset, length, at)
		end
	end
	vga.read32 = function(v: any, addr: number): number
		const c = v.cirrus
		const offset = c:directLinearOffset(addr, 4)
		if offset then
			return buffer.readu32(v.vbeFramebuffer, offset)
		end
		return bor(c:memRead16(addr), lshift(c:memRead16(addr + 2), 16))
	end
	vga.write32 = function(v: any, addr: number, value: number)
		const c = v.cirrus
		const offset = c:directLinearOffset(addr, 4)
		if offset then
			buffer.writeu32(v.vbeFramebuffer, offset, band(value, 0xFFFFFFFF))
			c:noteVramWrite(offset, 4)
			return
		end
		c:memWrite16(addr, band(value, 0xFFFF))
		c:memWrite16(addr + 2, band(rshift(value, 16), 0xFFFF))
	end
end

-- Called by Machine whenever the guest moves a BAR.
function Cirrus.setBars(self: Cirrus, bar0: number, bar1: number)
	self.bar0 = bar0
	self.bar1 = bar1
end

-- ------------------------------------------------------------------ banking

-- GR9/GRA are bank offsets in 4 KiB (or 16 KiB with GRB bit 5) units. With
-- GRB bit 0 clear there is one 64 KiB window from GR9; set, A0000-A7FFF uses
-- GR9 and A8000-AFFFF uses GRA.
function Cirrus.updateBank(self: Cirrus, bankIndex: number)
	const gr = self.gr
	local offset = if band(gr[0x0B], 0x01) ~= 0 then gr[0x09 + bankIndex] else gr[0x09]
	if band(gr[0x0B], 0x20) ~= 0 then
		offset = lshift(offset, 14)
	else
		offset = lshift(offset, 12)
	end
	local limit = if offset >= VRAM_SIZE then 0 else VRAM_SIZE - offset
	if band(gr[0x0B], 0x01) == 0 and bankIndex ~= 0 then
		if limit > 0x8000 then
			offset += 0x8000
			limit -= 0x8000
		else
			limit = 0
		end
	end
	self.bankBase[bankIndex + 1] = offset
	self.bankLimit[bankIndex + 1] = limit
end

-- ---------------------------------------------------------- display decode

function Cirrus.extendedEnabled(self: Cirrus): boolean
	return band(self.sr[0x07], 0x01) ~= 0
end

-- cirrus_get_bpp: SR7 bits 1-3 pick the depth; 15 vs 16 comes from the hidden
-- DAC (0 = Sierra 5-5-5, 1 = XGA 5-6-5).
function Cirrus.bpp(self: Cirrus): number
	if not self:extendedEnabled() then
		return 0
	end
	const kind = band(self.sr[0x07], 0x0E)
	if kind == 0x00 then
		return 8
	elseif kind == 0x02 or kind == 0x06 then
		return if band(self.hiddenDac, 0x0F) == 1 then 16 else 15
	elseif kind == 0x04 then
		return 24
	elseif kind == 0x08 then
		return 32
	end
	return 0
end

-- (width, height, lineBytes, startBytes) from the CRTC, as cirrus_get_params
-- and cirrus_get_resolution compute them. The start address counts dwords.
function Cirrus.displayParams(self: Cirrus): (number, number, number, number)
	const vga = self.vga
	const crtc = vga.crtc
	const cr = self.cr
	const width = (band(crtc[0x01], 0xFF) + 1) * 8
	local height = bor(
		band(crtc[0x12], 0xFF),
		lshift(band(crtc[0x07], 0x02), 7),
		lshift(band(crtc[0x07], 0x40), 3)
	) + 1
	if band(cr[0x1A], 0x01) ~= 0 then
		height *= 2
	end
	const lineBytes = lshift(bor(band(crtc[0x13], 0xFF), lshift(band(cr[0x1B], 0x10), 4)), 3)
	const start = bor(
		lshift(band(crtc[0x0C], 0xFF), 8),
		band(crtc[0x0D], 0xFF),
		lshift(band(cr[0x1B], 0x01), 16),
		lshift(band(cr[0x1B], 0x0C), 15),
		lshift(band(cr[0x1D], 0x80), 12)
	)
	return width, height, lineBytes, start * 4
end

-- Mirror the extended mode into the Vga "vbe" presentation fields. The Bochs
-- DISPI ports are disabled on this card, so vbeRegs[ENABLE] only serves as
-- the "extended frame active" flag the Vga renderer and aperture already test.
function Cirrus.updateDisplay(self: Cirrus)
	const vga = self.vga
	const bpp = self:bpp()
	if bpp == 0 then
		if self.displayKey ~= "" then
			self.displayKey = ""
			vga.vbeRegs[0x4] = 0
			vga.vbeInfo = nil
			vga.modeNumber = vga.info.mode
			vga.widthPx = vga.info.width
			vga.heightPx = vga.info.height
			vga.rgba = buffer.create(vga.widthPx * vga.heightPx * 4)
			vga.decode = 0
			vga:markAllDirty()
			self:updateVideo()
		end
		return
	end
	local width, height, lineBytes, start = self:displayParams()
	const pixelBytes = if bpp == 8 then 1 elseif bpp == 24 then 3 elseif bpp == 32 then 4 else 2
	const rowBytes = math.max(lineBytes, width * pixelBytes)
	start = band(start, ADDR_MASK)
	-- Keep the renderer inside VRAM while the BIOS is half-way through a mode
	-- set (CRTC registers arrive one at a time).
	height = math.clamp(
		math.floor((VRAM_SIZE - start) / math.max(rowBytes, 1)),
		1,
		math.min(height, 1600)
	)
	width = math.clamp(width, 8, 2048)
	const key = string.format("%d:%d:%d:%d:%d", width, height, bpp, lineBytes, start)
	if key == self.displayKey then
		return
	end
	self.displayKey = key
	vga.vbeRegs[0x4] = 0x01
	-- XRES/YRES/BPP feed the packed renderer and the A0000 decode.
	vga.vbeRegs[0x1] = width
	vga.vbeRegs[0x2] = height
	vga.vbeRegs[0x3] = bpp
	vga.vbeLineOffset = lineBytes
	vga.vbeStartAddr = start
	vga.vbeBankOffset = 0
	vga.modeNumber = 0x1FF
	if
		vga.widthPx ~= width
		or vga.heightPx ~= height
		or buffer.len(vga.rgba) ~= width * height * 4
	then
		vga.widthPx = width
		vga.heightPx = height
		vga.rgba = buffer.create(width * height * 4)
	end
	vga.vbeInfo = {
		mode = 0x1FF,
		kind = "vbe",
		width = width,
		height = height,
		rowBytes = lineBytes,
		bitsPerPixel = bpp,
		label = string.format("Cirrus %dx%d %dbpp", width, height, bpp),
	}
	vga.decode = 0
	vga:markAllDirty()
	self:updateVideo()
end

-- ------------------------------------------------------------- video window

function Cirrus.videoWindow(self: Cirrus): CirrusVideo.Window?
	return CirrusVideo.window(self.cr, self:bpp())
end

-- Repaints what the window covered and covers now after a register change.
function Cirrus.updateVideo(self: Cirrus, before: CirrusVideo.Window?)
	const window = self:videoWindow()
	for _, area in { before or window, window } do
		self.vga:markDirtyRect(area.x, area.y, area.width, area.height)
	end
	self.videoStart = 0
	self.videoEnd = 0
	if window then
		self.videoStart = window.start
		self.videoEnd = window.start + CirrusVideo.sourceRows(window) * window.pitch
	end
end

-- Dirty marking for `rows` lines of `length` bytes written to the video.
function Cirrus.markVideoWrite(
	self: Cirrus,
	offset: number,
	length: number,
	rows: number,
	pitch: number
)
	const last = offset + (rows - 1) * pitch + length - 1
	if last < self.videoStart or offset >= self.videoEnd then
		return
	end
	const window = self:videoWindow()
	if window and window.pitch > 0 then
		const first = math.max(0, offset - window.start) // window.pitch
		const y, height =
			CirrusVideo.screenRows(window, first, (last - window.start) // window.pitch)
		self.vga:markDirtyRect(window.x, y, window.width, height)
	end
end

-- Whether the video hides all graphics in columns x0..x1-1, rows y0..y1-1.
function Cirrus.videoCovers(self: Cirrus, x0: number, y0: number, x1: number, y1: number): boolean
	const window = self:videoWindow()
	return window ~= nil
		and not window.occluded
		and x0 >= window.x
		and y0 >= window.y
		and x1 <= window.x + window.width
		and y1 <= window.y + window.height
end

function Cirrus.drawVideo(self: Cirrus, x0: number, y0: number, x1: number, y1: number)
	const window = self:videoWindow()
	if window then
		CirrusVideo.draw(self, window, x0, y0, x1, y1)
	end
end

local function isVideoCr(index: number): boolean
	return (index >= 0x31 and index <= 0x3F) or (index >= 0x50 and index <= 0x5E)
end

-- ---------------------------------------------------------------- registers

function Cirrus.readSr(self: Cirrus): number
	const index = self.srIndex
	const low = band(index, 0x1F)
	if low == 0x10 or low == 0x11 then
		return self.sr[low]
	end
	if index <= 0x1F then
		return self.sr[index]
	end
	return 0xFF
end

function Cirrus.writeSr(self: Cirrus, value: number)
	const index = self.srIndex
	const low = band(index, 0x1F)
	if low == 0x10 or low == 0x11 then
		-- Cursor X/Y: the data byte holds bits 3-10, index bits 5-7 bits 0-2.
		self:markCursorDirty()
		self.sr[low] = value
		const position = bor(lshift(value, 3), rshift(index, 5))
		if low == 0x10 then
			self.cursorX = position
		else
			self.cursorY = position
		end
		self:markCursorDirty()
		return
	end
	if index > 0x1F then
		return
	end
	if index == 0x06 then
		-- Extension unlock: only the magic value reads back as 0x12.
		self.sr[0x06] = if band(value, 0x17) == 0x12 then 0x12 else 0x0F
	elseif index == 0x17 then
		self.sr[0x17] = bor(band(self.sr[0x17], 0x38), band(value, 0xC7))
	elseif index == 0x12 or index == 0x13 then
		self:markCursorDirty()
		self.sr[index] = value
		self:markCursorDirty()
	else
		self.sr[index] = value
		if index == 0x07 then
			self:updateDisplay()
		end
	end
end

function Cirrus.readGr(self: Cirrus): number
	const index = self.grIndex
	if index == 0x00 then
		return self.shadowGr0
	elseif index == 0x01 then
		return self.shadowGr1
	elseif index < 0x3A then
		return self.gr[index]
	end
	return 0xFF
end

-- GR9-GR39 (index 0-8 except the shadow colours reach the Vga model).
function Cirrus.writeGr(self: Cirrus, index: number, value: number)
	const gr = self.gr
	if index == 0x05 then
		gr[0x05] = band(value, 0x7F)
	elseif index == 0x09 or index == 0x0A or index == 0x0B then
		gr[index] = value
		self:updateBank(0)
		self:updateBank(1)
	elseif index == 0x21 or index == 0x23 or index == 0x25 or index == 0x27 then
		gr[index] = band(value, 0x1F)
	elseif index == 0x2A then
		gr[index] = band(value, 0x3F)
		if band(gr[0x31], BLT_AUTOSTART) ~= 0 then
			self:startBlit()
		end
	elseif index == 0x2E then
		gr[index] = band(value, 0x3F)
	elseif index == 0x31 then
		const old = gr[0x31]
		gr[0x31] = value
		if band(old, BLT_RESET) ~= 0 and band(value, BLT_RESET) == 0 then
			self:resetBlit()
		elseif band(old, BLT_START) == 0 and band(value, BLT_START) ~= 0 then
			self:startBlit()
		end
	elseif
		(index >= 0x10 and index <= 0x15)
		or (index >= 0x20 and index <= 0x39 and index ~= 0x2B and index ~= 0x31)
		or index == 0x18
	then
		gr[index] = value
	elseif index == 0x0C or index == 0x0D or (index >= 0x1C and index <= 0x1F) then
		gr[index] = value -- colour and chroma key
		self:updateVideo()
	end
end

function Cirrus.readCr(self: Cirrus, baseIn8: (any, number) -> number): number
	const index = self.crIndex
	const vga = self.vga
	if index <= 0x18 or index == 0x22 then
		return baseIn8(vga, 0x3D5)
	elseif index == 0x24 then
		return if vga.attrFlipFlop then 0x00 else 0x80
	elseif index == 0x26 then
		return bor(band(vga.attrIndex, 0x1F), if vga.attrPas then 0x20 else 0x00)
	elseif
		(index >= 0x19 and index <= 0x1D)
		or index == 0x25
		or index == 0x27
		or isVideoCr(index)
	then
		return self.cr[index]
	end
	return 0xFF
end

-- ------------------------------------------------------------------ port I/O

function Cirrus.portIn(self: Cirrus, port: number, baseIn8: (any, number) -> number): number
	const vga = self.vga
	if port == 0x1CE or port == 0x1CF or port == 0x1D0 then
		return 0xFF
	elseif port == 0x3C4 then
		return self.srIndex
	elseif port == 0x3C5 then
		if self.srIndex <= 0x04 then
			return baseIn8(vga, port)
		end
		return self:readSr()
	elseif port == 0x3CE then
		return self.grIndex
	elseif port == 0x3CF then
		if self.grIndex >= 0x02 and self.grIndex <= 0x08 and self.grIndex ~= 0x05 then
			return baseIn8(vga, port)
		end
		return self:readGr()
	elseif port == 0x3D4 then
		return self.crIndex
	elseif port == 0x3D5 then
		return self:readCr(baseIn8)
	elseif port == 0x3C6 then
		-- Hidden DAC: the fifth consecutive read returns the mode register.
		self.hiddenDacLock += 1
		if self.hiddenDacLock == 5 then
			self.hiddenDacLock = 0
			return self.hiddenDac
		end
		return vga.dacMask
	elseif port == 0x3C7 or port == 0x3C8 or port == 0x3C9 then
		self.hiddenDacLock = 0
	end
	return baseIn8(vga, port)
end

function Cirrus.portOut(
	self: Cirrus,
	port: number,
	value: number,
	baseOut8: (any, number, number) -> ()
)
	const vga = self.vga
	value = band(value, 0xFF)
	if port == 0x1CE or port == 0x1CF or port == 0x1D0 then
		return
	elseif port == 0x3C4 then
		self.srIndex = value
		baseOut8(vga, port, value)
		return
	elseif port == 0x3C5 then
		if self.srIndex <= 0x04 then
			baseOut8(vga, port, value)
		else
			self:writeSr(value)
		end
		return
	elseif port == 0x3CE then
		self.grIndex = value
		baseOut8(vga, port, value)
		return
	elseif port == 0x3CF then
		const index = self.grIndex
		if index <= 0x08 then
			if index == 0x00 then
				self.shadowGr0 = value
			elseif index == 0x01 then
				self.shadowGr1 = value
			elseif index == 0x05 then
				self:writeGr(0x05, value)
			end
			baseOut8(vga, port, value)
			return
		end
		self:writeGr(index, value)
		return
	elseif port == 0x3D4 then
		self.crIndex = value
		baseOut8(vga, port, value)
		return
	elseif port == 0x3D5 then
		const index = self.crIndex
		if index <= 0x18 then
			baseOut8(vga, port, value)
		elseif index >= 0x19 and index <= 0x1D then
			self.cr[index] = value
			if index == 0x1D then
				self:updateVideo() -- colour key mode
			end
		elseif isVideoCr(index) then
			const before = self:videoWindow()
			-- CR3F bits 2, 6 and 7 are status of the video port, bit 3 is reserved.
			self.cr[index] = if index == 0x3F then band(value, 0x33) else value
			self:updateVideo(before)
			return
		end
		self:updateDisplay()
		return
	elseif port == 0x3C6 then
		if self.hiddenDacLock == 4 then
			self.hiddenDac = value
			self.hiddenDacLock = 0
			self:updateDisplay()
			return
		end
		self.hiddenDacLock = 0
		baseOut8(vga, port, value)
		return
	elseif port == 0x3C7 or port == 0x3C8 then
		self.hiddenDacLock = 0
	elseif port == 0x3C9 then
		self.hiddenDacLock = 0
		if band(self.sr[0x12], 0x02) ~= 0 then
			-- SR12 bit 1 redirects the DAC to the 16-entry cursor palette.
			const offset = band(vga.dacWriteIndex, 0x0F) * 3 + vga.dacWriteComponent
			buffer.writeu8(self.hiddenPalette, offset, band(value, 0x3F))
			vga.dacWriteComponent += 1
			if vga.dacWriteComponent >= 3 then
				vga.dacWriteComponent = 0
				vga.dacWriteIndex = band(vga.dacWriteIndex + 1, 0xFF)
			end
			self:markCursorDirty()
			return
		end
	end
	baseOut8(vga, port, value)
end

-- ------------------------------------------------------------ blit registers

function Cirrus.mmioRead(self: Cirrus, offset: number): number
	if offset == 0x00 then
		return self.shadowGr0
	elseif offset == 0x04 then
		return self.shadowGr1
	end
	const index = MMIO_TO_GR[offset]
	if index then
		return self.gr[index]
	end
	return 0xFF
end

function Cirrus.mmioWrite(self: Cirrus, offset: number, value: number)
	if offset == 0x00 then
		self.shadowGr0 = value
		return
	elseif offset == 0x04 then
		self.shadowGr1 = value
		return
	end
	const index = MMIO_TO_GR[offset]
	if index then
		self:writeGr(index, value)
	end
end

-- Decoded GR20-GR35 for core/CirrusBlt.lua (cirrus_bitblt_start's view).
function Cirrus.blitRegs(self: Cirrus): BlitRegs
	const gr = self.gr
	return {
		width = bor(gr[0x20], lshift(gr[0x21], 8)) + 1,
		height = bor(gr[0x22], lshift(gr[0x23], 8)) + 1,
		dstPitch = bor(gr[0x24], lshift(gr[0x25], 8)),
		srcPitch = bor(gr[0x26], lshift(gr[0x27], 8)),
		dstAddr = band(bor(gr[0x28], lshift(gr[0x29], 8), lshift(gr[0x2A], 16)), ADDR_MASK),
		srcAddr = band(bor(gr[0x2C], lshift(gr[0x2D], 8), lshift(gr[0x2E], 16)), ADDR_MASK),
		mode = gr[0x30],
		modeExt = gr[0x33],
		rop = gr[0x32],
		fgColor = bor(
			self.shadowGr1,
			lshift(gr[0x11], 8),
			lshift(gr[0x13], 16),
			lshift(gr[0x15], 24)
		),
		bgColor = bor(
			self.shadowGr0,
			lshift(gr[0x10], 8),
			lshift(gr[0x12], 16),
			lshift(gr[0x14], 24)
		),
		transColor = bor(gr[0x34], lshift(gr[0x35], 8)),
		dstLeftClip = gr[0x2F],
	}
end

-- GR31 bit 1 (or GR2A with autostart): run the blit. Video sources finish at
-- once; a system-memory source keeps the engine busy until feedBlitSource has
-- taken the whole transfer.
function Cirrus.startBlit(self: Cirrus)
	self.blitCount += 1
	const regs = self:blitRegs()
	-- Destination rectangle for dirty marking; backward blits name the last byte.
	const span = (regs.height - 1) * regs.dstPitch + regs.width
	self.blitDirtyStart = if band(regs.mode, CirrusBlt.MODE_BACKWARD) ~= 0
		then regs.dstAddr - span + 1
		else regs.dstAddr
	self.blitDirtyLength = regs.width
	self.blitDirtyRows = regs.height
	self.blitDirtyPitch = regs.dstPitch
	const source = CirrusBlt.start(self.vga.vbeFramebuffer, ADDR_MASK, regs)
	if source then
		self.blitSource = source
		self.blitSourceActive = true
		self.gr[0x31] = bor(self.gr[0x31], BLT_BUSY)
		return
	end
	self:finishBlit()
end

function Cirrus.finishBlit(self: Cirrus)
	self.vga:markVbeRect(
		math.max(self.blitDirtyStart, 0),
		self.blitDirtyLength,
		self.blitDirtyRows,
		self.blitDirtyPitch
	)
	self:markVideoWrite(
		self.blitDirtyStart,
		self.blitDirtyLength,
		self.blitDirtyRows,
		self.blitDirtyPitch
	)
	self:resetBlit()
end

-- cirrus_bitblt_reset: GR31 bit 2 falling edge aborts the blit engine.
function Cirrus.resetBlit(self: Cirrus)
	self.gr[0x31] = band(self.gr[0x31], bnot(bor(BLT_START, BLT_BUSY, BLT_FIFOUSED)))
	self.blitSourceActive = false
	self.blitSource = nil
end

-- CPU writes to the blit source (A0000 window, LFB or BAR0+16 MiB) while a
-- CPU-to-video blit is pending.
function Cirrus.feedBlitSource(self: Cirrus, value: number)
	const source = self.blitSource
	if source and CirrusBlt.feedByte(source, value) then
		self:finishBlit()
	end
end

-- ------------------------------------------------------------------- memory

function Cirrus.noteVramWrite(self: Cirrus, offset: number, length: number)
	self.vga:markVbeWrite(offset, length)
	if offset < self.videoEnd then
		self:markVideoWrite(offset, length, 1, 0)
	end
	if offset + length > CURSOR_AREA and band(self.sr[0x12], 0x01) ~= 0 then
		self:markCursorDirty()
	end
end

-- GR5 write modes 4/5 with GRB bit 2: each CPU bit expands to a pixel in the
-- foreground (GR1/GR11) or, in mode 5, background colour.
function Cirrus.expandWrite(self: Cirrus, offset: number, value: number)
	const vram = self.vga.vbeFramebuffer
	const mode = band(self.gr[0x05], 0x07)
	const wide = band(self.gr[0x0B], 0x14) == 0x14
	const fg = bor(self.shadowGr1, if wide then lshift(self.gr[0x11], 8) else 0)
	const bg = bor(self.shadowGr0, if wide then lshift(self.gr[0x10], 8) else 0)
	const step = if wide then 2 else 1
	for bit = 7, 0, -1 do
		const at = band(offset + (7 - bit) * step, ADDR_MASK)
		local color: number? = nil
		if band(value, lshift(1, bit)) ~= 0 then
			color = fg
		elseif mode == 5 then
			color = bg
		end
		if color then
			if wide then
				buffer.writeu16(vram, band(at, ADDR_MASK - 1), color)
			else
				buffer.writeu8(vram, at, color)
			end
		end
	end
	self:noteVramWrite(offset, 8 * step)
end

function Cirrus.writeVram(self: Cirrus, offset: number, value: number)
	const mode = band(self.gr[0x05], 0x07)
	if (mode == 4 or mode == 5) and band(self.gr[0x0B], 0x04) ~= 0 then
		self:expandWrite(offset, value)
		return
	end
	buffer.writeu8(self.vga.vbeFramebuffer, offset, value)
	self:noteVramWrite(offset, 1)
end

-- Classifies a physical address: "bank" (A0000 in extended mode), "linear",
-- "blit" (BAR0 + 16 MiB), "mmio" (BAR1) or nil, with the window offset.
function Cirrus.decode(self: Cirrus, addr: number): (string?, number)
	if addr >= 0xA0000 and addr < 0xB0000 then
		return "bank", addr - 0xA0000
	end
	const bar0Offset = addr - self.bar0
	if bar0Offset >= 0 and bar0Offset < BAR0_SIZE then
		if bar0Offset >= BLIT_WINDOW then
			return "blit", bar0Offset - BLIT_WINDOW
		end
		if bar0Offset < VRAM_SIZE then
			return "linear", bar0Offset
		elseif bar0Offset < VIDEO_APERTURE then
			const swap = if bar0Offset < 2 * VRAM_SIZE then 1 else 3
			return "linear", bxor(band(bar0Offset, ADDR_MASK), swap)
		end
		const offset = CirrusVideo.apertureOffset(self.cr, bar0Offset - VIDEO_APERTURE)
		if offset then
			return "linear", offset
		end
		return nil, 0
	end
	const bar1Offset = addr - self.bar1
	if bar1Offset >= 0 and bar1Offset < BAR1_SIZE then
		return "mmio", bar1Offset
	end
	return nil, 0
end

local function bankVramOffset(self: Cirrus, offset: number): number?
	const bank = rshift(offset, 15)
	const within = band(offset, 0x7FFF)
	if within >= self.bankLimit[bank + 1] then
		return nil
	end
	return scaledOffset(self, within + self.bankBase[bank + 1])
end

local function isLinearMmio(self: Cirrus, offset: number): boolean
	return band(self.sr[0x17], 0x44) == 0x44 and band(offset, LINEAR_MMIO_MASK) == LINEAR_MMIO_MASK
end

function Cirrus.memRead8(self: Cirrus, addr: number, baseRead8: (any, number) -> number): number
	const kind, offset = self:decode(addr)
	if kind == "bank" then
		if not self:extendedEnabled() then
			return baseRead8(self.vga, addr)
		end
		const vramOffset = bankVramOffset(self, offset)
		if vramOffset == nil then
			return 0xFF
		end
		return buffer.readu8(self.vga.vbeFramebuffer, vramOffset)
	elseif kind == "linear" then
		if isLinearMmio(self, offset) then
			return self:mmioRead(band(offset, 0xFF))
		end
		return buffer.readu8(self.vga.vbeFramebuffer, scaledOffset(self, offset))
	elseif kind == "mmio" then
		if offset >= 0x100 then
			return self:mmioRead(offset - 0x100)
		end
		if offset < 0x20 then
			return self.vga:in8(0x3C0 + offset)
		end
	end
	return 0xFF
end

function Cirrus.memWrite8(
	self: Cirrus,
	addr: number,
	value: number,
	baseWrite8: (any, number, number) -> ()
)
	value = band(value, 0xFF)
	const kind, offset = self:decode(addr)
	if kind == "bank" then
		if not self:extendedEnabled() then
			baseWrite8(self.vga, addr, value)
			return
		end
		if self.blitSourceActive then
			self:feedBlitSource(value)
			return
		end
		const vramOffset = bankVramOffset(self, offset)
		if vramOffset then
			self:writeVram(vramOffset, value)
		end
	elseif kind == "linear" then
		if isLinearMmio(self, offset) then
			self:mmioWrite(band(offset, 0xFF), value)
		elseif self.blitSourceActive then
			self:feedBlitSource(value)
		else
			self:writeVram(scaledOffset(self, offset), value)
		end
	elseif kind == "blit" then
		self:feedBlitSource(value)
	elseif kind == "mmio" then
		if offset >= 0x100 then
			self:mmioWrite(offset - 0x100, value)
		elseif offset < 0x20 then
			self.vga:out8(0x3C0 + offset, value)
		end
	end
end

-- VRAM offset for a plain multi-byte access to the LFB or a bank window that
-- needs no per-byte handling (no address scaling, expansion, MMIO or pending
-- blit source).
function Cirrus.directLinearOffset(self: Cirrus, addr: number, length: number): number?
	if addr >= 0xA0000 and addr < 0xB0000 then
		const within = band(addr, 0x7FFF)
		const bank = band(rshift(addr, 15), 1) + 1
		if
			not self:extendedEnabled()
			or band(self.gr[0x0B], 0x16) ~= 0
			or self.blitSourceActive
			or within + length > math.min(self.bankLimit[bank], 0x8000)
		then
			return nil
		end
		const offset = within + self.bankBase[bank]
		return if offset + length <= VRAM_SIZE then offset else nil
	end
	const offset = addr - self.bar0
	if offset < 0 or offset + length > VRAM_SIZE then
		return nil
	end
	if
		band(self.gr[0x0B], 0x16) ~= 0
		or self.blitSourceActive
		or isLinearMmio(self, offset + length - 1)
	then
		return nil
	end
	return offset
end

function Cirrus.memRead16(self: Cirrus, addr: number): number
	const offset = self:directLinearOffset(addr, 2)
	if offset then
		return buffer.readu16(self.vga.vbeFramebuffer, offset)
	end
	const vga = self.vga
	return bor(vga:read8(addr), lshift(vga:read8(addr + 1), 8))
end

function Cirrus.memWrite16(self: Cirrus, addr: number, value: number)
	const offset = self:directLinearOffset(addr, 2)
	if offset then
		buffer.writeu16(self.vga.vbeFramebuffer, offset, band(value, 0xFFFF))
		self:noteVramWrite(offset, 2)
		return
	end
	const vga = self.vga
	vga:write8(addr, band(value, 0xFF))
	vga:write8(addr + 1, band(rshift(value, 8), 0xFF))
end

-- ----------------------------------------------------------- hardware cursor

function Cirrus.cursorSize(self: Cirrus): number
	return if band(self.sr[0x12], 0x04) ~= 0 then 64 else 32
end

function Cirrus.markCursorDirty(self: Cirrus)
	if band(self.sr[0x12], 0x01) == 0 or self.displayKey == "" then
		return
	end
	const size = self:cursorSize()
	self.vga:markDirtyRect(self.cursorX, self.cursorY, size, size)
end

local function cursorColor(self: Cirrus, entry: number): number
	const palette = self.hiddenPalette
	local word = 0xFF000000
	for component = 0, 2 do
		const v = buffer.readu8(palette, entry * 3 + component)
		word = bor(word, lshift(bor(lshift(v, 2), rshift(v, 4)), component * 8))
	end
	return word
end

-- Overlay the SR12/SR13 cursor on rows y0..y1-1, columns x0..x1-1 of the RGBA
-- frame (vga_draw_cursor_line: plane bits 00 transparent, 01 invert, 10
-- palette 0, 11 palette 15). The pattern lives in the last 16 KiB of VRAM.
function Cirrus.drawCursor(self: Cirrus, x0: number, y0: number, x1: number, y1: number)
	if band(self.sr[0x12], 0x01) == 0 then
		return
	end
	const vga = self.vga
	const vram = vga.vbeFramebuffer
	const target = vga.rgba
	const frameWidth = vga.widthPx
	const large = band(self.sr[0x12], 0x04) ~= 0
	const size = if large then 64 else 32
	const pattern = CURSOR_AREA
		+ (if large then band(self.sr[0x13], 0x3C) else band(self.sr[0x13], 0x3F)) * 256
	const color0 = cursorColor(self, 0)
	const color1 = cursorColor(self, 15)
	const top = math.max(y0, self.cursorY)
	const bottom = math.min(y1, self.cursorY + size, vga.heightPx)
	const left = math.max(x0, self.cursorX)
	const right = math.min(x1, self.cursorX + size, frameWidth)
	for y = top, bottom - 1 do
		const row = y - self.cursorY
		const plane0 = pattern + (if large then row * 16 else row * 4)
		const plane1 = plane0 + (if large then 8 else 128)
		for x = left, right - 1 do
			const column = x - self.cursorX
			const shift = 7 - band(column, 7)
			const byteIndex = rshift(column, 3)
			const b0 = band(rshift(buffer.readu8(vram, plane0 + byteIndex), shift), 1)
			const b1 = band(rshift(buffer.readu8(vram, plane1 + byteIndex), shift), 1)
			const code = bor(b0, lshift(b1, 1))
			if code ~= 0 then
				const at = (y * frameWidth + x) * 4
				if code == 1 then
					buffer.writeu32(target, at, bxor(buffer.readu32(target, at), 0x00FFFFFF))
				else
					buffer.writeu32(target, at, if code == 2 then color0 else color1)
				end
			end
		end
	end
end

return Cirrus
