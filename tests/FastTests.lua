--!nonstrict
-- FastTests.lua -- the decoded-instruction cache agrees with the interpreter.
--
-- Two machines run the same random instruction stream, one through
-- core/Fast.lua and one through Cpu.executeStep, in different run lengths, and
-- must end every block with the same registers, flags, segments and memory.

local Memory = require("../core/Memory")
local Cpu = require("../core/Cpu")
local Fpu = require("../core/Fpu")
local Mmx = require("../core/Mmx")
local Machine = require("../core/Machine")
local Pic = require("../core/Pic")
local Pit = require("../core/Pit")
local Ide = require("../core/Ide")
local Vga = require("../core/Vga")
local Cirrus = require("../core/Cirrus")

local CODE, SIZE = 0x10000, 0x400
local RAM = 0x200000
local PAGED_CODE = CODE + 0xE00 -- runs into the next page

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
add(PLAIN, 0x17)
add(PLAIN, 0x9A)
add(PLAIN, 0x9D)
add(PLAIN, 0xC8)
add(PLAIN, 0xCA, 0xCB)
add(PLAIN, 0xCD)
add(PLAIN, 0xCF)
add(PLAIN, 0xE4, 0xE7)
add(PLAIN, 0xEA)
add(PLAIN, 0xEC, 0xEF)
add(PLAIN, 0xF6, 0xF7)
add(PLAIN, 0xFB)
add(ESCAPED, 0x80, 0x9F)
add(ESCAPED, 0xA3, 0xA5)
add(ESCAPED, 0xAB, 0xAD)
add(ESCAPED, 0xAF)
add(ESCAPED, 0xB2)
add(ESCAPED, 0xB6, 0xB7)
add(ESCAPED, 0xBA, 0xBF)
-- x87 and MMX streams: mostly those, between enough integer code to move
-- addresses around.
local PLAIN_FPU, ESCAPED_FPU = {}, table.clone(Mmx.CODES)
for _ = 1, 4 do
	add(PLAIN_FPU, 0xD8, 0xDF)
end
add(PLAIN_FPU, 0x9B)
add(PLAIN_FPU, 0x40, 0x4F)
add(PLAIN_FPU, 0x88, 0x8B)
add(PLAIN_FPU, 0xB8, 0xBF)
table.insert(ESCAPED_FPU, 0xC7)

