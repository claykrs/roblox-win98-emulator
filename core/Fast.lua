--!native
--!optimize 2
--!strict
-- Fast.lua -- decoded-instruction cache for the 386/486 core.
--
-- Cpu.executeStep decodes every instruction from scratch. Guests run the same
-- code over and over, so this module decodes an instruction once into a closure
-- that has its registers, displacement and immediate bound as upvalues, and
-- keeps the closures per physical code page. Anything it does not know (system
-- instructions, task switches) is executed by Cpu.executeStep, so the two
-- always agree:
--
--   * Registers live in one buffer (`cpu.regs`), shared with Cpu.
--   * Flags are lazy: the last ALU operation is remembered (lk, la, lb, lraw,
--     lm) and only turned into cpu.flags when something outside this module
--     can look (a slow instruction, a fault, the end of a run).
--   * Data accesses go through a 1024-entry read and write TLB per privilege
--     level whose hits are plain RAM. Everything else (faults, MMIO, page
--     tables, pages holding decoded code) takes Cpu.read*/write*.
--   * The common instructions also have a packed form, a micro-op, that `run`
--     executes in its own loop with the state in locals: no call, a few times as
--     fast. Whatever a micro-op does not cover (a TLB miss, a segment limit, a
--     rare flag) goes to the closure before anything has changed, so the
--     closures alone define what an instruction does.
--   * A store into a decoded instruction drops it: cached pages never enter the
--     write TLB, and Cpu and Memory report every other store via mem.codeHook.
--
-- One step is one instruction, exactly as with executeStep, so device timing
-- and checkpoints do not depend on which path ran. All state is in upvalues,
-- which keeps it out of checkpoints.

const Fpu = require("./Fpu")
const Mmx = require("./Mmx")

const band, bor, bxor, bnot, lshift, rshift =
	bit32.band, bit32.bor, bit32.bxor, bit32.bnot, bit32.lshift, bit32.rshift
const r8, r16, r32 = buffer.readu8, buffer.readu16, buffer.readu32
const w8, w16, w32 = buffer.writeu8, buffer.writeu16, buffer.writeu32
const rf64, wf64 = buffer.readf64, buffer.writef64

const M32 = 0xFFFFFFFF
const CARD = 8192 -- see the data TLBs
const SEG_NAMES = { "es", "cs", "ss", "ds", "fs", "gs" }
-- Segment ids are byte offsets of 24-byte records: base, lowest and highest
-- valid offset.
const SEG_CS, SEG_SS, SEG_DS = 24, 48, 72
const SEG_OF_PREFIX: { [number]: number } =
	{ [0x26] = 0, [0x2E] = 24, [0x36] = 48, [0x3E] = 72, [0x64] = 96, [0x65] = 120 }
const NO_REG = 32 -- byte offset of an always-zero register slot
const SP_OFF = 16
const STATUS_FLAGS = 0x8D5 -- CF PF AF ZF SF OF
const MAX_CACHED = 150000 -- decoded instructions before the cache starts over

-- 16-bit ModRM forms: base register, index register, default segment
const EA16 = {
	{ 12, 24, SEG_DS },
	{ 12, 28, SEG_DS },
	{ 20, 24, SEG_SS },
	{ 20, 28, SEG_SS },
	{ NO_REG, 24, SEG_DS },
	{ NO_REG, 28, SEG_DS },
	{ 20, NO_REG, SEG_SS },
	{ 12, NO_REG, SEG_DS },
}

type Op = () -> ()
type Page = {
	map: buffer,
	ops: { [number]: Op },
	lengths: { [number]: number }, -- of those that ran near the end of a segment
	uops: buffer, -- 16 bytes per op, see encode()
	count: number,
	base: number,
}
-- Decoding is over before anything else runs, so all machines share these.
const SCRATCH = buffer.create(64)
local source = SCRATCH -- the buffer that holds the bytes being decoded

type SegLoad = {
	addr: number, -- of the descriptor
	raw0: number,
	raw4: number,
	base: number,
	limit: number,
	access: number,
	flags: number,
	low: number, -- lowest and highest valid offset
	high: number,
}
type Shift = (cpu: any, op: number, v: number, cnt: number, w: any) -> number

export type Fast = {
	run: (limit: number, owner: any) -> number,
	abort: () -> number,
	stats: () -> { [string]: number },
}

const Fast = {}

