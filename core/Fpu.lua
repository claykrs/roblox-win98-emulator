--!native
--!optimize 2
--!strict
-- Fpu.lua -- 486 x87 with true 80-bit extended precision.
--
-- Registers hold exact 80-bit extended values: a 15-bit biased exponent, a
-- sign bit and a 64-bit explicit-integer significand stored as two 32-bit
-- halves. Add/sub/mul/div/sqrt/prem/scale run in software on those integers
-- with a 32-bit extension limb (guard bits plus sticky), honoring the control
-- word's precision control (24/53/64) and all four rounding modes, with
-- IE/DE/ZE/OE/UE/PE raised per the masked/unmasked exception rules.
-- Transcendental results (FSIN/FCOS/FPTAN/F2XM1/FYL2X/FYL2XP1/FPATAN) are
-- computed at double precision and widened losslessly: accurate to about 53
-- bits, not the full 64.

const band, bor = bit32.band, bit32.bor
const bxor, bnot = bit32.bxor, bit32.bnot
const lshift, rshift = bit32.lshift, bit32.rshift
const countlz = bit32.countlz
const floor = math.floor

const C0 = 0x0100
const C1 = 0x0200
const C2 = 0x0400
const C3 = 0x4000
const NOT_TOP = 0xC7FF
const NOT_C1 = 0xFDFF
const NOT_COND = 0xB8FF
const UNORDERED = 0x4500 -- C3, C2 and C0
const IE = 0x0001
const DE = 0x0002
const ZE = 0x0004
const OE = 0x0008
const UE = 0x0010
const PE = 0x0020
const SF = 0x0040
const ES = 0x8080 -- error summary, mirrored in the 8087's old busy bit
const PE_C1 = 0x0220
const CARRY = 0x10000 -- roundMantissa only: the significand wrapped to 1.0
const DEFAULT_CONTROL = 0x037F
const CONTROL_BITS = 0x1F3F -- bits 13-15 and 7 read back 0 ...
const CONTROL_FIXED = 0x0040 -- ... and bit 6 always reads back 1
const PC_MASK = 0x0300
const PC_24 = 0x0000
const PC_53 = 0x0200
const RC_MASK = 0x0C00
const RC_DOWN = 0x0400
const RC_UP = 0x0800

const TAG_VALID = 0
const TAG_ZERO = 1
const TAG_SPECIAL = 2
const TAG_EMPTY = 3

const TWO32 = 4294967296
const HALF = 0x80000000
const BIAS = 16383
const NAN_EXP = 0x7FFF
const NAN_TOP_HI = 0xC0000000
-- an unmasked overflow/underflow delivers the result with its exponent wrapped
const WRAP = 24576

-- operand classes
const FINITE = 0
const ZERO = 1
const INFINITY = 2
const QNAN = 3
const SNAN = 4
const UNSUPPORTED = 5

-- shared 8-byte buffer for double bit conversion
const cvt = buffer.create(8)

-- Set when the current instruction raised an unmasked #IS, #IA, #Z or #D:
-- such an instruction leaves its operands, the stack and memory untouched.
local blocked = false

const Fpu = {}
Fpu.__index = Fpu

type Handler = (self: any, cpu: any, e: any) -> ()

export type Fpu = typeof(setmetatable(
	{} :: {
		rSign: { number },
		rExp: { number },
		rHi: { number },
		rLo: { number },
		tags: { number },
		top: number,
		control: number,
		status: number,
		invalidCount: number,
		stackFaultCount: number,
		pendingMf: boolean,
		instIP: number,
		instCS: number,
		dataIP: number,
		dataDS: number,
		fop: number,
		canonical: boolean,
		mmx: boolean, -- the last instruction here was an MMX one
		reset: (self: Fpu) -> (),
		st: (self: Fpu, index: number) -> number,
		tagWord: (self: Fpu) -> number,
		wait: (self: Fpu, cpu: any) -> (),
		enterMmx: (self: Fpu) -> (),
		emms: (self: Fpu) -> (),
		execute: (self: Fpu, cpu: any, opcode: number, e: any) -> (),
		run: (
			self: Fpu,
			cpu: any,
			handler: Handler,
			e: any,
			ip: number,
			cs: number,
			ds: number,
			fop: number
		) -> (),
		setControl: (self: Fpu, control: number) -> (),
	},
	Fpu
))

---------------------------------------------------------------------
-- 64-bit shifts on 32-bit limbs
---------------------------------------------------------------------

-- shift right by n >= 0; the third result is the next 32 bits below, with
-- everything lower folded into its bit 0 as a sticky bit
local function shiftRight(hi: number, lo: number, n: number): (number, number, number)
	if n < 32 then
		if n == 0 then
			return hi, lo, 0
		end
		return rshift(hi, n), bor(rshift(lo, n), lshift(hi, 32 - n)), lshift(lo, 32 - n)
	end
	if n < 64 then
		const k = n - 32
		local x = if k == 0 then lo else bor(lshift(hi, 32 - k), rshift(lo, k))
		if k ~= 0 and lshift(lo, 32 - k) ~= 0 then
			x = bor(x, 1)
		end
		return 0, rshift(hi, k), x
	end
	if n == 64 then
		return 0, 0, if lo ~= 0 then bor(hi, 1) else hi
	end
	-- a quarter ulp still matters after a one-bit renormalisation
	if n == 65 then
		return 0, 0, if lo ~= 0 or hi % 2 == 1 then bor(rshift(hi, 1), 1) else rshift(hi, 1)
	end
	return 0, 0, if hi ~= 0 or lo ~= 0 then 1 else 0
end

local function shiftLeft(hi: number, lo: number, n: number): (number, number)
	if n >= 32 then
		return lshift(lo, n - 32), 0
	end
	if n == 0 then
		return hi, lo
	end
	return bor(lshift(hi, n), rshift(lo, 32 - n)), lshift(lo, n)
end

-- move a nonzero significand's leading one up to bit 63; a zero exponent field
-- means the same scale as exponent 1
local function normalize(e: number, hi: number, lo: number): (number, number, number)
	if e == 0 then
		e = 1
	end
	if hi >= HALF then
		return e, hi, lo
	end
	const n = if hi ~= 0 then countlz(hi) else 32 + countlz(lo)
	hi, lo = shiftLeft(hi, lo, n)
	return e - n, hi, lo
end

---------------------------------------------------------------------
-- exceptions, tags and the register stack
---------------------------------------------------------------------

local function raise(self: Fpu, bits: number)
	const unmasked = band(bits, 0x3F, bnot(self.control))
	if unmasked ~= 0 then
		bits = bor(bits, ES)
		self.pendingMf = true
		if band(unmasked, bor(IE, DE, ZE)) ~= 0 then
			blocked = true
		end
	end
	self.status = bor(self.status, bits)
end

-- the summary bit follows the masks whenever either word is loaded
local function refreshPending(self: Fpu)
	if band(self.status, 0x3F, bnot(self.control)) ~= 0 then
		self.status = bor(self.status, ES)
		self.pendingMf = true
	else
		self.status = band(self.status, 0x7F7F)
		self.pendingMf = false
	end
end

local function invalid(self: Fpu)
	self.invalidCount += 1
	raise(self, IE)
end

-- C1 tells the two stack faults apart: 0 underflow, 1 overflow
local function stackUnderflow(self: Fpu)
	self.stackFaultCount += 1
	self.status = band(self.status, NOT_C1)
	raise(self, bor(IE, SF))
end

local function stackOverflow(self: Fpu)
	self.stackFaultCount += 1
	raise(self, bor(IE, SF, C1))
end

local function tagFor(e: number, hi: number, lo: number): number
	if e == 0 then
		return if hi == 0 and lo == 0 then TAG_ZERO else TAG_SPECIAL
	end
	return if e == NAN_EXP or hi < HALF then TAG_SPECIAL else TAG_VALID
end

local function setPhysical(self: Fpu, p: number, s: number, e: number, hi: number, lo: number)
	self.rSign[p] = s
	self.rExp[p] = e
	self.rHi[p] = hi
	self.rLo[p] = lo
	self.tags[p] = if hi >= HALF and e ~= 0 and e ~= NAN_EXP then TAG_VALID else tagFor(e, hi, lo)
end

local function setTop(self: Fpu, top: number)
	self.top = top
	self.status = bor(band(self.status, NOT_TOP), lshift(top, 11))
end

local function pop(self: Fpu)
	const top = self.top
	self.tags[top] = TAG_EMPTY
	setTop(self, band(top + 1, 7))
end

-- an overflowing push still moves TOP and delivers the indefinite NaN
local function push(self: Fpu, s: number, e: number, hi: number, lo: number)
	const top = band(self.top + 7, 7)
	if self.tags[top] ~= TAG_EMPTY then
		stackOverflow(self)
		if blocked then
			return
		end
		s, e, hi, lo = 1, NAN_EXP, NAN_TOP_HI, 0
	else
		self.status = band(self.status, NOT_C1)
	end
	setPhysical(self, top, s, e, hi, lo)
	setTop(self, top)
end

-- deliver an instruction's result to a physical register unless it was blocked
local function deliver(self: Fpu, p: number, s: number, e: number, hi: number, lo: number)
	if not blocked then
		setPhysical(self, p, s, e, hi, lo)
	end
end

local function classOf(e: number, hi: number, lo: number): number
	if e == NAN_EXP then
		if hi >= NAN_TOP_HI then
			return QNAN
		end
		if hi < HALF then
			return UNSUPPORTED -- pseudo-infinity or pseudo-NaN
		end
		return if hi == HALF and lo == 0 then INFINITY else SNAN
	end
	if hi >= HALF then
		return FINITE
	end
	if e ~= 0 then
		return UNSUPPORTED -- unnormal: the 387 dropped support for these
	end
	return if hi == 0 and lo == 0 then ZERO else FINITE
end

---------------------------------------------------------------------
-- rounding
---------------------------------------------------------------------

-- does a significand with extension x (2^31 = half an ulp) round away?
local function roundsUp(control: number, s: number, odd: boolean, x: number): boolean
	if x == 0 then
		return false
	end
	const rc = band(control, RC_MASK)
	if rc == 0 then
		return x > HALF or (x == HALF and odd)
	end
	return rc == (if s == 1 then RC_DOWN else RC_UP)
end

-- round hi:lo:x to the control word's precision. The third result collects the
-- PE and C1 status bits, plus CARRY when the significand wrapped to 1.0.
local function roundMantissa(
	control: number,
	s: number,
	hi: number,
	lo: number,
	x: number
): (number, number, number)
	const pc = band(control, PC_MASK)
	local loStep, hiStep = 1, 0
	local odd: boolean
	if pc == PC_53 then
		const rest = band(lo, 0x7FF)
		x = if x ~= 0 then bor(lshift(rest, 21), 1) else lshift(rest, 21)
		lo -= rest
		loStep = 0x800
		odd = band(lo, 0x800) ~= 0
	elseif pc == PC_24 then
		const rest = band(hi, 0xFF)
		x = if x ~= 0 or lo ~= 0 then bor(lshift(rest, 24), 1) else lshift(rest, 24)
		hi -= rest
		lo = 0
		loStep, hiStep = 0, 0x100
		odd = band(hi, 0x100) ~= 0
	else
		odd = lo % 2 == 1
	end
	if x == 0 then
		return hi, lo, 0
	end
	if not roundsUp(control, s, odd, x) then
		return hi, lo, PE
	end
	lo += loStep
	hi += hiStep
	if lo == TWO32 then
		lo = 0
		hi += 1
	end
	if hi == TWO32 then
		return HALF, 0, PE_C1 + CARRY
	end
	return hi, lo, PE_C1
end

-- results whose exponent may leave the normal range
local function roundPackExtreme(
	self: Fpu,
	s: number,
	e: number,
	hi: number,
	lo: number,
	x: number
): (number, number, number, number)
	const control = self.control
	self.status = band(self.status, NOT_C1)
	local rhi, rlo, flags = roundMantissa(control, s, hi, lo, x)
	local re = e
	if flags >= CARRY then
		flags -= CARRY
		re += 1
	end
	if re >= NAN_EXP then
		if band(control, OE) == 0 and re - WRAP < NAN_EXP then
			raise(self, bor(OE, flags))
			return s, re - WRAP, rhi, rlo
		end
		const rc = band(control, RC_MASK)
		if rc == 0 or rc == (if s == 1 then RC_DOWN else RC_UP) then
			raise(self, bor(OE, PE_C1))
			return s, NAN_EXP, HALF, 0
		end
		raise(self, bor(OE, PE))
		const pc = band(control, PC_MASK)
		if pc == PC_24 then
			return s, NAN_EXP - 1, 0xFFFFFF00, 0
		end
		return s, NAN_EXP - 1, 0xFFFFFFFF, if pc == PC_53 then 0xFFFFF800 else 0xFFFFFFFF
	end
	if re < 1 then
		-- tiny after rounding
		if band(control, UE) == 0 and re + WRAP > 0 then
			raise(self, bor(UE, flags))
			return s, re + WRAP, rhi, rlo
		end
		local dhi, dlo, dx = shiftRight(hi, lo, 1 - e)
		if x ~= 0 then
			dx = bor(dx, 1)
		end
		dhi, dlo, flags = roundMantissa(control, s, dhi, dlo, dx)
		if flags ~= 0 then
			raise(self, bor(UE, flags))
		end
		return s, if dhi >= HALF then 1 else 0, dhi, dlo
	end
	if flags ~= 0 then
		raise(self, flags)
	end
	return s, re, rhi, rlo
