--!native
--!optimize 2
--!strict
-- Vga.lua -- environment-pure VGA device model for RVPC.
--
-- The device owns the A0000..AFFFF aperture rather than Memory: a real VGA has
-- four 64 KiB planes behind one 64 KiB window, so the linear 1 MiB buffer
-- cannot represent it. Machine must route A0000..AFFFF accesses here and call
-- in8/out8 for 0x3C0..0x3DA. Unknown ports and registers latch instead of
-- faulting; VGA.DRV probes several of them during mode set.
--
-- Implemented: mode 12h (640x480x16 planar), mode 13h (320x200x256 linear),
-- text mode 3 fallback, write modes 0/1/2/3, read modes 0/1, set/reset,
-- enable set/reset, data rotate, logical operations, read map select, colour
-- compare/don't-care, bit mask, map mask, odd/even host addressing, CRTC
-- start/offset, attribute-controller palette selection (including AR14 colour
-- select), and DAC writes. Text mode 3 reads B8000 directly through mem and
-- does not use odd/even plane addressing. Mode 13h collapses chain-4 address
-- decode to a linear 64 KiB buffer; its write modes and bit mask are not
-- applied.
--
-- Mode 12h reads and writes decode the four planes at the same byte address.
-- Latches load on every aperture read. Write mode 3 always uses GC0 set/reset
-- (GC1 is ignored) and preserves bit-mask-zero bits from the latches, matching
-- VGA hardware. Odd/even host addressing is implemented for CPU reads/writes;
-- the CGA/EGA shift-register display formats are not. The CRTC 0x22 alias
-- exposes the four latches, as on real VGA hardware.
--
-- A guest VGA BIOS programs the controllers through I/O ports instead of
-- calling setMode, so syncLegacyMode infers text/planar/linear and the visible
-- geometry from GC6/AR10 and the CRTC registers. INT 10h AX=0012 therefore
-- reaches the planar renderer on its own.
--
-- Text modes take their columns, rows, font height and row pitch from the CRTC
-- (40x25, 80x25, 80x43, 80x50, mono mode 7 at B0000) and model the cursor
-- registers, the attribute blink phase, and the hardware cursor in snapshots.
-- The CGA modes 4, 5 and 6 are drawn from B8000, which stays plain RAM as in
-- text mode. Graphics modes follow the pel panning, byte panning and line
-- compare registers, so smooth scrolling and split screens work.
--
-- DISPI 4bpp modes are planar and limited to 64 KiB per plane (800x600). Not
-- implemented: sync timing, chain-2 memory, 9-dot characters, panning and split
-- screens in text and CGA modes, and planar graphics through B0000/B8000.

const band, bor, bxor, lshift, rshift, bnot =
	bit32.band, bit32.bor, bit32.bxor, bit32.lshift, bit32.rshift, bit32.bnot

const APERTURE_BASE = 0xA0000
const APERTURE_SIZE = 0x10000
const PLANE_SIZE = 0x10000
const TEXT_BASE = 0xB8000
const MONO_TEXT_BASE = 0xB0000
const TEXT_COLS = 80
const TEXT_ROWS = 25
const TEXT_WINDOW = 0x8000
const TEXT_CELL_WIDTH = 8
const TEXT_CELL_HEIGHT = 16
const RGBA_BLACK = 0xFF000000
-- Dirty scanlines at most this far apart are presented as one rectangle.
const DIRTY_ROW_GAP = 8

-- Bits that exist in each register; the rest read back as 0 (as on QEMU).
-- Drivers probe for SVGA chips by writing registers a plain VGA does not have.
const SEQ_BITS: { [number]: number } =
	{ [0] = 0x03, [1] = 0x3F, [2] = 0x0F, [3] = 0x3F, [4] = 0x0E }
const GFX_BITS: { [number]: number } = {
	[0] = 0x0F,
	[1] = 0x0F,
	[2] = 0x0F,
	[3] = 0x1F,
	[4] = 0x03,
	[5] = 0x7B,
	[6] = 0x0F,
	[7] = 0x0F,
	[8] = 0xFF,
}

local function attrBits(index: number): number
	return if index < 0x10
		then 0x3F
		elseif index == 0x10 then 0xEF
		elseif index == 0x11 then 0xFF
		elseif index == 0x12 then 0x3F
		elseif index <= 0x14 then 0x0F
		else 0x00
end

-- Input Status 1 moves on with every read: display, horizontal blank, over and
-- over, and once per frame of guest time (Vga.clock) the blank lines below the
-- picture, then vertical retrace. A guest that comes late for a retrace gets it at
-- once. The odd lengths are on purpose: a loop that reads the port two or four times
-- per pass (flip-flop reset, then a test) still sees every phase. Wolfenstein 3D
-- and Commander Keen look for up to 11 blank reads in a row before the retrace.
const LINE_PHASES = { 0x00, 0x01, 0x00, 0x00, 0x01 }
const LINE_READS = #LINE_PHASES
const RETRACE_START = LINE_READS + 17
const STATUS_READS = RETRACE_START + 5
const FRAME_70 = 14318180 / 12 / 70 -- PIT counts; modes of 350 and 400 lines
const FRAME_60 = 14318180 / 12 / 60

-- Bochs/QEMU DISPI VBE interface. The LFB sits at the Bochs default physical
-- address (also what SeaVGABIOS uses when the PCI BAR is zero) and is 4 MiB so
-- 1024x768x32 plus virtual-row headroom fit. Memory must route this range to
-- Vga:read8/write8 (and ideally read16/32/write16/32).
const VBE_FRAMEBUFFER_BASE = 0xE0000000
const VBE_VRAM_SIZE = 0x400000
const VBE_FRAMEBUFFER_END = VBE_FRAMEBUFFER_BASE + VBE_VRAM_SIZE
const VBE_MAX_XRES = 2560
const VBE_MAX_YRES = 1600
const VBE_MAX_BPP = 32

const VBE_DISPI_INDEX_ID = 0x0
const VBE_DISPI_INDEX_XRES = 0x1
const VBE_DISPI_INDEX_YRES = 0x2
const VBE_DISPI_INDEX_BPP = 0x3
const VBE_DISPI_INDEX_ENABLE = 0x4
const VBE_DISPI_INDEX_BANK = 0x5
const VBE_DISPI_INDEX_VIRT_WIDTH = 0x6
const VBE_DISPI_INDEX_VIRT_HEIGHT = 0x7
const VBE_DISPI_INDEX_X_OFFSET = 0x8
const VBE_DISPI_INDEX_Y_OFFSET = 0x9
const VBE_DISPI_INDEX_VIDEO_MEMORY_64K = 0xA

const VBE_DISPI_ID0 = 0xB0C0
const VBE_DISPI_ID1 = 0xB0C1
const VBE_DISPI_ID2 = 0xB0C2
const VBE_DISPI_ID3 = 0xB0C3
const VBE_DISPI_ID4 = 0xB0C4
const VBE_DISPI_ID5 = 0xB0C5

const VBE_DISPI_DISABLED = 0x00
const VBE_DISPI_ENABLED = 0x01
const VBE_DISPI_GETCAPS = 0x02
const VBE_DISPI_8BIT_DAC = 0x20
const VBE_DISPI_LFB_ENABLED = 0x40
const VBE_DISPI_NOCLEARMEM = 0x80

type ModeKind = "text" | "planar" | "linear" | "cga" | "vbe"

export type ModeInfo = {
	mode: number,
	kind: ModeKind,
	width: number,
	height: number,
	rowBytes: number,
	bitsPerPixel: number,
	label: string,
}

export type VbeMode = {
	mode: number,
	width: number,
	height: number,
	bpp: number,
	label: string,
}

export type Memory = {
	read8: (self: any, addr: number) -> number,
	write8: (self: any, addr: number, value: number) -> (),
	read16: (self: any, addr: number) -> number,
	write16: (self: any, addr: number, value: number) -> (),
	copyFrom: (self: any, addr: number, src: buffer) -> (),
}

export type DirtyRect = {
	x: number,
	y: number,
	width: number,
	height: number,
}

export type Snapshot = {
	width: number,
	height: number,
	stride: number,
	pixels: buffer,
}

type ModeRegisters = {
	seq: { number },
	crtc: { number },
	gfx: { number },
	attr: { number },
	misc: number,
}

const MODES: { [number]: ModeInfo } = {
	[0x03] = {
		mode = 0x03,
		kind = "text",
		width = 640,
		height = 400,
		rowBytes = TEXT_COLS,
		bitsPerPixel = 4,
		label = "text 80x25",
	},
	[0x12] = {
		mode = 0x12,
		kind = "planar",
		width = 640,
		height = 480,
		rowBytes = 80,
		bitsPerPixel = 4,
		label = "640x480x16 planar",
	},
	[0x13] = {
		mode = 0x13,
		kind = "linear",
		width = 320,
		height = 200,
		rowBytes = 320,
		bitsPerPixel = 8,
		label = "320x200x256 linear",
	},
}

-- Standard VBE mode numbers from SeaVGABIOS's svga_modes table. The LFB bit
-- (0x4000) is supplied by the caller when setting a linear mode.
const VBE_MODES: { VbeMode } = {
	{ mode = 0x101, width = 640, height = 480, bpp = 8, label = "640x480x8" },
	{ mode = 0x111, width = 640, height = 480, bpp = 16, label = "640x480x16" },
	{ mode = 0x142, width = 640, height = 480, bpp = 32, label = "640x480x32" },
	{ mode = 0x103, width = 800, height = 600, bpp = 8, label = "800x600x8" },
	{ mode = 0x114, width = 800, height = 600, bpp = 16, label = "800x600x16" },
	{ mode = 0x143, width = 800, height = 600, bpp = 32, label = "800x600x32" },
	{ mode = 0x105, width = 1024, height = 768, bpp = 8, label = "1024x768x8" },
	{ mode = 0x117, width = 1024, height = 768, bpp = 16, label = "1024x768x16" },
	{ mode = 0x144, width = 1024, height = 768, bpp = 32, label = "1024x768x32" },
}

const VBE_MODE_BY_NUMBER: { [number]: VbeMode } = {}
for _, vbeMode in VBE_MODES do
	VBE_MODE_BY_NUMBER[vbeMode.mode] = vbeMode
end

local function vbeMatchMode(width: number, height: number, bpp: number): number?
	for _, vbeMode in VBE_MODES do
		if vbeMode.width == width and vbeMode.height == height and vbeMode.bpp == bpp then
			return vbeMode.mode
		end
	end
	return nil
end

-- Canonical VGA BIOS register loads. CRTC 0x11 keeps bit 7 set, which is the
-- real write-protect state for CRTC 0..7; guests unlock by writing bit 7 = 0.
const MODE_REGISTERS: { [number]: ModeRegisters } = {
	[0x03] = {
		seq = { 0x03, 0x00, 0x03, 0x00, 0x02 },
		crtc = {
			0x5F,
			0x4F,
			0x50,
			0x82,
			0x55,
			0x81,
			0xBF,
			0x1F,
			0x00,
			0x4F,
			0x0D,
			0x0E,
			0x00,
			0x00,
			0x00,
			0x00,
			0x9C,
			0x8E,
			0x8F,
			0x28,
			0x1F,
			0x96,
			0xB9,
			0xA3,
			0xFF,
		},
		gfx = { 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x0E, 0x0F, 0xFF },
		attr = {
			0x00,
			0x01,
			0x02,
			0x03,
			0x04,
			0x05,
			0x14,
			0x07,
			0x38,
			0x39,
			0x3A,
			0x3B,
			0x3C,
			0x3D,
			0x3E,
			0x3F,
			0x0C,
			0x00,
			0x0F,
			0x08,
			0x00,
		},
		misc = 0x67,
	},
	[0x12] = {
		seq = { 0x03, 0x01, 0x0F, 0x00, 0x06 },
		crtc = {
			0x5F,
			0x4F,
			0x50,
			0x82,
			0x54,
			0x80,
			0x0B,
			0x3E,
			0x00,
			0x40,
			0x00,
			0x00,
			0x00,
			0x00,
			0x00,
			0x00,
			0xEA,
			0x8C,
			0xDF,
			0x28,
			0x00,
			0xE7,
			0x04,
			0xE3,
			0xFF,
		},
		gfx = { 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x0F, 0xFF },
		-- SeaVGABIOS mode 12h palette: the EGA gamut with brown at 0x14 and
		-- the bright colours at 0x38..0x3F. The resulting RGB matches direct
		-- 0..15 entries, but the register values are what real mode-set code
		-- leaves behind (and what a driver may read back).
		attr = {
			0x00,
			0x01,
			0x02,
			0x03,
			0x04,
			0x05,
			0x14,
			0x07,
			0x38,
			0x39,
			0x3A,
			0x3B,
			0x3C,
			0x3D,
			0x3E,
			0x3F,
			0x01,
			0x00,
			0x0F,
			0x00,
			0x00,
		},
		misc = 0xE3,
	},
	[0x13] = {
		seq = { 0x03, 0x01, 0x0F, 0x00, 0x0E },
		crtc = {
			0x5F,
			0x4F,
			0x50,
			0x82,
			0x54,
			0x80,
			0xBF,
			0x1F,
			0x00,
			0x41,
			0x00,
			0x00,
			0x00,
			0x00,
			0x00,
			0x00,
			0x9C,
			0x8E,
			0x8F,
			0x28,
			0x40,
			0x96,
			0xB9,
			0xA3,
			0xFF,
		},
		gfx = { 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x05, 0x0F, 0xFF },
		attr = {
			0x00,
			0x01,
			0x02,
			0x03,
			0x04,
			0x05,
			0x06,
			0x07,
			0x08,
			0x09,
			0x0A,
			0x0B,
			0x0C,
			0x0D,
			0x0E,
			0x0F,
			0x41,
			0x00,
			0x0F,
			0x00,
			0x00,
		},
		misc = 0x63,
	},
}

-- Standard VGA/EGA default DAC entries 0..15 (6-bit components).
const EGA_RGB: { { number } } = {
	{ 0, 0, 0 },
	{ 0, 0, 42 },
	{ 0, 42, 0 },
	{ 0, 42, 42 },
	{ 42, 0, 0 },
	{ 42, 0, 42 },
	{ 42, 21, 0 },
	{ 42, 42, 42 },
	{ 21, 21, 21 },
	{ 21, 21, 63 },
	{ 21, 63, 21 },
	{ 21, 63, 63 },
	{ 63, 21, 21 },
	{ 63, 21, 63 },
	{ 63, 63, 21 },
	{ 63, 63, 63 },
}

const CUBE_LEVELS: { number } = { 0, 12, 25, 38, 50, 63 }

