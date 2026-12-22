--!nonstrict
-- MmxTests.lua -- Pentium MMX instructions: MMX, CPUID, CMPXCHG8B, the MSRs and
-- the time-stamp counter.

const band, bxor, rshift = bit32.band, bit32.bxor, bit32.rshift
const Memory = require("../core/Memory")
const Cpu = require("../core/Cpu")
const Fpu = require("../core/Fpu")
const Mmx = require("../core/Mmx")
const Machine = require("../core/Machine")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

-- Results of a real CPU: tools/mmx_vectors.py runs each opcode on 400 inputs.
const HARDWARE = {
	[0x60] = 0x926E951A,
	[0x61] = 0x304F2F81,
	[0x62] = 0x1FF55D6E,
	[0x63] = 0x94529D8A,
	[0x64] = 0x674CC9A8,
	[0x65] = 0x45514456,
	[0x66] = 0xE609F4D9,
	[0x67] = 0x3294A929,
	[0x68] = 0xCA9A0725,
	[0x69] = 0x3E991B13,
	[0x6A] = 0x420A9F11,
	[0x6B] = 0xC2F924F6,
	[0x74] = 0x22F7C5A3,
	[0x75] = 0x893F59F9,
	[0x76] = 0x1E9C5920,
	[0xD1] = 0xB38FC2A9,
	[0xD2] = 0xEBBCE2BD,
	[0xD3] = 0x452E2913,
	[0xD5] = 0x10DE04D6,
	[0xD8] = 0xA466BEDB,
	[0xD9] = 0x2CF661C8,
	[0xDB] = 0x45B1AA82,
	[0xDC] = 0x26CF1D95,
	[0xDD] = 0x4A2C90EC,
	[0xDF] = 0x9A67BF58,
	[0xE1] = 0x4E6104AB,
	[0xE2] = 0x4B888114,
	[0xE5] = 0x9B34A8A9,
	[0xE8] = 0xB00B4E25,
	[0xE9] = 0x1A9AB6F1,
	[0xEB] = 0xFCF7BE39,
	[0xEC] = 0x26110244,
	[0xED] = 0xDD01A03B,
	[0xEF] = 0x945E71CF,
	[0xF1] = 0x1077563C,
	[0xF2] = 0x666041A5,
	[0xF3] = 0xDAFBC256,
	[0xF5] = 0x77731B09,
	[0xF8] = 0xA90AD5D5,
	[0xF9] = 0x5CF1F27E,
	[0xFA] = 0xFC488F74,
	[0xFC] = 0xC11A4A56,
	[0xFD] = 0xB8331A98,
	[0xFE] = 0xEEABD757,
}
const ROUNDS = 400
const EDGES = {
	0,
	0xFFFFFFFF,
	0x80008000,
	0x7FFF7FFF,
	0x80808080,
	0x7F7F7F7F,
	0x80000000,
	0x7FFFFFFF,
	0x00010001,
	0x00FF0100,
}
const SHIFTS = { 0xD1, 0xD2, 0xD3, 0xE1, 0xE2, 0xF1, 0xF2, 0xF3 }

T("mmx_matches_hardware", function(expect)
	for op, want in HARDWARE do
		const f = Mmx.OPS[op]
		local seed = op
		local function draw()
			seed = (seed * 1664525 + 1013904223) % 2 ^ 32
			const pick = rshift(seed, 24)
			return if pick < 60 then EDGES[pick % 10 + 1] else bxor(seed, rshift(seed, 13))
		end
		local check = 0
		for _ = 1, ROUNDS do
			const dh, dl = draw(), draw()
			local sh, sl = draw(), draw()
			if table.find(SHIFTS, op) then
				sh = if sh < 0x08000000 then sh else 0
				sl %= 70
			end
			const hi, lo = f(dh, dl, sh, sl)
			check = (bxor(check, hi) * 33 + lo) % 2 ^ 32
		end
		expect(check == want, ("0F %02X: %08X, hardware %08X"):format(op, check, want))
	end
end)