end

-- round the normalized value hi:lo:x (biased exponent e, any integer)
local function roundPack(
	self: Fpu,
	s: number,
	e: number,
	hi: number,
	lo: number,
	x: number
): (number, number, number, number)
	if e < 1 or e >= NAN_EXP - 1 then
		return roundPackExtreme(self, s, e, hi, lo, x)
	end
	const control = self.control
	local flags = 0
	if x ~= 0 or band(control, PC_MASK) ~= PC_MASK then
		hi, lo, flags = roundMantissa(control, s, hi, lo, x)
		if flags >= CARRY then
			flags -= CARRY
			e += 1
		end
		if flags ~= 0 and band(control, PE) == 0 then
			flags = bor(flags, ES)
			self.pendingMf = true
		end
	end
	self.status = bor(band(self.status, NOT_C1), flags)
	return s, e, hi, lo
end

-- FSCALE and FPREM ignore precision control
local function roundPack64(
	self: Fpu,
	s: number,
	e: number,
	hi: number,
	lo: number
): (number, number, number, number)
	const control = self.control
	self.control = bor(control, PC_MASK)
	const rs, re, rhi, rlo = roundPack(self, s, e, hi, lo, 0)
	self.control = control
	return rs, re, rhi, rlo
end

---------------------------------------------------------------------
-- NaNs
---------------------------------------------------------------------

local function indefinite(self: Fpu): (number, number, number, number)
	invalid(self)
	return 1, NAN_EXP, NAN_TOP_HI, 0
end

-- at least one operand is a NaN or unsupported. The x87 rule: a lone NaN
-- wins; a quiet one beats a signalling one; otherwise the larger significand,
-- and the positive one of two equal significands.
local function propagateNan(
	self: Fpu,
	ka: number,
	sa: number,
	ha: number,
	la: number,
	kb: number,
	sb: number,
	hb: number,
	lb: number
): (number, number, number, number)
	if ka == UNSUPPORTED or kb == UNSUPPORTED then
		return indefinite(self)
	end
	if ka == SNAN or kb == SNAN then
		invalid(self)
	end
	local first: boolean
	if ka < QNAN or kb < QNAN then
		first = ka >= QNAN
	elseif ka ~= kb then
		first = ka == QNAN
	elseif ha ~= hb then
		first = ha > hb
	elseif la ~= lb then
		first = la > lb
	else
		first = sa == 0
	end
	if first then
		return sa, NAN_EXP, bor(ha, NAN_TOP_HI), la
	end
	return sb, NAN_EXP, bor(hb, NAN_TOP_HI), lb
end

---------------------------------------------------------------------
-- arithmetic on normalized finite operands
---------------------------------------------------------------------

local function addFinite(
	self: Fpu,
	sa: number,
	ea: number,
	ha: number,
	la: number,
	sb: number,
	eb: number,
	hb: number,
	lb: number
): (number, number, number, number)
	if ea < eb or (ea == eb and (ha < hb or (ha == hb and la < lb))) then
		sa, ea, ha, la, sb, eb, hb, lb = sb, eb, hb, lb, sa, ea, ha, la
	end
	local x = 0
	if ea ~= eb then
		hb, lb, x = shiftRight(hb, lb, ea - eb)
	end
	if sa == sb then
		local lo = la + lb
		local hi = ha + hb
		if lo >= TWO32 then
			lo -= TWO32
			hi += 1
		end
		if hi >= TWO32 then
			x = bor(rshift(x, 1), band(x, 1), lshift(lo, 31))
			lo = bor(rshift(lo, 1), lshift(hi - TWO32, 31))
			hi = bor(rshift(hi - TWO32, 1), HALF)
			ea += 1
		end
		return roundPack(self, sa, ea, hi, lo, x)
	end
	local lo = la - lb
	local hi = ha - hb
	if x ~= 0 then
		x = TWO32 - x
		lo -= 1
	end
	if lo < 0 then
		lo += TWO32
		hi -= 1
	end
	if hi < HALF then
		if hi == 0 then
			if lo == 0 and x == 0 then
				self.status = band(self.status, NOT_C1)
				return if band(self.control, RC_MASK) == RC_DOWN then 1 else 0, 0, 0, 0
			end
			-- deep cancellation only happens when at most one bit was shifted out
			hi, lo, x = lo, x, 0
			ea -= 32
			if hi == 0 then
				hi, lo = lo, 0
				ea -= 32
			end
		end
		const n = countlz(hi)
		if n ~= 0 then
			hi = bor(lshift(hi, n), rshift(lo, 32 - n))
			lo = bor(lshift(lo, n), rshift(x, 32 - n))
			x = lshift(x, n)
			ea -= n
		end
	end
	return roundPack(self, sa, ea, hi, lo, x)
end

local function mulFinite(
	self: Fpu,
	s: number,
	ea: number,
	ha: number,
	la: number,
	eb: number,
	hb: number,
	lb: number
): (number, number, number, number)
	-- 32x16-bit partial products stay below 2^48, so the column sums are exact
	const b0 = lb % 65536
	const b1 = floor(lb / 65536)
	const b2 = hb % 65536
	const b3 = floor(hb / 65536)
	const t1 = la * b1
	const t3 = la * b3 + ha * b1
	const t5 = ha * b3
	const t1h = floor(t1 / 65536)
	const t3h = floor(t3 / 65536)
	const t5h = floor(t5 / 65536)
	const w0 = la * b0 + (t1 - t1h * 65536) * 65536
	local carry = floor(w0 / TWO32)
	const sticky = w0 - carry * TWO32
	const w1 = la * b2 + ha * b0 + t1h + (t3 - t3h * 65536) * 65536 + carry
	carry = floor(w1 / TWO32)
	local x = w1 - carry * TWO32
	const w2 = ha * b2 + t3h + (t5 - t5h * 65536) * 65536 + carry
	carry = floor(w2 / TWO32)
	local lo = w2 - carry * TWO32
	local hi = t5h + carry
	local e = ea + eb - BIAS + 1
	if hi < HALF then
		hi = bor(lshift(hi, 1), rshift(lo, 31))
		lo = bor(lshift(lo, 1), rshift(x, 31))
		x = lshift(x, 1)
		e -= 1
	end
	if sticky ~= 0 then
		x = bor(x, 1)
	end
	return roundPack(self, s, e, hi, lo, x)
end

-- one 21-bit quotient digit: given r < b returns floor(r * 2^21 / b) and the
-- new remainder. 2^21 * 2^32 = 2^53 keeps every partial product exact; the
-- double-precision estimate is at most one off.
local function quotientDigit(
	rh: number,
	rl: number,
	hb: number,
	lb: number,
	scale: number
): (number, number, number)
	local q = floor((rh * TWO32 + rl) / (hb * TWO32 + lb) * scale)
	local lo = rl * scale - q * lb
	const borrow = floor(lo / TWO32)
	lo -= borrow * TWO32
	local hi = rh * scale - q * hb + borrow
	if hi < 0 then
		q -= 1
		lo += lb
		hi += hb
		if lo >= TWO32 then
			lo -= TWO32
			hi += 1
		end
	elseif hi > hb or (hi == hb and lo >= lb) then
		q += 1
		lo -= lb
		hi -= hb
		if lo < 0 then
			lo += TWO32
			hi -= 1
		end
	end
	return q, hi, lo
end

local function divFinite(
	self: Fpu,
	s: number,
	ea: number,
	ha: number,
	la: number,
	eb: number,
	hb: number,
	lb: number
): (number, number, number, number)
	const whole = ha > hb or (ha == hb and la >= lb)
	if whole then
		la -= lb
		ha -= hb
		if la < 0 then
			la += TWO32
			ha -= 1
		end
	end
	local d1, d2, d3, d4 = 0, 0, 0, 0
	if ha ~= 0 or la ~= 0 then
		d1, ha, la = quotientDigit(ha, la, hb, lb, 0x200000)
		d2, ha, la = quotientDigit(ha, la, hb, lb, 0x200000)
		d3, ha, la = quotientDigit(ha, la, hb, lb, 0x200000)
		d4, ha, la = quotientDigit(ha, la, hb, lb, 0x200000)
	end
	const sticky = if ha ~= 0 or la ~= 0 then 1 else 0
	if whole then
		return roundPack(
			self,
			s,
			ea - eb + BIAS,
			HALF + d1 * 1024 + rshift(d2, 11),
			lshift(d2, 21) + d3,
			lshift(d4, 11) + sticky
		)
	end
	return roundPack(
		self,
		s,
		ea - eb + BIAS - 1,
		d1 * 2048 + rshift(d2, 10),
		lshift(d2, 22) + d3 * 2 + rshift(d4, 20),
		lshift(d4, 12) + sticky
	)
end

---------------------------------------------------------------------
-- arithmetic on arbitrary operands
---------------------------------------------------------------------

-- ops use the ESC reg-field numbering: 0 a+b, 1 a*b, 4 a-b, 5 b-a, 6 a/b, 7 b/a
local function arithSpecial(
	self: Fpu,
	op: number,
	sa: number,
	ea: number,
	ha: number,
	la: number,
	sb: number,
	eb: number,
	hb: number,
	lb: number,
	minExp: number
): (number, number, number, number)
	const ka = classOf(ea, ha, la)
	const kb = classOf(eb, hb, lb)
	self.status = band(self.status, NOT_C1)
	if ka >= QNAN or kb >= QNAN then
		return propagateNan(self, ka, sa, ha, la, kb, sb, hb, lb)
	end
	const denormal = (ka == FINITE and ea == 0) or (kb == FINITE and (eb == 0 or eb < minExp))
	if op >= 6 then
		const s = bxor(sa, sb)
		const kn = if op == 6 then ka else kb
		const kd = if op == 6 then kb else ka
		if kn == kd and kn ~= FINITE then
			return indefinite(self)
		end
		if kd == ZERO and kn == FINITE then
			raise(self, ZE)
			return s, NAN_EXP, HALF, 0
		end
		if denormal then
			raise(self, DE)
		end
		if kn == INFINITY or kd == ZERO then
			return s, NAN_EXP, HALF, 0
		end
		if kn == ZERO or kd == INFINITY then
			return s, 0, 0, 0
		end
		ea, ha, la = normalize(ea, ha, la)
		eb, hb, lb = normalize(eb, hb, lb)
		if blocked then
			return 0, 0, 0, 0
		elseif op == 6 then
			return divFinite(self, s, ea, ha, la, eb, hb, lb)
		end
		return divFinite(self, s, eb, hb, lb, ea, ha, la)
	end
	if op == 1 then
		const s = bxor(sa, sb)
		if (ka == ZERO and kb == INFINITY) or (ka == INFINITY and kb == ZERO) then
			return indefinite(self)
		end
		if denormal then
			raise(self, DE)
		end
		if ka == INFINITY or kb == INFINITY then
			return s, NAN_EXP, HALF, 0
		end
		if ka == ZERO or kb == ZERO or blocked then
			return s, 0, 0, 0
		end
		ea, ha, la = normalize(ea, ha, la)
		eb, hb, lb = normalize(eb, hb, lb)
		return mulFinite(self, s, ea, ha, la, eb, hb, lb)
	end
	if op == 4 then
		sb = 1 - sb
	elseif op == 5 then
		sa = 1 - sa
	end
	if ka == INFINITY and kb == INFINITY and sa ~= sb then
		return indefinite(self)
	end
	if denormal then
		raise(self, DE)
		if blocked then
			return 0, 0, 0, 0
		end
	end
	if ka == INFINITY then
		return sa, NAN_EXP, HALF, 0
	end
	if kb == INFINITY then
		return sb, NAN_EXP, HALF, 0
	end
	if ka == ZERO and kb == ZERO then
		if sa ~= sb then
			sa = if band(self.control, RC_MASK) == RC_DOWN then 1 else 0
		end
		return sa, 0, 0, 0
	end
	if ka == ZERO then
		eb, hb, lb = normalize(eb, hb, lb)
		return roundPack(self, sb, eb, hb, lb, 0)
	end
	ea, ha, la = normalize(ea, ha, la)
	if kb == ZERO then
		return roundPack(self, sa, ea, ha, la, 0)
	end
	eb, hb, lb = normalize(eb, hb, lb)
	return addFinite(self, sa, ea, ha, la, sb, eb, hb, lb)
end

