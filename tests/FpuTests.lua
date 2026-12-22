--!nonstrict
-- FpuTests.lua -- x87 subset through Machine.new with a real 486 CPU config.

const band, bor, rshift = bit32.band, bit32.bor, bit32.rshift
const Memory = require("../core/Memory")
const Cpu = require("../core/Cpu")
const Fpu = require("../core/Fpu")
const Machine = require("../core/Machine")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function newMachine(enableFpu)
	const fpu = if enableFpu == false then nil else Fpu.new()
	const m = Machine.new({ Memory = Memory, Cpu = Cpu }, {
		memorySize = 1024 * 1024,
		cpu = { cpuLevel = "486", fpu = fpu },
	})
	const cpu = m.cpu
	cpu.cs, cpu.ds, cpu.es, cpu.ss = 0x600, 0x600, 0x600, 0x600
	cpu.ip = 0x100
	cpu.r[5] = 0xFFFE
	return m, fpu
end

local function putCode(m, bytes)
	const full = table.create(#bytes + 1)
	for index = 1, #bytes do
		full[index] = bytes[index]
	end
	full[#bytes + 1] = 0xF4 -- HLT
	const buf = buffer.create(#full)
	for index = 1, #full do
		buffer.writeu8(buf, index - 1, full[index])
	end
	m.mem:copyFrom(0x6000 + 0x100, buf)
end

local function putData(m, address, bytes)
	const buf = buffer.create(#bytes)
	for index = 1, #bytes do
		buffer.writeu8(buf, index - 1, bytes[index])
	end
	m.mem:copyFrom(0x6000 + address, buf)
end

local function putF32(m, address, value)
	const buf = buffer.create(4)
	buffer.writef32(buf, 0, value)
	m.mem:copyFrom(0x6000 + address, buf)
end

local function putF64(m, address, value)
	const buf = buffer.create(8)
	buffer.writef64(buf, 0, value)
	m.mem:copyFrom(0x6000 + address, buf)
end

local function readF32(m, address)
	const buf = buffer.create(4)
	buffer.writeu32(buf, 0, m.mem:read32(0x6000 + address))
	return buffer.readf32(buf, 0)
end

local function readF64(m, address)
	const buf = buffer.create(8)
	buffer.writeu32(buf, 0, m.mem:read32(0x6000 + address))
	buffer.writeu32(buf, 4, m.mem:read32(0x6000 + address + 4))
	return buffer.readf64(buf, 0)
end

local function closeTo(expect, got, want, name)
	expect(math.abs(got - want) < 1e-6, string.format("%s got=%g want=%g", name, got, want))
end

T("fpu_m32_m64_stack", function(expect)
	const m, fpu = newMachine()
	putF32(m, 0x300, 1.5)
	putF32(m, 0x304, 2.75)
	putF64(m, 0x308, 1.25)
	putF64(m, 0x310, 2.5)
	putCode(m, {
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD dword [0x300]
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD dword [0x304]
		0xD9,
		0x1E,
		0x20,
		0x03, -- FSTP dword [0x320]
		0xD9,
		0x1E,
		0x24,
		0x03, -- FSTP dword [0x324]
		0xDD,
		0x06,
		0x08,
		0x03, -- FLD qword [0x308]
		0xDD,
		0x06,
		0x10,
		0x03, -- FLD qword [0x310]
		0xDD,
		0x1E,
		0x28,
		0x03, -- FSTP qword [0x328]
		0xDD,
		0x1E,
		0x30,
		0x03, -- FSTP qword [0x330]
	})
	m:run(100)
	closeTo(expect, readF32(m, 0x320), 2.75, "first m32")
	closeTo(expect, readF32(m, 0x324), 1.5, "second m32")
	closeTo(expect, readF64(m, 0x328), 2.5, "first m64")
	closeTo(expect, readF64(m, 0x330), 1.25, "second m64")
	expect(fpu.top == 0, "TOP after pops=" .. fpu.top)
	expect(fpu:tagWord() == 0xFFFF, string.format("tag word=%04X", fpu:tagWord()))
end)

T("fpu_fild_fistp", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x2E, 0xFB }) -- -1234
	putData(m, 0x304, { 0x40, 0xE2, 0x01, 0x00 }) -- 123456
	putCode(m, {
		0xDF,
		0x06,
		0x00,
		0x03, -- FILD word [0x300]
		0xDF,
		0x1E,
		0x10,
		0x03, -- FISTP word [0x310]
		0xDB,
		0x06,
		0x04,
		0x03, -- FILD dword [0x304]
		0xDB,
		0x1E,
		0x14,
		0x03, -- FISTP dword [0x314]
	})
	m:run(100)
	expect(
		m.mem:read16(0x6000 + 0x310) == 0xFB2E,
		string.format("word=%04X", m.mem:read16(0x6000 + 0x310))
	)
	expect(m.mem:read32(0x6000 + 0x314) == 123456, "dword=" .. m.mem:read32(0x6000 + 0x314))
	expect(fpu.top == 0 and fpu:tagWord() == 0xFFFF, "stack not empty")
end)

T("fpu_arith", function(expect)
	const m, fpu = newMachine()
	putF32(m, 0x300, 2.5)
	putF32(m, 0x304, 4.0)
	putCode(m, {
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 2.5
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 4.0
		0xD8,
		0xC1, -- FADD ST0,ST1
		0xD9,
		0x1E,
		0x20,
		0x03, -- FSTP [0x320]
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 4.0
		0xD8,
		0xC9, -- FMUL ST0,ST1
		0xD9,
		0x1E,
		0x24,
		0x03, -- FSTP [0x324]
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 4.0
		0xD8,
		0xF1, -- FDIV ST0,ST1
		0xD9,
		0x1E,
		0x28,
		0x03, -- FSTP [0x328]
		0xD9,
		0x1E,
		0x2C,
		0x03, -- FSTP [0x32C] (drain 2.5)
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 2.5
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 4.0
		0xDE,
		0xC1, -- FADDP ST1,ST0
		0xD9,
		0x1E,
		0x30,
		0x03, -- FSTP [0x330]
	})
	m:run(100)
	closeTo(expect, readF32(m, 0x320), 6.5, "FADD")
	closeTo(expect, readF32(m, 0x324), 10.0, "FMUL")
	closeTo(expect, readF32(m, 0x328), 1.6, "FDIV")
	closeTo(expect, readF32(m, 0x330), 6.5, "FADDP")
	expect(fpu.top == 0 and fpu:tagWord() == 0xFFFF, "stack not empty after arithmetic")
end)

T("fpu_fxch", function(expect)
	const m, fpu = newMachine()
	putF32(m, 0x300, 1.5)
	putF32(m, 0x304, 4.0)
	putCode(m, {
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 1.5
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 4.0
		0xD9,
		0xC9, -- FXCH ST1
		0xD9,
		0x1E,
		0x20,
		0x03, -- FSTP [0x320] -> 1.5
		0xD9,
		0x1E,
		0x24,
		0x03, -- FSTP [0x324] -> 4.0
	})
	m:run(100)
	closeTo(expect, readF32(m, 0x320), 1.5, "FXCH first")
	closeTo(expect, readF32(m, 0x324), 4.0, "FXCH second")
	expect(fpu.top == 0, "TOP=" .. fpu.top)
end)

T("fpu_compare_fstsw", function(expect)
	const m, fpu = newMachine()
	putF32(m, 0x300, 1.5)
	putF32(m, 0x304, 2.5)
	putCode(m, {
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 1.5
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 2.5
		0xD8,
		0xD1, -- FCOM ST1 (greater)
		0xDF,
		0xE0, -- FSTSW AX
		0xA3,
		0x20,
		0x03, -- MOV [0x320],AX
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 1.5
		0xD8,
		0xD1, -- FCOM ST1 (less)
		0xDF,
		0xE0, -- FSTSW AX
		0xA3,
		0x22,
		0x03, -- MOV [0x322],AX
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 1.5
		0xD8,
		0xD1, -- FCOM ST1 (equal)
		0xDF,
		0xE0, -- FSTSW AX
		0xA3,
		0x24,
		0x03, -- MOV [0x324],AX
	})
	m:run(100)
	const greater = m.mem:read16(0x6000 + 0x320)
	const less = m.mem:read16(0x6000 + 0x322)
	const equal = m.mem:read16(0x6000 + 0x324)
	expect(band(greater, 0x4700) == 0, string.format("greater flags=%04X", greater))
	expect(band(less, 0x4700) == 0x0100, string.format("less flags=%04X", less))
	expect(band(equal, 0x4700) == 0x4000, string.format("equal flags=%04X", equal))
	expect(band(equal, 0xFFFF) == band(fpu.status, 0xFFFF), "FSTSW did not read the status word")
end)

T("fpu_fninit_control", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x7F, 0x07 }) -- control 0x077F
	putCode(m, {
		0xD9,
		0xE8, -- FLD1
		0xD9,
		0x2E,
		0x00,
		0x03, -- FLDCW [0x300]
		0xD9,
		0x3E,
		0x02,
		0x03, -- FNSTCW [0x302]
		0xDB,
		0xE3, -- FNINIT
	})
	m:run(100)
	expect(
		m.mem:read16(0x6000 + 0x302) == 0x077F,
		string.format("control=%04X", m.mem:read16(0x6000 + 0x302))
	)
	expect(fpu.control == 0x037F, string.format("post-init control=%04X", fpu.control))
	expect(fpu.top == 0, "post-init TOP=" .. fpu.top)
	expect(fpu.status == 0, string.format("post-init status=%04X", fpu.status))
	expect(fpu:tagWord() == 0xFFFF, string.format("post-init tag=%04X", fpu:tagWord()))
end)

T("fpu_exception_clear", function(expect)
	const m, fpu = newMachine()
	putCode(m, {
		0xD9,
		0xEE, -- FLDZ
		0xD9,
		0xE8, -- FLD1
		0xD8,
		0xF1, -- FDIV ST0,ST1 -> 1/0
		0xDB,
		0xE2, -- FNCLEX
	})
	m:run(100)
	expect(
		band(fpu.status, 0x00FF) == 0,
		string.format("exception bits after FNCLEX=%04X", fpu.status)
	)
end)

T("fpu_subr_divr_and_compare_pop", function(expect)
	const m, fpu = newMachine()
	putF32(m, 0x300, 8.0)
	putF32(m, 0x304, 2.0)
	putCode(m, {
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 8
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 2
		0xD8,
		0xE9, -- FSUBR ST0,ST1 -> 8 - 2
		0xD9,
		0x1E,
		0x20,
		0x03, -- FSTP [0x320]
		0xD9,
		0x1E,
		0x2C,
		0x03, -- FSTP [0x32C] (drain)
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 8
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 2
		0xD8,
		0xF9, -- FDIVR ST0,ST1 -> 8 / 2
		0xD9,
		0x1E,
		0x24,
		0x03, -- FSTP [0x324]
		0xD9,
		0x1E,
		0x2E,
		0x03, -- FSTP [0x32E] (drain)
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 2
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 2
		0xDE,
		0xD9, -- FCOMPP (equal)
		0xDF,
		0xE0, -- FSTSW AX
		0xA3,
		0x28,
		0x03, -- MOV [0x328],AX
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 2
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 8
		0xDA,
		0xE9, -- FUCOMPP (greater)
		0xDF,
		0xE0, -- FSTSW AX
		0xA3,
		0x2A,
		0x03, -- MOV [0x32A],AX
	})
	m:run(100)
	closeTo(expect, readF32(m, 0x320), 6.0, "FSUBR")
	closeTo(expect, readF32(m, 0x324), 4.0, "FDIVR")
	expect(band(m.mem:read16(0x6000 + 0x328), 0x4700) == 0x4000, "FCOMPP equal flags")
	expect(band(m.mem:read16(0x6000 + 0x32A), 0x4700) == 0, "FUCOMPP greater flags")
	expect(fpu.top == 0 and fpu:tagWord() == 0xFFFF, "compare-pop stack not empty")
end)

T("fpu_register_and_rounding", function(expect)
	const m, fpu = newMachine()
	putF32(m, 0x300, 2.7)
	putF32(m, 0x308, 2.0)
	putData(m, 0x304, { 0x7F, 0x07 }) -- round down, 64-bit precision
	putData(m, 0x306, { 0x7F, 0x03 }) -- round nearest
	putCode(m, {
		0xD9,
		0xE8, -- FLD1
		0xD9,
		0xE8, -- FLD1
		0xD8,
		0xC0, -- FADD ST0,ST0
		0xDD,
		0xD1, -- FST ST1
		0xDD,
		0xD8, -- FSTP ST0
		0xD9,
		0x1E,
		0x20,
		0x03, -- FSTP [0x320]
		0xD9,
		0xE8, -- FLD1
		0xDD,
		0xC0, -- FFREE ST0
		0xD9,
		0xE8, -- FLD1 again after FFREE
		0xD9,
		0x1E,
		0x24,
		0x03, -- FSTP [0x324]
		0xD9,
		0x2E,
		0x04,
		0x03, -- FLDCW round-down
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 2.7
		0xD9,
		0xFC, -- FRNDINT
		0xD9,
		0x1E,
		0x28,
		0x03, -- FSTP [0x328]
		0xD9,
		0x2E,
		0x06,
		0x03, -- FLDCW round-nearest
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 2.7
		0xD9,
		0xFC, -- FRNDINT
		0xD9,
		0x1E,
		0x2C,
		0x03, -- FSTP [0x32C]
		0xD9,
		0x06,
		0x08,
		0x03, -- FLD 2.0
		0xD9,
		0xE8, -- FLD1
		0xD9,
		0xFD, -- FSCALE -> 1 * 2^2
		0xD9,
		0x1E,
		0x30,
		0x03, -- FSTP [0x330]
		0xD9,
		0x1E,
		0x34,
		0x03, -- FSTP [0x334] (drain)
	})
	m:run(100)
	closeTo(expect, readF32(m, 0x320), 2.0, "FST/FSTP stack")
	closeTo(expect, readF32(m, 0x324), 1.0, "FLD after FFREE")
	closeTo(expect, readF32(m, 0x328), 2.0, "FRNDINT round down")
	closeTo(expect, readF32(m, 0x32C), 3.0, "FRNDINT round nearest")
	closeTo(expect, readF32(m, 0x330), 4.0, "FSCALE")
	expect(fpu:tagWord() == 0xFFFF, "register/rounding stack not empty")
end)

