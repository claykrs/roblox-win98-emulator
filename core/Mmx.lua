--!native
--!optimize 2
--!strict
-- Mmx.lua -- the MMX instructions of a Pentium MMX (P55C).
--
-- MM0-MM7 are the significands of the physical x87 registers, so they live in
-- core/Fpu.lua and FNSAVE/FRSTOR switch them between tasks. Every MMX
-- instruction but EMMS sets TOP to 0 and marks all registers in use; writing
-- one also sets its sign and exponent to ones.
--
-- OPS holds the arithmetic as plain functions of (destination, source) halves.
-- Lanes inside a half are computed together: masking each lane's top bit keeps
-- carries from crossing lanes, and the top bits are put back afterwards.
-- tests/MmxTests.lua checks every function against results from a real CPU.

const band, bor, bxor, bnot = bit32.band, bit32.bor, bit32.bxor, bit32.bnot
const lshift, rshift, arshift = bit32.lshift, bit32.rshift, bit32.arshift

const TAG_SPECIAL = 2
const NAN_EXP = 0x7FFF

type Op = (dh: number, dl: number, sh: number, sl: number) -> (number, number)
type Half = (d: number, s: number) -> number

const Mmx = {}

const OPS: { [number]: Op } = {}
Mmx.OPS = OPS

-- Operations that treat both halves alike.
const HALVES: { [number]: Half } = {}
Mmx.HALVES = HALVES -- the same functions for core/Fast.lua, without a call in between
local function halves(op: number, f: Half)
	HALVES[op] = f
	OPS[op] = function(dh, dl, sh, sl)
		return f(dh, sh), f(dl, sl)
	end
end

---------------------------------------------------------------------
-- add, subtract, compare on bytes and words
---------------------------------------------------------------------

-- top: the top bit of every lane; low: its other bits; shift moves a top bit to
-- bit 0 of its lane, and `ones` times that bit fills the lane.
local function laneOps(codes: { number }, top: number, low: number, shift: number, ones: number)
	local function add(d: number, s: number): number
		return bxor(band(d, low) + band(s, low), band(bxor(d, s), top))
	end
	local function sub(d: number, s: number): number
		return bxor(bor(d, top) - band(s, low), band(bxor(d, bnot(s)), top))
	end
	-- Fill each lane whose top bit is set in x.
	local function fill(x: number): number
		return rshift(band(x, top), shift) * ones
	end
	-- The largest or smallest signed value, by the sign of d.
	local function limit(d: number): number
		return low + rshift(band(d, top), shift)
	end

	halves(codes[1], add)
	halves(codes[2], sub)
	halves(codes[3], function(d, s) -- PADDUS
		const sum = add(d, s)
		return bor(sum, fill(bor(band(d, s), band(bor(d, s), bnot(sum)))))
	end)
	halves(codes[4], function(d, s) -- PSUBUS
		const diff = sub(d, s)
		return band(diff, bnot(fill(bor(band(bnot(d), s), band(bnot(bxor(d, s)), diff)))))
	end)
	halves(codes[5], function(d, s) -- PADDS
		const sum = add(d, s)
		const over = fill(band(bnot(bxor(d, s)), bxor(d, sum)))
		return bor(band(sum, bnot(over)), band(limit(d), over))
	end)
	halves(codes[6], function(d, s) -- PSUBS
		const diff = sub(d, s)
		const over = fill(band(bxor(d, s), bxor(d, diff)))
		return bor(band(diff, bnot(over)), band(limit(d), over))
	end)
	halves(codes[7], function(d, s) -- PCMPEQ
		const x = bxor(d, s)
		return fill(bnot(bor(band(x, low) + low, x)))
	end)
	halves(codes[8], function(d, s) -- PCMPGT: s - d borrows, or the signs decide
		const diff = sub(s, d)
		return fill(bor(band(s, bnot(d)), band(bnot(bxor(s, d)), diff)))
	end)
end

laneOps({ 0xFC, 0xF8, 0xDC, 0xD8, 0xEC, 0xE8, 0x74, 0x64 }, 0x80808080, 0x7F7F7F7F, 7, 0xFF)
laneOps({ 0xFD, 0xF9, 0xDD, 0xD9, 0xED, 0xE9, 0x75, 0x65 }, 0x80008000, 0x7FFF7FFF, 15, 0xFFFF)

halves(0xFE, function(d, s) -- PADDD
	return band(d + s, 0xFFFFFFFF)
end)
halves(0xFA, function(d, s) -- PSUBD
	return band(d - s, 0xFFFFFFFF)
end)
halves(0x76, function(d, s) -- PCMPEQD
	return if d == s then 0xFFFFFFFF else 0
end)
halves(0x66, function(d, s) -- PCMPGTD
	return if bxor(d, 0x80000000) > bxor(s, 0x80000000) then 0xFFFFFFFF else 0
end)