-- minExp is the smallest exponent a normal number of b's memory format has: a
-- widened m32/m64 denormal sits below it and must still raise #D
local function arith(
	self: Fpu,
	op: number,
	sa: number,
	ea: number,
	ha: number,
	la: number,
	sb: number,
	eb: number,
	hb: number,
	lb: number,
	minExp: number
): (number, number, number, number)
	if
		ha < HALF
		or hb < HALF
		or ea == 0
		or ea == NAN_EXP
		or eb == 0
		or eb == NAN_EXP
		or eb < minExp
	then
		return arithSpecial(self, op, sa, ea, ha, la, sb, eb, hb, lb, minExp)
	elseif op == 0 then
		return addFinite(self, sa, ea, ha, la, sb, eb, hb, lb)
	elseif op == 1 then
		return mulFinite(self, if sa == sb then 0 else 1, ea, ha, la, eb, hb, lb)
	elseif op == 4 then
		return addFinite(self, sa, ea, ha, la, 1 - sb, eb, hb, lb)
	elseif op == 5 then
		return addFinite(self, 1 - sa, ea, ha, la, sb, eb, hb, lb)
	elseif op == 6 then
		return divFinite(self, if sa == sb then 0 else 1, ea, ha, la, eb, hb, lb)
	end
	return divFinite(self, if sa == sb then 0 else 1, eb, hb, lb, ea, ha, la)
end

-- Sets C3/C2/C0 for a compared with b and returns the same bits. Unordered
-- operands raise #IA, except quiet NaNs in the FUCOM family.
local function compare(
	self: Fpu,
	quiet: boolean,
	sa: number,
	ea: number,
	ha: number,
	la: number,
	sb: number,
	eb: number,
	hb: number,
	lb: number,
	minExp: number
): number
	local result: number
	if
		ha < HALF
		or hb < HALF
		or ea == 0
		or ea == NAN_EXP
		or eb == 0
		or eb == NAN_EXP
		or eb < minExp
	then
		const ka = classOf(ea, ha, la)
		const kb = classOf(eb, hb, lb)
		if ka >= QNAN or kb >= QNAN then
			self.status = band(self.status, NOT_C1)
			if not quiet or ka > QNAN or kb > QNAN then
				invalid(self)
			end
			if not blocked then
				self.status = bor(self.status, UNORDERED)
			end
			return UNORDERED
		end
		if (ka == FINITE and ea == 0) or (kb == FINITE and (eb == 0 or eb < minExp)) then
			raise(self, DE)
			if blocked then
				self.status = band(self.status, NOT_C1)
				return UNORDERED
			end
		end
		if ka == ZERO and kb == ZERO then
			sa, sb = 0, 0
		elseif ka == ZERO then
			sa = sb
		elseif kb == ZERO then
			sb = sa
		end
		-- a pseudo-denormal has the scale of exponent 1
		if ea == 0 and ha >= HALF then
			ea = 1
		end
		if eb == 0 and hb >= HALF then
			eb = 1
		end
	end
	if sa ~= sb then
		result = if sa == 1 then C0 else 0
	elseif ea ~= eb then
		result = if (ea < eb) == (sa == 0) then C0 else 0
	elseif ha ~= hb then
		result = if (ha < hb) == (sa == 0) then C0 else 0
	elseif la ~= lb then
		result = if (la < lb) == (sa == 0) then C0 else 0
	else
		result = C3
	end
	self.status = bor(band(self.status, NOT_COND), result)
	return result
end

---------------------------------------------------------------------
-- narrowing to memory formats; none of these touch the FPU state, the
-- caller applies the returned status bits once the store went through
---------------------------------------------------------------------

-- returns sign, biased target exponent, `precision`-bit significand and flags
local function narrow(
	control: number,
	s: number,
	e: number,
	hi: number,
	lo: number,
	precision: number,
	bias: number
): (number, number, number, number, number)
	const k = classOf(e, hi, lo)
	const drop = 64 - precision
	if k == ZERO then
		return s, 0, 0, 0, 0
	elseif k == UNSUPPORTED then
		const mhi, mlo = shiftRight(NAN_TOP_HI, 0, drop)
		return 1, 2 * bias + 1, mhi, mlo, IE
	elseif k >= INFINITY then
		const mhi, mlo = shiftRight(if k == INFINITY then hi else bor(hi, NAN_TOP_HI), lo, drop)
		return s, 2 * bias + 1, mhi, mlo, if k == SNAN then IE else 0
	end
	e, hi, lo = normalize(e, hi, lo)
	e += bias - BIAS
	local mhi, mlo, x = shiftRight(hi, lo, drop)
	local flags = if x ~= 0 then PE else 0
	local re = e
	if roundsUp(control, s, mlo % 2 == 1, x) then
		flags = PE_C1
		mlo += 1
		if mlo == TWO32 then
			mlo = 0
			mhi += 1
		end
		if mhi * TWO32 + mlo == 2 ^ precision then
			mhi, mlo = shiftRight(mhi, mlo, 1)
			re += 1
		end
	end
	if re > 2 * bias then
		if band(control, OE) == 0 then
			return s, 0, 0, 0, OE
		end
		const rc = band(control, RC_MASK)
		if rc == 0 or rc == (if s == 1 then RC_DOWN else RC_UP) then
			mhi, mlo = shiftRight(HALF, 0, drop)
			return s, 2 * bias + 1, mhi, mlo, bor(OE, PE_C1)
		end
		mhi, mlo = shiftRight(0xFFFFFFFF, 0xFFFFFFFF, drop)
		return s, 2 * bias, mhi, mlo, bor(OE, PE)
	end
	if re < 1 then
		if band(control, UE) == 0 then
			return s, 0, 0, 0, UE
		end
		mhi, mlo, x = shiftRight(hi, lo, drop + 1 - e)
		flags = if x ~= 0 then bor(UE, PE) else 0
		if roundsUp(control, s, mlo % 2 == 1, x) then
			flags = bor(UE, PE_C1)
			mlo += 1
			if mlo == TWO32 then
				mlo = 0
				mhi += 1
			end
		end
		return s, if mhi * TWO32 + mlo >= 2 ^ (precision - 1) then 1 else 0, mhi, mlo, flags
	end
	return s, re, mhi, mlo, flags
end

-- returns the 32-bit pattern and the status bits
local function toF32(
	control: number,
	s: number,
	e: number,
	hi: number,
	lo: number
): (number, number)
	if hi >= HALF and e > 0x3F80 and e < 0x407E then
		const rest = band(hi, 0xFF)
		const bits = lshift(s, 31) + (e - 0x3F80) * 0x800000 + band(rshift(hi, 8), 0x7FFFFF)
		if rest == 0 and lo == 0 then
			return bits, 0
		end
		const x = if lo ~= 0 then bor(lshift(rest, 24), 1) else lshift(rest, 24)
		if roundsUp(control, s, bits % 2 == 1, x) then
			return bits + 1, PE_C1
		end
		return bits, PE
	end
	const rs, re, _, m, flags = narrow(control, s, e, hi, lo, 24, 127)
	return lshift(rs, 31) + re * 0x800000 + band(m, 0x7FFFFF), flags
end

-- returns the high and low halves of the 64-bit pattern and the status bits
local function toF64(
	control: number,
	s: number,
	e: number,
	hi: number,
	lo: number
): (number, number, number)
	if hi >= HALF and e > 0x3C00 and e < 0x43FE then
		const rest = band(lo, 0x7FF)
		local bh = lshift(s, 31) + (e - 0x3C00) * 0x100000 + band(rshift(hi, 11), 0xFFFFF)
		local bl = bor(lshift(hi, 21), rshift(lo, 11))
		if rest == 0 then
			return bh, bl, 0
		end
		if roundsUp(control, s, bl % 2 == 1, lshift(rest, 21)) then
			bl += 1
			if bl == TWO32 then
				bl = 0
				bh += 1
			end
			return bh, bl, PE_C1
		end
		return bh, bl, PE
	end
	const rs, re, mhi, mlo, flags = narrow(control, s, e, hi, lo, 53, 1023)
	return lshift(rs, 31) + re * 0x100000 + band(mhi, 0xFFFFF), mlo, flags
end

-- magnitude of the value rounded to an integer that must fit a signed integer
-- of `bits` bits; IE in the flags means it does not
local function toInteger(
	control: number,
	s: number,
	e: number,
	hi: number,
	lo: number,
	bits: number
): (number, number, number)
	if hi < HALF then
		if hi == 0 and lo == 0 and e == 0 then
			return 0, 0, 0
		elseif e ~= 0 then
			return 0, 0, IE
		end
	elseif e >= BIAS + bits then
		return 0, 0, IE
	end
	local mhi, mlo, x = shiftRight(hi, lo, BIAS + 63 - e)
	local flags = if x ~= 0 then PE else 0
	if roundsUp(control, s, mlo % 2 == 1, x) then
		flags = PE_C1
		mlo += 1
		if mlo == TWO32 then
			mlo = 0
			mhi += 1
		end
	end
	if bits == 64 then
		if mhi >= HALF and (s == 0 or mhi > HALF or mlo ~= 0) then
			return 0, 0, IE
		end
	else
		const limit = if bits == 32 then HALF else 0x8000
		if mhi ~= 0 or mlo > limit or (mlo == limit and s == 0) then
			return 0, 0, IE
		end
	end
	return mhi, mlo, flags
end

---------------------------------------------------------------------
-- widening from memory formats (exact)
---------------------------------------------------------------------

const F32_MIN_EXP = BIAS - 126
const F64_MIN_EXP = BIAS - 1022

local function fromF32(bits: number): (number, number, number, number)
	const s = rshift(bits, 31)
	const e = band(rshift(bits, 23), 0xFF)
	const m = band(bits, 0x7FFFFF)
	if e == 0 then
		if m == 0 then
			return s, 0, 0, 0
		end
		const n = countlz(m)
		return s, F32_MIN_EXP + 8 - n, lshift(m, n), 0
	end
	return s, if e == 0xFF then NAN_EXP else e + (BIAS - 127), HALF + m * 256, 0
end

local function fromF64(bh: number, bl: number): (number, number, number, number)
	const s = rshift(bh, 31)
	const e = band(rshift(bh, 20), 0x7FF)
	const hi = bor(lshift(band(bh, 0xFFFFF), 11), rshift(bl, 21))
	const lo = lshift(bl, 11)
	if e == 0 then
		if hi == 0 and lo == 0 then
			return s, 0, 0, 0
		end
		const ne, nhi, nlo = normalize(F64_MIN_EXP, hi, lo)
		return s, ne, nhi, nlo
	end
	return s, if e == 0x7FF then NAN_EXP else e + (BIAS - 1023), HALF + hi, lo
end

-- two's complement 32-bit integer
local function fromI32(raw: number): (number, number, number, number)
	if raw == 0 then
		return 0, 0, 0, 0
	end
	local s = 0
	if raw >= HALF then
		s = 1
		raw = TWO32 - raw
	end
	const n = countlz(raw)
	return s, BIAS + 31 - n, lshift(raw, n), 0
end

local function fromI16(raw: number): (number, number, number, number)
	return fromI32(if raw >= 0x8000 then raw + 0xFFFF0000 else raw)
end

local function fromMagnitude(s: number, hi: number, lo: number): (number, number, number, number)
	if hi == 0 and lo == 0 then
		return s, 0, 0, 0
	end
	const e, nhi, nlo = normalize(BIAS + 63, hi, lo)
	return s, e, nhi, nlo
end

local function fromDouble(d: number): (number, number, number, number)
	buffer.writef64(cvt, 0, d)
	return fromF64(buffer.readu32(cvt, 4), buffer.readu32(cvt, 0))
end

local function toDouble(s: number, e: number, hi: number, lo: number): number
	const k = classOf(e, hi, lo)
	if k >= QNAN then
		return 0 / 0
	end
	local value: number
	if k == INFINITY then
		value = math.huge
	else
		value = (hi * TWO32 + lo) / 2 ^ 63 * 2 ^ ((if e == 0 then 1 else e) - BIAS)
	end
	return if s == 1 then -value else value
end

---------------------------------------------------------------------
-- memory operands
---------------------------------------------------------------------

local function readM80(cpu: any, address: number): (number, number, number, number)
	const lo = cpu:read32(address)
	const hi = cpu:read32(address + 4)
	const se = cpu:read16(address + 8)
	return rshift(se, 15), band(se, 0x7FFF), hi, lo
end

local function writeM80(cpu: any, address: number, s: number, e: number, hi: number, lo: number)
	cpu:write32(address, lo)
	cpu:write32(address + 4, hi)
	cpu:write16(address + 8, bor(e, lshift(s, 15)))
end

-- does an unmasked exception among these flags suppress a store?
local function storeBlocked(self: Fpu, flags: number): boolean
	if band(flags, bor(IE, OE, UE), bnot(self.control)) == 0 then
		return false
	end
	self.status = band(self.status, NOT_C1)
	raise(self, flags)
	return true
end

local function applyStoreFlags(self: Fpu, flags: number)
	self.status = band(self.status, NOT_C1)
	if flags ~= 0 then
		if band(flags, IE) ~= 0 then
			self.invalidCount += 1
		end
		raise(self, flags)
	end
end

local function storeF32(self: Fpu, cpu: any, e: any)
	const p = self.top
	const address = cpu:linear(e.seg, e.off, 4)
	if self.tags[p] == TAG_EMPTY then
		stackUnderflow(self)
		if not blocked then
			cpu:write32(address, 0xFFC00000)
		end
		return
	end
	const bits, flags = toF32(self.control, self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p])
	if flags ~= 0 and storeBlocked(self, flags) then
		blocked = true
		return
	end
	cpu:write32(address, bits)
	applyStoreFlags(self, flags)
end