T("fpu_fcomi_flags", function(expect)
	const m, fpu = newMachine()
	putF32(m, 0x300, 1.5)
	putF32(m, 0x304, 2.5)
	putCode(m, {
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 1.5
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 2.5
		0xDB,
		0xF1, -- FCOMI ST1: 2.5 > 1.5
		0xDF,
		0xF1, -- FCOMIP ST1: compare again then pop
	})
	m:run(100)
	expect(band(m.cpu.flags, 0x0045) == 0, string.format("FCOMI greater flags=%04X", m.cpu.flags))
	expect(fpu.top == 7, "FCOMIP did not pop once: TOP=" .. fpu.top)
end)

T("fpu_cr0_em_ts_nm", function(expect)
	const m, fpu = newMachine()
	putF32(m, 0x300, 1.5)
	putCode(m, {
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 1.5
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 1.5
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 1.5
	})
	m.mem:write16(0x1C, 0) -- clear the default IVT stub so #NM dispatches inline
	m.mem:write16(0x1E, 0)
	m.cpu.defaultInts[7] = function() end

	m.cpu.cr0 = 0x00000004 -- EM
	m:run(1)
	expect((m.cpu.intCounts[7] or 0) == 1, "#NM not raised for EM")
	expect(fpu.top == 0 and fpu:tagWord() == 0xFFFF, "EM executed the FPU instruction")

	m.cpu.cr0 = 0x00000008 -- TS
	m:run(1)
	expect((m.cpu.intCounts[7] or 0) == 2, "#NM not raised for TS")
	expect(fpu.top == 0, "TS executed the FPU instruction")

	m.cpu.cr0 = 0
	m:run(1)
	expect((m.cpu.intCounts[7] or 0) == 2, "unexpected #NM with EM/TS clear")
	closeTo(expect, fpu:st(0), 1.5, "FLD after clearing EM/TS")
end)

T("fpu_stack_faults", function(expect)
	const m, fpu = newMachine()
	local code = {}
	for _ = 1, 9 do
		code[#code + 1] = 0xD9
		code[#code + 1] = 0xE8 -- FLD1; the ninth push overflows
	end
	for _ = 1, 8 do
		code[#code + 1] = 0xD9
		code[#code + 1] = 0x1E
		code[#code + 1] = 0x00
		code[#code + 1] = 0x03 -- FSTP [0x300]
	end
	code[#code + 1] = 0xD8
	code[#code + 1] = 0xC1 -- FADD with an empty stack
	putCode(m, code)
	m:run(100)
	expect(fpu.stackFaultCount >= 2, "stack fault count=" .. fpu.stackFaultCount)
	expect(band(fpu.status, 0x41) == 0x41, string.format("stack status=%04X", fpu.status))
	-- the masked response leaves the indefinite NaN in ST0
	expect(fpu:tagWord() == 0xBFFF, string.format("stack tag=%04X", fpu:tagWord()))
end)

T("fpu_unsupported_sets_invalid", function(expect)
	const m, fpu = newMachine()
	putCode(m, { 0xD9, 0x0E, 0x00, 0x03 }) -- D9 /1 is reserved
	m:run(10)
	expect(fpu.invalidCount == 1, "invalid count=" .. fpu.invalidCount)
	expect(band(fpu.status, 0x0001) == 0x0001, string.format("invalid status=%04X", fpu.status))
	expect(band(fpu.status, 0x0080) == 0, "masked invalid set ES")
	expect(not fpu.pendingMf, "masked invalid became pending #MF")
	expect(fpu:tagWord() == 0xFFFF, "unsupported op corrupted the stack")
end)

T("fpu_env16_layout", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x00, 0x07 }) -- control 0x0700
	putData(m, 0x308, { 0x7F, 0x03 }) -- default control
	putF32(m, 0x304, 1.5)
	putCode(m, {
		0xD9,
		0x2E,
		0x00,
		0x03, -- FLDCW [0x300]
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD dword [0x304]
		0xD9,
		0x36,
		0x10,
		0x03, -- FNSTENV m14 [0x310]
		0xD9,
		0x2E,
		0x08,
		0x03, -- FLDCW default
		0xD9,
		0x26,
		0x10,
		0x03, -- FLDENV m14 [0x310]
		0xD9,
		0x3E,
		0x20,
		0x03, -- FNSTCW [0x320]
	})
	m:run(100)
	expect(m.mem:read16(0x6000 + 0x310) == 0x0740, "16-bit control")
	const status = m.mem:read16(0x6000 + 0x312)
	expect(band(status, 0x3800) == 0x3800, string.format("16-bit TOP=%04X", status))
	expect(
		m.mem:read16(0x6000 + 0x314) == 0x3FFF,
		string.format("16-bit tag=%04X", m.mem:read16(0x6000 + 0x314))
	)
	expect(m.mem:read16(0x6000 + 0x316) == 0x6104, "16-bit FIP=" .. m.mem:read16(0x6000 + 0x316))
	expect(m.mem:read16(0x6000 + 0x318) == 0x0106, "16-bit FOP=" .. m.mem:read16(0x6000 + 0x318))
	expect(m.mem:read16(0x6000 + 0x31A) == 0x6304, "16-bit FDP=" .. m.mem:read16(0x6000 + 0x31A))
	expect(m.mem:read16(0x6000 + 0x31C) == 0, "16-bit FDP 19:16=" .. m.mem:read16(0x6000 + 0x31C))
	expect(fpu.control == 0x0740, string.format("restored control=%04X", fpu.control))
	expect(fpu.top == 7, "restored TOP=" .. fpu.top)
	expect(m.mem:read16(0x6000 + 0x320) == 0x0740, "FNSTCW after FLDENV")
	closeTo(expect, fpu:st(0), 1.5, "FLDENV left registers intact")
end)

T("fpu_env32_layout", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x00, 0x07 })
	putData(m, 0x308, { 0x7F, 0x03 })
	putF32(m, 0x304, 1.5)
	putCode(m, {
		0xD9,
		0x2E,
		0x00,
		0x03, -- FLDCW [0x300]
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD dword [0x304]
		0x9B,
		0x66,
		0xD9,
		0x36,
		0x10,
		0x03, -- FSTENV m28 [0x310]
		0xD9,
		0x2E,
		0x08,
		0x03, -- FLDCW default
		0x66,
		0xD9,
		0x26,
		0x10,
		0x03, -- FLDENV m28 [0x310]
		0xD9,
		0x3E,
		0x40,
		0x03, -- FNSTCW [0x340]
	})
	m:run(100)
	expect(m.mem:read16(0x6000 + 0x310) == 0x0740, "32-bit control")
	const status = m.mem:read16(0x6000 + 0x314)
	expect(band(status, 0x3800) == 0x3800, string.format("32-bit TOP=%04X", status))
	expect(
		m.mem:read16(0x6000 + 0x318) == 0x3FFF,
		string.format("32-bit tag=%04X", m.mem:read16(0x6000 + 0x318))
	)
	expect(
		band(m.mem:read32(0x6000 + 0x31C), 0xFFFF) == 0x6104,
		"32-bit FIP=" .. m.mem:read32(0x6000 + 0x31C)
	)
	expect(m.mem:read32(0x6000 + 0x320) == 0x0106, "32-bit FOP and FIP 31:16")
	expect(
		band(m.mem:read32(0x6000 + 0x324), 0xFFFF) == 0x6304,
		"32-bit FDP=" .. m.mem:read32(0x6000 + 0x324)
	)
	expect(m.mem:read32(0x6000 + 0x328) == 0, "32-bit FDP 31:16")
	expect(fpu.control == 0x0740, string.format("restored control=%04X", fpu.control))
	expect(fpu.top == 7, "restored TOP=" .. fpu.top)
	expect(m.mem:read16(0x6000 + 0x340) == 0x0740, "FNSTCW after FLDENV")
end)

T("fpu_fsave_frstor_roundtrip", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x00, 0x07 })
	putF32(m, 0x304, 1.5)
	putF32(m, 0x308, 2.5)
	putCode(m, {
		0xD9,
		0x2E,
		0x00,
		0x03, -- FLDCW [0x300]
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 1.5
		0xD9,
		0x06,
		0x08,
		0x03, -- FLD 2.5
		0xD8,
		0xC1, -- FADD -> 4.0
		0x66,
		0xDD,
		0x36,
		0x00,
		0x04, -- FNSAVE m108 [0x400]
		0x66,
		0xDD,
		0x26,
		0x00,
		0x04, -- FRSTOR m108 [0x400]
		0xDD,
		0x1E,
		0x20,
		0x03, -- FSTP qword [0x320]
		0xDD,
		0x1E,
		0x28,
		0x03, -- FSTP qword [0x328]
		0xD9,
		0x3E,
		0x30,
		0x03, -- FNSTCW [0x330]
	})
	m:run(100)
	expect(m.mem:read16(0x6000 + 0x400) == 0x0740, "saved control")
	expect(band(m.mem:read16(0x6000 + 0x404), 0x3800) == 0x3000, "saved TOP")
	expect(
		m.mem:read16(0x6000 + 0x408) == 0x0FFF,
		string.format("saved tag=%04X", m.mem:read16(0x6000 + 0x408))
	)
	expect(m.mem:read32(0x6000 + 0x41C) == 0, "R0 low significand")
	expect(m.mem:read32(0x6000 + 0x420) == 0x80000000, "R0 high significand")
	expect(m.mem:read16(0x6000 + 0x424) == 0x4001, "R0 exponent")
	expect(m.mem:read32(0x6000 + 0x426) == 0, "R1 low significand")
	expect(m.mem:read32(0x6000 + 0x42A) == 0xC0000000, "R1 high significand")
	expect(m.mem:read16(0x6000 + 0x42E) == 0x3FFF, "R1 exponent")
	closeTo(expect, readF64(m, 0x320), 4.0, "FRSTOR ST0")
	closeTo(expect, readF64(m, 0x328), 1.5, "FRSTOR ST1")
	expect(m.mem:read16(0x6000 + 0x330) == 0x0740, "FRSTOR control")
	expect(fpu:tagWord() == 0xFFFF, string.format("post-restore tag=%04X", fpu:tagWord()))
end)

T("fpu_fstenv_masks_exceptions", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x00, 0x07 }) -- control 0x0700, all exceptions unmasked
	putCode(m, {
		0xD9,
		0x2E,
		0x00,
		0x03, -- FLDCW [0x300]
		0xD9,
		0x36,
		0x10,
		0x03, -- FNSTENV [0x310]
	})
	m:run(100)
	expect(m.mem:read16(0x6000 + 0x310) == 0x0740, "saved control was masked")
	expect(fpu.control == 0x077F, string.format("live control=%04X", fpu.control))
end)

T("fpu_fsave16_roundtrip", function(expect)
	const m, fpu = newMachine()
	putF32(m, 0x300, 3.5)
	putCode(m, {
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD dword [0x300]
		0xDD,
		0x36,
		0x00,
		0x04, -- FNSAVE m94 [0x400]
		0xDD,
		0x26,
		0x00,
		0x04, -- FRSTOR m94 [0x400]
		0xDD,
		0x1E,
		0x20,
		0x03, -- FSTP qword [0x320]
	})
	m:run(100)
	expect(m.mem:read16(0x6000 + 0x400) == 0x037F, "16-bit saved control")
	expect(band(m.mem:read16(0x6000 + 0x402), 0x3800) == 0x3800, "16-bit saved TOP")
	expect(
		m.mem:read16(0x6000 + 0x404) == 0x3FFF,
		string.format("16-bit saved tag=%04X", m.mem:read16(0x6000 + 0x404))
	)
	expect(m.mem:read32(0x6000 + 0x40E) == 0, "16-bit R0 low significand")
	expect(m.mem:read32(0x6000 + 0x412) == 0xE0000000, "16-bit R0 high significand")
	expect(m.mem:read16(0x6000 + 0x416) == 0x4000, "16-bit R0 exponent")
	closeTo(expect, readF64(m, 0x320), 3.5, "16-bit FNSAVE/FRSTOR")
	expect(fpu:tagWord() == 0xFFFF, "16-bit state stack not empty")
end)

T("fpu_m80_roundtrip", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xC0, 0xFF, 0x3F }) -- 1.5
	putF64(m, 0x328, 2.5)
	putCode(m, {
		0xDB,
		0x2E,
		0x00,
		0x03, -- FLD m80 [0x300]
		0xDB,
		0x3E,
		0x10,
		0x03, -- FSTP m80 [0x310]
		0xDB,
		0x2E,
		0x10,
		0x03, -- FLD m80 [0x310]
		0xDD,
		0x1E,
		0x20,
		0x03, -- FSTP qword [0x320]
		0xDD,
		0x06,
		0x28,
		0x03, -- FLD qword [0x328]
		0xDB,
		0x3E,
		0x30,
		0x03, -- FSTP m80 [0x330]
		0xDB,
		0x2E,
		0x30,
		0x03, -- FLD m80 [0x330]
		0xDD,
		0x1E,
		0x40,
		0x03, -- FSTP qword [0x340]
	})
	m:run(100)
	for index = 0, 9 do
		expect(
			m.mem:read8(0x6000 + 0x310 + index) == m.mem:read8(0x6000 + 0x300 + index),
			"m80 byte " .. index
		)
	end
	closeTo(expect, readF64(m, 0x320), 1.5, "m80 -> f64")
	closeTo(expect, readF64(m, 0x340), 2.5, "f64 -> m80 -> f64")
	expect(m.mem:read16(0x6000 + 0x338) == 0x4000, "2.5 exponent")
	expect(m.mem:read32(0x6000 + 0x334) == 0xA0000000, "2.5 high significand")
	expect(fpu:tagWord() == 0xFFFF, "m80 stack not empty")
end)

T("fpu_bcd_roundtrip", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x89, 0x67, 0x45, 0x23, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 }) -- 123456789
	putCode(m, {
		0xDF,
		0x26,
		0x00,
		0x03, -- FBLD [0x300]
		0xDF,
		0x36,
		0x10,
		0x03, -- FBSTP [0x310]
		0xDF,
		0x26,
		0x10,
		0x03, -- FBLD [0x310]
		0xDF,
		0x36,
		0x20,
		0x03, -- FBSTP [0x320]
	})
	m:run(100)
	for index = 0, 9 do
		expect(
			m.mem:read8(0x6000 + 0x310 + index) == m.mem:read8(0x6000 + 0x300 + index),
			"BCD byte " .. index
		)
		expect(
			m.mem:read8(0x6000 + 0x320 + index) == m.mem:read8(0x6000 + 0x300 + index),
			"BCD second byte " .. index
		)
	end
	expect(fpu:tagWord() == 0xFFFF, "BCD stack not empty")