---------------------------------------------------------------------
-- multiply and logic
---------------------------------------------------------------------

-- the signed upper and lower word of a half
local function upper(x: number): number
	return if x >= 0x80000000 then rshift(x, 16) - 0x10000 else rshift(x, 16)
end
local function lower(x: number): number
	const w = band(x, 0xFFFF)
	return if w >= 0x8000 then w - 0x10000 else w
end

halves(0xD5, function(d, s) -- PMULLW
	return bor(
		lshift(rshift(d, 16) * rshift(s, 16), 16),
		band(band(d, 0xFFFF) * band(s, 0xFFFF), 0xFFFF)
	)
end)
halves(0xE5, function(d, s) -- PMULHW
	return bor(
		band(upper(d) * upper(s), 0xFFFF0000),
		rshift(band(lower(d) * lower(s), 0xFFFFFFFF), 16)
	)
end)
halves(0xF5, function(d, s) -- PMADDWD
	return band(upper(d) * upper(s) + lower(d) * lower(s), 0xFFFFFFFF)
end)
halves(0xDB, function(d, s) -- PAND
	return band(d, s)
end)
halves(0xDF, function(d, s) -- PANDN
	return band(bnot(d), s)
end)
halves(0xEB, function(d, s) -- POR
	return bor(d, s)
end)
halves(0xEF, function(d, s) -- PXOR
	return bxor(d, s)
end)

---------------------------------------------------------------------
-- shifts: the count is the whole 64-bit source
---------------------------------------------------------------------

local function shifts(op: number, bits: number, f: (x: number, n: number) -> number)
	OPS[op] = function(dh, dl, sh, sl)
		const n = if sh ~= 0 or sl > bits then bits else sl
		return f(dh, n), f(dl, n)
	end
end

shifts(0xD1, 16, function(x, n) -- PSRLW
	return bor(band(rshift(x, n), 0xFFFF0000), rshift(band(x, 0xFFFF), n))
end)
shifts(0xE1, 15, function(x, n) -- PSRAW
	return bor(band(arshift(x, n), 0xFFFF0000), rshift(arshift(lshift(x, 16), n), 16))
end)
shifts(0xF1, 16, function(x, n) -- PSLLW
	return bor(lshift(band(x, 0xFFFF0000), n), band(lshift(x, n), 0xFFFF))
end)
shifts(0xD2, 32, rshift) -- PSRLD
shifts(0xE2, 31, arshift) -- PSRAD
shifts(0xF2, 32, lshift) -- PSLLD
OPS[0xD3] = function(dh, dl, sh, sl) -- PSRLQ
	if sh ~= 0 or sl >= 64 then
		return 0, 0
	elseif sl >= 32 then
		return 0, rshift(dh, sl - 32)
	end
	return rshift(dh, sl), bor(rshift(dl, sl), lshift(dh, 32 - sl))
end
OPS[0xF3] = function(dh, dl, sh, sl) -- PSLLQ
	if sh ~= 0 or sl >= 64 then
		return 0, 0
	elseif sl >= 32 then
		return lshift(dl, sl - 32), 0
	end
	return bor(lshift(dh, sl), rshift(dl, 32 - sl)), lshift(dl, sl)
end

---------------------------------------------------------------------
-- pack and unpack
---------------------------------------------------------------------

local function signedByte(w: number): number
	return band(if w > 127 then 127 elseif w < -128 then -128 else w, 0xFF)
end
local function unsignedByte(w: number): number
	return if w > 255 then 255 elseif w < 0 then 0 else w
end
local function signedWord(x: number): number
	const v = if x >= 0x80000000 then x - 0x100000000 else x
	return band(if v > 32767 then 32767 elseif v < -32768 then -32768 else v, 0xFFFF)
end
local function packBytes(op: number, clamp: (w: number) -> number)
	local function pack(hi: number, lo: number): number
		return bor(
			lshift(clamp(upper(hi)), 24),
			lshift(clamp(lower(hi)), 16),
			lshift(clamp(upper(lo)), 8),
			clamp(lower(lo))
		)
	end
	OPS[op] = function(dh, dl, sh, sl)
		return pack(sh, sl), pack(dh, dl)
	end
end
packBytes(0x63, signedByte) -- PACKSSWB
packBytes(0x67, unsignedByte) -- PACKUSWB
OPS[0x6B] = function(dh, dl, sh, sl) -- PACKSSDW
	return bor(lshift(signedWord(sh), 16), signedWord(sl)),
		bor(lshift(signedWord(dh), 16), signedWord(dl))
end

