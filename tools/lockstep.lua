--!nonstrict
-- lockstep.lua -- run the decoded-instruction cache against the interpreter.
--
-- Loads one checkpoint into two machines, runs the same steps on both (one with
-- core/Fast.lua, one with Cpu.executeStep) and compares registers, flags and
-- segments after every chunk and all of RAM every 256 chunks. On a difference it
-- reloads, replays to the last equal chunk and finds the exact instruction.
--
-- Usage: lune run tools/lockstep.lua SNAP [steps] [chunk] [hdd image] [cirrus]
--   SNAP is a tools/win98_run.lua checkpoint.

local fs = require("@lune/fs")
local process = require("@lune/process")
local Machine = require("../core/Machine")
local Snapshot = require("../core/Snapshot")
local modules = {
	Memory = require("../core/Memory"),
	Cpu = require("../core/Cpu"),
	Vga = require("../core/Vga"),
	Cirrus = require("../core/Cirrus"),
	Pic = require("../core/Pic"),
	Pit = require("../core/Pit"),
	Cmos = require("../core/Cmos"),
	FwCfg = require("../core/FwCfg"),
	Ide = require("../core/Ide"),
	Kbc = require("../core/Kbc"),
	Fpu = require("../core/Fpu"),
	Dma = require("../core/Dma"),
	Sb16 = require("../core/Sb16"),
	Opl3 = require("../core/Opl3"),
	Speaker = require("../core/Speaker"),
	Fdc = require("../core/Fdc"),
	Ne2000 = require("../core/Ne2000"),
	Isp = require("../core/Isp"),
	Xms = require("../core/Xms"),
	Uart = require("../core/Uart"),
	Lpt = require("../core/Lpt"),
	Gameport = require("../core/Gameport"),
}

local snap = process.args[1]
local total = tonumber(process.args[2] or "5000000") :: number
local chunk = tonumber(process.args[3] or "997") :: number
local hddPath = process.args[4] or "media/win98-hdd-xms.img"
local video = process.args[5]

local function file(path: string): buffer
	return buffer.fromstring(fs.readFile(path))
end
local rom, vgaRom =
	file("roms/bios-256k.bin"),
	file(if video == "cirrus" then "roms/vgabios-cirrus.bin" else "roms/vgabios-stdvga.bin")
local iso, floppy = file("media/win98se-ide.iso"), file("media/win98-boot.img")
local state = fs.readFile(snap)

local function build(slow: boolean)
	local m = Machine.new(modules, {
		memorySize = 32 * 1024 * 1024,
		cpu = { cpuLevel = "486" },
		rom = rom,
		video = video,
		vgaRom = vgaRom,
		hdd = file(hddPath),
		cdrom = iso,
		floppy = { image = floppy },
	})
	m.timerDivisor = 2
	Snapshot.apply(m, state)
	Machine.applyPam(m)
	if slow then
		-- An instance-level executeStep makes Machine.run use the interpreter.
		local step = m.cpu.executeStep
		m.cpu.executeStep = function(self)
			return step(self)
		end
	end
	return m
end

local SEGS = { "es", "cs", "ss", "ds", "fs", "gs" }
local function dump(m): string
	local c = m.cpu
	local out = { ("ip=%08x fl=%08x cr2=%08x tsc=%d"):format(c.ip, c.flags, c.cr2 or 0, c.tsc) }
	for i = 0, 7 do
		out[#out + 1] = ("%08x"):format(buffer.readu32(c.regs, i * 4))
	end
	for _, name in SEGS do
		-- A real-mode INT in the interpreter only assigns the selector; the base
		-- follows on first use.
		local base = if c.segSel[name] ~= c[name] then c[name] * 16 else c.segBase[name]
		out[#out + 1] = ("%s=%04x/%08x"):format(name, c[name], base)
	end
	return table.concat(out, " ")
end
local function ramDiff(a, b): number?
	for at = 0, buffer.len(a.mem.buf) - 8, 8 do
		if buffer.readf64(a.mem.buf, at) ~= buffer.readf64(b.mem.buf, at) then
			for byte = at, at + 7 do
				if buffer.readu8(a.mem.buf, byte) ~= buffer.readu8(b.mem.buf, byte) then
					return byte
				end
			end
		end
	end
	return nil
end
local function code(m): string
	local out = {}
	for i = 0, 11 do
		local ok, v = pcall(function()
			return m.cpu:read8(m.cpu.segBase.cs + m.cpu.ip + i, true)
		end)
		out[#out + 1] = if ok then ("%02x"):format(v) else "??"
	end
	return table.concat(out, " ")
end

local function pair()
	return build(true), build(false)
end

local slow, fast = pair()
local done, chunks, good = 0, 0, 0
local t0 = os.clock()
local slowTime, fastTime = 0, 0
local bad = false
while done < total do
	local t1 = os.clock()
	local ranSlow = slow:run(chunk)
	local t2 = os.clock()
	local ranFast = fast:run(chunk)
	fastTime += os.clock() - t2
	slowTime += t2 - t1
	chunks += 1
	done += ranSlow
	if ranSlow ~= ranFast or dump(slow) ~= dump(fast) then
		bad = true
	elseif chunks % 256 == 0 then
		local at = ramDiff(slow, fast)
		if at then
			print(("RAM differs at %08x, after step %d"):format(at, good))
			bad = true
		else
			good = done
		end
	end
	if bad then
		break
	end
end
if not bad then
	print(
		("IDENTICAL over %d steps (%.0fs): interpreter %.2f M/s, cache %.2f M/s"):format(
			done,
			os.clock() - t0,
			done / slowTime / 1e6,
			done / fastTime / 1e6
		)
	)
	process.exit(0)
end

print(("DIFFERENT within chunk ending at step %d"):format(done))
print("  interpreter " .. dump(slow))
print("  cache       " .. dump(fast))
slow, fast = pair()
local at = 0
while at < done - chunk do
	slow:run(chunk)
	at += fast:run(chunk)
end
local last = ""
for _ = 1, chunk do
	last = dump(slow) .. "\n  code        " .. code(slow)
	slow:run(1)
	fast:run(1)
	at += 1
	if dump(slow) ~= dump(fast) then
		print(("first difference at step %d"):format(at))
		print("  before      " .. last)
		print("  interpreter " .. dump(slow))
		print("  cache       " .. dump(fast))
		process.exit(1)
	end
end
print("single steps agree: the difference needs a longer run of the cache")
process.exit(1)