-- `parity` maps a byte to the PF bit, `doShift` is the interpreter's shifter and
-- `fillWindow` validates CS:ip and leaves fwLo/fwHi/fwDelta/fwMask on the CPU.
function Fast.new(
	cpu: any,
	parity: { [number]: number },
	doShift: Shift,
	fillWindow: (cpu: any, ip: number) -> boolean
): Fast
	const mem = cpu.mem
	const MEM: buffer = mem.buf
	const R: buffer = cpu.regs
	const S = buffer.create(144)

	-- Data TLBs: 1024 entries of { linear page, physical page base }, then the last
	-- page of video memory where the card has to see each access (planar modes).
	const rtU, rtS = buffer.create(CARD + 8), buffer.create(CARD + 8)
	const wtU, wtS = buffer.create(CARD + 8), buffer.create(CARD + 8)
	local RT, WT = rtS, wtS
	-- Like the write TLB, for pages that hold decoded code: a hit is plain RAM
	-- too, but codeHook has to see the store.
	const ctU, ctS = buffer.create(8192), buffer.create(8192)
	local CT = ctS
	-- Code TLBs: the linear page of each entry, 1024 for 16-bit code and 1024
	-- for 32-bit code, and next to them its decoded page.
	const xtU, xtS = buffer.create(8192), buffer.create(8192)
	const codeU: { [number]: Page }, codeS: { [number]: Page } = {}, {}

	-- Lazy flags. lk: 0 none (cpu.flags is current), 1 ADD/ADC, 2 SUB/CMP,
	-- 3 logic, 4 INC, 5 DEC, 6 SBB. lraw is the unmasked result, lm the mask.
	local lk, la, lb, lraw, lm = 0, 0, 0, 0, M32

	local ip = 0
	local n = 0
	local lim = 0
	local retired = 0 -- instructions already added to cpu.tsc this run
	local owner: any = nil

	-- Current code window: instruction pointers lo..hi sit at offset
	-- ip + delta of their page and at physical address ip + physDelta.
	local map = buffer.create(8192)
	local ops: { [number]: Op } = {}
	local page: Page =
		{ map = map, ops = ops, lengths = {}, uops = buffer.create(16), count = 0, base = 0 }
	local lo, hi, delta, physDelta = 1, 0, 0, 0
	local ipMask = 0xFFFF
	local csLimit = M32
	local sp32 = false
	local D32 = false

	local pages: { [number]: Page } = {} -- key: physical page * 2 + CS.D
	local frames: { [number]: boolean } = {} -- physical pages with an entry
	local cached = 0
	local flushes = 0
	local slowSteps = 0

	local seenCr0, seenEpoch, seenGen, seenSeg = -1, -1, -1, -1
	local seenA20 = false
	local seenLock = -1

	-- One byte per 16 bytes of RAM: a decoded instruction may cover some of them.
	-- DOS keeps code, data and stack in the same pages, so most stores into a
	-- page with decoded code hit none of it.
	const marks = buffer.create(rshift(mem.size, 4) + 1)

	----------------------------------------------------------------- flags
	local function syncFlags()
		const k = lk
		const m = lm
		const res = band(lraw, m)
		const sign = rshift(m, 1) + 1
		local f = cpu.flags
		lk = 0
		if k == 4 or k == 5 then
			f = band(f, bnot(0x8D4)) -- INC/DEC keep CF
		else
			f = band(f, bnot(STATUS_FLAGS))
			if k == 1 then
				if lraw > m then
					f += 1
				end
			elseif k ~= 3 and lraw < 0 then
				f += 1
			end
		end
		if k ~= 3 then
			local v = bxor(la, lb)
			if k == 1 or k == 4 then
				v = bnot(v)
			end
			if band(v, bxor(la, res), sign) ~= 0 then
				f += 0x800
			end
		end
		if band(bxor(la, lb, res), 16) ~= 0 then
			f += 16
		end
		if res == 0 then
			f += 64
		elseif res >= sign then
			f += 128
		end
		cpu.flags = f + parity[band(res, 0xFF)]
	end

	local function getCF(): boolean
		const k = lk
		if k == 0 or k == 4 or k == 5 then
			return band(cpu.flags, 1) ~= 0
		elseif k == 1 then
			return lraw > lm
		elseif k == 3 then
			return false
		end
		return lraw < 0
	end

	local function getZF(): boolean
		if lk == 0 then
			return band(cpu.flags, 64) ~= 0
		end
		return band(lraw, lm) == 0
	end

	-- INC/DEC leave CF alone, so it has to be settled before they replace the
	-- remembered operation.
	local function settleCF()
		if lk ~= 4 and lk ~= 5 and lk ~= 0 then
			const c = getCF()
			cpu.flags = band(cpu.flags, 0xFFFFFFFE) + (if c then 1 else 0)
		end
	end

	-- Condition codes 0-15 (O B Z BE S P L LE and their negations).
	local function cond(cc: number): boolean
		const base = rshift(cc, 1)
		local v
		if base == 2 then
			v = getZF()
		elseif base == 1 then
			v = getCF()
		elseif base == 3 then
			v = getCF() or getZF()
		elseif lk == 2 and base >= 6 then
			const sign = rshift(lm, 1) + 1
			const a, b = bxor(la, sign), bxor(lb, sign)
			v = if base == 6 then a < b else a <= b
		elseif lk ~= 0 and base == 4 then
			v = band(lraw, lm) > rshift(lm, 1)
		else
			if lk ~= 0 then
				syncFlags()
			end
			const f = cpu.flags
			if base == 0 then
				v = band(f, 0x800) ~= 0
			elseif base == 4 then
				v = band(f, 0x80) ~= 0
			elseif base == 5 then
				v = band(f, 4) ~= 0
			else
				v = (band(f, 0x80) ~= 0) ~= (band(f, 0x800) ~= 0)
				if base == 7 and not v then
					v = band(f, 64) ~= 0
				end
			end
		end
		return v ~= (band(cc, 1) ~= 0)
	end

	-- op: 0 ADD, 1 OR, 2 ADC, 3 SBB, 4 AND, 5 SUB, 6 XOR, 7 CMP
	local function alu(op: number, a: number, b: number, m: number): number
		local raw, k
		if op == 5 or op == 7 then
			raw, k = a - b, 2
		elseif op == 0 then
			raw, k = a + b, 1
		elseif op == 4 then
			raw, k = band(a, b), 3
		elseif op == 6 then
			raw, k = bxor(a, b), 3
		elseif op == 1 then
			raw, k = bor(a, b), 3
		elseif op == 2 then
			raw, k = a + b + (if getCF() then 1 else 0), 1
		else
			raw, k = a - b - (if getCF() then 1 else 0), 6
		end
		lk, la, lb, lraw, lm = k, a, b, raw, m
		return band(raw, m)
	end

	-------------------------------------------------------- translation caches
	local function flushData()
		buffer.fill(rtU, 0, 0xFF)
		buffer.fill(rtS, 0, 0xFF)
		buffer.fill(wtU, 0, 0xFF)
		buffer.fill(wtS, 0, 0xFF)
		buffer.fill(ctU, 0, 0xFF)
		buffer.fill(ctS, 0, 0xFF)
		buffer.fill(xtU, 0, 0xFF)
		buffer.fill(xtS, 0, 0xFF)
	end
	flushData()

	-- Make the CPU object current before code outside this module runs on
	-- behalf of the instruction at `ip`.
	local function settle()
		if lk ~= 0 then
			syncFlags()
		end
		cpu.tsc += n - 1 - retired -- now: a triple fault starts it again at 0
		retired = n - 1
		cpu.ip = ip
		cpu.opIP = ip
		cpu.opCS = cpu.cs
		cpu.opSP = r32(R, SP_OFF)
		cpu.opFlags = cpu.flags
		cpu.opActive = true -- a fault while a fault is delivered rewinds to here
		cpu.aborting = false
	end

	-- Remember the translation Cpu.read*/write* just used for `lin`, if the
	-- next access there may go straight to RAM.
	local function remember(lin: number, write: boolean)
		if mem.protectStart ~= nil then
			return
		end
		lin = band(lin, M32)
		local phys = lin
		if band(cpu.cr0, 0x80000000) ~= 0 then
			const entry = cpu.tlb[rshift(lin, 12)]
			if entry == nil or entry == 0 or rshift(entry, 25) ~= cpu.tlbEpoch or not mem.a20 then
				return
			end
			if band(entry, 0x800000) ~= 0 then
				return -- 4 MiB pages stay on the slow path
			end
			if write and band(entry, 1) == 0 then
				return -- clean
			end
			if
				write
				and band(entry, 0x200000) == 0
				and (WT == wtU or band(cpu.cr0, 0x10000) ~= 0)
			then
				return -- read-only, which ring 0 may ignore while CR0.WP is clear
			end
			phys = lshift(band(entry, 0x1FFFFE), 11)
		elseif not mem.a20 then
			phys = band(phys, 0xFFEFFFFF)
		end
		const base = band(phys, 0xFFFFF000)
		if base + 0xFFF >= mem.size then
			return
		end
		if base >= 0xA0000 and base < 0x100000 then
			-- The BIOS shadow and its private stack are RAM too, but guests lock
			-- parts of them against stores.
			if
				base < 0xC0000
				or not mem:isRam(base, 0x1000)
				or (write and mem:isLowRomLocked(base))
			then
				return
			end
		end
		if write then
			if cpu.pfTrack[base] and not cpu:releasePageFrame(base) then
				return
			end
			-- Debug tools patch these per instance and must see every store.
			if
				rawget(mem, "write8") ~= nil
				or rawget(mem, "write16") ~= nil
				or rawget(mem, "write32") ~= nil
			then
				return
			end
		elseif rawget(mem, "read8") ~= nil or rawget(mem, "read32") ~= nil then
			return
		end
		const t = if not write then RT elseif frames[rshift(base, 12)] then CT else WT
		const slot = band(rshift(lin, 9), 0x1FF8)
		w32(t, slot, rshift(lin, 12))
		w32(t, slot + 4, base)
	end

	-- A page walk or a store into a page table may have changed translations.
	local function checkTlb()
		if cpu.tlbGen ~= seenGen or cpu.tlbEpoch ~= seenEpoch then
			seenGen = cpu.tlbGen
			seenEpoch = cpu.tlbEpoch
			flushData()
			lo, hi = 1, 0
		end
	end

	local loadSegs: () -> ()

	-- Most misses are a page whose translation the CPU still has: copy it to our
	-- TLB. Nothing can fault, so the CPU object need not be current. Returns the
	-- physical address, or -1 when the access has to go through the CPU.
	local function refill(seg: number, off: number, size: number, write: boolean): number
		if off + size - 1 > rf64(S, seg + 16) or off < rf64(S, seg + 8) then
			return -1
		end
		const lin = band(rf64(S, seg) + off, M32)
		const tlb = cpu.tlb
		const entry = if tlb then tlb[rshift(lin, 12)] else nil
		if entry == nil then
			return -1
		end
		const frame = band(rshift(entry, 1), 0xFFFFF)
		if
			frame >= 0xA0 and (frame < 0x100 or frame * 4096 >= mem.size) -- video memory
			or (write and (band(entry, 1) == 0 or cpu.pfTrack[frame * 4096])) -- clean, page table
			or (RT == rtU and band(entry, 0x400000) == 0) -- supervisor page
			or band(lin, 0xFFF) + size > 0x1000
			or cpu.tlbGen ~= seenGen
			or cpu.tlbEpoch ~= seenEpoch
		then
			return -1
		end
		remember(lin, write)
		const slot = band(rshift(lin, 9), 0x1FF8)
		const t = if not write then RT elseif r32(WT, slot) == rshift(lin, 12) then WT else CT
		return if r32(t, slot) == rshift(lin, 12) then r32(t, slot + 4) + band(lin, 0xFFF) else -1
	end

	-- Physical address of `lin` when the access cannot fault: paging is off, or
	-- the CPU's TLB holds the 4 KiB page with the rights for it. Else -1.
	local function translated(lin: number, write: boolean): number
		if not mem.a20 or mem.protectStart ~= nil then
			return -1
		end
		-- Debug tools patch these per instance and must see every access.
		if write then
			if
				rawget(mem, "write8") ~= nil
				or rawget(mem, "write16") ~= nil
				or rawget(mem, "write32") ~= nil
			then
				return -1
			end
		elseif rawget(mem, "read8") ~= nil or rawget(mem, "read32") ~= nil then
			return -1
		end
		if band(cpu.cr0, 0x80000000) == 0 then
			return lin
		end
		const tlb = cpu.tlb
		const entry = if tlb then tlb[rshift(lin, 12)] else nil
		if
			entry == nil
			or rshift(entry, 25) ~= cpu.tlbEpoch
			or band(entry, 0x800000) ~= 0 -- 4 MiB page
			or (WT == wtU and band(entry, 0x400000) == 0) -- supervisor page
			or (write and band(entry, 1) == 0) -- clean
			or (write and band(entry, 0x200000) == 0 and (WT == wtU or band(cpu.cr0, 0x10000) ~= 0))
		then
			return -1
		end
		return lshift(band(entry, 0x1FFFFE), 11) + band(lin, 0xFFF)
	end

	-- Where [lin, lin+size) of one page lies in the video card's memory and in
	-- which buffer, or -1 when it does not or the card has to see each access; in
	-- that case `card` is the physical address, else -1.
	local card = -1
	local function videoAt(lin: number, size: number, write: boolean): (number, buffer)
		const phys = translated(lin, write)
		const aperture: any = mem.aperture
		card = -1
		if
			phys < 0
			or (phys < mem.size and (phys < 0xA0000 or phys >= 0xB0000))
			or aperture == nil
			or not mem:isAperture(phys, size)
		then
			return -1, MEM
		end
		const at, video = aperture:direct(phys, size, write)
		if at < 0 then
			card = phys
		end
		return at, video
	end

	-- How many bytes from `off` on lie in one page and inside the segment, and
	-- their linear address.
	local function reach(seg: number, off: number, top: number): (number, number)
		const last = math.min(rf64(S, seg + 16), top)
		if off > last or off < rf64(S, seg + 8) then
			return 0, 0
		end
		const lin = rf64(S, seg) + off
		return math.min(0x1000 - band(lin, 0xFFF), last - off + 1), lin
	end
	-- `reach` for video memory, with the offset in the buffer that holds it (-1 and
	-- `card` set when the card has to see each access).
	local function videoSpan(
		seg: number,
		off: number,
		top: number,
		write: boolean
	): (number, number, buffer)
		const room, lin = reach(seg, off, top)
		if room > 0 then
			const at, video = videoAt(band(lin, M32), room, write)
			if at >= 0 then
				return room, at, video
			elseif card >= 0 then
				return room, -1, MEM
			end
		end
		return 0, -1, MEM
	end

	local function rdSlow(seg: number, off: number, size: number): number
		const page = r32(RT, CARD)
		if page ~= M32 then
			const lin = band(rf64(S, seg) + off, M32)
			if
				rshift(lin, 12) == page
				and rshift(lin + size - 1, 12) == page
				and off + size - 1 <= rf64(S, seg + 16)
				and off >= rf64(S, seg + 8)
			then
				const aperture: any = mem.aperture
				const at = r32(RT, CARD + 4) + band(lin, 0xFFF)
				return if size == 1
					then aperture:read8(at)
					elseif size == 2 then aperture:read16(at)
					else aperture:read32(at)
			end
		end
		const phys = refill(seg, off, size, false)
		if phys >= 0 then
			return if size == 4
				then r32(MEM, phys)
				elseif size == 2 then r16(MEM, phys)
				else r8(MEM, phys)
		end
		const room, at, video = videoSpan(seg, off, M32, false)
		if room >= size then
			const aperture: any = mem.aperture
			if at < 0 then
				const lin = band(rf64(S, seg) + off, M32)
				w32(RT, CARD, rshift(lin, 12))
				w32(RT, CARD + 4, card - band(lin, 0xFFF))
				return if size == 4
					then aperture:read32(card)
					elseif size == 2 then aperture:read16(card)
					else aperture:read8(card)
			end
			aperture:noteRead(at, size, video)
			return if size == 4
				then r32(video, at)
				elseif size == 2 then r16(video, at)
				else r8(video, at)
		end
		settle()
		const lin = cpu:linear(SEG_NAMES[seg / 24 + 1], off, size)
		const v = if size == 4
			then cpu:read32(lin)
			elseif size == 2 then cpu:read16(lin)
			else cpu:read8(lin)
		if cpu.segGen ~= seenSeg then
			loadSegs() -- Cpu.linear loaded a selector assigned by hand
		end
		checkTlb()
		remember(lin, false)
		return v
	end

	local dropCode: (phys: number, size: number) -> ()
	local miss: () -> ()

	-- Windows rewrites its page directory slot by slot on every process switch. A
	-- slot that was not present, or keeps its value, has nothing cached, so such
	-- a store is a plain one. Returns false when the CPU has to look at it.
	local function tableStore(lin: number, v: number): boolean
		const phys = translated(lin, true)
		const base = band(phys, 0xFFFFF000)
		if phys < 0 or band(phys, 3) ~= 0 or not cpu.pfTrack[base] then
			return false
		end
		if base >= 0xA0000 and base < 0x100000 then
			return false
		end
		const old = r32(MEM, phys)
		if old == v then
			return true
		end
		if band(old, 1) ~= 0 or cpu:releasePageFrame(base) then
			return false
		end
		w32(MEM, phys, v)
		dropCode(phys, 4)
		return true
	end

	local function wrSlow(seg: number, off: number, v: number, size: number)
		const page = r32(WT, CARD)
		if page ~= M32 then
			const lin = band(rf64(S, seg) + off, M32)
			if
				rshift(lin, 12) == page
				and rshift(lin + size - 1, 12) == page
				and off + size - 1 <= rf64(S, seg + 16)
				and off >= rf64(S, seg + 8)
			then
				const aperture: any = mem.aperture
				const at = r32(WT, CARD + 4) + band(lin, 0xFFF)
				if size == 1 then
					aperture:write8(at, band(v, 0xFF))
				elseif size == 2 then
					aperture:write16(at, band(v, 0xFFFF))
				else
					aperture:write32(at, v)
				end
				return
			end
		end
		local phys = -1
		if off + size - 1 <= rf64(S, seg + 16) and off >= rf64(S, seg + 8) then
			const at = rf64(S, seg) + off
			const slot = band(rshift(at, 9), 0x1FF8)
			if r32(CT, slot) == rshift(at + size - 1, 12) then
				phys = r32(CT, slot + 4) + band(at, 0xFFF)
			elseif size == 4 and tableStore(band(at, M32), v) then
				return
			else
				phys = refill(seg, off, size, true)
			end
		end
		if phys >= 0 then
			if size == 2 then
				w16(MEM, phys, v)
			elseif size == 4 then
				w32(MEM, phys, v)
			else
				w8(MEM, phys, v)
			end
			if r8(marks, rshift(phys, 4)) + r8(marks, rshift(phys + size - 1, 4)) ~= 0 then
				dropCode(phys, size)
			end
			return
		end
		const room, to, video = videoSpan(seg, off, M32, true)
		if room >= size and to < 0 then
			const aperture: any = mem.aperture
			const lin = band(rf64(S, seg) + off, M32)
			w32(WT, CARD, rshift(lin, 12))
			w32(WT, CARD + 4, card - band(lin, 0xFFF))
			if size == 4 then
				aperture:write32(card, v)
			elseif size == 2 then
				aperture:write16(card, band(v, 0xFFFF))
			else
				aperture:write8(card, band(v, 0xFF))
			end
			return
		elseif room >= size then
			if size == 4 then
				w32(video, to, v)
			elseif size == 2 then
				w16(video, to, v)
			else
				w8(video, to, v)
			end
			mem.aperture:noteWrite(to, size, video)
			return
		end
		settle()
		const lin = cpu:linear(SEG_NAMES[seg / 24 + 1], off, size)
		if size == 4 then
			cpu:write32(lin, v)
		elseif size == 2 then
			cpu:write16(lin, v)
		else
			cpu:write8(lin, v)
		end
		if cpu.segGen ~= seenSeg then
			loadSegs() -- Cpu.linear loaded a selector assigned by hand
		end
		checkTlb()
		remember(lin, true)
	end

	local function rd8(seg: number, off: number): number
		if off <= rf64(S, seg + 16) and off >= rf64(S, seg + 8) then
			const lin = rf64(S, seg) + off
			const slot = band(rshift(lin, 9), 0x1FF8)
			if r32(RT, slot) == rshift(lin, 12) then
				return r8(MEM, r32(RT, slot + 4) + band(lin, 0xFFF))
			end
		end
		return rdSlow(seg, off, 1)
	end
	-- The tag is compared with the page of the last byte, so an access that
	-- crosses into the next page never hits.
	local function rd16(seg: number, off: number): number
		if off + 1 <= rf64(S, seg + 16) and off >= rf64(S, seg + 8) then
			const lin = rf64(S, seg) + off
			const slot = band(rshift(lin, 9), 0x1FF8)
			if r32(RT, slot) == rshift(lin + 1, 12) then
				return r16(MEM, r32(RT, slot + 4) + band(lin, 0xFFF))
			end
		end
		return rdSlow(seg, off, 2)
	end
	local function rd32(seg: number, off: number): number
		if off + 3 <= rf64(S, seg + 16) and off >= rf64(S, seg + 8) then
			const lin = rf64(S, seg) + off
			const slot = band(rshift(lin, 9), 0x1FF8)
			if r32(RT, slot) == rshift(lin + 3, 12) then
				return r32(MEM, r32(RT, slot + 4) + band(lin, 0xFFF))
			end
		end
		return rdSlow(seg, off, 4)
	end
	local function wr8(seg: number, off: number, v: number)
		if off <= rf64(S, seg + 16) and off >= rf64(S, seg + 8) then
			const lin = rf64(S, seg) + off
			const slot = band(rshift(lin, 9), 0x1FF8)
			if r32(WT, slot) == rshift(lin, 12) then
				w8(MEM, r32(WT, slot + 4) + band(lin, 0xFFF), v)
				return
			end
		end
		wrSlow(seg, off, v, 1)
	end
	local function wr16(seg: number, off: number, v: number)
		if off + 1 <= rf64(S, seg + 16) and off >= rf64(S, seg + 8) then
			const lin = rf64(S, seg) + off
			const slot = band(rshift(lin, 9), 0x1FF8)
			if r32(WT, slot) == rshift(lin + 1, 12) then
				w16(MEM, r32(WT, slot + 4) + band(lin, 0xFFF), v)
				return
			end
		end
		wrSlow(seg, off, v, 2)
	end
	local function wr32(seg: number, off: number, v: number)
		if off + 3 <= rf64(S, seg + 16) and off >= rf64(S, seg + 8) then
			const lin = rf64(S, seg) + off
			const slot = band(rshift(lin, 9), 0x1FF8)
			if r32(WT, slot) == rshift(lin + 3, 12) then
				w32(MEM, r32(WT, slot + 4) + band(lin, 0xFFF), v)
				return
			end
		end
		wrSlow(seg, off, v, 4)
	end

	-- Stack. ESP is committed after the access, so a fault leaves it alone.
	local function push32(v: number)
		if sp32 then
			const sp = band(r32(R, SP_OFF) - 4, M32)
			wr32(SEG_SS, sp, v)
			w32(R, SP_OFF, sp)
		else
			const sp = band(r16(R, SP_OFF) - 4, 0xFFFF)
			wr32(SEG_SS, sp, v)
			w16(R, SP_OFF, sp)
		end
	end
	local function push16(v: number)
		if sp32 then
			const sp = band(r32(R, SP_OFF) - 2, M32)
			wr16(SEG_SS, sp, v)
			w32(R, SP_OFF, sp)
		else
			const sp = band(r16(R, SP_OFF) - 2, 0xFFFF)
			wr16(SEG_SS, sp, v)
			w16(R, SP_OFF, sp)
		end
	end
	local function top32(): number
		return rd32(SEG_SS, if sp32 then r32(R, SP_OFF) else r16(R, SP_OFF))
	end
	local function top16(): number
		return rd16(SEG_SS, if sp32 then r32(R, SP_OFF) else r16(R, SP_OFF))
	end
	local function drop(bytes: number)
		if sp32 then
			w32(R, SP_OFF, band(r32(R, SP_OFF) + bytes, M32))
		else
			w16(R, SP_OFF, band(r16(R, SP_OFF) + bytes, 0xFFFF))
		end
	end

	------------------------------------------------------- state from the CPU
	-- Segment record `at` from the CPU's descriptor cache.
	local function loadRecord(at: number, name: string, real: boolean)
		wf64(S, at, cpu.segBase[name])
		local low, high = 0, math.huge
		if cpu.segSel[name] ~= cpu[name] then
			-- Selector assigned by hand: Cpu.linear loads it on first use.
			low, high = 1, 0
		elseif not real then
			high = cpu.segLimit[name]
			if band(cpu.segAccess[name], 0x1C) == 0x14 then -- expand-down
				low = high + 1
				high = if band(cpu.segFlags[name], 0x40) ~= 0 then M32 else 0xFFFF
			end
		end
		wf64(S, at + 8, low)
		wf64(S, at + 16, high)
	end

	function loadSegs()
		const real = band(cpu.cr0, 1) == 0
		const csBase = rf64(S, SEG_CS)
		seenSeg = cpu.segGen
		for i, name in SEG_NAMES do
			loadRecord((i - 1) * 24, name, real)
		end
		sp32 = not real and band(cpu.segFlags.ss, 0x40) ~= 0
		const mask = if not real and band(cpu.segFlags.cs, 0x40) ~= 0 then M32 else 0xFFFF
		if
			rf64(S, SEG_CS) ~= csBase
			or csLimit ~= cpu.segLimit.cs
			or ipMask ~= mask
			or cpu.segSel.cs ~= cpu.cs
		then
			csLimit = cpu.segLimit.cs
			ipMask = mask
			lo, hi = 1, 0
		end
	end

	-- Pick up whatever the CPU changed outside this module.
	local function refresh()
		ip = cpu.ip
		const cr0 = cpu.cr0
		if
			cr0 ~= seenCr0
			or cpu.tlbEpoch ~= seenEpoch
			or cpu.tlbGen ~= seenGen
			or mem.a20 ~= seenA20
			or mem.lowRomLockMask ~= seenLock
		then
			if band(bxor(cr0, seenCr0), 1) ~= 0 then
				seenSeg = -1
			end
			seenCr0 = cr0
			seenEpoch = cpu.tlbEpoch
			seenGen = cpu.tlbGen
			seenA20 = mem.a20
			seenLock = mem.lowRomLockMask
			flushData()
			lo, hi = 1, 0
		end
		-- Real-mode far transfers only assign the selector; its base follows on
		-- first use.
		const sel = cpu.segSel
		if
			cpu.cs ~= sel.cs
			or cpu.ds ~= sel.ds
			or cpu.es ~= sel.es
			or cpu.ss ~= sel.ss
			or cpu.fs ~= sel.fs
			or cpu.gs ~= sel.gs
		then
			seenSeg = -1
		end
		if cpu.segGen ~= seenSeg then
			loadSegs()
		end
		-- One assignment each: `RT, WT, CT = a, b, c` now and then stores a stray
		-- number in Lune 0.11.1 when the garbage collector is marking.
		if band(cr0, 1) ~= 0 and (band(cpu.cs, 3) == 3 or band(cpu.flags, 0x20000) ~= 0) then
			RT = rtU
			WT = wtU
			CT = ctU
		else
			RT = rtS
			WT = wtS
			CT = ctS
		end
	end

	-- seat() for the usual real-mode case: a page that already holds decoded
	-- code. Nothing can fault, so the CPU object need not be current.
	local function seatReal(): boolean
		const cr0 = cpu.cr0
		if
			band(cr0, 0x80000001) ~= 0
			or ip > 0xFFFF
			or cpu.segSel.cs ~= cpu.cs
			or mem.protectStart ~= nil
		then
			return false
		end
		const lin = rf64(S, SEG_CS) + ip
		const phys = if mem.a20 then lin else band(lin, 0xFFEFFFFF)
		const p = pages[rshift(phys, 12) * 2]
		if not p then
			return false
		end
		const off = band(phys, 0xFFF)
		const last = ip + 0xFFF - off
		if last >= 0xFFFF then
			return false -- the segment ends in this page
		end
		physDelta = phys - ip
		ipMask = 0xFFFF
		D32 = false
		page = p
		map = p.map
		ops = p.ops
		delta = off - ip
		lo, hi = math.max(ip - off, 0), last
		return true
	end

	-- seat() for a page whose translation is still in the code TLB. Nothing can
	-- fault, so the CPU object need not be current.
	local function seatCached(): boolean
		const pe = band(cpu.cr0, 1) ~= 0
		const mask = if pe and band(cpu.segFlags.cs, 0x40) ~= 0 then M32 else 0xFFFF
		const limit = if pe then math.min(cpu.segLimit.cs, mask) else mask
		if ip > limit or cpu.segSel.cs ~= cpu.cs or mem.protectStart ~= nil then
			return false
		end
		const lin = band(rf64(S, SEG_CS) + ip, M32)
		const wide = mask == M32
		const slot = band(rshift(lin, 12), 0x3FF) + (if wide then 0x400 else 0)
		if r32(if RT == rtU then xtU else xtS, slot * 4) ~= rshift(lin, 12) then
			return false
		end
		const p = (if RT == rtU then codeU else codeS)[slot]
		const off = band(lin, 0xFFF)
		local last = ip + 0xFFF - off
		if last >= limit and (last > limit or limit == mask) then
			last = math.min(last, limit) - 15 -- as in seat()
			if last < ip - off then
				return false
			end
		end
		physDelta = p.base + off - ip
		ipMask = mask
		D32 = wide
		page = p
		map = p.map
		ops = p.ops
		delta = off - ip
		lo, hi = math.max(ip - off, 0), last
		return true
	end

	-- Point the code window at the page holding `ip`. May raise the code fetch's
	-- page fault.
	local function seat(): boolean
		lo, hi = 1, 0
		if cpu.segSel.cs ~= cpu.cs and (band(cpu.cr0, 1) == 0 or band(cpu.flags, 0x20000) ~= 0) then
			-- A real-mode or V86 far transfer that only assigned the selector:
			-- its first fetch loads the base, which cannot fault.
			cpu:ensureSeg("cs")
			loadSegs()
			lo, hi = 1, 0
		end
		if not fillWindow(cpu, ip) then
			return false
		end
		checkTlb() -- its walk may have started to track a page table
		physDelta = cpu.fwDelta
		ipMask = cpu.fwMask
		D32 = ipMask == M32
		const frame = rshift(ip + physDelta, 12)
		const key = frame * 2 + (if D32 then 1 else 0)
		local p = pages[key]
		if not p then
			p = {
				map = buffer.create(8192),
				ops = {},
				lengths = {},
				uops = buffer.create(512),
				count = 0,
				base = frame * 4096,
			}
			pages[key] = p
			if not frames[frame] then
				frames[frame] = true
				-- Stores to this page must be seen from now on.
				buffer.fill(wtU, 0, 0xFF)
				buffer.fill(wtS, 0, 0xFF)
			end
		end
		page = p
		map = p.map
		ops = p.ops
		delta = physDelta - frame * 4096
		lo, hi = cpu.fwLo, cpu.fwHi
		const linPage = rshift(rf64(S, SEG_CS) + ip, 12)
		const slot = band(linPage, 0x3FF) + (if D32 then 0x400 else 0)
		if RT == rtU then
			w32(xtU, slot * 4, linPage)
			codeU[slot] = p
		else
			w32(xtS, slot * 4, linPage)
			codeS[slot] = p
		end
		if hi + delta < 0xFFF or hi == ipMask then
			-- The segment ends in this page. Entries are shared by every segment
			-- that maps it, so miss() checks the length of the instructions that
			-- may cross this one's end each time.
			hi -= 15
			return lo <= hi
		end
		return true
	end

	-- A store reached physical [phys, phys+size): drop the instructions it may
	-- have changed. One is at most 15 bytes, so only starts that close before
	-- the store can cover it.
	function dropCode(phys: number, size: number)
		if
			size <= 16
			and r8(marks, rshift(phys, 4)) == 0
			and r8(marks, rshift(phys + size - 1, 4)) == 0
		then
			return
		end
		for frame = rshift(phys, 12), rshift(phys + size - 1, 12) do
			if frames[frame] then
				const first = math.max(phys - 14 - frame * 4096, 0)
				const last = math.min(phys + size - 1 - frame * 4096, 0xFFF)
				for key = frame * 2, frame * 2 + 1 do
					const p = pages[key]
					if p then
						const pm = p.map
						-- Four map entries per step; clearing a few more than
						-- needed only costs decoding them again.
						for at = first * 2 - band(first * 2, 7), last * 2, 8 do
							if rf64(pm, at) ~= 0 then
								wf64(pm, at, 0)
							end
						end
					end
				end
			end
		end
	end
	mem.codeHook = dropCode

	-- An unmasked interrupt is waiting: the machine loop delivers it.
	local function pending()
		const pic = owner.pic
		if pic and pic.master.irr ~= 0 and band(cpu.flags, 0x200) ~= 0 then
			lim = n
		end
	end

	local execOne: () -> ()

	-- The CPU object changed outside this module (cpu.ip is current): pick that
	-- up and end the run if the machine loop has to act. The instruction an
	-- interrupt shadow covers runs here, before an interrupt can be taken.
	local function after()
		refresh()
		if
			cpu.halted
			or band(cpu.flags, 0x100) ~= 0 -- single step: one slow() per run
			or owner.exitCode
			or (ip == 0xFFF0 and cpu.cs == 0xF000)
		then
			lim = n
			return
		end
		if owner.portTouched then
			owner.portTouched = false
			lim = math.min(lim, n + 30) -- the device pass Machine.run now wants
		end
		if cpu.irqDelay > 0 then
			if n >= lim then
				return -- the next run starts with it
			end
			n += 1
			cpu.irqDelay = 0
			execOne()
		end
		pending()
	end

	-- Execute the instruction at `ip` with the interpreter.
	local function slow()
		if lk ~= 0 then
			syncFlags()
		end
		cpu.ip = ip
		cpu.tsc += n - 1 - retired
		retired = n
		slowSteps += 1
		cpu:executeStep()
		cpu.opActive = false
		after()
	end

	-- Code outside this module runs as instruction `n`, which ends at `nextIp`:
	-- the CPU is made current and the instruction retired as executeStep would.
	local function enter(nextIp: number)
		settle()
		cpu.ip = nextIp
		cpu.tsc += n - 1 - retired
		retired = n
	end
	local function leave()
		cpu.tsc += 1
		after()
	end

	------------------------------------------------------------------ decoder
	local dp = 0 -- decode cursor (physical)
	local O32, A32 = false, false
	local segOverride = -1
	local rep = 0
	local mMod, mReg, mRm = 0, 0, 0
	-- Effective address: (R[eB] + R[eX] * eS + eD) & eM in segment eSeg
	local eSeg, eB, eX, eS, eD, eM = 0, 0, 0, 0, 0, 0
	local eSp = false -- addressed through ESP

	local function next8(): number
		const v = r8(source, dp)
		dp += 1
		return v
	end
	local function next16(): number
		const v = r16(source, dp)
		dp += 2
		return v
	end
	local function next32(): number
		const v = r32(source, dp)
		dp += 4
		return v
	end
	local function nextS8(): number
		const v = r8(source, dp)
		dp += 1
		return if v >= 0x80 then v - 0x100 else v
	end
	local function nextImm(): number
		return if O32 then next32() else next16()
	end
	-- A 16-bit displacement is signed (it matters when the IP is 32 bits wide).
	local function nextRel(): number
		if O32 then
			return next32()
		end
		const v = next16()
		return if v >= 0x8000 then v - 0x10000 else v
	end

	local function modrm()
		const b = next8()
		mMod = rshift(b, 6)
		mReg = band(rshift(b, 3), 7)
		mRm = band(b, 7)
		eSp = false
		if mMod == 3 then
			return
		end
		eB, eX, eS, eD = NO_REG, NO_REG, 1, 0
		eSeg = SEG_DS
		if A32 then
			eM = M32
			local base = mRm
			if mRm == 4 then
				const sib = next8()
				base = band(sib, 7)
				const index = band(rshift(sib, 3), 7)
				if index ~= 4 then
					eX = index * 4
					eS = lshift(1, rshift(sib, 6))
				end
				eSp = base == 4
			end
			if base == 5 and mMod == 0 then
				eD = next32()
			else
				eB = base * 4
				if base == 4 or base == 5 then
					eSeg = SEG_SS
				end
				if mMod == 1 then
					eD = nextS8()
				elseif mMod == 2 then
					eD = next32()
				end
			end
		else
			eM = 0xFFFF
			if mMod == 0 and mRm == 6 then
				eD = next16()
			else
				const form = EA16[mRm + 1]
				eB, eX, eSeg = form[1], form[2], form[3]
				if mMod == 1 then
					eD = nextS8()
				elseif mMod == 2 then
					eD = next16()
				end
			end
		end
		if segOverride >= 0 then
			eSeg = segOverride
		end
	end

	local function reg8(i: number): number
		return if i < 4 then i * 4 else (i - 4) * 4 + 1
	end

	-- Each builder reads the operands of one opcode at `dp` and returns the
	-- closure that executes it, or nil to leave the opcode to the interpreter.
	type Builder = (start: number, op: number) -> Op?
	const B: { [number]: Builder } = {}
	const B0F: { [number]: Builder } = {}

	local function aluRegReg(op: number, dst: number, src: number, width: number, len: number): Op
		if width == 32 then
			if op == 0 then
				return function()
					const a, b = r32(R, dst), r32(R, src)
					const raw = a + b
					w32(R, dst, band(raw, M32))
					lk, la, lb, lraw, lm = 1, a, b, raw, M32
					ip += len
				end
			elseif op == 5 then
				return function()
					const a, b = r32(R, dst), r32(R, src)
					const raw = a - b
					w32(R, dst, band(raw, M32))
					lk, la, lb, lraw, lm = 2, a, b, raw, M32
					ip += len
				end
			elseif op == 7 then
				return function()
					const a, b = r32(R, dst), r32(R, src)
					lk, la, lb, lraw, lm = 2, a, b, a - b, M32
					ip += len
				end
			elseif op == 6 and dst == src then
				return function()
					const a = r32(R, dst)
					w32(R, dst, 0)
					lk, la, lb, lraw, lm = 3, a, a, 0, M32
					ip += len
				end
			end
			return function()
				const v = alu(op, r32(R, dst), r32(R, src), M32)
				w32(R, dst, v)
				ip += len
			end
		elseif width == 16 then
			if op == 7 then
				return function()
					const a, b = r16(R, dst), r16(R, src)
					lk, la, lb, lraw, lm = 2, a, b, a - b, 0xFFFF
					ip += len
				end
			end
			return function()
				const v = alu(op, r16(R, dst), r16(R, src), 0xFFFF)
				w16(R, dst, v)
				ip += len
			end
		end
		if op == 7 then
			return function()
				const a, b = r8(R, dst), r8(R, src)
				lk, la, lb, lraw, lm = 2, a, b, a - b, 0xFF
				ip += len
			end
		end
		return function()
			const v = alu(op, r8(R, dst), r8(R, src), 0xFF)
			w8(R, dst, v)
			ip += len
		end
	end

	local function aluRegImm(op: number, dst: number, imm: number, width: number, len: number): Op
		if width == 32 then
			if op == 7 then
				return function()
					const a = r32(R, dst)
					lk, la, lb, lraw, lm = 2, a, imm, a - imm, M32
					ip += len
				end
			elseif op == 0 then
				return function()
					const a = r32(R, dst)
					const raw = a + imm
					w32(R, dst, band(raw, M32))
					lk, la, lb, lraw, lm = 1, a, imm, raw, M32
					ip += len
				end
			elseif op == 5 then
				return function()
					const a = r32(R, dst)
					const raw = a - imm
					w32(R, dst, band(raw, M32))
					lk, la, lb, lraw, lm = 2, a, imm, raw, M32
					ip += len
				end
			elseif op == 4 then
				return function()
					const a = r32(R, dst)
					const raw = band(a, imm)
					w32(R, dst, raw)
					lk, la, lb, lraw, lm = 3, a, imm, raw, M32
					ip += len
				end
			end
			return function()
				const v = alu(op, r32(R, dst), imm, M32)
				w32(R, dst, v)
				ip += len
			end
		elseif width == 16 then
			if op == 7 then
				return function()
					const a = r16(R, dst)
					lk, la, lb, lraw, lm = 2, a, imm, a - imm, 0xFFFF
					ip += len
				end
			end
			return function()
				const v = alu(op, r16(R, dst), imm, 0xFFFF)
				w16(R, dst, v)
				ip += len
			end
		end
		if op == 7 then
			return function()
				const a = r8(R, dst)
				lk, la, lb, lraw, lm = 2, a, imm, a - imm, 0xFF
				ip += len
			end
		end
		return function()
			const v = alu(op, r8(R, dst), imm, 0xFF)
			w8(R, dst, v)
			ip += len
		end
	end

	-- reg = alu(reg, [mem])
	local function aluRegMem(op: number, dst: number, width: number, len: number): Op
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		if width == 32 then
			if op == 7 then
				return function()
					const v = rd32(sg, band(r32(R, b) + r32(R, x) * s + d, m))
					const a = r32(R, dst)
					lk, la, lb, lraw, lm = 2, a, v, a - v, M32
					ip += len
				end
			end
			return function()
				const v = rd32(sg, band(r32(R, b) + r32(R, x) * s + d, m))
				const res = alu(op, r32(R, dst), v, M32)
				w32(R, dst, res)
				ip += len
			end
		elseif width == 16 then
			return function()
				const v = rd16(sg, band(r32(R, b) + r32(R, x) * s + d, m))
				const res = alu(op, r16(R, dst), v, 0xFFFF)
				if op ~= 7 then
					w16(R, dst, res)
				end
				ip += len
			end
		end
		return function()
			const v = rd8(sg, band(r32(R, b) + r32(R, x) * s + d, m))
			const res = alu(op, r8(R, dst), v, 0xFF)
			if op ~= 7 then
				w8(R, dst, res)
			end
			ip += len
		end
	end

	-- A read-modify-write on memory computes with the flags as they were and
	-- remembers the new ones only once the store went through, so a write
	-- fault restarts the instruction with its inputs intact.
	local function aluStore(
		op: number,
		sg: number,
		off: number,
		a: number,
		b: number,
		width: number,
		mask: number
	)
		local raw, k
		if op == 0 then
			raw, k = a + b, 1
		elseif op == 5 then
			raw, k = a - b, 2
		elseif op == 4 then
			raw, k = band(a, b), 3
		elseif op == 6 then
			raw, k = bxor(a, b), 3
		elseif op == 1 then
			raw, k = bor(a, b), 3
		elseif op == 2 then
			raw, k = a + b + (if getCF() then 1 else 0), 1
		else
			raw, k = a - b - (if getCF() then 1 else 0), 6
		end
		const v = band(raw, mask)
		if width == 32 then
			wr32(sg, off, v)
		elseif width == 16 then
			wr16(sg, off, v)
		else
			wr8(sg, off, v)
		end
		lk, la, lb, lraw, lm = k, a, b, raw, mask
	end

	-- [mem] = alu([mem], reg); src < 0 means the immediate `imm`
	local function aluMem(op: number, src: number, imm: number, width: number, len: number): Op
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		if width == 32 then
			if op == 7 then
				return function()
					const a = rd32(sg, band(r32(R, b) + r32(R, x) * s + d, m))
					const v = if src < 0 then imm else r32(R, src)
					lk, la, lb, lraw, lm = 2, a, v, a - v, M32
					ip += len
				end
			end
			return function()
				const off = band(r32(R, b) + r32(R, x) * s + d, m)
				const a = rd32(sg, off)
				aluStore(op, sg, off, a, if src < 0 then imm else r32(R, src), 32, M32)
				ip += len
			end
		elseif width == 16 then
			if op == 7 then
				return function()
					const a = rd16(sg, band(r32(R, b) + r32(R, x) * s + d, m))
					const v = if src < 0 then imm else r16(R, src)
					lk, la, lb, lraw, lm = 2, a, v, a - v, 0xFFFF
					ip += len
				end
			end
			return function()
				const off = band(r32(R, b) + r32(R, x) * s + d, m)
				const a = rd16(sg, off)
				aluStore(op, sg, off, a, if src < 0 then imm else r16(R, src), 16, 0xFFFF)
				ip += len
			end
		end
		if op == 7 then
			return function()
				const a = rd8(sg, band(r32(R, b) + r32(R, x) * s + d, m))
				const v = if src < 0 then imm else r8(R, src)
				lk, la, lb, lraw, lm = 2, a, v, a - v, 0xFF
				ip += len
			end
		end
		return function()
			const off = band(r32(R, b) + r32(R, x) * s + d, m)
			const a = rd8(sg, off)
			aluStore(op, sg, off, a, if src < 0 then imm else r8(R, src), 8, 0xFF)
			ip += len
		end
	end

	for op = 0, 7 do
		B[op * 8] = function(start: number): Op?
			modrm()
			const src = reg8(mReg)
			if mMod == 3 then
				return aluRegReg(op, reg8(mRm), src, 8, dp - start)
			end
			return aluMem(op, src, 0, 8, dp - start)
		end
		B[op * 8 + 1] = function(start: number): Op?
			modrm()
			const width = if O32 then 32 else 16
			if mMod == 3 then
				return aluRegReg(op, mRm * 4, mReg * 4, width, dp - start)
			end
			return aluMem(op, mReg * 4, 0, width, dp - start)
		end
		B[op * 8 + 2] = function(start: number): Op?
			modrm()
			const dst = reg8(mReg)
			if mMod == 3 then
				return aluRegReg(op, dst, reg8(mRm), 8, dp - start)
			end
			return aluRegMem(op, dst, 8, dp - start)
		end
		B[op * 8 + 3] = function(start: number): Op?
			modrm()
			const width = if O32 then 32 else 16
			if mMod == 3 then
				return aluRegReg(op, mReg * 4, mRm * 4, width, dp - start)
			end
			return aluRegMem(op, mReg * 4, width, dp - start)
		end
		B[op * 8 + 4] = function(start: number): Op?
			const imm = next8()
			return aluRegImm(op, 0, imm, 8, dp - start)
		end
		B[op * 8 + 5] = function(start: number): Op?
			const imm = nextImm()
			return aluRegImm(op, 0, imm, if O32 then 32 else 16, dp - start)
		end
	end

	local function group1(start: number, op: number): Op?
		modrm()
		const width = if op == 0x80 or op == 0x82 then 8 elseif O32 then 32 else 16
		local imm
		if op == 0x81 then
			imm = nextImm()
		elseif op == 0x83 then
			imm = band(nextS8(), if O32 then M32 else 0xFFFF)
		else
			imm = next8()
		end
		if mMod == 3 then
			const dst = if width == 8 then reg8(mRm) else mRm * 4
			return aluRegImm(mReg, dst, imm, width, dp - start)
		end
		return aluMem(mReg, -1, imm, width, dp - start)
	end
	B[0x80], B[0x81], B[0x82], B[0x83] = group1, group1, group1, group1

	-- TEST
	local function testRegReg(x: number, y: number, width: number, len: number): Op
		if width == 32 then
			return function()
				const a, b = r32(R, x), r32(R, y)
				lk, la, lb, lraw, lm = 3, a, b, band(a, b), M32
				ip += len
			end
		elseif width == 16 then
			return function()
				const a, b = r16(R, x), r16(R, y)
				lk, la, lb, lraw, lm = 3, a, b, band(a, b), 0xFFFF
				ip += len
			end
		end
		return function()
			const a, b = r8(R, x), r8(R, y)
			lk, la, lb, lraw, lm = 3, a, b, band(a, b), 0xFF
			ip += len
		end
	end
	local function testRegImm(x: number, imm: number, width: number, len: number): Op
		const mask = if width == 32 then M32 elseif width == 16 then 0xFFFF else 0xFF
		return function()
			const a = if width == 8 then r8(R, x) elseif width == 32 then r32(R, x) else r16(R, x)
			lk, la, lb, lraw, lm = 3, a, imm, band(a, imm), mask
			ip += len
		end
	end
	local function testMem(src: number, imm: number, width: number, len: number): Op
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			const off = band(r32(R, b) + r32(R, x) * s + d, m)
			local a, v, mask
			if width == 8 then
				a = rd8(sg, off)
				v = if src < 0 then imm else r8(R, src)
				mask = 0xFF
			elseif width == 32 then
				a = rd32(sg, off)
				v = if src < 0 then imm else r32(R, src)
				mask = M32
			else
				a = rd16(sg, off)
				v = if src < 0 then imm else r16(R, src)
				mask = 0xFFFF
			end
			lk, la, lb, lraw, lm = 3, a, v, band(a, v), mask
			ip += len
		end
	end
	B[0x84] = function(start: number): Op?
		modrm()
		const src = reg8(mReg)
		if mMod == 3 then
			return testRegReg(reg8(mRm), src, 8, dp - start)
		end
		return testMem(src, 0, 8, dp - start)
	end
	B[0x85] = function(start: number): Op?
		modrm()
		const width = if O32 then 32 else 16
		if mMod == 3 then
			return testRegReg(mRm * 4, mReg * 4, width, dp - start)
		end
		return testMem(mReg * 4, 0, width, dp - start)
	end
	B[0xA8] = function(start: number): Op?
		const imm = next8()
		return testRegImm(0, imm, 8, dp - start)
	end
	B[0xA9] = function(start: number): Op?
		const imm = nextImm()
		return testRegImm(0, imm, if O32 then 32 else 16, dp - start)
	end

	-- INC/DEC
	local function incReg(reg: number, down: boolean, len: number): Op
		const k = if down then 5 else 4
		const step = if down then -1 else 1
		if O32 then
			return function()
				settleCF()
				const a = r32(R, reg)
				const raw = a + step
				w32(R, reg, band(raw, M32))
				lk, la, lb, lraw, lm = k, a, 1, raw, M32
				ip += len
			end
		end
		return function()
			settleCF()
			const a = r16(R, reg)
			const raw = a + step
			w16(R, reg, band(raw, 0xFFFF))
			lk, la, lb, lraw, lm = k, a, 1, raw, 0xFFFF
			ip += len
		end
	end
	local function incMem(down: boolean, width: number, len: number): Op
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		const k = if down then 5 else 4
		const step = if down then -1 else 1
		return function()
			const off = band(r32(R, b) + r32(R, x) * s + d, m)
			local a, mask
			if width == 32 then
				a, mask = rd32(sg, off), M32
				wr32(sg, off, band(a + step, M32))
			elseif width == 16 then
				a, mask = rd16(sg, off), 0xFFFF
				wr16(sg, off, band(a + step, 0xFFFF))
			else
				a, mask = rd8(sg, off), 0xFF
				wr8(sg, off, band(a + step, 0xFF))
			end
			settleCF()
			lk, la, lb, lraw, lm = k, a, 1, a + step, mask
			ip += len
		end
	end
	for i = 0, 7 do
		const reg = i * 4
		B[0x40 + i] = function(start: number): Op?
			return incReg(reg, false, dp - start)
		end
		B[0x48 + i] = function(start: number): Op?
			return incReg(reg, true, dp - start)
		end
		B[0x50 + i] = function(start: number): Op?
			const len = dp - start
			if O32 then
				return function()
					push32(r32(R, reg))
					ip += len
				end
			end
			return function()
				push16(r16(R, reg))
				ip += len
			end
		end
		B[0x58 + i] = function(start: number): Op?
			const len = dp - start
			if O32 then
				return function()
					const v = top32()
					drop(4)
					w32(R, reg, v)
					ip += len
				end
			end
			return function()
				const v = top16()
				drop(2)
				w16(R, reg, v)
				ip += len
			end
		end
		const byte = reg8(i)
		B[0xB0 + i] = function(start: number): Op?
			const imm = next8()
			const len = dp - start
			return function()
				w8(R, byte, imm)
				ip += len
			end
		end
		B[0xB8 + i] = function(start: number): Op?
			const imm = nextImm()
			const len = dp - start
			if O32 then
				return function()
					w32(R, reg, imm)
					ip += len
				end
			end
			return function()
				w16(R, reg, imm)
				ip += len
			end
		end
	end
	B[0xFE] = function(start: number): Op?
		modrm()
		if mReg > 1 then
			return nil
		end
		const down = mReg == 1
		const len = dp - start
		if mMod ~= 3 then
			return incMem(down, 8, len)
		end
		const reg = reg8(mRm)
		const k = if down then 5 else 4
		const step = if down then -1 else 1
		return function()
			settleCF()
			const a = r8(R, reg)
			const raw = a + step
			w8(R, reg, band(raw, 0xFF))
			lk, la, lb, lraw, lm = k, a, 1, raw, 0xFF
			ip += len
		end
	end

	-- PUSH Sreg and PUSH imm
	local function pushSeg(name: string): Builder
		return function(start: number): Op?
			const len = dp - start
			if O32 then
				return function()
					push32(cpu[name])
					ip += len
				end
			end
			return function()
				push16(cpu[name])
				ip += len
			end
		end
	end
	B[0x06], B[0x0E], B[0x16], B[0x1E] = pushSeg("es"), pushSeg("cs"), pushSeg("ss"), pushSeg("ds")
	B0F[0xA0], B0F[0xA8] = pushSeg("fs"), pushSeg("gs")
	local function pushImm(start: number, op: number): Op?
		const imm = if op == 0x68 then nextImm() else band(nextS8(), if O32 then M32 else 0xFFFF)
		const len = dp - start
		if O32 then
			return function()
				push32(imm)
				ip += len
			end
		end
		return function()
			push16(imm)
			ip += len
		end
	end
	B[0x68], B[0x6A] = pushImm, pushImm

	-- Jcc: `d` is relative to the next instruction.
	local function jcc(cc: number, d: number, len: number): Op
		const taken = len + d
		if cc == 4 then
			return function()
				if if lk ~= 0 then band(lraw, lm) == 0 else band(cpu.flags, 64) ~= 0 then
					ip = band(ip + taken, ipMask)
				else
					ip += len
				end
			end
		elseif cc == 5 then
			return function()
				if if lk ~= 0 then band(lraw, lm) ~= 0 else band(cpu.flags, 64) == 0 then
					ip = band(ip + taken, ipMask)
				else
					ip += len
				end
			end
		elseif cc == 2 or cc == 3 then
			const want = cc == 2
			return function()
				if (if lk == 2 then lraw < 0 else getCF()) == want then
					ip = band(ip + taken, ipMask)
				else
					ip += len
				end
			end
		end
		return function()
			if cond(cc) then
				ip = band(ip + taken, ipMask)
			else
				ip += len
			end
		end
	end
	for cc = 0, 15 do
		B[0x70 + cc] = function(start: number): Op?
			const d = nextS8()
			return jcc(cc, d, dp - start)
		end
		B0F[0x80 + cc] = function(start: number): Op?
			const d = nextRel()
			return jcc(cc, d, dp - start)
		end
		B0F[0x90 + cc] = function(start: number): Op?
			modrm()
			const len = dp - start
			if mMod == 3 then
				const reg = reg8(mRm)
				return function()
					w8(R, reg, if cond(cc) then 1 else 0)
					ip += len
				end
			end
			const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
			return function()
				wr8(sg, band(r32(R, b) + r32(R, x) * s + d, m), if cond(cc) then 1 else 0)
				ip += len
			end
		end
	end

	-- XCHG
	B[0x86] = function(start: number): Op?
		modrm()
		const len = dp - start
		const reg = reg8(mReg)
		if mMod == 3 then
			const rm = reg8(mRm)
			return function()
				const a, b = r8(R, rm), r8(R, reg)
				w8(R, rm, b)
				w8(R, reg, a)
				ip += len
			end
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			const off = band(r32(R, b) + r32(R, x) * s + d, m)
			const v = rd8(sg, off)
			wr8(sg, off, r8(R, reg))
			w8(R, reg, v)
			ip += len
		end
	end
	local function swapRegs(x: number, y: number, len: number): Op
		if O32 then
			return function()
				const a, b = r32(R, x), r32(R, y)
				w32(R, x, b)
				w32(R, y, a)
				ip += len
			end
		end
		return function()
			const a, b = r16(R, x), r16(R, y)
			w16(R, x, b)
			w16(R, y, a)
			ip += len
		end
	end
	B[0x87] = function(start: number): Op?
		modrm()
		const len = dp - start
		const reg = mReg * 4
		if mMod == 3 then
			return swapRegs(mRm * 4, reg, len)
		end
		const wide = O32
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			const off = band(r32(R, b) + r32(R, x) * s + d, m)
			if wide then
				const v = rd32(sg, off)
				wr32(sg, off, r32(R, reg))
				w32(R, reg, v)
			else
				const v = rd16(sg, off)
				wr16(sg, off, r16(R, reg))
				w16(R, reg, v)
			end
			ip += len
		end
	end
	B[0x90] = function(start: number): Op?
		const len = dp - start
		return function()
			ip += len
		end
	end
	for i = 1, 7 do
		B[0x90 + i] = function(start: number): Op?
			return swapRegs(0, i * 4, dp - start)
		end
	end

	-- MOV
	B[0x88] = function(start: number): Op?
		modrm()
		const len = dp - start
		const src = reg8(mReg)
		if mMod == 3 then
			const dst = reg8(mRm)
			return function()
				w8(R, dst, r8(R, src))
				ip += len
			end
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			wr8(sg, band(r32(R, b) + r32(R, x) * s + d, m), r8(R, src))
			ip += len
		end
	end
	local function movRegReg(dst: number, src: number, len: number): Op
		if O32 then
			return function()
				w32(R, dst, r32(R, src))
				ip += len
			end
		end
		return function()
			w16(R, dst, r16(R, src))
			ip += len
		end
	end
	B[0x89] = function(start: number): Op?
		modrm()
		const len = dp - start
		const src = mReg * 4
		if mMod == 3 then
			return movRegReg(mRm * 4, src, len)
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		if O32 then
			return function()
				wr32(sg, band(r32(R, b) + r32(R, x) * s + d, m), r32(R, src))
				ip += len
			end
		end
		return function()
			wr16(sg, band(r32(R, b) + r32(R, x) * s + d, m), r16(R, src))
			ip += len
		end
	end
	B[0x8A] = function(start: number): Op?
		modrm()
		const len = dp - start
		const dst = reg8(mReg)
		if mMod == 3 then
			const src = reg8(mRm)
			return function()
				w8(R, dst, r8(R, src))
				ip += len
			end
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			const v = rd8(sg, band(r32(R, b) + r32(R, x) * s + d, m))
			w8(R, dst, v)
			ip += len
		end
	end
	B[0x8B] = function(start: number): Op?
		modrm()
		const len = dp - start
		const dst = mReg * 4
		if mMod == 3 then
			return movRegReg(dst, mRm * 4, len)
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		if O32 then
			return function()
				const v = rd32(sg, band(r32(R, b) + r32(R, x) * s + d, m))
				w32(R, dst, v)
				ip += len
			end
		end
		return function()
			const v = rd16(sg, band(r32(R, b) + r32(R, x) * s + d, m))
			w16(R, dst, v)
			ip += len
		end
	end
	B[0x8C] = function(start: number): Op?
		modrm()
		if mReg > 5 then
			return nil
		end
		const len = dp - start
		const name = SEG_NAMES[mReg + 1]
		if mMod == 3 then
			const dst = mRm * 4
			const wide = O32
			return function()
				if wide then
					w32(R, dst, cpu[name])
				else
					w16(R, dst, cpu[name])
				end
				ip += len
			end
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			wr16(sg, band(r32(R, b) + r32(R, x) * s + d, m), cpu[name])
			ip += len
		end
	end
	B[0x8D] = function(start: number): Op?
		modrm()
		if mMod == 3 then
			return nil
		end
		const len = dp - start
		const dst = mReg * 4
		const b, x, s, d, m = eB, eX, eS, eD, eM
		if O32 then
			return function()
				w32(R, dst, band(r32(R, b) + r32(R, x) * s + d, m))
				ip += len
			end
		end
		return function()
			w16(R, dst, band(r32(R, b) + r32(R, x) * s + d, 0xFFFF))
			ip += len
		end
	end
	B[0x8F] = function(start: number): Op?
		modrm()
		if mReg ~= 0 or mMod == 3 or eSp then
			return nil
		end
		const len = dp - start
		const wide = O32
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			const off = band(r32(R, b) + r32(R, x) * s + d, m)
			if wide then
				wr32(sg, off, top32())
				drop(4)
			else
				wr16(sg, off, top16())
				drop(2)
			end
			ip += len
		end
	end
	B[0x98] = function(start: number): Op?
		const len = dp - start
		if O32 then
			return function()
				const ax = r16(R, 0)
				w32(R, 0, if ax >= 0x8000 then ax + 0xFFFF0000 else ax)
				ip += len
			end
		end
		return function()
			const al = r8(R, 0)
			w16(R, 0, if al >= 0x80 then al + 0xFF00 else al)
			ip += len
		end
	end
	B[0x99] = function(start: number): Op?
		const len = dp - start
		if O32 then
			return function()
				w32(R, 8, if r32(R, 0) >= 0x80000000 then M32 else 0)
				ip += len
			end
		end
		return function()
			w16(R, 8, if r16(R, 0) >= 0x8000 then 0xFFFF else 0)
			ip += len
		end
	end
	local function movOffset(start: number, op: number): Op?
		const off = if A32 then next32() else next16()
		const len = dp - start
		const sg = if segOverride >= 0 then segOverride else SEG_DS
		const wide = O32
		if op == 0xA0 then
			return function()
				const v = rd8(sg, off)
				w8(R, 0, v)
				ip += len
			end
		elseif op == 0xA1 then
			return function()
				if wide then
					const v = rd32(sg, off)
					w32(R, 0, v)
				else
					const v = rd16(sg, off)
					w16(R, 0, v)
				end
				ip += len
			end
		elseif op == 0xA2 then
			return function()
				wr8(sg, off, r8(R, 0))
				ip += len
			end
		end
		return function()
			if wide then
				wr32(sg, off, r32(R, 0))
			else
				wr16(sg, off, r16(R, 0))
			end
			ip += len
		end
	end
	B[0xA0], B[0xA1], B[0xA2], B[0xA3] = movOffset, movOffset, movOffset, movOffset
	B[0xC6] = function(start: number): Op?
		modrm()
		const imm = next8()
		const len = dp - start
		if mMod == 3 then
			const dst = reg8(mRm)
			return function()
				w8(R, dst, imm)
				ip += len
			end
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			wr8(sg, band(r32(R, b) + r32(R, x) * s + d, m), imm)
			ip += len
		end
	end
	B[0xC7] = function(start: number): Op?
		modrm()
		const imm = nextImm()
		const len = dp - start
		const wide = O32
		if mMod == 3 then
			const dst = mRm * 4
			return function()
				if wide then
					w32(R, dst, imm)
				else
					w16(R, dst, imm)
				end
				ip += len
			end
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		if wide then
			return function()
				wr32(sg, band(r32(R, b) + r32(R, x) * s + d, m), imm)
				ip += len
			end
		end
		return function()
			wr16(sg, band(r32(R, b) + r32(R, x) * s + d, m), imm)
			ip += len
		end
	end

	-- Selector -> what loading it last produced, one table per segment register.
	-- CS goes by the value it was loaded with, whose RPL is the CPL.
	const loadCache: { { [number]: SegLoad } } = { {}, {}, {}, {}, {}, {} }
	const codeLoads, stackLoads = loadCache[2], loadCache[3]

	-- Where ring 0 finds `lin` in plain RAM, or -1 when the access may fault or
	-- needs the CPU's checks. Walks the page tables like the CPU does.
	local function ring0(lin: number, write: boolean): number
		lin = band(lin, M32)
		const linPage = rshift(lin, 12)
		const slot = band(rshift(lin, 9), 0x1FF8)
		if r32(if write then wtS else rtS, slot) == linPage then
			return r32(if write then wtS else rtS, slot + 4) + band(lin, 0xFFF)
		end
		if band(cpu.cr0, 0x80000000) ~= 0 then
			const entry = if cpu.tlb then cpu.tlb[linPage] else nil
			if
				entry == nil
				or entry == 0
				or rshift(entry, 25) ~= cpu.tlbEpoch
				or (write and band(entry, 1) == 0)
			then
				const pdeAt = band(cpu.cr3, 0xFFFFF000) + rshift(lin, 22) * 4
				const pde = if pdeAt < mem.size then r32(MEM, pdeAt) else 0
				if band(pde, 0x81) ~= 1 then
					return -1
				end
				const pteAt = band(pde, 0xFFFFF000) + band(linPage, 0x3FF) * 4
				const pte = if pteAt < mem.size then r32(MEM, pteAt) else 0
				if band(pte, 1) == 0 or (write and band(pde, pte, 2) == 0) then
					return -1
				end
				cpu:translatePage(lin, write, false)
				checkTlb()
			end
		end
		const rt, wt, ct = RT, WT, CT
		RT = rtS
		WT = wtS
		CT = ctS
		remember(lin, write)
		RT = rt
		WT = wt
		CT = ct
		const t = if not write then rtS elseif r32(wtS, slot) == linPage then wtS else ctS
		return if r32(t, slot) == linPage then r32(t, slot + 4) + band(lin, 0xFFF) else -1
	end

	-- The entry for `selector` while its descriptor's bytes stand.
	local function known(loads: { [number]: SegLoad }, selector: number): SegLoad?
		const c = loads[selector]
		if c == nil then
			return nil
		end
		const inLdt = band(selector, 4) ~= 0
		const last = bor(selector, 7)
		const addr = (if inLdt then cpu.ldtrBase else cpu.gdtr.base) + last - 7
		if c.addr ~= addr or last > (if inLdt then cpu.ldtrLimit else cpu.gdtr.limit) then
			return nil
		end
		const slot = band(rshift(addr, 9), 0x1FF8)
		const phys = if r32(rtS, slot) == rshift(addr + 7, 12)
			then r32(rtS, slot + 4) + band(addr, 0xFFF)
			elseif band(addr, 0xFFF) <= 0xFF8 then ring0(addr, false)
			else -1
		return if phys >= 0
				and r32(MEM, phys) == c.raw0
				and r32(MEM, phys + 4) == c.raw4
			then c
			else nil
	end

	-- Remember what segment register `at` holds, if the descriptor still says so.
	-- Only a look: a descriptor whose page the CPU has not walked to stays
	-- unread, or that page would get an Accessed bit the guest did not cause.
	local function keep(at: number)
		const name = SEG_NAMES[at / 24 + 1]
		const selector = cpu[name]
		const loads = loadCache[at / 24 + 1]
		if
			band(selector, 0xFFFC) == 0
			or cpu.segSel[name] ~= selector
			or cpu.segGen ~= seenSeg
			or band(cpu.cr0, 1) == 0
			or band(cpu.flags, 0x20000) ~= 0
		then
			return
		end
		const addr = band(
			(if band(selector, 4) ~= 0 then cpu.ldtrBase else cpu.gdtr.base)
				+ band(selector, 0xFFF8),
			M32
		)
		if band(cpu.cr0, 0x80000000) ~= 0 then
			const entry = if cpu.tlb then cpu.tlb[rshift(addr, 12)] else nil
			if entry == nil or entry == 0 or rshift(entry, 25) ~= cpu.tlbEpoch then
				return
			end
		end
		if known(loads, selector) then
			return
		end
		const access, flags = cpu.segAccess[name], cpu.segFlags[name]
		if
			at == SEG_CS
			and band(access, 0x04) == 0
			and band(rshift(access, 5), 3) ~= band(selector, 3)
		then
			return
		end
		const phys = ring0(addr, false)
		if phys < 0 or band(addr, 0xFFF) > 0xFF8 then
			return
		end
		const raw0, raw4 = r32(MEM, phys), r32(MEM, phys + 4)
		local limit = bor(band(raw0, 0xFFFF), band(raw4, 0xF0000))
		if band(raw4, 0x800000) ~= 0 then
			limit = limit * 4096 + 0xFFF
		end
		if
			band(rshift(raw4, 8), 0xFFFF) ~= bor(access, lshift(flags, 8))
			or bor(rshift(raw0, 16), lshift(band(raw4, 0xFF), 16), band(raw4, 0xFF000000)) ~= cpu.segBase[name]
			or limit ~= cpu.segLimit[name]
		then
			return
		end
		loads[selector] = {
			addr = addr,
			raw0 = raw0,
			raw4 = raw4,
			base = cpu.segBase[name],
			limit = limit,
			access = access,
			flags = flags,
			low = rf64(S, at + 8),
			high = rf64(S, at + 16),
		}
	end

	-- Load a data segment register (record `at`, not CS). False when the selector
	-- raised a fault that the guest now handles: the instruction is over. The
	-- caller of an SS load starts the interrupt shadow (see stackLoaded).
	local function setSeg(at: number, selector: number): boolean
		const real = band(cpu.cr0, 1) == 0
		if real or band(cpu.flags, 0x20000) ~= 0 then
			-- A field with a constant name costs a tenth of one with a computed name.
			if at == SEG_DS then
				cpu.ds = selector
				cpu.segSel.ds = selector
				cpu.segBase.ds = selector * 16
				cpu.segLimit.ds = 0xFFFF
				cpu.segAccess.ds = 0x93
				cpu.segFlags.ds = 0
			elseif at == 0 then
				cpu.es = selector
				cpu.segSel.es = selector
				cpu.segBase.es = selector * 16
				cpu.segLimit.es = 0xFFFF
				cpu.segAccess.es = 0x93
				cpu.segFlags.es = 0
			elseif at == SEG_SS then
				cpu.ss = selector
				cpu.segSel.ss = selector
				cpu.segBase.ss = selector * 16
				cpu.segLimit.ss = 0xFFFF
				cpu.segAccess.ss = 0x93
				cpu.segFlags.ss = 0
			elseif at == 96 then
				cpu.fs = selector
				cpu.segSel.fs = selector
				cpu.segBase.fs = selector * 16
				cpu.segLimit.fs = 0xFFFF
				cpu.segAccess.fs = 0x93
				cpu.segFlags.fs = 0
			else
				cpu.gs = selector
				cpu.segSel.gs = selector
				cpu.segBase.gs = selector * 16
				cpu.segLimit.gs = 0xFFFF
				cpu.segAccess.gs = 0x93
				cpu.segFlags.gs = 0
			end
			wf64(S, at, selector * 16)
			wf64(S, at + 8, 0)
			wf64(S, at + 16, if real then math.huge else 0xFFFF)
			if at == SEG_SS then
				sp32 = false
			end
			return true
		end
		-- 16-bit code reloads the same few selectors all the time. What a
		-- selector loads depends only on its descriptor, so while those 8 bytes
		-- are the ones seen last time the parsed copy is still right.
		const inLdt = band(selector, 4) ~= 0
		const last = bor(selector, 7)
		const addr = (if inLdt then cpu.ldtrBase else cpu.gdtr.base) + last - 7
		const slot = band(rshift(addr, 9), 0x1FF8)
		const loads = loadCache[at / 24 + 1]
		const c = loads[selector]
		if
			c
			and c.addr == addr
			and last <= (if inLdt then cpu.ldtrLimit else cpu.gdtr.limit)
			and r32(rtS, slot) == rshift(addr + 7, 12)
		then
			const phys = r32(rtS, slot + 4) + band(addr, 0xFFF)
			if r32(MEM, phys) == c.raw0 and r32(MEM, phys + 4) == c.raw4 then
				if at == SEG_DS then
					cpu.ds = selector
					cpu.segSel.ds = selector
					cpu.segBase.ds = c.base
					cpu.segLimit.ds = c.limit
					cpu.segAccess.ds = c.access
					cpu.segFlags.ds = c.flags
				elseif at == 0 then
					cpu.es = selector
					cpu.segSel.es = selector
					cpu.segBase.es = c.base
					cpu.segLimit.es = c.limit
					cpu.segAccess.es = c.access
					cpu.segFlags.es = c.flags
				elseif at == SEG_SS then
					cpu.ss = selector
					cpu.segSel.ss = selector
					cpu.segBase.ss = c.base
					cpu.segLimit.ss = c.limit
					cpu.segAccess.ss = c.access
					cpu.segFlags.ss = c.flags
				elseif at == 96 then
					cpu.fs = selector
					cpu.segSel.fs = selector
					cpu.segBase.fs = c.base
					cpu.segLimit.fs = c.limit
					cpu.segAccess.fs = c.access
					cpu.segFlags.fs = c.flags
				else
					cpu.gs = selector
					cpu.segSel.gs = selector
					cpu.segBase.gs = c.base
					cpu.segLimit.gs = c.limit
					cpu.segAccess.gs = c.access
					cpu.segFlags.gs = c.flags
				end
				cpu.segGen += 1
				seenSeg = cpu.segGen
				wf64(S, at, c.base)
				wf64(S, at + 8, c.low)
				wf64(S, at + 16, c.high)
				if at == SEG_SS then
					sp32 = band(c.flags, 0x40) ~= 0
				end
				return true
			end
		end
		settle()
		const name = SEG_NAMES[at / 24 + 1]
		if not cpu:loadSeg(name, selector) then
			refresh()
			return false
		end
		seenSeg = cpu.segGen
		loadRecord(at, name, false)
		if at == SEG_SS then
			sp32 = band(cpu.segFlags.ss, 0x40) ~= 0
		end
		checkTlb()
		keep(at)
		return true
	end
	-- MOV SS, POP SS and LSS hold off interrupts for one instruction.
	local function stackLoaded()
		cpu.irqDelay = 1
		cpu.ip = ip
		after()
	end
	B[0x8E] = function(start: number): Op?
		modrm()
		if mReg == 1 or mReg > 5 then
			return nil
		end
		const len = dp - start
		const at = mReg * 24
		const isReg = mMod == 3
		const src = mRm * 4
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			const v = if isReg
				then r16(R, src)
				else rd16(sg, band(r32(R, b) + r32(R, x) * s + d, m))
			if setSeg(at, v) then
				ip += len
				if at == SEG_SS then
					stackLoaded()
				end
			end
		end
	end
	local function popSeg(at: number): Builder
		return function(start: number): Op?
			const len = dp - start
			const wide = O32
			return function()
				const v = if wide then band(top32(), 0xFFFF) else top16()
				if setSeg(at, v) then
					drop(if wide then 4 else 2)
					ip += len
				end
			end
		end
	end
	B[0x07], B[0x1F], B0F[0xA1], B0F[0xA9] = popSeg(0), popSeg(72), popSeg(96), popSeg(120)
	B[0x17] = function(start: number): Op?
		const len = dp - start
		const size = if O32 then 4 else 2
		return function()
			const v = if size == 4 then band(top32(), 0xFFFF) else top16()
			const old = sp32
			if setSeg(SEG_SS, v) then
				-- The pop happened on the old stack.
				const new = sp32
				sp32 = old
				drop(size)
				sp32 = new
				ip += len
				stackLoaded()
			end
		end
	end
	-- A far pointer that leaves its segment faults before any of it is read.
	local function checkPointer(seg: number, off: number, wide: boolean)
		const size = if wide then 6 else 4
		if off + size - 1 > rf64(S, seg + 16) or off < rf64(S, seg + 8) then
			settle()
			cpu:linear(SEG_NAMES[seg / 24 + 1], off, size)
			if cpu.segGen ~= seenSeg then
				loadSegs()
			end
		end
	end
	local function farPointer(at: number): Builder
		return function(start: number): Op?
			modrm()
			if mMod == 3 then
				return nil
			end
			const len = dp - start
			const wide = O32
			const dst = mReg * 4
			const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
			return function()
				const off = band(r32(R, b) + r32(R, x) * s + d, m)
				checkPointer(sg, off, wide)
				const v = if wide then rd32(sg, off) else rd16(sg, off)
				-- The register is written last, so a bad selector can restart.
				if setSeg(at, rd16(sg, off + (if wide then 4 else 2))) then
					if wide then
						w32(R, dst, v)
					else
						w16(R, dst, v)
					end
					ip += len
					if at == SEG_SS then
						stackLoaded()
					end
				end
			end
		end
	end
	B[0xC4], B[0xC5], B0F[0xB2], B0F[0xB4], B0F[0xB5] =
		farPointer(0), farPointer(72), farPointer(SEG_SS), farPointer(96), farPointer(120)

	local monitorTrap: () -> ()

	-- PUSHF and CLI. V86 code below IOPL 3 traps on them, ring 3 code on CLI.
	B[0x9C] = function(start: number): Op?
		const len = dp - start
		const wide = O32
		return function()
			if lk ~= 0 then
				syncFlags()
			end
			const f = cpu.flags
			if band(f, 0x20000) ~= 0 and band(f, 0x3000) ~= 0x3000 then
				monitorTrap()
				return
			end
			if wide then
				push32(bor(band(f, 0xFFFCFFFF), 2))
			else
				push16(band(f, 0xFFFF))
			end
			ip += len
		end
	end
	B[0xFA] = function(start: number): Op?
		const len = dp - start
		return function()
			const f = cpu.flags
			if band(cpu.cr0, 1) ~= 0 and band(f, 0x3000) ~= 0x3000 then
				if band(f, 0x20000) ~= 0 or band(cpu.cs, 3) > band(rshift(f, 12), 3) then
					monitorTrap()
					return
				end
			end
			cpu.flags = band(f, 0xFFFFFDFF)
			ip += len
		end
	end

	-- PUSHA/POPA. ESP is committed last, which is where the interpreter rewinds
	-- it to when one of the accesses faults; registers already popped stay.
	B[0x60] = function(start: number): Op?
		const len = dp - start
		const size = if O32 then 4 else 2
		return function()
			const mask = if sp32 then M32 else 0xFFFF
			const sp = if sp32 then r32(R, SP_OFF) else r16(R, SP_OFF)
			for i = 0, 7 do
				const at = band(sp - size * (i + 1), mask)
				if size == 4 then
					wr32(SEG_SS, at, r32(R, i * 4))
				else
					wr16(SEG_SS, at, r16(R, i * 4))
				end
			end
			if sp32 then
				w32(R, SP_OFF, band(sp - size * 8, M32))
			else
				w16(R, SP_OFF, band(sp - size * 8, 0xFFFF))
			end
			ip += len
		end
	end
	B[0x61] = function(start: number): Op?
		const len = dp - start
		const size = if O32 then 4 else 2
		return function()
			const mask = if sp32 then M32 else 0xFFFF
			const sp = if sp32 then r32(R, SP_OFF) else r16(R, SP_OFF)
			for i = 7, 0, -1 do
				const at = band(sp + size * (7 - i), mask)
				const v = if size == 4 then rd32(SEG_SS, at) else rd16(SEG_SS, at)
				if i ~= 4 then
					if size == 4 then
						w32(R, i * 4, v)
					else
						w16(R, i * 4, v)
					end
				end
			end
			if sp32 then
				w32(R, SP_OFF, band(sp + size * 8, M32))
			else
				w16(R, SP_OFF, band(sp + size * 8, 0xFFFF))
			end
			ip += len
		end
	end

	-- ENTER without nesting.
	B[0xC8] = function(start: number): Op?
		const size = next16()
		if band(next8(), 0x1F) ~= 0 then
			return nil
		end
		const len = dp - start
		const wide = O32
		return function()
			if wide then
				push32(r32(R, 20))
			else
				push16(r16(R, 20))
			end
			const frame = if sp32 then r32(R, SP_OFF) else r16(R, SP_OFF)
			if wide then
				w32(R, 20, frame)
			else
				w16(R, 20, frame)
			end
			if sp32 then
				w32(R, SP_OFF, band(frame - size, M32))
			else
				w16(R, SP_OFF, band(frame - size, 0xFFFF))
			end
			ip += len
		end
	end

	-- POPF and STI. Setting IF starts an interrupt shadow, setting TF ends the
	-- run; V86 code below IOPL 3 traps (POPF) and so does CPL > IOPL (STI).
	B[0x9D] = function(start: number): Op?
		const len = dp - start
		const wide = O32
		return function()
			if lk ~= 0 then
				syncFlags()
			end
			const f = cpu.flags
			const pe = band(cpu.cr0, 1) ~= 0
			const vm = pe and band(f, 0x20000) ~= 0
			if vm and band(f, 0x3000) ~= 0x3000 then
				monitorTrap()
				return
			end
			local v
			if wide then
				v = bor(band(top32(), 0xFFE4FFFF), band(f, 0x1B0000))
			else
				v = bor(band(f, 0xFFFF0000), top16())
			end
			if vm then
				v = bor(band(v, 0xFFE5CFFF), band(f, 0x1A3000))
			elseif pe then
				const cpl = band(cpu.cs, 3)
				if cpl > 0 then
					v = bor(band(v, 0xFFFFCFFF), band(f, 0x3000))
				end
				if cpl > band(rshift(f, 12), 3) then
					v = bor(band(v, 0xFFFFFDFF), band(f, 0x200))
				end
			end
			drop(if wide then 4 else 2)
			v = bor(band(v, cpu.flagMask), cpu.fixedFlags)
			cpu.flags = v
			ip += len
			const enabled = band(f, 0x200) == 0 and band(v, 0x200) ~= 0
			if enabled then
				cpu.irqDelay = 1
			end
			if enabled or band(v, 0x100) ~= 0 then
				cpu.ip = ip
				after()
			end
		end
	end
	B[0xFB] = function(start: number): Op?
		const len = dp - start
		return function()
			const f = cpu.flags
			if band(cpu.cr0, 1) ~= 0 and band(f, 0x3000) ~= 0x3000 then
				if band(f, 0x20000) ~= 0 or band(cpu.cs, 3) > band(rshift(f, 12), 3) then
					monitorTrap()
					return
				end
			end
			cpu.flags = bor(f, 0x200)
			cpu.irqDelay = 1
			ip += len
			cpu.ip = ip
			after()
		end
	end

	-- IN/OUT where IOPL allows them (no I/O bitmap). The device may raise an
	-- interrupt or reset the machine, so the run picks up from the CPU after; the
	-- display's ports do neither.
	local function portIO(start: number, op: number): Op?
		const fixed = if op < 0xE8 then next8() else -1
		const len = dp - start
		const size = if band(op, 1) == 0 then 1 elseif O32 then 4 else 2
		const input = band(op, 2) == 0
		return function()
			const f = cpu.flags
			const port = if fixed >= 0 then fixed else r16(R, 8)
			if
				band(cpu.cr0, 1) ~= 0
				and (band(f, 0x20000) ~= 0 or band(cpu.cs, 3) > band(rshift(f, 12), 3))
			then
				settle()
				if not cpu:ioAllowed(port, size) then
					slow() -- #GP
					return
				end
				checkTlb() -- the walk to the bitmap may have started to track a page table
			end
			const io = cpu.io
			const display = port >= 0x3C0 and port <= 0x3D9
			if not display then
				enter(ip + len)
			end
			if input then
				if size == 1 then
					w8(R, 0, io.in8(port))
				elseif size == 2 then
					const read16 = io.in16 :: ((p: number) -> number)?
					if read16 then
						w16(R, 0, read16(port))
					else
						w16(R, 0, bor(io.in8(port), lshift(io.in8(band(port + 1, 0xFFFF)), 8)))
					end
				else
					const read32 = io.in32 :: ((p: number) -> number)?
					if read32 then
						w32(R, 0, read32(port))
					else
						local v = 0
						for i = 0, 3 do
							v += lshift(io.in8(band(port + i, 0xFFFF)), i * 8)
						end
						w32(R, 0, v)
					end
				end
			elseif size == 1 then
				io.out8(port, r8(R, 0))
			elseif size == 2 then
				const v = r16(R, 0)
				const write16 = io.out16 :: ((p: number, v: number) -> ())?
				if write16 then
					write16(port, v)
				else
					io.out8(port, band(v, 0xFF))
					io.out8(band(port + 1, 0xFFFF), rshift(v, 8))
				end
			else
				const v = r32(R, 0)
				const write32 = io.out32 :: ((p: number, v: number) -> ())?
				if write32 then
					write32(port, v)
				else
					for i = 0, 3 do
						io.out8(band(port + i, 0xFFFF), band(rshift(v, i * 8), 0xFF))
					end
				end
			end
			if display then
				ip += len
			else
				leave()
			end
		end
	end
	for op = 0xE4, 0xE7 do
		B[op] = portIO
		B[op + 8] = portIO
	end

	-- Far transfers and IRET that stay in their privilege level. A ring change,
	-- a gate or a selector not seen before takes the interpreter's checks.
	local function realCs(selector: number, target: number)
		cpu.cs = selector
		cpu.segSel.cs = selector
		cpu.segBase.cs = selector * 16
		cpu.segLimit.cs = 0xFFFF
		cpu.segAccess.cs = 0x9B
		cpu.segFlags.cs = 0
		const current = cpu.segGen == seenSeg
		cpu.segGen += 1
		ip = target
		if not current or (target == 0xFFF0 and selector == 0xF000) then
			cpu.ip = target
			after()
			return
		end
		-- Only CS changed, so the other segment records stand.
		seenSeg = cpu.segGen
		wf64(S, SEG_CS, selector * 16)
		wf64(S, SEG_CS + 8, 0)
		wf64(S, SEG_CS + 16, if band(cpu.cr0, 1) == 0 then math.huge else 0xFFFF)
		csLimit = 0xFFFF
		ipMask = 0xFFFF
		lo, hi = 1, 0
	end
	local function selectorsArePlain(): boolean -- real mode or V86
		return band(cpu.cr0, 1) == 0 or band(cpu.flags, 0x20000) ~= 0
	end

	-- The interpreter does the transfer and leaves the new CS and SS to remember.
	-- Ring 0's own are kept first: interrupts will come back to them.
	local function slowFar()
		if band(cpu.cs, 3) == 0 then
			keep(SEG_CS)
			keep(SEG_SS)
		end
		slow()
		keep(SEG_CS)
		keep(SEG_SS)
	end
	local function loadCode(c: SegLoad, selector: number, target: number)
		cpu.cs = selector
		cpu.segSel.cs = selector
		cpu.segBase.cs = c.base
		cpu.segLimit.cs = c.limit
		cpu.segAccess.cs = c.access
		cpu.segFlags.cs = c.flags
		cpu.segGen += 1
		seenSeg = cpu.segGen
		wf64(S, SEG_CS, c.base)
		wf64(S, SEG_CS + 8, c.low)
		wf64(S, SEG_CS + 16, c.high)
		csLimit = c.limit
		ipMask = if band(c.flags, 0x40) ~= 0 then M32 else 0xFFFF
		lo, hi = 1, 0
		ip = target
	end
	-- SP is committed after both stores, so a page fault can restart the call.
	local function pushReturn(wide: boolean, target: number)
		const size = if wide then 4 else 2
		const mask = if sp32 then M32 else 0xFFFF
		const sp = if sp32 then r32(R, SP_OFF) else r16(R, SP_OFF)
		const top = band(sp - size * 2, mask)
		if wide then
			wr32(SEG_SS, band(sp - size, mask), cpu.cs)
			wr32(SEG_SS, top, target)
		else
			wr16(SEG_SS, band(sp - size, mask), cpu.cs)
			wr16(SEG_SS, top, band(target, 0xFFFF))
		end
		if sp32 then
			w32(R, SP_OFF, top)
		else
			w16(R, SP_OFF, top)
		end
	end
	local function farTransfer(
		selector: number,
		target: number,
		call: boolean,
		wide: boolean,
		len: number
	)
		if selectorsArePlain() then
			if call then
				pushReturn(wide, ip + len)
			end
			realCs(selector, target)
			return
		end
		const cs = bor(band(selector, 0xFFFC), band(cpu.cs, 3))
		const c = known(codeLoads, cs)
		if c == nil then
			slowFar()
			return
		end
		if call then
			pushReturn(wide, ip + len)
		end
		loadCode(c, cs, target)
	end
	local function nullSeg(at: number)
		const name = SEG_NAMES[at / 24 + 1]
		cpu[name] = 0
		cpu.segSel[name] = 0
		cpu.segBase[name] = 0
		cpu.segLimit[name] = -1
		cpu.segAccess[name] = 0
		cpu.segFlags[name] = 0
		wf64(S, at, 0)
		wf64(S, at + 8, 0)
		wf64(S, at + 16, -1)
	end

	-- Deliver interrupt `vector` through a 32-bit gate to ring 0, as
	-- Cpu.pmInterrupt does. False when that has to do it; nothing changed then.
	local function deliver(
		vector: number,
		code: number?,
		software: boolean,
		nextIp: number
	): boolean
		if lk ~= 0 then
			syncFlags()
		end
		const f = cpu.flags
		const idtr = cpu.idtr
		const gate = idtr.base + vector * 8
		if
			vector * 8 + 7 > idtr.limit
			or band(gate, 0xFFF) > 0xFF8
			or band(f, 0x100) ~= 0
			or rawget(cpu, "interrupt") ~= nil -- a debug tool listens
		then
			return false
		end
		const at = ring0(gate, false)
		if at < 0 then
			return false
		end
		const low, high = r32(MEM, at), r32(MEM, at + 4)
		if band(high, 0x9E00) ~= 0x8E00 then
			return false -- not a present 32-bit interrupt (E) or trap (F) gate
		end
		const vm = band(f, 0x20000) ~= 0
		const cpl = if vm then 3 else band(cpu.cs, 3)
		if software and band(rshift(high, 13), 3) < cpl then
			-- INT n that ring 0 keeps for itself: #GP on the gate.
			if not deliver(13, vector * 8 + 2, false, ip) then
				return false
			end
			cpu.intCounts[vector] = (cpu.intCounts[vector] or 0) + 1
			return true
		end
		const selector = rshift(low, 16)
		const c = known(codeLoads, selector)
		if c == nil or band(selector, 3) ~= 0 or band(c.access, 0x64) ~= 0 then
			return false
		end

		local size = if vm then 36 elseif cpl > 0 then 20 else 12
		if code then
			size += 4
		end
		const oldSp = if sp32 then r32(R, SP_OFF) else r16(R, SP_OFF)
		local sp, base = oldSp - size, rf64(S, SEG_SS)
		local ss: SegLoad? = nil
		local newSs = 0
		if cpl > 0 then
			const tss = cpu.trBase + 4 -- ESP0, SS0
			if cpu.tr == 0 or not cpu.tr32 or cpu.trLimit < 11 or band(tss, 0xFFF) > 0xFF8 then
				return false
			end
			const phys = ring0(tss, false)
			if phys < 0 then
				return false
			end
			newSs = r16(MEM, phys + 4)
			ss = known(stackLoads, newSs)
			if ss == nil or band(ss.flags, 0x40) == 0 then
				return false
			end
			sp, base = r32(MEM, phys) - size, ss.base
		elseif not sp32 or sp < rf64(S, SEG_SS + 8) or oldSp - 1 > rf64(S, SEG_SS + 16) then
			return false
		end
		const lin = band(base + sp, M32)
		if sp < 0 or band(lin, 0xFFF) + size > 0x1000 then
			return false
		end
		local to = ring0(lin, true)
		if to < 0 then
			return false
		end
		if frames[rshift(to, 12)] then
			dropCode(to, size)
		end
		if code then
			w32(MEM, to, code)
			to += 4
		end
		w32(MEM, to, nextIp)
		w32(MEM, to + 4, cpu.cs)
		w32(MEM, to + 8, f)
		if cpl > 0 then
			w32(MEM, to + 12, oldSp)
			w32(MEM, to + 16, cpu.ss)
		end
		if vm then
			w32(MEM, to + 20, cpu.es)
			w32(MEM, to + 24, cpu.ds)
			w32(MEM, to + 28, cpu.fs)
			w32(MEM, to + 32, cpu.gs)
		end

		cpu.intCounts[vector] = (cpu.intCounts[vector] or 0) + 1
		cpu.faultIP = nil
		cpu.faultCS = nil
		-- VM, NT, RF and TF go; an interrupt gate masks interrupts too.
		cpu.flags = band(f, if band(high, 0x100) == 0 then 0xFFFCBCFF else 0xFFFCBEFF)
		if ss then
			RT = rtS
			WT = wtS
			CT = ctS
			setSeg(SEG_SS, newSs)
		end
		w32(R, SP_OFF, sp)
		if vm then
			nullSeg(0)
			nullSeg(SEG_DS)
			nullSeg(96)
			nullSeg(120)
		end
		loadCode(c, selector, bor(band(high, 0xFFFF0000), band(low, 0xFFFF)))
		if band(cpu.flags, 0x200) ~= 0 then
			pending()
		end
		return true
	end

	-- PUSHF, POPF, IRET, CLI and STI below IOPL: #GP(0), which the V86 monitor
	-- acts on.
	function monitorTrap()
		if not deliver(13, 0, false, ip) then
			slowFar()
		end
	end

	-- What a far return finds `at` slots above the stack pointer.
	local function stackSlot(at: number, wide: boolean): number
		const sp = if sp32 then r32(R, SP_OFF) else r16(R, SP_OFF)
		const mask = if sp32 then M32 else 0xFFFF
		return if wide
			then rd32(SEG_SS, band(sp + at * 4, mask))
			else rd16(SEG_SS, band(sp + at * 2, mask))
	end
	-- Ring 0 returns to CS `selector` (loaded as `c`) of ring 3, whose ESP and SS
	-- are `at` slots up. False, with nothing changed, if SS is not known.
	local function outward(c: SegLoad, selector: number, target: number, at: number): boolean
		if band(cpu.cs, 3) ~= 0 or band(selector, 3) ~= 3 then
			return false
		end
		const sp = stackSlot(at, true)
		const ss = band(stackSlot(at + 1, true), 0xFFFF)
		if known(stackLoads, ss) == nil then
			return false
		end
		setSeg(SEG_SS, ss)
		w32(R, SP_OFF, sp)
		loadCode(c, selector, target)
		RT = rtU
		WT = wtU
		CT = ctU
		return true
	end
	local function farCall(start: number, op: number): Op?
		const target = nextImm()
		const selector = next16()
		const len = dp - start
		const wide = O32
		const call = op == 0x9A
		return function()
			farTransfer(selector, target, call, wide, len)
		end
	end
	B[0x9A], B[0xEA] = farCall, farCall
	local function retf(_start: number, op: number): Op?
		const extra = if op == 0xCA then next16() else 0
		const wide = O32
		return function()
			const target = stackSlot(0, wide)
			const selector = band(stackSlot(1, wide), 0xFFFF)
			if selectorsArePlain() then
				drop((if wide then 8 else 4) + extra)
				realCs(selector, target)
				return
			end
			const c = known(codeLoads, selector)
			if c and band(bxor(selector, cpu.cs), 3) == 0 then
				drop((if wide then 8 else 4) + extra)
				loadCode(c, selector, target)
			elseif c == nil or not wide or extra ~= 0 or not outward(c, selector, target, 2) then
				slowFar()
			end
		end
	end
	B[0xCA], B[0xCB] = retf, retf
	B[0xCF] = function(_start: number): Op?
		const wide = O32
		return function()
			if lk ~= 0 then
				syncFlags()
			end
			const f = cpu.flags
			const plain = selectorsArePlain()
			const vm = plain and band(cpu.cr0, 1) ~= 0
			if vm and band(f, 0x3000) ~= 0x3000 then
				monitorTrap()
				return
			elseif not plain and band(f, 0x4000) ~= 0 then
				slow() -- returns to another task
				return
			end
			const target = stackSlot(0, wide)
			const selector = band(stackSlot(1, wide), 0xFFFF)
			local v = stackSlot(2, wide)
			if not wide then
				v = bor(band(f, 0xFFFF0000), v)
			elseif band(v, 0x20000) ~= 0 and not vm then
				if plain or band(cpu.cs, 3) ~= 0 then
					slow()
					return
				end
				-- Ring 0 returns to V86 code.
				const sp, ss = stackSlot(3, true), stackSlot(4, true)
				const es, ds = stackSlot(5, true), stackSlot(6, true)
				const fs, gs = stackSlot(7, true), stackSlot(8, true)
				keep(SEG_CS)
				keep(SEG_SS)
				cpu.flags = bor(band(v, cpu.flagMask), cpu.fixedFlags)
				setSeg(0, band(es, 0xFFFF))
				setSeg(SEG_DS, band(ds, 0xFFFF))
				setSeg(96, band(fs, 0xFFFF))
				setSeg(120, band(gs, 0xFFFF))
				setSeg(SEG_SS, band(ss, 0xFFFF))
				w32(R, SP_OFF, sp)
				if band(f, 0x200) == 0 and band(v, 0x200) ~= 0 then
					cpu.irqDelay = 1
				end
				realCs(selector, target)
				cpu.ip = ip
				after()
				return
			end
			local c: SegLoad? = nil
			if vm then
				v = bor(band(v, 0xFFE5CFFF), band(f, 0x1A3000))
			elseif not plain then
				const cpl = band(cpu.cs, 3)
				c = known(codeLoads, selector)
				if c == nil or band(selector, 3) < cpl then
					slowFar()
					return
				elseif band(selector, 3) > cpl then
					if not wide or not outward(c, selector, target, 3) then
						slowFar()
						return
					end
					cpu.flags = bor(band(v, cpu.flagMask), cpu.fixedFlags)
					if band(f, 0x200) == 0 and band(v, 0x200) ~= 0 then
						cpu.irqDelay = 1
					end
					cpu.ip = ip
					after()
					return
				end
				if cpl > 0 then
					v = bor(band(v, 0xFFFFCFFF), band(f, 0x3000))
				end
				if cpl > band(rshift(f, 12), 3) then
					v = bor(band(v, 0xFFFFFDFF), band(f, 0x200))
				end
			end
			drop(if wide then 12 else 6)
			v = bor(band(v, cpu.flagMask), cpu.fixedFlags)
			cpu.flags = v
			if band(f, 0x200) == 0 and band(v, 0x200) ~= 0 then
				cpu.irqDelay = 1
			end
			if c then
				loadCode(c, selector, target)
			else
				realCs(selector, target)
			end
			cpu.ip = ip
			after() -- the flags may let an interrupt in or start single steps
		end
	end
	B[0xCD] = function(start: number): Op?
		const vector = next8()
		const len = dp - start
		return function()
			if band(cpu.cr0, 1) ~= 0 then
				if band(cpu.flags, 0x23000) ~= 0x23000 and band(cpu.flags, 0x20000) ~= 0 then
					monitorTrap()
				elseif not deliver(vector, nil, true, band(ip + len, ipMask)) then
					slowFar()
				end
				return
			end
			const target, selector = r16(MEM, vector * 4), r16(MEM, vector * 4 + 2)
			if cpu.defaultInts[vector] == nil and bor(target, selector) ~= 0 and vector ~= 0x19 then
				if lk ~= 0 then
					syncFlags()
				end
				const flags = cpu.flags
				push16(band(flags, 0xFFFF))
				push16(cpu.cs)
				push16(band(ip + len, 0xFFFF))
				cpu.flags = bor(band(flags, 0xFFFFFCFF), 2)
				cpu.faultIP = nil
				cpu.faultCS = nil
				cpu.intCounts[vector] = (cpu.intCounts[vector] or 0) + 1
				realCs(selector, target)
				return
			end
			enter(ip + len)
			cpu.faultIP = nil
			cpu.faultCS = nil
			cpu:interrupt(vector, nil, true)
			if vector == 0x19 then
				lim = n -- the machine loop resets the disks
			end
			leave()
		end
	end

	-- BT/BTS/BTR/BTC. A register bit offset reaches past a memory operand.
	local function bitTest(start: number, op: number): Op?
		modrm()
		local kind, imm = 0, -1
		if op == 0xBA then
			if mReg < 4 then
				return nil
			end
			kind = mReg - 4
			imm = next8()
		else
			kind = rshift(op - 0xA3, 3)
		end
		const len = dp - start
		const width = if O32 then 32 else 16
		const src = mReg * 4
		const reg = mRm * 4
		const isReg = mMod == 3
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			local index
			local raw = 0
			if imm >= 0 then
				index = band(imm, width - 1)
			else
				raw = if width == 32 then r32(R, src) else r16(R, src)
				index = band(raw, width - 1)
			end
			local v
			local off = 0
			if isReg then
				v = if width == 32 then r32(R, reg) else r16(R, reg)
			else
				off = band(r32(R, b) + r32(R, x) * s + d, m)
				if imm < 0 then
					const signed = if raw >= 2 ^ (width - 1) then raw - 2 ^ width else raw
					off = band(off + (signed // width) * (width // 8), m)
				end
				v = if width == 32 then rd32(sg, off) else rd16(sg, off)
			end
			if kind ~= 0 then
				const bitMask = lshift(1, index)
				const new = if kind == 1
					then bor(v, bitMask)
					elseif kind == 2 then band(v, bnot(bitMask))
					else bxor(v, bitMask)
				if isReg then
					if width == 32 then
						w32(R, reg, new)
					else
						w16(R, reg, new)
					end
				elseif width == 32 then
					wr32(sg, off, new)
				else
					wr16(sg, off, new)
				end
			end
			-- Last, so a store that faults restarts with the old flags.
			if lk ~= 0 then
				syncFlags()
			end
			cpu.flags = band(cpu.flags, 0xFFFFFFFE) + band(rshift(v, index), 1)
			ip += len
		end
	end
	B0F[0xA3], B0F[0xAB], B0F[0xB3], B0F[0xBB], B0F[0xBA] =
		bitTest, bitTest, bitTest, bitTest, bitTest

	-- SHLD/SHRD. The flags follow the store, which may fault and restart.
	local function doubleShift(start: number, op: number): Op?
		modrm()
		const imm = if band(op, 1) == 0 then next8() else -1
		const left = op < 0xA8
		const len = dp - start
		const width = if O32 then 32 else 16
		const mask = if O32 then M32 else 0xFFFF
		const sign = if O32 then 0x80000000 else 0x8000
		const src = mReg * 4
		const reg = mRm * 4
		const isReg = mMod == 3
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			local off = 0
			local v
			if isReg then
				v = if width == 32 then r32(R, reg) else r16(R, reg)
			else
				off = band(r32(R, b) + r32(R, x) * s + d, m)
				v = if width == 32 then rd32(sg, off) else rd16(sg, off)
			end
			const cnt = band(if imm >= 0 then imm else r8(R, 4), 0x1F)
			if cnt == 0 then
				ip += len
				return
			end
			if lk ~= 0 then
				syncFlags()
			end
			const by = cnt % width
			if by == 0 then
				cpu.flags = band(cpu.flags, 0xFFFFFFFE) + band(v, 1)
				ip += len
				return
			end
			const other = if width == 32 then r32(R, src) else r16(R, src)
			local res, cf
			if left then
				res = band(bor(lshift(v, by), rshift(other, width - by)), mask)
				cf = band(rshift(v, width - by), 1)
			else
				res = band(bor(rshift(v, by), lshift(other, width - by)), mask)
				cf = band(rshift(v, by - 1), 1)
			end
			if isReg then
				if width == 32 then
					w32(R, reg, res)
				else
					w16(R, reg, res)
				end
			elseif width == 32 then
				wr32(sg, off, res)
			else
				wr16(sg, off, res)
			end
			local f = band(cpu.flags, 0xFFFFF73A) + cf
			if band(bxor(v, res), sign) ~= 0 then
				f += 0x800
			end
			if res == 0 then
				f += 64
			elseif res >= sign then
				f += 128
			end
			cpu.flags = f + parity[band(res, 0xFF)]
			ip += len
		end
	end
	for op = 0xA4, 0xAD do
		if band(op, 7) == 4 or band(op, 7) == 5 then
			B0F[op] = doubleShift
		end
	end

	-- BSF/BSR
	local function bitScan(start: number, op: number): Op?
		modrm()
		const len = dp - start
		const wide = O32
		const dst = mReg * 4
		const reg = mRm * 4
		const isReg = mMod == 3
		const reverse = op == 0xBD
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			local v
			if isReg then
				v = if wide then r32(R, reg) else r16(R, reg)
			else
				const off = band(r32(R, b) + r32(R, x) * s + d, m)
				v = if wide then rd32(sg, off) else rd16(sg, off)
			end
			if lk ~= 0 then
				syncFlags()
			end
			if v == 0 then
				cpu.flags = bor(cpu.flags, 64)
			else
				cpu.flags = band(cpu.flags, 0xFFFFFFBF)
				const index = if reverse then 31 - bit32.countlz(v) else bit32.countrz(v)
				if wide then
					w32(R, dst, index)
				else
					w16(R, dst, index)
				end
			end
			ip += len
		end
	end
	B0F[0xBC], B0F[0xBD] = bitScan, bitScan

	-- MOVZX / MOVSX
	local function movExtend(start: number, op: number): Op?
		modrm()
		const len = dp - start
		const dst = mReg * 4
		const wide = O32
		const byte = band(op, 1) == 0
		-- Operands at or above `bias` gain the sign extension `ext`.
		const bias = if op < 0xBE then math.huge elseif byte then 0x80 else 0x8000
		const ext = if byte then 0xFFFFFF00 else 0xFFFF0000
		if mMod == 3 then
			const src = if byte then reg8(mRm) else mRm * 4
			return function()
				local v = if byte then r8(R, src) else r16(R, src)
				if v >= bias then
					v += ext
				end
				if wide then
					w32(R, dst, v)
				else
					w16(R, dst, band(v, 0xFFFF))
				end
				ip += len
			end
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			const off = band(r32(R, b) + r32(R, x) * s + d, m)
			local v = if byte then rd8(sg, off) else rd16(sg, off)
			if v >= bias then
				v += ext
			end
			if wide then
				w32(R, dst, v)
			else
				w16(R, dst, band(v, 0xFFFF))
			end
			ip += len
		end
	end
	B0F[0xB6], B0F[0xB7], B0F[0xBE], B0F[0xBF] = movExtend, movExtend, movExtend, movExtend

	-- Near control transfers. A target past the CS limit has to fault on the
	-- branch itself, which the interpreter does.
	B[0xE8] = function(start: number): Op?
		const d = nextRel()
		const len = dp - start
		const wide = O32
		return function()
			const target = band(ip + len + d, ipMask)
			if target > csLimit then
				slow()
				return
			end
			if wide then
				push32(ip + len)
			else
				push16(band(ip + len, 0xFFFF))
			end
			ip = target
		end
	end
	local function jump(start: number, op: number): Op?
		const d = if op == 0xE9 then nextRel() else nextS8()
		const taken = dp - start + d
		return function()
			const target = band(ip + taken, ipMask)
			if target > csLimit then
				slow()
				return
			end
			ip = target
		end
	end
	B[0xE9], B[0xEB] = jump, jump
	local function ret(_start: number, op: number): Op?
		const extra = if op == 0xC2 then next16() else 0
		if O32 then
			return function()
				const target = top32()
				if target > csLimit then
					slow()
					return
				end
				drop(4 + extra)
				ip = target
			end
		end
		return function()
			const target = top16()
			if target > csLimit then
				slow()
				return
			end
			drop(2 + extra)
			ip = target
		end
	end
	B[0xC2], B[0xC3] = ret, ret
	B[0xFF] = function(start: number): Op?
		modrm()
		const wide = O32
		const len = dp - start
		const kind = mReg
		const reg = mRm * 4
		const isReg = mMod == 3
		if kind <= 1 then
			if isReg then
				return incReg(reg, kind == 1, len)
			end
			return incMem(kind == 1, if wide then 32 else 16, len)
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		if (kind == 3 or kind == 5) and not isReg then
			return function()
				const off = band(r32(R, b) + r32(R, x) * s + d, m)
				checkPointer(sg, off, wide)
				const target = if wide then rd32(sg, off) else rd16(sg, off)
				const selector = rd16(sg, off + (if wide then 4 else 2))
				farTransfer(selector, target, kind == 3, wide, len)
			end
		end
		if kind ~= 2 and kind ~= 4 and kind ~= 6 then
			return nil
		end
		return function()
			local v
			if isReg then
				v = if wide then r32(R, reg) else r16(R, reg)
			else
				const off = band(r32(R, b) + r32(R, x) * s + d, m)
				v = if wide then rd32(sg, off) else rd16(sg, off)
			end
			if kind == 6 then
				if wide then
					push32(v)
				else
					push16(v)
				end
				ip += len
				return
			end
			if v > csLimit then
				slow()
				return
			end
			if kind == 2 then
				if wide then
					push32(ip + len)
				else
					push16(band(ip + len, 0xFFFF))
				end
			end
			ip = v
		end
	end
	B[0xC9] = function(start: number): Op?
		const len = dp - start
		const wide = O32
		return function()
			const frame = if sp32 then r32(R, 20) else r16(R, 20)
			const v = if wide then rd32(SEG_SS, frame) else rd16(SEG_SS, frame)
			const sp = frame + (if wide then 4 else 2)
			if sp32 then
				w32(R, SP_OFF, band(sp, M32))
			else
				w16(R, SP_OFF, band(sp, 0xFFFF))
			end
			if wide then
				w32(R, 20, v)
			else
				w16(R, 20, v)
			end
			ip += len
		end
	end
	local function loop(start: number, op: number): Op?
		const d = nextS8()
		const len = dp - start
		const wide = A32
		return function()
			local cx = if wide then r32(R, 4) else r16(R, 4)
			local take
			if op == 0xE3 then
				take = cx == 0
			else
				cx = band(cx - 1, if wide then M32 else 0xFFFF)
				if wide then
					w32(R, 4, cx)
				else
					w16(R, 4, cx)
				end
				take = cx ~= 0 and (op == 0xE2 or getZF() == (op == 0xE1))
			end
			ip = if take then band(ip + len + d, ipMask) else ip + len
		end
	end
	B[0xE0], B[0xE1], B[0xE2], B[0xE3] = loop, loop, loop, loop

	-- Shifts and rotates. SHL/SHR/SAR on 32 bits are done here, everything else
	-- by the interpreter's doShift.
	local function shift32(op: number, v: number, cnt: number): number
		if lk ~= 0 then
			syncFlags()
		end
		local f = band(cpu.flags, bnot(0x8C5)) -- AF is left alone
		local res
		if op == 4 then
			res = lshift(v, cnt)
			if band(lshift(v, cnt - 1), 0x80000000) ~= 0 then
				f += 1
			end
			if cnt == 1 and band(bxor(v, res), 0x80000000) ~= 0 then
				f += 0x800
			end
		elseif op == 5 then
			res = rshift(v, cnt)
			f += band(rshift(v, cnt - 1), 1)
			if cnt == 1 and v >= 0x80000000 then
				f += 0x800
			end
		else
			res = bit32.arshift(v, cnt)
			f += band(bit32.arshift(v, cnt - 1), 1)
		end
		if res == 0 then
			f += 64
		elseif res >= 0x80000000 then
			f += 128
		end
		cpu.flags = f + parity[band(res, 0xFF)]
		return res
	end
	local function shift(start: number, op: number): Op?
		modrm()
		const kind = mReg
		const imm = if op <= 0xC1 then next8() elseif op <= 0xD1 then 1 else -1
		const len = dp - start
		const width = if band(op, 1) == 0 then 8 elseif O32 then 32 else 16
		if mMod == 3 then
			const reg = if width == 8 then reg8(mRm) else mRm * 4
			if width == 32 and (kind == 4 or kind == 5 or kind == 7) then
				return function()
					const cnt = band(if imm >= 0 then imm else r8(R, 4), 31)
					if cnt ~= 0 then
						w32(R, reg, shift32(kind, r32(R, reg), cnt))
					end
					ip += len
				end
			end
			return function()
				const cnt = if imm >= 0 then imm else r8(R, 4)
				if lk ~= 0 then
					syncFlags()
				end
				if width == 32 then
					w32(R, reg, doShift(cpu, kind, r32(R, reg), cnt, 32))
				elseif width == 16 then
					w16(R, reg, doShift(cpu, kind, r16(R, reg), cnt, 16))
				else
					w8(R, reg, doShift(cpu, kind, r8(R, reg), cnt, 8))
				end
				ip += len
			end
		end
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			const off = band(r32(R, b) + r32(R, x) * s + d, m)
			const cnt = if imm >= 0 then imm else r8(R, 4)
			const v = if width == 32
				then rd32(sg, off)
				elseif width == 16 then rd16(sg, off)
				else rd8(sg, off)
			if cnt > 0 then
				if lk ~= 0 then
					syncFlags()
				end
				const before = cpu.flags
				const res = doShift(cpu, kind, v, cnt, width)
				const after = cpu.flags
				cpu.flags = before -- a faulting store restarts with these
				if width == 32 then
					wr32(sg, off, res)
				elseif width == 16 then
					wr16(sg, off, res)
				else
					wr8(sg, off, res)
				end
				cpu.flags = after
			end
			ip += len
		end
	end
	for _, op in { 0xC0, 0xC1, 0xD0, 0xD1, 0xD2, 0xD3 } do
		B[op] = shift
	end

	-- Group 3: TEST, NOT, NEG; MUL/IMUL/DIV on 32-bit operands
	local function setCfOf(on: boolean)
		if lk ~= 0 then
			syncFlags()
		end
		cpu.flags = if on then bor(cpu.flags, 0x801) else band(cpu.flags, 0xFFFFF7FE)
	end
	-- DIV8_FLAGS in core/Cpu.lua: it sets every arithmetic flag, so a pending one is dropped
	local function div8Flags()
		lk = 0
		cpu.flags = bor(band(cpu.flags, 0xFFFFFFFE), 0x8D4)
	end
	-- 32x32 -> 64, as low and high halves. Every partial product is exact.
	local function mul32(a: number, b: number): (number, number)
		const high = rshift(a, 16) * b
		const sum = band(a, 0xFFFF) * b + band(high, 0xFFFF) * 65536
		const l = band(sum, M32)
		return l, (sum - l) / 4294967296 + math.floor(high / 65536)
	end
	-- (hi * 2^32 + lo) / v for hi < v, in two 16-bit digits so every
	-- intermediate stays exact.
	local function udiv64(hi: number, lo: number, v: number): (number, number)
		local t = hi * 65536 + rshift(lo, 16)
		local q1 = t // v
		local rem = t - q1 * v
		if rem < 0 then
			q1 -= 1
			rem += v
		elseif rem >= v then
			q1 += 1
			rem -= v
		end
		t = rem * 65536 + band(lo, 0xFFFF)
		local q0 = t // v
		rem = t - q0 * v
		if rem < 0 then
			q0 -= 1
			rem += v
		elseif rem >= v then
			q0 += 1
			rem -= v
		end
		return q1 * 65536 + q0, rem
	end
	local function group3(start: number, op: number): Op?
		modrm()
		const width = if op == 0xF6 then 8 elseif O32 then 32 else 16
		const kind = mReg
		const isReg = mMod == 3
		const reg = if width == 8 then reg8(mRm) else mRm * 4
		if kind <= 1 then
			const imm = if width == 8 then next8() else nextImm()
			if isReg then
				return testRegImm(reg, imm, width, dp - start)
			end
			return testMem(-1, imm, width, dp - start)
		end
		const len = dp - start
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		const mask = if width == 8 then 0xFF elseif width == 16 then 0xFFFF else M32
		if kind <= 3 then
			return function()
				const off = if isReg then 0 else band(r32(R, b) + r32(R, x) * s + d, m)
				local a, v
				if width == 32 then
					a = if isReg then r32(R, reg) else rd32(sg, off)
					v = if kind == 2 then mask - a else band(-a, mask)
					if isReg then
						w32(R, reg, v)
					else
						wr32(sg, off, v)
					end
				elseif width == 16 then
					a = if isReg then r16(R, reg) else rd16(sg, off)
					v = if kind == 2 then mask - a else band(-a, mask)
					if isReg then
						w16(R, reg, v)
					else
						wr16(sg, off, v)
					end
				else
					a = if isReg then r8(R, reg) else rd8(sg, off)
					v = if kind == 2 then mask - a else band(-a, mask)
					if isReg then
						w8(R, reg, v)
					else
						wr8(sg, off, v)
					end
				end
				if kind == 3 then
					lk, la, lb, lraw, lm = 2, 0, a, -a, mask
				end
				ip += len
			end
		end
		if width ~= 32 then
			-- #DE (division by zero, quotient too large) is the interpreter's.
			return function()
				const off = if isReg then 0 else band(r32(R, b) + r32(R, x) * s + d, m)
				if width == 8 then
					const v = if isReg then r8(R, reg) else rd8(sg, off)
					const al = r8(R, 0)
					if kind == 4 then
						const prod = al * v
						w16(R, 0, prod)
						setCfOf(prod > 0xFF)
					elseif kind == 5 then
						const prod = (if al >= 0x80 then al - 0x100 else al)
							* (if v >= 0x80 then v - 0x100 else v)
						w16(R, 0, band(prod, 0xFFFF))
						setCfOf(prod < -0x80 or prod > 0x7F)
					elseif kind == 6 then
						const num = r16(R, 0)
						if v == 0 or num >= v * 256 then
							slow()
							return
						end
						w8(R, 0, num // v)
						w8(R, 1, num % v)
						div8Flags()
					else
						const dv = if v >= 0x80 then v - 0x100 else v
						local num = r16(R, 0)
						if num >= 0x8000 then
							num -= 0x10000
						end
						const q = if dv == 0 then 0x100 else (math.modf(num / dv))
						if q < -0x80 or q > 0x7F then
							slow()
							return
						end
						w8(R, 0, band(q, 0xFF))
						w8(R, 1, band(num - q * dv, 0xFF))
						div8Flags()
					end
				else
					const v = if isReg then r16(R, reg) else rd16(sg, off)
					const ax = r16(R, 0)
					if kind == 4 then
						const prod = ax * v
						w16(R, 0, band(prod, 0xFFFF))
						w16(R, 8, rshift(prod, 16))
						setCfOf(prod > 0xFFFF)
					elseif kind == 5 then
						const prod = (if ax >= 0x8000 then ax - 0x10000 else ax)
							* (if v >= 0x8000 then v - 0x10000 else v)
						w16(R, 0, band(prod, 0xFFFF))
						w16(R, 8, rshift(band(prod, M32), 16))
						setCfOf(prod < -0x8000 or prod > 0x7FFF)
					elseif kind == 6 then
						const num = r16(R, 8) * 65536 + ax
						if v == 0 or num >= v * 65536 then
							slow()
							return
						end
						w16(R, 0, num // v)
						w16(R, 8, num % v)
					else
						const dv = if v >= 0x8000 then v - 0x10000 else v
						local num = r16(R, 8) * 65536 + ax
						if num >= 0x80000000 then
							num -= 4294967296
						end
						const q = if dv == 0 then 0x10000 else (math.modf(num / dv))
						if q < -0x8000 or q > 0x7FFF then
							slow()
							return
						end
						w16(R, 0, band(q, 0xFFFF))
						w16(R, 8, band(num - q * dv, 0xFFFF))
					end
				end
				ip += len
			end
		end
		return function()
			const v = if isReg
				then r32(R, reg)
				else rd32(sg, band(r32(R, b) + r32(R, x) * s + d, m))
			const ax = r32(R, 0)
			if kind == 6 then
				const dx = r32(R, 8)
				if dx >= v then
					slow() -- #DE
					return
				end
				const q, rem = udiv64(dx, ax, v)
				w32(R, 0, q)
				w32(R, 8, rem)
			elseif kind == 7 then
				const dx = r32(R, 8)
				local lo, hi = ax, dx
				if dx >= 0x80000000 then
					lo = band(-ax, M32)
					hi = band(bnot(dx) + (if lo == 0 then 1 else 0), M32)
				end
				const dv = if v >= 0x80000000 then 4294967296 - v else v
				if hi >= dv then
					slow() -- #DE, division by zero included
					return
				end
				local q, rem = udiv64(hi, lo, dv)
				if (dx >= 0x80000000) ~= (v >= 0x80000000) then
					if q > 0x80000000 then
						slow()
						return
					end
					q = band(-q, M32)
				elseif q > 0x7FFFFFFF then
					slow()
					return
				end
				if dx >= 0x80000000 then
					rem = band(-rem, M32)
				end
				w32(R, 0, q)
				w32(R, 8, rem)
			else
				local l, h = mul32(ax, v)
				if kind == 5 then
					-- Signed high half from the unsigned product
					if ax >= 0x80000000 then
						h -= v
					end
					if v >= 0x80000000 then
						h -= ax
					end
					h = band(h, M32)
				end
				w32(R, 0, l)
				w32(R, 8, h)
				setCfOf(h ~= (if kind == 5 and l >= 0x80000000 then M32 else 0))
			end
			ip += len
		end
	end
	B[0xF6], B[0xF7] = group3, group3

	-- IMUL r, r/m[, imm]
	local function imul(start: number, op: number): Op?
		modrm()
		local imm = -1
		if op == 0x6B then
			imm = band(nextS8(), if O32 then M32 else 0xFFFF)
		elseif op == 0x69 then
			imm = nextImm()
		end
		const len = dp - start
		const dst = mReg * 4
		const isReg = mMod == 3
		const src = mRm * 4
		const wide = O32
		const factor = imm
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			const off = if isReg then 0 else band(r32(R, b) + r32(R, x) * s + d, m)
			if wide then
				const a = if isReg then r32(R, src) else rd32(sg, off)
				const v = if factor < 0 then r32(R, dst) else factor
				const prod = (if a >= 0x80000000 then a - 4294967296 else a)
					* (if v >= 0x80000000 then v - 4294967296 else v)
				if prod >= -2147483648 and prod <= 2147483647 then
					w32(R, dst, band(prod, M32))
					setCfOf(false)
				else
					const l = mul32(a, v)
					w32(R, dst, l)
					setCfOf(true)
				end
			else
				const a = if isReg then r16(R, src) else rd16(sg, off)
				const v = if factor < 0 then r16(R, dst) else factor
				const prod = (if a >= 0x8000 then a - 0x10000 else a)
					* (if v >= 0x8000 then v - 0x10000 else v)
				w16(R, dst, band(prod, 0xFFFF))
				setCfOf(prod < -0x8000 or prod > 0x7FFF)
			end
			ip += len
		end
	end
	B[0x69], B[0x6B], B0F[0xAF] = imul, imul, imul

	-- ARPL is undefined in V86 mode: Windows plants it as a call to its monitor.
	B[0x63] = function(): Op?
		return function()
			const v86 = band(cpu.cr0, 1) ~= 0 and band(cpu.flags, 0x20000) ~= 0
			if not v86 or not deliver(6, nil, false, ip) then
				slow()
			end
		end
	end

	B[0x9E] = function(start: number): Op? -- SAHF
		const len = dp - start
		return function()
			if lk ~= 0 then
				syncFlags()
			end
			cpu.flags = bor(band(cpu.flags, bnot(0xD5)), band(r8(R, 1), 0xD5), 2)
			ip += len
		end
	end
	B[0x9F] = function(start: number): Op? -- LAHF
		const len = dp - start
		return function()
			if lk ~= 0 then
				syncFlags()
			end
			w8(R, 1, bor(band(cpu.flags, 0xD5), 2))
			ip += len
		end
	end

	-- MOV r32, CRn; MOV CR3, r32; LIDT.
	local function privileged(): boolean
		return band(cpu.cr0, 1) == 0 or (band(cpu.flags, 0x20000) == 0 and band(cpu.cs, 3) == 0)
	end
	local function movControl(start: number, op: number): Op?
		modrm()
		const reg, at = mReg, mRm * 4
		if mMod ~= 3 or (op == 0x22 and reg ~= 3) then
			return nil
		end
		const len = dp - start
		return function()
			if not privileged() then
				slow()
				return
			end
			if op == 0x22 then
				const v = r32(R, at)
				cpu.cr3 = v
				cpu.cr[3] = v
				cpu:flushTlb()
				checkTlb()
			elseif reg == 0 then
				w32(R, at, cpu.cr0)
			elseif reg == 3 then
				w32(R, at, cpu.cr3)
			else
				w32(R, at, cpu.cr[reg] or 0)
			end
			ip += len
		end
	end
	B0F[0x20], B0F[0x22] = movControl, movControl
	B0F[0x01] = function(start: number): Op?
		modrm()
		if mReg ~= 3 or mMod == 3 then
			return nil
		end
		const len = dp - start
		const wide = O32
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			if not privileged() then
				slow()
				return
			end
			const off = band(r32(R, b) + r32(R, x) * s + d, m)
			const limit = rd16(sg, off)
			const base = bor(
				rd16(sg, off + 2),
				lshift(band(rd16(sg, off + 4), if wide then 0xFFFF else 0xFF), 16)
			)
			if base == 0 and limit == 0 then
				slow() -- DOSX's special case
				return
			end
			cpu.idtr = { base = base, limit = limit }
			ip += len
		end
	end

	-- LAR and LSL
	local function descriptorPart(start: number, op: number): Op?
		modrm()
		const len = dp - start
		const wide = O32
		const isReg, src, dst = mMod == 3, mRm * 4, mReg * 4
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		return function()
			const selector = if isReg
				then r16(R, src)
				else rd16(sg, band(r32(R, b) + r32(R, x) * s + d, m))
			const inLdt = band(selector, 4) ~= 0
			const last = bor(selector, 7)
			if lk ~= 0 then
				syncFlags()
			end
			if
				band(selector, 0xFFFC) == 0
				or last > (if inLdt then cpu.ldtrLimit else cpu.gdtr.limit)
			then
				cpu.flags = band(cpu.flags, bnot(0x40))
				ip += len
				return
			end
			const addr = (if inLdt then cpu.ldtrBase else cpu.gdtr.base) + last - 7
			const phys = if band(addr, 0xFFF) <= 0xFF8 then ring0(addr, false) else -1
			if phys < 0 then
				slow()
				return
			end
			const high = r32(MEM, phys + 4)
			local v = band(high, 0xF0FF00)
			if op == 0x03 then
				v = bor(r16(MEM, phys), band(high, 0xF0000))
				if band(high, 0x800000) ~= 0 then
					v = v * 4096 + 0xFFF
				end
			end
			if wide then
				w32(R, dst, v)
			else
				w16(R, dst, band(v, 0xFFFF))
			end
			cpu.flags = bor(cpu.flags, 0x40)
			ip += len
		end
	end
	B0F[0x02], B0F[0x03] = descriptorPart, descriptorPart

	-- x87 and MMX. Their code is shared with the interpreter: Fpu and Mmx see the
	-- memory operand through this stand-in for the CPU, where an address is the
	-- offset in segment `opSeg`.
	local opSeg = 0
	const operand = {
		linear = function(_self: any, _name: string, off: number, size: number): number
			if off + size - 1 > rf64(S, opSeg + 16) or off < rf64(S, opSeg + 8) then
				settle()
				cpu:linear(SEG_NAMES[opSeg / 24 + 1], off, size) -- faults
			end
			return off
		end,
		read8 = function(_self: any, off: number): number
			return rd8(opSeg, off)
		end,
		read16 = function(_self: any, off: number): number
			return rd16(opSeg, off)
		end,
		read32 = function(_self: any, off: number): number
			return rd32(opSeg, off)
		end,
		write8 = function(_self: any, off: number, v: number)
			wr8(opSeg, off, v)
		end,
		write16 = function(_self: any, off: number, v: number)
			wr16(opSeg, off, v)
		end,
		write32 = function(_self: any, off: number, v: number)
			wr32(opSeg, off, v)
		end,
		readRM32 = function(_self: any, e: any): number
			return if e.mod == 3 then r32(R, e.rm * 4) else rd32(opSeg, e.off)
		end,
		writeRM32 = function(_self: any, e: any, v: number)
			if e.mod == 3 then
				w32(R, e.rm * 4, v)
			else
				wr32(opSeg, e.off, v)
			end
		end,
	}

	-- Not now: CR0.EM or TS is set, or an x87 exception is waiting.
	local function fpuBusy(fpu: any): boolean
		return band(cpu.cr0, 0xC) ~= 0 or fpu.pendingMf or not fpu.canonical
	end

	local function x87(start: number, op: number): Op?
		modrm()
		const mod, reg, rm = mMod, mReg, mRm
		const len = dp - start
		const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
		const handler = Fpu.handlerFor(op, mod, reg)
		if not cpu.fpu then
			return nil
		elseif handler then
			const fop = (op - 0xD8) * 256 + mod * 64 + reg * 8 + rm
			const name = SEG_NAMES[sg / 24 + 1]
			const e = { mod = mod, reg = reg, rm = rm, seg = name, off = 0 }
			if mod == 3 then
				return function()
					const fpu = cpu.fpu
					if fpuBusy(fpu) then
						slow()
						return
					end
					fpu:run(operand, handler, e, ip, cpu.cs, 0, fop)
					ip += len
				end
			end
			return function()
				const fpu = cpu.fpu
				if fpuBusy(fpu) then
					slow()
					return
				end
				opSeg = sg
				e.off = band(r32(R, b) + r32(R, x) * s + d, m)
				fpu:run(operand, handler, e, ip, cpu.cs, cpu[name], fop)
				ip += len
			end
		elseif op == 0xDF and mod == 3 and reg == 4 and rm == 0 then -- FNSTSW AX
			return function()
				if band(cpu.cr0, 0xC) ~= 0 then
					slow()
					return
				end
				const fpu = cpu.fpu
				fpu.mmx = false
				w16(R, 0, fpu.status)
				ip += len
			end
		elseif mod ~= 3 and op == 0xD9 and (reg == 5 or reg == 7) then -- FLDCW, FNSTCW
			return function()
				const fpu = cpu.fpu
				if fpuBusy(fpu) then
					slow()
					return
				end
				const off = band(r32(R, b) + r32(R, x) * s + d, m)
				if reg == 5 then
					fpu:setControl(rd16(sg, off))
				else
					wr16(sg, off, fpu.control)
				end
				fpu.mmx = false
				ip += len
			end
		end
		return nil
	end
	for op = 0xD8, 0xDF do
		B[op] = x87
	end
	B[0x9B] = function(start: number): Op? -- FWAIT
		const len = dp - start
		return function()
			if cpu.fpu and not cpu.fpu.pendingMf and band(cpu.cr0, 0xA) ~= 0xA then
				ip += len
			else
				slow()
			end
		end
	end

	-- MMX. While fpu.mmx is set the registers are usable as they are, so the state
	-- of the x87 unit matters only for the first instruction after x87 code.
	do
		local function mmxReady(fpu: any): boolean
			if band(cpu.cr0, 0xC) ~= 0 or fpu.pendingMf or not fpu.canonical then
				slow()
				return false
			end
			return true
		end
		local function setMm(fpu: any, index: number, high: number, low: number)
			if not fpu.mmx then
				fpu:enterMmx()
			end
			fpu.rHi[index] = high
			fpu.rLo[index] = low
			fpu.rSign[index] = 1
			fpu.rExp[index] = 0x7FFF
			fpu.tags[index] = 2
		end
		-- Physical address of the eight bytes at `off`, or -1 when they are not in one
		-- page of `tlb`.
		local function at64(tlb: buffer, seg: number, off: number): number
			if off + 7 <= rf64(S, seg + 16) and off >= rf64(S, seg + 8) then
				const lin = rf64(S, seg) + off
				const slot = band(rshift(lin, 9), 0x1FF8)
				if r32(tlb, slot) == rshift(lin + 7, 12) then
					return r32(tlb, slot + 4) + band(lin, 0xFFF)
				end
			end
			return -1
		end
		local function rd64(seg: number, off: number): (number, number)
			const at = at64(RT, seg, off)
			if at >= 0 then
				return r32(MEM, at + 4), r32(MEM, at)
			end
			opSeg = seg
			operand:linear("", off, 8)
			const low = rd32(seg, off)
			return rd32(seg, off + 4), low
		end

		local function mmx(start: number, op: number): Op?
			if not cpu.fpu then
				return nil
			elseif op == 0x77 then -- EMMS
				const len = dp - start
				return function()
					const fpu = cpu.fpu
					if fpuBusy(fpu) then
						slow()
						return
					end
					fpu:emms()
					ip += len
				end
			end
			modrm()
			const reg, rm, memory = mReg, mRm, mMod ~= 3
			const sg, b, x, s, d, m = eSeg, eB, eX, eS, eD, eM
			if op >= 0x71 and op <= 0x73 then
				const code = Mmx.SHIFT_GROUPS[op][reg]
				if memory or not code then
					return nil -- undefined
				end
				const count = next8()
				const len = dp - start
				const f = Mmx.OPS[code]
				return function()
					const fpu = cpu.fpu
					if mmxReady(fpu) then
						const high, low = f(fpu.rHi[rm], fpu.rLo[rm], 0, count)
						setMm(fpu, rm, high, low)
						ip += len
					end
				end
			end
			const len = dp - start
			const half = Mmx.HALVES[op]
			if op == 0x6F and memory then -- MOVQ mm, m64
				return function()
					const fpu = cpu.fpu
					if mmxReady(fpu) then
						const high, low = rd64(sg, band(r32(R, b) + r32(R, x) * s + d, m))
						setMm(fpu, reg, high, low)
						ip += len
					end
				end
			elseif op == 0x7F and memory then -- MOVQ m64, mm
				return function()
					const fpu = cpu.fpu
					if mmxReady(fpu) then
						const off = band(r32(R, b) + r32(R, x) * s + d, m)
						const at = at64(WT, sg, off)
						if at >= 0 then
							w32(MEM, at, fpu.rLo[reg])
							w32(MEM, at + 4, fpu.rHi[reg])
						else
							opSeg = sg
							operand:linear("", off, 8)
							wr32(sg, off, fpu.rLo[reg])
							wr32(sg, off + 4, fpu.rHi[reg])
						end
						if not fpu.mmx then
							fpu:enterMmx()
						end
						ip += len
					end
				end
			elseif half and memory then
				return function()
					const fpu = cpu.fpu
					if mmxReady(fpu) then
						const high, low = rd64(sg, band(r32(R, b) + r32(R, x) * s + d, m))
						setMm(fpu, reg, half(fpu.rHi[reg], high), half(fpu.rLo[reg], low))
						ip += len
					end
				end
			elseif half then
				return function()
					const fpu = cpu.fpu
					if mmxReady(fpu) then
						setMm(
							fpu,
							reg,
							half(fpu.rHi[reg], fpu.rHi[rm]),
							half(fpu.rLo[reg], fpu.rLo[rm])
						)
						ip += len
					end
				end
			end
			const f = Mmx.OPS[op]
			if f and not memory then -- MOVQ mm, mm; shifts, packs and unpacks
				return function()
					const fpu = cpu.fpu
					if mmxReady(fpu) then
						const high, low = f(fpu.rHi[reg], fpu.rLo[reg], fpu.rHi[rm], fpu.rLo[rm])
						setMm(fpu, reg, high, low)
						ip += len
					end
				end
			elseif f and op > 0x62 then -- the unpacks before that read only 32 bits
				return function()
					const fpu = cpu.fpu
					if mmxReady(fpu) then
						const hi64, lo64 = rd64(sg, band(r32(R, b) + r32(R, x) * s + d, m))
						const high, low = f(fpu.rHi[reg], fpu.rLo[reg], hi64, lo64)
						setMm(fpu, reg, high, low)
						ip += len
					end
				end
			end
			const e = { mod = mMod, reg = reg, rm = rm, seg = "", off = 0, imm = 0 }
			return function()
				const fpu = cpu.fpu
				if mmxReady(fpu) then
					if memory then
						opSeg = sg
						e.off = band(r32(R, b) + r32(R, x) * s + d, m)
					end
					Mmx.execute(fpu, operand, op, e)
					ip += len
				end
			end
		end
		for _, op in Mmx.CODES do
			B0F[op] = mmx
		end
	end

	-- CMC/CLC/STC/CLD/STD
	local function flagOp(clear: number, set: number, flip: number): Builder
		const keep = bnot(clear)
		return function(start: number): Op?
			const len = dp - start
			return function()
				if lk ~= 0 then
					syncFlags()
				end
				cpu.flags = bxor(bor(band(cpu.flags, keep), set), flip)
				ip += len
			end
		end
	end
	B[0xF5], B[0xF8], B[0xF9] = flagOp(0, 0, 1), flagOp(1, 0, 0), flagOp(0, 1, 0)
	B[0xFC], B[0xFD] = flagOp(0x400, 0, 0), flagOp(0, 0x400, 0)

	-- String instructions. One element at a time through the accessors above,
	-- except that a forward REP MOVS/STOS inside one page of plain RAM is one
	-- buffer.copy / fill. Kinds: 0 MOVS, 1 CMPS, 2 STOS, 3 LODS, 4 SCAS
	const STRING_KIND: { [number]: number } =
		{ [0xA4] = 0, [0xA6] = 1, [0xAA] = 2, [0xAC] = 3, [0xAE] = 4 }
	local function element(kind: number, sz: number, sg: number, wide: boolean, step: number)
		const si = if wide then r32(R, 24) else r16(R, 24)
		const di = if wide then r32(R, 28) else r16(R, 28)
		local v = 0
		if kind ~= 2 and kind ~= 4 then
			v = if sz == 4 then rd32(sg, si) elseif sz == 2 then rd16(sg, si) else rd8(sg, si)
		else
			v = if sz == 4 then r32(R, 0) elseif sz == 2 then r16(R, 0) else r8(R, 0)
		end
		if kind == 0 or kind == 2 then
			if sz == 4 then
				wr32(0, di, v)
			elseif sz == 2 then
				wr16(0, di, v)
			else
				wr8(0, di, v)
			end
		elseif kind == 3 then
			if sz == 4 then
				w32(R, 0, v)
			elseif sz == 2 then
				w16(R, 0, v)
			else
				w8(R, 0, v)
			end
		else
			const b = if sz == 4 then rd32(0, di) elseif sz == 2 then rd16(0, di) else rd8(0, di)
			const mask = if sz == 4 then M32 elseif sz == 2 then 0xFFFF else 0xFF
			lk, la, lb, lraw, lm = 2, v, b, v - b, mask
		end
		if kind ~= 2 and kind ~= 4 then
			if wide then
				w32(R, 24, band(si + step, M32))
			else
				w16(R, 24, band(si + step, 0xFFFF))
			end
		end
		if kind ~= 3 then
			if wide then
				w32(R, 28, band(di + step, M32))
			else
				w16(R, 28, band(di + step, 0xFFFF))
			end
		end
	end
	-- `reach` when the page hits TLB `t`, with the physical address (0, -1 when it
	-- does not).
	local function span(t: buffer, seg: number, off: number, top: number): (number, number)
		const room, lin = reach(seg, off, top)
		const slot = band(rshift(lin, 9), 0x1FF8)
		if room == 0 or r32(t, slot) ~= rshift(lin, 12) then
			return 0, -1
		end
		return room, r32(t, slot + 4) + band(lin, 0xFFF)
	end
	local function bulk(kind: number, sz: number, sg: number, wide: boolean): boolean
		const cx = if wide then r32(R, 4) else r16(R, 4)
		if cx < 4 then
			return false
		end
		const top = if wide then M32 else 0xFFFF
		const si = if wide then r32(R, 24) else r16(R, 24)
		const di = if wide then r32(R, 28) else r16(R, 28)
		local from, to = MEM, MEM
		local room, dst = span(WT, 0, di, top)
		if room == 0 then
			room, dst, to = videoSpan(0, di, top, true)
			if room == 0 then
				return false
			end
		end
		const cardTo = if dst < 0 then card else -1
		local cardFrom = -1
		local src = 0
		if kind == 0 then
			local sourceRoom
			sourceRoom, src = span(RT, sg, si, top)
			if sourceRoom == 0 then
				sourceRoom, src, from = videoSpan(sg, si, top, false)
				if sourceRoom == 0 then
					return false
				end
				if src < 0 then
					cardFrom = card
				end
			end
			room = math.min(room, sourceRoom)
		end
		const count = math.min(cx, room // sz)
		if count < 2 then
			return false
		end
		const bytes = count * sz
		if cardTo >= 0 or cardFrom >= 0 then
			const aperture: any = mem.aperture
			local done = false
			if kind ~= 0 then
				done = aperture:cardFill(cardTo, r32(R, 0), bytes, sz)
			elseif cardFrom < 0 then
				done = from == MEM and aperture:cardWrite(cardTo, from, src, bytes)
			elseif cardTo < 0 then
				done = to == MEM and aperture:cardRead(cardFrom, to, dst, bytes)
			else
				done = aperture:cardMove(cardTo, cardFrom, bytes, sz)
			end
			if not done then
				return false
			end
			if kind == 0 then
				if wide then
					w32(R, 24, band(si + bytes, M32))
				else
					w16(R, 24, band(si + bytes, 0xFFFF))
				end
			end
		elseif kind == 0 then
			-- A forward copy onto its own tail repeats the pattern, which
			-- buffer.copy (a memmove) would not.
			const near = if from == MEM then 0 else 4 -- the card's latches hold 4 bytes
			if from == to and src < dst + near and src + bytes + near > dst then
				return false
			end
			if from ~= MEM then
				mem.aperture:noteRead(src, bytes, from)
			end
			buffer.copy(to, dst, from, src, bytes)
			if wide then
				w32(R, 24, band(si + bytes, M32))
			else
				w16(R, 24, band(si + bytes, 0xFFFF))
			end
		else
			const al, value = r8(R, 0), r32(R, 0)
			if sz == 1 or value == al * 0x1010101 then
				buffer.fill(to, dst, al, bytes)
			elseif sz == 2 then
				for at = dst, dst + bytes - 2, 2 do
					w16(to, at, band(value, 0xFFFF))
				end
			else
				for at = dst, dst + bytes - 4, 4 do
					w32(to, at, value)
				end
			end
		end
		if to ~= MEM and cardTo < 0 then
			mem.aperture:noteWrite(dst, bytes, to)
		end
		if wide then
			w32(R, 28, band(di + bytes, M32))
			w32(R, 4, cx - count)
		else
			w16(R, 28, band(di + bytes, 0xFFFF))
			w16(R, 4, cx - count)
		end
		return true
	end
	local function stringOp(start: number, op: number): Op?
		const kind = STRING_KIND[band(op, 0xFE)]
		const sz = if band(op, 1) == 0 then 1 elseif O32 then 4 else 2
		const sg = if segOverride >= 0 then segOverride else SEG_DS
		const wide = A32
		const len = dp - start
		const mode = rep
		if mode == 0 then
			return function()
				element(kind, sz, sg, wide, if band(cpu.flags, 0x400) ~= 0 then -sz else sz)
				ip += len
			end
		end
		const compares = kind == 1 or kind == 4
		const bulky = kind == 0 or kind == 2
		return function()
			const down = band(cpu.flags, 0x400) ~= 0
			const step = if down then -sz else sz
			if compares and lk ~= 0 then
				syncFlags()
			end
			while true do
				const cx = if wide then r32(R, 4) else r16(R, 4)
				if cx == 0 then
					break
				end
				if compares then
					lk = 0 -- a fault finds the flags the instruction started with
				end
				if not (bulky and not down and bulk(kind, sz, sg, wide)) then
					element(kind, sz, sg, wide, step)
					if wide then
						w32(R, 4, cx - 1)
					else
						w16(R, 4, cx - 1)
					end
					-- REPE (1) stops on a difference, REPNE (2) on a match.
					if compares and (la == lb) ~= (mode == 1) then
						break
					end
				end
			end
			ip += len
		end
	end
	for op in STRING_KIND do
		B[op] = stringOp
		B[op + 1] = stringOp
	end

	-- REP INSW/INSD and OUTSW/OUTSD on a disk's data port move whole runs of a
	-- sector at once. What cannot go that way is left to the interpreter, which
	-- carries on from the registers.
	local function diskString(start: number, op: number): Op?
		if rep == 0 then
			return nil
		end
		const input = op == 0x6D
		const size = if O32 then 4 else 2
		const sg = if input then 0 elseif segOverride >= 0 then segOverride else SEG_DS
		const name = SEG_NAMES[sg / 24 + 1]
		const wide = A32
		const top = if wide then M32 else 0xFFFF
		const index = if input then 28 else 24
		const len = dp - start
		return function()
			const block = cpu.io.block :: ((number, boolean, number, number, number) -> number)?
			const port = r16(R, 8)
			local left = if wide then r32(R, 4) else r16(R, 4)
			if not block or left == 0 or band(cpu.flags, 0x400) ~= 0 then
				slow()
				return
			end
			settle()
			if not cpu:ioAllowed(port, size) then
				slow() -- #GP
				return
			end
			local seen = false
			while left > 0 do
				const at = if wide then r32(R, index) else r16(R, index)
				const plain = if input then WT else RT
				local room, phys = span(plain, sg, at, top)
				const code = input and room == 0
				if code then
					room, phys = span(CT, sg, at, top)
				end
				if room == 0 and not seen then
					-- First touch: translate before the port is read, so a page
					-- fault loses no data.
					seen = true
					const lin = cpu:linear(name, at, size)
					cpu:translatePage(band(lin, M32), input, RT == rtU, false)
					if cpu.segGen ~= seenSeg then
						loadSegs()
					end
					checkTlb()
					remember(lin, input)
					continue
				end
				const moved = if room < size
					then 0
					else block(port, input, phys, math.min(room // size, left) * size, size)
				if moved == 0 then
					break
				end
				if code then
					dropCode(phys, moved)
				end
				seen = false
				left -= moved // size
				if wide then
					w32(R, index, band(at + moved, M32))
					w32(R, 4, left)
				else
					w16(R, index, band(at + moved, 0xFFFF))
					w16(R, 4, left)
				end
			end
			if left > 0 then
				slow()
				return
			end
			enter(ip + len)
			leave()
		end
	end
	B[0x6D], B[0x6F] = diskString, diskString

	-- Decode the instruction at `ip`; nil leaves it to the interpreter.
	-- With `copied`, its bytes are at the start of SCRATCH.
	local function decode(copied: boolean): Op?
		const start = if copied then 0 else ip + physDelta
		source = if copied then SCRATCH else MEM
		if start + 16 > buffer.len(source) then
			return nil
		end
		dp = start
		O32, A32 = D32, D32
		segOverride = -1
		rep = 0
		local op = next8()
		while true do
			if op == 0x66 then
				O32 = not D32
			elseif op == 0x67 then
				A32 = not D32
			elseif op == 0xF2 then
				rep = 2
			elseif op == 0xF3 then
				rep = 1
			elseif op ~= 0xF0 then
				const seg = SEG_OF_PREFIX[op]
				if seg == nil then
					break
				end
				segOverride = seg
			end
			if dp - start > 4 then
				return nil
			end
			op = next8()
		end
		local builder
		if op == 0x0F then
			op = next8()
			builder = B0F[op]
		else
			builder = B[op]
		end
		const f = if builder then builder(start, op) else nil
		const head = 0x1000 - band(start, 0xFFF)
		if dp - start <= head then
			return f
		end

		-- It crosses into the next page, which can be anywhere in RAM. The bytes
		-- there are compared each time, so stores to them need no codeHook. A page
		-- the CPU has no translation for is fetched (and faults) in the interpreter.
		local whole: Op? = nil
		local want0, want1, mask0, mask1 = 0, 0, 0, 0
		return function()
			const next = translated(band(rf64(S, SEG_CS) + ip + head, M32), false)
			if
				next < 0
				or next + 16 > mem.size
				or (next >= 0xA0000 and next < 0x100000)
				or ip + 14 > csLimit
			then
				slow()
				return
			end
			const got0, got1 = r32(MEM, next), r32(MEM, next + 4)
			if whole and band(got0, mask0) == want0 and band(got1, mask1) == want1 then
				whole()
				return
			end
			buffer.copy(SCRATCH, 0, MEM, ip + physDelta, head)
			buffer.copy(SCRATCH, head, MEM, next, 16)
			const fresh = decode(true)
			const tail = dp - head
			whole = if tail <= 8 then fresh else nil -- longer ones are decoded each time
			mask0 = if tail >= 4 then M32 else lshift(1, tail * 8) - 1
			mask1 = if tail >= 8 then M32 elseif tail > 4 then lshift(1, (tail - 4) * 8) - 1 else 0
			want0, want1 = band(got0, mask0), band(got1, mask1);
			(fresh or slow)()
		end
	end

	-- Pack the instruction decode() has just read into the 16 bytes at `at`, or
	-- leave them 0 when only its closure can run it. Bytes: kind, length,
	-- register, operation; base, index, segment (+ 128 with 16-bit addresses),
	-- scale (+ 16 * operand size); displacement; immediate.
	--   ALU a, b:  1 reg, reg    2 reg, imm   3 reg, [m]   4 [m], reg   5 [m], imm
	--              6 and 7 are 4 and 5 without a result (CMP, TEST)
	--   8 load     9 MOVZX/MOVSX from [m]    10 PUSH [m]  11 store reg  12 store imm
	--   13 reg, reg   14 reg, imm   15 LEA    16 INC/DEC   17 MOVZX/MOVSX from reg
	--   18 Jcc     19 JMP       20 PUSH reg   21 PUSH imm  22 POP       23 CALL
	--   24 RET     25 LEAVE     26 SHL/SHR/SAR reg, imm      27 INC/DEC [m]
	--   28 CALL    29 JMP, both to a register or [m] (operation 0)
	local function encode(start: number, u: buffer, at: number)
		wf64(u, at, 0)
		const finish = dp
		if rep ~= 0 or finish - start > 0x1000 - band(start, 0xFFF) then
			return
		end
		dp = start
		local op = next8()
		while op == 0x66 or op == 0x67 or op == 0xF0 or SEG_OF_PREFIX[op] do
			op = next8()
		end
		const size = if O32 then 4 else 2
		local kind: number, reg: number, aux: number, w: number, imm: number = 0, 0, 0, size, 0
		eB, eX, eS, eD, eSeg, eM = NO_REG, NO_REG, 1, 0, 0, M32
		if op < 0x40 and band(op, 7) < 6 then
			aux = rshift(op, 3)
			const form = band(op, 7)
			w = if band(form, 1) == 0 then 1 else size
			if form >= 4 then
				kind = 2
				imm = if w == 1 then next8() else nextImm()
			else
				modrm()
				reg = if w == 1 then reg8(mReg) else mReg * 4
				if mMod == 3 then
					kind = 1
					eB = if w == 1 then reg8(mRm) else mRm * 4
					if form < 2 then
						reg, eB = eB, reg
					end
				elseif form >= 2 then
					kind = 3
				else
					kind = if aux == 7 then 6 else 4
				end
			end
		elseif op >= 0x40 and op < 0x50 then
			kind, reg, aux = 16, band(op, 7) * 4, 4 + band(rshift(op, 3), 1)
		elseif op >= 0x50 and op < 0x60 then
			kind, reg = if op < 0x58 then 20 else 22, band(op, 7) * 4
		elseif op == 0x68 or op == 0x6A then
			kind = 21
			imm = if op == 0x68 then nextImm() else band(nextS8(), if O32 then M32 else 0xFFFF)
		elseif op >= 0x70 and op < 0x80 then
			kind, aux = 18, band(op, 15)
			eD = nextS8()
		elseif op >= 0x80 and op < 0x84 then
			modrm()
			w = if band(op, 1) == 0 then 1 else size
			aux = mReg
			if op == 0x81 then
				imm = nextImm()
			elseif op == 0x83 then
				imm = band(nextS8(), if O32 then M32 else 0xFFFF)
			else
				imm = next8()
			end
			if mMod == 3 then
				kind, reg = 2, if w == 1 then reg8(mRm) else mRm * 4
			else
				kind = if aux == 7 then 7 else 5
			end
		elseif op == 0x84 or op == 0x85 then
			modrm()
			w = if op == 0x84 then 1 else size
			aux = 8
			reg = if w == 1 then reg8(mReg) else mReg * 4
			if mMod == 3 then
				kind = 1
				eB = reg
				reg = if w == 1 then reg8(mRm) else mRm * 4
			else
				kind = 6
			end
		elseif op >= 0x88 and op < 0x8C then
			modrm()
			w = if band(op, 1) == 0 then 1 else size
			reg = if w == 1 then reg8(mReg) else mReg * 4
			if mMod == 3 then
				kind = 13
				eB = if w == 1 then reg8(mRm) else mRm * 4
				if op < 0x8A then
					reg, eB = eB, reg
				end
			else
				kind = if op < 0x8A then 11 else 8
			end
		elseif op == 0x8D then
			modrm()
			kind, reg = if mMod == 3 then 0 else 15, mReg * 4
		elseif op >= 0xA0 and op < 0xA4 then
			eD = if A32 then next32() else next16()
			eSeg = if segOverride >= 0 then segOverride else SEG_DS
			w = if band(op, 1) == 0 then 1 else size
			kind = if op < 0xA2 then 8 else 11
		elseif op == 0xA8 or op == 0xA9 then
			kind, aux, w = 2, 8, if op == 0xA8 then 1 else size
			imm = if w == 1 then next8() else nextImm()
		elseif op >= 0xB0 and op < 0xC0 then
			kind = 14
			if op < 0xB8 then
				w = 1
				reg = reg8(band(op, 7))
				imm = next8()
			else
				reg = band(op, 7) * 4
				imm = nextImm()
			end
		elseif op == 0xC0 or op == 0xC1 or op == 0xD0 or op == 0xD1 then
			modrm()
			w = if band(op, 1) == 0 then 1 else size
			imm = if op < 0xD0 then band(next8(), 31) else 1
			if mMod == 3 and mReg >= 4 and imm ~= 0 and imm < w * 8 then
				kind = 26
				aux = if mReg == 6 then 4 else mReg
				reg = if w == 1 then reg8(mRm) else mRm * 4
			end
		elseif op == 0xC2 or op == 0xC3 then
			kind = 24
			imm = if op == 0xC2 then next16() else 0
		elseif op == 0xC6 or op == 0xC7 then
			modrm()
			w = if op == 0xC6 then 1 else size
			imm = if w == 1 then next8() else nextImm()
			if mMod == 3 then
				kind, reg = 14, if w == 1 then reg8(mRm) else mRm * 4
			else
				kind = 12
			end
		elseif op == 0xC9 then
			kind = 25
		elseif op == 0xE8 or op == 0xE9 or op == 0xEB then
			kind = if op == 0xE8 then 23 else 19
			eD = if op == 0xEB then nextS8() else nextRel()
		elseif op == 0xF6 or op == 0xF7 then
			modrm()
			if mReg == 0 then
				w = if op == 0xF6 then 1 else size
				imm = if w == 1 then next8() else nextImm()
				aux = 8
				kind, reg = if mMod == 3 then 2 else 7, if w == 1 then reg8(mRm) else mRm * 4
			end
		elseif op == 0xFE or op == 0xFF then
			modrm()
			if mMod == 3 then
				if mReg <= 1 then
					w = if op == 0xFE then 1 else size
					kind, aux = 16, 4 + mReg
					reg = if w == 1 then reg8(mRm) else mRm * 4
				end
			elseif mReg <= 1 then
				w = if op == 0xFE then 1 else size
				kind, aux = 27, 4 + mReg
			elseif mReg == 6 and op == 0xFF then
				kind = 10
			end
			if op == 0xFF and (mReg == 2 or mReg == 4) then
				kind = if mReg == 2 then 28 else 29
				if mMod == 3 then
					aux = 1
					eB, eX, eS, eD, eSeg, eM = NO_REG, NO_REG, 1, 0, 0, M32
					reg = mRm * 4
				end
			end
		elseif op == 0x0F then
			op = next8()
			if op >= 0x80 and op < 0x90 then
				kind, aux = 18, band(op, 15)
				eD = nextRel()
			elseif op == 0xB6 or op == 0xB7 or op == 0xBE or op == 0xBF then
				modrm()
				reg = mReg * 4
				aux = band(op, 1) + (if op >= 0xBE then 2 else 0)
				kind = 9
				if mMod == 3 then
					kind = 17
					eB = if band(op, 1) == 0 then reg8(mRm) else mRm * 4
				end
			end
		end
		-- The closure's decoding has to end at the same byte.
		if kind ~= 0 and dp == finish then
			w32(u, at, kind + (finish - start) * 256 + reg * 65536 + (aux :: number) * 16777216)
			w32(
				u,
				at + 4,
				eB
					+ eX * 256
					+ (eSeg + (if eM == M32 then 0 else 128)) * 65536
					+ (eS + w * 16) * 16777216
			)
			w32(u, at + 8, band(eD, M32))
			w32(u, at + 12, imm)
		end
		dp = finish
	end

	-- No decoded instruction at `ip`: move the window, decode, then execute.
	-- `ip` is above `hi` for the last 15 bytes of a segment that ends in this
	-- page. An instruction there runs from the cache too if all of it is inside.
	function miss()
		if ip < lo or ip > hi then
			if lo > hi or ip < lo or ip > hi + 15 or ip + delta > 0xFFF then
				if not seatReal() and not seatCached() then
					settle()
					if not seat() then
						slow()
						return
					end
				end
			end
			const at = r16(map, (ip + delta) * 2)
			if at ~= 0 then
				if ip <= hi then
					ops[at]()
					return
				end
				const length = page.lengths[at]
				if length then
					(if ip + length <= math.min(hi + 16, ipMask) then ops[at] else slow)()
					return
				end
			end
		end
		const f = decode(false) or slow
		const length = dp - ip - physDelta
		const run = if ip <= hi or ip + length <= math.min(hi + 16, ipMask) then f else slow
		if cached >= MAX_CACHED then
			pages = {}
			frames = {}
			cached = 0
			flushes += 1
			flushData()
			lo, hi = 1, 0
			run()
			return
		end
		const p = page
		if p.count >= 8192 then
			-- Rewritten over and over: drop the dead closures.
			cached -= p.count
			p.count = 0
			table.clear(p.ops)
			table.clear(p.lengths)
			buffer.fill(p.map, 0, 0)
		end
		p.count += 1
		cached += 1
		p.ops[p.count] = f
		if p.count * 16 + 16 > buffer.len(p.uops) then
			const grown = buffer.create(buffer.len(p.uops) * 2)
			buffer.copy(grown, 0, p.uops)
			p.uops = grown
		end
		encode(ip + physDelta, p.uops, p.count * 16)
		if ip > hi then
			p.lengths[p.count] = length
		end
		const start = ip + physDelta
		w8(marks, rshift(start, 4), 1)
		w8(marks, rshift(start + 14, 4), 1) -- one is at most 15 bytes
		w16(p.map, (ip + delta) * 2, p.count)
		run()
	end

	function execOne()
		if ip >= lo and ip <= hi then
			const at = r16(map, (ip + delta) * 2)
			if at ~= 0 then
				ops[at]()
				return
			end
		end
		miss()
	end

	----------------------------------------------------------------- interface
	-- Run up to `limit` instructions; returns how many ran. Stops early when the
	-- machine loop has something to do (interrupt, HLT, exit, reset vector). A
	-- guest fault unwinds through here with the CPU's abort token; the caller
	-- then asks abort() for the count.
	local function run(limit: number, machine: any): number
		owner = machine
		n = 0
		retired = 0
		lim = limit
		lk = 0
		refresh()
		if band(cpu.flags, 0x100) ~= 0 then
			n = 1
			slow()
		elseif cpu.irqDelay > 0 then
			-- Inside an interrupt shadow: no interrupt before this one.
			n = 1
			cpu.irqDelay = 0
			execOne()
			pending()
		end
		-- The state of the loop, in locals: a call may change all of it.
		local xIp, xN, xLim = ip, n, lim
		local xLo, xHi, xDelta = lo, hi, delta
		local xMap: buffer = map
		local xOps = ops
		local U: buffer = page.uops
		local xRT: buffer = RT
		local xWT: buffer = WT
		local k, a, b, raw, m = lk, la, lb, lraw, lm
		const R: buffer = R
		const S: buffer = S
		const MEM: buffer = MEM
		while xN < xLim do
			xN += 1
			local at = 0
			if xIp >= xLo and xIp <= xHi then
				at = r16(xMap, (xIp + xDelta) * 2)
				const u = at * 16
				const w0 = r32(U, u)
				const kind = band(w0, 0xFF)
				if kind == 0 then
					-- the closure
				elseif kind <= 7 then
					-------------------------------------------- ALU
					const w1 = r32(U, u + 4)
					const reg = band(rshift(w0, 16), 0xFF)
					const op = rshift(w0, 24)
					const w = rshift(w1, 28)
					local x, y = 0, 0
					local phys = -1
					local go = true
					if kind <= 2 then
						if w == 4 then
							x = r32(R, reg)
							y = if kind == 1 then r32(R, band(w1, 0xFF)) else r32(U, u + 12)
						elseif w == 1 then
							x = r8(R, reg)
							y = if kind == 1 then r8(R, band(w1, 0xFF)) else r32(U, u + 12)
						else
							x = r16(R, reg)
							y = if kind == 1 then r16(R, band(w1, 0xFF)) else r32(U, u + 12)
						end
					else
						const sg = band(rshift(w1, 16), 0x7F)
						const off = band(
							r32(R, band(w1, 0xFF))
								+ r32(R, band(rshift(w1, 8), 0xFF)) * band(rshift(w1, 24), 15)
								+ r32(U, u + 8),
							if band(w1, 0x800000) == 0 then M32 else 0xFFFF
						)
						const lin = rf64(S, sg) + off
						const slot = band(rshift(lin, 9), 0x1FF8)
						const T = if kind == 4 or kind == 5 then xWT else xRT
						if
							r32(T, slot) == rshift(lin + w - 1, 12)
							and off + w - 1 <= rf64(S, sg + 16)
							and off >= rf64(S, sg + 8)
						then
							phys = r32(T, slot + 4) + band(lin, 0xFFF)
							if w == 4 then
								x = r32(MEM, phys)
								y = if kind == 5 or kind == 7 then r32(U, u + 12) else r32(R, reg)
							elseif w == 1 then
								x = r8(MEM, phys)
								y = if kind == 5 or kind == 7 then r32(U, u + 12) else r8(R, reg)
							else
								x = r16(MEM, phys)
								y = if kind == 5 or kind == 7 then r32(U, u + 12) else r16(R, reg)
							end
							if kind == 3 then
								const t = x
								x = y
								y = t
							end
						else
							go = false
						end
					end
					if go then
						if op == 7 or op == 5 then
							raw = x - y
							k = 2
						elseif op == 8 or op == 4 then
							raw = band(x, y)
							k = 3
						elseif op == 0 then
							raw = x + y
							k = 1
						elseif op == 6 then
							raw = bxor(x, y)
							k = 3
						elseif op == 1 then
							raw = bor(x, y)
							k = 3
						else
							const carry = if k == 1
								then (if raw > m then 1 else 0)
								elseif k == 3 then 0
								elseif k == 2 or k == 6 then (if raw < 0 then 1 else 0)
								else band(cpu.flags, 1)
							if op == 2 then
								raw = x + y + carry
								k = 1
							else
								raw = x - y - carry
								k = 6
							end
						end
						a = x
						b = y
						m = if w == 4 then M32 elseif w == 1 then 0xFF else 0xFFFF
						if op < 7 then
							if kind <= 3 then
								if w == 4 then
									w32(R, reg, band(raw, M32))
								elseif w == 1 then
									w8(R, reg, band(raw, 0xFF))
								else
									w16(R, reg, band(raw, 0xFFFF))
								end
							elseif w == 4 then
								w32(MEM, phys, band(raw, M32))
							elseif w == 1 then
								w8(MEM, phys, band(raw, 0xFF))
							else
								w16(MEM, phys, band(raw, 0xFFFF))
							end
						end
						xIp += band(rshift(w0, 8), 0xFF)
						continue
					end
				elseif kind <= 12 then
					-------------------------------------------- moves with memory
					const w1 = r32(U, u + 4)
					const reg = band(rshift(w0, 16), 0xFF)
					const w = rshift(w1, 28)
					const sg = band(rshift(w1, 16), 0x7F)
					const off = band(
						r32(R, band(w1, 0xFF))
							+ r32(R, band(rshift(w1, 8), 0xFF)) * band(rshift(w1, 24), 15)
							+ r32(U, u + 8),
						if band(w1, 0x800000) == 0 then M32 else 0xFFFF
					)
					const lin = rf64(S, sg) + off
					const slot = band(rshift(lin, 9), 0x1FF8)
					if off >= rf64(S, sg + 8) then
						if kind >= 11 then
							if
								r32(xWT, slot) == rshift(lin + w - 1, 12)
								and off + w - 1 <= rf64(S, sg + 16)
							then
								const phys = r32(xWT, slot + 4) + band(lin, 0xFFF)
								if w == 4 then
									w32(
										MEM,
										phys,
										if kind == 11 then r32(R, reg) else r32(U, u + 12)
									)
								elseif w == 1 then
									w8(MEM, phys, if kind == 11 then r8(R, reg) else r32(U, u + 12))
								else
									w16(
										MEM,
										phys,
										if kind == 11 then r16(R, reg) else r32(U, u + 12)
									)
								end
								xIp += band(rshift(w0, 8), 0xFF)
								continue
							end
						elseif kind == 8 then
							if
								r32(xRT, slot) == rshift(lin + w - 1, 12)
								and off + w - 1 <= rf64(S, sg + 16)
							then
								const phys = r32(xRT, slot + 4) + band(lin, 0xFFF)
								if w == 4 then
									w32(R, reg, r32(MEM, phys))
								elseif w == 1 then
									w8(R, reg, r8(MEM, phys))
								else
									w16(R, reg, r16(MEM, phys))
								end
								xIp += band(rshift(w0, 8), 0xFF)
								continue
							end
						elseif kind == 9 then
							const form = rshift(w0, 24)
							const last = band(form, 1)
							if
								r32(xRT, slot) == rshift(lin + last, 12)
								and off + last <= rf64(S, sg + 16)
							then
								const phys = r32(xRT, slot + 4) + band(lin, 0xFFF)
								local v = if last == 0 then r8(MEM, phys) else r16(MEM, phys)
								if form == 2 then
									if v >= 0x80 then
										v += 0xFFFFFF00
									end
								elseif form == 3 and v >= 0x8000 then
									v += 0xFFFF0000
								end
								if w == 4 then
									w32(R, reg, v)
								else
									w16(R, reg, band(v, 0xFFFF))
								end
								xIp += band(rshift(w0, 8), 0xFF)
								continue
							end
						elseif
							sp32
							and r32(xRT, slot) == rshift(lin + w - 1, 12)
							and off + w - 1 <= rf64(S, sg + 16)
						then
							const phys = r32(xRT, slot + 4) + band(lin, 0xFFF)
							const sp = band(r32(R, SP_OFF) - w, M32)
							const to = rf64(S, SEG_SS) + sp
							const line = band(rshift(to, 9), 0x1FF8)
							if
								r32(xWT, line) == rshift(to + w - 1, 12)
								and sp + w - 1 <= rf64(S, SEG_SS + 16)
								and sp >= rf64(S, SEG_SS + 8)
							then
								const dest = r32(xWT, line + 4) + band(to, 0xFFF)
								if w == 4 then
									w32(MEM, dest, r32(MEM, phys))
								else
									w16(MEM, dest, r16(MEM, phys))
								end
								w32(R, SP_OFF, sp)
								xIp += band(rshift(w0, 8), 0xFF)
								continue
							end
						end
					end
				elseif kind == 18 then
					-------------------------------------------- Jcc
					const cc = rshift(w0, 24)
					const base = rshift(cc, 1)
					local v = false
					local go = true
					if base == 2 then
						v = if k ~= 0 then band(raw, m) == 0 else band(cpu.flags, 64) ~= 0
					elseif base == 1 or base == 3 then
						v = if k == 2 or k == 6
							then raw < 0
							elseif k == 1 then raw > m
							elseif k == 3 then false
							else band(cpu.flags, 1) ~= 0
						if base == 3 and not v then
							v = if k ~= 0 then band(raw, m) == 0 else band(cpu.flags, 64) ~= 0
						end
					elseif k == 2 and base >= 6 then
						const sign = rshift(m, 1) + 1
						const p, q = bxor(a, sign), bxor(b, sign)
						v = if base == 6 then p < q else p <= q
					elseif k == 3 and base >= 6 then
						const res = band(raw, m) -- OF is clear
						v = res > rshift(m, 1) or (base == 7 and res == 0)
					elseif k ~= 0 and base == 4 then
						v = band(raw, m) > rshift(m, 1)
					elseif k == 0 then
						const f = cpu.flags
						if base == 0 then
							v = band(f, 0x800) ~= 0
						elseif base == 4 then
							v = band(f, 0x80) ~= 0
						elseif base == 5 then
							v = band(f, 4) ~= 0
						else
							v = (band(f, 0x80) ~= 0) ~= (band(f, 0x800) ~= 0)
								or (base == 7 and band(f, 64) ~= 0)
						end
					else
						go = false
					end
					if go then
						xIp += band(rshift(w0, 8), 0xFF)
						if v == (band(cc, 1) == 0) then
							xIp = band(xIp + r32(U, u + 8), ipMask)
						end
						continue
					end
				elseif kind <= 17 then
					-------------------------------------------- registers only
					const w1 = r32(U, u + 4)
					const reg = band(rshift(w0, 16), 0xFF)
					const w = rshift(w1, 28)
					if kind == 13 then
						if w == 4 then
							w32(R, reg, r32(R, band(w1, 0xFF)))
						elseif w == 1 then
							w8(R, reg, r8(R, band(w1, 0xFF)))
						else
							w16(R, reg, r16(R, band(w1, 0xFF)))
						end
					elseif kind == 14 then
						if w == 4 then
							w32(R, reg, r32(U, u + 12))
						elseif w == 1 then
							w8(R, reg, r32(U, u + 12))
						else
							w16(R, reg, r32(U, u + 12))
						end
					elseif kind == 15 then
						const off = r32(R, band(w1, 0xFF))
							+ r32(R, band(rshift(w1, 8), 0xFF)) * band(rshift(w1, 24), 15)
							+ r32(U, u + 8)
						if w == 4 then
							w32(R, reg, band(off, if band(w1, 0x800000) == 0 then M32 else 0xFFFF))
						else
							w16(R, reg, band(off, 0xFFFF))
						end
					elseif kind == 16 then
						-- INC and DEC keep CF, which has to be in cpu.flags for that.
						if k == 1 or k == 2 or k == 3 or k == 6 then
							const carry = if k == 1
								then raw > m
								elseif k == 3 then false
								else raw < 0
							cpu.flags = band(cpu.flags, 0xFFFFFFFE) + (if carry then 1 else 0)
						end
						k = rshift(w0, 24)
						b = 1
						if w == 4 then
							a = r32(R, reg)
							raw = if k == 4 then a + 1 else a - 1
							m = M32
							w32(R, reg, band(raw, M32))
						elseif w == 1 then
							a = r8(R, reg)
							raw = if k == 4 then a + 1 else a - 1
							m = 0xFF
							w8(R, reg, band(raw, 0xFF))
						else
							a = r16(R, reg)
							raw = if k == 4 then a + 1 else a - 1
							m = 0xFFFF
							w16(R, reg, band(raw, 0xFFFF))
						end
					else
						const form = rshift(w0, 24)
						local v = if band(form, 1) == 0
							then r8(R, band(w1, 0xFF))
							else r16(R, band(w1, 0xFF))
						if form == 2 then
							if v >= 0x80 then
								v += 0xFFFFFF00
							end
						elseif form == 3 and v >= 0x8000 then
							v += 0xFFFF0000
						end
						if w == 4 then
							w32(R, reg, v)
						else
							w16(R, reg, band(v, 0xFFFF))
						end
					end
					xIp += band(rshift(w0, 8), 0xFF)
					continue
				elseif kind == 19 then
					-------------------------------------------- JMP
					const target = band(xIp + band(rshift(w0, 8), 0xFF) + r32(U, u + 8), ipMask)
					if target <= csLimit then
						xIp = target
						continue
					end
				elseif kind == 26 then
					-------------------------------------------- shifts
					const op = rshift(w0, 24)
					const reg = band(rshift(w0, 16), 0xFF)
					const w = rshift(r32(U, u + 4), 28)
					const cnt = r32(U, u + 12)
					const mask = if w == 4 then M32 elseif w == 1 then 0xFF else 0xFFFF
					const x = if w == 4
						then r32(R, reg)
						elseif w == 1 then r8(R, reg)
						else r16(R, reg)
					-- AF stays what the last operation made it.
					local f = band(cpu.flags, bnot(STATUS_FLAGS))
						+ (
							if k == 0
								then band(cpu.flags, 16)
								else band(bxor(a, b, band(raw, m)), 16)
						)
					local res
					if op == 4 then
						res = band(lshift(x, cnt), mask)
						f += band(rshift(x, w * 8 - cnt), 1)
						if cnt == 1 and band(bxor(x, res), rshift(mask, 1) + 1) ~= 0 then
							f += 0x800
						end
					else
						f += band(rshift(x, cnt - 1), 1)
						if op == 5 then
							res = rshift(x, cnt)
							if cnt == 1 and x > rshift(mask, 1) then
								f += 0x800
							end
						else
							res = band(
								bit32.arshift(
									if x > rshift(mask, 1) then bor(x, bnot(mask)) else x,
									cnt
								),
								mask
							)
						end
					end
					if res == 0 then
						f += 64
					elseif res > rshift(mask, 1) then
						f += 128
					end
					cpu.flags = f + parity[band(res, 0xFF)]
					k = 0
					if w == 4 then
						w32(R, reg, res)
					elseif w == 1 then
						w8(R, reg, res)
					else
						w16(R, reg, res)
					end
					xIp += band(rshift(w0, 8), 0xFF)
					continue
				elseif kind >= 27 then
					-------------------------------------------- INC/DEC [m], CALL/JMP to a pointer
					const w1 = r32(U, u + 4)
					const w = rshift(w1, 28)
					const op = rshift(w0, 24)
					local phys = -1
					if op ~= 1 then
						const sg = band(rshift(w1, 16), 0x7F)
						const off = band(
							r32(R, band(w1, 0xFF))
								+ r32(R, band(rshift(w1, 8), 0xFF)) * band(rshift(w1, 24), 15)
								+ r32(U, u + 8),
							if band(w1, 0x800000) == 0 then M32 else 0xFFFF
						)
						const lin = rf64(S, sg) + off
						const slot = band(rshift(lin, 9), 0x1FF8)
						const T = if kind == 27 then xWT else xRT
						if
							r32(T, slot) == rshift(lin + w - 1, 12)
							and off + w - 1 <= rf64(S, sg + 16)
							and off >= rf64(S, sg + 8)
						then
							phys = r32(T, slot + 4) + band(lin, 0xFFF)
						end
					end
					if kind == 27 then
						if phys >= 0 then
							const x = if w == 4
								then r32(MEM, phys)
								elseif w == 1 then r8(MEM, phys)
								else r16(MEM, phys)
							if k == 1 or k == 2 or k == 3 or k == 6 then
								const carry = if k == 1
									then raw > m
									elseif k == 3 then false
									else raw < 0
								cpu.flags = band(cpu.flags, 0xFFFFFFFE) + (if carry then 1 else 0)
							end
							k = op
							a = x
							b = 1
							raw = if op == 4 then x + 1 else x - 1
							if w == 4 then
								m = M32
								w32(MEM, phys, band(raw, M32))
							elseif w == 1 then
								m = 0xFF
								w8(MEM, phys, band(raw, 0xFF))
							else
								m = 0xFFFF
								w16(MEM, phys, band(raw, 0xFFFF))
							end
							xIp += band(rshift(w0, 8), 0xFF)
							continue
						end
					elseif phys >= 0 or op == 1 then
						const reg = band(rshift(w0, 16), 0xFF)
						const target = if op == 1
							then (if w == 4 then r32(R, reg) else r16(R, reg))
							elseif w == 4 then r32(MEM, phys)
							else r16(MEM, phys)
						if target <= csLimit then
							if kind == 29 then
								xIp = target
								continue
							end
							const sp = if sp32
								then band(r32(R, SP_OFF) - w, M32)
								else band(r16(R, SP_OFF) - w, 0xFFFF)
							const lin = rf64(S, SEG_SS) + sp
							const slot = band(rshift(lin, 9), 0x1FF8)
							if
								r32(xWT, slot) == rshift(lin + w - 1, 12)
								and sp + w - 1 <= rf64(S, SEG_SS + 16)
								and sp >= rf64(S, SEG_SS + 8)
							then
								const back = xIp + band(rshift(w0, 8), 0xFF)
								const to = r32(xWT, slot + 4) + band(lin, 0xFFF)
								if w == 4 then
									w32(MEM, to, back)
								else
									w16(MEM, to, band(back, 0xFFFF))
								end
								if sp32 then
									w32(R, SP_OFF, sp)
								else
									w16(R, SP_OFF, sp)
								end
								xIp = target
								continue
							end
						end
					end
				else
					-------------------------------------------- stack
					const w = rshift(r32(U, u + 4), 28)
					const wide = sp32
					const reg = band(rshift(w0, 16), 0xFF)
					const nextIp = xIp + band(rshift(w0, 8), 0xFF)
					if kind == 22 or kind >= 24 then
						const from = if kind == 25 then 20 else SP_OFF
						const sp = if wide then r32(R, from) else r16(R, from)
						const lin = rf64(S, SEG_SS) + sp
						const slot = band(rshift(lin, 9), 0x1FF8)
						if
							r32(xRT, slot) == rshift(lin + w - 1, 12)
							and sp + w - 1 <= rf64(S, SEG_SS + 16)
							and sp >= rf64(S, SEG_SS + 8)
						then
							const phys = r32(xRT, slot + 4) + band(lin, 0xFFF)
							const v = if w == 4 then r32(MEM, phys) else r16(MEM, phys)
							const up = sp + w + (if kind == 24 then r32(U, u + 12) else 0)
							if kind ~= 24 or v <= csLimit then
								if wide then
									w32(R, SP_OFF, band(up, M32))
								else
									w16(R, SP_OFF, band(up, 0xFFFF))
								end
								if kind == 24 then
									xIp = v
									continue
								end
								const to = if kind == 25 then 20 else reg
								if w == 4 then
									w32(R, to, v)
								else
									w16(R, to, v)
								end
								xIp = nextIp
								continue
							end
						end
					else
						const sp = if wide
							then band(r32(R, SP_OFF) - w, M32)
							else band(r16(R, SP_OFF) - w, 0xFFFF)
						const target = if kind == 23
							then band(nextIp + r32(U, u + 8), ipMask)
							else nextIp
						const lin = rf64(S, SEG_SS) + sp
						const slot = band(rshift(lin, 9), 0x1FF8)
						if
							r32(xWT, slot) == rshift(lin + w - 1, 12)
							and sp + w - 1 <= rf64(S, SEG_SS + 16)
							and sp >= rf64(S, SEG_SS + 8)
							and (kind ~= 23 or target <= csLimit)
						then
							const phys = r32(xWT, slot + 4) + band(lin, 0xFFF)
							const v = if kind == 20
								then r32(R, reg)
								elseif kind == 21 then r32(U, u + 12)
								else nextIp
							if w == 4 then
								w32(MEM, phys, v)
							else
								w16(MEM, phys, band(v, 0xFFFF))
							end
							if wide then
								w32(R, SP_OFF, sp)
							else
								w16(R, SP_OFF, sp)
							end
							xIp = target
							continue
						end
					end
				end
			end

			-- Everything else runs outside the loop, on the shared state.
			ip = xIp
			n = xN
			lk = k
			la = a
			lb = b
			lraw = raw
			lm = m
			if at ~= 0 then
				xOps[at]()
			else
				miss()
			end
			xIp = ip
			xN = n
			xLim = lim
			xLo = lo
			xHi = hi
			xDelta = delta
			xMap = map
			xOps = ops
			U = page.uops
			xRT = RT
			xWT = WT
			k = lk
			a = la
			b = lb
			raw = lraw
			m = lm
		end
		ip = xIp
		n = xN
		lk = k
		la = a
		lb = b
		lraw = raw
		lm = m
		if lk ~= 0 then
			syncFlags()
		end
		cpu.ip = ip
		cpu.tsc += n - retired
		return n
	end

	-- Instruction number n of the run threw; everything before it retired.
	local function abort(): number
		lk = 0
		lo, hi = 1, 0
		if n > retired then
			cpu.tsc += n - 1 - retired
		end
		return n
	end

	return {
		run = run,
		abort = abort,
		stats = function()
			return { cached = cached, flushes = flushes, slow = slowSteps }
		end,
	}
end

return Fast
