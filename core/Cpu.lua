--!native
--!strict
-- Cpu.lua -- 8086/286/386/486/Pentium MMX integer core (bit32 only, no native bitwise ops).
-- `regs` holds EAX ECX EDX EBX ESP EBP ESI EDI as little-endian dwords, so AX/AL/AH
-- are narrower reads of the same slot (8-bit reg i<4 low / i>=4 high). `r[1..8]`
-- and `rHi[1..8]` are views of the low and high words for tools, tests and
-- checkpoints. EIP is kept in `ip` as a full 32-bit value; 16-bit code masks it
-- to 64 KiB on every fetch.

const Fast = require("./Fast")
const Mmx = require("./Mmx")

const band, bor, bxor, bnot, lshift, rshift =
	bit32.band, bit32.bor, bit32.bxor, bit32.bnot, bit32.lshift, bit32.rshift

const CF, PF, AF, ZF, SF, TF, IFF, DFF, OFLG = 1, 4, 16, 64, 128, 256, 512, 1024, 2048
const ARITH_FLAGS = 0x8D5 -- CF PF AF ZF SF OF
const RF = 0x10000
const VM = 0x20000
const NT = 0x4000
const AC = 0x40000
const ID = 0x200000 -- can be changed on a CPU that has CPUID
const ALWAYS = 2
const FLAGMASK = 4053 -- CF|PF|AF|ZF|SF|TF|IF|DF|OF (0xFD5)
const FLAGMASK_386 = bor(FLAGMASK, 0x7000, RF, VM, AC, ID) -- 386: IOPL/NT/RF/VM/AC/ID
const FIXEDFLAGS = bor(0xF000, ALWAYS) -- bits 15-12 plus bit 1 read as 1 on 8086
const FIXEDFLAGS_286 = ALWAYS -- 286 real mode: bits 12-15 read as 0

const CR0_PE = 0x00000001
const CR0_MP = 0x00000002
const CR0_EM = 0x00000004
const CR0_TS = 0x00000008
-- ET reads as 1 on a 486 (and on a 386 with a 387); Win9x checks it to
-- decide whether a 387-class coprocessor exists, else it emulates FPU code.
const CR0_ET = 0x00000010
const CR0_WP = 0x00010000
const CR0_PG = 0x80000000
const CR4_TSD = 0x00000004 -- RDTSC only at CPL 0
const CR4_PCE = 0x00000100 -- RDPMC at any CPL

-- Paging TLB entry layout: bits 1-20 hold the frame (phys>>12 for 4 KiB pages,
-- phys>>22 for 4 MiB pages), bit 0 records that the PTE dirty bit is already
-- set, bit 21/22 cache the R/W and U/S AND of PDE and PTE, bit 23 marks 4 MiB
-- entries, bit 24 the PDE PAT bit the reserved-bit fault checks, bits 25-31
-- the epoch that turns a full flush into an increment.
const TLB_D = 1
const TLB_FRAME = lshift(0xFFFFF, 1)
const TLB_FRAME_4M = lshift(0x3FF, 1)
const TLB_RW = lshift(1, 21)
const TLB_US = lshift(1, 22)
const TLB_4M = lshift(1, 23)
const TLB_PAT = lshift(1, 24)

-- Unique sentinel used to unwind a faulting instruction after #PF delivery.
-- Cpu.step only catches it when paging is enabled; every other error still
-- propagates to the host as an unimplemented-hardware diagnostic.
const ABORT_INSTRUCTION = { kind = "cpu-abort" }

const CPU_8086 = 0
const CPU_286 = 1
const CPU_386 = 2

local function cpuLevelValue(value: any): number
	if type(value) == "number" then
		if value >= 386 then
			return CPU_386
		elseif value >= 286 then
			return CPU_286
		end
		return CPU_8086
	end
	if value == "386" or value == "486" or value == "586" or value == "pentium" then
		return CPU_386
	elseif value == "286" then
		return CPU_286
	end
	return CPU_8086
end

export type ModRM = {
	mod: number,
	reg: number,
	rm: number,
	off: number?,
	addr: number?,
	seg: string?,
	spBase: boolean?, -- memory operand addressed through ESP (SIB base 4)
}

export type Descriptor = {
	base: number,
	limit: number,
	access: number,
	flags: number,
	raw0: number,
	raw2: number,
	raw4: number,
	raw6: number,
}

export type Io = {
	in8: (port: number) -> number,
	out8: (port: number, value: number) -> (),
	in16: ((port: number) -> number)?,
	out16: ((port: number, value: number) -> ())?,
	in32: ((port: number) -> number)?,
	out32: ((port: number, value: number) -> ())?,
}

export type InterruptHandler = (n: number) -> ()

export type Cpu = {
	mem: any,
	io: Io,
	config: any,
	fpu: any?,
	level: number,
	fixedFlags: number,
	flagMask: number,
	r: { number },
	rHi: { number },
	regs: buffer,
	es: number,
	cs: number,
	ss: number,
	ds: number,
	fs: number,
	gs: number,
	-- Cached descriptor state per segment register (real mode: base = sel*16,
	-- limit = FFFF; protected mode: GDT/LDT descriptor fields).
	segBase: { [string]: number },
	segLimit: { [string]: number },
	segAccess: { [string]: number },
	segFlags: { [string]: number },
	segSel: { [string]: number },
	segGen: number,
	ip: number,
	flags: number,
	cr0: number,
	cr3: number,
	cr: { number },
	dr: { number },
	-- Software paging TLB: one slot per linear page (2^20 entries), allocated
	-- on the first paged walk. pfTrack remembers physical page-directory and
	-- page-table frames so stores into them can invalidate what maps through.
	tlb: { [number]: number }?,
	tlbEpoch: number,
	tlbGen: number,
	fastRun: ((limit: number, machine: any) -> number)?,
	fastAbort: (() -> number)?,
	fastStats: (() -> { [string]: number })?,
	pfTrack: { [number]: number | false },
	pfCount: number,
	baseOperand32: boolean,
	baseAddress32: boolean,
	pageFaults: number,
	lastPageFault: { addr: number, errorCode: number, write: boolean, user: boolean }?,
	inPageFault: boolean,
	aborting: boolean,
	inSegFault: boolean?,
	abortToken: any,
	descCache: { [number]: any },
	-- Start of the instruction currently executing (architectural fault EIP) and
	-- the pending fault context used when a #PF or synchronous exception frame
	-- is built.
	opIP: number,
	opSP: number,
	opFlags: number,
	opActive: boolean,
	opCS: number,
	faultIP: number?,
	faultCS: number?,
	tsc: number,
	tscLo: number,
	tscHi: number,
	msr: { [number]: number }, -- two halves per register
	lastIoStringDest: number,
	lastIoStringCount: number,
	lastIoStringPort: number,
	intCounts: { [number]: number },
	traceEnabled: boolean,
	trace: { string },
	traceIndex: number,
	lastIrq: { [string]: number }?,
	lastIrqTrace: { string }?,
	lastIret: { [string]: number }?,
	lastFarCall: { [string]: number }?,
	lastRetf: { [string]: number }?,
	lastSwInt: { [string]: number }?,
	badCsTrace: { string }?,
	gdtr: { base: number, limit: number },
	idtr: { base: number, limit: number },
	ldtr: number,
	ldtrBase: number,
	ldtrLimit: number,
	tr: number,
	trBase: number,
	trLimit: number,
	tr32: boolean,
	operand32: boolean,
	address32: boolean,
	modrmScratch: ModRM,
	halted: boolean,
	-- One-page code-fetch cache for paged mode: the TLB entry it was filled
	-- from, so any TLB change (flush, epoch bump, dirty/PTE invalidation) misses.
	fetchPage: number,
	fwLo: number,
	fwHi: number,
	fwDelta: number,
	fwMask: number,
	fwSel: number,
	fwCr0: number,
	fwBase: number,
	fwEpoch: number,
	fwA20: boolean,
	fwPage: number,
	fwEntry: number,
	fwOk: boolean,
	fetchPhys: number,
	fetchEntry: number,
	fetchEpoch: number,
	fetchKey: number,
	-- 8086 STI/POPF/IRET interrupt shadow: no hardware IRQ is recognized until
	-- the instruction after the flag change has executed.
	irqDelay: number,
	oseg: number?,
	osegReg: string?,
	rep: number?,
	defaultInts: { [number]: InterruptHandler },
	stubSeg: number?,
	intStubs: { [number]: { seg: number, off: number } },
	tripleFaults: number,
	onTripleFault: ((self: Cpu) -> ())?,
	registerStub: (self: Cpu, n: number, seg: number, off: number) -> (),
	rb: (self: Cpu, i: number) -> number,
	wb: (self: Cpu, i: number, v: number) -> (),
	rr: (self: Cpu, i: number) -> number,
	wr: (self: Cpu, i: number, v: number) -> (),
	rr32: (self: Cpu, i: number) -> number,
	wr32: (self: Cpu, i: number, v: number) -> (),
	ensureSeg: (self: Cpu, reg: string) -> (),
	setPE: (self: Cpu, on: boolean) -> (),
	isProtected: (self: Cpu) -> boolean,
	isV86: (self: Cpu) -> boolean,
	cpl: (self: Cpu) -> number,
	code32: (self: Cpu) -> boolean,
	stack32: (self: Cpu) -> boolean,
	ipMask: (self: Cpu) -> number,
	pagingEnabled: (self: Cpu) -> boolean,
	translatePage: (
		self: Cpu,
		addr: number,
		write: boolean,
		user: boolean,
		fetch: boolean?
	) -> number,
	flushTlb: (self: Cpu) -> (),
	flushTlbPage: (self: Cpu, addr: number) -> (),
	trackPageFrame: (self: Cpu, frame: number, kind: number) -> (),
	releasePageFrame: (self: Cpu, frame: number) -> boolean,
	invalidatePageTableWrite: (self: Cpu, addr: number, value: number, size: number) -> (),
	pageFault: (
		self: Cpu,
		addr: number,
		write: boolean,
		user: boolean,
		reserved: boolean,
		fetch: boolean,
		present: boolean?
	) -> (),
	fault: (self: Cpu, n: number, errorCode: number?) -> (),
	read8: (self: Cpu, addr: number, supervisor: boolean?) -> number,
	read16: (self: Cpu, addr: number, supervisor: boolean?) -> number,
	read32: (self: Cpu, addr: number, supervisor: boolean?) -> number,
	write8: (self: Cpu, addr: number, value: number, supervisor: boolean?) -> (),
	write16: (self: Cpu, addr: number, value: number, supervisor: boolean?) -> (),
	write32: (self: Cpu, addr: number, value: number, supervisor: boolean?) -> (),
	reset: (self: Cpu) -> (),
	tripleFault: (self: Cpu) -> (),
	loadSeg: (self: Cpu, reg: string, selector: number) -> boolean,
	farTransferFault: (self: Cpu, code: number, what: string) -> (),
	farCall: (self: Cpu, selector: number, offset: number, isCall: boolean) -> (),
	taskSwitch: (self: Cpu, newSelector: number, kind: string) -> (),
	baseOf: (self: Cpu, reg: string) -> number,
	linear: (self: Cpu, reg: string, off: number, size: number) -> number,
	fetch8: (self: Cpu) -> number,
	fetch16: (self: Cpu) -> number,
	fetch32: (self: Cpu) -> number,
	getSP: (self: Cpu) -> number,
	setSP: (self: Cpu, value: number) -> (),
	pushValue: (self: Cpu, v: number, width: number) -> (),
	popValue: (self: Cpu, width: number) -> number,
	push16: (self: Cpu, v: number) -> (),
	pop16: (self: Cpu) -> number,
	push32: (self: Cpu, v: number) -> (),
	pop32: (self: Cpu) -> number,
	setbits: (self: Cpu, mask: number, on: boolean) -> (),
	getF: (self: Cpu, mask: number) -> boolean,
	setSZP: (self: Cpu, res: number, w: any) -> (),
	modrm: (self: Cpu) -> ModRM,
	readRM8: (self: Cpu, e: ModRM) -> number,
	writeRM8: (self: Cpu, e: ModRM, v: number) -> (),
	readRM16: (self: Cpu, e: ModRM) -> number,
	writeRM16: (self: Cpu, e: ModRM, v: number) -> (),
	readRM32: (self: Cpu, e: ModRM) -> number,
	writeRM32: (self: Cpu, e: ModRM, v: number) -> (),
	readRM: (self: Cpu, e: ModRM) -> number,
	writeRM: (self: Cpu, e: ModRM, v: number) -> (),
	rrw: (self: Cpu, i: number) -> number,
	wrw: (self: Cpu, i: number, v: number) -> (),
	interrupt: (self: Cpu, n: number, errorCode: number?, software: boolean?) -> (),
	pmInterrupt: (self: Cpu, n: number, errorCode: number?, software: boolean?) -> (),
	executeStep: (self: Cpu) -> number,
	step: (self: Cpu) -> number,
	enableFast: (self: Cpu) -> (),
	traceDump: (self: Cpu, count: number) -> { string },
	dump: (self: Cpu) -> { [string]: number },
}

const PARITY: { [number]: number } = {}
for i = 0, 255 do
	local v, bits = i, 0
	while v > 0 do
		bits += band(v, 1)
		v = rshift(v, 1)
	end
	PARITY[i] = (bits % 2 == 0) and PF or 0
end

local function sign8(v: number): number
	if v >= 0x80 then
		return v - 0x100
	end
	return v
end

local function sign16(v: number): number
	if v >= 0x8000 then
		return v - 0x10000
	end
	return v
end

local function sign32(v: number): number
	if v >= 0x80000000 then
		return v - 0x100000000
	end
	return v
end

-- integer division truncated toward zero (IDIV semantics)
local function truncDiv(n: number, d: number): number
	return (math.modf(n / d))
end

local Cpu = {}
Cpu.__index = Cpu
-- Hot internal calls go straight to these locals instead of a method lookup
-- through the metatable (assigned at the end of the module).
local C_wr32: any, C_setbits: any, C_read16: any, C_modrm: any, C_loadSeg: any, C_linear: any, C_wr: any, C_rr32: any, C_rb: any, C_fetch8: any, C_rr: any, C_write16: any, C_wb: any, C_getF: any, C_read32: any, C_pop16: any, C_fetch16: any, C_write32: any, C_pop32: any, C_rrw: any, C_readRM16: any, C_read8: any, C_readRM8: any, C_pushValue: any, C_getSP: any, C_fetch32: any, C_setSP: any, C_ipMask: any, C_wrw: any, C_write8: any, C_push16: any, C_isProtected: any, C_isV86: any, C_writeRM8: any, C_readRM32: any, C_readRM: any, C_writeRM16: any, C_push32: any, C_stack32: any, C_popValue: any, C_writeRM: any, C_baseOf: any, C_translatePage: any, C_writeRM32: any, C_setSZP: any, C_cpl: any, C_pageFault: any