local function storeF64(self: Fpu, cpu: any, e: any)
	const p = self.top
	const address = cpu:linear(e.seg, e.off, 8)
	if self.tags[p] == TAG_EMPTY then
		stackUnderflow(self)
		if not blocked then
			cpu:write32(address, 0)
			cpu:write32(address + 4, 0xFFF80000)
		end
		return
	end
	const bh, bl, flags = toF64(self.control, self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p])
	if flags ~= 0 and storeBlocked(self, flags) then
		blocked = true
		return
	end
	cpu:write32(address, bl)
	cpu:write32(address + 4, bh)
	applyStoreFlags(self, flags)
end

local function storeInteger(self: Fpu, cpu: any, e: any, bits: number)
	const p = self.top
	const address = cpu:linear(e.seg, e.off, bits / 8)
	local hi, lo, flags = 0, 0, IE
	const s = self.rSign[p]
	if self.tags[p] == TAG_EMPTY then
		stackUnderflow(self)
		if blocked then
			return
		end
		flags = bor(IE, SF)
	else
		hi, lo, flags = toInteger(self.control, s, self.rExp[p], self.rHi[p], self.rLo[p], bits)
		if flags ~= 0 and storeBlocked(self, flags) then
			return
		end
	end
	if band(flags, IE) ~= 0 then
		-- integer indefinite: the most negative value
		hi, lo = HALF, if bits == 64 then 0 elseif bits == 32 then HALF else 0x8000
	elseif s == 1 then
		lo = if lo == 0 then 0 else TWO32 - lo
		hi = bnot(if lo == 0 then hi - 1 else hi)
	end
	if bits == 16 then
		cpu:write16(address, band(lo, 0xFFFF))
	else
		cpu:write32(address, lo)
		if bits == 64 then
			cpu:write32(address + 4, hi)
		end
	end
	applyStoreFlags(self, flags)
end

---------------------------------------------------------------------
-- instruction implementations
---------------------------------------------------------------------

-- FLD m32/m64: the conversion raises #IA for a signalling NaN and #D for a
-- denormal (FLD m80 does neither)
local function load(self: Fpu, s: number, e: number, hi: number, lo: number, minExp: number)
	if self.tags[band(self.top + 7, 7)] == TAG_EMPTY then
		if e == NAN_EXP then
			if classOf(e, hi, lo) == SNAN then
				invalid(self)
				hi = bor(hi, NAN_TOP_HI)
			end
		elseif e < minExp and e ~= 0 then
			raise(self, DE)
		end
		if blocked then
			self.status = band(self.status, NOT_C1)
			return
		end
	end
	push(self, s, e, hi, lo)
end

-- FADD/FMUL/FSUB/FSUBR/FDIV/FDIVR ST0 with a memory operand
local function arithMemory(
	self: Fpu,
	op: number,
	s: number,
	e: number,
	hi: number,
	lo: number,
	minExp: number
)
	const p = self.top
	if self.tags[p] == TAG_EMPTY then
		stackUnderflow(self)
		deliver(self, p, 1, NAN_EXP, NAN_TOP_HI, 0)
		return
	end
	const rs, re, rhi, rlo =
		arith(self, op, self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p], s, e, hi, lo, minExp)
	if not blocked then
		setPhysical(self, p, rs, re, rhi, rlo)
	end
end

local function compareMemory(
	self: Fpu,
	popAfter: boolean,
	s: number,
	e: number,
	hi: number,
	lo: number,
	minExp: number
)
	const p = self.top
	if self.tags[p] == TAG_EMPTY then
		stackUnderflow(self)
		if not blocked then
			self.status = bor(self.status, UNORDERED)
		end
	else
		compare(
			self,
			false,
			self.rSign[p],
			self.rExp[p],
			self.rHi[p],
			self.rLo[p],
			s,
			e,
			hi,
			lo,
			minExp
		)
	end
	if popAfter and not blocked then
		pop(self)
	end
end

-- reg-field dispatch shared by every m32/m64/integer arithmetic group
local function operateMemory(
	self: Fpu,
	op: number,
	s: number,
	e: number,
	hi: number,
	lo: number,
	minExp: number
)
	if op == 2 or op == 3 then
		compareMemory(self, op == 3, s, e, hi, lo, minExp)
	else
		arithMemory(self, op, s, e, hi, lo, minExp)
	end
end

-- ST0 op ST(i) into ST(dest). The DC/DE forms use the same operand order for a
-- given reg field as D8; only Intel's mnemonics swap (DC /4 is "FSUBR ST(i)").
local function arithRegister(self: Fpu, op: number, index: number, dest: number)
	const p = self.top
	const q = band(p + index, 7)
	const tags = self.tags
	const target = band(p + dest, 7)
	if tags[p] == TAG_EMPTY or tags[q] == TAG_EMPTY then
		stackUnderflow(self)
		deliver(self, target, 1, NAN_EXP, NAN_TOP_HI, 0)
		return
	end
	const rSign, rExp, rHi, rLo = self.rSign, self.rExp, self.rHi, self.rLo
	const rs, re, rhi, rlo =
		arith(self, op, rSign[p], rExp[p], rHi[p], rLo[p], rSign[q], rExp[q], rHi[q], rLo[q], 0)
	if not blocked then
		setPhysical(self, target, rs, re, rhi, rlo)
	end
end

-- compares ST0 with ST(index); returns the C3/C2/C0 result
local function compareRegister(self: Fpu, index: number, quiet: boolean): number
	const p = self.top
	const q = band(p + index, 7)
	const tags = self.tags
	if tags[p] == TAG_EMPTY or tags[q] == TAG_EMPTY then
		stackUnderflow(self)
		if not blocked then
			self.status = bor(self.status, UNORDERED)
		end
		return UNORDERED
	end
	const rSign, rExp, rHi, rLo = self.rSign, self.rExp, self.rHi, self.rLo
	return compare(
		self,
		quiet,
		rSign[p],
		rExp[p],
		rHi[p],
		rLo[p],
		rSign[q],
		rExp[q],
		rHi[q],
		rLo[q],
		0
	)
end

-- FCOMI and friends report in ZF, PF and CF instead of C3, C2 and C0
local function compareToFlags(self: Fpu, cpu: any, index: number, quiet: boolean)
	const saved = band(self.status, bor(C0, C2, C3))
	const result = compareRegister(self, index, quiet)
	self.status = bor(band(self.status, NOT_COND), saved)
	local flags = band(cpu.flags, bnot(0x0045))
	if band(result, C0) ~= 0 then
		flags = bor(flags, 0x0001)
	end
	if band(result, C2) ~= 0 then
		flags = bor(flags, 0x0004)
	end
	if band(result, C3) ~= 0 then
		flags = bor(flags, 0x0040)
	end
	cpu.flags = flags
end

local function fxch(self: Fpu, _cpu: any, e: any)
	const p = self.top
	const q = band(p + e.rm, 7)
	const rSign, rExp, rHi, rLo, tags = self.rSign, self.rExp, self.rHi, self.rLo, self.tags
	if tags[p] == TAG_EMPTY or tags[q] == TAG_EMPTY then
		stackUnderflow(self)
		if blocked then
			return
		end
		if tags[p] == TAG_EMPTY then
			setPhysical(self, p, 1, NAN_EXP, NAN_TOP_HI, 0)
		end
		if tags[q] == TAG_EMPTY then
			setPhysical(self, q, 1, NAN_EXP, NAN_TOP_HI, 0)
		end
	else
		self.status = band(self.status, NOT_C1)
	end
	rSign[p], rSign[q] = rSign[q], rSign[p]
	rExp[p], rExp[q] = rExp[q], rExp[p]
	rHi[p], rHi[q] = rHi[q], rHi[p]
	rLo[p], rLo[q] = rLo[q], rLo[p]
	tags[p], tags[q] = tags[q], tags[p]
end

local function storeRegister(self: Fpu, index: number)
	const p = self.top
	if self.tags[p] == TAG_EMPTY then
		stackUnderflow(self)
		deliver(self, band(p + index, 7), 1, NAN_EXP, NAN_TOP_HI, 0)
		return
	end
	self.status = band(self.status, NOT_C1)
	setPhysical(self, band(p + index, 7), self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p])
end

local function fxam(self: Fpu)
	const p = self.top
	const e, hi, lo = self.rExp[p], self.rHi[p], self.rLo[p]
	-- C1 is the sign of whatever the register holds, even when it is empty
	local cond = if self.rSign[p] == 1 then C1 else 0
	if self.tags[p] == TAG_EMPTY then
		cond = bor(cond, C3, C0)
	else
		const k = classOf(e, hi, lo)
		if k == QNAN or k == SNAN then
			cond = bor(cond, C0)
		elseif k == INFINITY then
			cond = bor(cond, C2, C0)
		elseif k == ZERO then
			cond = bor(cond, C3)
		elseif k == FINITE then
			cond = bor(cond, if e == 0 then bor(C3, C2) else C2)
		end
	end
	self.status = bor(band(self.status, NOT_COND), cond)
end

-- Underflow check for ST0. When it fails the masked response (the indefinite
-- NaN in ST0) has been delivered.
local function needTop(self: Fpu): boolean
	const p = self.top
	self.status = band(self.status, NOT_C1)
	if self.tags[p] ~= TAG_EMPTY then
		return true
	end
	stackUnderflow(self)
	deliver(self, p, 1, NAN_EXP, NAN_TOP_HI, 0)
	return false
end

-- A NaN or unsupported ST0: deliver its propagated form and report true.
local function nanTop(self: Fpu, k: number): boolean
	if k < QNAN then
		return false
	end
	const p = self.top
	const s, e, hi, lo =
		propagateNan(self, k, self.rSign[p], self.rHi[p], self.rLo[p], ZERO, 0, 0, 0)
	deliver(self, p, s, e, hi, lo)
	return true
end

local function fsqrt(self: Fpu)
	if not needTop(self) then
		return
	end
	const p = self.top
	const k = classOf(self.rExp[p], self.rHi[p], self.rLo[p])
	if nanTop(self, k) or k == ZERO then
		return
	end
	if self.rSign[p] == 1 then
		const s, e, hi, lo = indefinite(self)
		deliver(self, p, s, e, hi, lo)
		return
	end
	if k == INFINITY then
		return
	end
	if self.rExp[p] == 0 then
		raise(self, DE)
		if blocked then
			return
		end
	end
	const biased, Mhi, Mlo = normalize(self.rExp[p], self.rHi[p], self.rLo[p])
	const E = biased - BIAS
	const pp = (E - 63) % 2
	-- radicand N = M * 2^pp * 2^64 (129 bits for pp=1, 128 for pp=0); the
	-- digit recurrence yields Q with the root scaled to a whole power of two
	local r4, r3, r2, r1, r0
	if pp == 0 then
		r4, r3, r2, r1, r0 = 0, Mhi, Mlo, 0, 0
	else
		r4 = math.floor(Mhi / 2 ^ 31)
		r3 = (Mhi * 2 + math.floor(Mlo / 2 ^ 31)) % TWO32
		r2 = Mlo * 2 % TWO32
		r1, r0 = 0, 0
	end
	-- digit recurrence: bit starts at 2^128 (pp=1) or 2^126 (pp=0)
	local q4, q3, q2, q1, q0 = 0, 0, 0, 0, 0
	local b4, b3, b2, b1, b0
	if pp == 0 then
		b4, b3, b2, b1, b0 = 0, 0x40000000, 0, 0, 0 -- 2^126
	else
		b4, b3, b2, b1, b0 = 1, 0, 0, 0, 0 -- 2^128
	end
	local iterations = if pp == 0 then 64 else 65
	for _ = 1, iterations do
		-- t = q + bit
		local t0 = q0 + b0
		const t0m = t0 % TWO32
		const tc0 = math.floor(t0 / TWO32)
		local t1 = q1 + b1 + tc0
		const t1m = t1 % TWO32
		const tc1 = math.floor(t1 / TWO32)
		local t2 = q2 + b2 + tc1
		const t2m = t2 % TWO32
		const tc2 = math.floor(t2 / TWO32)
		local t3 = q3 + b3 + tc2
		const t3m = t3 % TWO32
		const tc3 = math.floor(t3 / TWO32)
		local t4 = q4 + b4 + tc3
		-- compare (r4..r0) >= (t4..t0)
		local ge: boolean
		if r4 ~= t4 then
			ge = r4 > t4
		elseif r3 ~= t3m then
			ge = r3 > t3m
		elseif r2 ~= t2m then
			ge = r2 > t2m
		elseif r1 ~= t1m then
			ge = r1 > t1m
		else
			ge = r0 >= t0m
		end
		if ge then
			local d0 = r0 - t0m
			if d0 < 0 then
				d0 += TWO32
			end
			const sb1 = if r0 < t0m then 1 else 0
			local d1 = r1 - t1m - sb1
			if d1 < 0 then
				d1 += TWO32
			end
			const sb2 = if r1 - t1m - sb1 < 0 then 1 else 0
			local d2 = r2 - t2m - sb2
			if d2 < 0 then
				d2 += TWO32
			end
			const sb3 = if r2 - t2m - sb2 < 0 then 1 else 0
			local d3 = r3 - t3m - sb3
			if d3 < 0 then
				d3 += TWO32
			end
			const sb4 = if r3 - t3m - sb3 < 0 then 1 else 0
			r4 = r4 - t4 - sb4
			r3, r2, r1, r0 = d3, d2, d1, d0
			-- q = floor(q / 2) + bit
			q0 = math.floor(q0 / 2) + (q1 % 2) * 2 ^ 31
			q1 = (math.floor(q1 / 2) + (q2 % 2) * 2 ^ 31) % TWO32
			q2 = (math.floor(q2 / 2) + (q3 % 2) * 2 ^ 31) % TWO32
			q3 = (math.floor(q3 / 2) + (q4 % 2) * 2 ^ 31) % TWO32
			q4 = math.floor(q4 / 2)
			local s0 = q0 + b0
			q0 = s0 % TWO32
			const c0 = math.floor(s0 / TWO32)
			local sum1 = q1 + b1 + c0
			q1 = sum1 % TWO32
			const c1 = math.floor(sum1 / TWO32)
			local sum2 = q2 + b2 + c1
			q2 = sum2 % TWO32
			const c2 = math.floor(sum2 / TWO32)
			local sum3 = q3 + b3 + c2
			q3 = sum3 % TWO32
			q4 = (q4 + b4 + math.floor(sum3 / TWO32)) % TWO32
		else
			q0 = math.floor(q0 / 2) + (q1 % 2) * 2 ^ 31
			q1 = (math.floor(q1 / 2) + (q2 % 2) * 2 ^ 31) % TWO32
			q2 = (math.floor(q2 / 2) + (q3 % 2) * 2 ^ 31) % TWO32
			q3 = (math.floor(q3 / 2) + (q4 % 2) * 2 ^ 31) % TWO32
			q4 = math.floor(q4 / 2)
		end
		-- bit = bit / 4
		local c1b = b1 % 4
		local c2b = b2 % 4
		local c3b = b3 % 4
		local c4b = b4 % 4
		b0 = math.floor(b0 / 4) + c1b * 2 ^ 30
		b1 = (math.floor(b1 / 4) + c2b * 2 ^ 30) % TWO32
		b2 = (math.floor(b2 / 4) + c3b * 2 ^ 30) % TWO32
		b3 = (math.floor(b3 / 4) + c4b * 2 ^ 30) % TWO32
		b4 = math.floor(b4 / 4)
	end
	-- root Q = (q4..q0); remainder (r4..r0)
	const inexact = r4 ~= 0 or r3 ~= 0 or r2 ~= 0 or r1 ~= 0 or r0 ~= 0
	local e, hi, lo, x
	if pp == 0 then
		-- Q < 2^64: the fraction is at least one half iff the remainder > Q
		const above = r2 ~= 0 or r1 > q1 or (r1 == q1 and r0 > q0)
		e = floor((E - 63) / 2) + 31
		hi, lo, x = q1, q0, if above then HALF else 0
	else
		-- Q is 65 bits: the dropped bit is the guard
		e = floor((E - 64) / 2) + 32
		hi = bor(rshift(q1, 1), lshift(q2, 31))
		lo = bor(rshift(q0, 1), lshift(q1, 31))
		x = lshift(q0, 31)
	end
	if inexact then
		x = bor(x, 1)
	end
	const rs, re, rhi, rlo = roundPack(self, 0, e + BIAS, hi, lo, x)
	setPhysical(self, p, rs, re, rhi, rlo)
