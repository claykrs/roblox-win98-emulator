--!strict
-- Xms.lua -- minimal XMS 3.0 driver (HIMEM entry point, A20, HMA, EMB moves).
-- WIN.CNF probes INT 2Fh AX=4300/4310 and then calls the far entry; DOSX uses
-- the same interface after the CPU/version gate. No HIMEM.SYS binary needed.

const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift

const Xms = {}
Xms.__index = Xms

-- Reserved hypervisor segment: F100 hosts the IVT/timer/mouse stubs up to
-- 0x6D, so the XMS far entry goes at 0xC0 and cannot overlap a loaded program
-- (the DOS loader places images below the 0xA000 arena top, but a segment as
-- low as F200 looked "free" only until WSWAP happened to land there).
const ENTRY_SEG = 0xF100
const ENTRY_OFF = 0x00C0
const HMA_START = 0x100000
const HMA_SIZE = 0x10000
const EXT_START = HMA_START + HMA_SIZE

const MAX_HANDLES = 128
const CPU_386 = 2

-- XMS 3.0 error codes, returned in BL with AX = 0.
const ERR_NOT_IMPLEMENTED = 0x80
const ERR_NO_HMA = 0x90
const ERR_HMA_IN_USE = 0x91
const ERR_HMA_NOT_ALLOCATED = 0x93
const ERR_A20_STILL_ENABLED = 0x94
const ERR_NO_MEMORY = 0xA0
const ERR_NO_HANDLES = 0xA1
const ERR_HANDLE = 0xA2
const ERR_SOURCE_HANDLE = 0xA3
const ERR_SOURCE_OFFSET = 0xA4
const ERR_DEST_HANDLE = 0xA5
const ERR_DEST_OFFSET = 0xA6
const ERR_LENGTH = 0xA7
const ERR_NOT_LOCKED = 0xAA
const ERR_LOCKED = 0xAB
const ERR_LOCK_COUNT = 0xAC
const ERR_NO_UMB = 0xB1
const ERR_UMB_SEGMENT = 0xB2

export type Block = {
	start: number,
	size: number,
	locks: number?,
}

export type Xms = {
	machine: any,
	a20: boolean,
	a20Count: number, -- local enables (function 05h) outstanding
	hmaInUse: boolean,
	blocks: { [number]: Block },
	nextHandle: number,
	entrySeg: number,
	entryOff: number,
	FN: { [number]: (self: Xms, cpu: any) -> () },
	enabled: (self: Xms) -> boolean,
	int2f: (self: Xms) -> boolean,
	dispatch: (self: Xms) -> (),
	releaseAll: (self: Xms) -> (),
}