-- Eight dwords plus one slot that always reads 0 (Fast's "no register").
const REGS_SIZE = 36

-- A table-like view of every other word of `regs`. The table itself stays empty,
-- so checkpoints store `regs`, and older ones that list r[i] still restore.
local function wordView(regs: buffer, offset: number): any
	return setmetatable({}, {
		__index = function(_, i: any)
			return if type(i) == "number"
					and i >= 1
					and i <= 8
				then buffer.readu16(regs, i * 4 - 4 + offset)
				else nil
		end,
		__newindex = function(_, i: number, v: number)
			buffer.writeu16(regs, i * 4 - 4 + offset, v)
		end,
	})
end

function Cpu.new(mem: any, io: Io?, config: any?): Cpu
	local self = setmetatable({}, Cpu) :: any
	self.mem = mem
	self.io = io or {
		in8 = function()
			return 0
		end,
		out8 = function() end,
	}
	self.config = config or {}
	self.fpu = self.config.fpu
	self.level = cpuLevelValue(self.config.cpuLevel)
	self.fixedFlags = if self.level >= CPU_286 then FIXEDFLAGS_286 else FIXEDFLAGS
	self.flagMask = if self.level >= CPU_386 then FLAGMASK_386 else FLAGMASK
	self.regs = buffer.create(REGS_SIZE)
	self.r = wordView(self.regs, 0)
	self.rHi = wordView(self.regs, 2)
	self.es, self.cs, self.ss, self.ds = 0, 0, 0, 0
	self.fs, self.gs = 0, 0
	self.segBase = { es = 0, cs = 0, ss = 0, ds = 0, fs = 0, gs = 0 }
	self.segLimit = { es = 0xFFFF, cs = 0xFFFF, ss = 0xFFFF, ds = 0xFFFF, fs = 0xFFFF, gs = 0xFFFF }
	self.segAccess = { es = 0x93, cs = 0x9B, ss = 0x93, ds = 0x93, fs = 0x93, gs = 0x93 }
	self.segFlags = { es = 0, cs = 0, ss = 0, ds = 0, fs = 0, gs = 0 }
	self.segGen = 0 -- counts segment cache loads
	self.segSel = { es = 0, cs = 0, ss = 0, ds = 0, fs = 0, gs = 0 }
	self.ip = 0
	self.flags = bor(self.fixedFlags, IFF)
	self.cr0 = if self.fpu then CR0_ET else 0
	self.cr = { 0, 0, 0, 0 }
	self.dr = { 0, 0, 0, 0 }
	self.gdtr = { base = 0, limit = 0 }
	self.idtr = { base = 0, limit = 0 }
	self.ldtr = 0
	self.ldtrBase = 0
	self.ldtrLimit = 0
	self.tr = 0
	self.trBase = 0
	self.trLimit = 0
	self.tr32 = false
	self.operand32 = false
	self.address32 = false
	self.baseOperand32 = false
	self.baseAddress32 = false
	self.modrmScratch =
		{ mod = 0, reg = 0, rm = 0, off = nil, addr = nil, seg = nil, spBase = false }
	self.halted = false
	self.fetchPage = -1
	self.fwLo = 1
	self.fwHi = 0
	self.fwDelta = 0
	self.fwMask = 0xFFFF
	self.fwSel = -1
	self.fwCr0 = -1
	self.fwBase = -1
	self.fwEpoch = -1
	self.fwA20 = false
	self.fwPage = -1
	self.fwEntry = 0
	self.fwOk = false
	self.fetchPhys = 0
	self.fetchEntry = -1
	self.fetchEpoch = -1
	self.fetchKey = -1
	self.irqDelay = 0
	self.oseg = nil
	self.osegReg = nil
	self.rep = nil
	self.cr3 = 0
	self.tlb = nil
	self.tlbEpoch = 1
	self.tlbGen = 0 -- counts single-page invalidations and newly tracked tables
	self.pfTrack = {}
	self.pfCount = 0
	self.pageFaults = 0
	self.lastPageFault = nil
	self.inPageFault = false
	self.aborting = false
	self.abortToken = ABORT_INSTRUCTION
	self.descCache = {}
	self.opIP = 0
	self.opSP = 0
	self.opFlags = 0
	self.opActive = false
	self.opCS = 0
	self.faultIP = nil
	self.faultCS = nil
	self.tsc = 0
	self.tscLo = 0
	self.tscHi = 0
	self.msr = {}
	self.lastIoStringDest = 0
	self.lastIoStringCount = 0
	self.lastIoStringPort = 0
	self.intCounts = {}
	self.traceEnabled = false
	self.trace = {}
	self.traceIndex = 0
	self.lastIrq = nil
	self.lastIrqTrace = nil
	self.lastIret = nil
	self.lastFarCall = nil
	self.lastRetf = nil
	self.lastSwInt = nil
	self.badCsTrace = nil
	self.defaultInts = {}
	self.stubSeg = nil
	self.intStubs = {}
	self.tripleFaults = 0
	self.onTripleFault = nil
	return self
end

-- Record that interrupt `n`'s IVT entry currently points at the machine's
-- own stub at `seg:off`. Cpu.interrupt uses this to recognise an un-hooked
-- vector and dispatch the emulated handler directly (see below).
function Cpu.registerStub(self: Cpu, n: number, seg: number, off: number)
	self.stubSeg = seg
	self.intStubs[n] = { seg = seg, off = off }
end

-- CR0.PE transitions. Entering PM leaves the existing real-mode caches in
-- place until the guest reloads each selector; leaving PM likewise keeps the
-- current CS/SS caches for the instruction stream, while every subsequent
-- loadSeg uses selector<<4 and the next far transfer reloads CS.
function Cpu.setPE(self: Cpu, on: boolean)
	if on then
		self.cr0 = bor(self.cr0, CR0_PE)
	else
		self.cr0 = band(self.cr0, bnot(CR0_PE))
	end
	self.cr[0] = self.cr0
end

function Cpu.isProtected(self: Cpu): boolean
	return band(self.cr0, CR0_PE) ~= 0
end

function Cpu.isV86(self: Cpu): boolean
	return C_isProtected(self) and band(self.flags, VM) ~= 0
end

-- Current privilege level. V86 always executes at ring 3 even though no
-- protected-mode selector is loaded.
function Cpu.cpl(self: Cpu): number
	if C_isV86(self) then
		return 3
	end
	if C_isProtected(self) then
		return band(self.cs, 3)
	end
	return 0
end

-- CS.D controls the default operand/address size and EIP width. Real mode and
-- V86 are 16-bit unless the V86 CS descriptor set D=1.
function Cpu.code32(self: Cpu): boolean
	if not C_isProtected(self) then
		return false
	end
	return band(self.segFlags.cs or 0, 0x40) ~= 0
end

function Cpu.stack32(self: Cpu): boolean
	return C_isProtected(self) and band(self.segFlags.ss or 0, 0x40) ~= 0
end

function Cpu.ipMask(self: Cpu): number
	if band(self.cr0, CR0_PE) ~= 0 and band(self.segFlags.cs or 0, 0x40) ~= 0 then
		return 0xFFFFFFFF
	end
	return 0xFFFF
end

function Cpu.pagingEnabled(self: Cpu): boolean
	return band(self.cr0, CR0_PG) ~= 0
end

-- A fault restarts its instruction, so ESP must read as it did when the
-- instruction began (a multi-push such as PUSHAD, CALL FAR or ENTER may have
-- moved it before the faulting store). Only while an instruction executes:
-- IRQ delivery between instructions leaves opSP stale.
local function rewindStackForFault(self: any)
	if self.opActive then
		buffer.writeu32(self.regs, 16, self.opSP)
		-- An ADC to memory restarts with the carry it started with.
		self.flags = bor(band(self.flags, bnot(ARITH_FLAGS)), band(self.opFlags, ARITH_FLAGS))
	end
end

function Cpu.fault(self: Cpu, n: number, errorCode: number?)
	self.faultIP = self.opIP
	self.faultCS = self.opCS
	rewindStackForFault(self)
	self:interrupt(n, errorCode, false)
end

-- Deliver a page fault. The exception frame is built by the normal IDT path;
-- the sentinel unwinds the faulting instruction so no partial architectural
-- result escapes. Nested faults during frame construction are fatal.
function Cpu.pageFault(
	self: Cpu,
	addr: number,
	write: boolean,
	user: boolean,
	reserved: boolean,
	fetch: boolean,
	present: boolean?
)
	self.pageFaults += 1
	local errorCode = if present then 1 else 0
	if write then
		errorCode = bor(errorCode, 2)
	end
	if user then
		errorCode = bor(errorCode, 4)
	end
	if reserved then
		errorCode = bor(errorCode, 8)
	end
	if fetch then
		errorCode = bor(errorCode, 16) -- 486 I/D bit
	end
	self.lastPageFault = { addr = addr, errorCode = errorCode, write = write, user = user }
	-- CR2 holds the faulting linear address for the #PF handler.
	self.cr[2] = addr
	self.faultIP = self.opIP
	self.faultCS = self.opCS
	if self.inPageFault then
		self:tripleFault()
		self.aborting = true
		error(ABORT_INSTRUCTION, 0)
	end
	self.inPageFault = true
	rewindStackForFault(self)
	const ok, _err = pcall(function()
		self:interrupt(14, errorCode, false)
	end)
	self.inPageFault = false
	if not ok then
		self.aborting = true
		error(ABORT_INSTRUCTION, 0)
	end
	self.aborting = true
	error(ABORT_INSTRUCTION, 0)
end

-- Full TLB flush. Bumping the epoch retires every cached entry at once; the
-- 1M-slot table itself only clears when the 7-bit epoch wraps.
function Cpu.flushTlb(self: Cpu)
	local epoch = self.tlbEpoch + 1
	if epoch > 127 then
		epoch = 1
		if self.tlb then
			table.clear(self.tlb)
		end
	end
	self.tlbEpoch = epoch
end

function Cpu.flushTlbPage(self: Cpu, addr: number)
	local tlb = self.tlb
	if tlb then
		tlb[band(rshift(addr, 12), 0xFFFFF)] = 0
	end
	self.tlbGen += 1
end

-- Raise a guest exception and abandon the instruction. If it cannot be delivered
-- (bad IDT, gate or stack) the CPU tries a double fault, then shuts down, which
-- resets the machine.
local function guestFault(self: any, n: number, errorCode: number, what: string)
	if self.inSegFault then
		error(what) -- raised while delivering another one: escalated below
	end
	const flags = self.flags
	for _, vector in { n, 8 } do
		self.inSegFault = true
		const ok, err = pcall(self.fault, self, vector, if vector == n then errorCode else 0)
		self.inSegFault = false
		if ok or err == ABORT_INSTRUCTION then
			self.aborting = true
			error(ABORT_INSTRUCTION, 0)
		end
		self.flags = flags
	end
	self:tripleFault()
	self.aborting = true
	error(ABORT_INSTRUCTION, 0)
end

-- An undefined encoding raises #UD on the instruction itself. The 8086 has no
-- such exception, so there it stays a host error.
local function invalidOpcode(cpu: any, message: string)
	if cpu.level < CPU_286 then
		error(message)
	end
	cpu:fault(6, nil)
	error(ABORT_INSTRUCTION, 0)
end

-- Remember which physical frames back page directories and page tables so
-- stores into them can invalidate the entries that map through the changed
-- slot. Frames outside RAM are skipped: stores there are open bus anyway.
-- An entry is the kind (1 directory, 2 table, 3 both) + 4 * the epoch of the
-- last walk through the frame.
function Cpu.trackPageFrame(self: Cpu, frame: number, kind: number)
	if frame >= self.mem.size then
		return
	end
	const old = self.pfTrack[frame]
	const entry = kind + self.tlbEpoch * 4
	if not old then
		self.pfTrack[frame] = entry
		self.pfCount += 1
		self.tlbGen += 1 -- stores to it may no longer bypass the tracking
	elseif old ~= entry then
		self.pfTrack[frame] = bor(band(old, 3), entry)
	end
end

-- Stop tracking a frame no walk has used since the last full flush: no live
-- entry maps through it. The OS reuses the page tables of closed programs as
-- data, which would otherwise stay on the slow store path for good. Entries of
-- older checkpoints have no epoch (0) and stay until the next walk sets one.
function Cpu.releasePageFrame(self: Cpu, frame: number): boolean
	const old = self.pfTrack[frame]
	if not old or old < 4 or rshift(old, 2) == self.tlbEpoch then
		return false
	end
	self.pfTrack[frame] = false
	self.pfCount -= 1
	return true
end

-- A paged store is about to land inside a tracked page-directory/page-table
-- frame. Drop entries that read the changed slot: one PDE slot covers a 4 MiB
-- linear region, one PTE slot the same offset in every page table. A slot that
-- was not present, or does not change, has nothing cached; that is most stores,
-- since the OS fills fresh tables and reuses old ones as data. The walker's own
-- accessed/dirty writeback bypasses this path on purpose - A/D updates never
-- change the mapping. Device/DMA writes to page tables are not tracked; no
-- real guest programs page tables over DMA.
function Cpu.invalidatePageTableWrite(self: Cpu, addr: number, value: number, size: number)
	const frame = band(addr, 0xFFFFF000)
	const kind = self.pfTrack[frame]
	if not kind or self.tlb == nil or self:releasePageFrame(frame) then
		return
	end
	const at = band(addr, 3)
	if at + size <= 4 then
		const old = buffer.readu32((self.mem :: any).buf, addr - at)
		const mask = if size == 4 then 0xFFFFFFFF else lshift(lshift(1, size * 8) - 1, at * 8)
		if band(old, 1) == 0 or band(bxor(old, lshift(value, at * 8)), mask) == 0 then
			return
		end
	end
	self.tlbGen += 1
	local slot = rshift(addr - frame, 2)
	const slotEnd = rshift(addr + size - 1 - frame, 2)
	while slot <= slotEnd and slot < 1024 do
		if band(kind, 1) ~= 0 then
			const base = lshift(slot, 10)
			for index = 0, 1023 do
				self.tlb[base + index] = 0
			end
		end
		if band(kind, 2) ~= 0 then
			-- Live entries came through the directory as it is now: a store that
			-- changed one of its slots dropped them. Few slots share a table.
			const ram = (self.mem :: any).buf
			const dirBase = band(self.cr3, 0xFFFFF000)
			for dir = 0, if dirBase < self.mem.size then 1023 else -1 do
				if band(buffer.readu32(ram, dirBase + dir * 4), 0xFFFFF000) == frame then
					self.tlb[bor(lshift(dir, 10), slot)] = 0
				end
			end
		end
		slot += 1
	end
end

-- 386 two-level paging with a software TLB. CR3 is a physical address; the
-- page-table walk only runs on a miss. Hits re-check U/S and R/W (and the 4 MiB
-- reserved-bit condition) against the current access and CR0.WP, so every #PF
-- carries the same error-code bits an uncached walk would produce. 4 MiB pages
-- require CR4.PSE, which CPUID does not offer, but accepting a
-- present 4 MiB PDE is useful for guests that set it by hand.
function Cpu.translatePage(
	self: Cpu,
	addr: number,
	write: boolean,
	user: boolean,
	fetch: boolean?
): number
	if not self:pagingEnabled() then
		return addr
	end
	const vpn = rshift(addr, 12)
	if self.tlb == nil then
		self.tlb = table.create(0x100000) :: { [number]: number }
	end
	local tlb = self.tlb :: { [number]: number }
	local entry = tlb[vpn]
	if entry ~= nil and band(rshift(entry, 25), 0x7F) == self.tlbEpoch then
		if write and band(entry, TLB_D) == 0 then
			-- First write to this page since a read cached it: the PTE still
			-- needs its dirty bit, and only the walk does that bookkeeping.
			tlb[vpn] = 0
		else
			if user and band(entry, TLB_US) == 0 then
				C_pageFault(self, addr, write, user, false, fetch or false, true)
			end
			if write and band(entry, TLB_RW) == 0 and (user or band(self.cr0, CR0_WP) ~= 0) then
				C_pageFault(self, addr, write, user, false, fetch or false, true)
			end
			if band(entry, TLB_4M) ~= 0 then
				if band(addr, 0x3FF000) ~= 0 and band(entry, TLB_PAT) ~= 0 then
					C_pageFault(self, addr, write, user, true, fetch or false, true)
				end
				return lshift(band(entry, TLB_FRAME_4M), 21) + band(addr, 0x3FFFFF)
			end
			return lshift(band(entry, TLB_FRAME), 11) + band(addr, 0xFFF)
		end
	end
	const dirBase = band(self.cr3, 0xFFFFF000)
	const dirIndex = rshift(addr, 22)
	const pdeAddr = dirBase + dirIndex * 4
	const pde = self.mem:read32(pdeAddr)
	if band(pde, 1) == 0 then
		C_pageFault(self, addr, write, user, false, fetch or false)
	end
	const userPage = band(pde, 4) ~= 0
	const writable = band(pde, 2) ~= 0
	if user and not userPage then
		C_pageFault(self, addr, write, user, false, fetch or false, true)
	end
	if write and not writable and (user or band(self.cr0, CR0_WP) ~= 0) then
		C_pageFault(self, addr, write, user, false, fetch or false, true)
	end
	local entryBits = 0
	if userPage then
		entryBits = TLB_US
	end
	if writable then
		entryBits = bor(entryBits, TLB_RW)
	end
	if band(pde, 0x80) ~= 0 then -- 4 MiB page (PSE)
		if band(addr, 0x3FF000) ~= 0 and band(pde, 0x40000000) ~= 0 then
			C_pageFault(self, addr, write, user, true, fetch or false, true)
		end
		self:trackPageFrame(dirBase, 1)
		tlb[vpn] = bor(
			entryBits,
			TLB_4M,
			TLB_D,
			if band(pde, 0x40000000) ~= 0 then TLB_PAT else 0,
			rshift(band(pde, 0xFFC00000), 21),
			lshift(self.tlbEpoch, 25)
		)
		return band(pde, 0xFFC00000) + band(addr, 0x3FFFFF)
	end
	const tableBase = band(pde, 0xFFFFF000)
	const pteAddr = tableBase + band(rshift(addr, 12), 0x3FF) * 4
	const pte = self.mem:read32(pteAddr)
	if band(pte, 1) == 0 then
		C_pageFault(self, addr, write, user, false, fetch or false)
	end
	if user and band(pte, 4) == 0 then
		C_pageFault(self, addr, write, user, false, fetch or false, true)
	end
	if write and band(pte, 2) == 0 and (user or band(self.cr0, CR0_WP) ~= 0) then
		C_pageFault(self, addr, write, user, false, fetch or false, true)
	end
	-- Accessed/dirty bookkeeping, as a real 486 does. The PDE accessed bit is
	-- left alone, exactly as the old uncached walk did.
	const touched = bor(pte, 0x20)
	const withDirty = if write then bor(touched, 0x40) else touched
	if withDirty ~= pte then
		self.mem:write32(pteAddr, withDirty)
	end
	if band(pte, 4) == 0 then
		entryBits = band(entryBits, bnot(TLB_US))
	end
	if band(pte, 2) == 0 then
		entryBits = band(entryBits, bnot(TLB_RW))
	end
	self:trackPageFrame(dirBase, 1)
	self:trackPageFrame(tableBase, 2)
	tlb[vpn] = bor(
		entryBits,
		if band(withDirty, 0x40) ~= 0 then TLB_D else 0,
		rshift(band(pte, 0xFFFFF000), 11),
		lshift(self.tlbEpoch, 25)
	)
	return band(pte, 0xFFFFF000) + band(addr, 0xFFF)
end

-- Linear (post-segmentation) memory access. All instruction and data traffic
-- goes through these helpers so paging applies uniformly, including descriptor
-- and interrupt-table reads.
-- Paging-off is the common case (real mode, DOS extenders, most of SeaBIOS
-- POST). Skip the CPL and page-walk calls entirely when CR0.PG is clear.
-- cpl() == 3 without the three method calls; the paged memory helpers ask this
-- on every access.
local function isUser(self: Cpu): boolean
	if band(self.cr0, CR0_PE) == 0 then
		return false
	end
	return band(self.flags, VM) ~= 0 or band(self.cs, 3) == 3
end

function Cpu.read8(self: Cpu, addr: number, supervisor: boolean?): number
	if band(self.cr0, CR0_PG) == 0 then
		return self.mem:read8(addr)
	end
	const user = not supervisor and isUser(self)
	const phys = C_translatePage(self, addr, false, user, false)
	if self.aborting then
		return 0
	end
	const mem = self.mem :: any
	if
		mem.a20
		and mem.protectStart == nil
		and (phys + 0 < 0xA0000 or (phys >= 0x100000 and phys + 0 < mem.size))
	then
		return buffer.readu8(mem.buf, phys)
	end
	return mem:read8(phys)
end

function Cpu.read16(self: Cpu, addr: number, supervisor: boolean?): number
	if band(self.cr0, CR0_PG) == 0 then
		return self.mem:read16(addr)
	end
	if band(addr, 0xFFF) == 0xFFF then
		-- Crosses a page boundary: each byte translates on its own.
		const lo = C_read8(self, addr, supervisor)
		if self.aborting then
			return 0
		end
		return lo + C_read8(self, addr + 1, supervisor) * 256
	end
	const user = not supervisor and isUser(self)
	const phys = C_translatePage(self, addr, false, user, false)
	if self.aborting then
		return 0
	end
	const mem = self.mem :: any
	if
		mem.a20
		and mem.protectStart == nil
		and (phys + 1 < 0xA0000 or (phys >= 0x100000 and phys + 1 < mem.size))
	then
		return buffer.readu16(mem.buf, phys)
	end
	return mem:read16(phys)
end

function Cpu.read32(self: Cpu, addr: number, supervisor: boolean?): number
	if band(self.cr0, CR0_PG) == 0 then
		return self.mem:read32(addr)
	end
	if band(addr, 0xFFF) > 0xFFC then
		const lo = C_read16(self, addr, supervisor)
		if self.aborting then
			return 0
		end
		return lo + C_read16(self, addr + 2, supervisor) * 65536
	end
	const user = not supervisor and isUser(self)
	const phys = C_translatePage(self, addr, false, user, false)
	if self.aborting then
		return 0
	end
	const mem = self.mem :: any
	if
		mem.a20
		and mem.protectStart == nil
		and (phys + 3 < 0xA0000 or (phys >= 0x100000 and phys + 3 < mem.size))
	then
		return buffer.readu32(mem.buf, phys)
	end
	return mem:read32(phys)
end

function Cpu.write8(self: Cpu, addr: number, value: number, supervisor: boolean?): ()
	if band(self.cr0, CR0_PG) == 0 then
		self.mem:write8(addr, value)
		return
	end
	const user = not supervisor and isUser(self)
	const phys = C_translatePage(self, addr, true, user, false)
	if self.aborting then
		return
	end
	if self.pfCount > 0 and self.pfTrack[band(phys, 0xFFFFF000)] then
		self:invalidatePageTableWrite(phys, value, 1)
	end
	const mem = self.mem :: any
	if
		mem.a20
		and mem.protectStart == nil
		and (phys + 0 < 0xA0000 or (phys >= 0x100000 and phys + 0 < mem.size))
		and rawget(mem, "write8") == nil
	then
		buffer.writeu8(mem.buf, phys, band(value, 0xFF))
		if mem.codeHook then
			(mem.codeHook :: any)(phys, 1)
		end
	else
		mem:write8(phys, value)
	end
end

-- A store across two pages takes the faults of both before it changes a byte:
-- the restarted instruction may read its operand again.
local function probeStraddle(self: Cpu, addr: number, supervisor: boolean?)
	const user = not supervisor and isUser(self)
	C_translatePage(self, addr, true, user, false)
	C_translatePage(self, band(bor(addr, 0xFFF) + 1, 0xFFFFFFFF), true, user, false)
end

function Cpu.write16(self: Cpu, addr: number, value: number, supervisor: boolean?): ()
	if band(self.cr0, CR0_PG) == 0 then
		self.mem:write16(addr, value)
		return
	end
	if band(addr, 0xFFF) == 0xFFF then
		probeStraddle(self, addr, supervisor)
		C_write8(self, addr, band(value, 0xFF), supervisor)
		if not self.aborting then
			C_write8(self, addr + 1, band(rshift(value, 8), 0xFF), supervisor)
		end
		return
	end
	const user = not supervisor and isUser(self)
	const phys = C_translatePage(self, addr, true, user, false)
	if self.aborting then
		return
	end
	if self.pfCount > 0 and self.pfTrack[band(phys, 0xFFFFF000)] then
		self:invalidatePageTableWrite(phys, value, 2)
	end
	const mem = self.mem :: any
	if
		mem.a20
		and mem.protectStart == nil
		and (phys + 1 < 0xA0000 or (phys >= 0x100000 and phys + 1 < mem.size))
		and rawget(mem, "write16") == nil
	then
		buffer.writeu16(mem.buf, phys, band(value, 0xFFFF))
		if mem.codeHook then
			(mem.codeHook :: any)(phys, 2)
		end
	else
		mem:write16(phys, value)
	end
end

function Cpu.write32(self: Cpu, addr: number, value: number, supervisor: boolean?): ()
	if band(self.cr0, CR0_PG) == 0 then
		self.mem:write32(addr, value)
		return
	end
	if band(addr, 0xFFF) > 0xFFC then
		probeStraddle(self, addr, supervisor)
		C_write16(self, addr, band(value, 0xFFFF), supervisor)
		if not self.aborting then
			C_write16(self, addr + 2, band(rshift(value, 16), 0xFFFF), supervisor)
		end
		return
	end
	const user = not supervisor and isUser(self)
	const phys = C_translatePage(self, addr, true, user, false)
	if self.aborting then
		return
	end
	if self.pfCount > 0 and self.pfTrack[band(phys, 0xFFFFF000)] then
		self:invalidatePageTableWrite(phys, value, 4)
	end
	const mem = self.mem :: any
	if
		mem.a20
		and mem.protectStart == nil
		and (phys + 3 < 0xA0000 or (phys >= 0x100000 and phys + 3 < mem.size))
		and rawget(mem, "write32") == nil
	then
		buffer.writeu32(mem.buf, phys, band(value, 0xFFFFFFFF))
		if mem.codeHook then
			(mem.codeHook :: any)(phys, 4)
		end
	else
		mem:write32(phys, value)
	end
end

local function getSeg(cpu: any, reg: string): number
	if reg == "es" then
		return cpu.es
	elseif reg == "cs" then
		return cpu.cs
	elseif reg == "ss" then
		return cpu.ss
	elseif reg == "ds" then
		return cpu.ds
	elseif reg == "fs" then
		return cpu.fs
	elseif reg == "gs" then
		return cpu.gs
	end
	error("bad segment register " .. reg)
end

local function setSeg(cpu: any, reg: string, selector: number)
	selector = band(selector, 0xFFFF)
	if reg == "es" then
		cpu.es = selector
	elseif reg == "cs" then
		cpu.cs = selector
	elseif reg == "ss" then
		cpu.ss = selector
	elseif reg == "ds" then
		cpu.ds = selector
	elseif reg == "fs" then
		cpu.fs = selector
	elseif reg == "gs" then
		cpu.gs = selector
	else
		error("bad segment register " .. reg)
	end
end

local function cacheReal(self: any, reg: string, selector: number)
	self.segBase[reg] = lshift(selector, 4)
	self.segLimit[reg] = 0xFFFF
	self.segAccess[reg] = if reg == "cs" then 0x9B else 0x93
	self.segFlags[reg] = 0
	self.segSel[reg] = selector
	self.segGen += 1
end

function Cpu.reset(self: Cpu)
	self.fetchPage = -1
	self.fwLo = 1
	self.fwHi = 0
	self.fwDelta = 0
	self.fwMask = 0xFFFF
	self.fwSel = -1
	self.fwCr0 = -1
	self.fwBase = -1
	self.fwEpoch = -1
	self.fwA20 = false
	self.fwPage = -1
	self.fwEntry = 0
	self.fwOk = false
	self.fetchPhys = 0
	self.fetchEntry = -1
	self.fetchEpoch = -1
	self.fetchKey = -1
	self.cr0 = if self.fpu then CR0_ET else 0
	self.cr3 = 0
	self.tlb = nil
	self.tlbEpoch = 1
	self.tlbGen += 1
	self.pfTrack = {}
	self.pfCount = 0
	self.cr = { 0, 0, 0, 0 }
	self.dr = { 0, 0, 0, 0 }
	self.inPageFault = false
	self.aborting = false
	self.faultIP = nil
	self.faultCS = nil
	self.opIP = 0
	self.opSP = 0
	self.opFlags = 0
	self.opActive = false
	self.opCS = 0
	self.tsc = 0
	self.tscLo = 0
	self.tscHi = 0
	self.msr = {}
	self.intCounts = {}
	self.gdtr = { base = 0, limit = 0 }
	self.idtr = { base = 0, limit = 0 }
	self.ldtr = 0
	self.ldtrBase = 0
	self.ldtrLimit = 0
	self.tr = 0
	self.trBase = 0
	self.trLimit = 0
	self.tr32 = false
	self.es, self.cs, self.ss, self.ds = 0, 0xF000, 0, 0
	self.fs, self.gs = 0, 0
	cacheReal(self, "es", 0)
	cacheReal(self, "cs", 0xF000)
	cacheReal(self, "ss", 0)
	cacheReal(self, "ds", 0)
	cacheReal(self, "fs", 0)
	cacheReal(self, "gs", 0)
	self.ip = 0xFFF0
	self.flags = self.fixedFlags
	self.operand32 = false
	self.address32 = false
	self.halted = false
	self.irqDelay = 0
	self.oseg = nil
	self.osegReg = nil
	self.rep = nil
	if self.fpu then
		self.fpu:reset()
	end
end

function Cpu.tripleFault(self: Cpu)
	self.tripleFaults += 1
	if self.onTripleFault then
		self.onTripleFault(self)
	else
		self:reset()
	end
end

local function readDescriptor(cpu: any, selector: number): Descriptor?
	if band(selector, 0xFFFC) == 0 then
		return nil
	end
	const index = rshift(band(selector, 0xFFF8), 3)
	local base, limit = cpu.gdtr.base, cpu.gdtr.limit
	if band(selector, 4) ~= 0 then
		base, limit = cpu.ldtrBase, cpu.ldtrLimit
	end
	if index * 8 + 7 > limit then
		return nil
	end
	const addr = base + index * 8
	const limitLow = C_read16(cpu, addr, true)
	const baseLow = C_read16(cpu, addr + 2, true)
	const baseMid = C_read8(cpu, addr + 4, true)
	const access = C_read8(cpu, addr + 5, true)
	const flags = C_read8(cpu, addr + 6, true)
	const baseHigh = C_read8(cpu, addr + 7, true)
	local descLimit = bor(limitLow, lshift(band(flags, 0x0F), 16))
	if band(flags, 0x80) ~= 0 then
		descLimit = bor(lshift(descLimit, 12), 0xFFF)
	end
	return {
		base = bor(baseLow, lshift(baseMid, 16), lshift(baseHigh, 24)),
		limit = descLimit,
		access = access,
		flags = flags,
		raw0 = limitLow,
		raw2 = baseLow,
		raw4 = baseMid,
		raw6 = C_read16(cpu, addr + 6, true), -- gate offset high word
	}
end

-- Segment-register loads dominate 16-bit protected-mode code (MOV ES,r in tight
-- loops). With paging off, validate a cached parse by re-reading the two raw
-- descriptor words so guest edits to the GDT/LDT are still seen immediately.
local function loadDescriptor(cpu: any, selector: number): Descriptor?
	if band(cpu.cr0, CR0_PG) ~= 0 or band(selector, 0xFFFC) == 0 then
		return readDescriptor(cpu, selector)
	end
	const index = rshift(band(selector, 0xFFF8), 3)
	local base, limit = cpu.gdtr.base, cpu.gdtr.limit
	if band(selector, 4) ~= 0 then
		base, limit = cpu.ldtrBase, cpu.ldtrLimit
	end
	if index * 8 + 7 > limit then
		return nil
	end
	const addr = base + index * 8
	const mem = cpu.mem
	const lo = mem:read32(addr)
	const hi = mem:read32(addr + 4)
	const cache = cpu.descCache
	local c = cache[selector]
	if c and c.addr == addr and c.lo == lo and c.hi == hi then
		return c
	end
	const flags = band(rshift(hi, 16), 0xFF)
	local descLimit = bor(band(lo, 0xFFFF), lshift(band(flags, 0x0F), 16))
	if band(flags, 0x80) ~= 0 then
		descLimit = bor(lshift(descLimit, 12), 0xFFF)
	end
	c = {
		addr = addr,
		lo = lo,
		hi = hi,
		base = bor(rshift(lo, 16), lshift(band(hi, 0xFF), 16), lshift(rshift(hi, 24), 24)),
		limit = descLimit,
		access = band(rshift(hi, 8), 0xFF),
		flags = flags,
		raw0 = band(lo, 0xFFFF),
		raw2 = rshift(lo, 16),
		raw4 = band(hi, 0xFF),
		raw6 = band(rshift(hi, 16), 0xFFFF),
	}
	cache[selector] = c
	return c
end

-- Refresh a cache if host/test code assigned the segment register directly.
-- Real mode is always a plain paragraph; PM validates through the GDT/LDT.
function Cpu.ensureSeg(self: Cpu, reg: string)
	const selector = getSeg(self, reg)
	if self.segSel[reg] == selector then
		return
	end
	if not C_isProtected(self) or C_isV86(self) then
		cacheReal(self, reg, selector)
		return
	end
	C_loadSeg(self, reg, selector)
end

function Cpu.loadSeg(self: Cpu, reg: string, selector: number): boolean
	selector = band(selector, 0xFFFF)
	if not C_isProtected(self) or C_isV86(self) then
		setSeg(self, reg, selector)
		cacheReal(self, reg, selector)
		return true
	end
	if band(selector, 0xFFFC) == 0 then
		-- Null data selectors (0-3: index 0 in the GDT, any RPL) are legal and
		-- leave the segment unusable; the register keeps the RPL bits.
		if reg == "cs" or reg == "ss" then
			guestFault(self, 13, 0, "#GP: null selector loaded into " .. reg)
		end
		setSeg(self, reg, selector)
		self.segBase[reg] = 0
		self.segLimit[reg] = -1 -- not even offset 0 is valid
		self.segAccess[reg] = 0
		self.segFlags[reg] = 0
		self.segSel[reg] = selector
		self.segGen += 1
		return true
	end
	const desc = loadDescriptor(self, selector)
	if desc and band(desc.access, 0x80) == 0 and band(desc.access, 0x1F) ~= 0 then
		-- Present bit clear on a real descriptor: #NP (#SS for SS), restartable.
		-- DOS extenders lazily populate LDT slots from their handlers.
		self:fault(if reg == "ss" then 12 else 11, band(selector, 0xFFFC))
		return false -- faulted: callers must not touch SP/IP after this
	end
	if not desc or band(desc.access, 0x80) == 0 then
		-- Selector outside the table limit or an empty slot: guest #GP(selector).
		-- DOSX probes selectors on purpose (validators resume after the fault).
		guestFault(
			self,
			if reg == "ss" then 12 else 13,
			band(selector, 0xFFFC),
			("#GP: %s selector %04X: absent or outside table limit"):format(reg, selector)
		)
		return false
	end
	if reg == "cs" and band(desc.access, 0x18) ~= 0x18 then
		guestFault(
			self,
			13,
			band(selector, 0xFFFC),
			("#GP: CS selector %04X is not a code segment (access %02X)"):format(
				selector,
				desc.access
			)
		)
	elseif reg == "ss" and (band(desc.access, 0x18) ~= 0x10 or band(desc.access, 2) == 0) then
		guestFault(
			self,
			13,
			band(selector, 0xFFFC),
			("#GP: SS selector %04X is not a writable data segment (access %02X)"):format(
				selector,
				desc.access
			)
		)
	end
	setSeg(self, reg, selector)
	self.segBase[reg] = desc.base
	self.segLimit[reg] = desc.limit
	self.segAccess[reg] = desc.access
	self.segFlags[reg] = desc.flags
	self.segSel[reg] = selector
	self.segGen += 1
	return true
end

function Cpu.baseOf(self: Cpu, reg: string): number
	self:ensureSeg(reg)
	return self.segBase[reg]
end

local function descriptorIsCode(desc: Descriptor): boolean
	return band(desc.access, 0x18) == 0x18
end

-- CPL after a same-ring transfer into a code segment: a non-conforming
-- target runs at its DPL (which a legal transfer makes equal to CPL), a
-- conforming one keeps the caller's CPL. Using the DPL also covers the far
-- JMP that follows setting CR0.PE, where CS still holds a real-mode value
-- whose low bits are not a privilege level.
local function transferCpl(cpu: any, desc: Descriptor): number
	if band(desc.access, 0x04) ~= 0 then
		return C_cpl(cpu)
	end
	return band(rshift(desc.access, 5), 3)
end

local function descriptorIsWritableData(desc: Descriptor): boolean
	return band(desc.access, 0x18) == 0x10 and band(desc.access, 2) ~= 0
end

-- A far CALL/JMP through a null, empty or out-of-limit selector raises a guest
-- #GP(selector) and abandons the instruction; Win98's VMM provokes these on
-- purpose and its #GP handler repairs the state.
function Cpu.farTransferFault(self: Cpu, code: number, what: string)
	guestFault(self, 13, code, "#GP: " .. what)
end

-- Far CALL/JMP, including 286/386 call gates. Ring changes use the TSS
-- SS0:SP0 stack, copy gate parameters, and build the nested frame that the
-- outer IRET path unwinds.
function Cpu.farCall(self: Cpu, selector: number, offset: number, isCall: boolean)
	selector = band(selector, 0xFFFF)
	offset = band(offset, 0xFFFFFFFF)
	const nearWidth = if self.operand32 then 4 else 2
	if not C_isProtected(self) or C_isV86(self) then
		if self.traceEnabled and isCall then
			self.lastFarCall = {
				fromCs = self.cs,
				fromIp = self.ip,
				toCs = selector,
				toIp = offset,
				ss = self.ss,
				sp = C_getSP(self),
			}
		end
		if isCall then
			C_pushValue(self, self.cs, nearWidth)
			C_pushValue(self, self.ip, nearWidth)
		end
		C_loadSeg(self, "cs", selector)
		self.ip = offset
		return
	end
	if selector == 0 then
		self:farTransferFault(0, "far transfer with null selector")
		return
	end
	const desc = readDescriptor(self, selector)
	if desc and band(desc.access, 0x80) == 0 and band(desc.access, 0x1F) ~= 0 then
		-- A real in-limit descriptor with P=0 is #NP(selector), not a fatal
		-- host error: DPMI hosts/VMMs mark segments not-present on purpose
		-- and their #NP handler loads them. Win98 SETUP hits this on LDT
		-- selector 046F (code, base 0x01000000, P=0) via a far transfer.
		self:fault(11, band(selector, 0xFFFC))
		return
	end
	if not desc or band(desc.access, 0x80) == 0 then
		self:farTransferFault(
			band(selector, 0xFFFC),
			("far transfer selector %04X absent or outside GDT/LDT limit"):format(selector)
		)
		return
	end
	const gateType = band(desc.access, 0x1F)
	if
		gateType == 0x05
		or gateType == 0x01
		or gateType == 0x03
		or gateType == 0x09
		or gateType == 0x0B
	then
		-- Far CALL/JMP to a TSS or through a task gate that names one: hardware
		-- task switch. CALL nests (back-link + NT), JMP replaces the task outright.
		-- Only the first descriptor's DPL counts; a gate may lead to an inner TSS.
		const code = band(selector, 0xFFFC)
		if band(rshift(desc.access, 5), 3) < math.max(C_cpl(self), band(selector, 3)) then
			guestFault(self, 13, code, ("#GP: task %04X is privileged"):format(selector))
		end
		const tss = if gateType == 0x05 then band(desc.raw2, 0xFFFF) else selector
		const tssDesc = if band(tss, 0xFFFC) ~= 0 and band(tss, 4) == 0
			then readDescriptor(self, tss)
			else nil
		const tssType = if tssDesc then band(tssDesc.access, 0x1F) else 0
		if not tssDesc or (tssType ~= 0x01 and tssType ~= 0x09) then
			guestFault(self, 13, band(tss, 0xFFFC), ("#GP: %04X is not a free TSS"):format(tss))
		elseif band(tssDesc.access, 0x80) == 0 then
			guestFault(self, 11, band(tss, 0xFFFC), ("#NP: TSS %04X"):format(tss))
		end
		self:taskSwitch(tss, if isCall then "call" else "jmp")
		return
	end
	if gateType ~= 0x04 and gateType ~= 0x0C then
		if not descriptorIsCode(desc) then
			guestFault(
				self,
				13,
				band(selector, 0xFFFC),
				("#GP: far transfer selector %04X is not code or a call gate (access %02X)"):format(
					selector,
					desc.access
				)
			)
		end
		if isCall then
			C_pushValue(self, self.cs, nearWidth)
			C_pushValue(self, self.ip, nearWidth)
		end
		-- The loaded CS.RPL becomes the CPL (unchanged by a direct transfer).
		C_loadSeg(self, "cs", bor(band(selector, 0xFFFC), transferCpl(self, desc)))
		self.ip = offset
		return
	end
	-- Call gate: offset/selector/parameter count are packed in the descriptor.
	const gate32 = gateType == 0x0C
	const gateWidth = if gate32 then 4 else 2
	const gateDpl = band(rshift(desc.access, 5), 3)
	const cpl = C_cpl(self)
	const rpl = band(selector, 3)
	if gateDpl < math.max(cpl, rpl) then
		guestFault(
			self,
			13,
			band(selector, 0xFFFC),
			("#GP: call gate %04X DPL%d below CPL%d/RPL%d"):format(selector, gateDpl, cpl, rpl)
		)
	end
	const targetSelector = band(desc.raw2, 0xFFFF)
	const targetOffset = if gate32
		then band(bor(desc.raw0, lshift(desc.raw6, 16)), 0xFFFFFFFF)
		else band(desc.raw0, 0xFFFF)
	const paramCount = band(desc.raw4, 0x1F)
	const targetDesc = readDescriptor(self, targetSelector)
	if not targetDesc or band(targetDesc.access, 0x80) == 0 then
		guestFault(
			self,
			13,
			band(targetSelector, 0xFFFC),
			("#GP: call gate %04X target selector %04X absent"):format(selector, targetSelector)
		)
		return
	end
	if not descriptorIsCode(targetDesc) then
		guestFault(
			self,
			13,
			band(targetSelector, 0xFFFC),
			("#GP: call gate %04X target %04X is not a code segment (access %02X)"):format(
				selector,
				targetSelector,
				targetDesc.access
			)
		)
	end
	const targetRing = band(rshift(targetDesc.access, 5), 3)
	if not isCall or targetRing >= cpl then
		-- Same/outer ring or JMP through a gate: no stack switch.
		if isCall then
			C_pushValue(self, self.cs, gateWidth)
			C_pushValue(self, self.ip, gateWidth)
		end
		C_loadSeg(self, "cs", bor(band(targetSelector, 0xFFFC), transferCpl(self, targetDesc)))
		self.ip = targetOffset
		return
	end
	-- Inner-ring CALL: switch to the TSS ring stack and build the frame.
	if self.tr == 0 or self.trBase == 0 then
		guestFault(
			self,
			13,
			band(self.tr, 0xFFFC),
			("#GP: call gate %04X needs a loaded TSS for ring %d"):format(selector, targetRing)
		)
	end
	if targetRing > 2 then
		guestFault(
			self,
			13,
			band(targetSelector, 0xFFFC),
			("#GP: call gate %04X unsupported target ring %d"):format(selector, targetRing)
		)
	end
	local spOff, ssOff
	if self.tr32 then
		spOff = 4 + targetRing * 8
		ssOff = spOff + 4
	else
		spOff = 2 + targetRing * 4
		ssOff = spOff + 2
	end
	if self.trLimit < ssOff + (if self.tr32 then 3 else 1) then
		guestFault(
			self,
			10,
			band(self.tr, 0xFFFC),
			("#TS: TSS selector %04X limit %04X too small for ring %d"):format(
				self.tr,
				self.trLimit,
				targetRing
			)
		)
	end
	const newSp0 = if self.tr32
		then C_read32(self, self.trBase + spOff, true)
		else C_read16(self, self.trBase + spOff, true)
	const newSs = C_read16(self, self.trBase + ssOff, true)
	const ssDesc = readDescriptor(self, newSs)
	if not ssDesc or not descriptorIsWritableData(ssDesc) then
		guestFault(
			self,
			10,
			band(newSs, 0xFFFC),
			("#TS: TSS stack selector %04X invalid for ring %d"):format(newSs, targetRing)
		)
		return
	end
	const oldSs = self.ss
	const oldSp = C_getSP(self)
	const oldBase = C_baseOf(self, "ss")
	const oldMask = if C_stack32(self) then 0xFFFFFFFF else 0xFFFF
	const newBase = ssDesc.base
	const newStack32 = band(ssDesc.flags, 0x40) ~= 0
	const newMask = if newStack32 then 0xFFFFFFFF else 0xFFFF
	-- Inner frame, top down: old SS, old SP, the copied parameters, CS, IP.
	local newSp = band(newSp0 - 2 * gateWidth, newMask)
	if gateWidth == 4 then
		C_write32(self, newBase + band(newSp + 4, newMask), oldSs, true)
		C_write32(self, newBase + newSp, oldSp, true)
	else
		C_write16(self, newBase + band(newSp + 2, newMask), oldSs, true)
		C_write16(self, newBase + newSp, oldSp, true)
	end
	newSp = band(newSp - paramCount * gateWidth, newMask)
	for index = 0, paramCount - 1 do
		const offsetInFrame = band(oldSp + index * gateWidth, oldMask)
		const value = if gateWidth == 4
			then C_read32(self, oldBase + offsetInFrame)
			else C_read16(self, oldBase + offsetInFrame)
		if gateWidth == 4 then
			C_write32(self, newBase + band(newSp + index * 4, newMask), value, true)
		else
			C_write16(self, newBase + band(newSp + index * 2, newMask), value, true)
		end
	end
	-- A 286/386 CALL through a call gate pushes the old SS:SP and the return
	-- CS:IP only; unlike an interrupt gate it does not push FLAGS.
	if gateWidth == 4 then
		newSp = band(newSp - 4, newMask)
		C_write32(self, newBase + newSp, self.cs, true)
		newSp = band(newSp - 4, newMask)
		C_write32(self, newBase + newSp, self.ip, true)
	else
		newSp = band(newSp - 2, newMask)
		C_write16(self, newBase + newSp, self.cs, true)
		newSp = band(newSp - 2, newMask)
		C_write16(self, newBase + newSp, self.ip, true)
	end
	C_loadSeg(self, "ss", newSs)
	C_setSP(self, newSp)
	-- CS.RPL is forced to the new CPL; the gate's target selector RPL is ignored.
	C_loadSeg(self, "cs", bor(band(targetSelector, 0xFFFC), targetRing))
	self.ip = targetOffset
end

-- Hardware task switch: save the current task into its TSS (TR), load the new
-- task's state from the TSS named by newSelector, and maintain the nested-task
-- chain. kind is "jmp" (plain switch, old task unbusies), "call"/"int"
-- (nested: old task stays busy, back-link + NT written into the new task), or
-- "iret" (return through the back-link of a busy task; resumed task keeps the
-- NT from its saved flags so deeper nesting chains keep working).
function Cpu.taskSwitch(self: Cpu, newSelector: number, kind: string)
	newSelector = band(newSelector, 0xFFFF)
	const tsCode = band(newSelector, 0xFFFC)
	if tsCode == 0 then
		self:fault(10, 0)
	end
	if self.tr == 0 then
		guestFault(self, 10, tsCode, "#TS: task switch with no current TSS (LTR never ran)")
	end
	const desc = readDescriptor(self, newSelector)
	if desc == nil then
		self:fault(10, tsCode)
		return
	end
	if band(desc.access, 0x80) == 0 then
		self:fault(10, tsCode)
		return
	end
	const tssType = band(desc.access, 0x1F)
	const newIs32 = tssType == 0x09 or tssType == 0x0B
	const newBusy = tssType == 0x03 or tssType == 0x0B
	if tssType ~= 0x01 and tssType ~= 0x03 and tssType ~= 0x09 and tssType ~= 0x0B then
		self:fault(10, tsCode)
		return
	end
	if newBusy and kind ~= "iret" then
		self:fault(10, tsCode)
		return
	end
	if desc.limit < (if newIs32 then 0x67 else 0x2B) then
		self:fault(10, tsCode)
		return
	end
	const t = desc.base
	const oldIp = band(if kind == "int" then self.faultIP or self.ip else self.ip, C_ipMask(self))
	const oldCs = if kind == "int" then self.faultCS or self.cs else self.cs
	const oldFlags = if kind == "iret" then band(self.flags, bnot(NT)) else self.flags
	self.faultIP = nil
	self.faultCS = nil

	-- Save the current task. The old task's busy bit survives a nested switch
	-- (it is suspended and still linked) and clears for JMP/IRET exits.
	const oldTss = self.trBase
	if self.tr32 then
		C_write32(self, oldTss + 0x1C, self.cr3, true)
		C_write32(self, oldTss + 0x20, oldIp, true)
		C_write32(self, oldTss + 0x24, oldFlags, true)
		for i = 0, 7 do
			C_write32(self, oldTss + 0x28 + i * 4, C_rr32(self, i), true)
		end
		C_write32(self, oldTss + 0x48, self.es, true)
		C_write32(self, oldTss + 0x4C, oldCs, true)
		C_write32(self, oldTss + 0x50, self.ss, true)
		C_write32(self, oldTss + 0x54, self.ds, true)
		C_write32(self, oldTss + 0x58, self.fs, true)
		C_write32(self, oldTss + 0x5C, self.gs, true)
	else
		C_write16(self, oldTss + 0x1A, band(oldIp, 0xFFFF), true)
		C_write16(self, oldTss + 0x1C, band(oldFlags, 0xFFFF), true)
		for i = 0, 7 do
			C_write16(self, oldTss + 0x1E + i * 2, C_rr(self, i), true)
		end
		C_write16(self, oldTss + 0x2E, self.es, true)
		C_write16(self, oldTss + 0x30, oldCs, true)
		C_write16(self, oldTss + 0x32, self.ss, true)
		C_write16(self, oldTss + 0x34, self.ds, true)
	end
	local oldDescAddr = if band(self.tr, 4) ~= 0
		then self.ldtrBase + band(self.tr, 0xFFF8)
		else self.gdtr.base + band(self.tr, 0xFFF8)
	if kind == "jmp" or kind == "iret" then
		local oldAccess = C_read8(self, oldDescAddr + 5, true)
		C_write8(self, oldDescAddr + 5, band(oldAccess, 0xFD), true)
	end

	-- Read the new task's register image. segs follows the 32-bit TSS order
	-- ES CS SS DS FS GS; a 16-bit TSS has no FS/GS slots, which load as null.
	local newIp: number
	local newFlags: number
	local newCr3: number? = nil
	local segs: { number }
	const newLdt = C_read16(self, t + (if newIs32 then 0x60 else 0x2A), true)
	if newIs32 then
		newCr3 = band(C_read32(self, t + 0x1C, true), 0xFFFFF000)
		newIp = C_read32(self, t + 0x20, true)
		newFlags = C_read32(self, t + 0x24, true)
		for i = 0, 7 do
			C_wr32(self, i, C_read32(self, t + 0x28 + i * 4, true))
		end
		segs = {
			C_read32(self, t + 0x48, true),
			C_read32(self, t + 0x4C, true),
			C_read32(self, t + 0x50, true),
			C_read32(self, t + 0x54, true),
			C_read32(self, t + 0x58, true),
			C_read32(self, t + 0x5C, true),
		}
	else
		newIp = C_read16(self, t + 0x1A, true)
		newFlags = C_read16(self, t + 0x1C, true)
		for i = 0, 7 do
			C_wr(self, i, C_read16(self, t + 0x1E + i * 2, true))
		end
		segs = {
			C_read16(self, t + 0x2E, true),
			C_read16(self, t + 0x30, true),
			C_read16(self, t + 0x32, true),
			C_read16(self, t + 0x34, true),
			0,
			0,
		}
	end
	if kind == "call" or kind == "int" then
		C_write16(self, t + 0x00, self.tr, true)
		newFlags = bor(newFlags, NT)
	end

	-- Mark the new TSS busy and install it as the current task.
	local newDescAddr = if band(newSelector, 4) ~= 0
		then self.ldtrBase + band(newSelector, 0xFFF8)
		else self.gdtr.base + band(newSelector, 0xFFF8)
	if not newBusy then
		local newAccess = C_read8(self, newDescAddr + 5, true)
		C_write8(self, newDescAddr + 5, bor(newAccess, 2), true)
	end
	self.tr = newSelector
	self.trBase = t
	self.trLimit = desc.limit
	self.tr32 = newIs32
	if newCr3 and self.cr3 ~= newCr3 and band(self.cr0, CR0_PG) ~= 0 then
		self.cr3 = newCr3
		self.cr[3] = newCr3
		self:flushTlb()
	end

	self.cr0 = bor(self.cr0, CR0_TS)
	self.cr[0] = self.cr0

	-- From here on a fault belongs to the new task: it saves the new CS:EIP. The
	-- flags come first, for their VM bit decides what a selector means, and the
	-- LDT before the segments, which may be in it.
	self.flags = bor(band(newFlags, self.flagMask), self.fixedFlags)
	self.ip = newIp
	self.opIP = newIp
	self.opCS = band(segs[2], 0xFFFF)
	self.opSP = C_rr32(self, 4)
	self.opFlags = self.flags
	self.ldtr = newLdt
	self.ldtrBase = 0
	self.ldtrLimit = 0
	if band(newLdt, 0xFFFC) ~= 0 then
		const ldt = if band(newLdt, 4) == 0 then readDescriptor(self, newLdt) else nil
		if not ldt or band(ldt.access, 0x9F) ~= 0x82 then
			guestFault(
				self,
				10,
				band(newLdt, 0xFFFC),
				("#TS: %04X in the TSS is not an LDT"):format(newLdt)
			)
			return
		end
		self.ldtrBase = ldt.base
		self.ldtrLimit = ldt.limit
	end
	C_loadSeg(self, "cs", segs[2])
	self.ip = band(newIp, C_ipMask(self))
	C_loadSeg(self, "ss", segs[3])
	C_loadSeg(self, "es", segs[1])
	C_loadSeg(self, "ds", segs[4])
	C_loadSeg(self, "fs", segs[5])
	C_loadSeg(self, "gs", segs[6])
end

-- Protected-mode interrupt/trap gate delivery. INT n and exceptions use the
-- IDT; hardware IRQs pass software=false and skip the DPL check.
function Cpu.pmInterrupt(self: Cpu, n: number, errorCode: number?, software: boolean?)
	const idt = self.idtr
	const gateOffset = n * 8
	if gateOffset + 7 > idt.limit then
		guestFault(
			self,
			13,
			n * 8 + 2,
			("#GP: INT %02X vector %d outside IDT limit %04X at %04X:%04X"):format(
				n,
				n,
				idt.limit,
				self.cs,
				self.ip
			)
		)
	end
	const addr = idt.base + gateOffset
	const offsetLow = C_read16(self, addr, true)
	const targetSelector = C_read16(self, addr + 2, true)
	const access = C_read8(self, addr + 5, true)
	const offsetHigh = C_read16(self, addr + 6, true)
	const gateType = band(access, 0x1F)
	-- The checks go in this order: type, privilege, present. EMM386 leaves the
	-- gates of INTs it reflects empty and expects #GP, not #NP.
	if
		gateType ~= 0x05
		and gateType ~= 0x06
		and gateType ~= 0x07
		and gateType ~= 0x0E
		and gateType ~= 0x0F
	then
		guestFault(
			self,
			13,
			n * 8 + 2,
			("#GP: INT %02X gate type %02X is not an interrupt, trap or task gate"):format(
				n,
				gateType
			)
		)
	end
	const cpl = C_cpl(self)
	const gateDpl = band(rshift(access, 5), 3)
	if software and gateDpl < cpl then
		-- INT n through a gate whose DPL is below CPL is a guest #GP, which the
		-- Win9x VMM relies on to trap and reflect V86 interrupts at IOPL 3.
		self:fault(13, bor(lshift(n, 3), 2))
		return
	end
	if band(access, 0x80) == 0 then
		guestFault(self, 11, n * 8 + 2, ("#NP: INT %02X gate %d not present"):format(n, n))
	end
	if gateType == 0x05 then
		-- Task gate: a nested task switch to the gate's TSS selector.
		if software then
			self.faultIP = nil
			self.faultCS = nil
		end
		self:taskSwitch(targetSelector, "int")
		if errorCode ~= nil then
			C_pushValue(self, errorCode, if self.tr32 then 4 else 2)
		end
		return
	end
	const gate32 = gateType == 0x0E or gateType == 0x0F
	const frameWidth = if gate32 then 4 else 2
	const targetDesc = readDescriptor(self, targetSelector)
	if not targetDesc or band(targetDesc.access, 0x80) == 0 then
		guestFault(
			self,
			13,
			band(targetSelector, 0xFFFC),
			("#GP: INT %02X target selector %04X absent"):format(n, targetSelector)
		)
		return
	end
	if not descriptorIsCode(targetDesc) then
		guestFault(
			self,
			13,
			band(targetSelector, 0xFFFC),
			("#GP: INT %02X target %04X is not code (access %02X)"):format(
				n,
				targetSelector,
				targetDesc.access
			)
		)
	end
	const targetRing = band(rshift(targetDesc.access, 5), 3)
	const targetOffset = if gate32
		then band(bor(offsetLow, lshift(offsetHigh, 16)), 0xFFFFFFFF)
		else band(offsetLow, 0xFFFF)
	const v86 = C_isV86(self)
	const savedFlags = self.flags
	-- Synchronous exceptions restart at the faulting instruction. Software
	-- INTs and hardware IRQs save the next instruction. IRET must be able to
	-- retry a faulting access after the handler has mapped the page.
	const savedIP = if software then self.ip else (self.faultIP or self.ip)
	const savedCS = if software then self.cs else (self.faultCS or self.cs)
	-- A V86 interrupt switches to ring 0 before the frame is written and before
	-- SS/CS are reloaded from the GDT. Clearing VM here (the saved copy keeps
	-- the guest's VM bit) makes the stack writes supervisor accesses and makes
	-- loadSeg take the protected-mode descriptor path.
	if v86 then
		self.flags = band(self.flags, bnot(VM))
	end
	if targetRing < cpl then
		if self.tr == 0 or self.trBase == 0 then
			guestFault(
				self,
				13,
				band(self.tr, 0xFFFC),
				("#GP: INT %02X needs a loaded TSS for ring %d"):format(n, targetRing)
			)
		end
		if targetRing > 2 then
			guestFault(
				self,
				13,
				band(targetSelector, 0xFFFC),
				("#GP: INT %02X unsupported target ring %d"):format(n, targetRing)
			)
		end
		local spOff, ssOff
		if self.tr32 then
			spOff = 4 + targetRing * 8
			ssOff = spOff + 4
		else
			spOff = 2 + targetRing * 4
			ssOff = spOff + 2
		end
		if self.trLimit < ssOff + (if self.tr32 then 3 else 1) then
			guestFault(
				self,
				10,
				band(self.tr, 0xFFFC),
				("#TS: TSS selector %04X limit %04X too small for INT %02X"):format(
					self.tr,
					self.trLimit,
					n
				)
			)
		end
		const newSp0 = if self.tr32
			then C_read32(self, self.trBase + spOff, true)
			else C_read16(self, self.trBase + spOff, true)
		const newSs = C_read16(self, self.trBase + ssOff, true)
		const ssDesc = readDescriptor(self, newSs)
		if not ssDesc or not descriptorIsWritableData(ssDesc) then
			guestFault(
				self,
				10,
				band(newSs, 0xFFFC),
				("#TS: INT %02X stack selector %04X invalid"):format(n, newSs)
			)
			return
		end
		const oldSs = self.ss
		const oldSp = C_getSP(self)
		const newBase = ssDesc.base
		const newStack32 = band(ssDesc.flags, 0x40) ~= 0
		const newMask = if newStack32 then 0xFFFFFFFF else 0xFFFF
		local newSp = band(newSp0, newMask)
		const pushWidth = if v86 or gate32 then 4 else 2
		const writeStack = function(value: number)
			newSp = band(newSp - pushWidth, newMask)
			if pushWidth == 4 then
				C_write32(self, newBase + newSp, value, true)
			else
				C_write16(self, newBase + newSp, value, true)
			end
		end
		-- Virtual-8086 frames additionally preserve the four data segments.
		if v86 then
			writeStack(self.gs)
			writeStack(self.fs)
			writeStack(self.ds)
			writeStack(self.es)
		end
		writeStack(oldSs)
		writeStack(oldSp)
		writeStack(savedFlags)
		writeStack(savedCS)
		writeStack(savedIP)
		if errorCode ~= nil then
			writeStack(errorCode)
		end
		C_loadSeg(self, "ss", newSs)
		C_setSP(self, newSp)
		C_loadSeg(self, "cs", targetSelector)
		self.ip = targetOffset
		-- Leaving V86 loads null into the data segments (their V86 values live
		-- in the frame). Win98's VMM pushes and pops ES in IRQs that can arrive
		-- before it reloads its selectors; a stale V86 value made POP ES #GP.
		if v86 then
			C_loadSeg(self, "es", 0)
			C_loadSeg(self, "ds", 0)
			C_loadSeg(self, "fs", 0)
			C_loadSeg(self, "gs", 0)
		end
	else
		C_pushValue(self, savedFlags, frameWidth)
		C_pushValue(self, savedCS, frameWidth)
		C_pushValue(self, savedIP, frameWidth)
		if errorCode ~= nil then
			C_pushValue(self, errorCode, frameWidth)
		end
		C_loadSeg(self, "cs", targetSelector)
		self.ip = targetOffset
	end
	-- Interrupt and trap gates clear VM, NT, RF and TF. A ring-3 NT left set
	-- would turn the handler's IRET into a task return (#TS); Win98's VMM
	-- recursed on that until its ring-0 stack overflowed and the PC reset.
	self.flags = band(self.flags, bnot(bor(VM, NT, RF)))
	C_setbits(self, TF, false)
	if gateType == 0x06 or gateType == 0x0E then
		C_setbits(self, IFF, false)
	end
	self.faultIP = nil
	self.faultCS = nil
end

function Cpu.linear(self: Cpu, reg: string, off: number, size: number): number
	-- Fast path: a loaded selector, real mode or an in-limit access to a normal
	-- (not expand-down) segment. Everything else takes the full checks below.
	if self.segSel[reg] == (self :: any)[reg] then
		if band(self.cr0, 1) == 0 or size <= 0 then
			return self.segBase[reg] + off
		end
		const last = off + size - 1
		const limit = self.segLimit[reg]
		if band(self.segAccess[reg], 0x1C) ~= 0x14 then
			if last <= limit then
				return self.segBase[reg] + off
			end
		elseif
			off > limit
			and last <= (if band(self.segFlags[reg], 0x40) ~= 0 then 0xFFFFFFFF else 0xFFFF)
		then
			-- Expand-down (Win9x stacks): valid from limit+1 up to the top.
			return self.segBase[reg] + off
		end
	end
	local selector
	if reg == "es" then
		selector = self.es
	elseif reg == "cs" then
		selector = self.cs
	elseif reg == "ss" then
		selector = self.ss
	elseif reg == "ds" then
		selector = self.ds
	elseif reg == "fs" then
		selector = self.fs
	elseif reg == "gs" then
		selector = self.gs
	else
		error("bad segment register " .. reg)
	end
	local base = self.segBase[reg]
	if self.segSel[reg] ~= selector then
		base = C_baseOf(self, reg)
	end
	if band(self.cr0, 1) ~= 0 and size > 0 then
		const limit = self.segLimit[reg]
		local outside = off + size - 1 > limit
		if band(self.segAccess[reg], 0x1C) == 0x14 then
			-- Expand-down data segment: valid offsets run from limit+1 up to
			-- FFFF, or FFFFFFFF with the B bit (Win9x flat selectors and stacks).
			const upper = if band(self.segFlags[reg], 0x40) ~= 0 then 0xFFFFFFFF else 0xFFFF
			outside = off <= limit or off + size - 1 > upper
		end
		if outside then
			-- Segment limit violation (and null/unusable selectors, which carry
			-- limit 0): a guest-visible #GP(0)/#SS(0), not a host error. Windows'
			-- pointer validators (e.g. the DOSX probe at 0367:4B62) rely on the
			-- fault handler resuming them after a bad selector.
			guestFault(
				self,
				if reg == "ss" then 12 else 13,
				0,
				("#GP: %s selector %04X offset %04X size %d exceeds limit %04X"):format(
					reg,
					selector,
					off,
					size,
					limit
				)
			)
		end
	end
	return base + off
end

function Cpu.rb(self: Cpu, i: number): number
	return buffer.readu8(self.regs, if i < 4 then i * 4 else i * 4 - 15)
end

function Cpu.wb(self: Cpu, i: number, v: number)
	buffer.writeu8(self.regs, if i < 4 then i * 4 else i * 4 - 15, v)
end

function Cpu.rr(self: Cpu, i: number): number
	return buffer.readu16(self.regs, i * 4)
end

function Cpu.wr(self: Cpu, i: number, v: number)
	-- On 386+, a 16-bit register write leaves the upper 16 bits intact.
	-- The 8086/286 have no upper half, so keep it zero there.
	if self.level < CPU_386 then
		buffer.writeu32(self.regs, i * 4, band(v, 0xFFFF))
	else
		buffer.writeu16(self.regs, i * 4, v)
	end
end

function Cpu.rr32(self: Cpu, i: number): number
	return buffer.readu32(self.regs, i * 4)
end

function Cpu.wr32(self: Cpu, i: number, v: number)
	buffer.writeu32(self.regs, i * 4, v)
end

-- Paged code fetch through a one-page cache. Returns the physical address of
-- linear `lin`, or nil when the cache cannot answer (the caller then takes the
-- full linear/translate path, which raises any #PF and refills the cache).
-- The key holds CS and the VM flag, so a privilege change misses; the stored
-- TLB entry and epoch catch every flush and invalidation.
local function codePhys(self: Cpu, lin: number): number?
	const tlb = self.tlb
	if band(self.cr0, CR0_PG) == 0 or tlb == nil then
		return nil
	end
	const page = rshift(lin, 12)
	const key = bor(self.cs, band(self.flags, VM))
	if
		page == self.fetchPage
		and key == self.fetchKey
		and self.fetchEpoch == self.tlbEpoch
		and tlb[page] == self.fetchEntry
	then
		return self.fetchPhys + band(lin, 0xFFF)
	end
	const user = C_cpl(self) == 3
	const phys = C_translatePage(self, lin, false, user, false)
	if self.aborting then
		return nil
	end
	const entry = tlb[page]
	if entry ~= nil and entry ~= 0 then
		self.fetchPage = page
		self.fetchKey = key
		self.fetchEpoch = self.tlbEpoch
		self.fetchEntry = entry
		self.fetchPhys = phys - band(lin, 0xFFF)
	end
	return phys
end

-- Fetch window: the run of IPs on the current code page that maps straight
-- to plain RAM, so a fetch is a few compares and one buffer read. It is keyed
-- on everything that could remap it (CS selector and base, CR0, the TLB epoch
-- and entry, the A20 gate) and refilled by the slow path when any changes.
local function fetchWindowValid(self: Cpu, ip: number, last: number): boolean
	return ip >= self.fwLo
		and last <= self.fwHi
		and self.fwSel == self.cs
		and self.fwCr0 == self.cr0
		and self.fwBase == self.segBase.cs
		and self.fwEpoch == self.tlbEpoch
		and self.fwA20 == self.mem.a20
		and (self.fwPage < 0 or (self.tlb :: { [number]: number })[self.fwPage] == self.fwEntry)
end

local function fillFetchWindow(self: Cpu, ip: number): boolean
	const mem = self.mem :: any
	if mem.protectStart ~= nil or self.segSel.cs ~= self.cs then
		return false
	end
	const cr0 = self.cr0
	const pe = band(cr0, CR0_PE) ~= 0
	const mask = if pe and band(self.segFlags.cs or 0, 0x40) ~= 0 then 0xFFFFFFFF else 0xFFFF
	if ip > mask or (pe and ip > self.segLimit.cs) then
		return false
	end
	const base = self.segBase.cs
	const lin = band(base + ip, 0xFFFFFFFF)
	local phys: number
	local page = -1
	local entry = 0
	if band(cr0, CR0_PG) ~= 0 then
		const p = codePhys(self, lin)
		if p == nil or self.aborting then
			return false
		end
		page = rshift(lin, 12)
		entry = (self.tlb :: { [number]: number })[page] or 0
		if entry == 0 then
			return false
		end
		phys = p
	else
		phys = lin
		if not mem.a20 then
			phys = band(phys, bnot(0x100000))
		end
	end
	const off = band(lin, 0xFFF)
	const pageStart = phys - off
	if
		not (
			pageStart + 0xFFF < 0xA0000
			or (pageStart >= 0x100000 and pageStart + 0xFFF < mem.size)
			or (pageStart >= 0xC0000 and mem:isRam(pageStart, 0x1000))
		)
	then
		return false
	end
	local hi = ip + (0xFFF - off)
	if hi > mask then
		hi = mask
	end
	if pe and hi > self.segLimit.cs then
		hi = self.segLimit.cs
	end
	self.fwLo = math.max(ip - off, 0)
	self.fwHi = hi
	self.fwDelta = phys - ip
	self.fwMask = mask
	self.fwSel = self.cs
	self.fwCr0 = cr0
	self.fwBase = base
	self.fwEpoch = self.tlbEpoch
	self.fwA20 = mem.a20
	self.fwPage = page
	self.fwEntry = entry
	self.fwOk = true
	return true
end

function Cpu.fetch8(self: Cpu): number
	local ip = self.ip
	if (self.fwOk and ip >= self.fwLo and ip <= self.fwHi) or fillFetchWindow(self, ip) then
		self.ip = band(ip + 1, self.fwMask)
		return buffer.readu8((self.mem :: any).buf, ip + self.fwDelta)
	end
	-- Unpaged code fetch: avoid the generic segment/page/abort wrappers. The
	-- selector check preserves ensureSeg's lazy real-mode reload behavior.
	if self.segSel.cs == self.cs and band(self.cr0, CR0_PG) == 0 then
		const protectedMode = band(self.cr0, CR0_PE) ~= 0
		if not protectedMode or ip <= self.segLimit.cs then
			const b = self.mem:read8(self.segBase.cs + ip)
			const mask = if protectedMode and band(self.segFlags.cs or 0, 0x40) ~= 0
				then 0xFFFFFFFF
				else 0xFFFF
			self.ip = band(ip + 1, mask)
			return b
		end
	end
	if self.segSel.cs == self.cs and ip <= self.segLimit.cs then
		const phys = codePhys(self, self.segBase.cs + ip)
		if phys then
			const mask = if band(self.segFlags.cs or 0, 0x40) ~= 0 then 0xFFFFFFFF else 0xFFFF
			self.ip = band(ip + 1, mask)
			return self.mem:read8(phys)
		end
	end
	local b = C_read8(self, C_linear(self, "cs", ip, 1))
	self.ip = band(ip + 1, C_ipMask(self))
	if self.aborting then
		return 0
	end
	return b
end

function Cpu.fetch16(self: Cpu): number
	local ip = self.ip
	if self.fwOk and ip >= self.fwLo and ip + 1 <= self.fwHi then
		self.ip = band(ip + 2, self.fwMask)
		return buffer.readu16((self.mem :: any).buf, ip + self.fwDelta)
	end
	if self.segSel.cs == self.cs and band(self.cr0, CR0_PG) == 0 then
		const protectedMode = band(self.cr0, CR0_PE) ~= 0
		const mask = if protectedMode and band(self.segFlags.cs or 0, 0x40) ~= 0
			then 0xFFFFFFFF
			else 0xFFFF
		if (not protectedMode or ip + 1 <= self.segLimit.cs) and ip + 1 <= mask then
			const value = self.mem:read16(self.segBase.cs + ip)
			self.ip = band(ip + 2, mask)
			return value
		end
	end
	if self.segSel.cs == self.cs and ip + 1 <= self.segLimit.cs then
		const lin = self.segBase.cs + ip
		if band(lin, 0xFFF) < 0xFFF then
			const mask = if band(self.segFlags.cs or 0, 0x40) ~= 0 then 0xFFFFFFFF else 0xFFFF
			const phys = if ip + 1 <= mask then codePhys(self, lin) else nil
			if phys then
				self.ip = band(ip + 2, mask)
				return self.mem:read16(phys)
			end
		end
	end
	const lo = C_fetch8(self)
	return bor(lo, lshift(C_fetch8(self), 8))
end

function Cpu.fetch32(self: Cpu): number
	local ip = self.ip
	if self.fwOk and ip >= self.fwLo and ip + 3 <= self.fwHi then
		self.ip = band(ip + 4, self.fwMask)
		return buffer.readu32((self.mem :: any).buf, ip + self.fwDelta)
	end
	if self.segSel.cs == self.cs and band(self.cr0, CR0_PG) == 0 then
		const protectedMode = band(self.cr0, CR0_PE) ~= 0
		const mask = if protectedMode and band(self.segFlags.cs or 0, 0x40) ~= 0
			then 0xFFFFFFFF
			else 0xFFFF
		if (not protectedMode or ip + 3 <= self.segLimit.cs) and ip + 3 <= mask then
			const value = self.mem:read32(self.segBase.cs + ip)
			self.ip = band(ip + 4, mask)
			return value
		end
	end
	if self.segSel.cs == self.cs and ip + 3 <= self.segLimit.cs then
		const lin = self.segBase.cs + ip
		if band(lin, 0xFFF) <= 0xFFC then
			const mask = if band(self.segFlags.cs or 0, 0x40) ~= 0 then 0xFFFFFFFF else 0xFFFF
			const phys = if ip + 3 <= mask then codePhys(self, lin) else nil
			if phys then
				self.ip = band(ip + 4, mask)
				return self.mem:read32(phys)
			end
		end
	end
	const lo = C_fetch16(self)
	return bor(lo, lshift(C_fetch16(self), 16))
end

function Cpu.getSP(self: Cpu): number
	return if C_stack32(self) then C_rr32(self, 4) else C_rr(self, 4)
end

function Cpu.setSP(self: Cpu, value: number)
	if C_stack32(self) then
		C_wr32(self, 4, value)
	else
		buffer.writeu16(self.regs, 16, value)
	end
end

function Cpu.pushValue(self: Cpu, v: number, width: number)
	const mask = if C_stack32(self) then 0xFFFFFFFF else 0xFFFF
	const sp = band(C_getSP(self) - width, mask)
	-- Write before committing SP: a push whose store faults (#PF on a stack
	-- guard page, #SS) must leave ESP unchanged so the restarted instruction
	-- pushes once. Win9x grows thread stacks exactly this way; decrementing
	-- first left every faulting push 4 bytes off and later RETs popped garbage.
	if width == 4 then
		C_write32(self, C_linear(self, "ss", sp, 4), v)
	elseif width == 2 then
		C_write16(self, C_linear(self, "ss", sp, 2), v)
	else
		C_write8(self, C_linear(self, "ss", sp, 1), v)
	end
	C_setSP(self, sp)
end

function Cpu.popValue(self: Cpu, width: number): number
	const mask = if C_stack32(self) then 0xFFFFFFFF else 0xFFFF
	const sp = C_getSP(self)
	local value
	if width == 4 then
		value = C_read32(self, C_linear(self, "ss", sp, 4))
	elseif width == 2 then
		value = C_read16(self, C_linear(self, "ss", sp, 2))
	else
		value = C_read8(self, C_linear(self, "ss", sp, 1))
	end
	C_setSP(self, band(sp + width, mask))
	return value
end

function Cpu.push16(self: Cpu, v: number)
	-- Real-mode word stack operations avoid the generic stack-width, segment
	-- translation and paging wrappers. The selector check keeps ensureSeg's
	-- lazy real-mode reload semantics for directly assigned SS.
	if band(self.cr0, CR0_PE) == 0 and self.segSel.ss == self.ss then
		const sp = band(buffer.readu16(self.regs, 16) - 2, 0xFFFF)
		buffer.writeu16(self.regs, 16, sp)
		self.mem:write16(self.segBase.ss + sp, v)
		return
	end
	C_pushValue(self, v, 2)
end

function Cpu.pop16(self: Cpu): number
	if band(self.cr0, CR0_PE) == 0 and self.segSel.ss == self.ss then
		const sp = buffer.readu16(self.regs, 16)
		const value = self.mem:read16(self.segBase.ss + sp)
		buffer.writeu16(self.regs, 16, band(sp + 2, 0xFFFF))
		return value
	end
	return C_popValue(self, 2)
end

function Cpu.push32(self: Cpu, v: number)
	C_pushValue(self, v, 4)
end

function Cpu.pop32(self: Cpu): number
	return C_popValue(self, 4)
end

function Cpu.setbits(self: Cpu, mask: number, on: boolean)
	if on then
		self.flags = bor(self.flags, mask)
	else
		self.flags = band(self.flags, bnot(mask))
	end
end

function Cpu.getF(self: Cpu, mask: number): boolean
	return band(self.flags, mask) ~= 0
end

-- w accepts the historical boolean (false=8-bit, true=16-bit) plus 32 for the
-- 386 operand-size prefix. Keeping the boolean form avoids churning every
-- 8086/286 handler while still giving 32-bit ALU/shift results correct SZP.
function Cpu.setSZP(self: Cpu, res: number, w: any)
	local f = band(self.flags, bnot(ZF + SF + PF))
	if res == 0 then
		f = bor(f, ZF)
	end
	const signBit = if w == 32 then 0x80000000 elseif w == 16 or w == true then 0x8000 else 0x80
	if res >= signBit then
		f = bor(f, SF)
	end
	self.flags = bor(f, PARITY[band(res, 0xFF)])
end

function Cpu.modrm(self: Cpu): ModRM
	-- Reused because no handler retains a decoded ModRM across another decode.
	-- This removes a small table allocation from every memory/register operand.
	local e = self.modrmScratch
	local m = C_fetch8(self)
	const mod = rshift(m, 6)
	const reg = band(rshift(m, 3), 7)
	const rm = band(m, 7)
	e.mod = mod
	e.reg = reg
	e.rm = rm
	e.spBase = false
	if mod == 3 then
		e.off = nil
		e.addr = nil
		e.seg = nil
		return e
	end
	local off, segReg
	if self.address32 then
		local base: number? = nil
		local index: number? = nil
		local scale = 1
		segReg = "ds"
		if rm == 4 then
			const sib = C_fetch8(self)
			scale = lshift(1, rshift(sib, 6))
			const indexField = band(rshift(sib, 3), 7)
			const baseField = band(sib, 7)
			if indexField ~= 4 then
				index = C_rr32(self, indexField)
			end
			if mod == 0 and baseField == 5 then
				off = C_fetch32(self)
			else
				base = C_rr32(self, baseField)
				if baseField == 4 or baseField == 5 then
					segReg = "ss"
				end
				if baseField == 4 then
					e.spBase = true
				end
			end
		elseif mod == 0 and rm == 5 then
			off = C_fetch32(self)
		else
			base = C_rr32(self, rm)
			if rm == 5 then
				segReg = "ss"
			end
		end
		if off == nil then
			local displacement = 0
			if mod == 1 then
				displacement = sign8(C_fetch8(self))
			elseif mod == 2 then
				displacement = C_fetch32(self)
			end
			off = band((base or 0) + displacement, 0xFFFFFFFF)
		end
		if index then
			off = band((off :: number) + index * scale, 0xFFFFFFFF)
		end
	else
		if mod == 0 and rm == 6 then
			off, segReg = C_fetch16(self), "ds"
		else
			const r = self.regs
			if rm == 0 then
				off, segReg = buffer.readu16(r, 12) + buffer.readu16(r, 24), "ds"
			elseif rm == 1 then
				off, segReg = buffer.readu16(r, 12) + buffer.readu16(r, 28), "ds"
			elseif rm == 2 then
				off, segReg = buffer.readu16(r, 20) + buffer.readu16(r, 24), "ss"
			elseif rm == 3 then
				off, segReg = buffer.readu16(r, 20) + buffer.readu16(r, 28), "ss"
			elseif rm == 4 then
				off, segReg = buffer.readu16(r, 24), "ds"
			elseif rm == 5 then
				off, segReg = buffer.readu16(r, 28), "ds"
			elseif rm == 6 then
				off, segReg = buffer.readu16(r, 20), "ss"
			else
				off, segReg = buffer.readu16(r, 12), "ds"
			end
			if mod == 1 then
				off += sign8(C_fetch8(self))
			elseif mod == 2 then
				off += C_fetch16(self)
			end
			off = band(off, 0xFFFF)
		end
	end
	if self.osegReg then
		segReg = self.osegReg
	end
	const offValue = off :: number
	e.off = offValue
	e.addr = C_baseOf(self, segReg) + offValue
	e.seg = segReg
	return e
end

function Cpu.readRM8(self: Cpu, e: ModRM): number
	if e.mod == 3 then
		return C_rb(self, e.rm)
	end
	return C_read8(self, C_linear(self, e.seg :: string, e.off :: number, 1))
end

function Cpu.writeRM8(self: Cpu, e: ModRM, v: number)
	if e.mod == 3 then
		C_wb(self, e.rm, v)
	else
		C_write8(self, C_linear(self, e.seg :: string, e.off :: number, 1), v)
	end
end

function Cpu.readRM16(self: Cpu, e: ModRM): number
	if e.mod == 3 then
		return C_rr(self, e.rm)
	end
	return C_read16(self, C_linear(self, e.seg :: string, e.off :: number, 2))
end

function Cpu.writeRM16(self: Cpu, e: ModRM, v: number)
	if e.mod == 3 then
		C_wr(self, e.rm, v)
	else
		C_write16(self, C_linear(self, e.seg :: string, e.off :: number, 2), v)
	end
end

function Cpu.readRM32(self: Cpu, e: ModRM): number
	if e.mod == 3 then
		return C_rr32(self, e.rm)
	end
	return C_read32(self, C_linear(self, e.seg :: string, e.off :: number, 4))
end

function Cpu.writeRM32(self: Cpu, e: ModRM, v: number)
	if e.mod == 3 then
		C_wr32(self, e.rm, v)
	else
		C_write32(self, C_linear(self, e.seg :: string, e.off :: number, 4), v)
	end
end

-- Operand-size-directed helpers (16-bit unless the current instruction has a
-- 0x66 prefix and the CPU is a 386+).
function Cpu.readRM(self: Cpu, e: ModRM): number
	if e.mod == 3 then
		return C_rrw(self, e.rm)
	end
	const addr = C_linear(self, e.seg :: string, e.off :: number, if self.operand32 then 4 else 2)
	if self.operand32 then
		return C_read32(self, addr)
	end
	return C_read16(self, addr)
end

function Cpu.writeRM(self: Cpu, e: ModRM, v: number)
	if e.mod == 3 then
		C_wrw(self, e.rm, v)
		return
	end
	const addr = C_linear(self, e.seg :: string, e.off :: number, if self.operand32 then 4 else 2)
	if self.operand32 then
		C_write32(self, addr, v)
	else
		C_write16(self, addr, v)
	end
end

function Cpu.rrw(self: Cpu, i: number): number
	if self.operand32 then
		return buffer.readu32(self.regs, i * 4)
	end
	return buffer.readu16(self.regs, i * 4)
end

function Cpu.wrw(self: Cpu, i: number, v: number)
	if self.operand32 then
		buffer.writeu32(self.regs, i * 4, v)
	else
		C_wr(self, i, v)
	end
end

-- op: 0 ADD, 1 OR, 2 ADC, 3 SBB, 4 AND, 5 SUB, 6 XOR, 7 CMP
-- w: false/8 = byte, true/16 = word, 32 = dword.
local function doALU(cpu: any, op: number, a: number, b: number, w: any): number
	const width = if w == 32 then 32 elseif w == 16 or w == true then 16 else 8
	const maxv = if width == 32 then 0xFFFFFFFF elseif width == 16 then 0xFFFF else 0xFF
	const signv = if width == 32 then 0x80000000 elseif width == 16 then 0x8000 else 0x80
	local res, cf, of
	if op == 0 or op == 2 then
		local c = 0
		if op == 2 and C_getF(cpu, CF) then
			c = 1
		end
		res = a + b + c
		cf = res > maxv
		of = band(band(bnot(bxor(a, b)), bxor(a, res)), signv) ~= 0
	elseif op == 3 or op == 5 or op == 7 then
		local c = 0
		if op == 3 and C_getF(cpu, CF) then
			c = 1
		end
		res = a - b - c
		cf = res < 0
		of = band(band(bxor(a, b), bxor(a, res)), signv) ~= 0
	else
		if op == 1 then
			res = bor(a, b)
		elseif op == 4 then
			res = band(a, b)
		else
			res = bxor(a, b)
		end
		cf, of = false, false
	end
	res = band(res, maxv)
	-- Equivalent to three setbits calls plus setSZP, but keeps the flags word
	-- in a local for the common ALU path.
	local f = band(cpu.flags, bnot(bor(CF, OFLG, AF, ZF, SF, PF)))
	if cf then
		f = bor(f, CF)
	end
	if of then
		f = bor(f, OFLG)
	end
	if band(bxor(bxor(a, b), res), 16) ~= 0 then
		f = bor(f, AF)
	end
	if res == 0 then
		f = bor(f, ZF)
	end
	if res >= signv then
		f = bor(f, SF)
	end
	cpu.flags = bor(f, PARITY[band(res, 0xFF)])
	return res
end

-- op: 0 ROL, 1 ROR, 2 RCL, 3 RCR, 4 SHL, 5 SHR, 6 SHL alias, 7 SAR
-- 8086 semantics for the count (not masked; CF/OF as documented). On the
-- 80186+ the shift group also updates SZP for SHL/SHR/SAR (rotates leave SZP
-- alone); Windows 3.0 real-mode code branches on those flags right after a
-- shift, so they cannot be left stale.
local function doShift(cpu: any, op: number, v: number, cnt: number, w: any): number
	const width = if w == 32 then 32 elseif w == 16 or w == true then 16 else 8
	const bits = width
	const maxv = if width == 32 then 0xFFFFFFFF elseif width == 16 then 0xFFFF else 0xFF
	const msb = if width == 32 then 0x80000000 elseif width == 16 then 0x8000 else 0x80
	if cnt == 0 then
		return band(v, maxv)
	end
	-- 386+ masks the count to five bits; an 8086/286 uses the raw CL value.
	if cpu.level >= CPU_386 then
		cnt = band(cnt, 0x1F)
		if cnt == 0 then
			return band(v, maxv)
		end
	end
	local cf = C_getF(cpu, CF)
	local res, of = band(v, maxv), false

	if op == 4 or op == 6 then
		res = band(v, maxv)
		for _ = 1, cnt do
			cf = band(res, msb) ~= 0
			res = band(lshift(res, 1), maxv)
		end
		of = cnt == 1 and (cf ~= (band(res, msb) ~= 0)) or false
	elseif op == 5 then
		res = band(v, maxv)
		of = cnt == 1 and (band(v, msb) ~= 0) or false
		for _ = 1, cnt do
			cf = band(res, 1) ~= 0
			res = rshift(res, 1)
		end
	elseif op == 7 then
		local sv = if width == 32
			then sign32(band(v, 0xFFFFFFFF))
			elseif width == 16 then sign16(v)
			else sign8(v)
		if cnt >= bits then
			res = sv < 0 and maxv or 0
			cf = sv < 0
		else
			res = band(math.floor(sv / (2 ^ cnt)), maxv)
			cf = band(rshift(band(sv, maxv), cnt - 1), 1) == 1
		end
		of = false
	elseif op == 0 then
		local c = cnt % bits
		if c == 0 then
			res = band(v, maxv)
			cf = band(v, 1) == 1
		else
			res = band(bor(lshift(v, c), rshift(v, bits - c)), maxv)
			cf = band(res, 1) == 1
		end
		of = cnt == 1 and (cf ~= (band(res, msb) ~= 0)) or false
	elseif op == 1 then
		local c = cnt % bits
		if c == 0 then
			res = band(v, maxv)
			cf = band(v, msb) ~= 0
		else
			res = band(bor(rshift(v, c), lshift(v, bits - c)), maxv)
			cf = band(res, msb) ~= 0
		end
		of = cnt == 1 and ((band(res, msb) ~= 0) ~= (band(res, rshift(msb, 1)) ~= 0)) or false
	elseif op == 2 then
		if width == 32 then
			res = band(v, 0xFFFFFFFF)
			for _ = 1, cnt do
				const nextCf = band(res, msb) ~= 0
				res = band(bor(lshift(res, 1), if cf then 1 else 0), 0xFFFFFFFF)
				cf = nextCf
			end
			-- A 33-bit rotate leaves the original CF after a full turn.
			if cnt % 33 == 0 then
				cf = C_getF(cpu, CF)
			end
		else
			const rotWidth = bits + 1
			const c = cnt % rotWidth
			if c == 0 then
				res = band(v, maxv)
			else
				const combined = bor(lshift(v, 1), if cf then 1 else 0)
				const mask = lshift(1, rotWidth) - 1
				const rot = band(bor(lshift(combined, c), rshift(combined, rotWidth - c)), mask)
				res = band(rshift(rot, 1), maxv)
				cf = band(rot, 1) == 1
			end
		end
		of = cnt == 1 and (cf ~= (band(res, msb) ~= 0)) or false
	else
		if width == 32 then
			res = band(v, 0xFFFFFFFF)
			for _ = 1, cnt do
				const nextCf = band(res, 1) ~= 0
				res = band(bor(rshift(res, 1), if cf then msb else 0), 0xFFFFFFFF)
				cf = nextCf
			end
			if cnt % 33 == 0 then
				cf = C_getF(cpu, CF)
			end
		else
			const rotWidth = bits + 1
			const c = cnt % rotWidth
			const combined = bor(v, if cf then lshift(1, bits) else 0)
			if c == 0 then
				res = band(v, maxv)
			else
				const mask = lshift(1, rotWidth) - 1
				const rot = band(bor(rshift(combined, c), lshift(combined, rotWidth - c)), mask)
				res = band(rot, maxv)
				cf = band(rshift(rot, bits), 1) == 1
			end
		end
		of = cnt == 1 and ((band(res, msb) ~= 0) ~= (band(res, rshift(msb, 1)) ~= 0)) or false
	end

	C_setbits(cpu, CF, cf)
	C_setbits(cpu, OFLG, of)
	if op == 4 or op == 5 or op == 6 or op == 7 then
		C_setSZP(cpu, res, width)
	end
	return res
end

const H: { [number]: any } = {}

-- ALU families: opcode = aluOp*8 + form
-- form: 0 rm8,r8 | 1 rm16,r16 | 2 r8,rm8 | 3 r16,rm16 | 4 AL,imm8 | 5 AX,imm16
for aluOp = 0, 7 do
	local base = aluOp * 8
	H[base + 0] = function(cpu: any)
		local e = C_modrm(cpu)
		local res = doALU(cpu, aluOp, C_readRM8(cpu, e), C_rb(cpu, e.reg), false)
		if aluOp ~= 7 then
			C_writeRM8(cpu, e, res)
		end
	end
	H[base + 1] = function(cpu: any)
		local e = C_modrm(cpu)
		const width = if cpu.operand32 then 32 else 16
		local res = doALU(cpu, aluOp, C_readRM(cpu, e), C_rrw(cpu, e.reg), width)
		if aluOp ~= 7 then
			C_writeRM(cpu, e, res)
		end
	end
	H[base + 2] = function(cpu: any)
		local e = C_modrm(cpu)
		local res = doALU(cpu, aluOp, C_rb(cpu, e.reg), C_readRM8(cpu, e), false)
		if aluOp ~= 7 then
			C_wb(cpu, e.reg, res)
		end -- CMP r8,r/m8 (0x38) must not write
	end
	H[base + 3] = function(cpu: any)
		local e = C_modrm(cpu)
		const width = if cpu.operand32 then 32 else 16
		local res = doALU(cpu, aluOp, C_rrw(cpu, e.reg), C_readRM(cpu, e), width)
		if aluOp ~= 7 then
			C_wrw(cpu, e.reg, res)
		end -- CMP r16,r/m16 (0x39) must not write
	end
	H[base + 4] = function(cpu: any)
		local res = doALU(cpu, aluOp, C_rb(cpu, 0), C_fetch8(cpu), false)
		if aluOp ~= 7 then
			C_wb(cpu, 0, res)
		end -- CMP AL,imm8 (0x3C) must not write
	end
	H[base + 5] = function(cpu: any)
		const width = if cpu.operand32 then 32 else 16
		local res = doALU(
			cpu,
			aluOp,
			C_rrw(cpu, 0),
			if width == 32 then C_fetch32(cpu) else C_fetch16(cpu),
			width
		)
		if aluOp ~= 7 then
			C_wrw(cpu, 0, res)
		end -- CMP AX,imm16 (0x3D) must not write
	end
end

-- segment push/pop: with a 32-bit operand size the push writes a full dword (the
-- selector zero-extended) and the pop consumes one, so protected-mode 32-bit
-- code that saves DS/ES around a handler keeps its stack aligned.
local function pushSeg(cpu: any, value: number)
	if cpu.operand32 then
		C_push32(cpu, value)
	else
		C_push16(cpu, value)
	end
end
local function popSeg(cpu: any): number
	return if cpu.operand32 then C_pop32(cpu) else C_pop16(cpu)
end
H[0x06] = function(cpu: any)
	pushSeg(cpu, cpu.es)
end
H[0x07] = function(cpu: any)
	C_loadSeg(cpu, "es", popSeg(cpu))
end
H[0x0E] = function(cpu: any)
	pushSeg(cpu, cpu.cs)
end
H[0x0F] = function(cpu: any)
	if cpu.config.popCS == false then
		error("opcode 0F (POP CS) disabled; reserved for 386 two-byte escape")
	end
	cpu.cs = C_pop16(cpu)
end
H[0x16] = function(cpu: any)
	pushSeg(cpu, cpu.ss)
end
H[0x17] = function(cpu: any)
	if C_loadSeg(cpu, "ss", popSeg(cpu)) then
		cpu.irqDelay = 1 -- POP SS inhibits interrupts for one instruction
	end
end
H[0x1E] = function(cpu: any)
	pushSeg(cpu, cpu.ds)
end
H[0x1F] = function(cpu: any)
	C_loadSeg(cpu, "ds", popSeg(cpu))
end

-- BCD adjust
H[0x27] = function(cpu: any) -- DAA
	local al = C_rb(cpu, 0)
	local oldal, oldcf = al, C_getF(cpu, CF)
	local cf = false
	if band(al, 0x0F) > 9 or C_getF(cpu, AF) then
		cf = (al + 6 > 0xFF) or oldcf
		al = band(al + 6, 0xFF)
		C_setbits(cpu, AF, true)
	else
		C_setbits(cpu, AF, false)
	end
	if oldal > 0x99 or oldcf then
		al = band(al + 0x60, 0xFF)
		cf = true
	end
	C_wb(cpu, 0, al)
	C_setbits(cpu, CF, cf)
	C_setSZP(cpu, al, false)
end
H[0x2F] = function(cpu: any) -- DAS
	local al = C_rb(cpu, 0)
	local oldal, oldcf = al, C_getF(cpu, CF)
	local cf = false
	if band(al, 0x0F) > 9 or C_getF(cpu, AF) then
		cf = (al < 6) or oldcf
		al = band(al - 6, 0xFF)
		C_setbits(cpu, AF, true)
	else
		C_setbits(cpu, AF, false)
	end
	if oldal > 0x99 or oldcf then
		al = band(al - 0x60, 0xFF)
		cf = true
	end
	C_wb(cpu, 0, al)
	C_setbits(cpu, CF, cf)
	C_setSZP(cpu, al, false)
end
H[0x37] = function(cpu: any) -- AAA
	if band(C_rb(cpu, 0), 0x0F) > 9 or C_getF(cpu, AF) then
		cpu.r[1] = band(cpu.r[1] + 0x106, 0xFFFF)
		C_setbits(cpu, AF, true)
		C_setbits(cpu, CF, true)
	else
		C_setbits(cpu, AF, false)
		C_setbits(cpu, CF, false)
	end
	C_wb(cpu, 0, band(C_rb(cpu, 0), 0x0F))
end
H[0x3F] = function(cpu: any) -- AAS
	if band(C_rb(cpu, 0), 0x0F) > 9 or C_getF(cpu, AF) then
		cpu.r[1] = band(cpu.r[1] - 6, 0xFFFF)
		C_wb(cpu, 4, C_rb(cpu, 4) - 1)
		C_setbits(cpu, AF, true)
		C_setbits(cpu, CF, true)
	else
		C_setbits(cpu, AF, false)
		C_setbits(cpu, CF, false)
	end
	C_wb(cpu, 0, band(C_rb(cpu, 0), 0x0F))
end

-- INC/DEC/PUSH/POP r16 (reg index i)
for i = 0, 7 do
	H[0x40 + i] = function(cpu: any)
		local cf = C_getF(cpu, CF)
		const width = if cpu.operand32 then 32 else 16
		C_wrw(cpu, i, doALU(cpu, 0, C_rrw(cpu, i), 1, width))
		C_setbits(cpu, CF, cf)
	end
	H[0x48 + i] = function(cpu: any)
		local cf = C_getF(cpu, CF)
		const width = if cpu.operand32 then 32 else 16
		C_wrw(cpu, i, doALU(cpu, 5, C_rrw(cpu, i), 1, width))
		C_setbits(cpu, CF, cf)
	end
	H[0x50 + i] = function(cpu: any)
		if cpu.operand32 then
			C_push32(cpu, C_rr32(cpu, i))
		elseif i == 4 and cpu.level == CPU_8086 then
			-- 8086 quirk: PUSH SP pushes the DECREMENTED value.
			C_push16(cpu, band(cpu.r[5] - 2, 0xFFFF))
		else
			C_push16(cpu, C_rr(cpu, i))
		end
	end
	H[0x58 + i] = function(cpu: any)
		if cpu.operand32 then
			C_wr32(cpu, i, C_pop32(cpu))
		else
			C_wr(cpu, i, C_pop16(cpu))
		end
	end
end

-- Jcc (70-7F rel8); 60-6F alias them on 8086
-- Signed conditions compare SF and OF as booleans, not as their mask values:
-- SF=0x80 and OF=0x800 are unequal even though both flags are set.
local function signDiff(f: number): boolean
	return (band(f, SF) ~= 0) ~= (band(f, OFLG) ~= 0)
end

const COND: { (flags: number) -> boolean } = {
	function(f)
		return band(f, OFLG) ~= 0
	end,
	function(f)
		return band(f, OFLG) == 0
	end,
	function(f)
		return band(f, CF) ~= 0
	end,
	function(f)
		return band(f, CF) == 0
	end,
	function(f)
		return band(f, ZF) ~= 0
	end,
	function(f)
		return band(f, ZF) == 0
	end,
	function(f)
		return band(f, bor(CF, ZF)) ~= 0
	end,
	function(f)
		return band(f, bor(CF, ZF)) == 0
	end,
	function(f)
		return band(f, SF) ~= 0
	end,
	function(f)
		return band(f, SF) == 0
	end,
	function(f)
		return band(f, PF) ~= 0
	end,
	function(f)
		return band(f, PF) == 0
	end,
	function(f)
		return signDiff(f)
	end,
	function(f)
		return not signDiff(f)
	end,
	function(f)
		return band(f, ZF) ~= 0 or signDiff(f)
	end,
	function(f)
		return band(f, ZF) == 0 and not signDiff(f)
	end,
}
for i = 0, 15 do
	H[0x70 + i] = function(cpu: any)
		local d = C_fetch8(cpu)
		if d >= 0x80 then
			d -= 0x100
		end
		if COND[i + 1](cpu.flags) then
			cpu.ip = band(cpu.ip + d, C_ipMask(cpu))
		end
	end
	H[0x60 + i] = H[0x70 + i]
end

-- group 1: 80/81/82/83
local function group1(cpu: any, width: number, signExtImm: boolean)
	local e = C_modrm(cpu)
	local op = e.reg
	local a = if width == 8 then C_readRM8(cpu, e) else C_readRM(cpu, e)
	local b
	if width ~= 8 and signExtImm then
		b = sign8(C_fetch8(cpu))
		if width == 32 then
			b = band(b, 0xFFFFFFFF)
		else
			b = band(b, 0xFFFF)
		end
	elseif width == 32 then
		b = C_fetch32(cpu)
	elseif width == 16 then
		b = C_fetch16(cpu)
	else
		b = C_fetch8(cpu)
	end
	local res = doALU(cpu, op, a, b, width)
	if op ~= 7 then
		if width == 8 then
			C_writeRM8(cpu, e, res)
		else
			C_writeRM(cpu, e, res)
		end
	end
end
H[0x80] = function(cpu: any)
	group1(cpu, 8, false)
end
H[0x81] = function(cpu: any)
	group1(cpu, if cpu.operand32 then 32 else 16, false)
end
H[0x82] = H[0x80]
H[0x83] = function(cpu: any)
	group1(cpu, if cpu.operand32 then 32 else 16, true)
end

-- TEST r/m,reg
H[0x84] = function(cpu: any)
	local e = C_modrm(cpu)
	doALU(cpu, 4, C_readRM8(cpu, e), C_rb(cpu, e.reg), false)
end
H[0x85] = function(cpu: any)
	local e = C_modrm(cpu)
	doALU(cpu, 4, C_readRM(cpu, e), C_rrw(cpu, e.reg), if cpu.operand32 then 32 else 16)
end

-- XCHG r/m,reg
H[0x86] = function(cpu: any)
	local e = C_modrm(cpu)
	local a, b = C_readRM8(cpu, e), C_rb(cpu, e.reg)
	C_writeRM8(cpu, e, b)
	C_wb(cpu, e.reg, a)
end
H[0x87] = function(cpu: any)
	local e = C_modrm(cpu)
	local a, b = C_readRM(cpu, e), C_rrw(cpu, e.reg)
	C_writeRM(cpu, e, b)
	C_wrw(cpu, e.reg, a)
end

-- MOV family
H[0x88] = function(cpu: any)
	local e = C_modrm(cpu)
	C_writeRM8(cpu, e, C_rb(cpu, e.reg))
end
H[0x89] = function(cpu: any)
	local e = C_modrm(cpu)
	C_writeRM(cpu, e, C_rrw(cpu, e.reg))
end
H[0x8A] = function(cpu: any)
	local e = C_modrm(cpu)
	C_wb(cpu, e.reg, C_readRM8(cpu, e))
end
H[0x8B] = function(cpu: any)
	local e = C_modrm(cpu)
	C_wrw(cpu, e.reg, C_readRM(cpu, e))
end

local SEGREG = { "es", "cs", "ss", "ds", "fs", "gs" }
H[0x8C] = function(cpu: any)
	const e = C_modrm(cpu)
	if e.reg > 5 then
		invalidOpcode(cpu, "MOV from an undefined segment register")
	end
	const value = cpu[SEGREG[e.reg + 1]]
	if e.mod == 3 and cpu.level >= CPU_386 and cpu.operand32 then
		-- MOV r32,Sreg zero-extends the 16-bit selector into the 32-bit
		-- destination (386+). The memory form always stores 16 bits.
		C_wr32(cpu, e.rm, value)
	else
		C_writeRM16(cpu, e, value)
	end
end
H[0x8D] = function(cpu: any)
	local e = C_modrm(cpu)
	if e.mod == 3 then
		invalidOpcode(cpu, "LEA with register operand")
	end
	C_wrw(cpu, e.reg, e.off)
end
H[0x8E] = function(cpu: any)
	const e = C_modrm(cpu)
	if e.reg == 1 or e.reg > 5 then
		invalidOpcode(cpu, "MOV CS, r/m is reserved")
	end
	const reg = SEGREG[e.reg + 1]
	if C_loadSeg(cpu, reg, C_readRM16(cpu, e)) and reg == "ss" then
		cpu.irqDelay = 1 -- MOV SS inhibits interrupts for one instruction
	end
end
H[0x8F] = function(cpu: any)
	local e = C_modrm(cpu)
	const width = if cpu.operand32 then 4 else 2
	const value = if width == 4 then C_pop32(cpu) else C_pop16(cpu)
	if e.spBase then
		-- POP m addressed through ESP uses ESP as it is after the pop
		-- (Win98's 16->32 thunk does POP DWORD [ESP+8] before its RETF).
		e.off = band((e.off :: number) + width, 0xFFFFFFFF)
		e.addr = (e.addr :: number) + width
	end
	if width == 4 then
		C_writeRM32(cpu, e, value)
	else
		C_writeRM16(cpu, e, value)
	end
end

H[0x90] = function() end -- NOP
for i = 1, 7 do
	H[0x90 + i] = function(cpu: any) -- XCHG eAX,r
		const a = C_rrw(cpu, 0)
		C_wrw(cpu, 0, C_rrw(cpu, i))
		C_wrw(cpu, i, a)
	end
end

H[0x98] = function(cpu: any) -- CBW / CWDE
	if cpu.operand32 then
		const ax = C_rr(cpu, 0)
		C_wr32(cpu, 0, if ax >= 0x8000 then bor(0xFFFF0000, ax) else ax)
	else
		local al = C_rb(cpu, 0)
		C_wr(cpu, 0, al >= 0x80 and bor(0xFF00, al) or al)
	end
end
H[0x99] = function(cpu: any) -- CWD / CDQ
	if cpu.operand32 then
		C_wr32(cpu, 2, if C_rr32(cpu, 0) >= 0x80000000 then 0xFFFFFFFF else 0)
	else
		C_wr(cpu, 2, C_rr(cpu, 0) >= 0x8000 and 0xFFFF or 0)
	end
end
H[0x9A] = function(cpu: any) -- CALL far imm
	const ip = if cpu.operand32 then C_fetch32(cpu) else C_fetch16(cpu)
	const cs = C_fetch16(cpu)
	cpu:farCall(cs, ip, true)
end
H[0x9B] = function(cpu: any) -- WAIT/FWAIT observes a pending x87 #MF
	if band(cpu.cr0, bor(CR0_MP, CR0_TS)) == bor(CR0_MP, CR0_TS) then
		cpu:fault(7) -- #NM: the pending error belongs to another task
	elseif cpu.fpu then
		cpu.fpu:wait(cpu)
	end
end
-- IOPL-sensitive instructions (CLI, STI, PUSHF, POPF, INT n, IRET). In V86 mode
-- they raise #GP(0) unless IOPL is 3, which is how the Win9x VMM traps and
-- virtualizes them; in protected mode only CLI/STI check CPL against IOPL.
local function v86Sensitive(cpu: any): boolean
	if C_isV86(cpu) and band(rshift(cpu.flags, 12), 3) < 3 then
		cpu:fault(13, 0)
		return true
	end
	return false
end

-- HLT, CLTS, MOV CRn/DRn, LGDT/LIDT/LLDT/LTR/LMSW, INVD/WBINVD/INVLPG:
-- #GP(0) outside ring 0, V86 included (the Win98 VMM spots idle V86 VMs by
-- their trapped HLT).
local function privilegeDenied(cpu: any): boolean
	if C_isProtected(cpu) and (C_isV86(cpu) or C_cpl(cpu) ~= 0) then
		cpu:fault(13, 0)
		return true
	end
	return false
end

local function ifChangeDenied(cpu: any): boolean
	if not C_isProtected(cpu) then
		return false
	end
	if C_isV86(cpu) then
		return v86Sensitive(cpu)
	end
	if C_cpl(cpu) > band(rshift(cpu.flags, 12), 3) then
		cpu:fault(13, 0)
		return true
	end
	return false
end

H[0x9C] = function(cpu: any) -- PUSHF / PUSHFD
	if v86Sensitive(cpu) then
		return
	end
	if cpu.operand32 then
		C_push32(cpu, bor(band(cpu.flags, bnot(bor(VM, RF))), ALWAYS)) -- VM and RF read 0
	else
		C_push16(cpu, cpu.flags)
	end
end
-- POPF/IRET privilege rules in protected mode: only CPL 0 changes IOPL, and IF
-- changes only when CPL <= IOPL; otherwise those bits keep their old value
-- (no fault). Real mode and V86 are handled by the callers' own checks.
local function privilegedFlags(cpu: any, newFlags: number): number
	if not C_isProtected(cpu) then
		return newFlags
	end
	if C_isV86(cpu) then
		-- V86 POPF/IRET (IOPL 3 only; lower traps) leave IOPL, VM, VIP and VIF
		-- alone: a DOS `push 0 / popf` must not drop IOPL or leave V86 mode.
		return bor(band(newFlags, bnot(0x1A3000)), band(cpu.flags, 0x1A3000))
	end
	const cpl = C_cpl(cpu)
	const old = cpu.flags
	if cpl > 0 then
		newFlags = bor(band(newFlags, bnot(0x3000)), band(old, 0x3000))
	end
	if cpl > band(rshift(old, 12), 3) then
		newFlags = bor(band(newFlags, bnot(0x200)), band(old, 0x200))
	end
	return newFlags
end

H[0x9D] = function(cpu: any) -- POPF / POPFD
	if v86Sensitive(cpu) then
		return
	end
	const wasEnabled = C_getF(cpu, IFF)
	local value
	if cpu.operand32 then
		value = C_pop32(cpu)
		-- POPFD never changes VM, RF, VIF or VIP.
		value = bor(band(value, bnot(0x1B0000)), band(cpu.flags, 0x1B0000))
	else
		value = C_pop16(cpu)
		-- A 16-bit POPF leaves the upper half (VM, RF, AC...) alone: V86 code
		-- that runs POPF must not drop out of virtual-8086 mode.
		value = bor(band(cpu.flags, 0xFFFF0000), band(value, 0xFFFF))
	end
	cpu.flags = bor(band(privilegedFlags(cpu, value), cpu.flagMask), cpu.fixedFlags)
	if not wasEnabled and C_getF(cpu, IFF) then
		cpu.irqDelay = 1 -- interrupt shadow after POPF
	end
end
H[0x9E] = function(cpu: any) -- SAHF
	local ah = C_rb(cpu, 4)
	cpu.flags = bor(band(cpu.flags, bnot(0xD5)), band(ah, 0xD5), ALWAYS)
end
H[0x9F] = function(cpu: any) -- LAHF
	C_wb(cpu, 4, bor(band(cpu.flags, 0xD5), ALWAYS))
end

-- MOV AL/AX/EAX <-> moffs (address-size prefix controls the offset width).
local function moffs(cpu: any, size: number)
	const off = if cpu.address32 then C_fetch32(cpu) else C_fetch16(cpu)
	return C_linear(cpu, cpu.osegReg or "ds", off, size)
end
H[0xA0] = function(cpu: any)
	C_wb(cpu, 0, C_read8(cpu, moffs(cpu, 1)))
end
H[0xA1] = function(cpu: any)
	if cpu.operand32 then
		C_wr32(cpu, 0, C_read32(cpu, moffs(cpu, 4)))
	else
		C_wr(cpu, 0, C_read16(cpu, moffs(cpu, 2)))
	end
end
H[0xA2] = function(cpu: any)
	C_write8(cpu, moffs(cpu, 1), C_rb(cpu, 0))
end
H[0xA3] = function(cpu: any)
	if cpu.operand32 then
		C_write32(cpu, moffs(cpu, 4), C_rr32(cpu, 0))
	else
		C_write16(cpu, moffs(cpu, 2), C_rr(cpu, 0))
	end
end

-- string ops: 0 MOVS, 1 CMPS, 2 STOS, 3 LODS, 4 SCAS
-- Plain module-level helpers (no per-instruction closures): string moves are
-- hot in Windows' copy and fill loops.
local function strIndex(cpu: any, index: number, a32: boolean): number
	return if a32 then C_rr32(cpu, index) else C_rr(cpu, index)
end

local function strSetIndex(cpu: any, index: number, value: number, a32: boolean)
	if a32 then
		C_wr32(cpu, index, value)
	else
		C_wr(cpu, index, value)
	end
end

local function strRead(cpu: any, addr: number, sz: number): number
	if sz == 4 then
		return C_read32(cpu, addr)
	elseif sz == 2 then
		return C_read16(cpu, addr)
	end
	return C_read8(cpu, addr)
end

local function strWrite(cpu: any, addr: number, value: number, sz: number)
	if sz == 4 then
		C_write32(cpu, addr, value)
	elseif sz == 2 then
		C_write16(cpu, addr, value)
	else
		C_write8(cpu, addr, value)
	end
end

local function strAcc(cpu: any, sz: number): number
	return if sz == 4 then C_rr32(cpu, 0) elseif sz == 2 then C_rr(cpu, 0) else C_rb(cpu, 0)
end

local function stringStep(
	cpu: any,
	id: number,
	sz: number,
	a32: boolean,
	mask: number,
	delta: number,
	sReg: string,
	flagWidth: any
)
	if id == 0 then
		const value = strRead(cpu, C_linear(cpu, sReg, strIndex(cpu, 6, a32), sz), sz)
		strWrite(cpu, C_linear(cpu, "es", strIndex(cpu, 7, a32), sz), value, sz)
		strSetIndex(cpu, 6, band(strIndex(cpu, 6, a32) + delta, mask), a32)
		strSetIndex(cpu, 7, band(strIndex(cpu, 7, a32) + delta, mask), a32)
	elseif id == 1 then
		const a = strRead(cpu, C_linear(cpu, sReg, strIndex(cpu, 6, a32), sz), sz)
		const b = strRead(cpu, C_linear(cpu, "es", strIndex(cpu, 7, a32), sz), sz)
		doALU(cpu, 5, a, b, flagWidth)
		strSetIndex(cpu, 6, band(strIndex(cpu, 6, a32) + delta, mask), a32)
		strSetIndex(cpu, 7, band(strIndex(cpu, 7, a32) + delta, mask), a32)
	elseif id == 2 then
		strWrite(cpu, C_linear(cpu, "es", strIndex(cpu, 7, a32), sz), strAcc(cpu, sz), sz)
		strSetIndex(cpu, 7, band(strIndex(cpu, 7, a32) + delta, mask), a32)
	elseif id == 3 then
		const value = strRead(cpu, C_linear(cpu, sReg, strIndex(cpu, 6, a32), sz), sz)
		if sz == 4 then
			C_wr32(cpu, 0, value)
		elseif sz == 2 then
			C_wr(cpu, 0, value)
		else
			C_wb(cpu, 0, value)
		end
		strSetIndex(cpu, 6, band(strIndex(cpu, 6, a32) + delta, mask), a32)
	else
		const value = strAcc(cpu, sz)
		doALU(
			cpu,
			5,
			value,
			strRead(cpu, C_linear(cpu, "es", strIndex(cpu, 7, a32), sz), sz),
			flagWidth
		)
		strSetIndex(cpu, 7, band(strIndex(cpu, 7, a32) + delta, mask), a32)
	end
end

local function stringOp(cpu: any, id: number, width: number)
	const sz = width
	-- doALU's width argument is the flag-width vocabulary (32/16/true/8), not the
	-- byte count; a raw byte count of 2/4 would silently fall through to 8-bit
	-- flags and make CMPS/SCAS judge 16/32-bit compares by the low byte only.
	const flagWidth = if width == 4 then 32 elseif width == 2 then 16 else false
	const delta = if C_getF(cpu, DFF) then -sz else sz
	const a32 = cpu.address32 and true or false
	const mask = if a32 then 0xFFFFFFFF else 0xFFFF
	const sReg = cpu.osegReg or "ds"
	if not cpu.rep then
		stringStep(cpu, id, sz, a32, mask, delta, sReg, flagWidth)
		return
	end
	const isCmp = (id == 1 or id == 4)
	while strIndex(cpu, 1, a32) ~= 0 do
		stringStep(cpu, id, sz, a32, mask, delta, sReg, flagWidth)
		strSetIndex(cpu, 1, band(strIndex(cpu, 1, a32) - 1, mask), a32)
		if isCmp then
			const zf = C_getF(cpu, ZF)
			if cpu.rep == 1 and not zf then
				break
			end
			if cpu.rep == 2 and zf then
				break
			end
		end
	end
end
H[0xA4] = function(cpu: any)
	stringOp(cpu, 0, 1)
end
H[0xA5] = function(cpu: any)
	stringOp(cpu, 0, if cpu.operand32 then 4 else 2)
end
H[0xA6] = function(cpu: any)
	stringOp(cpu, 1, 1)
end
H[0xA7] = function(cpu: any)
	stringOp(cpu, 1, if cpu.operand32 then 4 else 2)
end
H[0xAA] = function(cpu: any)
	stringOp(cpu, 2, 1)
end
H[0xAB] = function(cpu: any)
	stringOp(cpu, 2, if cpu.operand32 then 4 else 2)
end
H[0xAC] = function(cpu: any)
	stringOp(cpu, 3, 1)
end
H[0xAD] = function(cpu: any)
	stringOp(cpu, 3, if cpu.operand32 then 4 else 2)
end
H[0xAE] = function(cpu: any)
	stringOp(cpu, 4, 1)
end
H[0xAF] = function(cpu: any)
	stringOp(cpu, 4, if cpu.operand32 then 4 else 2)
end

H[0xA8] = function(cpu: any)
	doALU(cpu, 4, C_rb(cpu, 0), C_fetch8(cpu), false)
end
H[0xA9] = function(cpu: any)
	const width = if cpu.operand32 then 32 else 16
	doALU(cpu, 4, C_rrw(cpu, 0), if width == 32 then C_fetch32(cpu) else C_fetch16(cpu), width)
end

for i = 0, 7 do
	H[0xB0 + i] = function(cpu: any)
		C_wb(cpu, i, C_fetch8(cpu))
	end
	H[0xB8 + i] = function(cpu: any)
		if cpu.operand32 then
			C_wr32(cpu, i, C_fetch32(cpu))
		else
			C_wr(cpu, i, C_fetch16(cpu))
		end
	end
end

-- A near branch whose target lies beyond the CS limit raises #GP(0) on the
-- branch itself, before it pushes or pops anything. Win98's VMM narrows the
-- ring-0 code limit to FF000FFF and relies on that fault to catch calls into
-- its FF00xxxx callback stubs.
local function checkNearTarget(cpu: any, target: number)
	if target > cpu.segLimit.cs then
		C_linear(cpu, "cs", target, 1) -- faults in protected mode
		cpu:fault(13, 0)
		error(ABORT_INSTRUCTION, 0)
	end
end

H[0xC2] = function(cpu: any) -- RET imm16
	const n = C_fetch16(cpu)
	const sp = C_getSP(cpu)
	const target = if cpu.operand32 then C_pop32(cpu) else C_pop16(cpu)
	if target > cpu.segLimit.cs then
		C_setSP(cpu, sp)
		checkNearTarget(cpu, target)
	end
	cpu.ip = target
	const mask = if C_stack32(cpu) then 0xFFFFFFFF else 0xFFFF
	C_setSP(cpu, band(C_getSP(cpu) + n, mask))
end
H[0xC3] = function(cpu: any)
	const sp = C_getSP(cpu)
	const target = if cpu.operand32 then C_pop32(cpu) else C_pop16(cpu)
	if target > cpu.segLimit.cs then
		C_setSP(cpu, sp)
		checkNearTarget(cpu, target)
	end
	cpu.ip = target
end

-- LES/LDS/LSS/LFS/LGS: read the whole pointer, then load the segment, and
-- only then write the offset register, so a #NP/#GP on the selector leaves
-- the register intact for the restarted instruction (les bx,[bx]).
local function loadFarPointer(cpu: any, e: ModRM, reg: string): boolean
	if e.mod == 3 then
		invalidOpcode(cpu, "far pointer in a register")
	end
	const width = if cpu.operand32 then 6 else 4
	const addr = C_linear(cpu, e.seg :: string, e.off :: number, width)
	const offset = if cpu.operand32 then C_read32(cpu, addr) else C_read16(cpu, addr)
	const selector = C_read16(cpu, addr + width - 2)
	if C_loadSeg(cpu, reg, selector) == false then
		return false
	end
	if cpu.operand32 then
		C_wr32(cpu, e.reg, offset)
	else
		C_wr(cpu, e.reg, offset)
	end
	return true
end

H[0xC4] = function(cpu: any) -- LES r, m16:16 / m16:32
	loadFarPointer(cpu, C_modrm(cpu), "es")
end
H[0xC5] = function(cpu: any) -- LDS r, m16:16 / m16:32
	loadFarPointer(cpu, C_modrm(cpu), "ds")
end

H[0xC6] = function(cpu: any)
	local e = C_modrm(cpu)
	C_writeRM8(cpu, e, C_fetch8(cpu))
end
H[0xC7] = function(cpu: any)
	local e = C_modrm(cpu)
	if cpu.operand32 then
		C_writeRM32(cpu, e, C_fetch32(cpu))
	else
		C_writeRM16(cpu, e, C_fetch16(cpu))
	end
end

local function retf(cpu: any, extra: number)
	const width = if cpu.operand32 then 4 else 2
	if cpu.traceEnabled then
		const ssBase = C_baseOf(cpu, "ss")
		const sp = C_getSP(cpu)
		cpu.lastRetf = {
			fromCs = cpu.cs,
			fromIp = band(cpu.ip - 1, C_ipMask(cpu)),
			ss = cpu.ss,
			sp = sp,
			s0 = cpu.mem:read16(ssBase + band(sp, 0xFFFF)),
			s1 = cpu.mem:read16(ssBase + band(sp + 2, 0xFFFF)),
			s2 = cpu.mem:read16(ssBase + band(sp + 4, 0xFFFF)),
			s3 = cpu.mem:read16(ssBase + band(sp + 6, 0xFFFF)),
			s4 = cpu.mem:read16(ssBase + band(sp + 8, 0xFFFF)),
			s5 = cpu.mem:read16(ssBase + band(sp + 10, 0xFFFF)),
		}
	end
	const ip = C_popValue(cpu, width)
	const csSel = band(if width == 4 then C_pop32(cpu) else C_pop16(cpu), 0xFFFF)
	if cpu.lastRetf then
		cpu.lastRetf.ip = ip
		cpu.lastRetf.cs = csSel
		cpu.lastRetf.afterSp = C_getSP(cpu)
	end
	local outerSp, outerSs
	if C_isProtected(cpu) and not C_isV86(cpu) and band(csSel, 3) > C_cpl(cpu) then
		-- Outer return: release the copied gate parameters on the inner stack
		-- before popping SS:SP; the imm16 is applied again on the outer stack.
		if extra ~= 0 then
			const innerMask = if C_stack32(cpu) then 0xFFFFFFFF else 0xFFFF
			C_setSP(cpu, band(C_getSP(cpu) + extra, innerMask))
		end
		outerSp = C_popValue(cpu, width)
		outerSs = band(if width == 4 then C_pop32(cpu) else C_pop16(cpu), 0xFFFF)
	end
	cpu.ip = ip
	if C_loadSeg(cpu, "cs", csSel) == false then
		return -- #NP delivered: the handler's frame/SP must stay as built
	end
	if outerSs then
		C_loadSeg(cpu, "ss", outerSs)
		if width == 4 then
			-- IRETD loads all of ESP even when SS is a 16-bit stack (V86, 16-bit
			-- PM): the upper half must not keep the monitor's old value, or
			-- 32-bit addressing off ESP in the returned-to code leaves the limit.
			C_wr32(cpu, 4, outerSp :: number)
		else
			C_setSP(cpu, outerSp :: number)
		end
	end
	if extra ~= 0 then
		const mask = if C_stack32(cpu) then 0xFFFFFFFF else 0xFFFF
		C_setSP(cpu, band(C_getSP(cpu) + extra, mask))
	end
end

H[0xCA] = function(cpu: any) -- RETF imm16
	retf(cpu, C_fetch16(cpu))
end
H[0xCB] = function(cpu: any)
	retf(cpu, 0)
end

H[0xCC] = function(cpu: any)
	cpu:interrupt(3, nil, true)
end
H[0xCD] = function(cpu: any)
	const vector = C_fetch8(cpu)
	if v86Sensitive(cpu) then
		return
	end
	cpu:interrupt(vector, nil, true)
end
H[0xCE] = function(cpu: any)
	if C_getF(cpu, OFLG) then
		cpu:interrupt(4, nil, true)
	end
end
H[0xCF] = function(cpu: any) -- IRET / IRETD
	if v86Sensitive(cpu) then
		return
	end
	if C_isProtected(cpu) and not C_isV86(cpu) and band(cpu.flags, NT) ~= 0 then
		-- Nested-task return: no frame is popped; the switch follows the
		-- back-link stored at offset 0 of the current task's TSS.
		const backLink = C_read16(cpu, cpu.trBase, true)
		cpu:taskSwitch(backLink, "iret")
		return
	end
	const width = if cpu.operand32 then 4 else 2
	const ip = if width == 4 then C_pop32(cpu) else C_pop16(cpu)
	const csSel = band(if width == 4 then C_pop32(cpu) else C_pop16(cpu), 0xFFFF)
	local newFlags = if width == 4 then C_pop32(cpu) else C_pop16(cpu)
	if cpu.traceEnabled then
		const ssBase = C_baseOf(cpu, "ss")
		const sp = C_getSP(cpu)
		cpu.lastIret = {
			ip = ip,
			cs = csSel,
			flags = newFlags,
			ss = cpu.ss,
			sp = sp,
			s0 = cpu.mem:read16(ssBase + band(sp, 0xFFFF)),
			s1 = cpu.mem:read16(ssBase + band(sp + 2, 0xFFFF)),
			s2 = cpu.mem:read16(ssBase + band(sp + 4, 0xFFFF)),
			s3 = cpu.mem:read16(ssBase + band(sp + 6, 0xFFFF)),
		}
	end
	if width == 2 then
		-- A 16-bit IRET only replaces the low half of EFLAGS.
		newFlags = bor(band(cpu.flags, 0xFFFF0000), band(newFlags, 0xFFFF))
	end
	const wasEnabled = C_getF(cpu, IFF)
	-- An IRET inside V86 stays in V86 whatever its image says (VM is kept).
	const targetV86 = band(newFlags, VM) ~= 0 or C_isV86(cpu)
	local outerSp, outerSs
	local outerSegs: { number }? = nil
	if targetV86 and C_cpl(cpu) == 0 then
		-- A V86 frame stores ESP, SS, ES, DS, FS and GS as 32-bit slots even
		-- when the monitor's IRET is 32-bit. CS/SS are 16-bit selectors in the
		-- low half of their slot.
		if width == 4 then
			outerSp = C_pop32(cpu)
			outerSs = band(C_pop32(cpu), 0xFFFF)
			outerSegs = { C_pop32(cpu), C_pop32(cpu), C_pop32(cpu), C_pop32(cpu) } -- ES DS FS GS
		else
			outerSp = C_pop16(cpu)
			outerSs = band(C_pop16(cpu), 0xFFFF)
			outerSegs = { C_pop16(cpu), C_pop16(cpu), C_pop16(cpu), C_pop16(cpu) }
		end
	elseif C_isProtected(cpu) and not C_isV86(cpu) and band(csSel, 3) > C_cpl(cpu) then
		outerSp = C_popValue(cpu, width)
		outerSs = band(if width == 4 then C_pop32(cpu) else C_pop16(cpu), 0xFFFF)
	end
	-- privilegedFlags judges by the current CPL, so filter before CS changes.
	const committedFlags = bor(band(privilegedFlags(cpu, newFlags), cpu.flagMask), cpu.fixedFlags)
	cpu.ip = ip
	if targetV86 then
		-- A V86 CS load is a plain paragraph load that needs VM already set.
		cpu.flags = committedFlags
		C_loadSeg(cpu, "cs", csSel)
	else
		-- Validate CS before committing EFLAGS: a #NP/#GP on CS must record
		-- the old flags and leave the handler's frame alone (as RETF does).
		if C_loadSeg(cpu, "cs", csSel) == false then
			return
		end
		cpu.flags = committedFlags
	end
	if outerSegs then
		C_loadSeg(cpu, "es", outerSegs[1])
		C_loadSeg(cpu, "ds", outerSegs[2])
		C_loadSeg(cpu, "fs", outerSegs[3])
		C_loadSeg(cpu, "gs", outerSegs[4])
	end
	if outerSs then
		C_loadSeg(cpu, "ss", outerSs)
		if width == 4 then
			C_wr32(cpu, 4, outerSp :: number) -- IRETD loads all of ESP (see RETF)
		else
			C_setSP(cpu, outerSp :: number)
		end
	end
	if not wasEnabled and C_getF(cpu, IFF) then
		cpu.irqDelay = 1 -- interrupt shadow after IRET
	end
end

-- group 2: shifts/rotates
local function group2(cpu: any, w: boolean, useCL: boolean)
	local e = C_modrm(cpu)
	const width = if not w then 8 elseif cpu.operand32 then 32 else 16
	const v = if w then C_readRM(cpu, e) else C_readRM8(cpu, e)
	const cnt = useCL and C_rb(cpu, 1) or 1
	const res = doShift(cpu, e.reg, v, cnt, width)
	if cnt > 0 then
		if w then
			C_writeRM(cpu, e, res)
		else
			C_writeRM8(cpu, e, res)
		end
	end
end
H[0xD0] = function(cpu: any)
	group2(cpu, false, false)
end
H[0xD1] = function(cpu: any)
	group2(cpu, true, false)
end
H[0xD2] = function(cpu: any)
	group2(cpu, false, true)
end
H[0xD3] = function(cpu: any)
	group2(cpu, true, true)
end

-- group 2 with an 8-bit immediate count (80186+): SHL/SHR/SAR/ROL/ROR/RCL/RCR
-- r/m,imm8. Windows 3.0 real-mode code uses these even though an 8086 decodes
-- C0/C1 as the undocumented RET/RET imm16 aliases.
local function group2Imm(cpu: any, w: boolean)
	local e = C_modrm(cpu)
	const width = if not w then 8 elseif cpu.operand32 then 32 else 16
	const v = if w then C_readRM(cpu, e) else C_readRM8(cpu, e)
	const cnt = C_fetch8(cpu)
	const res = doShift(cpu, e.reg, v, cnt, width)
	if cnt > 0 then
		if w then
			C_writeRM(cpu, e, res)
		else
			C_writeRM8(cpu, e, res)
		end
	end
end
H[0xC0] = function(cpu: any)
	group2Imm(cpu, false)
end
H[0xC1] = function(cpu: any)
	group2Imm(cpu, true)
end

H[0xD4] = function(cpu: any) -- AAM imm
	local base = C_fetch8(cpu)
	if base == 0 then
		cpu:fault(0)
		return
	end
	local al = C_rb(cpu, 0)
	C_wb(cpu, 4, math.floor(al / base))
	C_wb(cpu, 0, al % base)
	C_setSZP(cpu, C_rb(cpu, 0), false)
end
H[0xD5] = function(cpu: any) -- AAD imm
	local base = C_fetch8(cpu)
	local al = band(C_rb(cpu, 0) + C_rb(cpu, 4) * base, 0xFF)
	C_wb(cpu, 0, al)
	C_wb(cpu, 4, 0)
	C_setSZP(cpu, al, false)
end
H[0xD6] = function(cpu: any)
	C_wb(cpu, 0, C_getF(cpu, CF) and 0xFF or 0)
end -- SALC
H[0xD7] = function(cpu: any) -- XLAT
	-- The address size picks BX or EBX (32-bit code uses EBX + AL).
	const off = if cpu.address32
		then band(C_rr32(cpu, 3) + C_rb(cpu, 0), 0xFFFFFFFF)
		else band(cpu.r[4] + C_rb(cpu, 0), 0xFFFF)
	C_wb(cpu, 0, C_read8(cpu, C_linear(cpu, cpu.osegReg or "ds", off, 1)))
end

for i = 0, 7 do
	H[0xD8 + i] = function(cpu: any)
		const e = C_modrm(cpu)
		if not cpu.fpu then
			return
		end
		if band(cpu.cr0, bor(CR0_EM, CR0_TS)) ~= 0 then
			cpu:fault(7) -- #NM
			return
		end
		cpu.fpu:execute(cpu, 0xD8 + i, e)
	end
end

local function loopCommon(cpu: any, mode: number)
	local d = C_fetch8(cpu)
	if d >= 0x80 then
		d -= 0x100
	end
	const mask = if cpu.address32 then 0xFFFFFFFF else 0xFFFF
	const old = if cpu.address32 then C_rr32(cpu, 1) else C_rr(cpu, 1)
	const cx = band(old - 1, mask)
	if cpu.address32 then
		C_wr32(cpu, 1, cx)
	else
		C_wr(cpu, 1, cx)
	end
	local take
	if mode == 0 then
		take = cx ~= 0 and not C_getF(cpu, ZF)
	elseif mode == 1 then
		take = cx ~= 0 and C_getF(cpu, ZF)
	else
		take = cx ~= 0
	end
	if take then
		cpu.ip = band(cpu.ip + d, C_ipMask(cpu))
	end
end
H[0xE0] = function(cpu: any)
	loopCommon(cpu, 0)
end
H[0xE1] = function(cpu: any)
	loopCommon(cpu, 1)
end
H[0xE2] = function(cpu: any)
	loopCommon(cpu, 2)
end
H[0xE3] = function(cpu: any)
	local d = C_fetch8(cpu)
	if d >= 0x80 then
		d -= 0x100
	end
	const cx = if cpu.address32 then C_rr32(cpu, 1) else C_rr(cpu, 1)
	if cx == 0 then
		cpu.ip = band(cpu.ip + d, C_ipMask(cpu))
	end
end

-- I/O privilege for protected mode and V86. Real mode is unrestricted. In
-- protected mode, CPL <= IOPL is sufficient; otherwise the 32-bit TSS I/O
-- permission bitmap decides, with a missing/oversized bitmap denying access.
local function ioAllowed(cpu: any, port: number, width: number): boolean
	if not C_isProtected(cpu) then
		return true
	end
	const iopl = band(rshift(cpu.flags, 12), 3)
	if C_isV86(cpu) then
		-- V86 ignores IOPL for IN/OUT: the permission bitmap is always consulted,
		-- which is how the Win9x VMM traps and virtualizes device ports.
	elseif C_cpl(cpu) <= iopl then
		return true
	end
	if not cpu.tr32 or cpu.trLimit < 0x67 then
		return false
	end
	const mapBase = C_read16(cpu, cpu.trBase + 0x66, true)
	if mapBase >= cpu.trLimit then
		return false
	end
	for index = 0, width - 1 do
		const currentPort = band(port + index, 0xFFFF)
		const byteOffset = mapBase + rshift(currentPort, 3)
		if byteOffset > cpu.trLimit then
			return false
		end
		const mapByte = C_read8(cpu, cpu.trBase + byteOffset, true)
		if band(mapByte, lshift(1, band(currentPort, 7))) ~= 0 then
			return false
		end
	end
	return true
end

Cpu.ioAllowed = ioAllowed

local function ioIn(cpu: any, port: number, width: number): number
	if not ioAllowed(cpu, port, width) then
		-- #GP(0) before any transfer; unwind so the instruction (and a REP
		-- loop) does not run on in the handler's context.
		cpu:fault(13, 0)
		cpu.aborting = true
		error(ABORT_INSTRUCTION, 0)
	end
	if width == 4 then
		const read32 = cpu.io.in32 :: ((p: number) -> number)?
		if read32 then
			return read32(port)
		end
		return bor(
			cpu.io.in8(port),
			lshift(cpu.io.in8(band(port + 1, 0xFFFF)), 8),
			lshift(cpu.io.in8(band(port + 2, 0xFFFF)), 16),
			lshift(cpu.io.in8(band(port + 3, 0xFFFF)), 24)
		)
	elseif width == 2 then
		const read16 = cpu.io.in16 :: ((p: number) -> number)?
		if read16 then
			return read16(port)
		end
		return bor(cpu.io.in8(port), lshift(cpu.io.in8(band(port + 1, 0xFFFF)), 8))
	end
	return cpu.io.in8(port)
end

local function ioOut(cpu: any, port: number, width: number, value: number)
	if not ioAllowed(cpu, port, width) then
		cpu:fault(13, 0)
		cpu.aborting = true
		error(ABORT_INSTRUCTION, 0)
	end
	if width == 4 then
		const write32 = cpu.io.out32 :: ((p: number, v: number) -> ())?
		if write32 then
			write32(port, value)
			return
		end
		cpu.io.out8(port, band(value, 0xFF))
		cpu.io.out8(band(port + 1, 0xFFFF), band(rshift(value, 8), 0xFF))
		cpu.io.out8(band(port + 2, 0xFFFF), band(rshift(value, 16), 0xFF))
		cpu.io.out8(band(port + 3, 0xFFFF), band(rshift(value, 24), 0xFF))
	elseif width == 2 then
		const write16 = cpu.io.out16 :: ((p: number, v: number) -> ())?
		if write16 then
			write16(port, value)
			return
		end
		cpu.io.out8(port, band(value, 0xFF))
		cpu.io.out8(band(port + 1, 0xFFFF), band(rshift(value, 8), 0xFF))
	else
		cpu.io.out8(port, band(value, 0xFF))
	end
end

H[0xE4] = function(cpu: any)
	local p = C_fetch8(cpu)
	C_wb(cpu, 0, ioIn(cpu, p, 1))
end
H[0xE5] = function(cpu: any)
	local p = C_fetch8(cpu)
	const width = if cpu.operand32 then 4 else 2
	if width == 4 then
		C_wr32(cpu, 0, ioIn(cpu, p, 4))
	else
		C_wr(cpu, 0, ioIn(cpu, p, 2))
	end
end
H[0xE6] = function(cpu: any)
	local p = C_fetch8(cpu)
	ioOut(cpu, p, 1, C_rb(cpu, 0))
end
H[0xE7] = function(cpu: any)
	local p = C_fetch8(cpu)
	if cpu.operand32 then
		ioOut(cpu, p, 4, C_rr32(cpu, 0))
	else
		ioOut(cpu, p, 2, C_rr(cpu, 0))
	end
end

H[0xE8] = function(cpu: any) -- CALL rel16/32
	if cpu.operand32 then
		const d = sign32(C_fetch32(cpu))
		const target = band(cpu.ip + d, C_ipMask(cpu))
		checkNearTarget(cpu, target)
		C_push32(cpu, cpu.ip)
		cpu.ip = target
	else
		const d = C_fetch16(cpu)
		const target = band(cpu.ip + sign16(d), C_ipMask(cpu))
		checkNearTarget(cpu, target)
		C_push16(cpu, cpu.ip)
		cpu.ip = target
	end
end
H[0xE9] = function(cpu: any) -- JMP rel16/32
	local target
	if cpu.operand32 then
		const d = sign32(C_fetch32(cpu))
		target = band(cpu.ip + d, C_ipMask(cpu))
	else
		const d = C_fetch16(cpu)
		target = band(cpu.ip + sign16(d), C_ipMask(cpu))
	end
	checkNearTarget(cpu, target)
	cpu.ip = target
end
H[0xEA] = function(cpu: any)
	const ip = if cpu.operand32 then C_fetch32(cpu) else C_fetch16(cpu)
	const cs = C_fetch16(cpu)
	cpu:farCall(cs, ip, false)
end
H[0xEB] = function(cpu: any)
	local d = C_fetch8(cpu)
	if d >= 0x80 then
		d -= 0x100
	end
	const target = band(cpu.ip + d, C_ipMask(cpu))
	checkNearTarget(cpu, target)
	cpu.ip = target
end

H[0xEC] = function(cpu: any)
	C_wb(cpu, 0, ioIn(cpu, cpu.r[3], 1))
end
H[0xED] = function(cpu: any)
	const p = cpu.r[3]
	if cpu.operand32 then
		C_wr32(cpu, 0, ioIn(cpu, p, 4))
	else
		C_wr(cpu, 0, ioIn(cpu, p, 2))
	end
end
H[0xEE] = function(cpu: any)
	ioOut(cpu, cpu.r[3], 1, C_rb(cpu, 0))
end
H[0xEF] = function(cpu: any)
	const p = cpu.r[3]
	if cpu.operand32 then
		ioOut(cpu, p, 4, C_rr32(cpu, 0))
	else
		ioOut(cpu, p, 2, C_rr(cpu, 0))
	end
end

H[0xF1] = function() end -- undefined on 8086, treat as NOP
H[0xF4] = function(cpu: any)
	if privilegeDenied(cpu) then
		return
	end
	cpu.halted = true
end
H[0xF5] = function(cpu: any)
	cpu.flags = bxor(cpu.flags, CF)
end

-- Exact 32x32 -> 64 multiply for the 486 MUL/IMUL path (the host is
-- double-precision, so splitting into 16-bit limbs keeps every partial exact).
local function mul32(a: number, b: number): (number, number)
	const a0 = band(a, 0xFFFF)
	const a1 = rshift(a, 16)
	const b0 = band(b, 0xFFFF)
	const b1 = rshift(b, 16)
	const p0 = a0 * b0
	const p1 = a0 * b1
	const p2 = a1 * b0
	const p3 = a1 * b1
	const mid = math.floor(p0 / 0x10000) + band(p1, 0xFFFF) + band(p2, 0xFFFF)
	const lo = band(band(p0, 0xFFFF) + band(mid, 0xFFFF) * 0x10000, 0xFFFFFFFF)
	const hi = band(
		p3 + math.floor(p1 / 0x10000) + math.floor(p2 / 0x10000) + math.floor(mid / 0x10000),
		0xFFFFFFFF
	)
	return lo, hi
end

local function negate64(lo: number, hi: number): (number, number)
	const newLo = band(0 - lo, 0xFFFFFFFF)
	const newHi = band(bnot(hi) + (if newLo == 0 then 1 else 0), 0xFFFFFFFF)
	return newLo, newHi
end

-- Signed 32x32 multiply for the two- and three-operand IMUL forms: the low
-- dword and whether the full product overflowed it. A plain double product
-- loses its low bits above 2^53 (FNV-style hash constants).
local function imul32(a: number, b: number): (number, boolean)
	local lo, hi = mul32(math.abs(a), math.abs(b))
	if (a < 0) ~= (b < 0) then
		lo, hi = negate64(lo, hi)
	end
	const signExt = if band(lo, 0x80000000) ~= 0 then 0xFFFFFFFF else 0
	return lo, hi ~= signExt
end

-- Restoring division of a 64-bit unsigned value by a 32-bit divisor. Returns
-- (quotient, remainder); callers check the overflow conditions first.
local function div64by32(hi: number, lo: number, divisor: number): (number, number)
	local remainder = 0
	local quotient = 0
	for bit = 63, 0, -1 do
		const sourceBit = if bit >= 32
			then band(rshift(hi, bit - 32), 1)
			else band(rshift(lo, bit), 1)
		remainder = remainder * 2 + sourceBit
		if remainder >= divisor then
			remainder -= divisor
			quotient = quotient * 2 + 1
		else
			quotient = quotient * 2
		end
	end
	return quotient, remainder
end

-- An 8-bit DIV or IDIV leaves OF, SF, ZF, AF and PF set and CF clear. Intel
-- calls them undefined, but only a Cyrix keeps them: programs that divide 5 by 2
-- to tell the two apart (Windows' KERNEL32 and NetMeeting have the code) rely on it.
const DIV8_FLAGS = 0x8D4

local function group3(cpu: any, w: boolean)
	const e = C_modrm(cpu)
	const op = e.reg
	const width = if not w then 8 elseif cpu.operand32 then 32 else 16
	const readOperand = function(): number
		if width == 32 then
			return C_readRM32(cpu, e)
		elseif width == 16 then
			return C_readRM16(cpu, e)
		end
		return C_readRM8(cpu, e)
	end
	const writeOperand = function(value: number)
		if width == 32 then
			C_writeRM32(cpu, e, value)
		elseif width == 16 then
			C_writeRM16(cpu, e, value)
		else
			C_writeRM8(cpu, e, value)
		end
	end
	if op == 0 or op == 1 then
		const a = readOperand()
		const b = if width == 32
			then C_fetch32(cpu)
			elseif width == 16 then C_fetch16(cpu)
			else C_fetch8(cpu)
		doALU(cpu, 4, a, b, width)
	elseif op == 2 then
		writeOperand(
			band(
				bnot(readOperand()),
				if width == 32 then 0xFFFFFFFF elseif width == 16 then 0xFFFF else 0xFF
			)
		)
	elseif op == 3 then
		writeOperand(doALU(cpu, 5, 0, readOperand(), width))
	elseif op == 4 then
		if width == 32 then
			const lo, hi = mul32(C_rr32(cpu, 0), C_readRM32(cpu, e))
			C_wr32(cpu, 0, lo)
			C_wr32(cpu, 2, hi)
			C_setbits(cpu, bor(CF, OFLG), hi ~= 0)
		elseif width == 16 then
			const prod = C_rr(cpu, 0) * C_readRM16(cpu, e)
			C_wr(cpu, 0, band(prod, 0xFFFF))
			C_wr(cpu, 2, band(rshift(prod, 16), 0xFFFF))
			C_setbits(cpu, bor(CF, OFLG), prod > 0xFFFF)
		else
			const prod = C_rb(cpu, 0) * C_readRM8(cpu, e)
			C_wr(cpu, 0, band(prod, 0xFFFF))
			C_setbits(cpu, bor(CF, OFLG), prod > 0xFF)
		end
	elseif op == 5 then
		if width == 32 then
			const a = sign32(C_rr32(cpu, 0))
			const b = sign32(C_readRM32(cpu, e))
			const negative = (a < 0) ~= (b < 0)
			local lo, hi = mul32(math.abs(a), math.abs(b))
			if negative then
				lo, hi = negate64(lo, hi)
			end
			C_wr32(cpu, 0, lo)
			C_wr32(cpu, 2, hi)
			const signExt = if band(lo, 0x80000000) ~= 0 then 0xFFFFFFFF else 0
			C_setbits(cpu, bor(CF, OFLG), hi ~= signExt)
		elseif width == 16 then
			const prod = sign16(C_rr(cpu, 0)) * sign16(C_readRM16(cpu, e))
			C_wr(cpu, 0, band(prod, 0xFFFF))
			-- The high word of a signed product rounds down (an arithmetic
			-- shift), not toward zero: -1 * 1 leaves DX = FFFFh.
			C_wr(cpu, 2, band(rshift(band(prod, 0xFFFFFFFF), 16), 0xFFFF))
			C_setbits(cpu, bor(CF, OFLG), prod < -0x8000 or prod > 0x7FFF)
		else
			const prod = sign8(C_rb(cpu, 0)) * sign8(C_readRM8(cpu, e))
			C_wr(cpu, 0, band(prod, 0xFFFF))
			C_setbits(cpu, bor(CF, OFLG), prod < -0x80 or prod > 0x7F)
		end
	elseif op == 6 then
		if width == 32 then
			const dv = C_readRM32(cpu, e)
			const hi = C_rr32(cpu, 2)
			const lo = C_rr32(cpu, 0)
			if dv == 0 or hi >= dv then
				cpu:fault(0)
				return
			end
			const q, rem = div64by32(hi, lo, dv)
			C_wr32(cpu, 0, q)
			C_wr32(cpu, 2, rem)
		elseif width == 16 then
			const dv = C_readRM16(cpu, e)
			const n = bor(lshift(C_rr(cpu, 2), 16), C_rr(cpu, 0))
			if dv == 0 or n >= lshift(dv, 16) then
				cpu:fault(0)
				return
			end
			C_wr(cpu, 0, math.floor(n / dv))
			C_wr(cpu, 2, n % dv)
		else
			const dv = C_readRM8(cpu, e)
			const n = C_rr(cpu, 0)
			if dv == 0 or n >= lshift(dv, 8) then
				cpu:fault(0)
				return
			end
			C_wb(cpu, 0, math.floor(n / dv))
			C_wb(cpu, 4, n % dv)
			cpu.flags = bor(band(cpu.flags, 0xFFFFFFFE), DIV8_FLAGS)
		end
	else
		if width == 32 then
			const dvSigned = sign32(C_readRM32(cpu, e))
			if dvSigned == 0 then
				cpu:fault(0)
				return
			end
			const nHi = C_rr32(cpu, 2)
			const nLo = C_rr32(cpu, 0)
			const negativeN = band(nHi, 0x80000000) ~= 0
			const negativeD = dvSigned < 0
			local magLo, magHi = nLo, nHi
			if negativeN then
				magLo, magHi = negate64(nLo, nHi)
			end
			const magDiv = math.abs(dvSigned)
			if magHi >= magDiv then
				cpu:fault(0)
				return
			end
			local q, rem = div64by32(magHi, magLo, magDiv)
			const negativeQ = negativeN ~= negativeD
			if negativeQ then
				if q > 0x80000000 then
					cpu:fault(0)
					return
				end
				q = band(0 - q, 0xFFFFFFFF)
			elseif q > 0x7FFFFFFF then
				cpu:fault(0)
				return
			end
			-- The remainder takes the dividend's sign (-7 / -2 = 3 rem -1).
			if negativeN and rem ~= 0 then
				rem = band(0 - rem, 0xFFFFFFFF)
			end
			C_wr32(cpu, 0, q)
			C_wr32(cpu, 2, rem)
		elseif width == 16 then
			const dv = sign16(C_readRM16(cpu, e))
			if dv == 0 then
				cpu:fault(0)
				return
			end
			const n = sign32(bor(lshift(C_rr(cpu, 2), 16), C_rr(cpu, 0)))
			const q = truncDiv(n, dv)
			const r = n - q * dv
			if q < -0x8000 or q > 0x7FFF then
				cpu:fault(0)
				return
			end
			C_wr(cpu, 0, band(q, 0xFFFF))
			C_wr(cpu, 2, band(r, 0xFFFF))
		else
			const dv = sign8(C_readRM8(cpu, e))
			if dv == 0 then
				cpu:fault(0)
				return
			end
			const n = sign16(C_rr(cpu, 0))
			const q = truncDiv(n, dv)
			const r = n - q * dv
			if q < -0x80 or q > 0x7F then
				cpu:fault(0)
				return
			end
			C_wb(cpu, 0, band(q, 0xFF))
			C_wb(cpu, 4, band(r, 0xFF))
			cpu.flags = bor(band(cpu.flags, 0xFFFFFFFE), DIV8_FLAGS)
		end
	end
end
H[0xF6] = function(cpu: any)
	group3(cpu, false)
end
H[0xF7] = function(cpu: any)
	group3(cpu, true)
end

H[0xF8] = function(cpu: any)
	C_setbits(cpu, CF, false)
end
H[0xF9] = function(cpu: any)
	C_setbits(cpu, CF, true)
end
H[0xFA] = function(cpu: any)
	if ifChangeDenied(cpu) then
		return
	end
	C_setbits(cpu, IFF, false)
end
H[0xFB] = function(cpu: any)
	if ifChangeDenied(cpu) then
		return
	end
	C_setbits(cpu, IFF, true)
	cpu.irqDelay = 1 -- 8086 interrupt shadow after STI
end
H[0xFC] = function(cpu: any)
	C_setbits(cpu, DFF, false)
end
H[0xFD] = function(cpu: any)
	C_setbits(cpu, DFF, true)
end

H[0xFE] = function(cpu: any)
	local e = C_modrm(cpu)
	local cf = C_getF(cpu, CF)
	local res
	if e.reg == 0 then
		res = doALU(cpu, 0, C_readRM8(cpu, e), 1, false)
	elseif e.reg == 1 then
		res = doALU(cpu, 5, C_readRM8(cpu, e), 1, false)
	else
		-- FE /2-7 are undefined: #UD in protected mode/V86 (see invalidOpcode).
		invalidOpcode(cpu, ("bad FE /%d at %04X:%04X"):format(e.reg, cpu.cs, cpu.ip - 2))
		return
	end
	C_writeRM8(cpu, e, res)
	C_setbits(cpu, CF, cf)
end
H[0xFF] = function(cpu: any)
	local e = C_modrm(cpu)
	const reg = e.reg
	const width = if cpu.operand32 then 4 else 2
	if e.mod == 3 and (reg == 3 or reg == 5) then
		invalidOpcode(cpu, "far transfer through a register")
	end
	if reg == 0 or reg == 1 then
		const cf = C_getF(cpu, CF)
		const res =
			doALU(cpu, reg == 0 and 0 or 5, C_readRM(cpu, e), 1, if width == 4 then 32 else 16)
		C_writeRM(cpu, e, res)
		C_setbits(cpu, CF, cf)
	elseif reg == 2 then
		const target = C_readRM(cpu, e)
		checkNearTarget(cpu, target)
		if width == 4 then
			C_push32(cpu, cpu.ip)
		else
			C_push16(cpu, cpu.ip)
		end
		cpu.ip = target
	elseif reg == 3 then
		const addr = C_linear(cpu, e.seg :: string, e.off :: number, width + 2)
		const ip = if width == 4 then C_read32(cpu, addr) else C_read16(cpu, addr)
		const cs = C_read16(cpu, addr + width)
		cpu:farCall(cs, ip, true)
	elseif reg == 4 then
		const target = C_readRM(cpu, e)
		checkNearTarget(cpu, target)
		cpu.ip = target
	elseif reg == 5 then
		const addr = C_linear(cpu, e.seg :: string, e.off :: number, width + 2)
		const ip = if width == 4 then C_read32(cpu, addr) else C_read16(cpu, addr)
		const cs = C_read16(cpu, addr + width)
		cpu:farCall(cs, ip, false)
	elseif reg == 6 then
		if width == 4 then
			C_push32(cpu, C_readRM32(cpu, e))
		else
			C_push16(cpu, C_readRM16(cpu, e))
		end
	else
		invalidOpcode(cpu, ("bad FF /7 at %04X:%04X"):format(cpu.cs, cpu.ip - 2))
	end
end

-- 8086 aliasing: C8/C9 -> RETF imm16/RETF. C0/C1 are *not* 8086 aliases
-- here: 80186+ defines them as shift/rotate r/m,imm8, and Windows 3.0's
-- real-mode drivers emit them (VGA.DRV does `SHR DX,3` = C1 EA 03). Treating
-- C1 as RET pops a saved register as the return address and derails the
-- guest, so implement the 80186 group-2 immediate forms instead.
-- On 286+ C8/C9 are ENTER/LEAVE, so pick at runtime to keep 3.0a identical.
local function enter(cpu: any)
	const size = if cpu.operand32 then C_fetch16(cpu) else C_fetch16(cpu)
	const nesting = band(C_fetch8(cpu), 0x1F)
	const width = if cpu.operand32 then 4 else 2
	const mask = if C_stack32(cpu) then 0xFFFFFFFF else 0xFFFF
	C_pushValue(cpu, C_rrw(cpu, 5), width) -- BP
	const frame = C_getSP(cpu)
	if nesting > 0 then
		local bp = C_rrw(cpu, 5)
		for _ = 1, nesting - 1 do
			bp = band(bp - width, mask)
			const value = if width == 4
				then C_read32(cpu, C_linear(cpu, "ss", bp, 4))
				else C_read16(cpu, C_linear(cpu, "ss", bp, 2))
			C_pushValue(cpu, value, width)
		end
		C_pushValue(cpu, frame, width)
	end
	C_wrw(cpu, 5, frame)
	C_setSP(cpu, band(C_getSP(cpu) - size, mask))
end
local function leave(cpu: any)
	const width = if cpu.operand32 then 4 else 2
	-- The stack size, not the operand size, picks ESP<-EBP or SP<-BP.
	C_setSP(cpu, if C_stack32(cpu) then C_rr32(cpu, 5) else C_rr(cpu, 5))
	C_wrw(cpu, 5, C_popValue(cpu, width))
end
local function jccShort(cpu: any, index: number)
	local d = C_fetch8(cpu)
	if d >= 0x80 then
		d -= 0x100
	end
	if COND[index + 1](cpu.flags) then
		cpu.ip = band(cpu.ip + d, C_ipMask(cpu))
	end
end
H[0xC8] = function(cpu: any)
	if cpu.level >= CPU_286 then
		enter(cpu)
	else
		local n = C_fetch16(cpu)
		cpu.ip = C_pop16(cpu)
		cpu.cs = C_pop16(cpu)
		cpu.r[5] = band(cpu.r[5] + n, 0xFFFF)
	end
end
H[0xC9] = function(cpu: any)
	if cpu.level >= CPU_286 then
		leave(cpu)
	else
		cpu.ip = C_pop16(cpu)
		cpu.cs = C_pop16(cpu)
	end
end

-- 80186+ instructions that collide with the 8086 Jcc aliases at 60-6F.
local function pusha(cpu: any)
	const width = if cpu.operand32 then 4 else 2
	const sp = C_rrw(cpu, 4)
	for _, i in ipairs({ 0, 1, 2, 3 }) do
		C_pushValue(cpu, C_rrw(cpu, i), width)
	end
	C_pushValue(cpu, sp, width)
	for _, i in ipairs({ 5, 6, 7 }) do
		C_pushValue(cpu, C_rrw(cpu, i), width)
	end
end
local function popa(cpu: any)
	const width = if cpu.operand32 then 4 else 2
	for _, i in ipairs({ 7, 6, 5 }) do
		C_wrw(cpu, i, C_popValue(cpu, width))
	end
	C_popValue(cpu, width) -- discard saved SP
	for _, i in ipairs({ 3, 2, 1, 0 }) do
		C_wrw(cpu, i, C_popValue(cpu, width))
	end
end
local function bound(cpu: any)
	const e = C_modrm(cpu)
	if e.mod == 3 then
		invalidOpcode(cpu, "BOUND with register operand")
	end
	local index, lower, upper
	if cpu.operand32 then
		const addr = C_linear(cpu, e.seg :: string, e.off :: number, 8)
		index = sign32(C_rr32(cpu, e.reg))
		lower = sign32(C_read32(cpu, addr))
		upper = sign32(C_read32(cpu, addr + 4))
	else
		const addr = C_linear(cpu, e.seg :: string, e.off :: number, 4)
		index = sign16(C_rr(cpu, e.reg))
		lower = sign16(C_read16(cpu, addr))
		upper = sign16(C_read16(cpu, addr + 2))
	end
	if index < lower or index > upper then
		cpu:fault(5)
	end
end
local function imulImm(cpu: any, wide: boolean)
	const e = C_modrm(cpu)
	if cpu.operand32 then
		const src = sign32(C_readRM32(cpu, e))
		const imm = if wide then sign32(C_fetch32(cpu)) else sign8(C_fetch8(cpu))
		const lo, overflow = imul32(src, imm)
		C_wr32(cpu, e.reg, lo)
		C_setbits(cpu, bor(CF, OFLG), overflow)
		return
	end
	const src = C_readRM16(cpu, e)
	const imm = if wide then sign16(C_fetch16(cpu)) else sign8(C_fetch8(cpu))
	const product = sign16(src) * imm
	C_wr(cpu, e.reg, band(product, 0xFFFF))
	C_setbits(cpu, bor(CF, OFLG), product < -0x8000 or product > 0x7FFF)
end

H[0x60] = function(cpu: any)
	if cpu.level >= CPU_286 then
		pusha(cpu)
	else
		jccShort(cpu, 0)
	end
end
H[0x61] = function(cpu: any)
	if cpu.level >= CPU_286 then
		popa(cpu)
	else
		jccShort(cpu, 1)
	end
end
H[0x62] = function(cpu: any)
	if cpu.level >= CPU_286 then
		bound(cpu)
	else
		jccShort(cpu, 2)
	end
end
-- ARPL r/m16, r16: adjust the RPL of a selector. Protected mode only; real mode
-- and V86 raise #UD, which the Win9x VMM uses as a trap marker in ROM.
H[0x63] = function(cpu: any)
	if cpu.level < CPU_286 then
		jccShort(cpu, 3)
		return
	end
	if not C_isProtected(cpu) or C_isV86(cpu) then
		cpu:fault(6, nil)
		return
	end
	const e = C_modrm(cpu)
	const dest = C_readRM16(cpu, e)
	const src = C_rr(cpu, e.reg)
	if band(dest, 3) < band(src, 3) then
		C_writeRM16(cpu, e, bor(band(dest, 0xFFFC), band(src, 3)))
		C_setbits(cpu, ZF, true)
	else
		C_setbits(cpu, ZF, false)
	end
end
H[0x68] = function(cpu: any)
	if cpu.level >= CPU_286 then
		if cpu.operand32 then
			C_push32(cpu, C_fetch32(cpu))
		else
			C_push16(cpu, C_fetch16(cpu))
		end
	else
		jccShort(cpu, 8)
	end
end
H[0x69] = function(cpu: any)
	if cpu.level >= CPU_286 then
		imulImm(cpu, true)
	else
		jccShort(cpu, 9)
	end
end
H[0x6A] = function(cpu: any)
	if cpu.level >= CPU_286 then
		if cpu.operand32 then
			C_push32(cpu, band(sign8(C_fetch8(cpu)), 0xFFFFFFFF))
		else
			C_push16(cpu, band(sign8(C_fetch8(cpu)), 0xFFFF))
		end
	else
		jccShort(cpu, 10)
	end
end
H[0x6B] = function(cpu: any)
	if cpu.level >= CPU_286 then
		imulImm(cpu, false)
	else
		jccShort(cpu, 11)
	end
end

local function ioString(cpu: any, wide: boolean, input: boolean)
	const size = if wide then (if cpu.operand32 then 4 else 2) else 1
	const delta = if C_getF(cpu, DFF) then -size else size
	const addrMask = if cpu.address32 then 0xFFFFFFFF else 0xFFFF
	const port = cpu.r[3]
	local count = 1
	if cpu.rep then
		count = if cpu.address32 then C_rr32(cpu, 1) else C_rr(cpu, 1)
		if count == 0 then
			return
		end
	end
	if input and size >= 1 then
		cpu.lastIoStringDest = if cpu.address32 then C_rr32(cpu, 7) else C_rr(cpu, 7)
		cpu.lastIoStringCount = count
		cpu.lastIoStringPort = port
	end
	for _ = 1, count do
		const di = if cpu.address32 then C_rr32(cpu, 7) else C_rr(cpu, 7)
		const si = if cpu.address32 then C_rr32(cpu, 6) else C_rr(cpu, 6)
		if input then
			const dst = C_linear(cpu, "es", di, size)
			-- Translate first: a page fault after the read would lose its data.
			C_translatePage(cpu, dst, true, isUser(cpu), false)
			const last = band(dst + size - 1, 0xFFFFF000)
			if last ~= band(dst, 0xFFFFF000) then
				C_translatePage(cpu, last, true, isUser(cpu), false)
			end
			if size == 4 then
				C_write32(cpu, dst, ioIn(cpu, port, 4))
			elseif size == 2 then
				C_write16(cpu, dst, ioIn(cpu, port, 2))
			else
				C_write8(cpu, dst, ioIn(cpu, port, 1))
			end
			const next = band(di + delta, addrMask)
			if cpu.address32 then
				C_wr32(cpu, 7, next)
			else
				C_wr(cpu, 7, next)
			end
		else
			const src = C_linear(cpu, cpu.osegReg or "ds", si, size)
			if size == 4 then
				ioOut(cpu, port, 4, C_read32(cpu, src))
			elseif size == 2 then
				ioOut(cpu, port, 2, C_read16(cpu, src))
			else
				ioOut(cpu, port, 1, C_read8(cpu, src))
			end
			const next = band(si + delta, addrMask)
			if cpu.address32 then
				C_wr32(cpu, 6, next)
			else
				C_wr(cpu, 6, next)
			end
		end
		if cpu.rep then
			if cpu.address32 then
				C_wr32(cpu, 1, band(C_rr32(cpu, 1) - 1, 0xFFFFFFFF))
			else
				C_wr(cpu, 1, band(C_rr(cpu, 1) - 1, 0xFFFF))
			end
		end
	end
end
H[0x6C] = function(cpu: any)
	if cpu.level >= CPU_286 then
		ioString(cpu, false, true)
	else
		jccShort(cpu, 12)
	end
end
H[0x6D] = function(cpu: any)
	if cpu.level >= CPU_286 then
		ioString(cpu, true, true)
	else
		jccShort(cpu, 13)
	end
end
H[0x6E] = function(cpu: any)
	if cpu.level >= CPU_286 then
		ioString(cpu, false, false)
	else
		jccShort(cpu, 14)
	end
end
H[0x6F] = function(cpu: any)
	if cpu.level >= CPU_286 then
		ioString(cpu, true, false)
	else
		jccShort(cpu, 15)
	end
end

-- ---------------------------------------------------------------------------
-- 286/386 protected-mode system instructions (0F xx). Selected only when
-- cpuLevel >= 286; the default 8086 path keeps treating 0F as POP CS.
-- ---------------------------------------------------------------------------
local function loadTable(cpu: any, e: ModRM, which: string)
	if e.mod == 3 then
		invalidOpcode(cpu, "LGDT/LIDT with register operand")
	end
	const addr = C_linear(cpu, e.seg :: string, e.off :: number, 6)
	const limit = C_read16(cpu, addr)
	local base
	if cpu.operand32 then
		base = bor(C_read16(cpu, addr + 2), lshift(C_read16(cpu, addr + 4), 16))
	else
		base = bor(C_read16(cpu, addr + 2), lshift(C_read8(cpu, addr + 4), 16))
	end
	if which == "gdt" then
		cpu.gdtr = { base = base, limit = limit }
	elseif base == 0 and limit == 0 and cpu.idtr.base ~= 0 then
		if cpu.level < CPU_386 then
			-- 286 standard mode uses the zero operand intentionally: IDTR=0/0
			-- makes the following INT3 triple-fault into the BIOS shutdown
			-- handler (protected -> real transition).
			cpu.idtr = { base = 0, limit = 0 }
		else
			-- DOSX's ring-0 dispatcher executes LIDT [DS:0x2A31] with an
			-- uninitialised (all-zero) operand. The intended real-callback table is
			-- the compact 8-entry IDT built at liveBase+0x470. Vector 3 must select
			-- the clear-PE switch helper at 0078:0C63 (the table's default 0053
			-- selector is the PM dispatcher). Keep the live IDT if the compact
			-- signature is absent.
			--
			-- The switch helper runs a second zero LIDT just before clearing PE;
			-- once the compact table is live, keep it (real mode ignores IDTR).
			if cpu.idtr.limit ~= 0x3F then
				const compactBase = cpu.idtr.base + 0x470
				const compactAccess = C_read8(cpu, compactBase + 3 * 8 + 5)
				const compactType = band(compactAccess, 0x1F)
				if
					compactType == 0x06
					or compactType == 0x07
					or compactType == 0x0E
					or compactType == 0x0F
				then
					const gate = compactBase + 3 * 8
					C_write16(cpu, gate, 0x0C63) -- real switch helper at 0078:0C63
					C_write16(cpu, gate + 2, 0x0078)
					C_write8(cpu, gate + 4, 0)
					C_write8(cpu, gate + 5, bor(band(compactAccess, 0x60), 0x86))
					C_write16(cpu, gate + 6, 0)
					cpu.idtr = { base = compactBase, limit = 0x3F }
				end
			end
		end
	else
		cpu.idtr = { base = base, limit = limit }
	end
end

local function storeTable(cpu: any, e: ModRM, which: string)
	if e.mod == 3 then
		invalidOpcode(cpu, "SGDT/SIDT with register operand")
	end
	const addr = C_linear(cpu, e.seg :: string, e.off :: number, 6)
	const table = if which == "gdt" then cpu.gdtr else cpu.idtr
	C_write16(cpu, addr, table.limit)
	C_write16(cpu, addr + 2, band(table.base, 0xFFFF))
	if cpu.operand32 then
		C_write16(cpu, addr + 4, band(rshift(table.base, 16), 0xFFFF))
	else
		C_write8(cpu, addr + 4, band(rshift(table.base, 16), 0xFF))
		C_write8(cpu, addr + 5, 0)
	end
end

local function larLsl(cpu: any, isLar: boolean)
	const e = C_modrm(cpu)
	const selector = C_readRM16(cpu, e)
	const desc = readDescriptor(cpu, selector)
	if not desc then
		-- LAR/LSL report success with ZF=1 and leave the destination untouched;
		-- ZF=0 means the selector/descriptor could not be read.
		C_setbits(cpu, ZF, false)
		return
	end
	local value
	if isLar then
		-- 16-bit form: access-rights byte in AH, AL=0. 32-bit form also carries
		-- the descriptor flags nibble in bits 16-19 (Intel 386 LAR mask
		-- 00FxFF00).
		value = bor(lshift(desc.access, 8), lshift(band(desc.flags, 0xF0), 16))
	else
		value = desc.limit
	end
	if cpu.operand32 then
		C_wr32(cpu, e.reg, value)
	else
		C_wr(cpu, e.reg, band(value, 0xFFFF))
	end
	C_setbits(cpu, ZF, true)
end

local function movControl(cpu: any, op: number)
	const e = C_modrm(cpu)
	if e.mod ~= 3 then
		invalidOpcode(cpu, "MOV CR/DR with memory operand")
	end
	if op == 0x20 or op == 0x21 then
		local value: number = 0
		if op == 0x20 then
			if e.reg == 0 then
				value = cpu.cr0
			elseif e.reg == 3 then
				value = cpu.cr3
			else
				value = cpu.cr[e.reg] or 0
			end
		else
			value = cpu.dr[e.reg] or 0
		end
		-- MOV from CRn/DRn always moves the full 32-bit register, with or without 0x66.
		C_wr32(cpu, e.rm, value :: number)
	else
		-- MOV to CRn/DRn reads the full 32-bit register regardless of operand size
		-- (WIN.COM writes CR0 = 805B0001h from real mode with no 0x66 prefix).
		local value = C_rr32(cpu, e.rm)
		if op == 0x22 then
			if e.reg == 0 then
				if cpu.fpu then
					value = bor(value, CR0_ET)
				end
				local oldCr0 = cpu.cr0
				cpu.cr0 = value
				cpu.cr[0] = value
				if band(oldCr0, CR0_PG) ~= band(value, CR0_PG) then
					cpu:flushTlb()
				end
			elseif e.reg == 3 then
				cpu.cr3 = value
				cpu.cr[3] = value
				cpu:flushTlb()
			else
				cpu.cr[e.reg] = value
			end
		else
			cpu.dr[e.reg] = value
		end
	end
end

local function movExtend(cpu: any, fromBits: number, signed: boolean)
	const e = C_modrm(cpu)
	const raw = if fromBits == 8 then C_readRM8(cpu, e) else C_readRM16(cpu, e)
	local value = raw
	if signed then
		value = if fromBits == 8 then sign8(raw) else sign16(raw)
	end
	if cpu.operand32 then
		C_wr32(cpu, e.reg, band(value, 0xFFFFFFFF))
	else
		C_wr(cpu, e.reg, band(value, 0xFFFF))
	end
end

local function bitScan(cpu: any, reverse: boolean)
	const e = C_modrm(cpu)
	const width = if cpu.operand32 then 32 else 16
	const mask = if width == 32 then 0xFFFFFFFF else 0xFFFF
	const value = band(if width == 32 then C_readRM32(cpu, e) else C_readRM16(cpu, e), mask)
	if value == 0 then
		C_setbits(cpu, ZF, true)
		return
	end
	C_setbits(cpu, ZF, false)
	local index = 0
	if reverse then
		for bit = width - 1, 0, -1 do
			if band(rshift(value, bit), 1) ~= 0 then
				index = bit
				break
			end
		end
	else
		for bit = 0, width - 1 do
			if band(rshift(value, bit), 1) ~= 0 then
				index = bit
				break
			end
		end
	end
	if width == 32 then
		C_wr32(cpu, e.reg, index)
	else
		C_wr(cpu, e.reg, index)
	end
end

local function bitTest(cpu: any, operation: number, immediate: boolean?)
	const e = C_modrm(cpu)
	const width = if cpu.operand32 then 32 else 16
	local op = operation
	local index
	if immediate then -- 0F BA /4../7 r/m,imm8
		op = e.reg - 4
		index = band(C_fetch8(cpu), width - 1)
	else
		const raw = if width == 32 then C_rr32(cpu, e.reg) else C_rr(cpu, e.reg)
		index = band(raw, width - 1)
		if e.mod ~= 3 then
			-- Register bit offsets reach past the operand: the signed offset
			-- selects the word/dword at off + (offset >> log2 width) * size. The
			-- Win9x VMM sets I/O-permission bits with BTS [bitmap], port.
			const signed = if raw >= 2 ^ (width - 1) then raw - 2 ^ width else raw
			const disp = (signed // width) * (width // 8)
			const mask = if cpu.address32 then 0xFFFFFFFF else 0xFFFF
			e.off = band((e.off :: number) + disp, mask)
		end
	end
	const value = if width == 32 then C_readRM32(cpu, e) else C_readRM16(cpu, e)
	const bit = band(rshift(value, index), 1)
	C_setbits(cpu, CF, bit ~= 0)
	if op == 0 then
		return
	end
	local updated
	if op == 1 then
		updated = bor(value, lshift(1, index))
	elseif op == 2 then
		updated = band(value, bnot(lshift(1, index)))
	else
		updated = bxor(value, lshift(1, index))
	end
	if width == 32 then
		C_writeRM32(cpu, e, updated)
	else
		C_writeRM16(cpu, e, band(updated, 0xFFFF))
	end
end

-- 0F B0/B1 CMPXCHG r/m, reg (486+): compare AL/AX/EAX with the r/m operand,
-- set ZF from that compare; on ZF store the source register into r/m, else
-- load r/m into the accumulator. The compare flags come from the ALU.
local function cmpXchg(cpu: any, width: number)
	const e = C_modrm(cpu)
	local acc, dest
	if width == 8 then
		acc = C_rb(cpu, 0)
		dest = C_readRM8(cpu, e)
		doALU(cpu, 7, acc, dest, 8)
	elseif cpu.operand32 then
		acc = C_rr32(cpu, 0)
		dest = C_readRM32(cpu, e)
		doALU(cpu, 7, acc, dest, 32)
	else
		acc = C_rr(cpu, 0)
		dest = C_readRM16(cpu, e)
		doALU(cpu, 7, acc, dest, 16)
	end
	if C_getF(cpu, ZF) then
		if width == 8 then
			C_writeRM8(cpu, e, C_rb(cpu, e.reg))
		elseif cpu.operand32 then
			C_writeRM32(cpu, e, C_rr32(cpu, e.reg))
		else
			C_writeRM16(cpu, e, C_rr(cpu, e.reg))
		end
	else
		if width == 8 then
			C_wb(cpu, 0, dest)
		elseif cpu.operand32 then
			C_wr32(cpu, 0, dest)
		else
			C_wr(cpu, 0, dest)
		end
	end
end

local H0F: { [number]: (cpu: any) -> () } = {}

-- 00: SLDT/STR/LLDT/LTR/VERR/VERW
H0F[0x00] = function(cpu: any)
	const e = C_modrm(cpu)
	if e.reg == 0 then
		C_writeRM16(cpu, e, cpu.ldtr)
	elseif e.reg == 1 then
		C_writeRM16(cpu, e, cpu.tr)
	elseif e.reg == 2 or e.reg == 3 then
		if privilegeDenied(cpu) then
			return
		end
		const selector = C_readRM16(cpu, e)
		if e.reg == 2 and selector == 0 then
			-- LLDT with a null selector is legal and invalidates LDTR.
			cpu.ldtr = 0
			cpu.ldtrBase = 0
			cpu.ldtrLimit = 0
			return
		end
		const desc = readDescriptor(cpu, selector)
		if not desc then
			cpu:fault(13, band(selector, 0xFFFC))
			return
		end
		if e.reg == 2 then
			cpu.ldtr = selector
			cpu.ldtrBase = desc.base
			cpu.ldtrLimit = desc.limit
		else
			const tssType = band(desc.access, 0x1F)
			if tssType ~= 0x01 and tssType ~= 0x03 and tssType ~= 0x09 and tssType ~= 0x0B then
				guestFault(
					cpu,
					13,
					band(selector, 0xFFFC),
					("#GP: LTR selector %04X is not a TSS (access %02X)"):format(
						selector,
						desc.access
					)
				)
			end
			cpu.tr = selector
			cpu.trBase = desc.base
			cpu.trLimit = desc.limit
			cpu.tr32 = tssType == 0x09 or tssType == 0x0B
			-- Mark the TSS busy like LTR does (bit 1 of the type field).
			const addr = if band(selector, 4) ~= 0
				then cpu.ldtrBase + band(selector, 0xFFF8)
				else cpu.gdtr.base + band(selector, 0xFFF8)
			C_write8(cpu, addr + 5, bor(desc.access, 2))
		end
	elseif e.reg == 4 or e.reg == 5 then
		-- VERR/VERW: set ZF when the selector denotes a readable (reg 4) or
		-- writable data (reg 5) segment reachable at CPL/RPL. These never
		-- fault on the selector; a null/invalid selector just clears ZF.
		const selector = C_readRM16(cpu, e)
		local ok = false
		if selector ~= 0 then
			const desc = readDescriptor(cpu, selector)
			if desc and band(desc.access, 0x80) ~= 0 and band(desc.access, 0x10) ~= 0 then
				const segType = band(desc.access, 0x0F)
				const dpl = band(rshift(desc.access, 5), 3)
				const cpl = band(cpu.cs, 3)
				const rpl = band(selector, 3)
				const isCode = segType >= 8
				const conforming = isCode and band(segType, 4) ~= 0
				const reachable = if e.reg == 4 and conforming
					then true
					else dpl >= cpl and dpl >= rpl
				if reachable then
					if e.reg == 4 then
						ok = not isCode or band(segType, 2) ~= 0
					else
						ok = not isCode and band(segType, 2) ~= 0
					end
				end
			end
		end
		C_setbits(cpu, ZF, ok)
	else
		invalidOpcode(cpu, "bad 0F 00 /" .. e.reg)
	end
end

-- 01: SGDT/SIDT/LGDT/LIDT/SMSW/LMSW/INVLPG
H0F[0x01] = function(cpu: any)
	const e = C_modrm(cpu)
	const reg = e.reg
	if (reg == 2 or reg == 3 or reg == 6 or reg == 7) and privilegeDenied(cpu) then
		return
	end
	if reg == 0 then
		storeTable(cpu, e, "gdt")
	elseif reg == 1 then
		storeTable(cpu, e, "idt")
	elseif reg == 2 then
		loadTable(cpu, e, "gdt")
	elseif reg == 3 then
		loadTable(cpu, e, "idt")
	elseif reg == 4 then
		if e.mod == 3 then
			if cpu.operand32 then
				C_wr32(cpu, e.rm, cpu.cr0)
			else
				C_wr(cpu, e.rm, band(cpu.cr0, 0xFFFF))
			end
		else
			C_write16(
				cpu,
				C_linear(cpu, e.seg :: string, e.off :: number, 2),
				band(cpu.cr0, 0xFFFF)
			)
		end
	elseif reg == 6 then
		const value = C_readRM16(cpu, e)
		-- LMSW loads only PE/MP/EM/TS and cannot clear PE.
		local nextCr0 = bor(band(cpu.cr0, bnot(0x0F)), band(value, 0x0F), band(cpu.cr0, CR0_PE))
		if band(cpu.cr0, CR0_PG) ~= band(nextCr0, CR0_PG) then
			cpu:flushTlb()
		end
		cpu.cr0 = nextCr0
		cpu.cr[0] = nextCr0
	elseif reg == 7 then
		-- INVLPG drops one cached translation. The register form (mod==3) is
		-- #UD on real hardware; keep the old lenient no-op for it.
		if e.mod ~= 3 then
			cpu:flushTlbPage(C_linear(cpu, e.seg :: string, e.off :: number, 1))
		end
	else
		invalidOpcode(cpu, "bad 0F 01 /" .. reg)
	end
end

H0F[0x02] = function(cpu: any)
	larLsl(cpu, true)
end
H0F[0x03] = function(cpu: any)
	larLsl(cpu, false)
end
H0F[0x06] = function(cpu: any)
	if privilegeDenied(cpu) then
		return
	end
	cpu.cr0 = band(cpu.cr0, bnot(CR0_TS))
	cpu.cr[0] = cpu.cr0
end
H0F[0x08] = function(cpu: any) -- INVD (no caches in this model)
	privilegeDenied(cpu)
end
H0F[0x09] = function(cpu: any) -- WBINVD
	privilegeDenied(cpu)
end
H0F[0x20] = function(cpu: any)
	if cpu.level < CPU_386 then
		invalidOpcode(cpu, "#UD: MOV CR0 requires 386")
	end
	if privilegeDenied(cpu) then
		return
	end
	movControl(cpu, 0x20)
end
H0F[0x21] = function(cpu: any)
	if cpu.level < CPU_386 then
		invalidOpcode(cpu, "#UD: MOV DR requires 386")
	end
	if privilegeDenied(cpu) then
		return
	end
	movControl(cpu, 0x21)
end
H0F[0x22] = function(cpu: any)
	if cpu.level < CPU_386 then
		invalidOpcode(cpu, "#UD: MOV CR0 requires 386")
	end
	if privilegeDenied(cpu) then
		return
	end
	movControl(cpu, 0x22)
end
H0F[0x23] = function(cpu: any)
	if cpu.level < CPU_386 then
		invalidOpcode(cpu, "#UD: MOV DR requires 386")
	end
	if privilegeDenied(cpu) then
		return
	end
	movControl(cpu, 0x23)
end

H0F[0xA0] = function(cpu: any)
	if cpu.operand32 then
		C_push32(cpu, cpu.fs)
	else
		C_push16(cpu, cpu.fs)
	end
end
H0F[0xA1] = function(cpu: any)
	C_loadSeg(cpu, "fs", if cpu.operand32 then C_pop32(cpu) else C_pop16(cpu))
end
H0F[0xA8] = function(cpu: any)
	if cpu.operand32 then
		C_push32(cpu, cpu.gs)
	else
		C_push16(cpu, cpu.gs)
	end
end
H0F[0xA9] = function(cpu: any)
	C_loadSeg(cpu, "gs", if cpu.operand32 then C_pop32(cpu) else C_pop16(cpu))
end

local function loadFarSeg(cpu: any, e: ModRM, reg: string)
	if not loadFarPointer(cpu, e, reg) then
		return
	end
	if reg == "ss" then
		cpu.irqDelay = 1 -- LSS also inhibits interrupts for one instruction
	end
end
H0F[0xB2] = function(cpu: any)
	loadFarSeg(cpu, C_modrm(cpu), "ss")
end
H0F[0xB4] = function(cpu: any)
	loadFarSeg(cpu, C_modrm(cpu), "fs")
end
H0F[0xB5] = function(cpu: any)
	loadFarSeg(cpu, C_modrm(cpu), "gs")
end

H0F[0xB6] = function(cpu: any)
	movExtend(cpu, 8, false)
end
H0F[0xB7] = function(cpu: any)
	movExtend(cpu, 16, false)
end
H0F[0xBE] = function(cpu: any)
	movExtend(cpu, 8, true)
end
H0F[0xBF] = function(cpu: any)
	movExtend(cpu, 16, true)
end
H0F[0xBC] = function(cpu: any)
	bitScan(cpu, false)
end
H0F[0xBD] = function(cpu: any)
	bitScan(cpu, true)
end

for index = 0, 15 do
	H0F[0x80 + index] = function(cpu: any)
		local delta
		if cpu.operand32 then
			delta = sign32(C_fetch32(cpu))
		else
			delta = sign16(C_fetch16(cpu))
		end
		if COND[index + 1](cpu.flags) then
			cpu.ip = band(cpu.ip + delta, C_ipMask(cpu))
		end
	end
	H0F[0x90 + index] = function(cpu: any)
		const e = C_modrm(cpu)
		C_writeRM8(cpu, e, if COND[index + 1](cpu.flags) then 1 else 0)
	end
end

H0F[0xA3] = function(cpu: any)
	bitTest(cpu, 0)
end
H0F[0xAB] = function(cpu: any)
	bitTest(cpu, 1)
end
H0F[0xB3] = function(cpu: any)
	bitTest(cpu, 2)
end
H0F[0xBB] = function(cpu: any)
	bitTest(cpu, 3)
end
H0F[0xBA] = function(cpu: any)
	bitTest(cpu, 0, true) -- /4..7 applied inside after decoding modrm
end

-- 0F B0/B1 CMPXCHG r/m, reg (486+).
H0F[0xB0] = function(cpu: any)
	cmpXchg(cpu, 8)
end
H0F[0xB1] = function(cpu: any)
	cmpXchg(cpu, if cpu.operand32 then 32 else 16)
end

-- 0F 18-1F hintable-NOP family (P6+; treated as modrm-consuming no-ops so
-- newer toolchains' multi-byte NOPs run on this Pentium-class CPU).
for nop = 0x18, 0x1F do
	H0F[nop] = function(cpu: any)
		C_modrm(cpu)
	end
end

H0F[0x0B] = function(cpu: any): ()
	invalidOpcode(cpu, ("#UD: UD2 at %04X:%08X"):format(cpu.cs, cpu.ip))
end
-- A Pentium MMX (P55C) without the features this core does not model: VME, DE,
-- PSE and MCE. Without a coprocessor it has no MMX either.
H0F[0xA2] = function(cpu: any) -- CPUID
	const leaf = C_rr32(cpu, 0)
	local eax, ebx, ecx, edx = 0, 0, 0, 0
	if leaf == 0 then
		eax, ebx, edx, ecx = 1, 0x756E6547, 0x49656E69, 0x6C65746E -- "GenuineIntel"
	elseif leaf == 1 then
		eax = 0x00000543 -- family 5, model 4, stepping 3
		edx = 0x00000130 -- TSC, MSR, CMPXCHG8B
		if cpu.fpu then
			edx = bor(edx, 0x00800001) -- FPU, MMX
		end
	end
	C_wr32(cpu, 0, eax)
	C_wr32(cpu, 1, ecx)
	C_wr32(cpu, 2, edx)
	C_wr32(cpu, 3, ebx)
end

-- The time-stamp counter counts retired instructions. WRMSR moves it by an
-- offset, since cpu.tsc itself also paces the devices. The offset is kept in
-- halves: one double cannot hold 64 bits.
local function timeStamp(cpu: any): (number, number)
	const lo = cpu.tsc % 2 ^ 32 + cpu.tscLo
	return lo % 2 ^ 32, (cpu.tsc // 2 ^ 32 + cpu.tscHi + lo // 2 ^ 32) % 2 ^ 32
end

H0F[0x31] = function(cpu: any) -- RDTSC
	if band(cpu.cr[4] or 0, CR4_TSD) ~= 0 and privilegeDenied(cpu) then
		return
	end
	const lo, hi = timeStamp(cpu)
	C_wr32(cpu, 0, lo)
	C_wr32(cpu, 2, hi)
end

-- Model-specific registers of the P55C. The machine-check, cache-test and
-- performance-counter registers hold what is written and count nothing.
const MSR_TSC = 0x10
const MSRS: { [number]: boolean } = {}
for index = 0x00, 0x13 do
	MSRS[index] = index ~= 0x03 and index ~= 0x0A and index ~= 0x0F and index ~= MSR_TSC
end

H0F[0x30] = function(cpu: any) -- WRMSR
	if privilegeDenied(cpu) then
		return
	end
	const index, lo, hi = C_rr32(cpu, 1), C_rr32(cpu, 0), C_rr32(cpu, 2)
	if index == MSR_TSC then
		const low = lo - cpu.tsc % 2 ^ 32
		cpu.tscLo = low % 2 ^ 32
		cpu.tscHi = (hi - cpu.tsc // 2 ^ 32 + low // 2 ^ 32) % 2 ^ 32
	elseif MSRS[index] then
		cpu.msr[index * 2] = lo
		cpu.msr[index * 2 + 1] = hi
	else
		cpu:fault(13, 0)
	end
end

H0F[0x32] = function(cpu: any) -- RDMSR
	if privilegeDenied(cpu) then
		return
	end
	const index = C_rr32(cpu, 1)
	local lo, hi
	if index == MSR_TSC then
		lo, hi = timeStamp(cpu)
	elseif MSRS[index] then
		lo, hi = cpu.msr[index * 2] or 0, cpu.msr[index * 2 + 1] or 0
	else
		cpu:fault(13, 0)
		return
	end
	C_wr32(cpu, 0, lo)
	C_wr32(cpu, 2, hi)
end

H0F[0x33] = function(cpu: any) -- RDPMC
	if band(cpu.cr[4] or 0, CR4_PCE) == 0 and privilegeDenied(cpu) then
		return
	end
	const index = C_rr32(cpu, 1)
	if index > 1 then
		cpu:fault(13, 0)
		return
	end
	C_wr32(cpu, 0, cpu.msr[(0x12 + index) * 2] or 0)
	C_wr32(cpu, 2, band(cpu.msr[(0x12 + index) * 2 + 1] or 0, 0xFF)) -- 40-bit counters
end

H0F[0xC7] = function(cpu: any) -- CMPXCHG8B m64
	const e = C_modrm(cpu)
	if e.reg ~= 1 or e.mod == 3 then
		invalidOpcode(cpu, "bad 0F C7 /" .. e.reg)
	end
	const address = C_linear(cpu, e.seg, e.off, 8)
	const lo, hi = C_read32(cpu, address), C_read32(cpu, address + 4)
	const equal = lo == C_rr32(cpu, 0) and hi == C_rr32(cpu, 2)
	-- The memory operand is written either way, so it has to be writable. Both
	-- halves take their page faults before anything changes.
	C_write32(cpu, address + 4, hi)
	C_write32(cpu, address, if equal then C_rr32(cpu, 3) else lo)
	if equal then
		C_write32(cpu, address + 4, C_rr32(cpu, 1))
	else
		C_wr32(cpu, 0, lo)
		C_wr32(cpu, 2, hi)
	end
	C_setbits(cpu, ZF, equal)
end

-- MMX. CR0.EM makes it undefined; TS and pending x87 errors work as for x87.
for _, code in Mmx.CODES do
	H0F[code] = function(cpu: any)
		const fpu = cpu.fpu
		if not fpu or band(cpu.cr0, CR0_EM) ~= 0 then
			invalidOpcode(cpu, "MMX without a coprocessor")
		elseif band(cpu.cr0, CR0_TS) ~= 0 then
			cpu:fault(7) -- #NM
		elseif fpu.pendingMf then
			cpu:fault(16)
		elseif code == 0x77 then
			fpu:emms()
		else
			const e: any = C_modrm(cpu)
			if code >= 0x71 and code <= 0x73 then
				e.imm = C_fetch8(cpu)
			end
			if not Mmx.execute(fpu, cpu, code, e) then
				invalidOpcode(cpu, ("bad 0F %02X"):format(code))
			end
		end
	end
end

H0F[0xAF] = function(cpu: any) -- IMUL r, r/m
	const e = C_modrm(cpu)
	if cpu.operand32 then
		const a = sign32(C_rr32(cpu, e.reg))
		const b = sign32(C_readRM32(cpu, e))
		const lo, overflow = imul32(a, b)
		C_wr32(cpu, e.reg, lo)
		C_setbits(cpu, bor(CF, OFLG), overflow)
	else
		const a = sign16(C_rr(cpu, e.reg))
		const b = sign16(C_readRM16(cpu, e))
		const product = a * b
		C_wr(cpu, e.reg, band(product, 0xFFFF))
		C_setbits(cpu, bor(CF, OFLG), product < -0x8000 or product > 0x7FFF)
	end
end

local function doubleShift(cpu: any, left: boolean, immediate: boolean)
	const e = C_modrm(cpu)
	const width = if cpu.operand32 then 32 else 16
	const mask = if width == 32 then 0xFFFFFFFF else 0xFFFF
	const bits = width
	const count = if immediate then C_fetch8(cpu) else band(C_rb(cpu, 1), 0x1F)
	local dest = if width == 32 then C_readRM32(cpu, e) else C_readRM16(cpu, e)
	const src = C_rrw(cpu, e.reg)
	const cnt = band(count, 0x1F)
	if cnt == 0 then
		return
	end
	const old = dest
	const shift = cnt % bits
	if shift == 0 then
		C_setbits(cpu, CF, band(dest, 1) ~= 0)
		return
	end
	if left then
		dest = band(bor(band(lshift(old, shift), mask), rshift(src, bits - shift)), mask)
		C_setbits(cpu, CF, band(rshift(old, bits - shift), 1) ~= 0)
	else
		dest = band(bor(rshift(old, shift), lshift(src, bits - shift)), mask)
		C_setbits(cpu, CF, band(rshift(old, shift - 1), 1) ~= 0)
	end
	-- OF reports a changed sign; only defined for a count of 1
	C_setbits(cpu, OFLG, band(bxor(old, dest), rshift(mask, 1) + 1) ~= 0)
	if width == 32 then
		C_writeRM32(cpu, e, dest)
	else
		C_writeRM16(cpu, e, dest)
	end
	C_setSZP(cpu, dest, width)
end
H0F[0xA4] = function(cpu: any)
	doubleShift(cpu, true, true)
end
H0F[0xA5] = function(cpu: any)
	doubleShift(cpu, true, false)
end
H0F[0xAC] = function(cpu: any)
	doubleShift(cpu, false, true)
end
H0F[0xAD] = function(cpu: any)
	doubleShift(cpu, false, false)
end

H0F[0xC0] = function(cpu: any)
	const e = C_modrm(cpu)
	const a = C_readRM8(cpu, e)
	const b = C_rb(cpu, e.reg)
	-- XADD sets CF/PF/AF/ZF/SF/OF like ADD.
	C_writeRM8(cpu, e, doALU(cpu, 0, a, b, 8))
	C_wb(cpu, e.reg, a)
end
H0F[0xC1] = function(cpu: any)
	const e = C_modrm(cpu)
	const a = C_readRM(cpu, e)
	const b = C_rrw(cpu, e.reg)
	C_writeRM(cpu, e, doALU(cpu, 0, a, b, if cpu.operand32 then 32 else 16))
	C_wrw(cpu, e.reg, a)
end

for index = 0, 7 do
	H0F[0xC8 + index] = function(cpu: any)
		const value = C_rr32(cpu, index)
		C_wr32(
			cpu,
			index,
			bor(
				lshift(band(value, 0xFF), 24),
				lshift(band(value, 0xFF00), 8),
				rshift(band(value, 0xFF0000), 8),
				rshift(band(value, 0xFF000000), 24)
			)
		)
	end
end

H[0x0F] = function(cpu: any)
	if cpu.level < CPU_286 then
		if cpu.config.popCS == false then
			error("opcode 0F (POP CS) disabled; reserved for 386 two-byte escape")
		end
		C_loadSeg(cpu, "cs", C_pop16(cpu))
		return
	end
	const op = C_fetch8(cpu)
	const h = H0F[op]
	if not h then
		-- DOSX/DPMI hosts deliberately execute invalid opcodes to test exception
		-- delivery (WIN98 SETUP does exactly this at 0367:AF59 with 0F FF after
		-- registering a handler via INT 31h AX=0203 BL=06).
		invalidOpcode(
			cpu,
			("unimplemented 0F opcode %02X at %04X:%04X"):format(
				op,
				cpu.cs,
				band(cpu.ip - 2, 0xFFFF)
			)
		)
	end
	h(cpu)
end

-- Real-mode interrupt dispatch. The machine materialises an IVT stub
-- (`int 90h+i; iret`) for every service it emulates so guest code can hook and
-- chain vectors. Two rules keep the emulated handlers' flag results (CF/ZF are
-- how DOS and BIOS report errors) visible to callers:
--   * while a vector still points at our stub, dispatch the Lua handler
--     inline. Pushing the interrupt frame and letting the stub IRET would
--     restore the pre-interrupt flags and silently drop the result bits.
--   * when a guest chains to a saved stub itself (`pushf; call far F100:xxxx`),
--     the stub's IRET pops the frame the guest built; write the handler's flags
--     into that frame, exactly like a real DOS/BIOS ISR does.
function Cpu.interrupt(self: Cpu, n: number, errorCode: number?, software: boolean?)
	self.intCounts[n] = (self.intCounts[n] or 0) + 1
	if band(self.cr0, 1) ~= 0 then
		if self.idtr.limit == 0 then
			-- No usable IDT: #GP -> double fault -> triple fault/reset. DOSX
			-- standard mode triggers this deliberately to switch to real mode.
			self:tripleFault()
			return
		end
		self:pmInterrupt(n, errorCode, software)
		return
	end
	local mem = self.mem
	local base = lshift(n, 2)
	local lo = mem:read16(base)
	local hi = mem:read16(base + 2)
	if self.traceEnabled and software and n == 0x10 then
		const ssBase = C_baseOf(self, "ss")
		const sp = C_getSP(self)
		self.lastSwInt = {
			cs = self.cs,
			ip = self.ip,
			flags = self.flags,
			ss = self.ss,
			sp = sp,
			s0 = mem:read16(ssBase + band(sp, 0xFFFF)),
			s1 = mem:read16(ssBase + band(sp + 2, 0xFFFF)),
			s2 = mem:read16(ssBase + band(sp + 4, 0xFFFF)),
			s3 = mem:read16(ssBase + band(sp + 6, 0xFFFF)),
			s4 = mem:read16(ssBase + band(sp + 8, 0xFFFF)),
			s5 = mem:read16(ssBase + band(sp + 10, 0xFFFF)),
			s6 = mem:read16(ssBase + band(sp + 12, 0xFFFF)),
			s7 = mem:read16(ssBase + band(sp + 14, 0xFFFF)),
		}
	end
	const handler = self.defaultInts[n]
	const stub = self.intStubs[n]
	if handler and stub and lo == stub.off and hi == stub.seg then
		handler(n)
		return
	end
	if lo ~= 0 or hi ~= 0 then
		const returnIP = if software then self.ip else (self.faultIP or self.ip)
		-- Windows 98 clears CR0.TS on its way to MS-DOS mode, but a kernel thread
		-- that wakes up after that sets it again; the slower the PC, the likelier.
		-- The BIOS's handler for #NM is a bare IRET, so the first x87 instruction
		-- of a DOS program would fault forever. Clear TS and run it again instead.
		if
			n == 7
			and not software
			and band(self.cr0, bor(CR0_EM, CR0_TS)) == CR0_TS
			and mem:read8(lshift(hi, 4) + lo) == 0xCF
		then
			self.cr0 = band(self.cr0, bnot(CR0_TS))
			self.cr[0] = self.cr0
			self.ip = returnIP
			self.faultIP = nil
			self.faultCS = nil
			return
		end
		if self.traceEnabled and n == 8 then
			const ssBase = C_baseOf(self, "ss")
			const sp = C_getSP(self)
			self.lastIrqTrace = self:traceDump(512)
			self.lastIrq = {
				cs = self.cs,
				ip = returnIP,
				flags = self.flags,
				ss = self.ss,
				sp = sp,
				s0 = self.mem:read16(ssBase + band(sp, 0xFFFF)),
				s1 = self.mem:read16(ssBase + band(sp + 2, 0xFFFF)),
				s2 = self.mem:read16(ssBase + band(sp + 4, 0xFFFF)),
				s3 = self.mem:read16(ssBase + band(sp + 6, 0xFFFF)),
			}
		end
		C_push16(self, self.flags)
		C_push16(self, self.cs)
		C_push16(self, returnIP)
		self.flags = bor(band(self.flags, bnot(bor(TF, IFF))), ALWAYS)
		self.ip = lo
		self.cs = hi
		self.faultIP = nil
		self.faultCS = nil
		return
	end
	if not handler then
		error(
			("unhandled interrupt %02X (zero IVT entry) at %04X:%04X"):format(n, self.cs, self.ip)
		)
	end
	const chained = self.stubSeg ~= nil and self.cs == self.stubSeg
	handler(n)
	if chained then
		-- frame on entry to the stub: [SP]=return IP, [SP+2]=return CS,
		-- [SP+4]=saved FLAGS (the word the stub's IRET will pop). Propagate
		-- the handler's result bits (CF/ZF) but keep the caller's IF: the
		-- inline dispatch already cleared IF for the INT, and writing that
		-- cleared bit into the frame makes the stub's IRET leave the whole
		-- guest with interrupts disabled. This happens when a guest INT 2Fh
		-- handler jumps into our stub, which then executes its own INT 9Ch.
		const frame = band(C_baseOf(self, "ss") + band(self.r[5] + 4, 0xFFFF), 0xFFFFF)
		const previous = mem:read16(frame)
		mem:write16(frame, bor(band(self.flags, bnot(IFF)), band(previous, IFF)))
	end
end

-- Prefix bytes; any other opcode leaves the prefix loop after one lookup
-- instead of a dozen comparisons.
const IS_PREFIX: { [number]: boolean } = {
	[0x26] = true,
	[0x2E] = true,
	[0x36] = true,
	[0x3E] = true,
	[0x64] = true,
	[0x65] = true,
	[0x66] = true,
	[0x67] = true,
	[0xF0] = true,
	[0xF2] = true,
	[0xF3] = true,
}

function Cpu.executeStep(self: Cpu): number
	if self.halted then
		return 0
	end
	if self.irqDelay > 0 then
		self.irqDelay -= 1
	end
	self.opIP = self.ip
	self.opCS = self.cs
	-- Nothing an instruction does can remap its own code page before its last
	-- operand byte is fetched, so the fetch window is validated once here.
	self.fwOk = fetchWindowValid(self, self.ip, self.ip)
	self.opSP = buffer.readu32(self.regs, 16)
	self.opFlags = self.flags
	self.opActive = true
	self.faultIP = nil
	self.faultCS = nil
	self.oseg = nil
	self.osegReg = nil
	self.rep = nil
	self.baseOperand32 = self.level >= CPU_386
		and band(self.cr0, CR0_PE) ~= 0
		and band(self.segFlags.cs or 0, 0x40) ~= 0
	self.baseAddress32 = self.baseOperand32
	self.operand32 = self.baseOperand32
	self.address32 = self.baseAddress32
	local op = 0
	while true do
		op = C_fetch8(self)
		if not IS_PREFIX[op] then
			break
		end
		if op == 0x26 then
			self.oseg, self.osegReg = self.es, "es"
		elseif op == 0x2E then
			self.oseg, self.osegReg = self.cs, "cs"
		elseif op == 0x36 then
			self.oseg, self.osegReg = self.ss, "ss"
		elseif op == 0x3E then
			self.oseg, self.osegReg = self.ds, "ds"
		elseif op == 0x64 and self.level >= CPU_386 then
			self.oseg, self.osegReg = self.fs, "fs"
		elseif op == 0x65 and self.level >= CPU_386 then
			self.oseg, self.osegReg = self.gs, "gs"
		elseif op == 0x66 and self.level >= CPU_386 then
			-- Size-override prefixes select the opposite of the segment's
			-- default and are idempotent: 66 66 is one override, not two
			-- toggles (WIN98's blitter emits 67 67 2E FF A0 for a jump table).
			self.operand32 = not self.baseOperand32
		elseif op == 0x66 and self.level >= CPU_286 then
			self.operand32 = true
		elseif op == 0x67 and self.level >= CPU_386 then
			self.address32 = not self.baseAddress32
		elseif op == 0xF2 then
			self.rep = 2
		elseif op == 0xF3 then
			self.rep = 1
		elseif op == 0xF0 then
			-- LOCK: ignore
		else
			break
		end
	end
	const h = H[op] :: ((cpu: any) -> ())?
	if not h then
		invalidOpcode(
			self,
			("unimplemented opcode %02X at %04X:%08X"):format(
				op,
				self.cs,
				band(self.ip - 1, C_ipMask(self))
			)
		)
		return 1
	end
	if band(self.flags, TF) == 0 then
		h(self)
	else
		-- Single step: #DB after the instruction, unless it was one that
		-- entered a handler (delivery clears TF) or masked the trap itself.
		h(self)
		if band(self.flags, TF) ~= 0 or op == 0x9D then
			self.dr[6] = bor(self.dr[6] or 0, 0x4000)
			self.opActive = false
			self:interrupt(1, nil, false)
		end
	end
	-- Prefix state is cleared at the start of the next instruction; clearing
	-- it here as well only added three stores to every retired instruction.
	self.tsc += 1
	return 1
end

-- A fault unwinds its instruction after it has been delivered.
function Cpu.step(self: Cpu): number
	if self.traceEnabled then
		self.traceIndex = (self.traceIndex % 4096) + 1
		self.trace[self.traceIndex] = ("%04X:%08X"):format(self.cs, self.ip)
		if self.badCsTrace == nil and self.cs == 0x0202 and self.ip == 0 then
			self.badCsTrace = self:traceDump(40)
		end
	end
	const ok, result = pcall((self :: any).executeStep, self)
	self.aborting = false
	self.opActive = false
	if not ok then
		if result == ABORT_INSTRUCTION then
			return 1
		end
		error(result, 0)
	end
	return result :: number
end

-- Build the decoded-instruction runner (see Fast.lua). Kept as plain functions so
-- checkpoints skip it. The machine loop calls this once, on a 386 or later.
function Cpu.enableFast(self: Cpu)
	const fast = Fast.new(self, PARITY, doShift, fillFetchWindow)
	self.fastRun = fast.run
	self.fastAbort = fast.abort
	self.fastStats = fast.stats
end

function Cpu.traceDump(self: Cpu, count: number): { string }
	const out: { string } = {}
	const total = math.min(count, #self.trace)
	for index = total, 1, -1 do
		const slot = ((self.traceIndex - index) % 4096) + 1
		out[#out + 1] = self.trace[slot] or "?"
	end
	return out
end

function Cpu.dump(self: Cpu): { [string]: number }
	return {
		ax = self.r[1],
		cx = self.r[2],
		dx = self.r[3],
		bx = self.r[4],
		sp = self.r[5],
		bp = self.r[6],
		si = self.r[7],
		di = self.r[8],
		cs = self.cs,
		ds = self.ds,
		es = self.es,
		ss = self.ss,
		ip = self.ip,
		flags = self.flags,
	}
end

C_wr32 = Cpu.wr32
C_setbits = Cpu.setbits
C_read16 = Cpu.read16
C_modrm = Cpu.modrm
C_loadSeg = Cpu.loadSeg
C_linear = Cpu.linear
C_wr = Cpu.wr
C_rr32 = Cpu.rr32
C_rb = Cpu.rb
C_fetch8 = Cpu.fetch8
C_rr = Cpu.rr
C_write16 = Cpu.write16
C_wb = Cpu.wb
C_getF = Cpu.getF
C_read32 = Cpu.read32
C_pop16 = Cpu.pop16
C_fetch16 = Cpu.fetch16
C_write32 = Cpu.write32
C_pop32 = Cpu.pop32
C_rrw = Cpu.rrw
C_readRM16 = Cpu.readRM16
C_read8 = Cpu.read8
C_readRM8 = Cpu.readRM8
C_pushValue = Cpu.pushValue
C_getSP = Cpu.getSP
C_fetch32 = Cpu.fetch32
C_setSP = Cpu.setSP
C_ipMask = Cpu.ipMask
C_wrw = Cpu.wrw
C_write8 = Cpu.write8
C_push16 = Cpu.push16
C_isProtected = Cpu.isProtected
C_isV86 = Cpu.isV86
C_writeRM8 = Cpu.writeRM8
C_readRM32 = Cpu.readRM32
C_readRM = Cpu.readRM
C_writeRM16 = Cpu.writeRM16
C_push32 = Cpu.push32
C_stack32 = Cpu.stack32
C_popValue = Cpu.popValue
C_writeRM = Cpu.writeRM
C_baseOf = Cpu.baseOf
C_translatePage = Cpu.translatePage
C_writeRM32 = Cpu.writeRM32
C_setSZP = Cpu.setSZP
C_cpl = Cpu.cpl
C_pageFault = Cpu.pageFault

return Cpu