end)

-- Windows 98 can enter MS-DOS mode with CR0.TS set. The BIOS answers #NM with a
-- bare IRET, which would run the same x87 instruction forever.
T("fpu_ts_left_set_in_real_mode", function(expect)
	const HANDLER = 0x500
	local function start(cr0: number, handler: number)
		const m, fpu = newMachine()
		putCode(m, { 0xD9, 0xE8, 0x9B, 0xD9, 0xE8, 0xF4 }) -- FLD1; WAIT; FLD1; HLT
		m.mem:write16(0x1C, HANDLER)
		m.mem:write16(0x1E, 0)
		m.mem:write8(HANDLER, handler)
		m.mem:write8(HANDLER + 1, 0xF4)
		m.cpu.cr0 = cr0
		const sp = m.cpu.r[5]
		m:run(100)
		return m.cpu, fpu, sp
	end
	const TS, MP, EM = 0x08, 0x02, 0x04
	const cpu, fpu, sp = start(bor(TS, MP), 0xCF)
	expect(cpu.halted and fpu.top == 6, "the program hangs, top=" .. fpu.top)
	expect(cpu.intCounts[7] == 1 and band(cpu.cr0, TS) == 0, "TS is still set")
	expect(cpu.r[5] == sp and cpu.cr[0] == cpu.cr0, "stack or CR0 copy")
	-- A handler that does something is called as ever, and so is any with EM set.
	const own, ownFpu, ownSp = start(TS, 0x90)
	expect(own.halted and ownFpu.top == 0 and band(own.cr0, TS) ~= 0, "own handler not called")
	expect(own.r[5] == ownSp - 6, "own handler's frame")
	const none, noneFpu = start(bor(TS, EM), 0xCF)
	expect(noneFpu.top == 0 and none.intCounts[7] > 1, "EM ran an x87 instruction")
	expect(band(none.cr0, TS) ~= 0, "EM cleared TS")
end)

T("fpu_ts_lazy_switch", function(expect)
	const m, fpu = newMachine()
	putCode(m, {
		0xD9,
		0xE8, -- FLD1 (TS -> #NM)
		0x0F,
		0x06, -- CLTS
		0xD9,
		0xE8, -- FLD1
		0xDB,
		0xE3, -- FNINIT (TS -> #NM)
		0xDB,
		0xE2, -- FNCLEX (TS -> #NM)
		0x0F,
		0x06, -- CLTS
		0xD9,
		0xE8, -- FLD1
	})
	m.mem:write16(0x1C, 0)
	m.mem:write16(0x1E, 0)
	m.cpu.defaultInts[7] = function() end

	m.cpu.cr0 = 0x00000008
	m:run(1)
	expect((m.cpu.intCounts[7] or 0) == 1, "TS FLD did not raise #NM")
	expect(fpu.top == 0, "TS FLD modified the FPU")

	m:run(1) -- CLTS
	expect(band(m.cpu.cr0, 0x00000008) == 0, "CLTS did not clear TS")
	m:run(1) -- FLD1
	expect(fpu.top == 7, "FLD after CLTS did not execute")

	m.cpu.cr0 = bor(m.cpu.cr0, 0x00000008)
	m:run(1) -- FNINIT
	expect((m.cpu.intCounts[7] or 0) == 2, "FNINIT did not raise #NM under TS")
	expect(band(m.cpu.cr0, 0x00000008) ~= 0, "FNINIT cleared TS")
	expect(fpu.top == 7 and fpu:tagWord() == 0x3FFF, "FNINIT executed under TS")

	m:run(1) -- FNCLEX
	expect((m.cpu.intCounts[7] or 0) == 3, "FNCLEX did not raise #NM under TS")
	expect(band(m.cpu.cr0, 0x00000008) ~= 0, "FNCLEX cleared TS")
	expect(fpu.top == 7, "FNCLEX executed under TS")

	m:run(1) -- CLTS
	m:run(1) -- FLD1
	expect(band(m.cpu.cr0, 0x00000008) == 0, "second CLTS did not clear TS")
	expect(fpu.top == 6, "FLD after second CLTS did not execute")
	expect(fpu:tagWord() == 0x0FFF, string.format("TS lazy tag=%04X", fpu:tagWord()))
end)

T("fpu_masked_divide_by_zero", function(expect)
	const m, fpu = newMachine()
	putCode(m, {
		0xD9,
		0xEE, -- FLDZ
		0xD9,
		0xE8, -- FLD1
		0xD8,
		0xF1, -- FDIV -> 1/0
	})
	m:run(3)
	expect(band(fpu.status, 0x0004) ~= 0, "masked ZE not set")
	expect(band(fpu.status, 0x0080) == 0, "masked exception set ES")
	expect(not fpu.pendingMf, "masked exception became pending #MF")
	expect((m.cpu.intCounts[16] or 0) == 0, "masked exception raised #MF")
end)

T("fpu_unmasked_divzero_mf_next_op", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x7B, 0x03 }) -- control 0x037B: ZE unmasked
	putCode(m, {
		0xD9,
		0x2E,
		0x00,
		0x03, -- FLDCW
		0xD9,
		0xEE, -- FLDZ
		0xD9,
		0xE8, -- FLD1
		0xD8,
		0xF1, -- FDIV -> pending #MF
		0xD9,
		0xE8, -- next x87 observes #MF
		0xDB,
		0xE2, -- FNCLEX
		0xD9,
		0xE8, -- FLD1 after clear
	})
	m.mem:write16(0x40, 0)
	m.mem:write16(0x42, 0)
	m.cpu.defaultInts[16] = function() end
	m:run(4)
	expect(fpu.pendingMf, "unmasked ZE did not become pending")
	expect(band(fpu.status, 0x0004) ~= 0 and band(fpu.status, 0x0080) ~= 0, "unmasked ZE status")
	expect((m.cpu.intCounts[16] or 0) == 0, "#MF raised by the producing instruction")
	expect(fpu.top == 6, "producer changed stack unexpectedly")
	m:run(1)
	expect((m.cpu.intCounts[16] or 0) == 1, "next x87 did not observe #MF")
	expect(fpu.top == 6, "observing instruction executed before #MF")
	m:run(1) -- FNCLEX
	expect(not fpu.pendingMf, "FNCLEX did not clear pending #MF")
	expect(band(fpu.status, 0x00FF) == 0, string.format("FNCLEX status=%04X", fpu.status))
	m:run(1) -- FLD1
	expect(fpu.top == 5, "x87 did not resume after FNCLEX")
end)

T("fpu_unmasked_invalid_wait", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x7E, 0x03 }) -- control 0x037E: IE unmasked
	putCode(m, {
		0xD9,
		0x2E,
		0x00,
		0x03, -- FLDCW
		0xD9,
		0xEE, -- FLDZ
		0xD9,
		0xEE, -- FLDZ
		0xD8,
		0xF1, -- FDIV -> 0/0, pending #MF
		0x9B, -- WAIT observes #MF
		0xDB,
		0xE2, -- FNCLEX
		0xD9,
		0xE8, -- FLD1
	})
	m.mem:write16(0x40, 0)
	m.mem:write16(0x42, 0)
	m.cpu.defaultInts[16] = function() end
	m:run(4)
	expect(fpu.pendingMf, "0/0 did not become pending")
	expect(band(fpu.status, 0x0001) ~= 0, "unmasked IE not set")
	expect(band(fpu.status, 0x0004) == 0, "0/0 incorrectly set ZE")
	expect((m.cpu.intCounts[16] or 0) == 0, "#MF raised before WAIT")
	m:run(1) -- WAIT
	expect((m.cpu.intCounts[16] or 0) == 1, "WAIT did not observe #MF")
	expect(fpu.pendingMf, "WAIT cleared pending by itself")
	m:run(1) -- FNCLEX
	expect(not fpu.pendingMf and band(fpu.status, 0x00FF) == 0, "FNCLEX did not clear")
	m:run(1) -- FLD1
	expect(fpu.top == 5, "x87 did not resume after WAIT/FNCLEX")
end)

T("fpu_fnstsw_fnstenv_do_not_trigger_mf", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x7E, 0x03 }) -- IE unmasked
	putCode(m, {
		0xD9,
		0x2E,
		0x00,
		0x03, -- FLDCW
		0xD9,
		0xEE, -- FLDZ
		0xD9,
		0xEE, -- FLDZ
		0xD8,
		0xF1, -- FDIV 0/0 -> pending
		0xDF,
		0xE0, -- FNSTSW AX (must not trigger)
		0xD9,
		0x36,
		0x10,
		0x03, -- FNSTENV [0x310] (must not trigger)
		0xD9,
		0xE8, -- FLD1
	})
	m.mem:write16(0x40, 0)
	m.mem:write16(0x42, 0)
	m.cpu.defaultInts[16] = function() end
	m:run(4)
	expect(fpu.pendingMf, "pending not established")
	m:run(1)
	expect((m.cpu.intCounts[16] or 0) == 0, "FNSTSW triggered #MF")
	expect(band(m.cpu.r[1], 0x0081) == 0x0081, string.format("FNSTSW AX=%04X", m.cpu.r[1]))
	m:run(1)
	expect((m.cpu.intCounts[16] or 0) == 0, "FNSTENV triggered #MF")
	expect(band(m.mem:read16(0x6000 + 0x312), 0x8081) == 0x8081, "FNSTENV status image")
	expect(fpu.control == 0x037F, string.format("FNSTENV control=%04X", fpu.control))
	expect(not fpu.pendingMf, "FNSTENV masking left #MF pending")
	m:run(1)
	expect(fpu.top == 5, "x87 did not resume after FNSTENV")
end)

T("fpu_exception_priority_ze_over_oe", function(expect)
	const m, fpu = newMachine()
	putData(m, 0x300, { 0x73, 0x03 }) -- control 0x0373: ZE and OE unmasked
	putCode(m, {
		0xD9,
		0x2E,
		0x00,
		0x03, -- FLDCW
		0xD9,
		0xEE, -- FLDZ
		0xD9,
		0xE8, -- FLD1
		0xD8,
		0xF1, -- FDIV 1/0
	})
	m:run(4)
	expect(band(fpu.status, 0x0004) ~= 0, "ZE not set")
	expect(band(fpu.status, 0x0008) == 0, "divide-by-zero also set OE")
	expect(fpu.pendingMf, "unmasked ZE not pending")
end)

T("fpu_cpuid_fpu_bit", function(expect)
	const m = newMachine()
	putCode(m, { 0xB8, 0x01, 0x00, 0x0F, 0xA2 }) -- MOV AX,1; CPUID
	m:run(20)
	const edx = m.cpu:rr32(2)
	expect(band(edx, 0x00000001) ~= 0, string.format("FPU bit missing EDX=%08X", edx))
	expect(band(edx, 0x00000010) ~= 0, string.format("TSC bit missing EDX=%08X", edx))
	expect(band(edx, 0x00000008) == 0, string.format("PSE advertised EDX=%08X", edx))

	const noFpu = newMachine(false)
	putCode(noFpu, { 0xB8, 0x01, 0x00, 0x0F, 0xA2 })
	noFpu:run(20)
	const noEdx = noFpu.cpu:rr32(2)
	expect(band(noEdx, 0x00000001) == 0, string.format("FPU bit set without FPU EDX=%08X", noEdx))
end)

T("fpu_absent_esc_harmless", function(expect)
	const m = newMachine(false)
	putF32(m, 0x300, 1.5)
	putCode(m, {
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD ignored without an FPU
		0xB8,
		0x34,
		0x12, -- MOV AX,0x1234
	})
	m:run(20)
	expect(m.cpu.r[1] == 0x1234, string.format("AX=%04X", m.cpu.r[1]))
end)

T("fpu_transcendental_and_constants", function(expect)
	const m, fpu = newMachine()
	putF32(m, 0x300, 8.0)
	putF32(m, 0x304, 1.0)
	putCode(m, {
		0xD9,
		0xE8, -- FLD1
		0xD9,
		0xFA, -- FSQRT
		0xD9,
		0xE0, -- FCHS
		0xD9,
		0xE1, -- FABS
		0xD9,
		0x1E,
		0x20,
		0x03, -- FSTP [0x320]
		0xD9,
		0x06,
		0x04,
		0x03, -- FLD 1.0
		0xD9,
		0x06,
		0x00,
		0x03, -- FLD 8.0
		0xD9,
		0xF1, -- FYL2X -> log2(8)
		0xD9,
		0x1E,
		0x24,
		0x03, -- FSTP [0x324]
		0xD9,
		0xEB, -- FLDPI
		0xD9,
		0xFE, -- FSIN
		0xD9,
		0x1E,
		0x28,
		0x03, -- FSTP [0x328]
		0xD9,
		0xEB, -- FLDPI
		0xD9,
		0xFF, -- FCOS
		0xD9,
		0x1E,
		0x2C,
		0x03, -- FSTP [0x32C]
		0xD9,
		0xEE, -- FLDZ
		0xD9,
		0xF0, -- F2XM1
		0xD9,
		0x1E,
		0x30,
		0x03, -- FSTP [0x330]
		0xD9,
		0xEB, -- FLDPI
		0xD9,
		0xFB, -- FSINCOS
		0xD9,
		0x1E,
		0x34,
		0x03, -- FSTP [0x334] (cosine)
		0xD9,
		0x1E,
		0x38,
		0x03, -- FSTP [0x338] (sine)
	})
	m:run(100)
	closeTo(expect, readF32(m, 0x320), 1.0, "FSQRT/FCHS/FABS")
	closeTo(expect, readF32(m, 0x324), 3.0, "FYL2X")
	expect(math.abs(readF32(m, 0x328)) < 1e-7, string.format("FSIN(pi)=%g", readF32(m, 0x328)))
	closeTo(expect, readF32(m, 0x32C), -1.0, "FCOS(pi)")
	closeTo(expect, readF32(m, 0x330), 0.0, "F2XM1(0)")
	closeTo(expect, readF32(m, 0x334), -1.0, "FSINCOS cos")
	expect(math.abs(readF32(m, 0x338)) < 1e-7, string.format("FSINCOS sin=%g", readF32(m, 0x338)))
	expect(fpu.top == 0 and fpu:tagWord() == 0xFFFF, "transcendental stack not empty")
end)

---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
-- 80-bit x87 vectors from the exact integer reference model
---------------------------------------------------------------------