end

-- FXTRACT: the exponent replaces ST0, then the significand is pushed, so ST0
-- is the significand and ST1 the unbiased exponent
local function fxtract(self: Fpu)
	const p = self.top
	const q = band(p + 7, 7)
	if self.tags[p] == TAG_EMPTY or self.tags[q] ~= TAG_EMPTY then
		if self.tags[p] == TAG_EMPTY then
			stackUnderflow(self)
		else
			stackOverflow(self)
		end
		if not blocked then
			setPhysical(self, p, 1, NAN_EXP, NAN_TOP_HI, 0)
			setPhysical(self, q, 1, NAN_EXP, NAN_TOP_HI, 0)
			setTop(self, q)
		end
		return
	end
	self.status = band(self.status, NOT_C1)
	const s = self.rSign[p]
	local e, hi, lo = self.rExp[p], self.rHi[p], self.rLo[p]
	const k = classOf(e, hi, lo)
	if nanTop(self, k) then
		if not blocked then
			push(self, self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p])
		end
		return
	end
	if k == ZERO then
		raise(self, ZE)
		deliver(self, p, 1, NAN_EXP, HALF, 0)
	elseif k == INFINITY then
		setPhysical(self, p, 0, NAN_EXP, HALF, 0)
	else
		if e == 0 then
			raise(self, DE)
		end
		e, hi, lo = normalize(e, hi, lo)
		const es, ee, ehi, elo = fromI32(band(e - BIAS, 0xFFFFFFFF))
		deliver(self, p, es, ee, ehi, elo)
		e = BIAS
	end
	if not blocked then
		push(self, s, e, hi, lo)
	end
end

local function fscale(self: Fpu)
	const p = self.top
	const q = band(p + 1, 7)
	if not needTop(self) then
		return
	end
	if self.tags[q] == TAG_EMPTY then
		stackUnderflow(self)
		deliver(self, p, 1, NAN_EXP, NAN_TOP_HI, 0)
		return
	end
	const sa, sb = self.rSign[p], self.rSign[q]
	local ea, ha, la = self.rExp[p], self.rHi[p], self.rLo[p]
	local eb, hb, lb = self.rExp[q], self.rHi[q], self.rLo[q]
	const ka, kb = classOf(ea, ha, la), classOf(eb, hb, lb)
	if ka >= QNAN or kb >= QNAN then
		const s, e, hi, lo = propagateNan(self, ka, sa, ha, la, kb, sb, hb, lb)
		deliver(self, p, s, e, hi, lo)
		return
	end
	if kb == INFINITY and ka == (if sb == 0 then ZERO else INFINITY) then
		const s, e, hi, lo = indefinite(self) -- 0 * 2^inf, inf * 2^-inf
		deliver(self, p, s, e, hi, lo)
		return
	end
	if (ka == FINITE and ea == 0) or (kb == FINITE and eb == 0) then
		raise(self, DE)
	end
	if blocked or ka ~= FINITE or kb == ZERO then
		return
	end
	if kb == INFINITY then
		setPhysical(self, p, sa, if sb == 0 then NAN_EXP else 0, if sb == 0 then HALF else 0, 0)
		return
	end
	-- the scale truncates toward zero; anything past 2^16 saturates
	const unbiased = eb - BIAS
	local n = 0
	if unbiased >= 16 then
		n = 65536
	elseif unbiased >= 0 then
		n = rshift(hb, 31 - unbiased)
	end
	ea, ha, la = normalize(ea, ha, la)
	const s, e, hi, lo = roundPack64(self, sa, if sb == 1 then ea - n else ea + n, ha, la)
	setPhysical(self, p, s, e, hi, lo)
end

local function frndint(self: Fpu)
	if not needTop(self) then
		return
	end
	const p = self.top
	const s = self.rSign[p]
	const e, hi, lo = self.rExp[p], self.rHi[p], self.rLo[p]
	const k = classOf(e, hi, lo)
	if nanTop(self, k) or k ~= FINITE then
		return
	end
	if e == 0 then
		raise(self, DE)
	end
	if blocked or e >= BIAS + 63 then
		return
	end
	local mhi, mlo, x = shiftRight(hi, lo, BIAS + 63 - e)
	if x == 0 then
		return
	end
	if roundsUp(self.control, s, mlo % 2 == 1, x) then
		mlo += 1
		if mlo == TWO32 then
			mlo = 0
			mhi += 1
		end
		raise(self, PE_C1)
	else
		raise(self, PE)
	end
	const rs, re, rhi, rlo = fromMagnitude(s, mhi, mlo)
	setPhysical(self, p, rs, re, rhi, rlo)
end

-- FPREM (truncating) and FPREM1 (round to nearest even). Exponent gaps of 64
-- or more take several passes, as on hardware: C2 stays set until the
-- remainder is final, and only then do C0/C3/C1 hold quotient bits 2/1/0.
local function fprem(self: Fpu, nearest: boolean)
	const p = self.top
	const q = band(p + 1, 7)
	self.status = band(self.status, bnot(C2))
	if not needTop(self) then
		return
	end
	if self.tags[q] == TAG_EMPTY then
		stackUnderflow(self)
		deliver(self, p, 1, NAN_EXP, NAN_TOP_HI, 0)
		return
	end
	local s = self.rSign[p]
	local ea, ha, la = self.rExp[p], self.rHi[p], self.rLo[p]
	local eb, hb, lb = self.rExp[q], self.rHi[q], self.rLo[q]
	const ka, kb = classOf(ea, ha, la), classOf(eb, hb, lb)
	if ka >= QNAN or kb >= QNAN or ka == INFINITY or kb == ZERO then
		local rs, re, rhi, rlo = 0, 0, 0, 0
		if ka >= QNAN or kb >= QNAN then
			rs, re, rhi, rlo = propagateNan(self, ka, s, ha, la, kb, self.rSign[q], hb, lb)
		else
			rs, re, rhi, rlo = indefinite(self)
		end
		deliver(self, p, rs, re, rhi, rlo)
		return
	end
	if (ka == FINITE and ea == 0) or (kb == FINITE and eb == 0) then
		raise(self, DE)
	end
	if blocked then
		return
	end
	self.status = band(self.status, NOT_COND)
	if ka == ZERO or kb == INFINITY then
		return
	end
	ea, ha, la = normalize(ea, ha, la)
	eb, hb, lb = normalize(eb, hb, lb)
	local gap = ea - eb
	local quotient = 0
	local partial = false
	if gap >= 0 then
		local steps = gap
		if gap >= 64 then
			partial = true
			steps = bor(band(gap, 31), 32)
		end
		if ha > hb or (ha == hb and la >= lb) then
			quotient = 1
			la -= lb
			ha -= hb
			if la < 0 then
				la += TWO32
				ha -= 1
			end
		end
		gap -= steps
		while steps > 0 do
			const bits = math.min(steps, 21)
			local digit
			digit, ha, la = quotientDigit(ha, la, hb, lb, lshift(1, bits))
			quotient = band(quotient * lshift(1, bits) + digit, 7)
			steps -= bits
		end
		ea = eb + gap
	end
	if nearest and not partial and gap >= -1 then
		if gap == -1 then
			-- ST0 in [b/2, b): the quotient rounds to 1 above the half
			if ha > hb or (ha == hb and la > lb) then
				la = lb * 2 - la
				ha = hb * 2 - ha
				const carry = floor(la / TWO32)
				la -= carry * TWO32
				ha += carry
				quotient = 1
				s = 1 - s
			end
		else
			const twice = la * 2
			const thi = ha * 2 + (if twice >= TWO32 then 1 else 0)
			const tlo = twice % TWO32
			if thi > hb or (thi == hb and (tlo > lb or (tlo == lb and quotient % 2 == 1))) then
				la = lb - la
				ha = hb - ha
				if la < 0 then
					la += TWO32
					ha -= 1
				end
				quotient = band(quotient + 1, 7)
				s = 1 - s
			end
		end
	end
	local e = 0
	if ha ~= 0 or la ~= 0 then
		e, ha, la = normalize(math.max(ea, 0), ha, la)
		if ea < 1 then
			e += ea - 1
		end
		s, e, ha, la = roundPack64(self, s, e, ha, la)
	end
	if partial then
		self.status = bor(self.status, C2)
	else
		self.status = bor(
			self.status,
			if band(quotient, 4) ~= 0 then C0 else 0,
			if band(quotient, 2) ~= 0 then C3 else 0,
			if band(quotient, 1) ~= 0 then C1 else 0
		)
	end
	setPhysical(self, p, s, e, ha, la)
end

---------------------------------------------------------------------
-- transcendentals (double precision inside, 80-bit range outside)
---------------------------------------------------------------------

const LN2 = math.log(2)

-- log(1 + t) and exp(t) - 1 without cancellation for small t
local function log1p(t: number): number
	const u = 1 + t
	return if u == 1 then t else math.log(u) * t / (u - 1)
end

local function expm1(t: number): number
	const u = math.exp(t)
	if u == 1 then
		return t
	end
	return if u - 1 == -1 then -1 else (u - 1) * t / math.log(u)
end

-- log2 of a positive normalized value
local function log2Of(e: number, hi: number, lo: number): number
	if hi >= 0xB504F334 then -- above sqrt(2): measure from the next power of two
		return e - BIAS + 1 + log1p(-((TWO32 - hi) * TWO32 - lo) / 2 ^ 64) / LN2
	end
	return e - BIAS + log1p(((hi - HALF) * TWO32 + lo) / 2 ^ 63) / LN2
end

-- sine and cosine of an 80-bit operand: the 11 bits a double cannot hold are
-- added back through the angle-sum identities
local function sinCos(s: number, e: number, hi: number, lo: number): (number, number)
	const rest = band(lo, 0x7FF)
	const a = toDouble(0, e, hi, lo - rest)
	const b = rest * 2 ^ (e - BIAS - 63)
	local sine, cosine = math.sin(a), math.cos(a)
	if rest ~= 0 then
		const sb, cb = math.sin(b), math.cos(b)
		sine, cosine = sine * cb + cosine * sb, cosine * cb - sine * sb
	end
	return if s == 1 then -sine else sine, cosine
