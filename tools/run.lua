--!nonstrict
-- run.lua -- RVPC test runner.

local Memory = require("../core/Memory")
local Cpu = require("../core/Cpu")
local Vga = require("../core/Vga")
local VgaSink = require("../core/VgaSink")
local Pic = require("../core/Pic")
local Pit = require("../core/Pit")
local Cmos = require("../core/Cmos")
local FwCfg = require("../core/FwCfg")
local Ide = require("../core/Ide")
local Kbc = require("../core/Kbc")
local Fpu = require("../core/Fpu")
local Dma = require("../core/Dma")
local Sb16 = require("../core/Sb16")
local Opl3 = require("../core/Opl3")
local Speaker = require("../core/Speaker")
local Fdc = require("../core/Fdc")
local Xms = require("../core/Xms")
local Uart = require("../core/Uart")
local Lpt = require("../core/Lpt")
local Gameport = require("../core/Gameport")
local Ne2000 = require("../core/Ne2000")
local Isp = require("../core/Isp")
local Machine = require("../core/Machine")
local smokeTests = require("../tests/SmokeTests")
local cpuTests = require("../tests/CpuTests")
local cpu386Tests = require("../tests/Cpu386Tests")
local fastTests = require("../tests/FastTests")
local fpuTests = require("../tests/FpuTests")
local mmxTests = require("../tests/MmxTests")
local xmsTests = require("../tests/XmsTests")
local memoryTests = require("../tests/MemoryTests")
local systemTests = require("../tests/SystemTests")
local ideTests = require("../tests/IdeTests")
local cdAudioTests = require("../tests/CdAudioTests")
local kbcTests = require("../tests/KbcTests")
local uartTests = require("../tests/UartTests")
local lptTests = require("../tests/LptTests")
local gameportTests = require("../tests/GameportTests")
local pacerTests = require("../tests/PacerTests")
local ne2000Tests = require("../tests/Ne2000Tests")
local ispTests = require("../tests/IspTests")
local vgaSinkTests = require("../tests/VgaSinkTests")
local networkTests = require("../tests/NetworkTests")
local vbeTests = require("../tests/VbeTests")
local cirrusBltTests = require("../tests/CirrusBltTests")
local cirrusTests = require("../tests/CirrusTests")
local dmaTests = require("../tests/DmaTests")
local sb16Tests = require("../tests/Sb16Tests")
local opl3Tests = require("../tests/Opl3Tests")
local speakerTests = require("../tests/SpeakerTests")
local fdcTests = require("../tests/FdcTests")
local platformTests = require("../tests/PlatformTests")
local vgaMode12Tests = require("../tests/VgaMode12Tests")
local inputMapTests = require("../tests/InputMapTests")
local inputTests = require("../tests/InputTests")
local snapshotTests = require("../tests/SnapshotTests")

const deps = {
	Memory = Memory,
	Cpu = Cpu,
	Vga = Vga,
	VgaSink = VgaSink,
	Pic = Pic,
	Pit = Pit,
	Cmos = Cmos,
	FwCfg = FwCfg,
	Ide = Ide,
	Kbc = Kbc,
	Fpu = Fpu,
	Dma = Dma,
	Sb16 = Sb16,
	Opl3 = Opl3,
	Speaker = Speaker,
	Fdc = Fdc,
	Ne2000 = Ne2000,
	Isp = Isp,
	Xms = Xms,
	Uart = Uart,
	Lpt = Lpt,
	Gameport = Gameport,
}

local passed, failures = 0, {}

local function expect(name)
	return function(cond, detail)
		if cond then
			passed += 1
		else
			failures[#failures + 1] = name .. (detail and (" -- " .. detail) or "")
		end
	end
end

local function runSuite(prefix, tests, config)
	for _, test in ipairs(tests) do
		const m = Machine.new(deps, config or test.config or {})
		const e = expect(prefix .. " -- " .. test.name)
		if test.setup then
			test.setup(m, e)
		end
		m:run(test.steps or 100)
		if test.check then
			test.check(m, m.cpu, e)
		end
	end
end

local function runDirectSuite(prefix, tests)
	for _, test in ipairs(tests) do
		const name = prefix .. " -- " .. test.name
		const e = expect(name)
		local ok, err = pcall(function()
			test.run(e)
		end)
		if not ok then
			failures[#failures + 1] = name .. " THREW: " .. tostring(err)
		end
	end
end

runSuite("smoke", smokeTests)
runSuite("cpu", cpuTests)
runDirectSuite("cpu386", cpu386Tests)
runDirectSuite("fast", fastTests)
runDirectSuite("fpu", fpuTests)
runDirectSuite("mmx", mmxTests)
runSuite("xms", xmsTests)
runDirectSuite("memory", memoryTests)
runDirectSuite("system", systemTests)
runDirectSuite("ide", ideTests)
runDirectSuite("cdaudio", cdAudioTests)
runDirectSuite("kbc", kbcTests)
runDirectSuite("uart", uartTests)
runDirectSuite("lpt", lptTests)
runDirectSuite("gameport", gameportTests)
runDirectSuite("pacer", pacerTests)
runDirectSuite("ne2000", ne2000Tests)
runDirectSuite("isp", ispTests)
runDirectSuite("vga", vgaSinkTests)
runDirectSuite("network", networkTests)
runDirectSuite("vbe", vbeTests)
runDirectSuite("cirrusblt", cirrusBltTests)
runDirectSuite("cirrus", cirrusTests)
runDirectSuite("dma", dmaTests)
runDirectSuite("sb16", sb16Tests)
runDirectSuite("opl3", opl3Tests)
runDirectSuite("speaker", speakerTests)
runDirectSuite("fdc", fdcTests)
runDirectSuite("platform", platformTests)
runDirectSuite("vga12", vgaMode12Tests)
runDirectSuite("inputmap", inputMapTests)
runDirectSuite("input", inputTests)
runDirectSuite("snapshot", snapshotTests)

print(("passed assertions: %d"):format(passed))
if #failures > 0 then
	print(("FAILURES (%d):"):format(#failures))
	for _, failure in ipairs(failures) do
		print("  " .. failure)
	end
	error("tests failed")
end
print("ALL TESTS PASSED")