function Xms.new(machine: any): Xms
	const self = setmetatable({}, Xms) :: any
	self.machine = machine
	-- HIMEM.SYS enables A20 while it initialises and leaves it on; real DOS
	-- extended-memory users (WSWAP) rely on that. 8086 keeps the 20-bit wrap.
	self.a20 = machine.cpu.level >= 1
	machine.mem.a20 = self.a20
	self.a20Count = 0
	self.hmaInUse = false
	self.blocks = {}
	self.nextHandle = 1
	self.entrySeg = ENTRY_SEG
	self.entryOff = ENTRY_OFF
	-- Far entry: INT 9Fh (inline-dispatched by the machine's stub) ; RETF.
	machine.mem:write8(lshift(ENTRY_SEG, 4) + ENTRY_OFF, 0xCD)
	machine.mem:write8(lshift(ENTRY_SEG, 4) + ENTRY_OFF + 1, 0x9F)
	machine.mem:write8(lshift(ENTRY_SEG, 4) + ENTRY_OFF + 2, 0xCB)
	-- The no-ROM test/hypervisor machine installs every IVT vector as a far
	-- return at F000:0100. Hook the two DPMI-era services here so INT 2Fh and
	-- the far XMS entry reach the driver without a DOS layer.
	machine.cpu.defaultInts[0x2F] = function()
		self:int2f()
	end
	machine.cpu.defaultInts[0x9F] = function()
		self:dispatch()
	end
	machine.cpu:registerStub(0x2F, 0xF000, 0x0100)
	machine.cpu:registerStub(0x9F, 0xF000, 0x0100)
	return self
end

function Xms.enabled(self: Xms): boolean
	return self.machine.cpu.level >= 1 -- 286+
end

-- INT 2Fh installation check / driver entry. Returns true when handled.
function Xms.int2f(self: Xms): boolean
	const cpu = self.machine.cpu
	if not self:enabled() then
		return false
	end
	const ax = cpu.r[1]
	if ax == 0x4300 then
		cpu:wb(0, 0x80)
		cpu:wr(3, 0x0100)
		return true
	elseif ax == 0x4310 then
		cpu.es = self.entrySeg
		cpu:wr(3, self.entryOff)
		return true
	end
	return false
end

local function setMemA20(self: Xms, on: boolean)
	self.a20 = on
	self.machine.mem.a20 = on
end

local function succeed(cpu: any)
	cpu:wr(0, 1)
	cpu:wb(3, 0)
end

local function fail(cpu: any, code: number)
	cpu:wr(0, 0)
	cpu:wb(3, code)
end

local function freeList(self: Xms): { Block }
	local list: { Block } = {}
	for _, block in pairs(self.blocks) do
		list[#list + 1] = block
	end
	table.sort(list, function(a: Block, b: Block): boolean
		return a.start < b.start
	end)
	return list
end

local function memoryTotals(self: Xms): (number, number)
	const memSize = self.machine.mem.size
	local cursor = EXT_START
	local largest, total = 0, 0
	for _, block in ipairs(freeList(self)) do
		const gap = block.start - cursor
		if gap > largest then
			largest = gap
		end
		total += gap
		cursor = block.start + block.size
	end
	const tail = math.max(0, memSize - cursor)
	if tail > largest then
		largest = tail
	end
	total += tail
	return math.floor(largest / 1024), math.floor(total / 1024)
end

local function readDword(mem: any, addr: number): number
	return bor(mem:read16(addr), lshift(mem:read16(addr + 2), 16))
end

-- XMS owns A20 during a copy: the guest's current gate state must not fold
-- addresses in extended memory (DOSX disables A20 while it prepares its GDT,
-- then copies the table into an EMB with 0Bh). Going through a buffer makes
-- overlapping moves safe in both directions.
local function copyLinear(mem: any, dst: number, src: number, length: number)
	if length == 0 then
		return
	end
	const savedA20 = mem.a20
	mem.a20 = true
	mem:copyFrom(dst, mem:copyTo(src, length))
	mem.a20 = savedA20
end

-- Lowest gap of at least `bytes` in extended memory above the HMA.
local function findGap(self: Xms, bytes: number): number?
	local cursor = EXT_START
	for _, block in ipairs(freeList(self)) do
		if block.start - cursor >= bytes then
			return cursor
		end
		cursor = block.start + block.size
	end
	return if self.machine.mem.size - cursor >= bytes then cursor else nil
end

local function handlesFree(self: Xms): number
	local used = 0
	for _ in self.blocks do
		used += 1
	end
	return math.max(0, MAX_HANDLES - used)
end

local function allocate(self: Xms, cpu: any, bytes: number)
	if handlesFree(self) == 0 then
		fail(cpu, ERR_NO_HANDLES)
		return
	end
	const start = findGap(self, bytes)
	if not start then
		fail(cpu, ERR_NO_MEMORY)
		return
	end
	-- Handles are 16 bits and never 0.
	local handle = self.nextHandle
	while handle > 0xFFFF or self.blocks[handle] do
		handle = if handle >= 0xFFFF then 1 else handle + 1
	end
	self.nextHandle = handle + 1
	self.blocks[handle] = { start = start, size = bytes }
	succeed(cpu)
	cpu:wr(2, handle)
end

local function resize(self: Xms, cpu: any, bytes: number)
	const handle = cpu:rr(2)
	const block = self.blocks[handle]
	if not block then
		fail(cpu, ERR_HANDLE)
		return
	end
	if (block.locks or 0) > 0 then
		fail(cpu, ERR_LOCKED)
		return
	end
	if bytes > block.size then
		self.blocks[handle] = nil
		const start = findGap(self, bytes)
		self.blocks[handle] = block
		if not start then
			fail(cpu, ERR_NO_MEMORY)
			return
		end
		if start ~= block.start then
			copyLinear(self.machine.mem, start, block.start, block.size)
			block.start = start
		end
	end
	block.size = bytes
	succeed(cpu)
end

Xms.FN = {}

Xms.FN[0x00] = function(_self: Xms, cpu: any) -- get version
	cpu:wr(0, 0x0300)
	cpu:wr(3, 0x0100)
	cpu:wr(2, 1) -- the HMA exists
end

Xms.FN[0x01] = function(self: Xms, cpu: any) -- request HMA (DX = bytes)
	if self.machine.mem.size < EXT_START then
		fail(cpu, ERR_NO_HMA)
	elseif self.hmaInUse then
		fail(cpu, ERR_HMA_IN_USE)
	else
		self.hmaInUse = true
		succeed(cpu)
	end
end

Xms.FN[0x02] = function(self: Xms, cpu: any) -- release HMA
	if not self.hmaInUse then
		fail(cpu, ERR_HMA_NOT_ALLOCATED)
		return
	end
	self.hmaInUse = false
	succeed(cpu)
end

Xms.FN[0x03] = function(self: Xms, cpu: any) -- global enable A20
	setMemA20(self, true)
	succeed(cpu)
end

Xms.FN[0x04] = function(self: Xms, cpu: any) -- global disable A20
	setMemA20(self, false)
	succeed(cpu)
end

Xms.FN[0x05] = function(self: Xms, cpu: any) -- local enable A20
	self.a20Count += 1
	setMemA20(self, true)
	succeed(cpu)
end

Xms.FN[0x06] = function(self: Xms, cpu: any) -- local disable A20
	self.a20Count = math.max(0, self.a20Count - 1)
	if self.a20Count > 0 then
		fail(cpu, ERR_A20_STILL_ENABLED) -- another local enable needs it
		return
	end
	setMemA20(self, false)
	succeed(cpu)
end

Xms.FN[0x07] = function(self: Xms, cpu: any) -- query A20
	cpu:wr(0, self.a20 and 1 or 0)
	cpu:wb(3, 0)
end

Xms.FN[0x08] = function(self: Xms, cpu: any) -- query free memory
	const largest, total = memoryTotals(self)
	cpu:wr(0, math.min(largest, 0xFFFF))
	cpu:wr(2, math.min(total, 0xFFFF))
	cpu:wb(3, if total == 0 then ERR_NO_MEMORY else 0)
end

Xms.FN[0x09] = function(self: Xms, cpu: any) -- allocate EMB (DX = KB)
	allocate(self, cpu, cpu:rr(2) * 1024)
end

Xms.FN[0x0A] = function(self: Xms, cpu: any) -- free EMB
	const block = self.blocks[cpu:rr(2)]
	if not block then
		fail(cpu, ERR_HANDLE)
	elseif (block.locks or 0) > 0 then
		fail(cpu, ERR_LOCKED)
	else
		self.blocks[cpu:rr(2)] = nil
		succeed(cpu)
	end
end

-- One end of a move. Handle 0 means a real-mode segment:offset packed as a
-- DWORD (segment in the high word), not a linear address. WSWAP depends on it.
local function moveAddress(
	self: Xms,
	handle: number,
	offset: number,
	length: number
): (number?, boolean)
	if handle == 0 then
		const address = lshift(rshift(offset, 16), 4) + band(offset, 0xFFFF)
		return if address + length <= EXT_START then address else nil, true
	end
	const block = self.blocks[handle]
	if not block then
		return nil, false
	end
	return if offset + length <= block.size then block.start + offset else nil, true
end

Xms.FN[0x0B] = function(self: Xms, cpu: any) -- move extended memory block
	const mem = self.machine.mem
	const base = lshift(cpu.ds, 4) + cpu.r[7] -- DS:SI -> move structure
	const length = readDword(mem, base)
	if band(length, 1) ~= 0 then
		fail(cpu, ERR_LENGTH) -- lengths are even
		return
	end
	const src, srcKnown = moveAddress(self, mem:read16(base + 4), readDword(mem, base + 6), length)
	if not src then
		fail(cpu, if srcKnown then ERR_SOURCE_OFFSET else ERR_SOURCE_HANDLE)
		return
	end
	const dst, dstKnown =
		moveAddress(self, mem:read16(base + 10), readDword(mem, base + 12), length)
	if not dst then
		fail(cpu, if dstKnown then ERR_DEST_OFFSET else ERR_DEST_HANDLE)
		return
	end
	copyLinear(mem, dst, src, length)
	succeed(cpu)
end

Xms.FN[0x0C] = function(self: Xms, cpu: any) -- lock EMB
	const block = self.blocks[cpu:rr(2)]
	if not block then
		fail(cpu, ERR_HANDLE)
		return
	end
	const locks = block.locks or 0
	if locks >= 0xFF then
		fail(cpu, ERR_LOCK_COUNT)
		return
	end
	block.locks = locks + 1
	cpu:wr(0, 1)
	cpu:wr(3, band(block.start, 0xFFFF)) -- DX:BX = linear address
	cpu:wr(2, band(rshift(block.start, 16), 0xFFFF))
end

Xms.FN[0x0D] = function(self: Xms, cpu: any) -- unlock EMB
	const block = self.blocks[cpu:rr(2)]
	if not block then
		fail(cpu, ERR_HANDLE)
	elseif (block.locks or 0) == 0 then
		fail(cpu, ERR_NOT_LOCKED)
	else
		block.locks = (block.locks or 0) - 1
		succeed(cpu)
	end
end

Xms.FN[0x0E] = function(self: Xms, cpu: any) -- get EMB info
	const block = self.blocks[cpu:rr(2)]
	if not block then
		fail(cpu, ERR_HANDLE)
		return
	end
	cpu:wr(0, 1)
	cpu:wb(7, block.locks or 0) -- BH = lock count
	cpu:wb(3, handlesFree(self)) -- BL = free handles
	cpu:wr(2, math.min(block.size // 1024, 0xFFFF)) -- DX = size in KB
end

Xms.FN[0x0F] = function(self: Xms, cpu: any) -- reallocate EMB (BX = KB)
	resize(self, cpu, cpu:rr(3) * 1024)
end

Xms.FN[0x10] = function(_self: Xms, cpu: any) -- request UMB
	fail(cpu, ERR_NO_UMB)
	cpu:wr(2, 0) -- DX = largest UMB
end

Xms.FN[0x11] = function(_self: Xms, cpu: any) -- release UMB
	fail(cpu, ERR_UMB_SEGMENT)
end

-- 88h-8Fh are the 32-bit forms of the calls above, for a 386 or better.
local function super(handler: (self: Xms, cpu: any) -> ()): (self: Xms, cpu: any) -> ()
	return function(self: Xms, cpu: any)
		if cpu.level < CPU_386 then
			fail(cpu, ERR_NOT_IMPLEMENTED)
		else
			handler(self, cpu)
		end
	end
end

Xms.FN[0x88] = super(function(self: Xms, cpu: any) -- query any free memory
	const largest, total = memoryTotals(self)
	cpu:wr32(0, largest)
	cpu:wr32(2, total)
	cpu:wr32(1, self.machine.mem.size - 1) -- ECX = highest address
	cpu:wb(3, if total == 0 then ERR_NO_MEMORY else 0)
end)

Xms.FN[0x89] = super(function(self: Xms, cpu: any) -- allocate any (EDX = KB)
	allocate(self, cpu, cpu:rr32(2) * 1024)
end)

Xms.FN[0x8E] = super(function(self: Xms, cpu: any) -- get extended EMB info
	const block = self.blocks[cpu:rr(2)]
	if not block then
		fail(cpu, ERR_HANDLE)
		return
	end
	cpu:wr(0, 1)
	cpu:wb(7, block.locks or 0)
	cpu:wr(1, handlesFree(self))
	cpu:wr32(2, block.size // 1024)
end)

Xms.FN[0x8F] = super(function(self: Xms, cpu: any) -- reallocate any (EBX = KB)
	resize(self, cpu, cpu:rr32(3) * 1024)
end)

-- A new image cannot inherit another process's extended-memory handles. Real
-- DOS leaves them allocated, but Windows 3.1's WSWAP keeps its swap block and
-- returns to WIN.CNF without freeing it, which would leave DOSX with no XMS.
-- Releasing on EXEC matches what a well-behaved DOS session needs.
function Xms.releaseAll(self: Xms)
	self.blocks = {}
	self.hmaInUse = false
end

function Xms.dispatch(self: Xms)
	const cpu = self.machine.cpu
	const fn = band(rshift(cpu.r[1], 8), 0xFF)
	const handler = self.FN[fn]
	if not handler then
		fail(cpu, ERR_NOT_IMPLEMENTED)
		return
	end
	handler(self, cpu)
end

return Xms