end

-- every inexact transcendental result reports PE, and UE when it is denormal
local function deliverInexact(self: Fpu, p: number, s: number, e: number, hi: number, lo: number)
	raise(self, if e == 0 then bor(UE, PE) else PE)
	setPhysical(self, p, s, e, hi, lo)
end

local function f2xm1(self: Fpu)
	if not needTop(self) then
		return
	end
	const p = self.top
	const s = self.rSign[p]
	local e, hi, lo = self.rExp[p], self.rHi[p], self.rLo[p]
	const k = classOf(e, hi, lo)
	if nanTop(self, k) or k == ZERO then
		return
	end
	if k == INFINITY then
		if s == 1 then
			setPhysical(self, p, 1, BIAS, HALF, 0)
		end
		return
	end
	if e == 0 then
		raise(self, DE)
		if blocked then
			return
		end
	end
	local rs, re, rhi, rlo = 0, 0, 0, 0
	if e < BIAS - 60 then
		e, hi, lo = normalize(e, hi, lo)
		rs, re, rhi, rlo = mulFinite(self, s, e, hi, lo, 0x3FFE, 0xB17217F7, 0xD1CF79AC)
	else
		const x = toDouble(s, e, hi, lo)
		rs, re, rhi, rlo = fromDouble(if x == 1 then 1 elseif x == -1 then -0.5 else expm1(x * LN2))
	end
	deliverInexact(self, p, rs, re, rhi, rlo)
end

-- FYL2X (y * log2(x)) and FYL2XP1 (y * log2(x + 1)): x in ST0, y in ST1
local function fyl2x(self: Fpu, plusOne: boolean)
	const p = self.top
	const q = band(p + 1, 7)
	self.status = band(self.status, NOT_C1)
	if self.tags[p] == TAG_EMPTY or self.tags[q] == TAG_EMPTY then
		stackUnderflow(self)
		if not blocked then
			setPhysical(self, q, 1, NAN_EXP, NAN_TOP_HI, 0)
			pop(self)
		end
		return
	end
	const sx, sy = self.rSign[p], self.rSign[q]
	local ex, hx, lx = self.rExp[p], self.rHi[p], self.rLo[p]
	local ey, hy, ly = self.rExp[q], self.rHi[q], self.rLo[q]
	const kx, ky = classOf(ex, hx, lx), classOf(ey, hy, ly)
	local rs, re, rhi, rlo = 0, 0, 0, 0
	if kx >= QNAN or ky >= QNAN then
		rs, re, rhi, rlo = propagateNan(self, kx, sx, hx, lx, ky, sy, hy, ly)
	else
		-- class and sign of the logarithm
		local kl, sl = FINITE, 0
		local bad = false
		if plusOne then
			bad = sx == 1 and (kx == INFINITY or (kx == FINITE and ex >= BIAS))
			kl, sl = kx, sx
		else
			bad = sx == 1 and kx ~= ZERO
			if kx == ZERO then
				kl, sl = INFINITY, 1
			elseif kx == INFINITY then
				kl = INFINITY
			elseif ex == BIAS and hx == HALF and lx == 0 then
				kl = ZERO
			elseif ex < BIAS then
				sl = 1
			end
		end
		const s = bxor(sl, sy)
		if bad or (kl == INFINITY and ky == ZERO) or (kl == ZERO and ky == INFINITY) then
			rs, re, rhi, rlo = indefinite(self)
		elseif kl == INFINITY and kx == ZERO and ky == FINITE then
			raise(self, ZE)
			rs, re, rhi, rlo = s, NAN_EXP, HALF, 0
		else
			if (kx == FINITE and ex == 0) or (ky == FINITE and ey == 0) then
				raise(self, DE)
			end
			if kl == INFINITY or ky == INFINITY then
				rs, re, rhi, rlo = s, NAN_EXP, HALF, 0
			elseif kl == ZERO or ky == ZERO then
				rs, re, rhi, rlo = s, 0, 0, 0
			elseif not blocked then
				ex, hx, lx = normalize(ex, hx, lx)
				ey, hy, ly = normalize(ey, hy, ly)
				if plusOne and ex < BIAS - 60 then
					-- log2(1 + x) = x * log2(e)
					-- (scaled, so that only the final product can leave the range)
					rs, re, rhi, rlo =
						mulFinite(self, s, BIAS, hx, lx, 0x3FFF, 0xB8AA3B29, 0x5C17F0BC)
					rs, re, rhi, rlo = mulFinite(self, s, re + ex - BIAS, rhi, rlo, ey, hy, ly)
				else
					const log = if plusOne and ex < BIAS + 60
						then log1p(toDouble(sx, ex, hx, lx)) / LN2
						else log2Of(ex, hx, lx)
					const _, el, hl, ll = fromDouble(log)
					rs, re, rhi, rlo = mulFinite(self, s, el, hl, ll, ey, hy, ly)
				end
				raise(self, if re == 0 then bor(UE, PE) else PE)
			end
		end
	end
	if not blocked then
		setPhysical(self, q, rs, re, rhi, rlo)
		pop(self)
	end
end

-- Common entry of FSIN/FCOS/FSINCOS/FPTAN. Returns the class of ST0 when the
-- instruction still has a result to compute, or nil when it is finished. The
-- two-result forms also need a free register.
local function trigOperand(self: Fpu, pushes: boolean): number?
	const p = self.top
	const free = band(p + 7, 7)
	self.status = band(self.status, NOT_C1)
	if self.tags[p] == TAG_EMPTY or (pushes and self.tags[free] ~= TAG_EMPTY) then
		if self.tags[p] == TAG_EMPTY then
			stackUnderflow(self)
		else
			stackOverflow(self)
		end
		self.status = band(self.status, bnot(C2))
		if not blocked then
			setPhysical(self, p, 1, NAN_EXP, NAN_TOP_HI, 0)
			if pushes then
				setPhysical(self, free, 1, NAN_EXP, NAN_TOP_HI, 0)
				setTop(self, free)
			end
		end
		return nil
	end
	const e = self.rExp[p]
	const k = classOf(e, self.rHi[p], self.rLo[p])
	if k == FINITE and e >= BIAS + 63 then
		self.status = bor(self.status, C2) -- out of range: operand unchanged
		return nil
	end
	self.status = band(self.status, bnot(C2))
	if k >= INFINITY then
		if k == INFINITY then
			const s, re, hi, lo = indefinite(self)
			deliver(self, p, s, re, hi, lo)
		else
			nanTop(self, k)
		end
		if pushes and not blocked then
			push(self, self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p])
		end
		return nil
	end
	if k == FINITE and e == 0 then
		raise(self, DE)
	end
	return if blocked then nil else k
end

local function fsin(self: Fpu, withCosine: boolean)
	const k = trigOperand(self, withCosine)
	if k == nil then
		return
	end
	const p = self.top
	const s, e, hi, lo = self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p]
	if k == FINITE then
		raise(self, if e == 0 and hi < HALF then bor(UE, PE) else PE)
	end
	-- below 2^-32, sin(x) = x and cos(x) = 1 to working precision
	local cosine = 1
	if e >= BIAS - 32 then
		local sine
		sine, cosine = sinCos(s, e, hi, lo)
		const rs, re, rhi, rlo = fromDouble(sine)
		setPhysical(self, p, rs, re, rhi, rlo)
	end
	if withCosine then
		const rs, re, rhi, rlo = fromDouble(cosine)
		push(self, rs, re, rhi, rlo)
	end
end

local function fcos(self: Fpu)
	const k = trigOperand(self, false)
	if k == nil then
		return
	end
	const p = self.top
	if k == FINITE then
		raise(self, PE)
	end
	const _, cosine = sinCos(self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p])
	const s, e, hi, lo = fromDouble(cosine)
	setPhysical(self, p, s, e, hi, lo)
end

local function fptan(self: Fpu)
	const k = trigOperand(self, true)
	if k == nil then
		return
	end
	const p = self.top
	const e, hi, lo = self.rExp[p], self.rHi[p], self.rLo[p]
	if k == FINITE then
		raise(self, if e == 0 and hi < HALF then bor(UE, PE) else PE)
	end
	if e >= BIAS - 32 then
		const sine, cosine = sinCos(self.rSign[p], e, hi, lo)
		const rs, re, rhi, rlo = fromDouble(sine / cosine)
		setPhysical(self, p, rs, re, rhi, rlo)
	end
	push(self, 0, BIAS, HALF, 0)
end

-- arctan(ST1 / ST0) in the quadrant of the point (ST0, ST1), then pop
local function fpatan(self: Fpu)
	const p = self.top
	const q = band(p + 1, 7)
	self.status = band(self.status, NOT_C1)
	if self.tags[p] == TAG_EMPTY or self.tags[q] == TAG_EMPTY then
		stackUnderflow(self)
		if not blocked then
			setPhysical(self, q, 1, NAN_EXP, NAN_TOP_HI, 0)
			pop(self)
		end
		return
	end
	const sx, sy = self.rSign[p], self.rSign[q]
	local ex, hx, lx = self.rExp[p], self.rHi[p], self.rLo[p]
	local ey, hy, ly = self.rExp[q], self.rHi[q], self.rLo[q]
	const kx, ky = classOf(ex, hx, lx), classOf(ey, hy, ly)
	local rs, re, rhi, rlo = 0, 0, 0, 0
	if kx >= QNAN or ky >= QNAN then
		rs, re, rhi, rlo = propagateNan(self, kx, sx, hx, lx, ky, sy, hy, ly)
	else
		if (kx == FINITE and ex == 0) or (ky == FINITE and ey == 0) then
			raise(self, DE)
			if blocked then
				return
			end
		end
		ex, hx, lx = normalize(ex, hx, lx)
		ey, hy, ly = normalize(ey, hy, ly)
		const gap = ey - ex
		rs = sy
		if ky == ZERO or (kx == INFINITY and ky == FINITE) then
			if sx == 0 then
				re, rhi, rlo = 0, 0, 0
			else
				re, rhi, rlo = 0x4000, 0xC90FDAA2, 0x2168C235 -- pi
			end
		elseif kx == INFINITY then
			if sx == 0 then
				re, rhi, rlo = 0x3FFE, 0xC90FDAA2, 0x2168C235 -- pi / 4
			else
				re, rhi, rlo = 0x4000, 0x96CBE3F9, 0x990E91A8 -- 3 pi / 4
			end
		elseif kx == ZERO or ky == INFINITY or gap > 70 then
			re, rhi, rlo = 0x3FFF, 0xC90FDAA2, 0x2168C235 -- pi / 2
		elseif gap < -40 and sx == 0 then
			rs, re, rhi, rlo = divFinite(self, sy, ey, hy, ly, ex, hx, lx)
		elseif gap < -70 then
			re, rhi, rlo = 0x4000, 0xC90FDAA2, 0x2168C235
		else
			const y = toDouble(sy, BIAS + gap, hy, ly)
			rs, re, rhi, rlo = fromDouble(math.atan2(y, toDouble(sx, BIAS, hx, lx)))
		end
		if re ~= 0 then
			raise(self, PE)
		end
	end
	if not blocked then
		setPhysical(self, q, rs, re, rhi, rlo)
		pop(self)
	end
end

-- these four ignore precision control
local function extended(self: Fpu, index: number)
	const control = self.control
	self.control = bor(control, PC_MASK)
	if index == 0 then
		f2xm1(self)
	elseif index == 1 then
		fyl2x(self, false)
	elseif index == 3 then
		fpatan(self)
	else
		fyl2x(self, true)
	end
	self.control = control
end

---------------------------------------------------------------------
-- BCD
---------------------------------------------------------------------

local function fbld(self: Fpu, cpu: any, e: any)
	const address = cpu:linear(e.seg, e.off, 10)
	local hi, lo = 0, 0
	for index = 8, 0, -1 do
		const byte = cpu:read8(address + index)
		-- value = value * 100 + two digits
		lo = lo * 100 + rshift(byte, 4) * 10 + band(byte, 0x0F)
		const carry = floor(lo / TWO32)
		lo -= carry * TWO32
		hi = hi * 100 + carry
	end
	const s, re, rhi, rlo = fromMagnitude(rshift(cpu:read8(address + 9), 7), hi, lo)
	push(self, s, re, rhi, rlo)
end