-- A real-mode machine with code at 0600:0100 and data in the same segment.
local function machine(code, enableFpu: boolean?)
	const fpu = if enableFpu == false then nil else Fpu.new()
	const m = Machine.new({ Memory = Memory, Cpu = Cpu }, {
		memorySize = 1024 * 1024,
		cpu = { cpuLevel = "486", fpu = fpu },
	})
	const cpu = m.cpu
	cpu.cs, cpu.ds, cpu.es, cpu.ss = 0x600, 0x600, 0x600, 0x600
	cpu.ip = 0x100
	cpu.r[5] = 0xFFFE
	const bytes = string.gsub(code, "%s", "")
	for at = 1, #bytes, 2 do
		m.mem:write8(0x6100 + at // 2, tonumber(string.sub(bytes, at, at + 1), 16))
	end
	m.mem:write8(0x6100 + #bytes // 2, 0xF4) -- HLT
	-- Faults 6, 7, 13 and 16 stop at 0000:0500 + vector.
	for _, vector in { 6, 7, 13, 16 } do
		m.mem:write32(vector * 4, 0x500 + vector)
		m.mem:write8(0x500 + vector, 0xF4)
	end
	return m, cpu, fpu
end
local function put(m, address, hi, lo)
	m.mem:write32(0x6000 + address, lo)
	m.mem:write32(0x6000 + address + 4, hi)
end
local function get(m, address): string
	return ("%08X%08X"):format(m.mem:read32(0x6004 + address), m.mem:read32(0x6000 + address))
end
local function faulted(m, vector): boolean
	return m.cpu.cs == 0 and m.cpu.ip == 0x501 + vector
end

T("mmx_operands", function(expect)
	const m, cpu = machine(table.concat({
		"0F6F0E0003", -- MOVQ mm1,[300]
		"0F6FD1", -- MOVQ mm2,mm1
		"0FFD160803", -- PADDW mm2,[308]
		"0F7F161003", -- MOVQ [310],mm2
		"66B878563412", -- MOV EAX,12345678
		"0F6ED8", -- MOVD mm3,eax
		"0F621E0003", -- PUNPCKLDQ mm3,[300]
		"0F7F1E1803", -- MOVQ [318],mm3
		"0F7E1E2003", -- MOVD [320],mm3
		"0F7ED3", -- MOVD ebx,mm2
		"0F71F104", -- PSLLW mm1,4
		"0F72E108", -- PSRAD mm1,8
		"0F73D110", -- PSRLQ mm1,16
		"0F7FCC", -- MOVQ mm4,mm1
		"0F7F262803", -- MOVQ [328],mm4
		"0F77", -- EMMS
	}))
	put(m, 0x300, 0x87654321, 0xFFFF0001)
	put(m, 0x308, 0x00010001, 0x00020003)
	m:run(40)
	expect(get(m, 0x310) == "8766432200010004", "PADDW " .. get(m, 0x310))
	expect(get(m, 0x318) == "FFFF000112345678", "PUNPCKLDQ " .. get(m, 0x318))
	expect(get(m, 0x320) == "0000000012345678", "MOVD m32 " .. get(m, 0x320))
	expect(cpu:rr32(3) == 0x00010004, ("MOVD ebx %08X"):format(cpu:rr32(3)))
	-- 7650 3210 FFF0 0010 -> 00765032 FFFFF000 -> 0000 0076 5032 FFFF
	expect(get(m, 0x328) == "000000765032FFFF", "shifts " .. get(m, 0x328))
end)

-- FNINIT, FLDZ, FLD1, FLD1, one MMX instruction, FNSTENV: status and tag words
-- as this PC's CPU stores them.
T("mmx_x87_state", function(expect)
	const cases = {
		{ "", 0x2800, 0x43FF },
		{ "0F6FC8", 0x0000, 0x4159 }, -- MOVQ mm1,mm0
		{ "0F7F0E8003", 0x0000, 0x4155 }, -- MOVQ [380],mm1
		{ "0F6EC1", 0x0000, 0x4156 }, -- MOVD mm0,ecx
		{ "0F6FC80F77", 0x0000, 0xFFFF }, -- MOVQ, EMMS
		{ "0F77", 0x0000, 0xFFFF },
	}
	for _, case in cases do
		const m, _, fpu = machine("DBE3 D9EE D9E8 D9E8" .. case[1] .. "66D9360003")
		m:run(20)
		const status, tag = m.mem:read16(0x6304), m.mem:read16(0x6308)
		expect(status == case[2], ("%s: status %04X"):format(case[1], status))
		expect(tag == case[3], ("%s: tag %04X"):format(case[1], tag))
		if case[1] == "0F6EC1" then
			expect(fpu.rSign[0] == 1 and fpu.rExp[0] == 0x7FFF, "sign and exponent are ones")
		end
	end
	-- x87 code works again after EMMS: FLD1, MOVQ mm0,mm1, EMMS, FLD1.
	const m, _, fpu = machine("D9E8 0F6FC1 0F77 D9E8 0F6FC1 0F77 D9E8 D9E8 DEC1")
	m:run(20)
	expect(fpu:st(0) == 2, "x87 after EMMS")
	expect(m.cpu.halted and not faulted(m, 6), "ran to the end")
end)

T("mmx_faults", function(expect)
	local m, cpu = machine("0F77")
	cpu.cr0 = 0x14 -- EM
	m:run(4)
	expect(faulted(m, 6), "EM: #UD")
	m, cpu = machine("0F6FC1")
	cpu.cr0 = 0x18 -- TS
	m:run(4)
	expect(faulted(m, 7), "TS: #NM")
	m, cpu = machine("0F6FC1", false)
	m:run(4)
	expect(faulted(m, 6), "no coprocessor: #UD")
	for _, code in { "0F71C904", "0F73E104", "0F711604" } do
		m = machine(code)
		m:run(4)
		expect(faulted(m, 6), code .. ": #UD")
	end
	local fpu
	m, cpu, fpu = machine("0F6FC1")
	fpu.pendingMf = true
	m:run(4)
	expect(faulted(m, 16), "pending x87 error: #MF")
end)

T("cpuid_pentium_mmx", function(expect)
	-- PUSHFD, POP EAX, XOR EAX,200000, PUSH EAX, POPFD, PUSHFD, POP ESI
	local m, cpu = machine("669C 6658 663500002000 6650 669D 669C 665E")
	m:run(20)
	expect(band(cpu:rr32(6), 0x200000) ~= 0, "EFLAGS.ID can be set")
	m, cpu = machine("66B801000000 0FA2")
	m:run(5)
	expect(cpu:rr32(0) == 0x543, ("signature %X"):format(cpu:rr32(0)))
	expect(cpu:rr32(2) == 0x00800131, ("features %08X"):format(cpu:rr32(2)))
	m, cpu = machine("66B801000000 0FA2", false)
	m:run(5)
	expect(cpu:rr32(2) == 0x00000130, "neither FPU nor MMX without a coprocessor")
end)

T("cmpxchg8b", function(expect)
	const code = "0FC70E0003" -- CMPXCHG8B [300]
	for _, equal in { true, false } do
		const m, cpu = machine(code)
		put(m, 0x300, 0x11223344, 0x55667788)
		cpu:wr32(0, 0x55667788)
		cpu:wr32(2, if equal then 0x11223344 else 0x11223345)
		cpu:wr32(3, 0xAAAA0001)
		cpu:wr32(1, 0xBBBB0002)
		m:run(4)
		expect((band(cpu.flags, 0x40) ~= 0) == equal, "ZF")
		if equal then
			expect(get(m, 0x300) == "BBBB0002AAAA0001", "stored " .. get(m, 0x300))
		else
			expect(get(m, 0x300) == "1122334455667788", "memory unchanged")
			expect(cpu:rr32(2) == 0x11223344 and cpu:rr32(0) == 0x55667788, "loaded EDX:EAX")
		end
	end
	for _, bad in { "0FC7C9", "0FC7160003" } do
		const m = machine(bad)
		m:run(4)
		expect(faulted(m, 6), bad .. ": #UD")
	end
end)

T("wait_time_stamp_and_msrs", function(expect)
	local m, cpu = machine("9B")
	cpu.cr0 = 0x1A
	m:run(2)
	expect(faulted(m, 7), "WAIT with MP and TS: #NM")
	m, cpu = machine("9B")
	cpu.cr0 = 0x18
	m:run(2)
	expect(cpu.halted and not faulted(m, 7), "WAIT with TS alone runs")
	-- RDTSC past 2^32 carries into EDX.
	m, cpu = machine("0F31")
	cpu.tsc = 5 * 2 ^ 32 + 7
	m:run(1)
	expect(cpu:rr32(2) == 5 and cpu:rr32(0) == 7, ("TSC %X:%X"):format(cpu:rr32(2), cpu:rr32(0)))
	-- WRMSR 10h moves the counter but not the machine's own step count.
	m, cpu = machine("66B910000000 66BA02000000 66B800010000 0F30 0F32")
	m:run(5)
	expect(cpu:rr32(2) == 2 and cpu:rr32(0) == 0x101, ("TSC %X"):format(cpu:rr32(0)))
	expect(cpu.tsc == 5, "steps " .. cpu.tsc)
	-- Another register keeps its value; an unknown one is #GP.
	m, cpu = machine("66B911000000 66B834120000 0F30 6631C0 0F32")
	m:run(6)
	expect(cpu:rr32(0) == 0x1234, "CESR")
	-- A 64-bit value keeps its low bits.
	m, cpu = machine("66B910000000 66BA00000080 66B800000000 0F30 0F31")
	m:run(5)
	expect(cpu:rr32(2) == 0x80000000 and cpu:rr32(0) == 1, ("large TSC %X"):format(cpu:rr32(0)))
	m, cpu = machine("66B913000000 66B834120000 0F30 66B901000000 0F33")
	m:run(5)
	expect(cpu:rr32(0) == 0x1234, "RDPMC reads counter 1")
	for _, code in { "0F30", "0F32", "0F33" } do
		m = machine("66B9FF000000" .. code)
		m:run(4)
		expect(faulted(m, 13), code .. " of an unknown MSR: #GP")
	end
end)

return TESTS