-- the low two bytes of x, each in its own word
local function spread(x: number): number
	return band(bor(x, lshift(x, 8)), 0x00FF00FF)
end
local function unpackBytes(d: number, s: number): (number, number)
	return bor(spread(rshift(d, 16)), lshift(spread(rshift(s, 16)), 8)),
		bor(spread(band(d, 0xFFFF)), lshift(spread(band(s, 0xFFFF)), 8))
end
local function unpackWords(d: number, s: number): (number, number)
	return bor(band(s, 0xFFFF0000), rshift(d, 16)), bor(lshift(s, 16), band(d, 0xFFFF))
end
OPS[0x60] = function(_dh, dl, _sh, sl) -- PUNPCKLBW
	return unpackBytes(dl, sl)
end
OPS[0x61] = function(_dh, dl, _sh, sl) -- PUNPCKLWD
	return unpackWords(dl, sl)
end
OPS[0x62] = function(_dh, dl, _sh, sl) -- PUNPCKLDQ
	return sl, dl
end
OPS[0x68] = function(dh, _dl, sh, _sl) -- PUNPCKHBW
	return unpackBytes(dh, sh)
end
OPS[0x69] = function(dh, _dl, sh, _sl) -- PUNPCKHWD
	return unpackWords(dh, sh)
end
OPS[0x6A] = function(dh, _dl, sh, _sl) -- PUNPCKHDQ
	return sh, dh
end
OPS[0x6F] = function(_dh, _dl, sh, sl) -- MOVQ mm, mm/m64
	return sh, sl
end

---------------------------------------------------------------------
-- execution
---------------------------------------------------------------------

-- 0F 71/72/73 by /reg: the shift with an immediate count
const SHIFT_GROUPS: { [number]: { [number]: number } } = {
	[0x71] = { [2] = 0xD1, [4] = 0xE1, [6] = 0xF1 },
	[0x72] = { [2] = 0xD2, [4] = 0xE2, [6] = 0xF2 },
	[0x73] = { [2] = 0xD3, [6] = 0xF3 },
}

Mmx.SHIFT_GROUPS = SHIFT_GROUPS

-- The second opcode bytes this module executes.
Mmx.CODES = { 0x6E, 0x71, 0x72, 0x73, 0x77, 0x7E, 0x7F } :: { number }
for op in OPS do
	table.insert(Mmx.CODES, op)
end

local function enter(fpu: any)
	if not fpu.mmx then
		fpu:enterMmx()
	end
end

local function set(fpu: any, index: number, hi: number, lo: number)
	fpu.rHi[index] = hi
	fpu.rLo[index] = lo
	fpu.rSign[index] = 1
	fpu.rExp[index] = NAN_EXP
	fpu.tags[index] = TAG_SPECIAL
end

-- Runs 0F `op`; false when the encoding is undefined. The caller has checked
-- CR0 and pending x87 errors, and put a shift group's count in e.imm.
function Mmx.execute(fpu: any, cpu: any, op: number, e: any): boolean
	const reg, rm = e.reg, e.rm
	const register = e.mod == 3
	const f = OPS[op]
	if f then
		local hi, lo
		if register then
			hi, lo = fpu.rHi[rm], fpu.rLo[rm]
		elseif op >= 0x60 and op <= 0x62 then
			-- The low unpacks read only 32 bits.
			hi, lo = 0, cpu:read32(cpu:linear(e.seg, e.off, 4))
		else
			const address = cpu:linear(e.seg, e.off, 8)
			lo = cpu:read32(address)
			hi = cpu:read32(address + 4)
		end
		enter(fpu)
		hi, lo = f(fpu.rHi[reg], fpu.rLo[reg], hi, lo)
		set(fpu, reg, hi, lo)
	elseif op == 0x7F then -- MOVQ mm/m64, mm
		const hi, lo = fpu.rHi[reg], fpu.rLo[reg]
		if register then
			enter(fpu)
			set(fpu, rm, hi, lo)
		else
			const address = cpu:linear(e.seg, e.off, 8)
			cpu:write32(address, lo)
			cpu:write32(address + 4, hi)
			enter(fpu)
		end
	elseif op == 0x6E then -- MOVD mm, r/m32
		const value = cpu:readRM32(e)
		enter(fpu)
		set(fpu, reg, 0, value)
	elseif op == 0x7E then -- MOVD r/m32, mm
		cpu:writeRM32(e, fpu.rLo[reg])
		enter(fpu)
	else
		const code = SHIFT_GROUPS[op][reg]
		if not register or not code then
			return false
		end
		const hi, lo = OPS[code](fpu.rHi[rm], fpu.rLo[rm], 0, e.imm)
		enter(fpu)
		set(fpu, rm, hi, lo)
	end
	return true
end

return Mmx