-- op ids: 0 fadd, 1 fsub, 2 fmul, 3 fdiv, 5 fsqrt, 6 frndint, 7 fchs,
-- 8 fabs, 9 fscale, 10 fprem, 11 fprem1, 12 fxtract, 13 fst64, 14 fst32,
-- 15 fist64, 16 fist32, 17 fbstp, 18 fbld, 19 fild64, 20 fild32, 21 rt80,
-- 22 fcom, 23 fucom, 24 fcomi, 25 f2xm1, 26 fyl2x, 27 fyl2xp1, 28 fsin,
-- 29 fcos, 30 fptan, 31 fsincos, 32 fpatan, 33+ constants
const VECTOR_OPS = {
	[0] = { 0xDE, 0xC1 },
	[1] = { 0xDE, 0xE9 },
	[2] = { 0xDE, 0xC9 },
	[3] = { 0xDE, 0xF9 },
	[5] = { 0xD9, 0xFA },
	[6] = { 0xD9, 0xFC },
	[7] = { 0xD9, 0xE0 },
	[8] = { 0xD9, 0xE1 },
	[9] = { 0xD9, 0xFD },
	[10] = { 0xD9, 0xF8 },
	[11] = { 0xD9, 0xF5 },
	[12] = { 0xD9, 0xF4 },
	[13] = { 0xDD, 0x1E },
	[14] = { 0xD9, 0x1E },
	[15] = { 0xDF, 0x3E },
	[16] = { 0xDB, 0x1E },
	[17] = { 0xDF, 0x36 },
	[18] = { 0xDF, 0x26 },
	[19] = { 0xDF, 0x2E },
	[20] = { 0xDB, 0x06 },
	[21] = {},
	[22] = { 0xD8, 0xD1 },
	[23] = { 0xDD, 0xE1 },
	[24] = { 0xDB, 0xF1 },
	[25] = { 0xD9, 0xF0 },
	[26] = { 0xD9, 0xF1 },
	[27] = { 0xD9, 0xF9 },
	[28] = { 0xD9, 0xFE },
	[29] = { 0xD9, 0xFF },
	[30] = { 0xD9, 0xF2 },
	[31] = { 0xD9, 0xFB },
	[32] = { 0xD9, 0xF3 },
	[33] = { 0xD9, 0xEB },
	[34] = { 0xD9, 0xE9 },
	[35] = { 0xD9, 0xEA },
	[36] = { 0xD9, 0xEC },
	[37] = { 0xD9, 0xED },
	[38] = { 0xD9, 0xE8 },
	[39] = { 0xD9, 0xEE },
}
const BYTE_RESULT = { [13] = 8, [14] = 4, [15] = 8, [16] = 4, [17] = 10 }
const M80_RESULT = {
	[0] = true,
	[1] = true,
	[2] = true,
	[3] = true,
	[5] = true,
	[6] = true,
	[7] = true,
	[8] = true,
	[9] = true,
	[10] = true,
	[11] = true,
	[18] = true,
	[19] = true,
	[20] = true,
	[21] = true,
	[25] = true,
	[26] = true,
	[27] = true,
	[28] = true,
	[29] = true,
	[32] = true,
	[33] = true,
	[34] = true,
	[35] = true,
	[36] = true,
	[37] = true,
	[38] = true,
	[39] = true,
}
const TWO_STORE = { [12] = true, [30] = true, [31] = true }

local function putM80(m, slot, se, hi, lo)
	local buf = buffer.create(10)
	buffer.writeu32(buf, 0, lo)
	buffer.writeu32(buf, 4, hi)
	buffer.writeu16(buf, 8, se)
	m.mem:copyFrom(0x6000 + slot, buf)
end

