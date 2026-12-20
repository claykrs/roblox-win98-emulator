--!nonstrict
-- FastTests.lua -- the decoded-instruction cache agrees with the interpreter.
--
-- Two machines run the same random instruction stream, one through
-- core/Fast.lua and one through Cpu.executeStep, in different run lengths, and
-- must end every block with the same registers, flags, segments and memory.

local Memory = require("../core/Memory")
local Cpu = require("../core/Cpu")
local Machine = require("../core/Machine")

local CODE, SIZE = 0x10000, 0x400
local RAM = 0x200000

-- Opcodes worth drawing: everything Fast decodes plus a few it hands over.
local PLAIN, ESCAPED = {}, {}
local function add(list, first, last)
	for op = first, last or first do
		list[#list + 1] = op
	end
end
for group = 0, 0x38, 8 do
	add(PLAIN, group, group + 5)
end
add(PLAIN, 0x40, 0x5F)
add(PLAIN, 0x60, 0x61)
add(PLAIN, 0x66, 0x67)
add(PLAIN, 0x66, 0x67)
add(PLAIN, 0x68, 0x6B)
add(PLAIN, 0x70, 0x8B)
add(PLAIN, 0x90, 0x99)
add(PLAIN, 0x9C)
add(PLAIN, 0x9E, 0xB1)
add(PLAIN, 0xB8, 0xC3)
add(PLAIN, 0xC6, 0xC7)
add(PLAIN, 0xC9)
add(PLAIN, 0xD0, 0xD4)
add(PLAIN, 0xE0, 0xE3)
add(PLAIN, 0xE8, 0xE9)
add(PLAIN, 0xEB)
add(PLAIN, 0xF2, 0xF3)
add(PLAIN, 0xF5)
add(PLAIN, 0xF8, 0xF9)
add(PLAIN, 0xFC, 0xFE)
add(ESCAPED, 0x80, 0x9F)
add(ESCAPED, 0xA3, 0xA5)
add(ESCAPED, 0xAB, 0xAD)
add(ESCAPED, 0xAF)
add(ESCAPED, 0xB6, 0xB7)
add(ESCAPED, 0xBA, 0xBF)

local function build(slow)
	local m = Machine.new({ Memory = Memory, Cpu = Cpu }, {
		memorySize = RAM,
		cpu = { cpuLevel = "486" },
	})
	if slow then
		local step = m.cpu.executeStep
		m.cpu.executeStep = function(self)
			return step(self)
		end
	end
	m.booted = true
	return m
end

local function dump(m)
	local c = m.cpu
	local out = {
		("ip=%08X fl=%08X cs=%04X ss=%04X hlt=%s"):format(
			c.ip,
			c.flags,
			c.cs,
			c.ss,
			tostring(c.halted)
		),
	}
	for i = 0, 7 do
		out[#out + 1] = ("%08X"):format(buffer.readu32(c.regs, i * 4))
	end
	return table.concat(out, " ")
end

-- Replay a failed round one instruction at a time and name the first one that
-- differs (memory included).
local function explain(fast, slow, before, reseed): string
	for _, m in { fast, slow } do
		buffer.copy(m.mem.buf, 0, before)
		reseed(m)
	end
	for step = 1, 600 do
		local c = slow.cpu
		local at = c.segBase.cs + c.ip
		local bytes = {}
		for i = 0, 11 do
			bytes[#bytes + 1] = ("%02X"):format(slow.mem:read8(at + i))
		end
		local was = dump(slow)
		local okFast, errFast = pcall(fast.run, fast, 1)
		local okSlow, errSlow = pcall(slow.run, slow, 1)
		local a, b = dump(fast), dump(slow)
		local memory = buffer.tostring(fast.mem.buf) ~= buffer.tostring(slow.mem.buf)
		if a ~= b or memory or okFast ~= okSlow then
			return table.concat({
				("step %d: %s"):format(step, table.concat(bytes, " ")),
				"before      " .. was,
				"cache       " .. a .. " " .. tostring(errFast),
				"interpreter " .. b .. " " .. tostring(errSlow),
				if memory then "memory differs" else "",
			}, "\n      ")
		end
	end
	return "only differs in longer runs"
end

-- Every vector leads to a HLT: an IVT in real mode, 32-bit gates and flat
-- segments in protected mode.
local function seed(m, code, regs, protected, flags)
	local mem, cpu = m.mem, m.cpu
	cpu:reset()
	mem:copyFrom(CODE, code)
	mem:write8(0x600, 0xF4)
	if protected then
		mem:write32(0x808, 0x0000FFFF)
		mem:write32(0x80C, 0x00CF9B00)
		mem:write32(0x810, 0x0000007F) -- data stops at 512 KiB, which ends a wild REP
		mem:write32(0x814, 0x00C09300)
		for n = 0, 31 do
			mem:write32(0x1000 + n * 8, 0x00080600)
			mem:write32(0x1004 + n * 8, 0x00008E00)
		end
		cpu.gdtr = { base = 0x800, limit = 0x17 }
		cpu.idtr = { base = 0x1000, limit = 0xFF }
		cpu.cr0 = 0x11
		cpu:loadSeg("cs", 8)
		for _, name in { "ds", "es", "ss", "fs", "gs" } do
			cpu:loadSeg(name, 0x10)
		end
		cpu.ip = CODE
	else
		for n = 0, 255 do
			mem:write32(n * 4, 0x00000600)
		end
		cpu.cs, cpu.ss = CODE / 16, 0x3000
		cpu.ds, cpu.es, cpu.fs, cpu.gs = 0x4000, 0x5000, 0x4000, 0x5000
		cpu.ip = 0
	end
	for i = 0, 7 do
		buffer.writeu32(cpu.regs, i * 4, regs[i + 1])
	end
	cpu.flags = flags
	cpu.halted = false
end

local function fuzz(protected, rounds, seedValue)
	return function(expect)
		local state = seedValue
		local function draw(n)
			-- Park-Miller: the same stream under Lune and in CI
			state = state * 48271 % 2147483647
			return state // 7 % n
		end
		local fast, slow = build(false), build(true)
		local code = buffer.create(SIZE)
		local before = buffer.create(RAM)
		for round = 1, rounds do
			local at = 0
			while at < SIZE - 8 do
				if draw(6) == 0 then
					buffer.writeu8(code, at, 0x0F)
					buffer.writeu8(code, at + 1, ESCAPED[draw(#ESCAPED) + 1])
					at += 2
				else
					buffer.writeu8(code, at, PLAIN[draw(#PLAIN) + 1])
					at += 1
				end
				for _ = 1, draw(4) do
					-- mostly small displacements and immediates
					buffer.writeu8(code, at, if draw(3) == 0 then draw(8) else draw(256))
					at += 1
				end
			end
			local regs = {}
			for i = 1, 8 do
				local kind = draw(4)
				regs[i] = if kind == 0
					then draw(65536) * 65536 + draw(65536)
					elseif kind == 1 then draw(256)
					else 0x20000 + draw(0x8000)
			end
			regs[2] = draw(64) -- short REP counts
			regs[5] = if protected then 0x70000 else 0x8000
			local flags = 2 + draw(2) + draw(2) * 0x10 + draw(2) * 0x40 + draw(4) // 3 * 0x400
			local function reseed(m)
				seed(m, code, regs, protected, flags)
			end
			buffer.copy(before, 0, slow.mem.buf)
			reseed(fast)
			reseed(slow)
			local same, where = true, ""
			for _ = 1, 12 do
				local steps = 1 + draw(40)
				local okFast, errFast = pcall(fast.run, fast, steps)
				local okSlow, errSlow = pcall(slow.run, slow, steps)
				if not okFast or not okSlow then
					-- Encodings the core refuses outright must be refused alike.
					same = okFast == okSlow
					where = tostring(errFast) .. " / " .. tostring(errSlow)
					break
				end
				local a, b = dump(fast), dump(slow)
				if a ~= b then
					same, where = false, "\n      cache       " .. a .. "\n      interpreter " .. b
					break
				end
				if fast.cpu.halted then
					break
				end
			end
			if same and buffer.tostring(fast.mem.buf) ~= buffer.tostring(slow.mem.buf) then
				same, where = false, "memory"
			end
			expect(same, ("round %d: %s"):format(round, where))
			if not same then
				expect(false, explain(fast, slow, before, reseed))
				return
			end
		end
	end
end

return {
	{ name = "random 16-bit real mode", run = fuzz(false, 150, 20261) },
	{ name = "random 32-bit protected mode", run = fuzz(true, 150, 777) },
}