local function fbstp(self: Fpu, cpu: any, e: any)
	const p = self.top
	const address = cpu:linear(e.seg, e.off, 10)
	const s = self.rSign[p]
	local hi, lo, flags = 0, 0, IE
	if self.tags[p] == TAG_EMPTY then
		stackUnderflow(self)
		if blocked then
			return
		end
		flags = bor(IE, SF)
	else
		hi, lo, flags = toInteger(self.control, s, self.rExp[p], self.rHi[p], self.rLo[p], 64)
		-- 18 digits: 10^18 = 0x0DE0B6B3_A7640000
		if hi > 0x0DE0B6B3 or (hi == 0x0DE0B6B3 and lo >= 0xA7640000) then
			flags = IE
		end
		if flags ~= 0 and storeBlocked(self, flags) then
			return
		end
	end
	if band(flags, IE) ~= 0 then
		-- packed BCD indefinite: FFFF C000 0000 0000 0000
		cpu:write32(address, 0)
		cpu:write32(address + 4, 0xC0000000)
		cpu:write16(address + 8, 0xFFFF)
	else
		for index = 0, 8 do
			const rest = (hi % 100) * TWO32 + lo
			hi = floor(hi / 100)
			lo = floor(rest / 100)
			const pair = rest - lo * 100
			const tens = floor(pair / 10)
			cpu:write8(address + index, tens * 16 + pair - tens * 10)
		end
		cpu:write8(address + 9, s * 0x80)
	end
	applyStoreFlags(self, flags)
	pop(self)
end

---------------------------------------------------------------------
-- control: environment, full state, initialisation
---------------------------------------------------------------------

local function fninit(self: Fpu)
	self.top = 0
	self.control = DEFAULT_CONTROL
	self.status = 0
	self.pendingMf = false
	self.instIP = 0
	self.instCS = 0
	self.dataIP = 0
	self.dataDS = 0
	self.fop = 0
	for index = 0, 7 do
		self.tags[index] = TAG_EMPTY -- the contents survive
	end
end

-- Unnormals with a valid tag can only come from state saved by the first
-- version of this file, which kept 53- and 24-bit results right-aligned.
local function canonicalize(self: Fpu)
	for index = 0, 7 do
		const e, hi, lo = self.rExp[index], self.rHi[index], self.rLo[index]
		if self.tags[index] == TAG_VALID and e ~= NAN_EXP and hi < HALF then
			if e ~= 0 and (hi ~= 0 or lo ~= 0) then
				const ne, nhi, nlo = normalize(e, hi, lo)
				if ne > 0 then
					self.rExp[index], self.rHi[index], self.rLo[index] = ne, nhi, nlo
				end
			end
		end
		if self.tags[index] ~= TAG_EMPTY then
			self.tags[index] = tagFor(self.rExp[index], self.rHi[index], self.rLo[index])
		end
	end
	self.canonical = true
end

-- real mode and V86 save 20/32-bit linear pointers instead of selector:offset
local function linearPointers(cpu: any): boolean
	return not cpu:isProtected() or cpu:isV86()
end

local function writeEnvironment(self: Fpu, cpu: any, address: number)
	const tag = self:tagWord()
	local fip, fcs, fdp, fds = self.instIP, self.instCS, self.dataIP, self.dataDS
	const real = linearPointers(cpu)
	if real then
		fip = band(fcs * 16 + fip, 0xFFFFFFFF)
		fdp = band(fds * 16 + fdp, 0xFFFFFFFF)
		fcs = bor(lshift(rshift(fip, 16), 12), self.fop)
		fds = lshift(rshift(fdp, 16), 12)
	end
	if cpu.operand32 then
		-- the unused upper halves are written as ones
		cpu:write32(address, bor(0xFFFF0000, self.control))
		cpu:write32(address + 4, bor(0xFFFF0000, self.status))
		cpu:write32(address + 8, bor(0xFFFF0000, tag))
		if real then
			cpu:write32(address + 12, bor(0xFFFF0000, band(fip, 0xFFFF)))
			cpu:write32(address + 16, fcs)
			cpu:write32(address + 20, bor(0xFFFF0000, band(fdp, 0xFFFF)))
			cpu:write32(address + 24, fds)
		else
			cpu:write32(address + 12, fip)
			cpu:write32(address + 16, bor(fcs, lshift(self.fop, 16)))
			cpu:write32(address + 20, fdp)
			cpu:write32(address + 24, bor(0xFFFF0000, fds))
		end
	else
		cpu:write16(address, self.control)
		cpu:write16(address + 2, self.status)
		cpu:write16(address + 4, tag)
		cpu:write16(address + 6, band(fip, 0xFFFF))
		cpu:write16(address + 8, band(fcs, 0xFFFF))
		cpu:write16(address + 10, band(fdp, 0xFFFF))
		cpu:write16(address + 12, band(fds, 0xFFFF))
	end
end

-- loads everything but the per-register tags, which depend on the contents;
-- returns the image's tag word
local function readEnvironment(self: Fpu, cpu: any, address: number): number
	const wide = cpu.operand32
	const step = if wide then 4 else 2
	const control = cpu:read16(address)
	const status = cpu:read16(address + step)
	const tag = cpu:read16(address + step * 2)
	local fip, fcs, fdp, fds
	if wide then
		fip = cpu:read32(address + 12)
		fcs = cpu:read32(address + 16)
		fdp = cpu:read32(address + 20)
		fds = cpu:read32(address + 24)
	else
		fip = cpu:read16(address + 6)
		fcs = cpu:read16(address + 8)
		fdp = cpu:read16(address + 10)
		fds = cpu:read16(address + 12)
	end
	if linearPointers(cpu) then
		self.fop = band(fcs, 0x7FF)
		self.instIP = bor(band(fip, 0xFFFF), lshift(rshift(fcs, 12), 16))
		self.instCS = 0
		self.dataIP = bor(band(fdp, 0xFFFF), lshift(rshift(fds, 12), 16))
		self.dataDS = 0
	else
		self.fop = band(rshift(fcs, 16), 0x7FF) -- 0 for the 16-bit image
		self.instIP = fip
		self.instCS = band(fcs, 0xFFFF)
		self.dataIP = fdp
		self.dataDS = band(fds, 0xFFFF)
	end
	self.control = bor(band(control, CONTROL_BITS), CONTROL_FIXED)
	self.top = band(rshift(status, 11), 7)
	self.status = status
	refreshPending(self)
	return tag
end

local function fldenv(self: Fpu, cpu: any, e: any)
	const size = if cpu.operand32 then 28 else 14
	const address = cpu:linear(e.seg, e.off, size)
	cpu:read8(address + size - 1) -- take a page fault before changing any state
	const tag = readEnvironment(self, cpu, address)
	-- only "empty" is taken from the image; the rest follows the contents
	for index = 0, 7 do
		self.tags[index] = if band(rshift(tag, index * 2), 3) == TAG_EMPTY
			then TAG_EMPTY
			else tagFor(self.rExp[index], self.rHi[index], self.rLo[index])
	end
end

local function fnstenv(self: Fpu, cpu: any, e: any)
	writeEnvironment(self, cpu, cpu:linear(e.seg, e.off, if cpu.operand32 then 28 else 14))
	-- FNSTENV masks every exception once the image is written
	self.control = bor(self.control, 0x3F)
	refreshPending(self)
end

local function fnsave(self: Fpu, cpu: any, e: any)
	const size = if cpu.operand32 then 28 else 14
	const address = cpu:linear(e.seg, e.off, size + 80)
	writeEnvironment(self, cpu, address)
	for index = 0, 7 do
		const p = band(self.top + index, 7)
		writeM80(
			cpu,
			address + size + index * 10,
			self.rSign[p],
			self.rExp[p],
			self.rHi[p],
			self.rLo[p]
		)
	end
	fninit(self)
end

local function frstor(self: Fpu, cpu: any, e: any)
	const size = if cpu.operand32 then 28 else 14
	const address = cpu:linear(e.seg, e.off, size + 80)
	cpu:read8(address + size + 79) -- take a page fault before changing any state
	const tag = readEnvironment(self, cpu, address)
	for index = 0, 7 do
		const p = band(self.top + index, 7)
		self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p] =
			readM80(cpu, address + size + index * 10)
		self.tags[p] = band(rshift(tag, p * 2), 3)
	end
	canonicalize(self)
end

-- FLDL2T, FLDL2E, FLDPI, FLDLG2, FLDLN2: the ROM holds 66+ bits and the load
-- honors the rounding mode. Columns: exponent, high, low rounded down, low
-- rounded up, low rounded to nearest.
const CONSTANTS = {
	{ 0x4000, 0xD49A784B, 0xCD1B8AFE, 0xCD1B8AFF, 0xCD1B8AFE },
	{ 0x3FFF, 0xB8AA3B29, 0x5C17F0BB, 0x5C17F0BC, 0x5C17F0BC },
	{ 0x4000, 0xC90FDAA2, 0x2168C234, 0x2168C235, 0x2168C235 },
	{ 0x3FFD, 0x9A209A84, 0xFBCFF798, 0xFBCFF799, 0xFBCFF799 },
	{ 0x3FFE, 0xB17217F7, 0xD1CF79AB, 0xD1CF79AC, 0xD1CF79AC },
}

local function loadConstant(self: Fpu, _cpu: any, e: any)
	const index = e.rm
	if index == 0 then
		push(self, 0, BIAS, HALF, 0)
	elseif index == 6 then
		push(self, 0, 0, 0, 0)
	elseif index == 7 then
		invalid(self)
	else
		const row = CONSTANTS[index]
		const rc = band(self.control, RC_MASK)
		push(self, 0, row[1], row[2], row[if rc == 0 then 5 elseif rc == RC_UP then 4 else 3])
	end
end

---------------------------------------------------------------------
-- dispatch
---------------------------------------------------------------------

-- Handlers by (opcode - D8) * 8 + reg + 1, register forms 64 further. `false`
-- marks the control instructions, which neither wait for a pending exception
-- nor update the saved instruction pointer, and the reserved encodings.
const OPS: { Handler | false } = table.create(128, false :: any)
const REGISTER = 64

local function define(opcode: number, reg: number, handler: Handler)
	OPS[(opcode - 0xD8) * 8 + reg + 1] = handler
end

for reg = 0, 7 do
	define(0xD8, reg, function(self, cpu, e) -- m32
		const s, x, hi, lo = fromF32(cpu:read32(cpu:linear(e.seg, e.off, 4)))
		operateMemory(self, reg, s, x, hi, lo, F32_MIN_EXP)
	end)
	define(0xDC, reg, function(self, cpu, e) -- m64
		const address = cpu:linear(e.seg, e.off, 8)
		const low = cpu:read32(address)
		const s, x, hi, lo = fromF64(cpu:read32(address + 4), low)
		operateMemory(self, reg, s, x, hi, lo, F64_MIN_EXP)
	end)
	define(0xDA, reg, function(self, cpu, e) -- m32 integer
		const s, x, hi, lo = fromI32(cpu:read32(cpu:linear(e.seg, e.off, 4)))
		operateMemory(self, reg, s, x, hi, lo, 0)
	end)
	define(0xDE, reg, function(self, cpu, e) -- m16 integer
		const s, x, hi, lo = fromI16(cpu:read16(cpu:linear(e.seg, e.off, 2)))
		operateMemory(self, reg, s, x, hi, lo, 0)
	end)
	if reg ~= 2 and reg ~= 3 then
		define(0xD8, REGISTER + reg, function(self, _cpu, e)
			arithRegister(self, reg, e.rm, 0)
		end)
		define(0xDC, REGISTER + reg, function(self, _cpu, e)
			arithRegister(self, reg, e.rm, e.rm)
		end)
		define(0xDE, REGISTER + reg, function(self, _cpu, e)
			arithRegister(self, reg, e.rm, e.rm)
			if not blocked then
				pop(self)
			end
		end)
	end
end

define(0xD9, 0, function(self, cpu, e) -- FLD m32
	const s, x, hi, lo = fromF32(cpu:read32(cpu:linear(e.seg, e.off, 4)))
	load(self, s, x, hi, lo, F32_MIN_EXP)
end)
define(0xD9, 2, storeF32)
define(0xD9, 3, function(self, cpu, e)
	storeF32(self, cpu, e)
	if not blocked then
		pop(self)
	end
end)

define(0xDB, 0, function(self, cpu, e) -- FILD m32
	const s, x, hi, lo = fromI32(cpu:read32(cpu:linear(e.seg, e.off, 4)))
	push(self, s, x, hi, lo)
end)
define(0xDB, 2, function(self, cpu, e)
	storeInteger(self, cpu, e, 32)
end)
define(0xDB, 3, function(self, cpu, e)
	storeInteger(self, cpu, e, 32)
	if not blocked then
		pop(self)
	end
end)
define(0xDB, 5, function(self, cpu, e) -- FLD m80
	const s, x, hi, lo = readM80(cpu, cpu:linear(e.seg, e.off, 10))
	push(self, s, x, hi, lo)
end)
define(0xDB, 7, function(self, cpu, e) -- FSTP m80
	const p = self.top
	const address = cpu:linear(e.seg, e.off, 10)
	if self.tags[p] == TAG_EMPTY then
		stackUnderflow(self)
		if blocked then
			return
		end
		writeM80(cpu, address, 1, NAN_EXP, NAN_TOP_HI, 0)
	else
		writeM80(cpu, address, self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p])
		self.status = band(self.status, NOT_C1)
	end
	pop(self)
end)

define(0xDD, 0, function(self, cpu, e) -- FLD m64
	const address = cpu:linear(e.seg, e.off, 8)
	const low = cpu:read32(address)
	const s, x, hi, lo = fromF64(cpu:read32(address + 4), low)
	load(self, s, x, hi, lo, F64_MIN_EXP)
end)
define(0xDD, 2, storeF64)
define(0xDD, 3, function(self, cpu, e)
	storeF64(self, cpu, e)
	if not blocked then
		pop(self)
	end
end)