T("fpu_80bit_vectors", function(expect)
	const m, fpu = newMachine()
	const VECTORS = {
		{
			"add_one_eps",
			0,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x1,
			0x4000,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"add_one_tie65",
			0,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x3fbe,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"add_one_tie65s",
			0,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x3fbe,
			0x80000000,
			0x1,
			0x3fff,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"sub_one_tie65",
			1,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0xbfbe,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"add_max_min",
			0,
			0x37f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x1,
			0x80000000,
			0x0,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x20,
		},
		{
			"add_max_max",
			0,
			0x37f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x7fff,
			0x80000000,
			0x0,
			0x228,
		},
		{
			"add_maxmax_pc24",
			0,
			0x7f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x7fff,
			0x80000000,
			0x0,
			0x228,
		},
		{
			"add_max_min_pc24",
			0,
			0x7f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x1,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x228,
		},
		{
			"add_max_min_pc53",
			0,
			0x27f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x1,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x228,
		},
		{
			"add_ovf_rcz",
			0,
			0xf7f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x7ffe,
			0xe0000000,
			0x0,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x28,
		},
		{
			"add_ovf_rcd",
			0,
			0x77f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x7ffe,
			0xe0000000,
			0x0,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x28,
		},
		{
			"add_ovf_rcu",
			0,
			0xb7f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x7ffe,
			0xe0000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x228,
		},
		{
			"add_negovf_rcz",
			0,
			0xf7f,
			0xfffe,
			0xffffffff,
			0xffffffff,
			0xfffe,
			0xe0000000,
			0x0,
			0xfffe,
			0xffffffff,
			0xffffffff,
			0x28,
		},
		{
			"add_inf_ninf",
			0,
			0x37f,
			0x7fff,
			0x80000000,
			0x0,
			0xffff,
			0x80000000,
			0x0,
			0xffff,
			0xc0000000,
			0x0,
			0x1,
		},
		{
			"add_inf_one",
			0,
			0x37f,
			0x7fff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"add_one_ninf",
			0,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0xffff,
			0x80000000,
			0x0,
			0xffff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"add_inf_inf",
			0,
			0x37f,
			0x7fff,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"add_qnan_one",
			0,
			0x37f,
			0x7fff,
			0xc0000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0xc0000000,
			0x0,
			0x0,
		},
		{
			"add_snan_one",
			0,
			0x37f,
			0x7fff,
			0x80000000,
			0x1,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0xc0000000,
			0x1,
			0x1,
		},
		{
			"add_one_snan",
			0,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x1,
			0x7fff,
			0xc0000000,
			0x1,
			0x1,
		},
		{
			"add_nanp_qnan",
			0,
			0x37f,
			0x7fff,
			0xf0000000,
			0xdeadbeef,
			0x7fff,
			0xc0000000,
			0x0,
			0x7fff,
			0xf0000000,
			0xdeadbeef,
			0x0,
		},
		{ "add_zp_zn", 0, 0x37f, 0x0, 0x0, 0x0, 0x8000, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0 },
		{ "add_zp_zn_rcd", 0, 0x77f, 0x0, 0x0, 0x0, 0x8000, 0x0, 0x0, 0x8000, 0x0, 0x0, 0x0 },
		{ "add_zn_zn", 0, 0x37f, 0x8000, 0x0, 0x0, 0x8000, 0x0, 0x0, 0x8000, 0x0, 0x0, 0x0 },
		{
			"add_den_zp",
			0,
			0x37f,
			0x0,
			0xffffffff,
			0xffffffff,
			0x8000,
			0x0,
			0x0,
			0x1,
			0xffffffff,
			0xffffffff,
			0x2,
		},
		{
			"add_pden_zp",
			0,
			0x37f,
			0x0,
			0x80000000,
			0x0,
			0x8000,
			0x0,
			0x0,
			0x1,
			0x80000000,
			0x0,
			0x2,
		},
		{
			"sub_self",
			1,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
		},
		{
			"sub_self_rcd",
			1,
			0x77f,
			0x3fff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x8000,
			0x0,
			0x0,
			0x0,
		},
		{
			"sub_negself",
			1,
			0x37f,
			0xbfff,
			0x80000000,
			0x0,
			0xbfff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
		},
		{
			"sub_cancel",
			1,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x1,
			0xbfc0,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"sub_cross",
			1,
			0x37f,
			0x2,
			0x80000000,
			0x0,
			0xbfff,
			0xa0000000,
			0x0,
			0x3fff,
			0xa0000000,
			0x0,
			0x20,
		},
		{
			"add_den_den",
			0,
			0x37f,
			0x0,
			0xffffffff,
			0xffffffff,
			0x0,
			0x0,
			0x1,
			0x2,
			0x80000000,
			0x0,
			0x2,
		},
		{
			"add_den_tiny",
			0,
			0x37f,
			0x0,
			0x0,
			0x1,
			0x0,
			0x7fffffff,
			0xffffffff,
			0x1,
			0x80000000,
			0x0,
			0x2,
		},
		{
			"add_p2e70",
			0,
			0x37f,
			0x4045,
			0x80000000,
			0x0,
			0x4045,
			0x80000000,
			0x0,
			0x4046,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"add_neg_swap",
			0,
			0x37f,
			0xc000,
			0xc0000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0xc000,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"mul_one_third",
			2,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x3ffd,
			0xaaaaaaaa,
			0xaaaaaaab,
			0x3ffd,
			0xaaaaaaaa,
			0xaaaaaaab,
			0x0,
		},
		{
			"mul_eps_eps",
			2,
			0x37f,
			0x3fff,
			0x80000000,
			0x1,
			0x3fff,
			0x80000000,
			0x1,
			0x3fff,
			0x80000000,
			0x2,
			0x20,
		},
		{
			"mul_max_two",
			2,
			0x37f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x4000,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x228,
		},
		{
			"mul_max_two_rcz",
			2,
			0xf7f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x4000,
			0x80000000,
			0x0,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x28,
		},
		{
			"mul_min_half",
			2,
			0x37f,
			0x1,
			0x80000000,
			0x0,
			0x3ffe,
			0x80000000,
			0x0,
			0x0,
			0x40000000,
			0x0,
			0x0,
		},
		{
			"mul_maxsub_two",
			2,
			0x37f,
			0x0,
			0xffffffff,
			0xffffffff,
			0x4000,
			0x80000000,
			0x0,
			0x2,
			0xffffffff,
			0xffffffff,
			0x2,
		},
		{ "mul_minsub_two", 2, 0x37f, 0x0, 0x0, 0x1, 0x4000, 0x80000000, 0x0, 0x0, 0x0, 0x2, 0x2 },
		{
			"mul_underflow",
			2,
			0x37f,
			0x1,
			0x80000000,
			0x0,
			0x3ffe,
			0xc0000000,
			0x1,
			0x0,
			0x60000000,
			0x0,
			0x30,
		},
		{
			"mul_zero_inf",
			2,
			0x37f,
			0x0,
			0x0,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0xffff,
			0xc0000000,
			0x0,
			0x1,
		},
		{
			"mul_nzero_ninf",
			2,
			0x37f,
			0x8000,
			0x0,
			0x0,
			0xffff,
			0x80000000,
			0x0,
			0xffff,
			0xc0000000,
			0x0,
			0x1,
		},
		{
			"mul_one_ninf",
			2,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0xffff,
			0x80000000,
			0x0,
			0xffff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"mul_qnan_zero",
			2,
			0x37f,
			0x7fff,
			0xc0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x7fff,
			0xc0000000,
			0x0,
			0x0,
		},
		{
			"mul_pc24",
			2,
			0x7f,
			0x3fff,
			0x80000000,
			0x1,
			0x3fff,
			0x80000000,
			0x1,
			0x3fff,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"mul_pc53",
			2,
			0x27f,
			0x3fff,
			0x80000000,
			0x1,
			0x3fff,
			0x80000000,
			0x1,
			0x3fff,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"mul_tie24_pc24",
			2,
			0x7f,
			0x3fff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x2000000,
			0x3fff,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"mul_half_pi",
			2,
			0x37f,
			0x3ffe,
			0x80000000,
			0x0,
			0x4000,
			0xc90fdaa2,
			0x2168c235,
			0x3fff,
			0xc90fdaa2,
			0x2168c235,
			0x0,
		},
		{
			"div_one_three",
			3,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0x3ffd,
			0xaaaaaaaa,
			0xaaaaaaab,
			0x220,
		},
		{
			"div_two_three",
			3,
			0x37f,
			0x4000,
			0x80000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0x3ffe,
			0xaaaaaaaa,
			0xaaaaaaab,
			0x220,
		},
		{
			"div_one_max",
			3,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x0,
			0x20000000,
			0x0,
			0x30,
		},
		{
			"div_min_three",
			3,
			0x37f,
			0x1,
			0x80000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0x0,
			0x2aaaaaaa,
			0xaaaaaaab,
			0x230,
		},
		{
			"div_minsub_three",
			3,
			0x37f,
			0x0,
			0x0,
			0x1,
			0x4000,
			0xc0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x32,
		},
		{
			"div_max_min",
			3,
			0x37f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x1,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x228,
		},
		{
			"div_max_min_rcz",
			3,
			0xf7f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x1,
			0x80000000,
			0x0,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x28,
		},
		{ "div_zero_zero", 3, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0xffff, 0xc0000000, 0x0, 0x1 },
		{
			"div_inf_inf",
			3,
			0x37f,
			0x7fff,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0xffff,
			0xc0000000,
			0x0,
			0x1,
		},
		{
			"div_one_zero",
			3,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x4,
		},
		{ "div_nzero_zp", 3, 0x37f, 0x8000, 0x0, 0x0, 0x0, 0x0, 0x0, 0xffff, 0xc0000000, 0x0, 0x1 },
		{
			"div_ninf_one",
			3,
			0x37f,
			0xffff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0xffff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"div_one_ninf",
			3,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0xffff,
			0x80000000,
			0x0,
			0x8000,
			0x0,
			0x0,
			0x0,
		},
		{
			"div_one_nzero",
			3,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x8000,
			0x0,
			0x0,
			0xffff,
			0x80000000,
			0x0,
			0x4,
		},
		{
			"div_one_one",
			3,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"div_p2e70_three",
			3,
			0x37f,
			0x4045,
			0x80000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0x4043,
			0xaaaaaaaa,
			0xaaaaaaab,
			0x220,
		},
		{
			"div_qnan_one",
			3,
			0x37f,
			0x7fff,
			0xc0000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0xc0000000,
			0x0,
			0x0,
		},
		{
			"div_pc24",
			3,
			0x7f,
			0x3fff,
			0x80000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0x3ffd,
			0xaaaaab00,
			0x0,
			0x220,
		},
		{
			"sqrt_one",
			5,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"sqrt_two",
			5,
			0x37f,
			0x4000,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x3fff,
			0xb504f333,
			0xf9de6484,
			0x20,
		},
		{
			"sqrt_three",
			5,
			0x37f,
			0x4000,
			0xc0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x3fff,
			0xddb3d742,
			0xc265539e,
			0x220,
		},
		{
			"sqrt_pi",
			5,
			0x37f,
			0x4000,
			0xc90fdaa2,
			0x2168c235,
			0x0,
			0x0,
			0x0,
			0x3fff,
			0xe2dfc48d,
			0xa77b553d,
			0x20,
		},
		{ "sqrt_min", 5, 0x37f, 0x1, 0x80000000, 0x0, 0x0, 0x0, 0x0, 0x2000, 0x80000000, 0x0, 0x0 },
		{
			"sqrt_minsub",
			5,
			0x37f,
			0x0,
			0x0,
			0x1,
			0x0,
			0x0,
			0x0,
			0x1fe0,
			0xb504f333,
			0xf9de6484,
			0x22,
		},
		{
			"sqrt_max",
			5,
			0x37f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x0,
			0x0,
			0x0,
			0x5ffe,
			0xffffffff,
			0xffffffff,
			0x20,
		},
		{
			"sqrt_neg_one",
			5,
			0x37f,
			0xbfff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0xffff,
			0xc0000000,
			0x0,
			0x1,
		},
		{ "sqrt_pzero", 5, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0 },
		{ "sqrt_nzero", 5, 0x37f, 0x8000, 0x0, 0x0, 0x0, 0x0, 0x0, 0x8000, 0x0, 0x0, 0x0 },
		{
			"sqrt_inf",
			5,
			0x37f,
			0x7fff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"sqrt_qnan",
			5,
			0x37f,
			0x7fff,
			0xc0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x7fff,
			0xc0000000,
			0x0,
			0x0,
		},
		{
			"sqrt_two_pc24",
			5,
			0x7f,
			0x4000,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x3fff,
			0xb504f300,
			0x0,
			0x20,
		},
		{
			"sqrt_p2n5000",
			5,
			0x37f,
			0x2c77,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x363b,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"rnd_25",
			6,
			0x37f,
			0x4000,
			0xa0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"rnd_35",
			6,
			0x37f,
			0x4000,
			0xe0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4001,
			0x80000000,
			0x0,
			0x220,
		},
		{
			"rnd_25_rcz",
			6,
			0xf7f,
			0x4000,
			0xa0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"rnd_25_rcd",
			6,
			0x77f,
			0x4000,
			0xa0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"rnd_25_rcu",
			6,
			0xb7f,
			0x4000,
			0xa0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0x220,
		},
		{
			"rnd_n25_rcd",
			6,
			0x77f,
			0xc000,
			0xa0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0xc000,
			0xc0000000,
			0x0,
			0x220,
		},
		{
			"rnd_p2e70",
			6,
			0x37f,
			0x4045,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4045,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"rnd_point4",
			6,
			0x37f,
			0x3ffd,
			0xcccccccc,
			0xcccccccd,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
			0x20,
		},
		{
			"rnd_npoint4",
			6,
			0x37f,
			0xbffd,
			0xcccccccc,
			0xcccccccd,
			0x0,
			0x0,
			0x0,
			0x8000,
			0x0,
			0x0,
			0x20,
		},
		{ "rnd_minsub", 6, 0x37f, 0x0, 0x0, 0x1, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x22 },
		{
			"chs_neg",
			7,
			0x37f,
			0xbfff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
		},
		{ "chs_nzero", 7, 0x37f, 0x8000, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0 },
		{
			"abs_neg",
			8,
			0x37f,
			0xbfff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
		},
		{ "abs_nzero", 8, 0x37f, 0x8000, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0 },
		{
			"scl_one_two",
			9,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x4001,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"scl_max_one",
			9,
			0x37f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x228,
		},
		{
			"scl_min_p65",
			9,
			0x37f,
			0x1,
			0x80000000,
			0x0,
			0x3fbe,
			0x80000000,
			0x0,
			0x1,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"scl_one_half",
			9,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x3ffe,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
		},
		{ "scl_minsub_two", 9, 0x37f, 0x0, 0x0, 0x1, 0x4000, 0x80000000, 0x0, 0x0, 0x0, 0x4, 0x2 },
		{
			"scl_one_p2e70",
			9,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x4045,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x0,
			0x228,
		},
		{
			"scl_pi_one5",
			9,
			0x37f,
			0x4000,
			0xc90fdaa2,
			0x2168c235,
			0x3fff,
			0xc0000000,
			0x0,
			0x4001,
			0xc90fdaa2,
			0x2168c235,
			0x0,
		},
		{
			"prem_1_3",
			10,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"prem_7_3",
			10,
			0x37f,
			0x4002,
			0xe0000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x100,
		},
		{
			"prem1_7_3",
			11,
			0x37f,
			0x4002,
			0xe0000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0xbfff,
			0x80000000,
			0x0,
			0x300,
		},
		{
			"prem_9_3",
			10,
			0x37f,
			0x4002,
			0x90000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4200,
		},
		{
			"prem_n7_3",
			10,
			0x37f,
			0xc002,
			0xe0000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0xc000,
			0x80000000,
			0x0,
			0x100,
		},
		{
			"prem_p2e70_3",
			10,
			0x37f,
			0x4045,
			0x80000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0x401f,
			0x80000000,
			0x0,
			0x400,
		},
		{
			"prem_p2e70_pi",
			10,
			0x37f,
			0x4045,
			0x80000000,
			0x0,
			0x4000,
			0xc90fdaa2,
			0x2168c235,
			0x4020,
			0x9d7afea0,
			0x151ef363,
			0x400,
		},
		{
			"prem1_3_2",
			11,
			0x37f,
			0x4000,
			0xc0000000,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0xbfff,
			0x80000000,
			0x0,
			0x4000,
		},
		{
			"prem1_5_2",
			11,
			0x37f,
			0x4001,
			0xa0000000,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x4000,
		},
		{
			"prem1_7_2",
			11,
			0x37f,
			0x4002,
			0xe0000000,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4300,
		},
		{
			"prem_1_2",
			10,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"prem1_half_one",
			11,
			0x37f,
			0x3ffe,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x3ffe,
			0x80000000,
			0x0,
			0x0,
		},
		{ "prem_den", 10, 0x37f, 0x0, 0x0, 0x1, 0x4000, 0xc0000000, 0x0, 0x0, 0x0, 0x1, 0x2 },
		{
			"prem_inf_3",
			10,
			0x37f,
			0x7fff,
			0x80000000,
			0x0,
			0x4000,
			0xc0000000,
			0x0,
			0xffff,
			0xc0000000,
			0x0,
			0x1,
		},
		{
			"prem_3_0",
			10,
			0x37f,
			0x4000,
			0xc0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0xffff,
			0xc0000000,
			0x0,
			0x1,
		},
		{
			"prem_qnan",
			10,
			0x37f,
			0x7fff,
			0xc0000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0xc0000000,
			0x0,
			0x0,
		},
		{
			"xtr_one",
			12,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"xtr_pi",
			12,
			0x37f,
			0x4000,
			0xc90fdaa2,
			0x2168c235,
			0x3fff,
			0x80000000,
			0x0,
			0x3fff,
			0xc90fdaa2,
			0x2168c235,
			0x0,
		},
		{
			"xtr_min",
			12,
			0x37f,
			0x1,
			0x80000000,
			0x0,
			0xc00c,
			0xfff80000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"xtr_nzero",
			12,
			0x37f,
			0x8000,
			0x0,
			0x0,
			0xffff,
			0x80000000,
			0x0,
			0x8000,
			0x0,
			0x0,
			0x4,
		},
		{
			"xtr_minsub",
			12,
			0x37f,
			0x0,
			0x0,
			0x1,
			0xc00d,
			0x807a0000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x2,
		},
		{
			"fst64_pi",
			13,
			0x37f,
			0x4000,
			0xc90fdaa2,
			0x2168c235,
			0x0,
			0x0,
			0x0,
			0x54442d18,
			0x400921fb,
			0x0,
			0x20,
		},
		{
			"fst64_tie53",
			13,
			0x37f,
			0x3fff,
			0x80000000,
			0x400,
			0x0,
			0x0,
			0x0,
			0x0,
			0x3ff00000,
			0x0,
			0x20,
		},
		{
			"fst64_tie53s",
			13,
			0x37f,
			0x3fff,
			0x80000000,
			0x401,
			0x0,
			0x0,
			0x0,
			0x1,
			0x3ff00000,
			0x0,
			0x220,
		},
		{
			"fst64_one",
			13,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
			0x3ff00000,
			0x0,
			0x0,
		},
		{ "fst64_nzero", 13, 0x37f, 0x8000, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x80000000, 0x0, 0x0 },
		{
			"fst32_tie24",
			14,
			0x37f,
			0x3fff,
			0x80000000,
			0x2000000,
			0x0,
			0x0,
			0x0,
			0x3f800000,
			0x0,
			0x0,
			0x20,
		},
		{
			"fst32_tie24s",
			14,
			0x37f,
			0x3fff,
			0x80000000,
			0x2000001,
			0x0,
			0x0,
			0x0,
			0x3f800000,
			0x0,
			0x0,
			0x20,
		},
		{
			"fst32_max",
			14,
			0x37f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x0,
			0x0,
			0x0,
			0x7f800000,
			0x0,
			0x0,
			0x228,
		},
		{
			"fst32_max_rcz",
			14,
			0xf7f,
			0x7ffe,
			0xffffffff,
			0xffffffff,
			0x0,
			0x0,
			0x0,
			0x7f7fffff,
			0x0,
			0x0,
			0x28,
		},
		{ "fst32_den", 14, 0x37f, 0x3f80, 0x80000000, 0x0, 0x0, 0x0, 0x0, 0x400000, 0x0, 0x0, 0x0 },
		{ "fist64_25", 15, 0x37f, 0x4000, 0xa0000000, 0x0, 0x0, 0x0, 0x0, 0x2, 0x0, 0x0, 0x20 },
		{ "fist64_25s", 15, 0x37f, 0x4000, 0xa0000000, 0x1, 0x0, 0x0, 0x0, 0x3, 0x0, 0x0, 0x220 },
		{
			"fist64_n25",
			15,
			0x37f,
			0xc000,
			0xa0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0xfffffffe,
			0xffffffff,
			0x0,
			0x20,
		},
		{
			"fist64_big",
			15,
			0x37f,
			0x4045,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
			0x80000000,
			0x0,
			0x1,
		},
		{ "fist64_p2e62", 15, 0x37f, 0x4021, 0x80000000, 0x0, 0x0, 0x0, 0x0, 0x0, 0x4, 0x0, 0x0 },
		{ "fist32_one", 16, 0x37f, 0x3fff, 0x80000000, 0x0, 0x0, 0x0, 0x0, 0x1, 0x0, 0x0, 0x0 },
		{
			"fist32_big",
			16,
			0x37f,
			0x401f,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x80000000,
			0x0,
			0x0,
			0x1,
		},
		{
			"fbstp_pi",
			17,
			0x37f,
			0x4000,
			0xc90fdaa2,
			0x2168c235,
			0x0,
			0x0,
			0x0,
			0x3,
			0x0,
			0x0,
			0x20,
		},
		{ "fbstp_n35", 17, 0x37f, 0xc000, 0xe0000000, 0x0, 0x0, 0x0, 0x0, 0x4, 0x0, 0x8000, 0x220 },
		{
			"fbstp_big",
			17,
			0x37f,
			0x4045,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
			0xc0000000,
			0xffff,
			0x1,
		},
		{ "fbstp_one", 17, 0x37f, 0x3fff, 0x80000000, 0x0, 0x0, 0x0, 0x0, 0x1, 0x0, 0x0, 0x0 },
		{
			"fbld_max18",
			18,
			0x37f,
			0x99999999,
			0x99999999,
			0x99,
			0x0,
			0x0,
			0x0,
			0x403a,
			0xde0b6b3a,
			0x763ffff0,
			0x0,
		},
		{
			"fbld_neg",
			18,
			0x37f,
			0x99999999,
			0x99999999,
			0x8099,
			0x0,
			0x0,
			0x0,
			0xc03a,
			0xde0b6b3a,
			0x763ffff0,
			0x0,
		},
		{ "fbld_50", 18, 0x37f, 0x50, 0x0, 0x0, 0x0, 0x0, 0x0, 0x4004, 0xc8000000, 0x0, 0x0 },
		{
			"fild64_min",
			19,
			0x37f,
			0x0,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0xc03e,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"fild64_p2e62",
			19,
			0x37f,
			0x0,
			0x40000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x403d,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"fild32_neg2",
			20,
			0x37f,
			0xfffffffe,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
			0xc000,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"rt_pseudoden",
			21,
			0x37f,
			0x0,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
			0x80000000,
			0x0,
			0x0,
		},
		{
			"rt_nanpay",
			21,
			0x37f,
			0x7fff,
			0xf0000000,
			0xdeadbeef,
			0x0,
			0x0,
			0x0,
			0x7fff,
			0xf0000000,
			0xdeadbeef,
			0x0,
		},
		{
			"rt_snan",
			21,
			0x37f,
			0x7fff,
			0x80000000,
			0x1,
			0x0,
			0x0,
			0x0,
			0x7fff,
			0x80000000,
			0x1,
			0x0,
		},
		{
			"rt_indef",
			21,
			0x37f,
			0xffff,
			0xc0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0xffff,
			0xc0000000,
			0x0,
			0x0,
		},
		{ "rt_nzero", 21, 0x37f, 0x8000, 0x0, 0x0, 0x0, 0x0, 0x0, 0x8000, 0x0, 0x0, 0x0 },
		{
			"rt_unnormal",
			21,
			0x37f,
			0x3,
			0x40000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x3,
			0x40000000,
			0x0,
			0x0,
		},
		{ "rt_pseudoinf", 21, 0x37f, 0x7fff, 0x0, 0x0, 0x0, 0x0, 0x0, 0x7fff, 0x0, 0x0, 0x0 },
		{
			"rt_maxsub",
			21,
			0x37f,
			0x0,
			0xffffffff,
			0xffffffff,
			0x0,
			0x0,
			0x0,
			0x0,
			0xffffffff,
			0xffffffff,
			0x0,
		},
		{
			"com_gt",
			22,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
		},
		{
			"com_lt",
			22,
			0x37f,
			0x4000,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x100,
		},
		{
			"com_eq",
			22,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4000,
		},
		{
			"com_nan",
			22,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0xc0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4501,
		},
		{ "com_zp_zn", 22, 0x37f, 0x0, 0x0, 0x0, 0x8000, 0x0, 0x0, 0x0, 0x0, 0x0, 0x4000 },
		{
			"fucom_nan",
			23,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0xc0000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x4500,
		},
		{
			"fucom_snan",
			23,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0x80000000,
			0x1,
			0x0,
			0x0,
			0x0,
			0x4501,
		},
		{
			"comi_gt",
			24,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
		},
		{
			"comi_lt",
			24,
			0x37f,
			0x4000,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x1,
			0x0,
			0x0,
			0x0,
		},
		{
			"comi_eq",
			24,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x40,
			0x0,
			0x0,
			0x0,
		},
		{
			"comi_nan",
			24,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x7fff,
			0xc0000000,
			0x0,
			0x45,
			0x0,
			0x0,
			0x0,
		},
		{ "c_pi", 33, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x4000, 0xc90fdaa2, 0x2168c235, 0x0 },
		{ "c_l2t", 34, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x4000, 0xd49a784b, 0xcd1b8afe, 0x0 },
		{ "c_l2e", 35, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x3fff, 0xb8aa3b29, 0x5c17f0bc, 0x0 },
		{ "c_lg2", 36, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x3ffd, 0x9a209a84, 0xfbcff799, 0x0 },
		{ "c_ln2", 37, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x3ffe, 0xb17217f7, 0xd1cf79ac, 0x0 },
		{ "c_one", 38, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x3fff, 0x80000000, 0x0, 0x0 },
		{ "c_zero", 39, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0 },
		{ "f2xm1_p0", 25, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0 },
		{ "f2xm1_n0", 25, 0x37f, 0x8000, 0x0, 0x0, 0x0, 0x0, 0x0, 0x8000, 0x0, 0x0, 0x0 },
		{
			"fyl2x_2_1",
			26,
			0x37f,
			0x3fff,
			0x80000000,
			0x0,
			0x4000,
			0x80000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x20,
		},
		{
			"fyl2x_1_5",
			26,
			0x37f,
			0x4001,
			0xa0000000,
			0x0,
			0x3fff,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x0,
		},
		{ "fyl2xp1_0_3", 27, 0x37f, 0x0, 0x0, 0x0, 0x4000, 0xc0000000, 0x0, 0x0, 0x0, 0x0, 0x0 },
		{ "fsin_p0", 28, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0 },
		{ "fsin_n0", 28, 0x37f, 0x8000, 0x0, 0x0, 0x0, 0x0, 0x0, 0x8000, 0x0, 0x0, 0x0 },
		{ "fcos_p0", 29, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x3fff, 0x80000000, 0x0, 0x0 },
		{ "fptan_p0", 30, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x3fff, 0x80000000, 0x0, 0x0 },
		{ "fsincos_p0", 31, 0x37f, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x3fff, 0x80000000, 0x0, 0x0 },
		{
			"fsin_big_c2",
			28,
			0x37f,
			0x403f,
			0x80000000,
			0x0,
			0x0,
			0x0,
			0x0,
			0x403f,
			0x80000000,
			0x0,
			0x400,
		},
		{ "fpatan_0_1", 32, 0x37f, 0x0, 0x0, 0x0, 0x3fff, 0x80000000, 0x0, 0x0, 0x0, 0x0, 0x0 },
	}
	const slotA, slotB, slotR, slotSW, slotCW = 0x400, 0x410, 0x420, 0x430, 0x434
	const swMask = 0x47FF
	local failed = 0
	for _, v in VECTORS do
		const name, op, cw = v[1], v[2], v[3]
		fpu.top = 0
		fpu.status = 0
		fpu.pendingMf = false
		fpu.control = 0x037F
		for i = 0, 7 do
			fpu.tags[i] = 3
			fpu.rSign[i] = 0
			fpu.rExp[i] = 0
			fpu.rHi[i] = 0
			fpu.rLo[i] = 0
		end
		if op == 18 or op == 19 or op == 20 then
			-- raw operand words (low, mid, high) rather than (se, hi, lo)
			putM80(m, slotA, v[6], v[5], v[4])
		else
			putM80(m, slotA, v[4], v[5], v[6])
		end
		putM80(m, slotB, v[7], v[8], v[9])
		putData(m, slotCW, { band(cw, 0xFF), band(rshift(cw, 8), 0xFF) })

		local code = { 0xD9, 0x2E }
		for k = 0, 3 do
			code[#code + 1] = band(rshift(slotCW, k * 8), 0xFF)
		end
		const swapped = op == 9 or op == 10 or op == 11 -- A is ST0 for fscale and fprem
		if op ~= 18 and op ~= 19 and op ~= 20 then
			code[#code + 1] = 0xDB
			code[#code + 1] = 0x2E
			for k = 0, 3 do
				code[#code + 1] = band(rshift(if swapped then slotB else slotA, k * 8), 0xFF)
			end
		end
		const binaryOp = op == 0
			or op == 1
			or op == 2
			or op == 3
			or op == 9
			or op == 10
			or op == 11
			or op == 22
			or op == 23
			or op == 24
			or op == 26
			or op == 27
			or op == 32
		if binaryOp then
			code[#code + 1] = 0xDB
			code[#code + 1] = 0x2E
			for k = 0, 3 do
				code[#code + 1] = band(rshift(if swapped then slotA else slotB, k * 8), 0xFF)
			end
		end
		const opBytes = VECTOR_OPS[op]
		if not BYTE_RESULT[op] then
			for _, byte in opBytes do
				code[#code + 1] = byte
			end
		end
		if op == 18 or op == 19 or op == 20 then
			-- the load's own memory operand sits at slotA
			for k = 0, 3 do
				code[#code + 1] = band(rshift(slotA, k * 8), 0xFF)
			end
		end
		-- read the status before FSTP m80, which clears C1
		local function storeStatus()
			code[#code + 1] = 0xDD
			code[#code + 1] = 0x3E
			for k = 0, 3 do
				code[#code + 1] = band(rshift(slotSW, k * 8), 0xFF)
			end
		end
		if op ~= 24 and not BYTE_RESULT[op] then
			storeStatus()
		end
		if op == 18 or op == 19 or op == 20 or M80_RESULT[op] then
			code[#code + 1] = 0xDB
			code[#code + 1] = 0x3E
			for k = 0, 3 do
				code[#code + 1] = band(rshift(slotR, k * 8), 0xFF)
			end
		elseif BYTE_RESULT[op] then
			local st = VECTOR_OPS[op]
			code[#code + 1] = st[1]
			code[#code + 1] = st[2]
			for k = 0, 3 do
				code[#code + 1] = band(rshift(slotR, k * 8), 0xFF)
			end
		end
		if TWO_STORE[op] then
			const first, second = slotR, slotB -- ST0, then ST1
			code[#code + 1] = 0xDB
			code[#code + 1] = 0x3E
			for k = 0, 3 do
				code[#code + 1] = band(rshift(first, k * 8), 0xFF)
			end
			code[#code + 1] = 0xDB
			code[#code + 1] = 0x3E
			for k = 0, 3 do
				code[#code + 1] = band(rshift(second, k * 8), 0xFF)
			end
		end
		if BYTE_RESULT[op] then
			storeStatus()
		end
		putCode(m, code)
		m.cpu.ip = 0x100
		m.cpu.halted = false
		m:run(40)

		local bad = nil
		if op == 24 then
			if band(m.cpu.flags, 0x045) ~= v[10] then
				bad = string.format("flags got=%03X want=%03X", band(m.cpu.flags, 0x045), v[10])
			end
		elseif BYTE_RESULT[op] then
			local words = { v[10], v[11], v[12] }
			local count = BYTE_RESULT[op]
			for k = 0, count - 1 do
				local gotByte = m.mem:read8(0x6000 + slotR + k)
				local wantByte = band(rshift(words[math.floor(k / 4) + 1], (k % 4) * 8), 0xFF)
				if gotByte ~= wantByte then
					bad = string.format("byte %d got=%02X want=%02X", k, gotByte, wantByte)
					break
				end
			end
			if not bad and band(m.mem:read16(0x6000 + slotSW), swMask) ~= v[13] then
				bad = string.format(
					"sw got=%04X want=%04X",
					band(m.mem:read16(0x6000 + slotSW), swMask),
					v[13]
				)
			end
		elseif M80_RESULT[op] or TWO_STORE[op] or op == 18 or op == 19 or op == 20 then
			local gotLo = m.mem:read32(0x6000 + slotR)
			local gotHi = m.mem:read32(0x6000 + slotR + 4)
			local gotSe = m.mem:read16(0x6000 + slotR + 8)
			if gotLo ~= v[12] or gotHi ~= v[11] or gotSe ~= v[10] then
				bad = string.format(
					"m80 got=%04X|%08X|%08X want=%04X|%08X|%08X",
					gotSe,
					gotHi,
					gotLo,
					v[10],
					v[11],
					v[12]
				)
			end
			if not bad and TWO_STORE[op] then
				local bLo = m.mem:read32(0x6000 + slotB)
				local bHi = m.mem:read32(0x6000 + slotB + 4)
				local bSe = m.mem:read16(0x6000 + slotB + 8)
				if bLo ~= v[9] or bHi ~= v[8] or bSe ~= v[7] then
					bad = string.format(
						"slotB got=%04X|%08X|%08X want=%04X|%08X|%08X",
						bSe,
						bHi,
						bLo,
						v[7],
						v[8],
						v[9]
					)
				end
			end
		end
		if not bad and op ~= 24 and not BYTE_RESULT[op] then
			if band(m.mem:read16(0x6000 + slotSW), swMask) ~= v[13] then
				bad = string.format(
					"sw got=%04X want=%04X",
					band(m.mem:read16(0x6000 + slotSW), swMask),
					v[13]
				)
			end
		end
		if bad then
			failed += 1
			if failed <= 12 then
				print(string.format("vector %s op%d: %s", name, op, bad))
			end
		end
	end
	expect(failed == 0, string.format("%d/%d 80-bit vectors failed", failed, #VECTORS))
end)

---------------------------------------------------------------------
-- single instructions, every expectation recorded from a hardware x87
---------------------------------------------------------------------

-- flat memory with just enough of the Cpu interface for Fpu.execute
local function stubCpu(mode)
	const mem = buffer.create(512)
	const cpu = { flags = 0, opIP = 0, cs = 0, ds = 0, operand32 = true, ax = 0, faults = 0 }
	cpu.linear = function(_, _, off)
		return off
	end
	cpu.isProtected = function()
		return mode ~= "real"
	end
	cpu.isV86 = function()
		return mode == "v86"
	end
	cpu.read8 = function(_, a)
		return buffer.readu8(mem, a)
	end
	cpu.read16 = function(_, a)
		return buffer.readu16(mem, a)
	end
	cpu.read32 = function(_, a)
		return buffer.readu32(mem, a)
	end
	cpu.write8 = function(_, a, v)
		buffer.writeu8(mem, a, v)
	end
	cpu.write16 = function(_, a, v)
		buffer.writeu16(mem, a, v)
	end
	cpu.write32 = function(_, a, v)
		buffer.writeu32(mem, a, v)
	end
	cpu.wr = function(_, _, v)
		cpu.ax = v
	end
	cpu.fault = function()
		cpu.faults += 1
	end
	return cpu, mem
end

local function execute(fpu, cpu, opcode, modrm, off)
	const e = { mod = rshift(modrm, 6), reg = band(rshift(modrm, 3), 7), rm = band(modrm, 7) }
	if e.mod ~= 3 then
		e.off, e.seg = off, "ds"
	end
	fpu:execute(cpu, opcode, e)
end

local function hexBytes(mem, off, count)
	const out = {}
	for index = 0, count - 1 do
		out[index + 1] = string.format("%02X", buffer.readu8(mem, off + index))
	end
	return table.concat(out)
end

-- puts a register stack, top first, into `fpu` the way FRSTOR would
local function loadStack(fpu, stack, control)
	const regs = string.split(stack, " ")
	const count = if stack == "" then 0 else #regs
	fpu:reset()
	fpu.control = bor(control, 0x40)
	fpu.top = (8 - count) % 8
	for index = 0, count - 1 do
		const p = (fpu.top + index) % 8
		const text = regs[index + 1]
		const se = tonumber(string.sub(text, 1, 4), 16)
		const hi, lo = tonumber(string.sub(text, 6, 13), 16), tonumber(string.sub(text, 14), 16)
		const e = band(se, 0x7FFF)
		fpu.rSign[p], fpu.rExp[p], fpu.rHi[p], fpu.rLo[p] = rshift(se, 15), e, hi, lo
		fpu.tags[p] = if e == 0
				and hi == 0
				and lo == 0
			then 1
			elseif e == 0 or e == 0x7FFF or hi < 0x80000000 then 2
			else 0
	end
	fpu.status = bor(bit32.lshift(fpu.top, 11), 0x0200)
end

local function dumpStack(fpu)
	const out = {}
	for index = 0, 7 do
		const p = (fpu.top + index) % 8
		if fpu.tags[p] ~= 3 then
			out[#out + 1] = string.format(
				"%d=%04X:%08X%08X",
				index,
				fpu.rSign[p] * 0x8000 + fpu.rExp[p],
				fpu.rHi[p],
				fpu.rLo[p]
			)
		end
	end
	return table.concat(out, " ")
end

-- name, opcode and modrm, control, stack before (ST0 first), memory operand,
-- status after, tag word after, registers after, memory written. C1 is set
-- beforehand, so an instruction that must clear it is seen doing so.
const HARDWARE = {
	{
		"fxtract order",
		"D9F4",
		0x037F,
		"4000:C90FDAA22168C235",
		"",
		0x3000,
		0x0FFF,
		"0=3FFF:C90FDAA22168C235 1=3FFF:8000000000000000",
		"",
	},
	{
		"fxtract negative",
		"D9F4",
		0x037F,
		"BFFB:C000000000000000",
		"",
		0x3000,
		0x0FFF,
		"0=BFFF:C000000000000000 1=C001:8000000000000000",
		"",
	},
	{
		"fxtract zero",
		"D9F4",
		0x037F,
		"8000:0000000000000000",
		"",
		0x3004,
		0x9FFF,
		"0=8000:0000000000000000 1=FFFF:8000000000000000",
		"",
	},
	{
		"fxtract infinity",
		"D9F4",
		0x037F,
		"FFFF:8000000000000000",
		"",
		0x3000,
		0xAFFF,
		"0=FFFF:8000000000000000 1=7FFF:8000000000000000",
		"",
	},
	{
		"fxtract qnan",
		"D9F4",
		0x037F,
		"7FFF:C000000000001234",
		"",
		0x3000,
		0xAFFF,
		"0=7FFF:C000000000001234 1=7FFF:C000000000001234",
		"",
	},
	{
		"fxtract denormal",
		"D9F4",
		0x037F,
		"0000:0000000000000001",
		"",
		0x3002,
		0x0FFF,
		"0=3FFF:8000000000000000 1=C00D:807A000000000000",
		"",
	},
	{
		"fxtract overflow",
		"D9F4",
		0x037F,
		"3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000",
		"",
		0x3A41,
		0x8002,
		"0=FFFF:C000000000000000 1=FFFF:C000000000000000 2=3FFF:8000000000000000 3=3FFF:8000000000000000 4=3FFF:8000000000000000 5=3FFF:8000000000000000 6=3FFF:8000000000000000 7=3FFF:8000000000000000",
		"",
	},
	{
		"fxtract underflow",
		"D9F4",
		0x037F,
		"",
		"",
		0x3841,
		0xBFFE,
		"0=FFFF:C000000000000000 1=FFFF:C000000000000000",
		"",
	},
	{
		"fbstp qnan",
		"DF32",
		0x037F,
		"7FFF:C000000000001234",
		"",
		0x0001,
		0xFFFF,
		"",
		"00000000000000C0FFFF",
	},
	{
		"fbstp 10^18",
		"DF32",
		0x037F,
		"403A:DE0B6B3A76400000",
		"",
		0x0001,
		0xFFFF,
		"",
		"00000000000000C0FFFF",
	},
	{
		"fbstp 10^18-1",
		"DF32",
		0x037F,
		"C03A:DE0B6B3A763FFFF0",
		"",
		0x0000,
		0xFFFF,
		"",
		"99999999999999999980",
	},
	{
		"fbstp -0",
		"DF32",
		0x037F,
		"8000:0000000000000000",
		"",
		0x0000,
		0xFFFF,
		"",
		"00000000000000000080",
	},
	{ "fbstp empty", "DF32", 0x037F, "", "", 0x0841, 0xFFFF, "", "00000000000000C0FFFF" },
	{
		"fbstp rounds",
		"DF32",
		0x037F,
		"4000:A000000000000000",
		"",
		0x0020,
		0xFFFF,
		"",
		"02000000000000000000",
	},
	{
		"fbld -0",
		"DF22",
		0x037F,
		"",
		"00000000000000000080",
		0x3800,
		0x7FFF,
		"0=8000:0000000000000000",
		"",
	},
	{
		"fbld max",
		"DF22",
		0x037F,
		"",
		"99999999999999999900",
		0x3800,
		0x3FFF,
		"0=403A:DE0B6B3A763FFFF0",
		"",
	},
	{
		"fbld ignores sign byte low bits",
		"DF22",
		0x037F,
		"",
		"120000000000000000FF",
		0x3800,
		0x3FFF,
		"0=C002:C000000000000000",
		"",
	},
	{
		"fbld overflow",
		"DF22",
		0x037F,
		"3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000",
		"12000000000000000000",
		0x3A41,
		0x8000,
		"0=FFFF:C000000000000000 1=3FFF:8000000000000000 2=3FFF:8000000000000000 3=3FFF:8000000000000000 4=3FFF:8000000000000000 5=3FFF:8000000000000000 6=3FFF:8000000000000000 7=3FFF:8000000000000000",
		"",
	},
	{
		"fsubp st1,st0",
		"DEE9",
		0x037F,
		"3FFF:8000000000000000 4000:C000000000000000",
		"",
		0x3800,
		0x3FFF,
		"0=4000:8000000000000000",
		"",
	},
	{
		"fsubrp st1,st0",
		"DEE1",
		0x037F,
		"3FFF:8000000000000000 4000:C000000000000000",
		"",
		0x3800,
		0x3FFF,
		"0=C000:8000000000000000",
		"",
	},
	{
		"fsub st1,st0",
		"DCE9",
		0x037F,
		"3FFF:8000000000000000 4000:C000000000000000",
		"",
		0x3000,
		0x0FFF,
		"0=3FFF:8000000000000000 1=4000:8000000000000000",
		"",
	},
	{
		"fsubr st1,st0",
		"DCE1",
		0x037F,
		"3FFF:8000000000000000 4000:C000000000000000",
		"",
		0x3000,
		0x0FFF,
		"0=3FFF:8000000000000000 1=C000:8000000000000000",
		"",
	},
	{
		"fdivp st1,st0",
		"DEF9",
		0x037F,
		"4000:8000000000000000 4001:E000000000000000",
		"",
		0x3800,
		0x3FFF,
		"0=4000:E000000000000000",
		"",
	},
	{
		"fdivrp st1,st0",
		"DEF1",
		0x037F,
		"4000:8000000000000000 4001:E000000000000000",
		"",
		0x3820,
		0x3FFF,
		"0=3FFD:9249249249249249",
		"",
	},
	{
		"fadd empty",
		"D8C1",
		0x037F,
		"3FFF:8000000000000000",
		"",
		0x3841,
		0xBFFF,
		"0=FFFF:C000000000000000",
		"",
	},
	{
		"fld1 overflow C1",
		"D9E8",
		0x037F,
		"3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000 3FFF:8000000000000000",
		"",
		0x3A41,
		0x8000,
		"0=FFFF:C000000000000000 1=3FFF:8000000000000000 2=3FFF:8000000000000000 3=3FFF:8000000000000000 4=3FFF:8000000000000000 5=3FFF:8000000000000000 6=3FFF:8000000000000000 7=3FFF:8000000000000000",
		"",
	},
	{
		"fld st(i) empty",
		"D9C3",
		0x037F,
		"3FFF:8000000000000000",
		"",
		0x3041,
		0x2FFF,
		"0=FFFF:C000000000000000 1=3FFF:8000000000000000",
		"",
	},
	{
		"fxch empty",
		"D9C9",
		0x037F,
		"3FFF:8000000000000000",
		"",
		0x3841,
		0xBFFC,
		"0=FFFF:C000000000000000 1=3FFF:8000000000000000",
		"",
	},
	{ "fst m32 empty", "D912", 0x037F, "", "", 0x0041, 0xFFFF, "", "0000C0FF000000000000" },
	{ "fstp m64 empty", "DD1A", 0x037F, "", "", 0x0841, 0xFFFF, "", "000000000000F8FF0000" },
	{ "fistp m16 empty", "DF1A", 0x037F, "", "", 0x0841, 0xFFFF, "", "00800000000000000000" },
	{ "fstp m80 empty", "DB3A", 0x037F, "", "", 0x0841, 0xFFFF, "", "00000000000000C0FFFF" },
	{
		"fcom empty",
		"D8D1",
		0x037F,
		"3FFF:8000000000000000",
		"",
		0x7D41,
		0x3FFF,
		"0=3FFF:8000000000000000",
		"",
	},
	{ "fxam empty", "D9E5", 0x037F, "", "", 0x4100, 0xFFFF, "", "" },
	{
		"fxam -0",
		"D9E5",
		0x037F,
		"8000:0000000000000000",
		"",
		0x7A00,
		0x7FFF,
		"0=8000:0000000000000000",
		"",
	},
	{
		"fxam -inf",
		"D9E5",
		0x037F,
		"FFFF:8000000000000000",
		"",
		0x3F00,
		0xBFFF,
		"0=FFFF:8000000000000000",
		"",
	},
	{
		"fxam nan",
		"D9E5",
		0x037F,
		"7FFF:A000000000005678",
		"",
		0x3900,
		0xBFFF,
		"0=7FFF:A000000000005678",
		"",
	},
	{
		"fxam denormal",
		"D9E5",
		0x037F,
		"0000:0000000000000001",
		"",
		0x7C00,
		0xBFFF,
		"0=0000:0000000000000001",
		"",
	},
	{
		"fxam normal",
		"D9E5",
		0x037F,
		"BFFF:8000000000000000",
		"",
		0x3E00,
		0x3FFF,
		"0=BFFF:8000000000000000",
		"",
	},
	{
		"fxam unnormal",
		"D9E5",
		0x037F,
		"3FFF:0000000000000001",
		"",
		0x3800,
		0xBFFF,
		"0=3FFF:0000000000000001",
		"",
	},
	{
		"fcom qnan",
		"D8D1",
		0x037F,
		"3FFF:8000000000000000 7FFF:C000000000001234",
		"",
		0x7501,
		0x8FFF,
		"0=3FFF:8000000000000000 1=7FFF:C000000000001234",
		"",
	},
	{
		"fucom qnan",
		"DDE1",
		0x037F,
		"3FFF:8000000000000000 7FFF:C000000000001234",
		"",
		0x7500,
		0x8FFF,
		"0=3FFF:8000000000000000 1=7FFF:C000000000001234",
		"",
	},
	{
		"fucom snan",
		"DDE1",
		0x037F,
		"3FFF:8000000000000000 7FFF:A000000000005678",
		"",
		0x7501,
		0x8FFF,
		"0=3FFF:8000000000000000 1=7FFF:A000000000005678",
		"",
	},
	{
		"fcom less",
		"D8D1",
		0x037F,
		"3FFF:8000000000000000 4000:8000000000000000",
		"",
		0x3100,
		0x0FFF,
		"0=3FFF:8000000000000000 1=4000:8000000000000000",
		"",
	},
	{
		"fcom -0 +0",
		"D8D1",
		0x037F,
		"8000:0000000000000000 0000:0000000000000000",
		"",
		0x7000,
		0x5FFF,
		"0=8000:0000000000000000 1=0000:0000000000000000",
		"",
	},
	{
		"fcom denormal",
		"D8D1",
		0x037F,
		"0000:0000000000000001 3FFF:8000000000000000",
		"",
		0x3102,
		0x2FFF,
		"0=0000:0000000000000001 1=3FFF:8000000000000000",
		"",
	},
	{
		"ftst negative",
		"D9E4",
		0x037F,
		"BFFF:8000000000000000",
		"",
		0x3900,
		0x3FFF,
		"0=BFFF:8000000000000000",
		"",
	},
	{
		"ftst qnan",
		"D9E4",
		0x037F,
		"7FFF:C000000000001234",
		"",
		0x7D01,
		0xBFFF,
		"0=7FFF:C000000000001234",
		"",
	},
	{
		"fprem 7 % 2",
		"D9F8",
		0x037F,
		"4001:E000000000000000 4000:8000000000000000",
		"",
		0x7200,
		0x0FFF,
		"0=3FFF:8000000000000000 1=4000:8000000000000000",
		"",
	},
	{
		"fprem -7 % 2",
		"D9F8",
		0x037F,
		"C001:E000000000000000 4000:8000000000000000",
		"",
		0x7200,
		0x0FFF,
		"0=BFFF:8000000000000000 1=4000:8000000000000000",
		"",
	},
	{
		"fprem partial C2",
		"D9F8",
		0x037F,
		"4063:8000000000000000 4000:C000000000000000",
		"",
		0x3400,
		0x0FFF,
		"0=403F:8000000000000000 1=4000:C000000000000000",
		"",
	},
	{
		"fprem1 7 % 2",
		"D9F5",
		0x037F,
		"4001:E000000000000000 4000:8000000000000000",
		"",
		0x3100,
		0x0FFF,
		"0=BFFF:8000000000000000 1=4000:8000000000000000",
		"",
	},
	{
		"fprem1 tie to even",
		"D9F5",
		0x037F,
		"4001:A000000000000000 4000:8000000000000000",
		"",
		0x7000,
		0x0FFF,
		"0=3FFF:8000000000000000 1=4000:8000000000000000",
		"",
	},
	{
		"fprem1 quotient 0",
		"D9F5",
		0x037F,
		"3FFF:8000000000000000 4000:C000000000000000",
		"",
		0x3000,
		0x0FFF,
		"0=3FFF:8000000000000000 1=4000:C000000000000000",
		"",
	},
	{
		"fprem x % 0",
		"D9F8",
		0x037F,
		"3FFF:8000000000000000 0000:0000000000000000",
		"",
		0x3001,
		0x6FFF,
		"0=FFFF:C000000000000000 1=0000:0000000000000000",
		"",
	},
	{
		"fprem x % inf",
		"D9F8",
		0x037F,
		"3FFF:8000000000000000 7FFF:8000000000000000",
		"",
		0x3000,
		0x8FFF,
		"0=3FFF:8000000000000000 1=7FFF:8000000000000000",
		"",
	},
	{
		"fist 2.5 nearest",
		"DB12",
		0x037F,
		"4000:A000000000000000",
		"",
		0x3820,
		0x3FFF,
		"0=4000:A000000000000000",
		"02000000000000000000",
	},
	{
		"fist 3.5 nearest",
		"DB12",
		0x037F,
		"4000:E000000000000000",
		"",
		0x3A20,
		0x3FFF,
		"0=4000:E000000000000000",
		"04000000000000000000",
	},
	{
		"fist -2.5 down",
		"DB12",
		0x077F,
		"C000:A000000000000000",
		"",
		0x3A20,
		0x3FFF,
		"0=C000:A000000000000000",
		"FDFFFFFF000000000000",
	},
	{
		"fist 2.5 up",
		"DB12",
		0x0B7F,
		"4000:A000000000000000",
		"",
		0x3A20,
		0x3FFF,
		"0=4000:A000000000000000",
		"03000000000000000000",
	},
	{
		"fist -2.5 chop",
		"DB12",
		0x0F7F,
		"C000:A000000000000000",
		"",
		0x3820,
		0x3FFF,
		"0=C000:A000000000000000",
		"FEFFFFFF000000000000",
	},
	{
		"fist m16 32768",
		"DF12",
		0x037F,
		"400E:8000000000000000",
		"",
		0x3801,
		0x3FFF,
		"0=400E:8000000000000000",
		"00800000000000000000",
	},
	{
		"fist m16 -32768",
		"DF12",
		0x037F,
		"C00E:8000000000000000",
		"",
		0x3800,
		0x3FFF,
		"0=C00E:8000000000000000",
		"00800000000000000000",
	},
	{
		"fist m32 nan",
		"DB12",
		0x037F,
		"7FFF:C000000000001234",
		"",
		0x3801,
		0xBFFF,
		"0=7FFF:C000000000001234",
		"00000080000000000000",
	},
	{
		"fistp m64 2^63",
		"DF3A",
		0x037F,
		"403E:8000000000000000",
		"",
		0x0001,
		0xFFFF,
		"",
		"00000000000000800000",
	},
	{
		"fistp m64 -2^63",
		"DF3A",
		0x037F,
		"C03E:8000000000000000",
		"",
		0x0000,
		0xFFFF,
		"",
		"00000000000000800000",
	},
	{
		"snan + qnan",
		"D8C1",
		0x037F,
		"7FFF:A000000000005678 7FFF:C000000000001234",
		"",
		0x3001,
		0xAFFF,
		"0=7FFF:C000000000001234 1=7FFF:C000000000001234",
		"",
	},
	{
		"larger nan",
		"D8C1",
		0x037F,
		"7FFF:C000000000001234 7FFF:C000000000009999",
		"",
		0x3000,
		0xAFFF,
		"0=7FFF:C000000000009999 1=7FFF:C000000000009999",
		"",
	},
	{
		"inf - inf",
		"D8E1",
		0x037F,
		"7FFF:8000000000000000 7FFF:8000000000000000",
		"",
		0x3001,
		0xAFFF,
		"0=FFFF:C000000000000000 1=7FFF:8000000000000000",
		"",
	},
	{
		"unnormal operand",
		"D8C1",
		0x037F,
		"3FFF:0000000000000001 3FFF:8000000000000000",
		"",
		0x3001,
		0x2FFF,
		"0=FFFF:C000000000000000 1=3FFF:8000000000000000",
		"",
	},
	{
		"fld m32 snan",
		"D902",
		0x037F,
		"",
		"0000A07F",
		0x3801,
		0xBFFF,
		"0=7FFF:E000000000000000",
		"",
	},
	{
		"fld m32 denormal",
		"D902",
		0x037F,
		"",
		"01000000",
		0x3802,
		0x3FFF,
		"0=3F6A:8000000000000000",
		"",
	},
	{
		"fadd m64 denormal",
		"DC02",
		0x037F,
		"3FFF:8000000000000000",
		"0100000000000000",
		0x3822,
		0x3FFF,
		"0=3FFF:8000000000000000",
		"",
	},
	{
		"fst m32 tiny",
		"D912",
		0x037F,
		"3F76:ABCDEF0123456789",
		"",
		0x3A30,
		0x3FFF,
		"0=3F76:ABCDEF0123456789",
		"7A150000000000000000",
	},
	{
		"fst m32 overflow",
		"D912",
		0x037F,
		"7FFE:FFFFFFFFFFFFFFFF",
		"",
		0x3A28,
		0x3FFF,
		"0=7FFE:FFFFFFFFFFFFFFFF",
		"0000807F000000000000",
	},
	{
		"fst m64 snan",
		"DD12",
		0x037F,
		"7FFF:A000000000005678",
		"",
		0x3801,
		0xBFFF,
		"0=7FFF:A000000000005678",
		"0A0000000000FC7F0000",
	},
	{
		"fst m64 nan payload",
		"DD12",
		0x037F,
		"7FFF:C123456789ABCDEF",
		"",
		0x3800,
		0xBFFF,
		"0=7FFF:C123456789ABCDEF",
		"7935F1AC6824F87F0000",
	},
	{
		"53-bit quotient is normalized",
		"D8F1",
		0x027F,
		"3FFF:8000000000000000 4000:C000000000000000",
		"",
		0x3020,
		0x0FFF,
		"0=3FFD:AAAAAAAAAAAAA800 1=4000:C000000000000000",
		"",
	},
	{
		"24-bit quotient is normalized",
		"D8F1",
		0x007F,
		"3FFF:8000000000000000 4000:C000000000000000",
		"",
		0x3220,
		0x0FFF,
		"0=3FFD:AAAAAB0000000000 1=4000:C000000000000000",
		"",
	},
	{
		"overflow",
		"D8C9",
		0x037F,
		"7FFE:FFFFFFFFFFFFFFFF 4000:8000000000000000",
		"",
		0x3228,
		0x2FFF,
		"0=7FFF:8000000000000000 1=4000:8000000000000000",
		"",
	},
	{
		"underflow",
		"D8C9",
		0x037F,
		"0001:C000000000000001 3FFE:8000000000000000",
		"",
		0x3030,
		0x2FFF,
		"0=0000:6000000000000000 1=3FFE:8000000000000000",
		"",
	},
	{
		"unmasked overflow wraps",
		"D8C9",
		0x0377,
		"7FFE:FFFFFFFFFFFFFFFF 4000:8000000000000000",
		"",
		0xB088,
		0x0FFF,
		"0=1FFF:FFFFFFFFFFFFFFFF 1=4000:8000000000000000",
		"",
	},
	{
		"unmasked underflow wraps",
		"D8C9",
		0x036F,
		"0001:8000000000000000 3FFE:8000000000000000",
		"",
		0xB090,
		0x0FFF,
		"0=6000:8000000000000000 1=3FFE:8000000000000000",
		"",
	},
	{
		"fscale",
		"D9FD",
		0x037F,
		"4000:C000000000000000 4000:E000000000000000",
		"",
		0x3000,
		0x0FFF,
		"0=4003:C000000000000000 1=4000:E000000000000000",
		"",
	},
	{
		"fscale -inf",
		"D9FD",
		0x037F,
		"4000:C000000000000000 FFFF:8000000000000000",
		"",
		0x3000,
		0x9FFF,
		"0=0000:0000000000000000 1=FFFF:8000000000000000",
		"",
	},
	{
		"fscale 0 * 2^inf",
		"D9FD",
		0x037F,
		"0000:0000000000000000 7FFF:8000000000000000",
		"",
		0x3001,
		0xAFFF,
		"0=FFFF:C000000000000000 1=7FFF:8000000000000000",
		"",
	},
	{
		"fsincos order",
		"D9FB",
		0x037F,
		"0000:0000000000000000",
		"",
		0x3000,
		0x4FFF,
		"0=3FFF:8000000000000000 1=0000:0000000000000000",
		"",
	},
	{ "fldpi rounded down", "D9EB", 0x077F, "", "", 0x3800, 0x3FFF, "0=4000:C90FDAA22168C234", "" },
	{ "fldl2t rounded up", "D9E9", 0x0B7F, "", "", 0x3800, 0x3FFF, "0=4000:D49A784BCD1B8AFF", "" },
	{
		"fdecstp",
		"D9F6",
		0x037F,
		"3FFF:8000000000000000 4000:8000000000000000",
		"",
		0x2800,
		0x0FFF,
		"1=3FFF:8000000000000000 2=4000:8000000000000000",
		"",
	},
	{
		"fincstp keeps the tag",
		"D9F7",
		0x037F,
		"3FFF:8000000000000000 4000:8000000000000000",
		"",
		0x3800,
		0x0FFF,
		"0=4000:8000000000000000 7=3FFF:8000000000000000",
		"",
	},
	{
		"ffree st(1)",
		"DDC1",
		0x037F,
		"3FFF:8000000000000000 4000:8000000000000000",
		"",
		0x3000,
		0xCFFF,
		"0=3FFF:8000000000000000",
		"",
	},
	{ "fchs empty", "D9E0", 0x037F, "", "", 0x0041, 0xFFFE, "0=FFFF:C000000000000000", "" },
	{
		"frndint -0.5",
		"D9FC",
		0x037F,
		"BFFE:8000000000000000",
		"",
		0x3820,
		0x7FFF,
		"0=8000:0000000000000000",
		"",
	},
	{
		"fsqrt -1",
		"D9FA",
		0x037F,
		"BFFF:8000000000000000",
		"",
		0x3801,
		0xBFFF,
		"0=FFFF:C000000000000000",
		"",
	},
	{
		"fsqrt -0",
		"D9FA",
		0x037F,
		"8000:0000000000000000",
		"",
		0x3800,
		0x7FFF,
		"0=8000:0000000000000000",
		"",
	},
}

T("fpu_hardware_cases", function(expect)
	for _, row in HARDWARE do
		const name, code, control, before, operand = row[1], row[2], row[3], row[4], row[5]
		const cpu, mem = stubCpu("protected")
		const fpu = Fpu.new()
		loadStack(fpu, before, control)
		for index = 1, #operand, 2 do
			buffer.writeu8(
				mem,
				64 + (index - 1) / 2,
				tonumber(string.sub(operand, index, index + 1), 16)
			)
		end
		execute(
			fpu,
			cpu,
			tonumber(string.sub(code, 1, 2), 16),
			tonumber(string.sub(code, 3), 16),
			64
		)
		const registers = dumpStack(fpu)
		expect(
			fpu.status == row[6],
			string.format("%s: status=%04X want %04X", name, fpu.status, row[6])
		)
		expect(
			fpu:tagWord() == row[7],
			string.format("%s: tags=%04X want %04X", name, fpu:tagWord(), row[7])
		)
		expect(registers == row[8], string.format("%s: %s want %s", name, registers, row[8]))
		if row[9] ~= "" then
			const written = hexBytes(mem, 64, 10)
			expect(written == row[9], string.format("%s: wrote %s want %s", name, written, row[9]))
		end
	end
end)

-- FLD1 at CS:IP with a prior m32 operand, then FNSTENV in every layout
T("fpu_environment_layouts", function(expect)
	const IMAGES = {
		real16 = "7F030030FF0F7479D815902A0010",
		real32 = "7F03FFFF0030FFFFFF0FFFFF7479FFFFD8150000902AFFFF00100000",
		v8616 = "7F030030FF0F7479D815902A0010",
		v8632 = "7F03FFFF0030FFFFFF0FFFFF7479FFFFD8150000902AFFFF00100000",
		protected16 = "7F030030FF0F4456331250073412",
		protected32 = "7F03FFFF0030FFFFFF0FFFFF445600003312D805500700003412FFFF",
	}
	for _, mode in { "real", "v86", "protected" } do
		for _, width in { 16, 32 } do
			const name = mode .. width
			const cpu, mem = stubCpu(mode)
			const fpu = Fpu.new()
			fpu.control = 0x037F
			execute(fpu, cpu, 0xD9, 0xE8) -- FLD1
			execute(fpu, cpu, 0xD9, 0xE8)
			fpu.instCS, fpu.instIP, fpu.fop = 0x1233, 0x5644, 0x05D8
			fpu.dataDS, fpu.dataIP = 0x1234, 0x0750
			cpu.operand32 = width == 32
			const size = if width == 32 then 28 else 14
			execute(fpu, cpu, 0xD9, 0x32, 0) -- FNSTENV
			const got = hexBytes(mem, 0, size)
			expect(got == IMAGES[name], name .. " FNSTENV " .. got)
			-- a reloaded environment stores back as the same image
			-- (tags follow the register contents, so those have to match)
			const other = Fpu.new()
			loadStack(other, "3FFF:8000000000000000 3FFF:8000000000000000", 0x037F)
			execute(other, cpu, 0xD9, 0x22, 0) -- FLDENV
			execute(other, cpu, 0xD9, 0x32, 128)
			expect(hexBytes(mem, 128, size) == got, name .. " FLDENV " .. hexBytes(mem, 128, size))
			-- FNSAVE is the same image followed by ST0..ST7
			execute(other, cpu, 0xDD, 0x32, 256)
			expect(hexBytes(mem, 256, size) == got, name .. " FNSAVE")
			expect(other:tagWord() == 0xFFFF and other.control == 0x037F, name .. " FNSAVE resets")
			execute(fpu, cpu, 0xDD, 0x32, 256)
			const registers = hexBytes(mem, 256 + size, 20)
			expect(registers == string.rep("0000000000000080FF3F", 2), name .. " " .. registers)
			execute(other, cpu, 0xDD, 0x22, 256) -- FRSTOR
			expect(other.top == 6 and other:st(1) == 1, name .. " FRSTOR")
		end
	end
end)

-- an unmasked #IS, #IA, #Z or #D leaves operands, stack and memory alone
T("fpu_unmasked_preserves_operands", function(expect)
	const ONE, ZERO, SNAN =
		"3FFF:8000000000000000", "0000:0000000000000000", "7FFF:A000000000000000"
	const CASES = {
		{ "fdivp by zero", 0xDE, 0xF9, 0x037B, ZERO .. " " .. ONE },
		{ "fadd snan", 0xD8, 0xC1, 0x037E, SNAN .. " " .. ONE },
		{ "faddp empty", 0xDE, 0xC1, 0x037E, ONE },
		{ "fcompp nan", 0xDE, 0xD9, 0x037E, SNAN .. " " .. ONE },
		{ "fistp nan", 0xDB, 0x1A, 0x037E, SNAN },
		{ "fstp m32 snan", 0xD9, 0x1A, 0x037E, SNAN },
		{ "fstp m32 overflow", 0xD9, 0x1A, 0x0377, "7FFE:8000000000000000" },
		{ "fbstp nan", 0xDF, 0x32, 0x037E, SNAN },
		{ "fxtract zero", 0xD9, 0xF4, 0x037B, ZERO },
		{ "fld1 overflow", 0xD9, 0xE8, 0x037E, string.rep(ONE .. " ", 7) .. ONE },
	}
	for _, case in CASES do
		const cpu, mem = stubCpu("protected")
		const fpu = Fpu.new()
		loadStack(fpu, case[5], case[4])
		const before, top = dumpStack(fpu), fpu.top
		execute(fpu, cpu, case[2], case[3], 64)
		expect(dumpStack(fpu) == before and fpu.top == top, case[1] .. " changed the stack")
		expect(hexBytes(mem, 64, 10) == string.rep("00", 10), case[1] .. " wrote memory")
		expect(fpu.pendingMf and band(fpu.status, 0x8080) == 0x8080, case[1] .. " not pending")
		execute(fpu, cpu, 0xD9, 0x2A, 0) -- FLDCW waits for the pending exception
		expect(cpu.faults == 1, case[1] .. " FLDCW did not raise #MF")
		execute(fpu, cpu, 0xDF, 0xE0) -- FNSTSW AX does not
		expect(cpu.faults == 1 and cpu.ax == fpu.status, case[1] .. " FNSTSW")
	end
end)

-- 53-bit results used to be kept right-aligned; state restored from such a
-- snapshot must still compute
T("fpu_legacy_snapshot_registers", function(expect)
	const cpu = stubCpu("protected")
	const fpu = Fpu.new()
	fpu.top = 6
	fpu.rExp[6], fpu.rHi[6], fpu.rLo[6], fpu.tags[6] = 0x400A, 0x00180000, 0, 0 -- 1.5
	fpu.rExp[7], fpu.rHi[7], fpu.rLo[7], fpu.tags[7] = 0x3FFF, 0x80000000, 0, 0
	execute(fpu, cpu, 0xDE, 0xC1) -- FADDP
	expect(fpu:st(0) == 2.5, "legacy operand gave " .. fpu:st(0))
end)

return TESTS