local function hex(text)
	local out = {}
	for byte in text:gmatch("%x%x") do
		out[#out + 1] = tonumber(byte, 16)
	end
	return out
end

local function build(slow, deps, hdd, video)
	local m = Machine.new(deps or { Memory = Memory, Cpu = Cpu }, {
		memorySize = RAM,
		cpu = { cpuLevel = "486" },
		hdd = hdd,
		video = video,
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
		("ds=%04X es=%04X fs=%04X gs=%04X cr2=%08X faults=%d"):format(
			c.ds,
			c.es,
			c.fs,
			c.gs,
			c.cr[2] or 0,
			c.pageFaults
		),
	}
	for i = 0, 7 do
		out[#out + 1] = ("%08X"):format(buffer.readu32(c.regs, i * 4))
	end
	local f = c.fpu
	if f then
		for _, name in
			{
				"top",
				"control",
				"status",
				"fop",
				"instIP",
				"instCS",
				"dataIP",
				"dataDS",
				"pendingMf",
			}
		do
			out[#out + 1] = ("%s=%s"):format(name, tostring(f[name]))
		end
		for i = 0, 7 do
			out[#out + 1] = ("%d:%d%04X%08X%08X"):format(
				f.tags[i],
				f.rSign[i],
				f.rExp[i],
				f.rHi[i],
				f.rLo[i]
			)
		end
	end
	return table.concat(out, " ")
end

-- Replay a failed round one instruction at a time and name the first one that
-- differs (memory included).
-- The first 256 KiB of video memory, the VGA latches and what the screen has to
-- redraw.
local function screen(m): string
	local rows = {}
	for _, rect in m.vga:consumeDirtyRects() do
		rows[#rows + 1] = ("%d,%d %dx%d"):format(rect.x, rect.y, rect.width, rect.height)
	end
	for plane = 0, 3 do
		rows[#rows + 1] = tostring(m.vga.latches[plane])
	end
	for plane = 1, 4 do
		rows[#rows + 1] = buffer.tostring(m.vga.planes[plane])
	end
	return buffer.readstring(m.vga.vbeFramebuffer, 0, 0x40000)
		.. buffer.tostring(m.vga.chain4)
		.. table.concat(rows, " ")
end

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

-- Map the page in CR2 to itself, writable, and restart the instruction.
local HANDLER = "50 53 0F20D3 C1EB0C 81FBFF010000 771B 89D8 C1E00C 0C07 3689049D00300000"
	.. "0F20D8 0F22D8 5B 58 83C404 CF F4"
-- Every other fault goes on one byte further, which keeps the stream alive.
local SKIP, SKIP_CODE = "FF0424 CF", "83C404 FF0424 CF"
-- The LDT of a 16-bit Windows program: code, data, stack, a short segment, one
-- that is not present and one that is read-only and not accessed yet.
local LDT = {
	{ 0x0000FFFF, 0x0000FB01 },
	{ 0x0000FFFF, 0x0000F302 },
	{ 0x0000FFFF, 0x0000F303 },
	{ 0x80002FFE, 0x0000F302 },
	{ 0x0000FFFF, 0x00007302 },
	{ 0x0000FFFF, 0x0000F002 },
}
local WIN16_SELECTORS = { 0x07, 0x0F, 0x17, 0x1F, 0x27, 0x2F, 0x1B, 0x23, 0 }
-- Paging for a seeded machine. `mode` is "ring 0", "ring 3", "win16" or "v86" and `pages`
-- gives the page table entries that are not a plain identity mapping.
local function pageIn(m, mode, pages)
	local mem, cpu = m.mem, m.cpu
	mem.a20 = true
	mem:write32(0x818, 0x0000007F) -- ring 3 code and data, 512 KiB each
	mem:write32(0x81C, 0x00C0FB00)
	mem:write32(0x820, 0x0000007F)
	mem:write32(0x824, 0x00C0F300)
	cpu.gdtr = { base = 0x800, limit = 0x27 }
	cpu.tr, cpu.trBase, cpu.trLimit, cpu.tr32 = 0x28, 0x1800, 0x67, true
	mem:write32(0x1804, 0x70000)
	mem:write32(0x1808, 0x10)
	for n = 0, 31 do
		local coded = n == 8 or (n >= 10 and n <= 13) or n == 17
		mem:write16(0x1000 + n * 8, if n == 14 then 0x620 elseif coded then 0x680 else 0x690)
	end
	for at, text in { [0x620] = HANDLER, [0x680] = SKIP_CODE, [0x690] = SKIP } do
		for i, byte in hex(text) do
			mem:write8(at + i - 1, byte)
		end
	end
	mem:write32(0x2000, 0x3007)
	for page = 0, 1023 do
		-- The tables, the handlers and their stack belong to ring 0.
		local own = page < 8 or page == 0x6F
		mem:write32(0x3000 + page * 4, pages[page] or page * 4096 + (if own then 3 else 7))
	end
	cpu.ip = PAGED_CODE
	if mode == "ring 3" then
		cpu:loadSeg("cs", 0x1B)
		for _, name in { "ds", "es", "ss", "fs", "gs" } do
			cpu:loadSeg(name, 0x23)
		end
	elseif mode == "win16" then
		cpu.ldtr, cpu.ldtrBase, cpu.ldtrLimit = 0x30, 0x900, #LDT * 8 - 1
		for i, descriptor in LDT do
			mem:write32(0x900 + i * 8 - 8, descriptor[1])
			mem:write32(0x900 + i * 8 - 4, descriptor[2])
		end
		cpu:loadSeg("cs", 0x07)
		cpu:loadSeg("ds", 0x0F)
		cpu:loadSeg("ss", 0x17)
		cpu:loadSeg("es", 0x1F)
		cpu:loadSeg("fs", 0x23)
		cpu:loadSeg("gs", 0)
		cpu.ip = PAGED_CODE - CODE
	elseif mode == "v86" then
		cpu.flags = bit32.bor(cpu.flags, 0x20000)
		cpu:loadSeg("cs", CODE / 16)
		cpu:loadSeg("ss", 0x3000)
		for i, name in { "ds", "es", "fs", "gs" } do
			cpu:loadSeg(name, 0x1800 + i * 0x800)
		end
		cpu.ip = PAGED_CODE - CODE
	end
	cpu.cr3 = 0x2000
	cpu.cr0 = 0x80000011
	cpu:flushTlb()
end

-- Every vector leads to a HLT: an IVT in real mode, 32-bit gates and flat
-- segments in protected mode.
local function seed(m, code, regs, protected, flags, paging)
	local mem, cpu = m.mem, m.cpu
	cpu:reset()
	mem:copyFrom(if paging then PAGED_CODE else CODE, code)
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

-- `mode` adds paging, with data pages that are absent, read-only, ring 0's,
-- swapped with their neighbour, already accessed or video memory, and runs the
-- stream there. `card` ("bochs" or "cirrus") puts the A0000 window there, set up
-- at random: planar with any write mode, mode X, odd/even or a Cirrus bank.
local function fuzz(protected, rounds, seedValue, float, mode, card)
	return function(expect)
		local state = seedValue
		local function draw(n)
			-- Park-Miller: the same stream under Lune and in CI
			state = state * 48271 % 2147483647
			return state // 7 % n
		end
		local deps = {
			Memory = Memory,
			Cpu = Cpu,
			Fpu = if float then Fpu else nil,
			Vga = if mode then Vga else nil,
			Cirrus = if card == "cirrus" then Cirrus else nil,
		}
		local fast, slow = build(false, deps, nil, card), build(true, deps, nil, card)
		-- V86 code gets the mode 13h window, the rest the linear framebuffer.
		local videoBase = if mode == "v86" or card then 0xA0000 else Vga.FRAMEBUFFER_BASE
		for _, m in if mode then { fast, slow } else {} do
			if mode == "v86" then
				m.vga:setMode(0x13)
			elseif not card then
				m.vga:setVbeMode(640, 480, 8, true)
			end
		end
		local function randomWindow()
			local mode13 = draw(3) == 0
			local ports = {
				{ 0x3C4, 2, if draw(2) == 0 then 15 else draw(16) },
				{ 0x3C4, 4, if draw(5) == 0 then 0x02 else 0x06 },
				{ 0x3C4, 7, if card == "cirrus" and draw(2) == 0 then 1 else 0 },
				{ 0x3D4, 0x0D, if draw(4) == 0 then draw(256) else 0 },
				{ 0x3D4, 0x18, if draw(6) == 0 then draw(256) else 0xFF },
				{ 0x3CE, 9, draw(8) },
				{ 0x3CE, 10, draw(8) },
				{ 0x3CE, 11, if draw(3) == 0 then draw(64) else draw(2) * 33 },
				{
					0x3CE,
					5,
					(if mode13 then 0x40 else 0) + (if draw(5) == 0 then 8 else 0) + draw(4),
				},
			}
			for index = 0, 4 do
				ports[#ports + 1] = { 0x3CE, index, if draw(2) == 0 then 0 else draw(32) }
			end
			ports[#ports + 1] = { 0x3CE, 8, if draw(2) == 0 then 0xFF else draw(256) }
			local latches = {}
			for plane = 0, 3 do
				latches[plane] = draw(256)
			end
			for _, m in { fast, slow } do
				m.vga:setMode(if mode13 then 0x13 else 0x12)
				for _, port in ports do
					if card == "cirrus" or port[1] ~= 0x3CE or port[2] <= 8 then
						m.vga:out8(port[1], port[2])
						m.vga:out8(port[1] + 1, port[3])
					end
				end
				for plane = 0, 3 do
					m.vga.latches[plane] = latches[plane]
				end
			end
		end
		local plain = if float then PLAIN_FPU else PLAIN
		local escaped = if float then ESCAPED_FPU else ESCAPED
		local code = buffer.create(SIZE)
		local before = buffer.create(RAM)
		for round = 1, rounds do
			local at = 0
			while at < SIZE - 8 do
				if draw(if float then 3 else 6) == 0 then
					buffer.writeu8(code, at, 0x0F)
					buffer.writeu8(code, at + 1, escaped[draw(#escaped) + 1])
					at += 2
				else
					buffer.writeu8(code, at, plain[draw(#plain) + 1])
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
					elseif mode then 0x20000 + draw(9) * 4096 + 4090 + draw(8) -- near page ends
					else 0x20000 + draw(0x8000)
			end
			if mode == "win16" then
				for _ = 1, 3 do
					regs[1 + draw(8)] = WIN16_SELECTORS[1 + draw(#WIN16_SELECTORS)]
				end
			end
			regs[2] = draw(64) -- short REP counts
			regs[5] = if mode == "ring 3"
				then 0x60006
				elseif mode == "win16" then 0x8006
				elseif protected then 0x70000
				else 0x8000
			local flags = 2 + draw(2) + draw(2) * 0x10 + draw(2) * 0x40 + draw(4) // 3 * 0x400
			local pages = {}
			if mode then
				if mode ~= "ring 0" and draw(2) == 0 then
					flags += 0x3000 -- IOPL 3
				end
				local function vary(first, last)
					for page = first, last do
						local kind = draw(8)
						pages[page] = if kind == 0
							then 0
							elseif kind == 1 then page * 4096 + 5
							elseif kind == 2 then bit32.bxor(page, 1) * 4096 + 7
							elseif kind == 3 then page * 4096 + 0x67
							elseif kind == 4 then page * 4096 + 3
							elseif kind == 5 and page >= 0x20 then videoBase
								+ (page - 0x20) % 16 * 4096
								+ 7
							else nil
					end
				end
				vary(0x11, 0x11)
				vary(0x20, 0x39)
				vary(0x5E, 0x61)
			end
			local function reseed(m)
				seed(m, code, regs, protected, flags, mode ~= nil)
				if mode then
					pageIn(m, mode, pages)
				end
			end
			buffer.copy(before, 0, slow.mem.buf)
			reseed(fast)
			reseed(slow)
			local same, where = true, ""
			if card then
				randomWindow()
			end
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
			if same and mode and screen(fast) ~= screen(slow) then
				same, where = false, "video memory"
			end
			expect(same, ("round %d: %s"):format(round, where))
			if not same then
				expect(false, explain(fast, slow, before, reseed))
				return
			end
		end
	end
end

-- One small program per cached path: the cache and the interpreter run it in
-- chunks of every length up to 7 and must agree after each chunk (registers,
-- flags, segments, TSC, memory). `slowMax` bounds the instructions the cache
-- left to the interpreter, so a path that silently fell back fails too.
local function program(spec)
	return function(expect)
		local deps = {
			Memory = Memory,
			Cpu = Cpu,
			Fpu = if spec.float then Fpu else nil,
			Pic = if spec.irq then Pic else nil,
			Ide = if spec.disk then Ide else nil,
			Vga = if spec.video then Vga else nil,
			Cirrus = if spec.video == "cirrus" then Cirrus else nil,
		}
		local code = buffer.create(SIZE)
		buffer.fill(code, 0, 0xF4)
		for at, text in spec.code do
			for i, byte in hex(text) do
				buffer.writeu8(code, at + i - 1, byte)
			end
		end
		local regs =
			{ 0x11, 0x22, 0x33, 0x44, if spec.protected then 0x70000 else 0x8000, 0x55, 0x66, 0x77 }
		for _, chunk in { 1, 2, 3, 4, 5, 6, 7, 400 } do
			local machines = {}
			for i, slow in { false, true } do
				local m = build(slow, deps, if spec.disk then spec.disk() else nil, spec.video)
				seed(m, code, regs, spec.protected, spec.flags or 2)
				if spec.setup then
					spec.setup(m)
				end
				machines[i] = m
			end
			local fast, slow = machines[1], machines[2]
			local same, where = true, ""
			for _ = 1, 400 // chunk do
				fast:run(chunk)
				slow:run(chunk)
				local a = dump(fast) .. (" tsc=%d irq=%d"):format(fast.cpu.tsc, fast.irqCount or 0)
				local b = dump(slow) .. (" tsc=%d irq=%d"):format(slow.cpu.tsc, slow.irqCount or 0)
				if a ~= b then
					same, where = false, "\n      cache       " .. a .. "\n      interpreter " .. b
					break
				end
				if buffer.tostring(fast.mem.buf) ~= buffer.tostring(slow.mem.buf) then
					same, where = false, "memory"
					break
				end
				if fast.cpu.halted then
					break
				end
			end
			expect(same, ("chunk %d: %s"):format(chunk, where))
			expect(fast.cpu.halted, ("chunk %d: did not reach HLT"):format(chunk))
			if spec.check then
				spec.check(expect, fast, slow)
			end
			local ran = fast.cpu.fastStats().slow
			expect(
				ran <= spec.slowMax,
				("chunk %d: %d instructions left to the interpreter"):format(chunk, ran)
			)
			if not same then
				return
			end
		end
	end
end

local REAL_DS = 0x40000 -- DS = 4000h in real mode
local function far(m, at, offset, selector)
	m.mem:write16(at, offset)
	m.mem:write16(at + 2, selector)
end
local function vector(m, n, offset)
	far(m, n * 4, offset, CODE / 16)
end
local function pendingTimer(m)
	m.pic.master.imr = 0
	m.pic:raise(0)
	vector(m, 8, 0x80)
end

-- A disk whose bytes tell their sector and place, and a READ SECTORS from sector 1.
local function disk()
	local image = buffer.create(2048 * 512)
	for i = 0, 32 * 512 - 1 do
		buffer.writeu8(image, i, (i * 7 + i // 512 * 31) % 256)
	end
	return image
end
local function readSectors(m, count)
	for i, value in { count, 1, 0, 0, 0xE0, 0x20 } do
		m.ide:out8(0x1F1 + i, value)
	end
end
-- Reads sectors 1 and 2 to ES:DI, then writes sector 3 from 2 bytes further on (`skip`).
local function sectorCopy(di, skip, slowMax)
	return program({
		disk = disk,
		setup = function(m)
			readSectors(m, 2)
		end,
		code = {
			[0x00] = "BA F0 01 B9 00 02 BF" .. ("%02X%02X"):format(di % 256, di // 256),
			[0x09] = "F3 6D", -- rep insw
			[0x0B] = "BA F2 01 B0 01 EE B0 03 42 EE 30 C0 42 EE 42 EE", -- one sector, LBA 3
			[0x1B] = "42 B0 E0 EE 42 B0 30 EE", -- WRITE SECTORS
			[0x23] = "BA F0 01 B9 80 00 BE" .. ("%02X%02X"):format((di + skip) % 256, di // 256),
			[0x2C] = "1E 06 1F 66 F3 6F F4", -- ds = es; rep outsd
		},
		check = function(expect, m)
			local image = m.ide.master.image
			local ram = buffer.readstring(m.mem.buf, 0x50000 + di, 1024)
			expect(ram == buffer.readstring(image, 512, 1024), "two sectors read")
			expect(
				buffer.readstring(image, 3 * 512, 512) == string.sub(ram, skip + 1, skip + 512),
				"one sector written"
			)
		end,
		slowMax = slowMax,
	})
end
-- Identity paging for the first 2 MiB, tables at 60000h and 61000h.
local function paged(m, pages)
	m.mem:write32(0x60000, 0x61007)
	for n = 0, 511 do
		m.mem:write32(0x61000 + n * 4, pages[n] or n * 0x1000 + 7)
	end
	m.mem.a20 = true
	m.cpu.cr3 = 0x60000
	m.cpu.cr0 = 0x80000011
end

-- Pages 40h to 4Fh are the start of the linear framebuffer, in 640x480 with 256
-- colours.
local function videoPages(m)
	local base = Vga.FRAMEBUFFER_BASE
	if m.cirrus then
		m.cpu.io.out32(0xCF8, 0x80001010)
		m.cpu.io.out32(0xCFC, 0xFC000000)
		base = m.cirrusBar0
	else
		m.vga:setVbeMode(640, 480, 8, true)
	end
	local pages = {}
	for n = 0, 15 do
		pages[0x40 + n] = base + n * 4096 + 7
	end
	paged(m, pages)
	m.vga:consumeDirtyRects()
end
local VIDEO_CODE = {
	-- 1200h bytes from 20000h to an address where dwords cross a page
	[0x00] = "BE 00 00 02 00 BF EE 0F 04 00 B9 80 04 00 00 F3 A5",
	-- fill 301h bytes, 100h words and 100h dwords
	[0x11] = "B8 AB AB AB AB BF 00 21 04 00 B9 01 03 00 00 F3 AA",
	[0x22] = "B8 78 56 34 12 B9 00 01 00 00 F3 66 AB B9 00 01 00 00 F3 AB",
	-- scroll: 800h bytes down inside video memory, then a copy onto its own tail
	[0x36] = "BE 80 12 04 00 BF 00 10 04 00 B9 00 02 00 00 F3 A5",
	[0x47] = "BE 00 10 04 00 BF 02 10 04 00 B9 40 00 00 00 F3 A5",
	-- read back, single stores and loads of each size, and one across pages
	[0x58] = "BE EE 0F 04 00 BF 00 40 02 00 B9 04 00 00 00 F3 A5",
	[0x69] = "A2 01 30 04 00 66 A3 03 30 04 00 A3 07 30 04 00",
	[0x79] = "8A 1D 01 30 04 00 66 8B 15 03 30 04 00 8B 2D 07 30 04 00",
	[0x8C] = "A3 FE 3F 04 00 8B 3D FE 3F 04 00 88 1D 32 7F 04 00 F4",
}

-- A real-mode program on the A0000 window: `registers` are port, index and value.
-- `slowMax` 2 is the first instruction and HLT.
local function windowProgram(card, mode, registers, check)
	return program({
		video = card,
		setup = function(m)
			m.mem.a20 = true
			m.vga:setMode(mode)
			m.cpu.es = 0xA000
			for n = 0, 0xFFF do
				m.mem:write8(REAL_DS + n, n * 7 % 251)
			end
			for n = 0, 0x3FF do
				for plane = 1, 4 do
					buffer.writeu8(m.vga.planes[plane], n, (n * 5 + plane * 31) % 256)
				end
			end
			for _, register in registers do
				m.vga:out8(register[1], register[2])
				m.vga:out8(register[1] + 1, register[3])
			end
			m.vga:consumeDirtyRects()
		end,
		code = {
			[0x00] = "BE 00 00 BF 3D 11 B9 00 01 FC F3 66 A5", -- 400h bytes from RAM
			[0x0D] = "B0 5A BF F0 7F B9 20 00 F3 AA", -- across the middle of the window
			[0x17] = "B8 34 12 BF 00 20 B9 40 00 F3 AB", -- words of two different bytes
			[0x22] = "1E 06 1F BE 50 00 BF 00 00 B9 00 02 F3 A4", -- scroll by bytes,
			[0x30] = "BE 00 01 BF 00 30 B9 40 00 F3 A5", -- by words
			[0x3B] = "BE 00 00 BF 03 00 B9 20 00 F3 A4", -- and onto its own tail
			[0x46] = "1F 1E 1E 07 90 90 90 90", -- es = ds = RAM
			[0x4E] = "B8 00 A0 8E D8 BE 10 00 BF 00 08 B9 40 00 F3 A5", -- 80h bytes to RAM
			[0x5E] = "8E C0 1F 26 88 05 26 A2 01 20 26 A3 03 20 26 66 A3 07 20", -- single stores
			[0x71] = "26 8A 1E 02 20 26 8B 16 05 20 26 66 8B 2E 09 20", -- and loads
			[0x81] = "BA CE 03 B8 08 0F EF 26 86 1E 11 20 B0 04 EE 42 EC F4", -- registers
		},
		check = function(expect, fast, slow)
			expect(screen(fast) == screen(slow), "video memory, latches and dirty rectangles")
			check(expect, fast.vga)
		end,
		slowMax = 6, -- also the segment loads
	})
end

-- One instruction faults on page 22h (read-only, also for ring 0) or 23h (absent).
-- `flags` is what the handler finds in its frame, `cr2` the address.
local function faulting(code, flags, cr2)
	return program({
		protected = true,
		code = { [0] = code },
		setup = function(m)
			paged(m, { [0x22] = 0x22005, [0x23] = 0 })
			m.cpu.cr0 = 0x80010011
		end,
		check = function(expect, m)
			local frame = buffer.readu32(m.cpu.regs, 16)
			local found = m.mem:read32(frame + 12)
			expect(found == flags, ("flags %X in the frame"):format(found))
			expect(m.cpu.cr[2] == cr2, ("CR2 is %X"):format(m.cpu.cr[2]))
		end,
		slowMax = 2,
	})
end

-- ESP0 = 60000h for interrupts out of ring 3 and V86 mode.
local function ringStack(m)
	local cpu = m.cpu
	cpu.tr, cpu.trBase, cpu.trLimit, cpu.tr32 = 0x20, 0x1800, 0x67, true
	m.mem:write32(0x1804, 0x60000)
	m.mem:write32(0x1808, 0x10)
end
local function gate(m, n, offset, access)
	m.mem:write32(0x1000 + n * 8, 0x80000 + offset)
	m.mem:write32(0x1004 + n * 8, bit32.bor(CODE, access * 256))
end
-- An instruction that loads EAX with the dword at `at` of its `tail` starts on the last
-- byte of a page (`first`). A loop runs it three times and counts that dword up, then
-- the second page moves from 35h to 36h and the loop runs again. Page 11h, which
-- follows the first one in RAM, holds HLTs.
local function crossing(first, tail, at, slowMax)
	return program({
		protected = true,
		setup = function(m)
			paged(m, { [0x11] = 0x35007 })
			m.mem:write8(0x10FFF, first)
			m.mem:write32(0x20000, 1)
			for i = 0, 63 do
				m.mem:write8(0x11000 + i, 0xF4)
			end
			local after = #hex(tail)
			local loop = hex(
				("03 D8 FF 05 %02X 10 01 00 49 0F 85"):format(at) -- add ebx,eax; inc [tail]; dec ecx; jnz
			)
			for page, high in { [0x35000] = 0x11, [0x36000] = 0x22 } do
				for i, byte in hex(tail) do
					m.mem:write8(page + i - 1, byte)
				end
				m.mem:write8(page + at + 3, high)
				for i, byte in loop do
					m.mem:write8(page + after + i - 1, byte)
				end
				local place = after + #loop
				m.mem:write32(page + place, bit32.band(-1 - (place + 4), 0xFFFFFFFF))
				m.mem:write8(page + place + 4, 0xE9) -- jmp 0F
				m.mem:write32(page + place + 5, bit32.band(0x0F - (0x1000 + place + 9), 0xFFFFFFFF))
			end
		end,
		code = {
			[0x00] = "BA 02 00 00 00 B9 03 00 00 00 E9 F0 0F 00 00",
			[0x0F] = "4A 74 12", -- dec edx; jz 24
			[0x12] = "C7 05 44 10 06 00 07 60 03 00", -- page 11h moves to 36h
			[0x1C] = "0F 20 D8 0F 22 D8 EB E1", -- mov cr3, cr3; jmp 05
			[0x24] = "F4",
		},
		check = function(expect, m)
			local found = buffer.readu32(m.cpu.regs, 12)
			expect(found == 0x44 + 3 * 0x33000000 + 12, ("EBX is %X"):format(found))
		end,
		slowMax = slowMax,
	})
end
-- Continue at the start of the code in a 16-bit segment, selector 18h + 8 * n with
-- the n-th limit.
local function shortSegments(m, limits, n)
	for i, limit in limits do
		m.mem:write32(0x810 + i * 8, limit)
		m.mem:write32(0x814 + i * 8, 0x00009B00)
		m.mem:write16(0x812 + i * 8, CODE)
		m.mem:write8(0x814 + i * 8, CODE / 0x10000)
	end
	m.cpu.gdtr = { base = 0x800, limit = 0x17 + 8 * #limits }
	m.cpu:loadSeg("cs", 0x10 + 8 * n)
	m.cpu.ip = 0
end
-- Continue at the start of the code in V86 mode.
local function virtual86(m, flags)
	local cpu = m.cpu
	cpu.flags = flags
	cpu:loadSeg("cs", CODE / 16)
	for _, name in { "ds", "es", "fs", "gs" } do
		cpu:loadSeg(name, REAL_DS / 16)
	end
	cpu:loadSeg("ss", 0x3000)
	cpu.ip = 0
	buffer.writeu32(cpu.regs, 16, 0x8000)
end

-- A program loads the timer, runs NOPs, reads the count and spins until IRQ0, all
-- in one run(): the count must be exact although no device pass is due, and the
-- interrupt on time although passes are far apart.
local function timerOnTime(slow)
	return function(expect)
		local COUNT, NOPS = 3000, 300
		local code = buffer.create(SIZE)
		buffer.fill(code, 0, 0x90)
		local function put(at, text)
			for i, byte in hex(text) do
				buffer.writeu8(code, at + i - 1, byte)
			end
		end
		put(0, "B0 34 E6 43 B0 B8 E6 40 B0 0B E6 40") -- channel 0, mode 2, 0BB8h
		put(12, "0F 31 66 A3 00 01") -- rdtsc; mov [100h],eax
		local at = 18 + NOPS
		put(at, "B0 00 E6 43 E4 40 A2 04 01 E4 40 A2 05 01") -- latch, [104h] = count
		put(at + 14, "FB 40 EB FD") -- sti; spin
		put(SIZE - 16, "0F 31 66 A3 08 01 F4") -- IRQ0: rdtsc; mov [108h],eax; hlt
		local m = build(slow, { Memory = Memory, Cpu = Cpu, Pic = Pic, Pit = Pit })
		seed(m, code, { 0, 0, 0, 0, 0x8000, 0, 0, 0 }, false, 2)
		vector(m, 8, SIZE - 16)
		m.pic.master.imr = 0
		m:run(20000)
		expect(m.irqCount == 1, "one interrupt, got " .. m.irqCount)
		local start = m.mem:read32(REAL_DS + 0x100)
		local count = m.mem:read16(REAL_DS + 0x104)
		local wanted = COUNT - (NOPS + 4) / m.timerDivisor
		expect(math.abs(count - wanted) <= 2, ("count %d, not %d"):format(count, wanted))
		local late = m.mem:read32(REAL_DS + 0x108) - start - COUNT * m.timerDivisor
		expect(late >= -4 and late <= 36, ("interrupt %d steps late"):format(late))
	end
end

return {
	{ name = "timer count and IRQ0 between device passes, cache", run = timerOnTime(false) },
	{ name = "timer count and IRQ0 between device passes, interpreter", run = timerOnTime(true) },
	{
		name = "cache: protected-mode far calls, returns, IRET and a changed descriptor",
		run = program({
			protected = true,
			code = {
				[0x00] = "B9 05 00 00 00", -- mov ecx,5
				[0x05] = "9A 40 00 00 00 18 00", -- call 18:40
				[0x0C] = "FF 1D 00 00 02 00", -- call far [20000h]
				[0x12] = "9C 0E 68 1A 00 01 00 CF", -- pushfd; push cs; push 1001Ah; iretd
				[0x1A] = "EA 21 00 01 00 08 00", -- jmp 8:10021
				[0x21] = "E2 E2", -- loop 05
				[0x23] = "FE 05 1A 08 00 00", -- inc byte [81Ah]: base + 1
				[0x29] = "9A 3F 00 00 00 18 00", -- call 18:3F, the same code
				[0x30] = "F4",
				[0x40] = "43 CB", -- inc ebx; retf
				[0x48] = "42 CA 04 00", -- inc edx; retf 4
			},
			setup = function(m)
				m.mem:write32(0x818, 0x0000FFFF)
				m.mem:write32(0x81C, 0x00CF9B01)
				m.cpu.gdtr = { base = 0x800, limit = 0x1F }
				m.mem:write32(0x20000, 0x48)
				m.mem:write16(0x20004, 0x18)
			end,
			check = function(expect, m)
				expect(buffer.readu32(m.cpu.regs, 12) == 0x44 + 6, "six calls to 18:40")
				expect(buffer.readu32(m.cpu.regs, 8) == 0x33 + 5, "five calls to 18:48")
			end,
			slowMax = 4, -- CS = 18 and 8 seen first, the changed descriptor, HLT
		}),
	},
	{
		name = "cache: V86 far calls, returns and IRET at IOPL 3",
		run = program({
			protected = true,
			code = {
				[0x00] = "9A 20 00 00 10", -- call 1000:0020
				[0x05] = "FF 1E 40 00", -- call far [40h]
				[0x09] = "9C 0E 68 0F 00 CF", -- pushf; push cs; push 0Fh; iret
				[0x0F] = "66 9A 30 00 00 00 00 10", -- call far 1000:00000030 (o32)
				[0x17] = "EA 1C 00 00 10", -- jmp 1000:001C
				[0x1C] = "F4", -- #GP: ring 0 halts at 600h
				[0x20] = "43 CB",
				[0x28] = "42 CA 02 00",
				[0x30] = "41 66 CB",
			},
			setup = function(m)
				far(m, REAL_DS + 0x40, 0x28, 0x1000)
				ringStack(m)
				virtual86(m, 0x23002)
			end,
			check = function(expect, m)
				expect(m.mem:read32(0x60000 - 36) == 0x1C, "the V86 HLT trapped")
			end,
			slowMax = 2,
		}),
	},
	{
		-- Ring 3 calls ring 0 by INT 10h and 12h (which returns by RETF); INT 11h and
		-- CLI raise #GP, whose handler adds up the error codes in EBP and skips them.
		name = "cache: interrupts, faults and returns between ring 3 and ring 0",
		run = program({
			protected = true,
			code = {
				[0x00] = "6A 23 68 00 80 06 00 6A 02 6A 1B 68 20 00 01 00 CF", -- iretd to 1B:10020
				[0x20] = "B9 08 00 00 00 CD 10 9C CD 11 FA 58 CD 12 49 75 F4 CD 13",
				[0x80] = "43 CF", -- INT 10h: inc ebx; iretd
				[0x90] = "87 14 24 01 D5 85 D2 5A 74 03 FF 04 24 FF 04 24 CF", -- #GP
				[0xB0] = "58 5E 83 C4 04 56 50 CB", -- INT 12h: drop EFLAGS; retf
				[0xE0] = "F4", -- INT 13h
			},
			setup = function(m)
				ringStack(m)
				m.mem:write32(0x818, 0x0000FFFF)
				m.mem:write32(0x81C, 0x00CFFB00)
				m.mem:write32(0x820, 0x0000FFFF)
				m.mem:write32(0x824, 0x00CFF300)
				m.cpu.gdtr = { base = 0x800, limit = 0x27 }
				gate(m, 0x10, 0x80, 0xEE)
				gate(m, 0x11, 0x90, 0x8E)
				gate(m, 0x12, 0xB0, 0xEF)
				gate(m, 0x13, 0xE0, 0xEE)
				gate(m, 13, 0x90, 0x8E)
			end,
			check = function(expect, m)
				expect(buffer.readu32(m.cpu.regs, 12) == 0x44 + 8, "INT 10h ran 8 times")
				expect(buffer.readu32(m.cpu.regs, 20) == 0x55 + 8 * 0x8A, "#GP error codes")
				expect(m.cpu.intCounts[13] == 16, "two #GP per pass")
			end,
			slowMax = 6, -- first IRETD, INT 10h, RETF; HLT
		}),
	},
	{
		-- Every instruction but the JMP traps; the handlers skip two bytes.
		name = "cache: V86 code below IOPL 3 traps to its monitor",
		run = program({
			protected = true,
			code = {
				[0x00] = "B9 34 12 CD 21 9C 90 FA 90 63 C0 FB 90 9D 90 CF 90 EB F0",
				[0x40] = "83 C4 04 43 83 FB 62 74 05 83 04 24 02 CF F4", -- #GP: 30 times
				[0x60] = "42 83 04 24 02 CF", -- #UD: inc edx
			},
			setup = function(m)
				ringStack(m)
				gate(m, 13, 0x40, 0x8E)
				gate(m, 6, 0x60, 0x8E)
				virtual86(m, 0x20202)
			end,
			check = function(expect, m)
				expect(buffer.readu32(m.cpu.regs, 8) == 0x33 + 5, "five ARPL traps")
				expect(m.mem:read32(0x60000 - 36) == 0x0F, "the last trap was IRET")
			end,
			slowMax = 3,
		}),
	},
	{
		-- mov eax, imm32. The interpreter runs the first instruction, HLT and this one
		-- once per place of its second page, to translate it.
		name = "cache: an instruction across two pages",
		run = crossing(0xB8, "01 00 00 00", 0, 4),
	},
	{
		-- The same with a prefix, so that the bytes to compare fill more than a dword.
		name = "cache: a prefixed instruction across two pages",
		run = crossing(0x3E, "B8 01 00 00 00", 1, 4),
	},
	{
		-- imul eax, [20000h], imm32: nine bytes of it are on the second page, more than
		-- the cache compares, so it is decoded each time.
		name = "cache: a long instruction across two pages",
		run = crossing(0x69, "05 00 00 02 00 01 00 00 00", 5, 4),
	},
	{
		-- The loop's last byte is the segment's last one.
		name = "cache: a loop at the end of a segment",
		run = program({
			protected = true,
			setup = function(m)
				shortSegments(m, { 0x25 }, 1)
			end,
			code = {
				[0x00] = "B9 14 00 31 DB EB 19", -- mov cx, 20; xor bx, bx; jmp 20
				[0x07] = "F4",
				[0x20] = "43 49 75 FC EB E1", -- inc bx; dec cx; jnz 20; jmp 07
			},
			check = function(expect, m)
				expect(buffer.readu16(m.cpu.regs, 12) == 20, "twenty rounds")
			end,
			slowMax = 2,
		}),
	},
	{
		-- mov ax, 1234 at 30h runs twice where it fits, then in a segment that ends
		-- one byte before it does.
		name = "cache: an instruction that sticks out of its segment",
		run = program({
			protected = true,
			setup = function(m)
				shortSegments(m, { 0x31, 0x36 }, 2)
			end,
			code = {
				[0x00] = "BA 03 00 EB 0B", -- mov dx, 3; jmp 10
				[0x10] = "4A 74 05 EA 30 00 20 00", -- dec dx; jz 18; jmp 20:30
				[0x18] = "EA 30 00 18 00", -- jmp 18:30
				[0x30] = "B8 34 12 EB DB", -- mov ax, 1234; jmp 10
			},
			check = function(expect, m)
				local frame = buffer.readu32(m.cpu.regs, 16)
				expect(m.mem:read32(frame + 4) == 0x30, "#GP at 30h")
				expect(m.mem:read16(frame + 8) == 0x18, "in the short segment")
			end,
			slowMax = 5,
		}),
	},
	{
		name = "cache: ports the I/O bitmap opens to V86 code",
		run = program({
			protected = true,
			irq = true,
			setup = function(m)
				ringStack(m)
				m.cpu.trLimit = 0x70
				m.mem:write16(0x1866, 0x68)
				for n = 0x68, 0x70 do
					m.mem:write8(0x1800 + n, 0xFF)
				end
				m.mem:write8(0x186C, 0xFD) -- port 21h
				virtual86(m, 0x20002)
			end,
			code = {
				[0x00] = "B9 05 00 88 C8 E6 21 E4 21 00 C3 49 75 F5", -- write 21h, read it, add up
				[0x0E] = "E6 22", -- #GP, whose handler halts
			},
			check = function(expect, m)
				expect(buffer.readu8(m.cpu.regs, 12) == 0x44 + 15, "five values came back")
				expect(m.mem:read32(0x60000 - 36) == 0x0E, "port 22h trapped")
			end,
			slowMax = 3, -- the first instruction, the trap and HLT
		}),
	},
	{
		name = "cache: LAR, LSL, LAHF, SAHF, MOV CRn and LIDT",
		run = program({
			protected = true,
			code = {
				[0x00] = "B9 06 00 00 00 B8 08 00 00 00 0F 02 D8 0F 03 D0", -- lar ebx; lsl edx
				[0x10] = "66 0F 02 F0 B8 40 00 00 00 0F 03 F8 9F 50 66 B8", -- past the GDT: ZF = 0
				[0x20] = "10 00 66 0F 03 E8 B4 D5 9E 9C 0F 20 C0 0F 20 D8",
				[0x30] = "0F 22 D8 0F 01 1D 00 00 02 00 E2 C9 F4", -- mov cr3,eax; lidt; loop
			},
			setup = function(m)
				paged(m, {})
				m.mem:write16(0x20000, 0xFF)
				m.mem:write32(0x20002, 0x1000)
			end,
			check = function(expect, m)
				expect(buffer.readu32(m.cpu.regs, 12) == 0xC09B00, "LAR of the code segment")
				expect(buffer.readu32(m.cpu.regs, 8) == 0xFFFFFFFF, "LSL of the code segment")
				expect(m.cpu.idtr.base == 0x1000 and m.cpu.idtr.limit == 0xFF, "IDTR")
			end,
			slowMax = 2, -- the first fetch through the new page tables, HLT
		}),
	},
	{
		-- 62000h is the page table of 400000h, then plain data, then the table again.
		name = "cache: a page table that became data is stored to directly",
		run = program({
			protected = true,
			setup = function(m)
				paged(m, {})
				m.mem:write32(0x60004, 0x62007)
				m.mem:write32(0x62000, 0x20007)
				m.mem:write32(0x20000, 0x1111)
				m.mem:write32(0x21000, 0x2222)
				m.mem:write32(0x810, 0x0000FFFF)
				m.mem:write32(0x814, 0x00CF9300)
				m.cpu:loadSeg("ds", 0x10)
			end,
			code = {
				[0x00] = "8B 1D 00 00 40 00 0F 20 D8 0F 22 D8", -- mov ebx,[400000h]; reload cr3
				[0x0C] = "B9 14 00 00 00 89 0C 8D 00 20 06 00 E2 F7", -- 20 stores into 62004h...
				[0x1A] = "8B 15 00 00 40 00", -- mov edx,[400000h]
				[0x20] = "C7 05 00 20 06 00 07 10 02 00", -- its page is now 21000h
				[0x2A] = "8B 35 00 00 40 00 F4", -- mov esi,[400000h]
			},
			check = function(expect, m)
				expect(buffer.readu32(m.cpu.regs, 12) == 0x1111, "first walk")
				expect(buffer.readu32(m.cpu.regs, 8) == 0x1111, "walked again")
				expect(buffer.readu32(m.cpu.regs, 24) == 0x2222, "the edit is seen at once")
			end,
			slowMax = 1,
		}),
	},
	{
		name = "cache: a code fetch that walks a released page table tracks it again",
		run = program({
			protected = true,
			setup = function(m)
				paged(m, {})
				m.mem:write32(0x60004, 0x62007)
				m.mem:write32(0x62000, 0x20007)
				m.mem:write16(0x20000, 0xC343) -- inc ebx; ret
				m.mem:write16(0x21000, 0xC342) -- inc edx; ret
			end,
			code = {
				[0x00] = "E8 FB FF 3E 00", -- call 400000h: inc ebx
				[0x05] = "0F 20 D8 0F 22 D8", -- reload cr3
				[0x0B] = "50 58", -- push eax; pop eax
				[0x0D] = "89 0D 10 20 06 00 89 0D 10 20 06 00", -- two stores into 62010h release it
				[0x19] = "E8 E2 FF 3E 00", -- call 400000h: its walk is a code fetch
				[0x1E] = "C7 05 00 20 06 00 07 10 02 00", -- mov dword [62000h], 21007h
				[0x28] = "E8 D3 FF 3E 00", -- call 400000h: inc edx
				[0x2D] = "F4", -- hlt
			},
			check = function(expect, m)
				expect(buffer.readu32(m.cpu.regs, 12) == 0x44 + 2, "two calls of the old page")
				expect(buffer.readu32(m.cpu.regs, 8) == 0x33 + 1, "one call of the new page")
			end,
			slowMax = 4,
		}),
	},
	{
		name = "paging: a page table no walk used since the CR3 load is released",
		run = function(expect)
			local m = build(false)
			seed(m, buffer.create(SIZE), { 0, 0, 0, 0, 0, 0, 0, 0 }, true, 2)
			paged(m, {})
			local cpu = m.cpu
			cpu:read32(0x20000)
			cpu:write32(0x61FFC, 0)
			expect(cpu.pfTrack[0x61000], "a table in use stays tracked")
			cpu:flushTlb()
			cpu.pfTrack[0x62000] = 2 + (cpu.tlbEpoch - 1) * 4
			cpu.pfCount += 1
			cpu:write32(0x62000, 1)
			expect(not cpu.pfTrack[0x62000], "an unused one is plain data again")
			expect(cpu.pfTrack[0x61000], "the walk for the store used this one")
			cpu.pfTrack[0x62000] = 2
			cpu:write32(0x62000, 2)
			expect(cpu.pfTrack[0x62000], "an older checkpoint's entry stays until the next walk")
		end,
	},
	{ name = "random 16-bit real mode", run = fuzz(false, 150, 20261) },
	{ name = "random 32-bit protected mode", run = fuzz(true, 150, 777) },
	{ name = "random paged ring 0 code", run = fuzz(true, 150, 5501, false, "ring 0") },
	{ name = "random paged ring 3 code", run = fuzz(true, 150, 5502, false, "ring 3") },
	{ name = "random paged 16-bit ring 3 code", run = fuzz(true, 150, 5505, false, "win16") },
	{ name = "random paged V86 code", run = fuzz(true, 150, 5503, false, "v86") },
	{ name = "random V86 code, planar", run = fuzz(true, 120, 6101, false, "v86", "bochs") },
	{ name = "random ring 3 code, planar", run = fuzz(true, 120, 6102, false, "ring 3", "bochs") },
	{ name = "random 16-bit code, Cirrus", run = fuzz(true, 120, 6103, false, "win16", "cirrus") },
	{ name = "random x87 and MMX, paged ring 3", run = fuzz(true, 150, 5504, true, "ring 3") },
	-- Round 57 has a page fault whose own delivery faults on the stack.
	{ name = "random x87 and MMX, paged V86", run = fuzz(true, 60, 5, true, "v86") },
	{ name = "random x87 and MMX, real mode", run = fuzz(false, 150, 4051, true) },
	{ name = "random x87 and MMX, protected mode", run = fuzz(true, 150, 8087, true) },
	{
		name = "cache: size-prefixed near call, jmp, ret and jcc",
		run = program({
			code = {
				[0x00] = "66 E8 06 00 00 00", -- call 0Ch (32-bit displacement)
				[0x06] = "66 E9 02 00 00 00", -- jmp 0Eh
				[0x0C] = "66 C3", -- ret (pops 4)
				[0x0E] = "66 0F 84 01 00 00 00 90", -- jz +1
				[0x16] = "F4",
			},
			flags = 0x42,
			slowMax = 1,
		}),
	},
	{
		name = "cache: real-mode far call, jmp and retf",
		run = program({
			code = {
				[0x00] = "9A 10 00 00 10", -- call 1000:0010
				[0x05] = "EA 20 00 00 10", -- jmp 1000:0020
				[0x10] = "CA 02 00", -- retf 2
				[0x20] = "FF 1E 40 00", -- call far [40h]
				[0x24] = "FF 2E 44 00", -- jmp far [44h]
				[0x30] = "CB", -- retf
				[0x34] = "66 9A 50 00 00 00 00 10", -- call far 1000:00000050 (o32)
				[0x3C] = "F4",
				[0x50] = "66 CB", -- retf (o32)
			},
			setup = function(m)
				far(m, REAL_DS + 0x40, 0x30, 0x1000)
				far(m, REAL_DS + 0x44, 0x34, 0x1000)
			end,
			slowMax = 1,
		}),
	},
	{
		name = "cache: real-mode INT and IRET (IRET sets IF: interrupt shadow)",
		run = program({
			code = {
				[0x00] = "CD 40", -- int 40h
				[0x02] = "FA CD 41", -- cli; int 41h
				[0x05] = "43 43 F4", -- inc bx (shadow); inc bx; hlt
				[0x60] = "40 CF", -- inc ax; iret
				[0x70] = "89 E5 81 4E 04 00 02 CF", -- mov bp,sp; or [bp+4],200h; iret
				[0x80] = "41 B0 20 E6 20 CF", -- timer: inc cx; EOI; iret
			},
			irq = true,
			setup = function(m)
				vector(m, 0x40, 0x60)
				vector(m, 0x41, 0x70)
				pendingTimer(m)
				m.cpu.flags = 2 -- IF clear: the timer waits for the IRET
			end,
			check = function(expect, m)
				expect(m.irqCount == 1, "timer delivered once")
				expect(
					buffer.readu16(m.cpu.regs, 12) == 0x46,
					"the shadowed INC ran before the interrupt"
				)
			end,
			slowMax = 1,
		}),
	},
	{
		name = "cache: PUSHA, POPA, ENTER and LEAVE (16 and 32 bits)",
		run = program({
			code = {
				[0x00] = "60 66 60 66 61 61",
				[0x06] = "C8 10 00 00 C9 66 C8 08 00 00 66 C9 F4",
			},
			slowMax = 1,
		}),
	},
	{
		name = "cache: POPF that sets IF holds the pending interrupt for one instruction",
		run = program({
			code = {
				[0x00] = "FA 68 02 02 9D 43 43 F4", -- cli; push 202h; popf; inc bx; inc bx; hlt
				[0x80] = "41 B0 20 E6 20 CF",
			},
			irq = true,
			setup = pendingTimer,
			check = function(expect, m)
				expect(m.irqCount == 1, "timer delivered once")
				expect(
					m.mem:read16(0x30000 + 0x8000 - 6) == 6,
					"interrupt taken after the shadowed INC"
				)
			end,
			slowMax = 1,
		}),
	},
	{
		name = "cache: STI holds the pending interrupt for one instruction",
		run = program({
			code = {
				[0x00] = "FA 90 FB 43 43 F4", -- cli; nop; sti; inc bx; inc bx; hlt
				[0x80] = "41 B0 20 E6 20 CF",
			},
			irq = true,
			setup = pendingTimer,
			check = function(expect, m)
				expect(m.irqCount == 1, "timer delivered once")
				expect(
					m.mem:read16(0x30000 + 0x8000 - 6) == 4,
					"interrupt taken after the shadowed INC"
				)
			end,
			slowMax = 1,
		}),
	},
	{
		name = "cache: MOV SS, POP SS and LSS",
		run = program({
			code = {
				[0x00] = "B8 00 31 8E D0 16 17", -- mov ax,3100h; mov ss,ax; push ss; pop ss
				[0x07] = "0F B2 36 40 00 66 0F B2 36 48 00 50 F4", -- lss si,[40h]; lss esi,[48h]; push ax
			},
			setup = function(m)
				far(m, REAL_DS + 0x40, 0x7000, 0x3200)
				m.mem:write32(REAL_DS + 0x48, 0x6000)
				m.mem:write16(REAL_DS + 0x4C, 0x3300)
			end,
			slowMax = 1,
		}),
	},
	{
		name = "cache: IN and OUT",
		run = program({
			code = {
				[0x00] = "B0 FE E6 21 E4 21 BA 21 00 EC", -- mask; in al,21h; in al,dx
				[0x0A] = "66 ED E5 20 B0 00 EE F4", -- in eax,dx; in ax,20h; unmask
				[0x80] = "41 B0 20 E6 20 CF",
			},
			irq = true,
			setup = function(m)
				pendingTimer(m)
				m.pic.master.imr = 0xFF
			end,
			flags = 0x202,
			check = function(expect, m)
				expect(m.irqCount == 1, "the OUT that unmasked the timer let it in")
			end,
			slowMax = 1,
		}),
	},
	{
		name = "cache: a BTC whose store faults keeps its flags",
		run = faulting("F9 0F BA 3D 10200200 00", 0x03, 0x22010),
	},
	{
		name = "cache: a SHLD whose store faults keeps its flags",
		run = faulting("F9 0F A4 05 10200200 04", 0x03, 0x22010),
	},
	{
		name = "cache: a REPNE SCASB that faults keeps the flags it started with",
		run = faulting("BF FC2F0200 B9 10000000 F9 F2 AE", 0x03, 0x23000),
	},
	{
		name = "cache: a far JMP reads the offset of its pointer first",
		run = faulting("FF 2D FE2F0200", 0x02, 0x23000),
	},
	{
		-- The page must not even get its Accessed bit.
		name = "cache: a far pointer past the segment limit is not read",
		run = program({
			protected = true,
			code = { [0] = "90 C4 05 FCFF0700" }, -- les eax,[7FFFCh]
			setup = function(m)
				paged(m, {})
			end,
			check = function(expect, m)
				expect(m.mem:read32(0x61000 + 0x7F * 4) == 0x7F007, "page 7Fh not accessed")
			end,
			slowMax = 2,
		}),
	},
	{
		name = "cache: a triple fault starts the time-stamp counter again at 0",
		run = program({
			protected = true,
			-- lidt [20000h] with one gate; NOPs; a read past the segment limit
			code = { [0] = "0F 01 1D 00000200 90 90 90 90 90 90 90 90 A1 00000900" },
			setup = function(m)
				m.mem:write16(0x20000, 7)
				m.mem:write8(0xFFFF0, 0xF4) -- where a reset CPU starts
			end,
			check = function(expect, m)
				expect(m.cpu.tripleFaults == 1, "one triple fault")
			end,
			slowMax = 3,
		}),
	},
	{
		name = "cache: IRETD to V86 code does not touch the page of the GDT",
		run = program({
			protected = true,
			code = { [0] = "90 CF" }, -- the HLT at 80h is a #GP in V86 mode
			setup = function(m)
				paged(m, {})
				ringStack(m)
				for i, value in { 0x80, CODE / 16, 0x23002, 0x8000, 0x3000, 0x4000, 0x4000, 0, 0 } do
					m.mem:write32(0x70000 + i * 4 - 4, value)
				end
			end,
			slowMax = 3, -- both HLTs and the #GP
		}),
	},
	{
		name = "cache: SHLD, SHRD, BT, BTS, BTR, BTC, BSF and BSR",
		run = program({
			code = {
				[0x00] = "B8 34 12 BA 78 56 0F A4 D0 04 0F AC D0 0C", -- shld ax,dx,4; shrd ax,dx,12
				[0x0E] = "B1 11 0F A5 D0 66 0F AD D0 0F A3 D0 0F BA E8 03", -- shld/shrd by cl; bt; bts
				[0x1E] = "0F AB 16 40 00 BA F0 FF 0F B3 16 40 00 0F BB 16 42 00", -- bts/btr/btc mem
				[0x30] = "0F BC C2 0F BD C2 31 D2 0F BC C2", -- bsf; bsr; bsf of zero
				[0x3B] = "0F A4 16 40 00 05 B1 10 0F A5 16 40 00 F4", -- shld mem; count 16
			},
			setup = function(m)
				m.mem:write32(REAL_DS + 0x3C, 0x89ABCDEF)
				m.mem:write32(REAL_DS + 0x40, 0x13579BDF)
			end,
			slowMax = 1,
		}),
	},
	{
		name = "cache: MUL, IMUL, DIV and IDIV on 8, 16 and 32 bits",
		run = program({
			code = {
				[0x00] = "B8 F0 00 B3 07 F6 E3 F6 EB F6 F3 F6 FB", -- mul/imul/div/idiv bl
				[0x0D] = "B8 00 80 BB 03 00 F7 E3 F7 EB BA 01 00 F7 F3 99 F7 FB",
				[0x1F] = "66 B8 78 56 34 12 66 BA 05 00 00 00 66 BB 00 00 01 00 66 F7 F3", -- 64/32
				[0x34] = "66 99 66 F7 FB 66 BB FF FF FF FF 66 F7 FB", -- cdq; idiv ebx; idiv -1
				[0x42] = "66 BA FF FF FF FF 66 B8 00 00 00 80 66 BB 07 00 00 00 66 F7 FB", -- negative
				[0x57] = "B1 00 F6 F1", -- div cl with cl = 0: #DE
			},
			slowMax = 2,
		}),
	},
	{
		name = "cache: the flags after an 8-bit DIV and IDIV",
		run = program({
			-- cmp ax, ax leaves the flags pending; pushf after each division
			code = { [0x00] = "B8 05 00 B3 02 39 C0 F6 F3 9C 30 E4 39 C0 F6 FB 9C 31 C0 F6 F3 9C" },
			slowMax = 1,
		}),
	},
	{
		name = "cache: ring-0 PUSHA, POPA, POPF, STI, ENTER, POP SS, BTS, DIV and IN",
		run = program({
			protected = true,
			code = {
				[0x00] = "60 61 66 60 66 61 9C 68 00 32 00 00 9D FB FA", -- pushfd; popfd sets IOPL 3
				[0x0F] = "C8 10 00 00 C9 16 17", -- enter/leave; push ss; pop ss
				[0x16] = "BA F0 FF FF FF 0F AB 15 00 00 03 00 0F A3 15 00 00 03 00",
				[0x29] = "B8 78 56 34 12 BA 05 00 00 00 BB 00 00 01 00 F7 F3 F7 FB",
				[0x3C] = "E4 21 F4",
			},
			slowMax = 1,
		}),
	},
	{
		-- The cache keeps parsed descriptors: a load after the guest edits one must see the edit.
		name = "cache: MOV ES reloads an edited descriptor and a null selector",
		run = program({
			protected = true,
			setup = function(m)
				m.cpu.gdtr = { base = 0x800, limit = 0x1F }
				m.mem:write32(0x818, 0x0000FFFF)
				m.mem:write32(0x81C, 0x00409303) -- base 0x30000
				buffer.fill(m.mem.buf, 0x30000, 0, 0x1000)
			end,
			code = {
				[0x00] = "B9 08 00 00 00 66 B8 18 00 8E C0", -- ecx = 8; loop: es = 18h
				[0x0B] = "26 8B 1D 00 00 00 00 26 01 0D 04 00 00 00", -- es:[4] += ecx
				[0x19] = "66 81 05 1A 08 00 00 00 01 8E C0", -- base += 100h; es = 18h
				[0x24] = "26 89 0D 08 00 00 00 31 DB 8E C3 49 75 D3 F4", -- es:[8] = ecx; es = 0
			},
			check = function(expect, m)
				for k = 0, 7 do
					expect(m.mem:read32(0x30004 + k * 0x100) == 8 - k, "first load, pass " .. k)
					expect(m.mem:read32(0x30108 + k * 0x100) == 8 - k, "after the edit, pass " .. k)
				end
			end,
			slowMax = 1,
		}),
	},
	{
		-- The jump at 2Fh is the only code that reaches into 30h-3Fh, and the store
		-- lands there.
		name = "cache: a store into the tail of a decoded instruction drops it",
		run = program({
			code = {
				[0x00] = "EB 2D", -- jmp 2Fh
				[0x2F] = "E9 1E 00", -- jmp 50h, then 60h
				[0x50] = "43 2E 80 06 30 00 10 EB D6", -- inc bx; add byte cs:[30h], 10h; jmp 2Fh
				[0x60] = "42 F4", -- inc dx; hlt
			},
			slowMax = 1,
		}),
	},
	{
		name = "cache: the BIOS area is cached RAM until the chipset locks it",
		run = function(expect)
			local deps = { Memory = Memory, Cpu = Cpu }
			local code = buffer.create(SIZE)
			buffer.fill(code, 0, 0xF4)
			-- mov ax, 0C800h; mov es, ax; inc word es:[0]; mov bx, es:[0]; jmp back
			for i, byte in hex("B8 00 C8 8E C0 26 FF 06 00 00 26 8B 1E 00 00 EB F4") do
				buffer.writeu8(code, i - 1, byte)
			end
			local m = build(false, deps)
			seed(m, code, { 0, 0, 0, 0, 0x8000, 0, 0, 0 }, false, 2)
			m.mem:write16(0xC8000, 0)
			m:run(2 + 3 * 100)
			expect(m.mem:read16(0xC8000) == 100, "100 stores")
			m.mem:setLowRomLockMask(bit32.lshift(1, 2)) -- C8000-CBFFF
			m:run(3 * 100)
			expect(m.mem:read16(0xC8000) == 100, "locked: stores are dropped")
			expect(buffer.readu16(m.cpu.regs, 12) == 100, "locked: loads still see the RAM")
			m.mem:setLowRomLockMask(0)
			m:run(3 * 100)
			expect(m.mem:read16(0xC8000) == 200, "unlocked again")
		end,
	},
	{ name = "disk: REP INSW and OUTSD move whole runs", run = sectorCopy(0xE00, 0, 1) },
	{ name = "disk: REP INSW and OUTSD across a page mid-word", run = sectorCopy(0xE01, 2, 3) },
	{
		-- 20000h is read-only, which ring 0 ignores; 21000h is not there.
		name = "disk: REP INSW stops at a page fault without losing data",
		run = program({
			protected = true,
			disk = disk,
			setup = function(m)
				readSectors(m, 8)
				paged(m, { [0x20] = 0x20001, [0x21] = 0 })
			end,
			code = {
				[0x00] = "BA F0 01 00 00 B9 00 08 00 00 BF 00 08 02 00 66 F3 6D F4",
			},
			check = function(expect, m, slow)
				for _, each in { m, slow } do
					expect(buffer.readu32(each.cpu.regs, 4) == 0x400, "1024 words left")
					expect(buffer.readu32(each.cpu.regs, 28) == 0x21000, "EDI at the fault")
					expect(each.cpu.cr[2] == 0x21000, "CR2")
					expect(each.ide.transfer.pos == 0x800, "the disk is 1024 words on")
				end
				expect(
					buffer.readstring(m.mem.buf, 0x20800, 0x800)
						== buffer.readstring(m.ide.master.image, 512, 0x800),
					"data up to the fault"
				)
			end,
			slowMax = 2,
		}),
	},
	{
		name = "cache: a remapped code page is seen after CR3 is loaded",
		run = program({
			protected = true,
			setup = function(m)
				m.mem:write16(0x12000, 0xC343) -- inc ebx; ret
				m.mem:write16(0x13000, 0xC346) -- inc esi; ret
				paged(m, {})
			end,
			code = {
				[0x00] = "B9 05 00 00 00 E8 F6 1F 00 00 49 75 F8", -- five calls to 12000h
				[0x0D] = "C7 05 48 10 06 00 07 30 01 00", -- which now maps 13000h
				[0x17] = "0F 20 D8 0F 22 D8", -- mov eax, cr3; mov cr3, eax
				[0x1D] = "B9 05 00 00 00 E8 D9 1F 00 00 49 75 F8 F4",
			},
			check = function(expect, m)
				expect(buffer.readu32(m.cpu.regs, 12) == 0x44 + 5, "five calls of the old page")
				expect(buffer.readu32(m.cpu.regs, 24) == 0x66 + 5, "five calls of the new page")
			end,
			slowMax = 4,
		}),
	},
	{
		name = "cache: x87 and MMX run from the cache",
		run = program({
			float = true,
			code = {
				[0x00] = "DB E3 C7 06 00 01 07 00", -- fninit; [100] = 7
				[0x08] = "D9 2E 20 01 DF 06 00 01 DC C8", -- fldcw [120]; fild [100]; square it
				[0x12] = "DD 1E 08 01 9B DF E0", -- fstp qword [108]; fwait; fnstsw ax
				[0x19] = "0F 6F 06 08 01 0F 71 F0 04", -- movq mm0,[108]; psllw mm0,4
				[0x22] = "0F FD 06 08 01 0F 7F 06 10 01", -- paddw mm0,[108]; movq [110],mm0
				[0x2C] = "0F 77 D9 E8 DD 1E 18 01 F4", -- emms; fld1; fstp qword [118]
			},
			setup = function(m)
				m.mem:write16(REAL_DS + 0x120, 0x027F)
			end,
			check = function(expect, m)
				-- 49.0 = 4048 8000 0000 0000
				expect(m.mem:read32(REAL_DS + 0x10C) == 0x40488000, "7 * 7 = 49")
				expect(m.mem:read32(REAL_DS + 0x114) == 0x44C88000, "MMX words")
				expect(m.mem:read32(REAL_DS + 0x11C) == 0x3FF00000, "x87 after EMMS")
			end,
			slowMax = 2, -- FNINIT and the first x87 instruction
		}),
	},
	{
		name = "cache: x87 and MMX stores past the segment end write nothing",
		run = program({
			protected = true,
			float = true,
			code = {
				[0x00] = "D9 E8 0F 6F C8", -- fld1; movq mm1, mm0
				[0x05] = "0F 7F 0D FC FF 07 00 F4", -- movq [7FFFC], mm1: #GP, which halts
			},
			check = function(expect, m)
				expect(m.mem:read32(0x7FFFC) == 0, "first half not written")
				expect((m.cpu.intCounts[13] or 0) == 1, "#GP")
			end,
			slowMax = 2,
		}),
	},
	{
		name = "cache: an MMX store across the segment end after one in its page",
		run = program({
			protected = true,
			float = true,
			setup = function(m)
				m.cpu.segLimit.ds = 0x7FFEF
			end,
			code = {
				[0x00] = "D9 E8 0F 6F CF", -- fld1; movq mm1, mm7
				[0x05] = "0F 7F 0D D8 FF 07 00", -- movq [7FFD8], mm1
				[0x0C] = "0F 6F 15 D8 FF 07 00", -- movq mm2, [7FFD8]
				[0x13] = "0F 7F 0D EC FF 07 00 F4", -- movq [7FFEC], mm1: #GP, which halts
			},
			check = function(expect, m)
				expect(m.mem:read32(0x7FFDC) == 0x80000000, "the store inside the segment")
				expect(m.mem:read32(0x7FFEC) == 0, "nothing written at the end")
				expect((m.cpu.intCounts[13] or 0) == 1, "#GP")
			end,
			slowMax = 2,
		}),
	},
	{
		name = "cache: an MMX load across the segment end after one in its page",
		run = program({
			protected = true,
			float = true,
			setup = function(m)
				m.cpu.segLimit.ds = 0x7FFEF
			end,
			code = {
				[0x00] = "D9 E8 0F 6F CF", -- fld1; movq mm1, mm7
				[0x05] = "0F 7F 0D D8 FF 07 00", -- movq [7FFD8], mm1
				[0x0C] = "0F 6F 15 D8 FF 07 00", -- movq mm2, [7FFD8]
				[0x13] = "0F 6F 0D EC FF 07 00 F4", -- movq mm1, [7FFEC]: #GP, which halts
			},
			check = function(expect, m)
				expect(m.mem:read32(0x7FFDC) == 0x80000000, "the store inside the segment")
				expect(m.mem:read32(0x7FFEC) == 0, "nothing written at the end")
				expect((m.cpu.intCounts[13] or 0) == 1, "#GP")
			end,
			slowMax = 2,
		}),
	},
	{
		-- What Windows does on a process switch: the page directory (here a page table)
		-- is rewritten with mostly the same entries.
		name = "cache: page table slots rewritten in place",
		run = program({
			protected = true,
			setup = function(m)
				paged(m, { [0x31] = 0, [0x32] = 0x32000 })
				for n = 0, 7 do
					m.mem:write32(0x20000 + n * 4, 0x30007 + n * 0x1000)
				end
				m.mem:write32(0x20008, 0x34007) -- page 32h appears, page 33h moves
				m.mem:write32(0x2000C, 0x35007)
				m.mem:write32(0x33000, 0x3333)
				m.mem:write32(0x34000, 0x4444)
				m.mem:write32(0x35000, 0x5555)
			end,
			code = {
				[0x00] = "8B 1D 00 30 03 00", -- mov ebx, [33000h]
				[0x06] = "BA 02 00 00 00", -- mov edx, 2: the second time nothing changes
				[0x0B] = "BE 00 00 02 00 BF C0 10 06 00 B9 08 00 00 00 F3 A5", -- 8 slots from 30h on
				[0x1C] = "4A 75 EC", -- dec edx; jnz 0B
				[0x1F] = "8B 2D 00 20 03 00 8B 35 00 30 03 00 F4", -- mov ebp,[32000h]; mov esi,[33000h]
			},
			check = function(expect, m)
				expect(buffer.readu32(m.cpu.regs, 12) == 0x3333, "the page before")
				expect(buffer.readu32(m.cpu.regs, 20) == 0x4444, "a page that was absent")
				expect(buffer.readu32(m.cpu.regs, 24) == 0x5555, "a page that moved")
			end,
			slowMax = 2, -- the first instruction and HLT
		}),
	},
	{
		name = "cache: string moves to and from video memory, Bochs VGA",
		run = program({
			protected = true,
			video = "bochs",
			setup = function(m)
				videoPages(m)
				for n = 0, 0x3FF do
					m.mem:write32(0x20000 + n * 4, n * 0x01030507 % 0x100000000)
				end
			end,
			code = VIDEO_CODE,
			check = function(expect, fast, slow)
				expect(screen(fast) == screen(slow), "video memory and dirty rectangles")
				local vram = fast.vga.vbeFramebuffer
				expect(buffer.readu32(vram, 0xFF2) == 0x01030507, "first dwords copied")
				expect(buffer.readu32(vram, 0x2101) == 0xABABABAB, "filled")
				expect(fast.mem:read32(0x24004) == 0x01030507, "read back")
			end,
			slowMax = 2, -- the first instruction and HLT
		}),
	},
	{
		name = "cache: string moves to and from video memory, Cirrus",
		run = program({
			protected = true,
			video = "cirrus",
			setup = function(m)
				videoPages(m)
				for n = 0, 0x3FF do
					m.mem:write32(0x20000 + n * 4, n * 0x01030507 % 0x100000000)
				end
			end,
			code = VIDEO_CODE,
			check = function(expect, fast, slow)
				expect(screen(fast) == screen(slow), "video memory and dirty rectangles")
				expect(buffer.readu32(fast.vga.vbeFramebuffer, 0xFF2) == 0x01030507, "copied")
			end,
			slowMax = 2, -- the first instruction and HLT
		}),
	},
	{
		name = "cache: string moves to and from video memory, Cirrus expanding bits to pixels",
		run = program({
			protected = true,
			video = "cirrus",
			setup = function(m)
				videoPages(m)
				for n = 0, 0x3FF do
					m.mem:write32(0x20000 + n * 4, n * 0x01030507 % 0x100000000)
				end
				for index, value in { [0x0B] = 0x04, [0x05] = 0x04, [0x01] = 0x5A } do
					m.vga:out8(0x3CE, index)
					m.vga:out8(0x3CF, value)
				end
			end,
			code = VIDEO_CODE,
			check = function(expect, fast, slow)
				expect(screen(fast) == screen(slow), "video memory and dirty rectangles")
				expect(buffer.readu8(fast.vga.vbeFramebuffer, 0x3002) == 0x5A, "a pixel")
			end,
			slowMax = 2, -- the first instruction and HLT
		}),
	},
	{
		name = "cache: mode 13h in real mode, all planes",
		run = program({
			video = "bochs",
			setup = function(m)
				m.mem.a20 = true
				m.vga:setMode(0x13)
				m.vga:consumeDirtyRects()
				m.cpu.es = 0xA000
				for n = 0, 0xFFF do
					m.mem:write8(REAL_DS + n, n * 7 % 251)
				end
			end,
			code = {
				[0x00] = "BE 00 00 BF 3D 01 B9 00 04 FC F3 66 A5", -- 1000h bytes to line 0, column 317
				[0x0D] = "B0 5A BF F0 FF B9 0A 00 F3 AA", -- the end of the window
				[0x17] = "1E 06 1F BE 40 01 BF 00 00 B9 20 03 F3 A5", -- scroll five lines up
				[0x25] = "BE 08 00 BF 00 00 B9 10 00 F3 A5", -- and a few bytes to the left
				[0x30] = "1F 26 A2 01 20 26 A3 03 20 26 66 A3 07 20", -- stores of each size
				[0x3E] = "26 8A 1E 02 20 26 8B 16 05 20 26 66 8B 2E 09 20", -- and loads
				[0x4E] = "06 1F 1E 07 BE 00 10 B9 08 00 BF 00 30 F3 66 A5",
				[0x5E] = "BE 01 00 BF 00 00 B9 13 00 F3 A4 F4", -- closer than the latches are wide
			},
			check = function(expect, fast, slow)
				expect(screen(fast) == screen(slow), "video memory, latches and dirty rectangles")
				expect(buffer.readu8(fast.vga.chain4, 0xFFF9) == 0x5A, "filled")
			end,
			slowMax = 2, -- the first instruction and HLT
		}),
	},
	{
		name = "cache: mode 13h in real mode, two planes",
		run = program({
			video = "bochs",
			setup = function(m)
				m.mem.a20 = true
				m.vga:setMode(0x13)
				m.vga:consumeDirtyRects()
				m.cpu.es = 0xA000
				for n = 0, 0xFFF do
					m.mem:write8(REAL_DS + n, n * 7 % 251)
				end
				m.vga:out8(0x3C4, 2)
				m.vga:out8(0x3C5, 5)
			end,
			code = {
				[0x00] = "BE 00 00 BF 3D 01 B9 00 04 FC F3 66 A5", -- 1000h bytes to line 0, column 317
				[0x0D] = "B0 5A BF F0 FF B9 0A 00 F3 AA", -- the end of the window
				[0x17] = "1E 06 1F BE 40 01 BF 00 00 B9 20 03 F3 A5", -- scroll five lines up
				[0x25] = "BE 08 00 BF 00 00 B9 10 00 F3 A5", -- and a few bytes to the left
				[0x30] = "1F 26 A2 01 20 26 A3 03 20 26 66 A3 07 20", -- stores of each size
				[0x3E] = "26 8A 1E 02 20 26 8B 16 05 20 26 66 8B 2E 09 20", -- and loads
				[0x4E] = "06 1F 1E 07 BE 00 10 B9 08 00 BF 00 30 F3 66 A5",
				[0x5E] = "BE 01 00 BF 00 00 B9 13 00 F3 A4 F4", -- closer than the latches are wide
			},
			check = function(expect, fast, slow)
				expect(screen(fast) == screen(slow), "video memory, latches and dirty rectangles")
				expect(buffer.readu8(fast.vga.chain4, 0xFFF9) == 0, "plane 1 is masked")
			end,
			slowMax = 2, -- the first instruction and HLT
		}),
	},
	{
		name = "cache: mode 12h, all planes",
		run = windowProgram("bochs", 0x12, {
			{ 0x3C4, 2, 15 },
		}, function(expect, vga)
			expect(buffer.readu8(vga.planes[3], 0x113F) == 14, "copied")
		end),
	},
	{
		name = "cache: mode 12h, write mode 1 copies the latches",
		run = windowProgram("bochs", 0x12, {
			{ 0x3C4, 2, 0x0D },
			{ 0x3CE, 5, 1 },
		}, function(expect, vga)
			expect(buffer.readu8(vga.planes[1], 0x100) == 0xAF, "scrolled")
		end),
	},
	{
		name = "cache: mode 12h, set/reset, rotate, XOR and a bit mask",
		run = windowProgram("bochs", 0x12, {
			{ 0x3C4, 2, 15 },
			{ 0x3CE, 0, 5 },
			{ 0x3CE, 1, 3 },
			{ 0x3CE, 3, 0x1A },
			{ 0x3CE, 8, 0x3C },
		}, function(expect, vga)
			expect(vga:readGfx(8) == 0x0F, "bit mask written")
		end),
	},
	{
		name = "cache: mode 12h, colour compare and write mode 3",
		run = windowProgram("bochs", 0x12, {
			{ 0x3C4, 2, 15 },
			{ 0x3CE, 0, 9 },
			{ 0x3CE, 2, 6 },
			{ 0x3CE, 7, 14 },
			{ 0x3CE, 5, 0x0B },
		}, function(expect, vga)
			expect(vga:readGfx(5) == 0x0B, "modes")
		end),
	},
	{
		name = "cache: mode X, two planes",
		run = windowProgram("bochs", 0x13, {
			{ 0x3C4, 4, 6 },
			{ 0x3C4, 2, 6 },
			{ 0x3CE, 4, 2 },
		}, function(expect, vga)
			expect(buffer.readu8(vga.planes[2], 0x7FF0) == 0x5A, "filled")
		end),
	},
	{
		name = "cache: odd/even addressing",
		run = windowProgram("bochs", 0x12, {
			{ 0x3C4, 4, 2 },
			{ 0x3C4, 2, 15 },
			{ 0x3CE, 4, 2 },
		}, function(expect, vga)
			expect(vga:isOddEven(), "odd/even")
		end),
	},
	{
		name = "cache: Cirrus bank windows",
		run = windowProgram("cirrus", 0x13, {
			{ 0x3C4, 6, 0x12 },
			{ 0x3C4, 7, 1 },
			{ 0x3CE, 9, 3 },
			{ 0x3CE, 10, 0x18 },
			{ 0x3CE, 11, 1 },
		}, function(expect, vga)
			expect(buffer.readu8(vga.vbeFramebuffer, 0x3000 + 0x7FF0) == 0x5A, "filled")
		end),
	},
}