define(0xDF, 0, function(self, cpu, e) -- FILD m16
	const s, x, hi, lo = fromI16(cpu:read16(cpu:linear(e.seg, e.off, 2)))
	push(self, s, x, hi, lo)
end)
define(0xDF, 2, function(self, cpu, e)
	storeInteger(self, cpu, e, 16)
end)
define(0xDF, 3, function(self, cpu, e)
	storeInteger(self, cpu, e, 16)
	if not blocked then
		pop(self)
	end
end)
define(0xDF, 4, fbld)
define(0xDF, 5, function(self, cpu, e) -- FILD m64
	const address = cpu:linear(e.seg, e.off, 8)
	local lo = cpu:read32(address)
	local hi = cpu:read32(address + 4)
	local s = 0
	if hi >= HALF then
		s = 1
		hi = if lo == 0 then TWO32 - hi else bnot(hi)
		lo = if lo == 0 then 0 else TWO32 - lo
	end
	const rs, x, rhi, rlo = fromMagnitude(s, hi, lo)
	push(self, rs, x, rhi, rlo)
end)
define(0xDF, 6, fbstp)
define(0xDF, 7, function(self, cpu, e)
	storeInteger(self, cpu, e, 64)
	if not blocked then
		pop(self)
	end
end)

local function fcom(self: Fpu, _cpu: any, e: any)
	compareRegister(self, e.rm, false)
end
local function fcomp(self: Fpu, _cpu: any, e: any)
	compareRegister(self, e.rm, false)
	if not blocked then
		pop(self)
	end
end
local function fstp(self: Fpu, _cpu: any, e: any)
	storeRegister(self, e.rm)
	if not blocked then
		pop(self)
	end
end
define(0xD8, REGISTER + 2, fcom)
define(0xD8, REGISTER + 3, fcomp)
define(0xDC, REGISTER + 2, fcom) -- undocumented aliases that every x87 decodes
define(0xDC, REGISTER + 3, fcomp)
define(0xDE, REGISTER + 2, fcomp)
define(0xD9, REGISTER + 1, fxch)
define(0xDD, REGISTER + 1, fxch)
define(0xDF, REGISTER + 1, fxch)
define(0xD9, REGISTER + 3, fstp)
define(0xDD, REGISTER + 3, fstp)
define(0xDF, REGISTER + 2, fstp)
define(0xDF, REGISTER + 3, fstp)

define(0xD9, REGISTER + 0, function(self, _cpu, e) -- FLD ST(i)
	const q = band(self.top + e.rm, 7)
	if self.tags[q] == TAG_EMPTY then
		stackUnderflow(self)
		if not blocked then
			const top = band(self.top + 7, 7)
			setPhysical(self, top, 1, NAN_EXP, NAN_TOP_HI, 0)
			setTop(self, top)
		end
		return
	end
	push(self, self.rSign[q], self.rExp[q], self.rHi[q], self.rLo[q])
end)
define(0xD9, REGISTER + 2, function(self, _cpu, e) -- FNOP
	if e.rm ~= 0 then
		invalid(self)
	end
end)
define(0xD9, REGISTER + 4, function(self, _cpu, e)
	const index = e.rm
	const p = self.top
	if index <= 1 then -- FCHS, FABS
		if needTop(self) then
			self.rSign[p] = if index == 0 then 1 - self.rSign[p] else 0
		end
	elseif index == 4 then -- FTST
		compareMemory(self, false, 0, 0, 0, 0, 0)
	elseif index == 5 then
		fxam(self)
	else
		invalid(self)
	end
end)
define(0xD9, REGISTER + 5, loadConstant)
define(0xD9, REGISTER + 6, function(self, _cpu, e)
	const index = e.rm
	if index == 0 or index == 1 or index == 3 then
		extended(self, index)
	elseif index == 2 then
		fptan(self)
	elseif index == 4 then
		fxtract(self)
	elseif index == 5 then
		fprem(self, true)
	else -- FDECSTP, FINCSTP: tags stay where they are
		self.status = band(self.status, NOT_C1)
		setTop(self, band(self.top + (if index == 6 then 7 else 1), 7))
	end
end)
define(0xD9, REGISTER + 7, function(self, _cpu, e)
	const index = e.rm
	if index == 0 then
		fprem(self, false)
	elseif index == 1 then
		extended(self, 9)
	elseif index == 2 then
		fsqrt(self)
	elseif index == 3 then
		fsin(self, true)
	elseif index == 4 then
		frndint(self)
	elseif index == 5 then
		fscale(self)
	elseif index == 6 then
		fsin(self, false)
	else
		fcos(self)
	end
end)

local function fcmov(self: Fpu, cpu: any, e: any)
	const p = self.top
	const q = band(p + e.rm, 7)
	if self.tags[p] == TAG_EMPTY or self.tags[q] == TAG_EMPTY then
		stackUnderflow(self)
		deliver(self, p, 1, NAN_EXP, NAN_TOP_HI, 0)
		return
	end
	self.status = band(self.status, NOT_C1)
	const mask = if e.reg == 0
		then 0x01
		elseif e.reg == 1 then 0x40
		elseif e.reg == 2 then 0x41
		else 0x04
	if band(cpu.flags, mask) ~= 0 then
		setPhysical(self, p, self.rSign[q], self.rExp[q], self.rHi[q], self.rLo[q])
	end
end
for reg = 0, 3 do
	define(0xDA, REGISTER + reg, fcmov)
end

local function comparePopBoth(quiet: boolean): Handler
	return function(self, _cpu, e)
		if e.rm ~= 1 then
			invalid(self)
			return
		end
		compareRegister(self, 1, quiet)
		if not blocked then
			pop(self)
			pop(self)
		end
	end
end
define(0xDA, REGISTER + 5, comparePopBoth(true)) -- FUCOMPP
define(0xDE, REGISTER + 3, comparePopBoth(false)) -- FCOMPP

define(0xDB, REGISTER + 5, function(self, cpu, e) -- FUCOMI
	compareToFlags(self, cpu, e.rm, true)
end)
define(0xDB, REGISTER + 6, function(self, cpu, e) -- FCOMI
	compareToFlags(self, cpu, e.rm, false)
end)
define(0xDF, REGISTER + 5, function(self, cpu, e) -- FUCOMIP
	compareToFlags(self, cpu, e.rm, true)
	if not blocked then
		pop(self)
	end
end)
define(0xDF, REGISTER + 6, function(self, cpu, e) -- FCOMIP
	compareToFlags(self, cpu, e.rm, false)
	if not blocked then
		pop(self)
	end
end)

define(0xDD, REGISTER + 0, function(self, _cpu, e) -- FFREE
	self.status = band(self.status, NOT_C1)
	self.tags[band(self.top + e.rm, 7)] = TAG_EMPTY
end)
define(0xDF, REGISTER + 0, function(self, _cpu, e) -- FFREEP
	self.status = band(self.status, NOT_C1)
	self.tags[band(self.top + e.rm, 7)] = TAG_EMPTY
	pop(self)
end)
define(0xDD, REGISTER + 2, function(self, _cpu, e) -- FST ST(i)
	storeRegister(self, e.rm)
end)
define(0xDD, REGISTER + 4, function(self, _cpu, e) -- FUCOM
	compareRegister(self, e.rm, true)
end)
define(0xDD, REGISTER + 5, function(self, _cpu, e) -- FUCOMP
	compareRegister(self, e.rm, true)
	if not blocked then
		pop(self)
	end
end)

-- The control instructions. FLDCW, FLDENV and FRSTOR still wait for a pending
-- exception; the FN forms never do.
local function executeControl(self: Fpu, cpu: any, opcode: number, e: any)
	const reg = e.reg
	if e.mod == 3 then
		if opcode == 0xDF and reg == 4 and e.rm == 0 then -- FNSTSW AX
			cpu:wr(0, self.status)
			return
		elseif opcode == 0xDB and reg == 4 and e.rm < 5 then
			if e.rm == 2 then -- FNCLEX
				self.status = band(self.status, 0x7F00)
				self.pendingMf = false
			elseif e.rm == 3 then
				fninit(self)
			end
			return -- FNENI, FNDISI and FNSETPM do nothing since the 387
		end
	elseif opcode == 0xD9 and reg == 7 then -- FNSTCW
		cpu:write16(cpu:linear(e.seg, e.off, 2), self.control)
		return
	elseif opcode == 0xDD and reg == 7 then -- FNSTSW m16
		cpu:write16(cpu:linear(e.seg, e.off, 2), self.status)
		return
	elseif opcode == 0xD9 and reg == 6 then
		fnstenv(self, cpu, e)
		return
	elseif opcode == 0xDD and reg == 6 then
		fnsave(self, cpu, e)
		return
	end
	if self.pendingMf then
		cpu:fault(16)
	elseif e.mod ~= 3 and opcode == 0xD9 and reg == 5 then -- FLDCW
		self:setControl(cpu:read16(cpu:linear(e.seg, e.off, 2)))
	elseif e.mod ~= 3 and opcode == 0xD9 and reg == 4 then
		fldenv(self, cpu, e)
	elseif e.mod ~= 3 and opcode == 0xDD and reg == 4 then
		frstor(self, cpu, e)
	else
		invalid(self) -- reserved encoding
	end
end

function Fpu.reset(self: Fpu)
	self.invalidCount = 0
	self.stackFaultCount = 0
	self.mmx = false
	for index = 0, 7 do
		self.rSign[index] = 0
		self.rExp[index] = 0
		self.rHi[index] = 0
		self.rLo[index] = 0
	end
	fninit(self)
end

function Fpu.st(self: Fpu, index: number): number
	const p = band(self.top + index, 7)
	return toDouble(self.rSign[p], self.rExp[p], self.rHi[p], self.rLo[p])
end

function Fpu.tagWord(self: Fpu): number
	local word = 0
	for index = 0, 7 do
		word = bor(word, lshift(band(self.tags[index], 3), index * 2))
	end
	return word
end

-- What every MMX instruction but EMMS does to the x87 state: TOP is 0 and no
-- register is empty.
function Fpu.enterMmx(self: Fpu)
	if not self.canonical then
		canonicalize(self)
	end
	setTop(self, 0)
	for index = 0, 7 do
		if self.tags[index] == TAG_EMPTY then
			self.tags[index] = tagFor(self.rExp[index], self.rHi[index], self.rLo[index])
		end
	end
	self.mmx = true
end

function Fpu.emms(self: Fpu)
	setTop(self, 0)
	for index = 0, 7 do
		self.tags[index] = TAG_EMPTY
	end
	self.mmx = false
end

function Fpu.wait(self: Fpu, cpu: any)
	if self.pendingMf then
		cpu:fault(16)
	end
end

function Fpu.execute(self: Fpu, cpu: any, opcode: number, e: any)
	self.mmx = false
	if not self.canonical then
		canonicalize(self)
	end
	const mod, reg = e.mod, e.reg
	const key = (opcode - 0xD8) * 8 + reg + 1
	const handler = if mod == 3 then OPS[key + REGISTER] else OPS[key]
	if not handler then
		executeControl(self, cpu, opcode, e)
		return
	end
	if self.pendingMf then
		cpu:fault(16)
		return
	end
	self:run(
		cpu,
		handler,
		e,
		cpu.opIP,
		cpu.cs,
		if mod ~= 3 then cpu[e.seg] else 0,
		(opcode - 0xD8) * 256 + mod * 64 + reg * 8 + e.rm
	)
end

-- Run a decoded instruction that execute() or core/Fast.lua has cleared to run:
-- no exception is pending. `cpu` only has to provide the memory access.
function Fpu.run(
	self: Fpu,
	cpu: any,
	handler: Handler,
	e: any,
	ip: number,
	cs: number,
	ds: number,
	fop: number
)
	blocked = false
	self.mmx = false
	self.instIP = ip
	self.instCS = cs
	self.fop = fop
	if e.mod ~= 3 then
		self.dataIP = e.off
		self.dataDS = ds
	end
	handler(self, cpu, e)
end

-- The handler of an instruction that needs nothing of the CPU but its memory
-- operand; core/Fast.lua keeps it with the decoded instruction and calls run().
function Fpu.handlerFor(opcode: number, mod: number, reg: number): Handler?
	const key = (opcode - 0xD8) * 8 + reg + 1
	if mod ~= 3 then
		return OPS[key] or nil
	elseif
		(opcode == 0xDA and reg < 4) -- FCMOVcc
		or ((opcode == 0xDB or opcode == 0xDF) and (reg == 5 or reg == 6)) -- FCOMI
	then
		return nil
	end
	return OPS[key + REGISTER] or nil
end

-- FLDCW with no exception pending.
function Fpu.setControl(self: Fpu, control: number)
	self.control = bor(band(control, CONTROL_BITS), CONTROL_FIXED)
	refreshPending(self)
end

function Fpu.new()
	local self = setmetatable({}, Fpu) :: any
	self.rSign = {}
	self.rExp = {}
	self.rHi = {}
	self.rLo = {}
	self.tags = {}
	self.canonical = false
	Fpu.reset(self)
	return self
end

return Fpu