-- 8x8 fallback glyphs for ASCII 32..126, one 16-hex-digit row-major bitmap per
-- character. Text mode is only a diagnostic fallback; VGA.DRV uses mode 12h.
const FONT_HEX: { string } = {
	"0000000000000000", -- space
	"0020202020202000", -- !
	"0050500000000000", -- "
	"0028287828705000", -- #
	"0030582018583810", -- $
	"003454780E151700", -- %
	"00102810344C3C00", -- &
	"0040400000000000", -- '
	"0020202040402020", -- (
	"0040202020202020", -- )
	"0020705000000000", -- *
	"0000101078100000", -- +
	"0000000000002020", -- ,
	"0000000060000000", -- -
	"0000000000002000", -- .
	"0020202040404000", -- /
	"0030484848483800", -- 0
	"0010301010101000", -- 1
	"0030480810207800", -- 2
	"0030481808483800", -- 3
	"0010103050781000", -- 4
	"0038203008483800", -- 5
	"0030487048483800", -- 6
	"0078080810102000", -- 7
	"0030482838483800", -- 8
	"0030484838483000", -- 9
	"0000002000002000", -- :
	"0000002000002020", -- ;
	"0000083060180000", -- <
	"0000007878000000", -- =
	"0000403018600000", -- >
	"0030480810101000", -- ?
	"001E212E52525F20", -- @
	"0010182838444400", -- A
	"0038242834243800", -- B
	"0018244040243C00", -- C
	"0038242424243800", -- D
	"003C20203C203C00", -- E
	"003C202038202000", -- F
	"001C22404E223E00", -- G
	"0024243C24242400", -- H
	"0020202020202000", -- I
	"0010101010503000", -- J
	"0024283028282400", -- K
	"0020202020203800", -- L
	"00222636363A2A00", -- M
	"002424342C2C2400", -- N
	"001C224242223C00", -- O
	"0038242438202000", -- P
	"001C2242422A3E00", -- Q
	"003C242438242400", -- R
	"003844300C443800", -- S
	"007C101010101000", -- T
	"0024242424243C00", -- U
	"0044442428181000", -- V
	"00494D2D35321200", -- W
	"0044281010284400", -- X
	"0044242810101000", -- Y
	"007C081010207C00", -- Z
	"0020202020202020", -- [
	"0040404020202000", -- backslash
	"0060202020202020", -- ]
	"0020305000000000", -- ^
	"0000000000000078", -- _
	"0060000000000000", -- `
	"0000007838487800", -- a
	"0020203828283800", -- b
	"0000003840403800", -- c
	"0008083848483800", -- d
	"0000003878403800", -- e
	"0020206020202000", -- f
	"0000003848483848", -- g
	"0020203828282800", -- h
	"0020002020202000", -- i
	"0040004040404040", -- j
	"0020203820302800", -- k
	"0020202020202000", -- l
	"0000003E2A2A2A00", -- m
	"0000003828282800", -- n
	"0000003848483800", -- o
	"0000003828283820", -- p
	"0000003848483808", -- q
	"0000003020202000", -- r
	"0000007860187000", -- s
	"0000206020202000", -- t
	"0000002828283800", -- u
	"0000004830303000", -- v
	"000000525C2C2400", -- w
	"0000007830304800", -- x
	"0000004830303020", -- y
	"0000007810207800", -- z
	"0020202060202020", -- {
	"0020202020202020", -- |
	"0040202020202020", -- }
	"0038480000000000", -- ~
}

const FONT_BYTES = table.concat(FONT_HEX, "")

local function decodeFont(): { [number]: { number } }
	local glyphs: { [number]: { number } } = {}
	for code = 32, 126 do
		const rows = table.create(8, 0) :: { number }
		const base = (code - 32) * 16 + 1
		for row = 0, 7 do
			const first = base + row * 2
			rows[row] = tonumber(string.sub(FONT_BYTES, first, first + 1), 16) or 0
		end
		glyphs[code] = rows
	end
	return glyphs
end

const FONT = decodeFont()

local function dac6To8(value: number): number
	const component = band(value, 0x3F)
	return bor(lshift(component, 2), rshift(component, 4))
end

local function rgbaWord(r: number, g: number, b: number): number
	return bor(bor(bor(r, lshift(g, 8)), lshift(b, 16)), 0xFF000000)
end

-- PLANE_BYTES[n + 1]: bit p of n as a whole byte p, for the write pipeline.
const PLANE_BYTES: { number } = table.create(16, 0)
for value = 0, 15 do
	PLANE_BYTES[value + 1] = band(value, 1) * 0xFF
		+ band(rshift(value, 1), 1) * 0xFF00
		+ band(rshift(value, 2), 1) * 0xFF0000
		+ band(rshift(value, 3), 1) * 0xFF000000
end

-- One plane byte as eight 4-bit pixels of value 0 or 1, the leftmost pixel (bit
-- 7) in the low nibble. Plane p contributes the entry times 2^p.
const PLANE_PIXELS = buffer.create(256 * 4)
for value = 0, 255 do
	local pixels = 0
	for column = 0, 7 do
		pixels += band(rshift(value, 7 - column), 1) * 16 ^ column
	end
	buffer.writeu32(PLANE_PIXELS, value * 4, pixels)
end

-- Stands in for a plane the attribute controller has switched off.
const NO_PLANE = buffer.create(PLANE_SIZE)

-- The built-in glyphs in the plane 2 font layout: 8 rows drawn twice.
const FONT_MAP_SIZE = 256 * 32
const FALLBACK_FONT = buffer.create(FONT_MAP_SIZE)
for code = 0, 255 do
	const glyph = FONT[code] or FONT[63]
	for scan = 0, 15 do
		buffer.writeu8(FALLBACK_FONT, code * 32 + scan, glyph[scan // 2])
	end
end

-- Host-side render state. It stays out of the device table because snapshots
-- save that: everything here can be rebuilt from the registers and VRAM.
type RenderCache = {
	paletteReady: boolean,
	palette: buffer, -- RGBA by 8-bit pixel, DAC mask applied
	pairs: buffer, -- RGBA of two 4-bit pixels, left one in the low nibble
	blanked: buffer?, -- the target, while it is known to be all black
	textTarget: buffer?, -- the target the cells below were drawn into
	textColors: { number },
	cells: buffer, -- one u32 per text cell
	font: buffer,
	cga: buffer, -- B8000-BFFFF as it was last checked for changes
}

const renderCaches: { [any]: RenderCache } = setmetatable({}, { __mode = "k" }) :: any

local function renderCache(vga: any): RenderCache
	const existing = renderCaches[vga]
	if existing then
		return existing
	end
	const cache: RenderCache = {
		paletteReady = false,
		palette = buffer.create(256 * 4),
		pairs = buffer.create(256 * 8),
		blanked = nil,
		textTarget = nil,
		textColors = table.create(16, 0),
		cells = buffer.create(TEXT_COLS * TEXT_ROWS * 4),
		font = buffer.create(FONT_MAP_SIZE * 2),
		cga = buffer.create(TEXT_WINDOW),
	}
	renderCaches[vga] = cache
	return cache
end

const Vga = {}
Vga.__index = Vga

Vga.APERTURE_BASE = APERTURE_BASE
Vga.APERTURE_SIZE = APERTURE_SIZE
Vga.PLANE_SIZE = PLANE_SIZE

Vga.VBE_FRAMEBUFFER_BASE = VBE_FRAMEBUFFER_BASE
Vga.FRAMEBUFFER_BASE = VBE_FRAMEBUFFER_BASE
Vga.VBE_VRAM_SIZE = VBE_VRAM_SIZE
Vga.FRAMEBUFFER_SIZE = VBE_VRAM_SIZE
Vga.VBE_FRAMEBUFFER_END = VBE_FRAMEBUFFER_END
Vga.FRAMEBUFFER_END = VBE_FRAMEBUFFER_END
Vga.VBE_MAX_XRES = VBE_MAX_XRES
Vga.VBE_MAX_YRES = VBE_MAX_YRES
Vga.VBE_MAX_BPP = VBE_MAX_BPP
Vga.VBE_MODES = VBE_MODES

Vga.VBE_DISPI_INDEX = {
	ID = VBE_DISPI_INDEX_ID,
	XRES = VBE_DISPI_INDEX_XRES,
	YRES = VBE_DISPI_INDEX_YRES,
	BPP = VBE_DISPI_INDEX_BPP,
	ENABLE = VBE_DISPI_INDEX_ENABLE,
	BANK = VBE_DISPI_INDEX_BANK,
	VIRT_WIDTH = VBE_DISPI_INDEX_VIRT_WIDTH,
	VIRT_HEIGHT = VBE_DISPI_INDEX_VIRT_HEIGHT,
	X_OFFSET = VBE_DISPI_INDEX_X_OFFSET,
	Y_OFFSET = VBE_DISPI_INDEX_Y_OFFSET,
	VIDEO_MEMORY_64K = VBE_DISPI_INDEX_VIDEO_MEMORY_64K,
}

Vga.VBE_DISPI_INDEX_ID = VBE_DISPI_INDEX_ID
Vga.VBE_DISPI_INDEX_XRES = VBE_DISPI_INDEX_XRES
Vga.VBE_DISPI_INDEX_YRES = VBE_DISPI_INDEX_YRES
Vga.VBE_DISPI_INDEX_BPP = VBE_DISPI_INDEX_BPP
Vga.VBE_DISPI_INDEX_ENABLE = VBE_DISPI_INDEX_ENABLE
Vga.VBE_DISPI_INDEX_BANK = VBE_DISPI_INDEX_BANK
Vga.VBE_DISPI_INDEX_VIRT_WIDTH = VBE_DISPI_INDEX_VIRT_WIDTH
Vga.VBE_DISPI_INDEX_VIRT_HEIGHT = VBE_DISPI_INDEX_VIRT_HEIGHT
Vga.VBE_DISPI_INDEX_X_OFFSET = VBE_DISPI_INDEX_X_OFFSET
Vga.VBE_DISPI_INDEX_Y_OFFSET = VBE_DISPI_INDEX_Y_OFFSET
Vga.VBE_DISPI_INDEX_VIDEO_MEMORY_64K = VBE_DISPI_INDEX_VIDEO_MEMORY_64K

Vga.VBE_DISPI_ID0 = VBE_DISPI_ID0
Vga.VBE_DISPI_ID1 = VBE_DISPI_ID1
Vga.VBE_DISPI_ID2 = VBE_DISPI_ID2
Vga.VBE_DISPI_ID3 = VBE_DISPI_ID3
Vga.VBE_DISPI_ID4 = VBE_DISPI_ID4
Vga.VBE_DISPI_ID5 = VBE_DISPI_ID5
Vga.VBE_DISPI_DISABLED = VBE_DISPI_DISABLED
Vga.VBE_DISPI_ENABLED = VBE_DISPI_ENABLED
Vga.VBE_DISPI_GETCAPS = VBE_DISPI_GETCAPS
Vga.VBE_DISPI_8BIT_DAC = VBE_DISPI_8BIT_DAC
Vga.VBE_DISPI_LFB_ENABLED = VBE_DISPI_LFB_ENABLED
Vga.VBE_DISPI_NOCLEARMEM = VBE_DISPI_NOCLEARMEM
Vga.VBE_DISPI_LFB_PHYSICAL_ADDRESS = VBE_FRAMEBUFFER_BASE

-- Cheap routing predicate for a Memory/CPU aperture hook. The low VGA aperture
-- is still reported for compatibility; the high LFB is the SVGA addition.
function Vga.containsAddress(addr: number): boolean
	if addr >= VBE_FRAMEBUFFER_BASE and addr < VBE_FRAMEBUFFER_END then
		return true
	end
	const physical = band(addr, 0xFFFFF)
	return physical >= APERTURE_BASE and physical < APERTURE_BASE + APERTURE_SIZE
end

export type Vga = typeof(setmetatable(
	{} :: {
		-- held as any like the other core devices: Memory's typeof-based type
		-- does not surface its metatable methods for cross-module calls
		mem: any,
		modeNumber: number,
		info: ModeInfo,
		crtc: { number },
		crtcIndex: number,
		crtcProtected: boolean,
		seq: { number },
		seqIndex: number,
		gfx: { number },
		gfxIndex: number,
		attr: { number },
		attrIndex: number,
		attrFlipFlop: boolean,
		attrPas: boolean,
		misc: number,
		feature: number,
		dac: buffer,
		dacWriteIndex: number,
		dacReadIndex: number,
		dacWriteComponent: number,
		dacReadComponent: number,
		dacMask: number,
		dacState: number,
		planes: { buffer },
		chain4: buffer,
		latches: { number },
		rgba: buffer,
		widthPx: number,
		heightPx: number,
		blinkPhase: boolean,
		blinkTicks: number,
		dirty: boolean,
		dirtyX0: number,
		dirtyY0: number,
		dirtyX1: number,
		dirtyY1: number,
		statusReads: number,
		clock: number, -- guest time in PIT counts, set by the machine
		nextRetrace: number, -- the guest time from which a retrace is due
		paletteDirty: boolean,
		paletteRGBA: { number },
		color16RGBA: { number },
		latched: { [number]: number },
		vbeIndex: number,
		vbeRegs: { number },
		vbeFramebuffer: buffer,
		vbeLineOffset: number,
		vbeStartAddr: number,
		vbeBankOffset: number,
		vbeInfo: ModeInfo?,
		dac8: boolean,
		dirtyRows: buffer,
		rowsDirty: boolean,
		-- derived by refreshDecode
		decode: number,
		dispStart: number,
		dispPitch: number,
		dispUnit: number,
		dispBytes: number,
		dispPan: number, -- pixels the picture is shifted left
		dispSplit: number, -- first row of the split screen, or heightPx
		dispSplitPan: number, -- dispPan below the split
		-- core/Cirrus.lua state when the machine has a CL-GD5446 (nil: stdvga)
		cirrus: any?,
	},
	Vga
))

function Vga.new(mem: Memory): Vga
	const self = setmetatable({}, Vga) :: any
	self.mem = mem
	self.modeNumber = 0x03
	-- Cloned: a mode record shared across machines would be mutated by checkpoint restore.
	self.info = table.clone(MODES[0x03] :: ModeInfo)
	self.crtc = table.create(25, 0) :: { number }
	self.crtcIndex = 0
	self.crtcProtected = false
	self.seq = table.create(5, 0) :: { number }
	self.seqIndex = 0
	self.gfx = table.create(9, 0) :: { number }
	self.gfxIndex = 0
	self.attr = table.create(21, 0) :: { number }
	self.attrIndex = 0
	self.attrFlipFlop = true
	self.attrPas = true
	self.misc = 0
	self.feature = 0
	self.dac = buffer.create(256 * 3)
	self.dacWriteIndex = 0
	self.dacReadIndex = 0
	self.dacWriteComponent = 0
	self.dacReadComponent = 0
	self.dacMask = 0xFF
	self.dacState = 0x00
	self.planes = {
		buffer.create(PLANE_SIZE),
		buffer.create(PLANE_SIZE),
		buffer.create(PLANE_SIZE),
		buffer.create(PLANE_SIZE),
	}
	self.chain4 = buffer.create(PLANE_SIZE)
	self.latches = table.create(4, 0) :: { number }
	self.rgba = buffer.create(1) -- replaced by setMode
	self.widthPx = 640
	self.heightPx = 480
	self.blinkPhase = true
	self.blinkTicks = 0
	self.dirty = false
	self.dirtyX0 = 0
	self.dirtyY0 = 0
	self.dirtyX1 = 0
	self.dirtyY1 = 0
	self.statusReads = 0
	self.clock = math.huge -- without a machine every retrace is due
	self.nextRetrace = 0
	self.paletteDirty = true
	self.paletteRGBA = table.create(256, 0) :: { number }
	self.color16RGBA = table.create(16, 0) :: { number }
	self.latched = {}
	self.vbeIndex = VBE_DISPI_INDEX_ID
	self.vbeRegs = table.create(16, 0) :: { number }
	self.vbeRegs[VBE_DISPI_INDEX_ID] = VBE_DISPI_ID5
	self.vbeFramebuffer = buffer.create(VBE_VRAM_SIZE)
	self.vbeLineOffset = 0
	self.vbeStartAddr = 0
	self.vbeBankOffset = 0
	self.vbeInfo = nil
	self.dac8 = false
	self.dirtyRows = buffer.create(VBE_MAX_YRES * 4)
	self.rowsDirty = false
	self.decode = 0
	self.dispStart = 0
	self.dispPitch = 0
	self.dispUnit = 0
	self.dispBytes = 0
	self.dispPan = 0
	self.dispSplit = 0
	self.dispSplitPan = 0
	self:resetPalette()
	self:setMode(0x03)
	return self
end

-- ---------------------------------------------------------------- mode state

function Vga.mode(self: Vga): number
	self:syncLegacyMode()
	return self.modeNumber
end

function Vga.modeInfo(self: Vga): ModeInfo
	self:syncLegacyMode()
	const vbe = self.vbeInfo
	if vbe then
		return vbe
	end
	return self.info
end

function Vga.width(self: Vga): number
	self:syncLegacyMode()
	return self.widthPx
end

function Vga.height(self: Vga): number
	self:syncLegacyMode()
	return self.heightPx
end

function Vga.stride(self: Vga): number
	self:syncLegacyMode()
	return self.widthPx * 4
end

function Vga.isVbeEnabled(self: Vga): boolean
	return band(self.vbeRegs[VBE_DISPI_INDEX_ENABLE], VBE_DISPI_ENABLED) ~= 0
end

function Vga.vbeModes(): { VbeMode }
	return VBE_MODES
end

-- Accepts either Vga.vbeModeInfo(mode) or vga:vbeModeInfo(mode); the second form
-- checks the first argument so both call styles work in tests.
function Vga.vbeModeInfo(mode: any, maybeMode: number?): VbeMode?
	const value = if maybeMode ~= nil then maybeMode else mode
	if type(value) ~= "number" then
		return nil
	end
	return VBE_MODE_BY_NUMBER[band(value, 0x3FFF)]
end

function Vga.isTextMode(self: Vga): boolean
	self:syncLegacyMode()
	if self:isVbeEnabled() then
		return false
	end
	return self.info.kind == "text"
end

function Vga.isChain4(self: Vga): boolean
	return band(self.seq[4], 0x08) ~= 0
end

function Vga.isOddEven(self: Vga): boolean
	return not self:isChain4() and band(self.seq[4], 0x04) == 0
end

function Vga.isBlanked(self: Vga): boolean
	if self:isVbeEnabled() then
		-- VBE owns its own enable state; the legacy sequencer/misc blanking
		-- bits are not used by the DISPI path.
		return false
	end
	return not self.attrPas or band(self.seq[1], 0x20) ~= 0 or band(self.misc, 0x02) == 0
end

function Vga.readCrtc(self: Vga, index: number): number
	if band(index, 0x3F) == 0x22 then
		-- Undocumented CRTC 0x22 alias: the graphics-controller latches.
		return self.latches[band(self.gfx[4], 0x03)]
	end
	return band(self.crtc[band(index, 0x1F)] or 0, 0xFF)
end

function Vga.readSeq(self: Vga, index: number): number
	return band(self.seq[band(index, 0x07)] or 0, 0xFF)
end

function Vga.readGfx(self: Vga, index: number): number
	return band(self.gfx[band(index, 0x0F)] or 0, 0xFF)
end

function Vga.readAttr(self: Vga, index: number): number
	return band(self.attr[band(index, 0x1F)] or 0, 0xFF)
end

function Vga.readDac(self: Vga, index: number): (number, number, number)
	const base = band(index, 0xFF) * 3
	return buffer.readu8(self.dac, base),
		buffer.readu8(self.dac, base + 1),
		buffer.readu8(self.dac, base + 2)
end

-- A register that moves or reshapes the picture changed.
local function displayChanged(self: Vga)
	self.decode = 0
	self:markAllDirty()
end

-- ----------------------------------------------------------- Bochs VBE DISPI

function Vga.vbeReadRegister(self: Vga, index: number): number
	if index == VBE_DISPI_INDEX_VIDEO_MEMORY_64K then
		return math.floor(VBE_VRAM_SIZE / 0x10000)
	end
	return band(self.vbeRegs[index] or 0, 0xFFFF)
end

function Vga.vbeReadData(self: Vga): number
	const index = self.vbeIndex
	if band(self.vbeRegs[VBE_DISPI_INDEX_ENABLE], VBE_DISPI_GETCAPS) ~= 0 then
		if index == VBE_DISPI_INDEX_XRES then
			return VBE_MAX_XRES
		elseif index == VBE_DISPI_INDEX_YRES then
			return VBE_MAX_YRES
		elseif index == VBE_DISPI_INDEX_BPP then
			return VBE_MAX_BPP
		end
	end
	return self:vbeReadRegister(index)
end

-- Clamp the DISPI registers the way QEMU does. XRES is eight-pixel aligned,
-- VIRT_WIDTH cannot be narrower than the visible width, and the visible
-- rectangle must fit in VRAM after the start offset.
function Vga.fixupVbe(self: Vga)
	if not self:isVbeEnabled() then
		return
	end
	const regs = self.vbeRegs
	local bpp = regs[VBE_DISPI_INDEX_BPP]
	if bpp == 15 or bpp == 16 or bpp == 24 or bpp == 32 or bpp == 8 or bpp == 4 then
		-- supported
	else
		bpp = 8
		regs[VBE_DISPI_INDEX_BPP] = bpp
	end

	local xres = band(regs[VBE_DISPI_INDEX_XRES], 0xFFF8)
	if xres == 0 then
		xres = 8
	elseif xres > VBE_MAX_XRES then
		xres = VBE_MAX_XRES
	end
	regs[VBE_DISPI_INDEX_XRES] = xres

	local virtWidth = band(regs[VBE_DISPI_INDEX_VIRT_WIDTH], 0xFFF8)
	if virtWidth > VBE_MAX_XRES then
		virtWidth = VBE_MAX_XRES
	end
	if virtWidth < xres then
		virtWidth = xres
	end
	regs[VBE_DISPI_INDEX_VIRT_WIDTH] = virtWidth

	local rowBytes: number
	if bpp == 4 then
		rowBytes = math.ceil(virtWidth / 2)
	elseif bpp == 15 or bpp == 16 then
		rowBytes = virtWidth * 2
	elseif bpp == 24 then
		rowBytes = virtWidth * 3
	elseif bpp == 32 then
		rowBytes = virtWidth * 4
	else
		rowBytes = virtWidth
	end

	const maxY = math.max(1, math.floor(VBE_VRAM_SIZE / rowBytes))
	local yres = regs[VBE_DISPI_INDEX_YRES]
	if yres == 0 then
		yres = 1
	elseif yres > VBE_MAX_YRES then
		yres = VBE_MAX_YRES
	end
	if yres > maxY then
		yres = maxY
	end
	regs[VBE_DISPI_INDEX_YRES] = yres
	regs[VBE_DISPI_INDEX_VIRT_HEIGHT] = maxY

	local xOffset = math.min(regs[VBE_DISPI_INDEX_X_OFFSET], VBE_MAX_XRES)
	local yOffset = math.min(regs[VBE_DISPI_INDEX_Y_OFFSET], VBE_MAX_YRES)
	local xBytes = if bpp == 4
		then math.floor(xOffset / 2)
		elseif bpp == 15 or bpp == 16 then xOffset * 2
		elseif bpp == 24 then xOffset * 3
		elseif bpp == 32 then xOffset * 4
		else xOffset
	local start = xBytes + yOffset * rowBytes
	if start + yres * rowBytes > VBE_VRAM_SIZE then
		yOffset = 0
		start = xBytes
		if start + yres * rowBytes > VBE_VRAM_SIZE then
			xOffset = 0
			start = 0
		end
	end
	regs[VBE_DISPI_INDEX_X_OFFSET] = xOffset
	regs[VBE_DISPI_INDEX_Y_OFFSET] = yOffset
	self.vbeLineOffset = rowBytes
	self.vbeStartAddr = start
end

function Vga.syncVbe(self: Vga)
	if not self:isVbeEnabled() then
		return
	end
	const regs = self.vbeRegs
	const width = regs[VBE_DISPI_INDEX_XRES]
	const height = regs[VBE_DISPI_INDEX_YRES]
	const bpp = regs[VBE_DISPI_INDEX_BPP]
	self.modeNumber = vbeMatchMode(width, height, bpp) or 0x1FF
	self.vbeBankOffset = lshift(band(regs[VBE_DISPI_INDEX_BANK], 0x3F), 16)
	self.widthPx = width
	self.heightPx = height
	if buffer.len(self.rgba) ~= width * height * 4 then
		self.rgba = buffer.create(width * height * 4)
	end
	self.vbeInfo = {
		mode = self.modeNumber,
		kind = "vbe",
		width = width,
		height = height,
		rowBytes = self.vbeLineOffset,
		bitsPerPixel = bpp,
		label = string.format("VBE %dx%d %dbpp", width, height, bpp),
	}
end

local function restoreLegacyGeometry(self: Vga)
	self.vbeInfo = nil
	self.modeNumber = self.info.mode
	self.widthPx = self.info.width
	self.heightPx = self.info.height
	self.rgba = buffer.create(self.widthPx * self.heightPx * 4)
	displayChanged(self)
end

function Vga.writeVbeEnable(self: Vga, value: number)
	const wasEnabled = self:isVbeEnabled()
	const oldDac8 = self.dac8
	self.vbeRegs[VBE_DISPI_INDEX_ENABLE] = band(value, 0xFFFF)
	self.dac8 = band(value, VBE_DISPI_8BIT_DAC) ~= 0
	if self.dac8 ~= oldDac8 then
		self.paletteDirty = true
		displayChanged(self)
	end

	if band(value, VBE_DISPI_ENABLED) ~= 0 then
		if not wasEnabled then
			-- A real DISPI discards the virtual width/offset until enabled.
			self.vbeRegs[VBE_DISPI_INDEX_VIRT_WIDTH] = 0
			self.vbeRegs[VBE_DISPI_INDEX_X_OFFSET] = 0
			self.vbeRegs[VBE_DISPI_INDEX_Y_OFFSET] = 0
		end
		self:fixupVbe()
		self:syncVbe()
		if not wasEnabled and band(value, VBE_DISPI_NOCLEARMEM) == 0 then
			const clearBytes = math.min(self.heightPx * self.vbeLineOffset, VBE_VRAM_SIZE)
			if clearBytes > 0 then
				buffer.fill(self.vbeFramebuffer, 0, 0, clearBytes)
				if self.vbeRegs[VBE_DISPI_INDEX_BPP] == 4 then
					for _, plane in self.planes do
						buffer.fill(plane, 0, 0, math.min(clearBytes // 4, PLANE_SIZE))
					end
				end
			end
		end
		displayChanged(self)
	elseif wasEnabled then
		restoreLegacyGeometry(self)
	end
end

function Vga.vbeWriteRegister(self: Vga, index: number, value: number)
	value = band(value, 0xFFFF)
	const regs = self.vbeRegs
	if index == VBE_DISPI_INDEX_ID then
		if value >= VBE_DISPI_ID0 and value <= VBE_DISPI_ID5 then
			regs[VBE_DISPI_INDEX_ID] = value
		end
	elseif index == VBE_DISPI_INDEX_ENABLE then
		self:writeVbeEnable(value)
	elseif index == VBE_DISPI_INDEX_BANK then
		regs[VBE_DISPI_INDEX_BANK] = band(value, 0x3F)
		self.vbeBankOffset = lshift(regs[VBE_DISPI_INDEX_BANK], 16)
	elseif
		index == VBE_DISPI_INDEX_XRES
		or index == VBE_DISPI_INDEX_YRES
		or index == VBE_DISPI_INDEX_BPP
		or index == VBE_DISPI_INDEX_VIRT_WIDTH
		or index == VBE_DISPI_INDEX_X_OFFSET
		or index == VBE_DISPI_INDEX_Y_OFFSET
	then
		regs[index] = value
		if self:isVbeEnabled() then
			self:fixupVbe()
			self:syncVbe()
			displayChanged(self)
		end
	end
end

function Vga.setVbeMode(self: Vga, width: number, height: number, bpp: number, lfb: boolean?)
	const regs = self.vbeRegs
	regs[VBE_DISPI_INDEX_ENABLE] = 0
	regs[VBE_DISPI_INDEX_XRES] = band(width, 0xFFFF)
	regs[VBE_DISPI_INDEX_YRES] = band(height, 0xFFFF)
	regs[VBE_DISPI_INDEX_BPP] = band(bpp, 0xFF)
	regs[VBE_DISPI_INDEX_BANK] = 0
	regs[VBE_DISPI_INDEX_VIRT_WIDTH] = 0
	regs[VBE_DISPI_INDEX_X_OFFSET] = 0
	regs[VBE_DISPI_INDEX_Y_OFFSET] = 0
	const flags = bor(VBE_DISPI_ENABLED, if lfb then VBE_DISPI_LFB_ENABLED else VBE_DISPI_DISABLED)
	self:writeVbeEnable(flags)
end

function Vga.setMode(self: Vga, mode: number): boolean
	const fullMode = band(mode, 0x7FFF)
	const vbeNumber = band(fullMode, 0x3FFF)
	const vbeMode = VBE_MODE_BY_NUMBER[vbeNumber]
	if vbeMode then
		self:setVbeMode(vbeMode.width, vbeMode.height, vbeMode.bpp, band(fullMode, 0x4000) ~= 0)
		return true
	end
	-- Do not let VBE numbers alias legacy modes through the low byte (0x103
	-- would otherwise land on text mode 3, 0x112 on planar 12h, and so on).
	if vbeNumber >= 0x100 then
		return false
	end

	const key = band(mode, 0xFF)
	const info = MODES[key]
	const registers = MODE_REGISTERS[key]
	if info == nil or registers == nil then
		return false
	end

	-- A standard VGA set-mode leaves DISPI and restores the legacy geometry.
	self.vbeRegs[VBE_DISPI_INDEX_ENABLE] = 0
	self.vbeInfo = nil
	self.dac8 = false
	self.modeNumber = key
	self.info = table.clone(info)
	self.crtcProtected = false
	for index = 0, 24 do
		self.crtc[index] = registers.crtc[index + 1] or 0
	end
	for index = 0, 4 do
		self.seq[index] = registers.seq[index + 1] or 0
	end
	for index = 0, 8 do
		self.gfx[index] = registers.gfx[index + 1] or 0
	end
	for index = 0, 20 do
		self.attr[index] = registers.attr[index + 1] or 0
	end

	self.misc = registers.misc
	self.feature = 0
	self.crtcIndex = 0
	self.seqIndex = 0
	self.gfxIndex = 0
	self.attrIndex = 0
	self.attrFlipFlop = true
	self.attrPas = true
	self.dacWriteIndex = 0
	self.dacReadIndex = 0
	self.dacWriteComponent = 0
	self.dacReadComponent = 0
	self.dacMask = 0xFF
	self.dacState = 0x00
	self.statusReads = 0
	self.nextRetrace = 0
	self.crtcProtected = band(self.crtc[0x11], 0x80) ~= 0

	for plane = 0, 3 do
		self.latches[plane] = 0
		buffer.fill(self.planes[plane + 1], 0, 0, PLANE_SIZE)
	end
	buffer.fill(self.chain4, 0, 0, PLANE_SIZE)

	self.widthPx = info.width
	self.heightPx = info.height
	self.rgba = buffer.create(info.width * info.height * 4)
	self.blinkPhase = true
	self.blinkTicks = 0
	self:resetPalette()
	displayChanged(self)
	return true
end

-- ------------------------------------------------------------------ palette

local function writeDacEntry(dac: buffer, index: number, red: number, green: number, blue: number)
	const base = index * 3
	buffer.writeu8(dac, base, band(red, 0x3F))
	buffer.writeu8(dac, base + 1, band(green, 0x3F))
	buffer.writeu8(dac, base + 2, band(blue, 0x3F))
end

-- BIOS mode 3/12h palette: the first 64 DAC entries are the EGA gamut. Text
-- mode maps attributes 8..15 to 0x38..0x3F and brown to 0x14, so those entries
-- must be populated even though mode 12h only uses 0x00..0x0F.
function Vga.loadEgaPalette(self: Vga)
	for index = 0, 255 do
		writeDacEntry(self.dac, index, 0, 0, 0)
	end
	for index = 0, 63 do
		if index == 0x14 then
			writeDacEntry(self.dac, index, 42, 21, 0)
		elseif index >= 0x38 then
			const rgb = EGA_RGB[index - 0x38 + 9]
			writeDacEntry(self.dac, index, rgb[1], rgb[2], rgb[3])
		else
			const rgb = EGA_RGB[index % 16 + 1]
			writeDacEntry(self.dac, index, rgb[1], rgb[2], rgb[3])
		end
	end
	self.paletteDirty = true
end

-- Mode 13h/8bpp default: EGA 0..15, 16 grey levels, a 6x6x6 colour cube,
-- then eight black entries (the BIOS 256-colour table).
function Vga.loadVga256Palette(self: Vga)
	for index = 0, 255 do
		if index < 16 then
			const rgb = EGA_RGB[index + 1]
			writeDacEntry(self.dac, index, rgb[1], rgb[2], rgb[3])
		elseif index < 32 then
			const grey = math.floor((index - 16) * 63 / 15 + 0.5)
			writeDacEntry(self.dac, index, grey, grey, grey)
		elseif index < 248 then
			const cube = index - 32
			const red = CUBE_LEVELS[math.floor(cube / 36) + 1]
			const green = CUBE_LEVELS[math.floor(cube / 6) % 6 + 1]
			const blue = CUBE_LEVELS[cube % 6 + 1]
			writeDacEntry(self.dac, index, red, green, blue)
		else
			writeDacEntry(self.dac, index, 0, 0, 0)
		end
	end
	self.paletteDirty = true
end

function Vga.resetPalette(self: Vga)
	if self.info.kind == "linear" then
		self:loadVga256Palette()
	else
		self:loadEgaPalette()
	end
end

function Vga.ensurePalette(self: Vga): RenderCache
	const cache = renderCache(self)
	if not self.paletteDirty and cache.paletteReady then
		return cache
	end
	for index = 0, 255 do
		const base = index * 3
		local red = buffer.readu8(self.dac, base)
		local green = buffer.readu8(self.dac, base + 1)
		local blue = buffer.readu8(self.dac, base + 2)
		if not self.dac8 then
			red = dac6To8(red)
			green = dac6To8(green)
			blue = dac6To8(blue)
		end
		self.paletteRGBA[index + 1] = rgbaWord(red, green, blue)
	end
	for index = 0, 255 do
		buffer.writeu32(cache.palette, index * 4, self.paletteRGBA[band(index, self.dacMask) + 1])
	end
	-- 16-colour palette selection: AR10 bit 7 picks the 16-bank/4-bit mode,
	-- otherwise the attribute entry supplies six bits and AR14 bits 2-3 add
	-- the two bank bits. This mirrors Bochs' get_vga_pixel path. AR14 is zero
	-- in the standard modes, so the common case stays a direct 0..63 lookup.
	const modeControl = self.attr[0x10]
	const colorSelect = band(self.attr[0x14], 0x0F)
	for index = 0, 15 do
		const paletteValue = band(self.attr[index], 0x3F)
		local dacIndex: number
		if band(modeControl, 0x80) ~= 0 then
			dacIndex = bor(band(paletteValue, 0x0F), lshift(band(colorSelect, 0x0F), 4))
		else
			dacIndex = bor(band(paletteValue, 0x3F), lshift(band(colorSelect, 0x0C), 4))
		end
		dacIndex = band(dacIndex, self.dacMask)
		self.color16RGBA[index + 1] = self.paletteRGBA[dacIndex + 1]
	end
	for pair = 0, 255 do
		buffer.writeu32(cache.pairs, pair * 8, self.color16RGBA[band(pair, 0x0F) + 1])
		buffer.writeu32(cache.pairs, pair * 8 + 4, self.color16RGBA[rshift(pair, 4) + 1])
	end
	cache.paletteReady = true
	self.paletteDirty = false
	return cache
end

-- 8-bit RGB for a DAC index (the snapshot path uses the same expansion).
function Vga.paletteColor(self: Vga, index: number): (number, number, number)
	const red, green, blue = self:readDac(band(index, self.dacMask))
	if self.dac8 then
		return red, green, blue
	end
	return dac6To8(red), dac6To8(green), dac6To8(blue)
end

-- ------------------------------------------------------------- dirty tracking
--
-- Two parts: "the whole frame" (mode, palette and scroll changes) and, for
-- guest writes, a span per scanline. dirtyRows holds two u16 per scanline,
-- 0xFFFF - x0 and x1, so that all-zero means clean and both only grow.

function Vga.markAllDirty(self: Vga)
	self.dirty = true
	self.dirtyX0 = 0
	self.dirtyY0 = 0
	self.dirtyX1 = self.widthPx
	self.dirtyY1 = self.heightPx
	if self.rowsDirty then
		self.rowsDirty = false
		buffer.fill(self.dirtyRows, 0, 0)
	end
end

local function markRow(self: Vga, y: number, x0: number, x1: number)
	const rows = self.dirtyRows
	const at = y * 4
	if 0xFFFF - x0 > buffer.readu16(rows, at) then
		buffer.writeu16(rows, at, 0xFFFF - x0)
	end
	if x1 > buffer.readu16(rows, at + 2) then
		buffer.writeu16(rows, at + 2, x1)
	end
	self.rowsDirty = true
end

function Vga.markDirtyRect(self: Vga, x: number, y: number, width: number, height: number)
	const x0 = math.max(0, math.floor(x))
	const x1 = math.min(self.widthPx, math.floor(x + width))
	if x1 <= x0 then
		return
	end
	for row = math.max(0, math.floor(y)), math.min(self.heightPx, math.floor(y + height)) - 1 do
		markRow(self, row, x0, x1)
	end
end

-- Take the dirty state as a few rectangles: neighbouring scanlines share one,
-- so a change at the top and one at the bottom do not repaint what is between.
function Vga.consumeDirtyRects(self: Vga): { DirtyRect }
	self:syncLegacyMode()
	if self.info.kind == "cga" and not self:isVbeEnabled() then
		self:markCgaChanges()
	end
	const out: { DirtyRect } = {}
	if self.dirty then
		self.dirty = false
		-- A partial rectangle only comes from a snapshot older than dirtyRows.
		self:markDirtyRect(
			self.dirtyX0,
			self.dirtyY0,
			self.dirtyX1 - self.dirtyX0,
			self.dirtyY1 - self.dirtyY0
		)
	end
	if not self.rowsDirty then
		return out
	end

	const rows = self.dirtyRows
	local top, bottom = -1, -1
	local left, right = 0, 0
	for y = 0, self.heightPx - 1 do
		const x1 = buffer.readu16(rows, y * 4 + 2)
		if x1 == 0 then
			continue
		end
		const x0 = 0xFFFF - buffer.readu16(rows, y * 4)
		if top >= 0 and y - bottom <= DIRTY_ROW_GAP then
			left = math.min(left, x0)
			right = math.max(right, x1)
		else
			if top >= 0 then
				out[#out + 1] =
					{ x = left, y = top, width = right - left, height = bottom - top + 1 }
			end
			top = y
			left = x0
			right = x1
		end
		bottom = y
	end
	if top >= 0 then
		out[#out + 1] = { x = left, y = top, width = right - left, height = bottom - top + 1 }
	end
	self.rowsDirty = false
	buffer.fill(rows, 0, 0)
	return out
end

-- The same as one bounding rectangle.
function Vga.consumeDirty(self: Vga): DirtyRect?
	const rects = self:consumeDirtyRects()
	if #rects == 0 then
		return nil
	end
	local x0, y0, x1, y1 = math.huge, math.huge, 0, 0
	for _, rect in rects do
		x0 = math.min(x0, rect.x)
		y0 = math.min(y0, rect.y)
		x1 = math.max(x1, rect.x + rect.width)
		y1 = math.max(y1, rect.y + rect.height)
	end
	return { x = x0, y = y0, width = x1 - x0, height = y1 - y0 }
end

-- Bytes between consecutive scanlines in the legacy framebuffer. CRTC 0x13
-- counts words of the active addressing size: 2 bytes in byte mode, 4 in word
-- mode, 8 in doubleword mode. The fallback keeps malformed offset-0 modes
-- usable.
local function legacyLineStride(self: Vga, fallbackWidth: number): number
	local offset = band(self.crtc[0x13], 0xFF) * 2
	if band(self.crtc[0x14], 0x40) ~= 0 then
		offset *= 4
	elseif band(self.crtc[0x17], 0x40) == 0 then
		offset *= 2
	end
	if offset > 0 then
		return offset
	end
	return math.max(1, math.ceil(fallbackWidth / 8))
end

local function setGeometry(self: Vga, info: ModeInfo)
	const current = self.info
	if
		self.modeNumber == info.mode
		and current.kind == info.kind
		and current.width == info.width
		and current.height == info.height
		and current.rowBytes == info.rowBytes
		and current.bitsPerPixel == info.bitsPerPixel
	then
		current.label = info.label -- 80x25 and 80x50 only differ here
		return
	end
	self.info = info
	self.modeNumber = info.mode
	self.widthPx = info.width
	self.heightPx = info.height
	self.rgba = buffer.create(info.width * info.height * 4)
	displayChanged(self)
end

-- Displayed scanlines (CRTC 12 with its overflow bits in 07).
local function verticalLines(self: Vga): number
	return band(self.crtc[0x12], 0xFF)
		+ lshift(band(self.crtc[0x07], 0x02), 7)
		+ lshift(band(self.crtc[0x07], 0x40), 3)
		+ 1
end

-- Text geometry: CRTC 01 counts the columns and 09 gives the font height, so
-- 43 and 50 lines are the 25-line mode with an 8-line font.
local function syncTextMode(self: Vga)
	const columns = band(self.crtc[0x01], 0xFF) + 1
	const cellHeight = band(self.crtc[0x09], 0x1F) + 1
	local lines = verticalLines(self)
	if band(self.crtc[0x09], 0x80) ~= 0 then
		lines //= 2
	end
	const rows = lines // cellHeight
	const mono = band(self.gfx[6], 0x0C) == 0x08
	-- In the middle of a mode set the registers of two modes mix; keep the
	-- last text geometry, or the standard one, until they make sense again.
	const valid = columns >= 40 and columns <= 160 and rows >= 1 and lines >= 200 and lines <= 1200
	if not valid then
		if self.info.kind ~= "text" then
			setGeometry(self, table.clone(MODES[0x03] :: ModeInfo))
		end
		return
	end
	setGeometry(self, {
		mode = if mono then 0x07 elseif columns == 40 then 0x01 else 0x03,
		kind = "text",
		width = columns * TEXT_CELL_WIDTH,
		height = rows * cellHeight,
		rowBytes = columns,
		bitsPerPixel = 4,
		label = string.format("text %dx%d", columns, rows),
	})
end

-- A real VGA BIOS programs the controllers through the I/O ports; it does not
-- call setMode. Infer the legacy mode from the register state so a guest mode
-- set (notably INT 10h AX=0012) reaches the planar renderer. This is also the
-- reason the standard-mode register tables above mirror SeaVGABIOS.
--
-- Only the geometry and kind are refreshed. Plane contents, latches, the DAC
-- and the chain4 buffer survive, because the BIOS has already programmed them
-- (and may have written font/pixel data) by the time the host presents a frame.
function Vga.syncLegacyMode(self: Vga)
	if self:isVbeEnabled() then
		return
	end

	-- GC6 bit 0 (alpha disable) and AR10 bit 0 (graphics mode) both report
	-- graphics. Require agreement: font loading in text mode briefly changes
	-- GC6 for the A0000 plane-2 window while AR10 stays alphanumeric, and that
	-- must not flip the host to a 640x480 planar frame.
	const graphics = band(self.gfx[6], 0x01) ~= 0 and band(self.attr[0x10], 0x01) ~= 0
	if not graphics then
		syncTextMode(self)
		return
	end

	const chain4 = self:isChain4()
	-- 256-colour shift mode without chain-4 is unchained "mode X": 8bpp
	-- pixels spread across the four planes (x & 3 picks the plane).
	const shift256 = band(self.gfx[5], 0x40) ~= 0
	local width = (band(self.crtc[0x01], 0xFF) + 1) * 8
	if shift256 then
		-- 256-colour shift mode clocks two pixels per dot clock, so the CRTC
		-- horizontal display count is twice the visible pixel width.
		width = math.floor(width / 2)
	end
	const verticalDisplay = verticalLines(self)
	-- CGA modes 4 to 6: the B8000 window, with the even lines at B8000 and the
	-- odd ones at BA000 (CRTC 17 bit 0 clear: the row scan replaces address
	-- bit 13). Every row scan is a line of its own then.
	const cga = not chain4
		and not shift256
		and band(self.gfx[6], 0x0C) == 0x0C
		and band(self.crtc[0x17], 0x01) == 0
	const scanLines = if cga then 1 else band(self.crtc[0x09], 0x1F) + 1
	local height = math.floor(verticalDisplay / scanLines)
	if band(self.crtc[0x09], 0x80) ~= 0 then
		-- Scan doubling repeats each source line twice.
		height = math.floor(height / 2)
	end
	-- A half-programmed mode-set sequence can momentarily look like a
	-- 640x25 planar mode (text CRTC values with the graphics bits already
	-- set). Every supported VGA graphics mode is at least 200 lines; ignore
	-- implausible geometry until the CRTC writes catch up.
	if width < 8 or height < 100 then
		return
	end
	width = math.min(width, VBE_MAX_XRES)
	height = math.min(height, VBE_MAX_YRES)

	local kind: ModeKind = if chain4 then "linear" elseif cga then "cga" else "planar"
	const bitsPerPixel = if chain4 or shift256
		then 8
		elseif not cga then 4
		elseif band(self.gfx[5], 0x20) ~= 0 then 2
		else 1
	const lineStride = legacyLineStride(self, width)
	const rowBytes = if chain4 then math.max(width, lineStride) else lineStride

	-- Name the standard planar modes when the geometry matches. AR12 tells
	-- the 1bpp variants (0x0F/0x11) apart from the 16-colour ones
	-- (0x10/0x12); both use the same four-plane renderer with plane masking.
	local modeNumber = 0x1FF
	if kind == "planar" and bitsPerPixel == 4 then
		const planeEnable = band(self.attr[0x12], 0x0F)
		if width == 320 and height == 200 then
			modeNumber = 0x0D
		elseif width == 640 and height == 200 then
			modeNumber = 0x0E
		elseif width == 640 and height == 350 then
			modeNumber = if planeEnable == 0x01 then 0x0F else 0x10
		elseif width == 640 and height == 480 then
			modeNumber = if planeEnable == 0x01 then 0x11 else 0x12
		elseif width == 800 and height == 600 then
			modeNumber = 0x6A
		end
	elseif kind == "linear" and width == 320 and height == 200 then
		modeNumber = 0x13
	elseif kind == "cga" and height == 200 then
		modeNumber = if bitsPerPixel == 2 then 0x04 else 0x06
	end

	setGeometry(self, {
		mode = modeNumber,
		kind = kind,
		width = width,
		height = height,
		rowBytes = rowBytes,
		bitsPerPixel = bitsPerPixel,
		label = if kind == "planar" and bitsPerPixel == 8
			then string.format("%dx%d unchained", width, height)
			else string.format("%dx%d %s", width, height, kind),
	})
end

-- ------------------------------------------------------------ memory aperture

-- How the A0000 window is decoded and where the display reads from. Derived
-- from the mode registers on first use after one of them changes (decode = 0),
-- so a machine restored from a snapshot works it out again.
const DECODE_CLOSED = 1 -- Miscellaneous Output bit 1 clear: host access off
const DECODE_PACKED = 2 -- DISPI banked window into the linear framebuffer
const DECODE_LINEAR = 3
const DECODE_PLANAR = 4
const DECODE_ODD_EVEN = 5

-- DISPI 4bpp is the ordinary four-plane layout behind A0000, as on Bochs/QEMU.
local function isVbePacked(self: Vga): boolean
	return self:isVbeEnabled() and self.vbeRegs[VBE_DISPI_INDEX_BPP] ~= 4
end

-- Pixels the picture is shifted left (attribute register 13), the first row of
-- the split screen (heightPx without one) and the shift below it. The CRTC line
-- compare counts scanlines; from the line after it the display restarts at
-- address 0, unpanned if attribute register 10 bit 5 is set.
local function panAndSplit(self: Vga): (number, number, number)
	const height = self.heightPx
	const kind = self.info.kind
	if self:isVbeEnabled() or (kind ~= "planar" and kind ~= "linear") then
		return 0, height, 0
	end
	local pan = band(self.attr[0x13], 0x07)
	if self.info.bitsPerPixel == 8 then
		pan = rshift(pan, 1) -- counts half pixels in the 256-colour modes
	end
	const cell = self.crtc[0x09]
	const compare = band(self.crtc[0x18], 0xFF)
		+ lshift(band(self.crtc[0x07], 0x10), 4)
		+ lshift(band(cell, 0x40), 3)
	local linesPerRow = band(cell, 0x1F) + 1
	if band(cell, 0x80) ~= 0 then
		linesPerRow *= 2
	end
	const split = math.min(height, (compare + 1) // linesPerRow)
	return pan, split, if band(self.attr[0x10], 0x20) ~= 0 then 0 else pan
end

local function refreshDecode(self: Vga): number
	local decode: number
	if isVbePacked(self) then
		decode = DECODE_PACKED
		self.dispStart = self.vbeStartAddr
		self.dispPitch = self.vbeLineOffset
		self.dispUnit = rshift(self.vbeRegs[VBE_DISPI_INDEX_BPP] + 7, 3) -- bytes per pixel
	else
		const vbe = self:isVbeEnabled()
		const linear = not vbe and (self.info.kind == "linear" or self:isChain4())
		if band(self.misc, 0x02) == 0 then
			decode = DECODE_CLOSED
		elseif linear then
			decode = DECODE_LINEAR
		elseif not vbe and self:isOddEven() then
			decode = DECODE_ODD_EVEN
		else
			decode = DECODE_PLANAR
		end
		self.dispStart = self:displayStartBytes()
		self.dispPitch = self:displayPitch()
		-- pixels per host byte; 0 in text mode, where A0000 writes load fonts
		self.dispUnit = if vbe
			then 8
			elseif linear then 1
			elseif self.info.kind == "text" then 0
			elseif self.info.bitsPerPixel == 8 then 4
			else 8
	end
	self.dispBytes = self.dispPitch * self.heightPx
	self.dispPan, self.dispSplit, self.dispSplitPan = panAndSplit(self)
	self.decode = decode
	return decode
end

-- markPlaneByte for a panned picture or a split screen: one part of it, `rows`
-- lines from line `top` that show the plane from address `start`.
local function markPlanePart(
	self: Vga,
	offset: number,
	start: number,
	top: number,
	rows: number,
	pan: number
)
	const pitch = self.dispPitch
	const unit = self.dispUnit
	const width = self.widthPx
	local relative = band(offset - start, 0xFFFF)
	while relative < rows * pitch + pan do
		const y = relative // pitch
		const x = (relative - y * pitch) * unit - pan
		if y < rows and x < width and x + unit > 0 then
			markRow(self, top + y, math.max(x, 0), math.min(x + unit, width))
		end
		-- The bytes after the end of a line show on it when panned.
		const after = pitch * unit + x
		if y > 0 and after < width then
			markRow(self, top + y - 1, after, math.min(after + unit, width))
		end
		relative += 0x10000
	end
end

-- Dirty marking for one byte of a 64 KiB plane. The display address wraps at
-- 64 KiB, so a tall virtual screen can show the same byte on two scanlines.
local function markPlaneByte(self: Vga, offset: number)
	const unit = self.dispUnit
	if unit == 0 then
		self:markAllDirty()
		return
	end
	const split = self.dispSplit
	if split < self.heightPx or self.dispPan ~= 0 then
		markPlanePart(self, offset, self.dispStart, 0, split, self.dispPan)
		markPlanePart(self, offset, 0, split, self.heightPx - split, self.dispSplitPan)
		return
	end
	const limit = self.dispBytes
	const pitch = self.dispPitch
	local relative = offset - self.dispStart
	if relative < 0 then
		relative += 0x10000
	end
	while relative < limit do
		const y = relative // pitch
		const x = (relative - y * pitch) * unit
		if x < self.widthPx then
			markRow(self, y, x, x + unit)
		end
		relative += 0x10000
	end
end

-- Dirty marking for `length` bytes of the linear framebuffer.
local function markPackedWrite(self: Vga, offset: number, length: number)
	const decode = if self.decode == 0 then refreshDecode(self) else self.decode
	if decode ~= DECODE_PACKED then
		return
	end
	local first = offset - self.dispStart
	local last = first + length - 1
	if last < 0 or first >= self.dispBytes then
		return
	end
	first = math.max(first, 0)
	last = math.min(last, self.dispBytes - 1)
	const pitch = self.dispPitch
	const unit = self.dispUnit
	const width = self.widthPx
	const y0 = first // pitch
	const y1 = last // pitch
	const x0 = (first - y0 * pitch) // unit
	const x1 = math.min((last - y1 * pitch) // unit + 1, width)
	if y0 == y1 then
		if x0 < width then
			markRow(self, y0, x0, x1)
		end
		return
	end
	-- A span over several scanlines: the tail of the first, every row between
	-- and the head of the last.
	const edge = math.min((pitch - 1) // unit + 1, width)
	if x0 < edge then
		markRow(self, y0, x0, edge)
	end
	for y = y0 + 1, y1 - 1 do
		markRow(self, y, 0, edge)
	end
	markRow(self, y1, 0, x1)
end

-- Dirty marking for a framebuffer write made outside the Vga entry points
-- (core/Cirrus.lua writes VRAM directly).
function Vga.markVbeWrite(self: Vga, offset: number, length: number)
	markPackedWrite(self, offset, length)
end

-- Dirty marking for a rectangle of `rows` lines of `length` bytes, `pitch`
-- bytes apart (a Cirrus BitBLT destination).
function Vga.markVbeRect(self: Vga, offset: number, length: number, rows: number, pitch: number)
	for row = 0, rows - 1 do
		markPackedWrite(self, offset + row * pitch, length)
	end
end

-- The CRTC start address is a memory-address counter. Its unit depends on the
-- addressing mode: CRTC 0x14 bit 6 selects doubleword (x4), otherwise CRTC
-- 0x17 bit 6 selects byte (x1) or word (x2). Mode 12h is byte mode, mode 13h
-- is doubleword mode, and text mode is word mode. Getting this wrong makes
-- page flipping and hardware panning show the wrong scanlines.
function Vga.displayStartBytes(self: Vga): number
	if self:isVbeEnabled() then
		return self.vbeStartAddr // 4 -- DISPI 4bpp: one byte per plane
	end
	const words = bor(lshift(band(self.crtc[0x0C], 0xFF), 8), band(self.crtc[0x0D], 0xFF))
	local shift = 1
	if band(self.crtc[0x14], 0x40) ~= 0 then
		shift = 2
	elseif band(self.crtc[0x17], 0x40) ~= 0 then
		shift = 0
	end
	-- CRTC 08 bits 5-6 pan by whole bytes.
	return band(lshift(words + band(rshift(self.crtc[0x08], 5), 3), shift), 0xFFFF)
end

-- Bytes of one plane (of the chain-4 buffer in linear modes) per scanline,
-- never less than the visible width.
function Vga.displayPitch(self: Vga): number
	if self:isVbeEnabled() then
		return self.vbeLineOffset // 4
	end
	const visible = if self.info.kind == "linear" or self:isChain4()
		then self.widthPx
		elseif self.info.bitsPerPixel == 8 then math.ceil(self.widthPx / 4)
		else math.ceil(self.widthPx / 8)
	return math.max(visible, legacyLineStride(self, self.widthPx))
end

local function planarRead(self: Vga, offset: number, oddEven: boolean): number
	const gfx = self.gfx
	const planes = self.planes
	const latches = self.latches
	-- In odd/even mode host A0 selects the even (0/2) or odd (1/3) plane group
	-- and is not part of the byte address.
	const address = if oddEven then band(offset, 0xFFFE) else offset
	const p0 = buffer.readu8(planes[1], address)
	const p1 = buffer.readu8(planes[2], address)
	const p2 = buffer.readu8(planes[3], address)
	const p3 = buffer.readu8(planes[4], address)
	latches[0] = p0
	latches[1] = p1
	latches[2] = p2
	latches[3] = p3

	-- Graphics Controller mode bit 3 selects colour-compare reads. Despite its
	-- name, GC7 is a compare-enable mask: a set bit means that plane takes part
	-- in the comparison, a clear bit is ignored (Bochs and FreeVGA agree).
	if band(gfx[5], 0x08) ~= 0 then
		const latch = p0 + p1 * 0x100 + p2 * 0x10000 + p3 * 0x1000000
		const compare = PLANE_BYTES[band(gfx[2], 0x0F) + 1]
		const differs = band(bxor(latch, compare), PLANE_BYTES[band(gfx[7], 0x0F) + 1])
		const folded = bor(differs, rshift(differs, 16))
		return bxor(band(bor(folded, rshift(folded, 8)), 0xFF), 0xFF)
	end

	local plane = band(gfx[4], 0x03)
	if oddEven then
		plane = bor(band(plane, 0x02), band(offset, 0x01))
	end
	return if plane == 0 then p0 elseif plane == 1 then p1 elseif plane == 2 then p2 else p3
end

-- What one host byte becomes in the write pipeline, all four planes at once:
-- plane p is byte p of a 32-bit word.
local function pipeline(self: Vga, value: number): number
	const gfx = self.gfx
	const latches = self.latches
	const latch = latches[0] + latches[1] * 0x100 + latches[2] * 0x10000 + latches[3] * 0x1000000
	const writeMode = band(gfx[5], 0x03)
	local written: number
	if writeMode == 1 then
		-- Write mode 1: copy the latches; CPU data is ignored.
		written = latch
	else
		const control = gfx[3]
		local bitMask = band(gfx[8], 0xFF)
		if writeMode == 2 then
			-- Write mode 2: one data bit expands to a full plane byte.
			written = PLANE_BYTES[band(value, 0x0F) + 1]
		else
			local data = band(value, 0xFF)
			const rotate = band(control, 0x07)
			if rotate ~= 0 then
				data = band(bor(rshift(data, rotate), lshift(data, 8 - rotate)), 0xFF)
			end
			if writeMode == 3 then
				-- Write mode 3: set/reset is always the source (Enable
				-- Set/Reset is ignored), the rotated CPU byte AND bit mask
				-- selects source bits, and the latches supply the rest. Bochs
				-- and QEMU both run the logical-operation stage here even
				-- though FreeVGA only documents it for modes 0 and 2.
				bitMask = band(bitMask, data)
				written = PLANE_BYTES[band(gfx[0], 0x0F) + 1]
			else
				-- Write mode 0: set/reset or the rotated CPU byte, per plane.
				written = data * 0x01010101
				const enable = band(gfx[1], 0x0F)
				if enable ~= 0 then
					const setReset = PLANE_BYTES[band(gfx[0], 0x0F) + 1]
					written = bxor(written, band(bxor(written, setReset), PLANE_BYTES[enable + 1]))
				end
			end
		end
		const operation = band(control, 0x18)
		if operation == 0x08 then
			written = band(written, latch)
		elseif operation == 0x10 then
			written = bor(written, latch)
		elseif operation == 0x18 then
			written = bxor(written, latch)
		end
		if bitMask ~= 0xFF then
			written = bxor(latch, band(bxor(written, latch), bitMask * 0x01010101))
		end
	end
	return written
end

local function planarWrite(self: Vga, offset: number, value: number, oddEven: boolean)
	local mapMask = band(self.seq[2], 0x0F)
	local address = offset
	if oddEven then
		mapMask = band(mapMask, if band(offset, 0x01) ~= 0 then 0x0A else 0x05)
		address = band(offset, 0xFFFE)
	end
	if mapMask == 0 then
		return
	end
	const written = pipeline(self, value)
	const planes = self.planes
	if band(mapMask, 1) ~= 0 then
		buffer.writeu8(planes[1], address, band(written, 0xFF))
	end
	if band(mapMask, 2) ~= 0 then
		buffer.writeu8(planes[2], address, band(rshift(written, 8), 0xFF))
	end
	if band(mapMask, 4) ~= 0 then
		buffer.writeu8(planes[3], address, band(rshift(written, 16), 0xFF))
	end
	if band(mapMask, 8) ~= 0 then
		buffer.writeu8(planes[4], address, rshift(written, 24))
	end
	markPlaneByte(self, address)
end

function Vga.read8(self: Vga, addr: number): number
	if addr >= VBE_FRAMEBUFFER_BASE then
		if addr >= VBE_FRAMEBUFFER_END then
			return 0xFF
		end
		return buffer.readu8(self.vbeFramebuffer, addr - VBE_FRAMEBUFFER_BASE)
	end
	const decode = if self.decode == 0 then refreshDecode(self) else self.decode
	const offset = band(addr, 0xFFFF)
	if decode == DECODE_PLANAR then
		return planarRead(self, offset, false)
	elseif decode == DECODE_PACKED then
		return buffer.readu8(self.vbeFramebuffer, self.vbeBankOffset + offset)
	elseif decode == DECODE_LINEAR then
		-- Chain-4 reads select one plane per host byte. The chain4 buffer is
		-- the byte sequence the guest sees, so the four latches are the
		-- aligned group of four entries.
		const base = band(offset, 0xFFFC)
		for plane = 0, 3 do
			self.latches[plane] = buffer.readu8(self.chain4, base + plane)
		end
		return buffer.readu8(self.chain4, offset)
	elseif decode == DECODE_ODD_EVEN then
		return planarRead(self, offset, true)
	end
	return 0xFF
end

function Vga.write8(self: Vga, addr: number, value: number)
	if addr >= VBE_FRAMEBUFFER_BASE then
		if addr < VBE_FRAMEBUFFER_END then
			const linear = addr - VBE_FRAMEBUFFER_BASE
			buffer.writeu8(self.vbeFramebuffer, linear, band(value, 0xFF))
			markPackedWrite(self, linear, 1)
		end
		return
	end
	const decode = if self.decode == 0 then refreshDecode(self) else self.decode
	const offset = band(addr, 0xFFFF)
	if decode == DECODE_PLANAR then
		planarWrite(self, offset, value, false)
	elseif decode == DECODE_PACKED then
		const linear = self.vbeBankOffset + offset
		buffer.writeu8(self.vbeFramebuffer, linear, band(value, 0xFF))
		markPackedWrite(self, linear, 1)
	elseif decode == DECODE_LINEAR then
		-- In chain-4 the low address bits select the plane, so the map mask
		-- applies per host byte (QEMU behaves this way; mode 13h enables all
		-- four planes).
		if self:isChain4() and band(self.seq[2], lshift(1, band(offset, 0x03))) == 0 then
			return
		end
		buffer.writeu8(self.chain4, offset, band(value, 0xFF))
		markPlaneByte(self, offset)
	elseif decode == DECODE_ODD_EVEN then
		planarWrite(self, offset, value, true)
	end
end

-- Linear framebuffer offset of a `length`-byte access, or -1 when it has to be
-- split into bytes (planar and chain-4 windows, or the end of a window).
local function packedOffset(self: Vga, addr: number, length: number): number
	if addr >= VBE_FRAMEBUFFER_BASE then
		const linear = addr - VBE_FRAMEBUFFER_BASE
		return if linear + length <= VBE_VRAM_SIZE then linear else -1
	end
	const decode = if self.decode == 0 then refreshDecode(self) else self.decode
	const offset = band(addr, 0xFFFF)
	if decode == DECODE_PACKED and offset + length <= APERTURE_SIZE then
		return self.vbeBankOffset + offset
	end
	return -1
end

-- For core/Fast.lua, which copies whole runs: see Aperture in core/Memory.lua.
function Vga.direct(self: Vga, addr: number, length: number, write: boolean): (number, buffer)
	if addr < VBE_FRAMEBUFFER_BASE then
		const decode = if self.decode == 0 then refreshDecode(self) else self.decode
		const offset = band(addr, 0xFFFF)
		if decode == DECODE_LINEAR and offset + length <= APERTURE_SIZE then
			const masked = write and self:isChain4() and band(self.seq[2], 0x0F) ~= 0x0F
			return if masked then -1 else offset, self.chain4
		end
	end
	return packedOffset(self, addr, length), self.vbeFramebuffer
end

-- Dirty marking for `length` bytes of the window that were written in one go.
local function markPlaneRun(self: Vga, offset: number, length: number)
	const pitch = self.dispPitch
	const unit = self.dispUnit
	const width = self.widthPx
	const relative = offset - self.dispStart
	if
		unit > 0
		and self.dispSplit >= self.heightPx
		and self.dispPan == 0
		and self.dispBytes <= 0x10000
		and relative >= 0
	then
		-- One scanline at a time.
		local from = relative
		const stop = math.min(relative + length, self.dispBytes)
		while from < stop do
			const y = from // pitch
			const column = from - y * pitch
			const run = math.min(pitch - column, stop - from)
			const x = column * unit
			if x < width then
				-- Up to the end of the last byte on the line, as markPlaneByte does.
				markRow(self, y, x, math.min(x + run * unit, width + -width % unit))
			end
			from += run
		end
		return
	end
	for byte = offset, offset + (if unit == 0 then 1 else length) - 1 do
		markPlaneByte(self, byte)
	end
end

function Vga.noteWrite(self: Vga, offset: number, length: number, at: buffer)
	if at == self.chain4 then
		markPlaneRun(self, offset, length)
	else
		markPackedWrite(self, offset, length)
	end
end

function Vga.noteRead(self: Vga, offset: number, length: number, at: buffer)
	if at == self.chain4 then
		const last = band(offset + length - 1, 0xFFFC)
		for plane = 0, 3 do
			self.latches[plane] = buffer.readu8(at, last + plane)
		end
	end
end

-- String instructions on planar memory (mode 12h, mode X) for core/Fast.lua: see
-- Aperture in core/Memory.lua.
local function planarDecode(self: Vga, addr: number): (boolean, boolean)
	const decode = if self.decode == 0 then refreshDecode(self) else self.decode
	return addr < TEXT_BASE and (decode == DECODE_PLANAR or decode == DECODE_ODD_EVEN),
		decode == DECODE_ODD_EVEN
end

function Vga.cardFill(self: Vga, addr: number, value: number, bytes: number, size: number): boolean
	const planar, oddEven = planarDecode(self, addr)
	if not planar then
		return false
	end
	const offset = band(addr, 0xFFFF)
	const low = band(value, 0xFF)
	if
		not oddEven
		and (
			size == 1
			or (size == 2 and band(value, 0xFFFF) == low * 0x101)
			or (size == 4 and value == low * 0x1010101)
		)
	then
		const mapMask = band(self.seq[2], 0x0F)
		if mapMask ~= 0 then
			const written = pipeline(self, low)
			for plane = 0, 3 do
				if band(rshift(mapMask, plane), 1) ~= 0 then
					const data = band(rshift(written, plane * 8), 0xFF)
					buffer.fill(self.planes[plane + 1], offset, data, bytes)
				end
			end
			markPlaneRun(self, offset, bytes)
		end
		return true
	end
	for index = 0, bytes - 1 do
		planarWrite(self, offset + index, rshift(value, index % size * 8), oddEven)
	end
	return true
end

function Vga.cardWrite(self: Vga, addr: number, from: buffer, at: number, bytes: number): boolean
	const planar, oddEven = planarDecode(self, addr)
	if not planar then
		return false
	end
	const offset = band(addr, 0xFFFF)
	const gfx = self.gfx
	if
		not oddEven
		and band(gfx[5], 0x03) == 0
		and band(gfx[3], 0x1F) == 0
		and band(gfx[1], 0x0F) == 0
		and band(gfx[8], 0xFF) == 0xFF
	then
		-- The bytes reach the planes as they are.
		const mapMask = band(self.seq[2], 0x0F)
		if mapMask ~= 0 then
			for plane = 0, 3 do
				if band(rshift(mapMask, plane), 1) ~= 0 then
					buffer.copy(self.planes[plane + 1], offset, from, at, bytes)
				end
			end
			markPlaneRun(self, offset, bytes)
		end
		return true
	end
	for index = 0, bytes - 1 do
		planarWrite(self, offset + index, buffer.readu8(from, at + index), oddEven)
	end
	return true
end

function Vga.cardRead(self: Vga, addr: number, to: buffer, at: number, bytes: number): boolean
	const planar, oddEven = planarDecode(self, addr)
	if not planar then
		return false
	end
	const offset = band(addr, 0xFFFF)
	if oddEven or band(self.gfx[5], 0x08) ~= 0 then
		for index = 0, bytes - 1 do
			buffer.writeu8(to, at + index, planarRead(self, offset + index, oddEven))
		end
		return true
	end
	buffer.copy(to, at, self.planes[band(self.gfx[4], 0x03) + 1], offset, bytes)
	planarRead(self, offset + bytes - 1, false) -- the latches keep the last byte
	return true
end

function Vga.cardMove(self: Vga, addr: number, from: number, bytes: number, size: number): boolean
	const planar, oddEven = planarDecode(self, addr)
	if not planar or from >= TEXT_BASE then
		return false
	end
	const target = band(addr, 0xFFFF)
	const source = band(from, 0xFFFF)
	if
		size == 1
		and not oddEven
		and band(self.gfx[5], 0x03) == 1
		and (target <= source or target >= source + bytes)
	then
		-- Write mode 1 copies all four planes through the latches.
		planarRead(self, source + bytes - 1, false)
		const mapMask = band(self.seq[2], 0x0F)
		if mapMask ~= 0 then
			for plane = 0, 3 do
				if band(rshift(mapMask, plane), 1) ~= 0 then
					const at = self.planes[plane + 1]
					buffer.copy(at, target, at, source, bytes)
				end
			end
			markPlaneRun(self, target, bytes)
		end
		return true
	end
	for index = 0, bytes - size, size do
		local value = 0
		for byte = 0, size - 1 do
			value += planarRead(self, source + index + byte, oddEven) * 2 ^ (byte * 8)
		end
		for byte = 0, size - 1 do
			planarWrite(self, target + index + byte, rshift(value, byte * 8), oddEven)
		end
	end
	return true
end

function Vga.read16(self: Vga, addr: number): number
	const offset = packedOffset(self, addr, 2)
	if offset >= 0 then
		return buffer.readu16(self.vbeFramebuffer, offset)
	end
	const low = self:read8(addr)
	return bor(low, lshift(self:read8(addr + 1), 8))
end

function Vga.write16(self: Vga, addr: number, value: number)
	const offset = packedOffset(self, addr, 2)
	if offset >= 0 then
		buffer.writeu16(self.vbeFramebuffer, offset, band(value, 0xFFFF))
		markPackedWrite(self, offset, 2)
		return
	end
	self:write8(addr, band(value, 0xFF))
	self:write8(addr + 1, band(rshift(value, 8), 0xFF))
end

function Vga.read32(self: Vga, addr: number): number
	const offset = packedOffset(self, addr, 4)
	if offset >= 0 then
		return buffer.readu32(self.vbeFramebuffer, offset)
	end
	const low = self:read16(addr)
	return bor(low, lshift(self:read16(addr + 2), 16))
end

function Vga.write32(self: Vga, addr: number, value: number)
	const offset = packedOffset(self, addr, 4)
	if offset >= 0 then
		buffer.writeu32(self.vbeFramebuffer, offset, band(value, 0xFFFFFFFF))
		markPackedWrite(self, offset, 4)
		return
	end
	self:write16(addr, band(value, 0xFFFF))
	self:write16(addr + 2, band(rshift(value, 16), 0xFFFF))
end

-- ---------------------------------------------------------------- port access

-- Miscellaneous Output bit 0 places the CRTC and Input Status 1 at 3Dx (set) or
-- 3Bx (clear). The other set of addresses is empty, which is how software tells
-- that there is no second, monochrome adapter.
local function isAbsentPort(self: Vga, address: number): boolean
	if address == 0x3B4 or address == 0x3B5 or address == 0x3BA then
		return band(self.misc, 0x01) ~= 0
	elseif address == 0x3D4 or address == 0x3D5 or address == 0x3DA then
		return band(self.misc, 0x01) == 0
	end
	return false
end

function Vga.in8(self: Vga, port: number): number
	const address = band(port, 0xFFFF)
	if isAbsentPort(self, address) then
		return 0xFF
	end

	if address == 0x1CE then
		return band(self.vbeIndex, 0xFF)
	elseif address == 0x1CF then
		return band(self:vbeReadData(), 0xFF)
	elseif address == 0x1D0 then
		return band(rshift(self:vbeReadData(), 8), 0xFF)
	elseif address == 0x3C0 then
		-- Reads always return the address register; data is read at 3C1. Neither
		-- read moves the flip-flop.
		return bor(if self.attrPas then 0x20 else 0x00, band(self.attrIndex, 0x1F))
	elseif address == 0x3C1 then
		return band(self.attr[self.attrIndex] or 0, 0xFF)
	elseif address == 0x3C2 then
		-- Input Status 0: no sense line and no retrace interrupt pending, as
		-- on Bochs. (Writes to this port go to Miscellaneous Output.)
		return 0x00
	elseif address == 0x3CC then
		return band(self.misc, 0xFF)
	elseif address == 0x3C4 then
		return self.seqIndex
	elseif address == 0x3C5 then
		return band(self.seq[self.seqIndex] or 0, 0xFF)
	elseif address == 0x3C6 then
		return self.dacMask
	elseif address == 0x3C7 then
		-- DAC state: 11b after a read-address write, 00b after a write-address
		-- write. The read index itself is not visible through this port.
		return self.dacState
	elseif address == 0x3C8 then
		return self.dacWriteIndex
	elseif address == 0x3C9 then
		if self.dacState ~= 0x03 then
			return 0x3F
		end
		const base = self.dacReadIndex * 3 + self.dacReadComponent
		const value = buffer.readu8(self.dac, base)
		self.dacReadComponent += 1
		if self.dacReadComponent >= 3 then
			self.dacReadComponent = 0
			self.dacReadIndex = band(self.dacReadIndex + 1, 0xFF)
		end
		return value
	elseif address == 0x3CA then
		return self.feature
	elseif address == 0x3CE then
		return self.gfxIndex
	elseif address == 0x3CF then
		return band(self.gfx[self.gfxIndex] or 0, 0xFF)
	elseif address == 0x3D4 or address == 0x3B4 then
		return self.crtcIndex
	elseif address == 0x3D5 or address == 0x3B5 then
		if self.crtcIndex == 0x22 then
			return self.latches[band(self.gfx[4], 0x03)]
		end
		return band(self.crtc[self.crtcIndex] or 0, 0xFF)
	elseif address == 0x3DA or address == 0x3BA then
		-- Reading the status resets the attribute flip-flop to "address".
		self.attrFlipFlop = true
		local reads = self.statusReads + 1
		if reads == LINE_READS + 1 and self.clock < self.nextRetrace or reads > STATUS_READS then
			reads = 1
		elseif reads == RETRACE_START + 1 then
			const frame = if self.misc >= 0xC0 then FRAME_60 else FRAME_70
			const late = self.clock - self.nextRetrace
			self.nextRetrace = if late < frame then self.nextRetrace + frame else self.clock + frame
		end
		self.statusReads = reads
		return if reads <= LINE_READS
			then LINE_PHASES[reads]
			elseif reads <= RETRACE_START then 0x01
			else 0x09
	elseif address == 0x3CD then
		-- ET3000/ET4000 segment select: absent on a plain VGA. A latched value
		-- here made Windows 98 detect a Tseng Labs ET4000.
		return 0xFF
	end

	return self.latched[address] or 0xFF
end

function Vga.writeCrtc(self: Vga, value: number)
	const index = self.crtcIndex
	if index > 0x18 then
		-- No such register (0x22 is the read-only latch alias).
		return
	end
	local stored = band(value, 0xFF)
	const before = self.crtc[index]
	if index == 0x11 then
		self.crtcProtected = band(stored, 0x80) ~= 0
	elseif index <= 0x07 and self.crtcProtected then
		if index ~= 0x07 then
			return
		end
		-- Overflow bit 4 (line compare bit 8) is not a timing bit and stays
		-- writable.
		stored = bor(band(before, 0xEF), band(stored, 0x10))
	end
	if stored == before then
		return
	end
	self.crtc[index] = stored
	-- The text cursor registers (0A, 0B, 0E, 0F) are picked up by renderText.
	if
		index == 0x07
		or index == 0x08
		or index == 0x09
		or index == 0x0C
		or index == 0x0D
		or index == 0x13
		or index == 0x14
		or index == 0x17
		or index == 0x18
	then
		displayChanged(self)
	end
	self:syncLegacyMode()
end

function Vga.writeDac(self: Vga, value: number)
	const base = self.dacWriteIndex * 3 + self.dacWriteComponent
	const component = if self.dac8 then band(value, 0xFF) else band(value, 0x3F)
	const changed = buffer.readu8(self.dac, base) ~= component
	buffer.writeu8(self.dac, base, component)
	self.dacWriteComponent += 1
	if self.dacWriteComponent >= 3 then
		self.dacWriteComponent = 0
		self.dacWriteIndex = band(self.dacWriteIndex + 1, 0xFF)
	end
	if changed then
		self.paletteDirty = true
		self:markAllDirty()
	end
end

function Vga.out8(self: Vga, port: number, value: number)
	const address = band(port, 0xFFFF)
	const byte = band(value, 0xFF)
	if isAbsentPort(self, address) then
		return
	end

	if address == 0x1CE then
		self.vbeIndex = bor(band(self.vbeIndex, 0xFF00), byte)
		return
	elseif address == 0x1CF then
		const current = self:vbeReadRegister(self.vbeIndex)
		self:vbeWriteRegister(self.vbeIndex, bor(band(current, 0xFF00), byte))
		self:syncLegacyMode()
		return
	elseif address == 0x1D0 then
		const current = self:vbeReadRegister(self.vbeIndex)
		self:vbeWriteRegister(self.vbeIndex, bor(band(current, 0x00FF), lshift(byte, 8)))
		self:syncLegacyMode()
		return
	elseif address == 0x3C0 then
		if self.attrFlipFlop then
			const wasEnabled = self.attrPas
			self.attrIndex = band(byte, 0x1F)
			self.attrPas = band(byte, 0x20) ~= 0
			self.attrFlipFlop = false
			if wasEnabled ~= self.attrPas then
				self:markAllDirty()
			end
		else
			const index = self.attrIndex
			const stored = band(byte, attrBits(index))
			self.attrFlipFlop = true
			if index <= 0x14 and self.attr[index] ~= stored then
				self.attr[index] = stored
				if index ~= 0x13 then
					self.paletteDirty = true
				end
				displayChanged(self)
				self:syncLegacyMode()
			end
		end
	elseif address == 0x3C2 then
		if self.misc ~= byte then
			self.misc = byte
			displayChanged(self)
		end
	elseif address == 0x3C4 then
		self.seqIndex = band(byte, 0x07)
	elseif address == 0x3C5 then
		const index = self.seqIndex
		const bits = SEQ_BITS[index]
		if bits and self.seq[index] ~= band(byte, bits) then
			self.seq[index] = band(byte, bits)
			if index == 1 or index == 4 then
				displayChanged(self)
				self:syncLegacyMode()
			end
		end
	elseif address == 0x3C6 then
		if self.dacMask ~= byte then
			self.dacMask = byte
			self.paletteDirty = true
			self:markAllDirty()
		end
	elseif address == 0x3C7 then
		self.dacReadIndex = byte
		self.dacReadComponent = 0
		self.dacState = 0x03
	elseif address == 0x3C8 then
		self.dacWriteIndex = byte
		self.dacWriteComponent = 0
		self.dacState = 0x00
	elseif address == 0x3C9 then
		self:writeDac(byte)
	elseif address == 0x3CE then
		self.gfxIndex = band(byte, 0x0F)
	elseif address == 0x3CF then
		const index = self.gfxIndex
		const bits = GFX_BITS[index]
		if bits then
			const before = self.gfx[index]
			self.gfx[index] = band(byte, bits)
			-- Drivers switch the read and write mode (GC5 bits 0, 1 and 3) all the
			-- time; only the shift mode reshapes the picture.
			if index == 6 or (index == 5 and band(bxor(before, byte), 0x60) ~= 0) then
				self:syncLegacyMode()
			end
		end
	elseif address == 0x3D4 or address == 0x3B4 then
		-- 0x22 is the latch readback alias, so allow the full 6-bit index.
		self.crtcIndex = band(byte, 0x3F)
	elseif address == 0x3D5 or address == 0x3B5 then
		self:writeCrtc(byte)
	elseif address == 0x3DA or address == 0x3BA then
		self.feature = byte
	elseif address ~= 0x3CD then
		self.latched[address] = byte
	end
end

-- Word access for the DISPI pair. Machine should call these for 16-bit I/O at
-- 0x1CE/0x1CF; the byte handlers above also support 0x1D0 as the data high byte.
function Vga.in16(self: Vga, port: number): number
	const address = band(port, 0xFFFF)
	if address == 0x1CE then
		return band(self.vbeIndex, 0xFFFF)
	elseif address == 0x1CF then
		return band(self:vbeReadData(), 0xFFFF)
	end
	return bor(self:in8(address), lshift(self:in8(address + 1), 8))
end

function Vga.out16(self: Vga, port: number, value: number)
	const address = band(port, 0xFFFF)
	if address == 0x1CE then
		self.vbeIndex = band(value, 0xFFFF)
		return
	elseif address == 0x1CF then
		self:vbeWriteRegister(self.vbeIndex, band(value, 0xFFFF))
		self:syncLegacyMode()
		return
	end
	self:out8(address, band(value, 0xFF))
	self:out8(address + 1, band(rshift(value, 8), 0xFF))
end

-- --------------------------------------------------------------- conversion

function Vga.blankTarget(self: Vga)
	const cache = renderCache(self)
	const target = self.rgba
	if cache.blanked == target then
		return
	end
	cache.blanked = target
	cache.textTarget = nil
	const size = buffer.len(target)
	buffer.writeu32(target, 0, RGBA_BLACK)
	local filled = 4
	while filled < size do
		const count = math.min(filled, size - filled)
		buffer.copy(target, filled, target, 0, count)
		filled += count
	end
end

-- The blitters convert only [x0, x1) x [y0, y1) into the retained RGBA buffer.
-- The host normally repaints small dirty rectangles (cursor, menu, typing), so a
-- full 640x480 conversion every frame would waste most of the frame budget.

-- Unchained 256-colour (mode X): pixel x lives in plane x & 3 at byte x >> 2.
local function blitUnchained(
	self: Vga,
	x0: number,
	y0: number,
	x1: number,
	y1: number,
	base: number,
	pan: number
)
	const palette = self:ensurePalette().palette
	const target = self.rgba
	const width = self.widthPx
	const pitch = self:displayPitch()
	const planes = self.planes
	for y = y0, y1 - 1 do
		const rowBase = base + y * pitch
		local dest = (y * width + x0) * 4
		for x = x0 + pan, x1 + pan - 1 do
			const index =
				buffer.readu8(planes[band(x, 3) + 1], band(rowBase + rshift(x, 2), 0xFFFF))
			buffer.writeu32(target, dest, buffer.readu32(palette, index * 4))
			dest += 4
		end
	end
end

-- Four planes, 4bpp. Works in whole plane bytes: PLANE_PIXELS turns the four
-- bytes into eight packed 4-bit pixels, and cache.pairs turns each two of those
-- into 8 RGBA bytes. f64 reads and writes only move those bytes.
local function blitPlanar(
	self: Vga,
	x0: number,
	y0: number,
	x1: number,
	y1: number,
	base: number,
	pan: number
)
	const pairColors = self:ensurePalette().pairs
	const target = self.rgba
	const width = self.widthPx
	const pitch = self:displayPitch()
	const planeEnable = self.attr[0x12]
	const plane0 = if band(planeEnable, 1) ~= 0 then self.planes[1] else NO_PLANE
	const plane1 = if band(planeEnable, 2) ~= 0 then self.planes[2] else NO_PLANE
	const plane2 = if band(planeEnable, 4) ~= 0 then self.planes[3] else NO_PLANE
	const plane3 = if band(planeEnable, 8) ~= 0 then self.planes[4] else NO_PLANE
	const firstByte = (x0 + pan) // 8
	const lastByte = (x1 + pan - 1) // 8
	-- A panned line starts inside a byte: draw it aside, then copy what shows.
	const aside = if pan ~= 0 then buffer.create((lastByte - firstByte + 1) * 32) else nil
	const out = aside or target

	local shown = -1
	local a, b, c, d = 0, 0, 0, 0
	for y = y0, y1 - 1 do
		const rowBase = base + y * pitch
		local dest = if aside then 0 else (y * width + firstByte * 8) * 4
		for byteX = firstByte, lastByte do
			const offset = band(rowBase + byteX, 0xFFFF)
			const pixels = buffer.readu32(PLANE_PIXELS, buffer.readu8(plane0, offset) * 4)
				+ buffer.readu32(PLANE_PIXELS, buffer.readu8(plane1, offset) * 4) * 2
				+ buffer.readu32(PLANE_PIXELS, buffer.readu8(plane2, offset) * 4) * 4
				+ buffer.readu32(PLANE_PIXELS, buffer.readu8(plane3, offset) * 4) * 8
			if pixels ~= shown then
				shown = pixels
				a = buffer.readf64(pairColors, band(pixels, 0xFF) * 8)
				b = buffer.readf64(pairColors, band(rshift(pixels, 8), 0xFF) * 8)
				c = buffer.readf64(pairColors, band(rshift(pixels, 16), 0xFF) * 8)
				d = buffer.readf64(pairColors, rshift(pixels, 24) * 8)
			end
			buffer.writef64(out, dest, a)
			buffer.writef64(out, dest + 8, b)
			buffer.writef64(out, dest + 16, c)
			buffer.writef64(out, dest + 24, d)
			dest += 32
		end
		if aside then
			const from = (x0 + pan - firstByte * 8) * 4
			buffer.copy(target, (y * width + x0) * 4, aside, from, (x1 - x0) * 4)
		end
	end
end

-- Offset in the B8000 window of a CGA line: 8 KiB for the even lines, then 8
-- KiB for the odd ones.
local function cgaLine(start: number, pitch: number, y: number): number
	return band(start + rshift(y, 1) * pitch, 0x1FFF) + band(y, 1) * 0x2000
end

local function blitCga(self: Vga, x0: number, y0: number, x1: number, y1: number)
	self:ensurePalette()
	const target = self.rgba
	const source: buffer = self.mem:copyTo(TEXT_BASE, TEXT_WINDOW)
	const start = self:displayStartBytes()
	const pitch = self:displayPitch()
	const bpp = self.info.bitsPerPixel
	const perByte = 8 // bpp
	const mask = lshift(1, bpp) - 1
	const colors = table.create(4, 0) :: { number }
	for value = 0, mask do
		colors[value + 1] = self.color16RGBA[band(value, self.attr[0x12]) + 1]
	end
	for y = y0, y1 - 1 do
		const line = cgaLine(start, pitch, y)
		local dest = (y * self.widthPx + x0) * 4
		for x = x0, x1 - 1 do
			const bits = buffer.readu8(source, line + x // perByte)
			const value = band(rshift(bits, (perByte - 1 - x % perByte) * bpp), mask)
			buffer.writeu32(target, dest, colors[value + 1])
			dest += 4
		end
	end
end

-- Marks the CGA lines that changed since the last call. As with text, guest
-- writes go to plain B8000 RAM, so comparing is the only way to see them.
function Vga.markCgaChanges(self: Vga)
	const cache = renderCache(self)
	const shown = cache.cga
	const now: buffer = self.mem:copyTo(TEXT_BASE, TEXT_WINDOW)
	const start = self:displayStartBytes()
	const pitch = self:displayPitch()
	const bytes = self.widthPx * self.info.bitsPerPixel // 8
	for y = 0, self.heightPx - 1 do
		const line = cgaLine(start, pitch, y)
		for offset = line, line + bytes - 4, 4 do
			if buffer.readu32(now, offset) ~= buffer.readu32(shown, offset) then
				markRow(self, y, 0, self.widthPx)
				break
			end
		end
	end
	cache.cga = now
end

local function blitLinear(
	self: Vga,
	x0: number,
	y0: number,
	x1: number,
	y1: number,
	base: number,
	pan: number
)
	const palette = self:ensurePalette().palette
	const target = self.rgba
	const source = self.chain4
	const width = self.widthPx
	const pitch = self:displayPitch()
	for y = y0, y1 - 1 do
		const rowBase = base + y * pitch
		local dest = (y * width + x0) * 4
		for x = x0 + pan, x1 + pan - 1 do
			const index = buffer.readu8(source, band(rowBase + x, 0xFFFF))
			buffer.writeu32(target, dest, buffer.readu32(palette, index * 4))
			dest += 4
		end
	end
end

-- RGBA for every 15/16bpp pixel value, built the first time a mode needs it.
const directColors: { [number]: buffer } = {}

local function directColorTable(bpp: number): buffer
	const existing = directColors[bpp]
	if existing then
		return existing
	end
	const colors = buffer.create(0x10000 * 4)
	const redShift = if bpp == 15 then 10 else 11
	const greenBits = if bpp == 15 then 5 else 6
	for value = 0, 0xFFFF do
		const red = band(rshift(value, redShift), 0x1F)
		const green = band(rshift(value, 5), if greenBits == 5 then 0x1F else 0x3F)
		const blue = band(value, 0x1F)
		const color = rgbaWord(
			bor(lshift(red, 3), rshift(red, 2)),
			bor(lshift(green, 8 - greenBits), rshift(green, 2 * greenBits - 8)),
			bor(lshift(blue, 3), rshift(blue, 2))
		)
		buffer.writeu32(colors, value * 4, color)
	end
	directColors[bpp] = colors
	return colors
end

-- Linear framebuffer conversion. Direct modes use the VBE 3.0 colour layout
-- SeaVGABIOS reports: 16bpp RGB565, 32bpp BGRX with red at bit 16, and 24bpp
-- stored as B,G,R bytes. 8bpp indexes the current DAC palette.
local function blitPacked(self: Vga, x0: number, y0: number, x1: number, y1: number)
	const bpp = self.vbeRegs[VBE_DISPI_INDEX_BPP]
	const pitch = self.vbeLineOffset
	const start = self.vbeStartAddr
	const framebuffer = self.vbeFramebuffer
	const target = self.rgba
	const width = self.widthPx
	const colors = if bpp == 8
		then self:ensurePalette().palette
		elseif bpp == 15 or bpp == 16 then directColorTable(bpp)
		else NO_PLANE

	for y = y0, y1 - 1 do
		const rowBase = start + y * pitch
		local dest = (y * width + x0) * 4
		if bpp == 8 then
			for source = rowBase + x0, rowBase + x1 - 1 do
				const index = buffer.readu8(framebuffer, source)
				buffer.writeu32(target, dest, buffer.readu32(colors, index * 4))
				dest += 4
			end
		elseif bpp == 15 or bpp == 16 then
			for source = rowBase + x0 * 2, rowBase + x1 * 2 - 2, 2 do
				const value = buffer.readu16(framebuffer, source)
				buffer.writeu32(target, dest, buffer.readu32(colors, value * 4))
				dest += 4
			end
		elseif bpp == 24 then
			for source = rowBase + x0 * 3, rowBase + x1 * 3 - 3, 3 do
				const blueGreen = buffer.readu16(framebuffer, source)
				const red = buffer.readu8(framebuffer, source + 2)
				const color = band(blueGreen, 0xFF) * 0x10000 + band(blueGreen, 0xFF00) + red
				buffer.writeu32(target, dest, RGBA_BLACK + color)
				dest += 4
			end
		else
			for source = rowBase + x0 * 4, rowBase + x1 * 4 - 4, 4 do
				const value = buffer.readu32(framebuffer, source)
				buffer.writeu32(target, dest, bor(rshift(bit32.byteswap(value), 8), RGBA_BLACK))
				dest += 4
			end
		end
	end
end

-- Advance the text/cursor blink generator by `ticks` (default 1), in units of
-- 1/30 s: the half-period is 16 ticks, so the cursor is visible for about 0.53 s
-- and hidden for about 0.53 s. The host calls this as time passes; snapshotRGBA
-- deliberately does not advance the phase itself. The next render redraws the
-- cells the phase changes.
function Vga.tickBlink(self: Vga, ticks: number?)
	self.blinkTicks += if ticks and ticks > 0 then ticks else 1
	while self.blinkTicks >= 16 do
		self.blinkTicks -= 16
		self.blinkPhase = not self.blinkPhase
	end
end

-- Redraw the text cells whose drawn state changed since the last call and mark
-- them dirty. Guest text writes go to plain B8000 RAM, so comparing cells here
-- is the only way to see them. cache.cells holds one u32 per cell: character,
-- colours, blink state and cursor shape.
function Vga.renderText(self: Vga)
	self:syncLegacyMode()
	const cache = self:ensurePalette()
	const target = self.rgba
	const stride = self.widthPx * 4
	const colors = self.color16RGBA
	const columns = self.widthPx // TEXT_CELL_WIDTH
	const cellHeight = band(self.crtc[0x09], 0x1F) + 1
	const rows = self.heightPx // cellHeight
	const pitch = math.max(columns * 2, legacyLineStride(self, self.widthPx))
	const base = if self.modeNumber == 0x07 then MONO_TEXT_BASE else TEXT_BASE
	-- The colour text aperture is B8000-BFFFF (32 KiB); wrap the CRTC start
	-- address inside that window instead of reading past it into option ROM.
	const start = band(self:displayStartBytes(), 0x7FFF)
	const blinkEnabled = band(self.attr[16], 0x08) ~= 0

	-- CRTC 0A/0B define the cursor scanline span. 0A bit 5 disables the
	-- cursor. 0B bit 5 is the cursor blink bit here; mode 3's text blink mode
	-- also makes the cursor blink by default, matching normal BIOS behavior.
	const cursorStartReg = self.crtc[0x0A] or 0
	const cursorEndReg = self.crtc[0x0B] or 0
	const cursorStart = band(cursorStartReg, 0x1F)
	const cursorEnd = math.min(band(cursorEndReg, 0x1F), cellHeight - 1)
	const cursorBlink = band(cursorEndReg, 0x20) ~= 0 or blinkEnabled
	const startWord = band(rshift(start, 1), 0xFFFF)
	const cursorWord = bor(lshift(self.crtc[0x0E] or 0, 8), self.crtc[0x0F] or 0)
	const cursorVisible = band(cursorStartReg, 0x20) == 0
		and cursorEnd >= cursorStart
		and (not cursorBlink or self.blinkPhase)
	const cursorCell = if cursorVisible then band(cursorWord - startWord, 0xFFFF) else -1
	const cursorKey = bor(0x20000, lshift(cursorStart, 18), lshift(cursorEnd, 23))

	-- Glyphs come from the font the VGA BIOS loaded into plane 2 (32 bytes per
	-- character, the full CP437 set), as on real hardware. Sequencer register 3
	-- picks character maps A and B; attribute bit 3 selects A. Until a font is
	-- loaded (plane 2 holds no 'A'), fall back to the built-in ASCII glyphs.
	local font = self.planes[3]
	const charMap = self.seq[3] or 0
	local function mapBase(m: number): number
		return if m < 4 then m * 0x4000 else (m - 4) * 0x4000 + 0x2000
	end
	local mapA = mapBase(bor(lshift(band(rshift(charMap, 5), 1), 2), band(rshift(charMap, 2), 3)))
	local mapB = mapBase(bor(lshift(band(rshift(charMap, 4), 1), 2), band(charMap, 3)))
	local planeFont = false
	for scan = 0, TEXT_CELL_HEIGHT - 1 do
		if buffer.readu8(font, mapA + 65 * 32 + scan) ~= 0 then
			planeFont = true
			break
		end
	end
	if not planeFont then
		font = FALLBACK_FONT
		mapA = 0
		mapB = 0
	end
	-- The built-in glyphs are drawn double height, which a short font undoes.
	const fontStep = if not planeFont and cellHeight <= 8 then 2 else 1

	-- A different target, palette or font redraws every cell.
	local redraw = cache.textTarget ~= target
	for index = 1, 16 do
		if cache.textColors[index] ~= colors[index] then
			cache.textColors[index] = colors[index]
			redraw = true
		end
	end
	const shadow = cache.font
	for offset = 0, FONT_MAP_SIZE - 4, 4 do
		const a = buffer.readu32(font, mapA + offset)
		const b = buffer.readu32(font, mapB + offset)
		if
			a ~= buffer.readu32(shadow, offset)
			or b ~= buffer.readu32(shadow, FONT_MAP_SIZE + offset)
		then
			buffer.writeu32(shadow, offset, a)
			buffer.writeu32(shadow, FONT_MAP_SIZE + offset, b)
			redraw = true
		end
	end
	const cellCount = rows * columns
	if buffer.len(cache.cells) ~= cellCount * 4 then
		cache.cells = buffer.create(cellCount * 4)
		redraw = true
	end
	const cells = cache.cells
	if redraw then
		cache.textTarget = target
		cache.blanked = nil
		buffer.fill(cells, 0, 0xFF) -- no cell state has all bits set
	end

	const size = pitch * rows
	const wraps = start + size > TEXT_WINDOW
	const text: buffer = if wraps
		then self.mem:copyTo(base, TEXT_WINDOW)
		else self.mem:copyTo(base + start, size)
	const textStart = if wraps then start else 0
	for row = 0, rows - 1 do
		local firstCol, lastCol = -1, -1
		for col = 0, columns - 1 do
			const cell = row * columns + col
			-- The start address is even, so a cell never straddles the wrap.
			const at = row * pitch + col * 2
			const word = buffer.readu16(text, band(textStart + at, TEXT_WINDOW - 1))
			const attribute = rshift(word, 8)
			local background = rshift(attribute, 4)
			local key = band(word, 0x0FFF)
			if blinkEnabled then
				background = band(background, 0x07)
				if attribute >= 0x80 and not self.blinkPhase then
					key = bor(key, 0x10000)
				end
			end
			key = bor(key, lshift(background, 12))
			const cursorHere = rshift(at, 1) == cursorCell
			if cursorHere then
				key = bor(key, cursorKey)
			end
			if key == buffer.readu32(cells, cell * 4) then
				continue
			end
			buffer.writeu32(cells, cell * 4, key)
			if firstCol < 0 then
				firstCol = col
			end
			lastCol = col

			const paper = colors[background + 1]
			const ink = colors[band(attribute, 0x0F) + 1]
			const glyphInk = if band(key, 0x10000) ~= 0 then paper else ink
			const map = if band(attribute, 0x08) ~= 0 then mapA else mapB
			const glyph = map + band(word, 0xFF) * 32
			local dest = row * cellHeight * stride + col * TEXT_CELL_WIDTH * 4
			for scan = 0, cellHeight - 1 do
				const bits = buffer.readu8(font, glyph + scan * fontStep)
				local on, off = glyphInk, paper
				if cursorHere and scan >= cursorStart and scan <= cursorEnd then
					on = ink
					off = ink
				end
				for column = 0, TEXT_CELL_WIDTH - 1 do
					const lit = band(bits, rshift(0x80, column)) ~= 0
					buffer.writeu32(target, dest + column * 4, if lit then on else off)
				end
				dest += stride
			end
		end
		if firstCol >= 0 then
			self:markDirtyRect(
				firstCol * TEXT_CELL_WIDTH,
				row * cellHeight,
				(lastCol - firstCol + 1) * TEXT_CELL_WIDTH,
				cellHeight
			)
		end
	end
end

-- Returns a reusable RGBA8 buffer (R,G,B,A bytes, row-major, top-down). The
-- buffer is overwritten by the next snapshotRGBA call (and replaced by
-- setMode), so copy it before retaining it across frames.
function Vga.snapshotRGBA(self: Vga): buffer
	self:syncLegacyMode()
	return self:snapshotRegionRGBA(0, 0, self.widthPx, self.heightPx)
end

-- Convert only the requested rectangle into the retained RGBA buffer. Hosts
-- that track consumeDirty() can pass that rectangle here; pixels outside it
-- keep the values from the previous snapshot.
function Vga.snapshotRegionRGBA(
	self: Vga,
	x: number,
	y: number,
	width: number,
	height: number
): buffer
	self:syncLegacyMode()
	const x0 = math.max(0, math.floor(x))
	const y0 = math.max(0, math.floor(y))
	const x1 = math.min(self.widthPx, math.floor(x + width))
	const y1 = math.min(self.heightPx, math.floor(y + height))
	if x1 <= x0 or y1 <= y0 then
		return self.rgba
	end
	if self:isBlanked() then
		self:blankTarget()
		return self.rgba
	end
	const vbe = self:isVbeEnabled()
	if not vbe and self.info.kind == "text" then
		self:renderText() -- whole screen, changed cells only
		return self.rgba
	end
	renderCache(self).blanked = nil
	if isVbePacked(self) then
		if not (self.cirrus and self.cirrus:videoCovers(x0, y0, x1, y1)) then
			blitPacked(self, x0, y0, x1, y1)
		end
	elseif not vbe and self.info.kind == "cga" then
		blitCga(self, x0, y0, x1, y1)
	else
		const blit = if not vbe and (self.info.kind == "linear" or self:isChain4())
			then blitLinear
			elseif not vbe and self.info.bitsPerPixel == 8 then blitUnchained
			else blitPlanar
		const pan, split, splitPan = panAndSplit(self)
		if y0 < split then
			blit(self, x0, y0, x1, math.min(y1, split), self:displayStartBytes(), pan)
		end
		if y1 > split then
			-- Below the split the picture restarts at address 0.
			const base = -split * self:displayPitch()
			blit(self, x0, math.max(y0, split), x1, y1, base, splitPan)
		end
	end
	if vbe and self.cirrus then
		self.cirrus:drawVideo(x0, y0, x1, y1)
		self.cirrus:drawCursor(x0, y0, x1, y1)
	end
	return self.rgba
end

function Vga.snapshot(self: Vga): Snapshot
	return {
		width = self.widthPx,
		height = self.heightPx,
		stride = self.widthPx * 4,
		pixels = self:snapshotRGBA(),
	}
end

-- ------------------------------------------------------------- drawing helpers

function Vga.fillRect(self: Vga, x: number, y: number, width: number, height: number, color: number)
	if self.info.kind == "text" then
		return
	end
	const x0 = math.max(0, math.floor(x))
	const y0 = math.max(0, math.floor(y))
	const x1 = math.min(self.widthPx, math.floor(x + width))
	const y1 = math.min(self.heightPx, math.floor(y + height))
	if x1 <= x0 or y1 <= y0 then
		return
	end
	const index = band(color, 0xFF)

	if self.info.kind == "linear" or self:isChain4() then
		const start = self:displayStartBytes()
		const rowBytes = self:displayPitch()
		for row = y0, y1 - 1 do
			const rowBase = start + row * rowBytes
			for column = x0, x1 - 1 do
				buffer.writeu8(self.chain4, band(rowBase + column, 0xFFFF), index)
			end
		end
		self:markDirtyRect(x0, y0, x1 - x0, y1 - y0)
		return
	end

	-- Use write mode 0 with set/reset for all planes: the CPU data is ignored,
	-- and the bit mask carves partial edge bytes out of the latches.
	const savedReset = self.gfx[0]
	const savedEnable = self.gfx[1]
	const savedRotate = self.gfx[3]
	const savedMode = self.gfx[5]
	const savedMask = self.gfx[8]
	const savedMapMask = self.seq[2]
	const savedLatches = table.create(4, 0) :: { number }
	for plane = 0, 3 do
		savedLatches[plane] = self.latches[plane]
	end

	self.gfx[0] = index
	self.gfx[1] = 0x0F
	self.gfx[3] = 0x00
	self.gfx[5] = 0x00
	self.gfx[8] = 0xFF
	self.seq[2] = 0x0F

	const rowBytes = self:displayPitch()
	const start = self:displayStartBytes()
	const firstByte = math.floor(x0 / 8)
	const lastByte = math.floor((x1 - 1) / 8)
	for row = y0, y1 - 1 do
		const rowBase = band(start + row * rowBytes, 0xFFFF)
		for byteX = firstByte, lastByte do
			local mask = 0
			for bit = 0, 7 do
				const pixelX = byteX * 8 + bit
				if pixelX >= x0 and pixelX < x1 then
					mask = bor(mask, lshift(1, 7 - bit))
				end
			end
			const offset = band(rowBase + byteX, 0xFFFF)
			self.gfx[8] = mask
			self:read8(APERTURE_BASE + offset)
			self:write8(APERTURE_BASE + offset, 0)
		end
	end

	self.gfx[0] = savedReset
	self.gfx[1] = savedEnable
	self.gfx[3] = savedRotate
	self.gfx[5] = savedMode
	self.gfx[8] = savedMask
	self.seq[2] = savedMapMask
	for plane = 0, 3 do
		self.latches[plane] = savedLatches[plane]
	end
	self:markDirtyRect(x0, y0, x1 - x0, y1 - y0)
end

function Vga.writeText(self: Vga, row: number, column: number, text: string, attribute: number)
	if row < 0 or row >= TEXT_ROWS or column < 0 or column >= TEXT_COLS then
		return
	end
	const length = math.min(#text, TEXT_COLS - column)
	for index = 1, length do
		const cell = TEXT_BASE + (row * TEXT_COLS + column + index - 1) * 2
		self.mem:write8(cell, string.byte(text, index) :: number)
		self.mem:write8(cell + 1, band(attribute, 0xFF))
	end
end

function Vga.fillTextPattern(self: Vga)
	-- Disable blink so the diagnostic colour-bar row can show all 16 backgrounds.
	self.attr[16] = band(self.attr[16], band(bnot(0x08), 0xFF))
	for row = 0, TEXT_ROWS - 1 do
		for col = 0, TEXT_COLS - 1 do
			const cell = TEXT_BASE + (row * TEXT_COLS + col) * 2
			self.mem:write8(cell, 32)
			self.mem:write8(cell + 1, 0x07)
		end
	end
	self:writeText(2, 24, "RVPC VGA DIAGNOSTIC", 0x1F)
	self:writeText(4, 16, "MODE 03H TEXT FALLBACK 80X25", 0x0F)
	self:writeText(6, 16, "MODE 12H 640X480X16 PLANAR", 0x0A)
	self:writeText(7, 16, "MODE 13H 320X200X256 LINEAR", 0x0B)
	self:writeText(9, 12, "PLANES 0-3 / DAC 6-BIT / CRTC 3D4", 0x0E)
	self:writeText(11, 16, "C:\\WINDOWS> WIN", 0x0F)
	for col = 0, TEXT_COLS - 1 do
		const cell = TEXT_BASE + (20 * TEXT_COLS + col) * 2
		self.mem:write8(cell, 32)
		self.mem:write8(cell + 1, bor(lshift(col % 16, 4), 0x0F))
	end
	self:markAllDirty()
end

function Vga.fillTestPattern(self: Vga)
	self:syncLegacyMode()
	-- Diagnostics should be visible even after a guest left the display blanked.
	self.attrPas = true
	self.seq[1] = band(self.seq[1], band(bnot(0x20), 0xFF))
	self.misc = bor(self.misc, 0x02)
	self.decode = 0

	if self.info.kind == "text" then
		self:fillTextPattern()
		return
	end

	if self.info.kind == "linear" or self:isChain4() then
		const width = self.widthPx
		const height = self.heightPx
		self:fillRect(0, 0, width, height, 0)
		for index = 0, 15 do
			self:fillRect(index * 20, 0, 20, 160, index)
		end
		for x = 0, width - 1 do
			const shade = math.floor(x * 255 / (width - 1))
			self:fillRect(x, 160, 1, 32, shade)
		end
		for cellY = 0, 4 do
			for cellX = 0, width / 8 - 1 do
				const color = (cellX + cellY) % 2 == 0 and 15 or 0
				self:fillRect(cellX * 8, 192 + cellY * 8, 8, 8, color)
			end
		end
		self:fillRect(0, 0, width, 2, 15)
		self:fillRect(0, height - 2, width, 2, 15)
		self:fillRect(0, 0, 2, height, 15)
		self:fillRect(width - 2, 0, 2, height, 15)
		self:markAllDirty()
		return
	end

	const width = self.widthPx
	const height = self.heightPx
	self:fillRect(0, 0, width, height, 0)
	for index = 0, 15 do
		self:fillRect(index * 40, 0, 40, 360, index)
	end
	for row = 360, 471, 8 do
		for col = 0, width / 8 - 1 do
			const color = (math.floor(row / 8) + col) % 2 == 0 and 15 or 0
			self:fillRect(col * 8, row, 8, 8, color)
		end
	end
	for index = 0, 15 do
		self:fillRect(index * 40, 472, 40, 4, index)
	end
	self:fillRect(0, 0, width, 4, 15)
	self:fillRect(0, height - 4, width, 4, 15)
	self:fillRect(0, 0, 4, height, 15)
	self:fillRect(width - 4, 0, 4, height, 15)
	self:markAllDirty()
end

return Vga
