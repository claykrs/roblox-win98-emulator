--!nonstrict
-- win98_loader.luau -- run a Windows 98 disk inside Roblox Studio (local testing only).
--
-- Run in the Edit datamodel (Studio command bar or MCP execute_luau) of a local
-- place that holds Rvpc, RvpcUi and RvpcBoot.Roms (SeaBIOS + VGA BIOS chunks,
-- see tools/studio/mkplace.py). The disk image never enters the place: it stays on
-- this PC and tools/studio/disk_serve.py serves it on 127.0.0.1 only. Blocks are
-- fetched on demand through Ide.fetchHook, so a boot reads only what Windows
-- touches (~44 MB of a 536 MB disk to reach the desktop). Never publish a place
-- or host a server that carries Windows media.
--
--   python tools/studio/disk_serve.py <win98 disk image> 34990
--
-- Stop: set the RvpcWin98 ScreenGui's "Run" attribute to false.

const RS = game:GetService("ReplicatedStorage")
const Http = game:GetService("HttpService")
const Enc = game:GetService("EncodingService")
const AssetService = game:GetService("AssetService")
const RunService = game:GetService("RunService")
const Rvpc = require(RS.Rvpc)
const Roms = RS.RvpcBoot.Roms
const URL = "http://localhost:34990" -- by name: Roblox refuses 127.0.0.1

local function b64(s: string): buffer
	return Enc:Base64Decode(buffer.fromstring(s))
end

local function rom(prefix: string): buffer
	local parts, i = {}, 1
	while Roms:FindFirstChild(string.format("%s%02d", prefix, i)) do
		parts[i] = require(Roms[string.format("%s%02d", prefix, i)])
		i += 1
	end
	return b64(table.concat(parts))
end

const info = Http:JSONDecode(Http:GetAsync(URL .. "/info"))
const BLOCK = info.block
const hdd = buffer.create(info.size)
local loaded, fetched = {}, 0
local function ensure(off: number, len: number)
	for i = off // BLOCK, (off + len - 1) // BLOCK do
		if not loaded[i] then
			buffer.copy(hdd, i * BLOCK, buffer.fromstring(Http:GetAsync(URL .. "/raw/" .. i)))
			loaded[i] = true
			fetched += 1
		end
	end
end
ensure(0, BLOCK)

const m = Rvpc.Machine.new({
	Memory = Rvpc.Memory,
	Cpu = Rvpc.Cpu,
	Vga = Rvpc.Vga,
	Pic = Rvpc.Pic,
	Pit = Rvpc.Pit,
	Cmos = Rvpc.Cmos,
	FwCfg = Rvpc.FwCfg,
	Ide = Rvpc.Ide,
	Kbc = Rvpc.Kbc,
	Fpu = Rvpc.Fpu,
	Dma = Rvpc.Dma,
	Sb16 = Rvpc.Sb16,
	Opl3 = Rvpc.Opl3,
	Speaker = Rvpc.Speaker,
	Fdc = Rvpc.Fdc,
	Ne2000 = Rvpc.Ne2000,
	Isp = Rvpc.Isp,
	Xms = Rvpc.Xms,
	Uart = Rvpc.Uart,
	Lpt = Rvpc.Lpt,
}, {
	memorySize = 32 * 1024 * 1024,
	cpu = { cpuLevel = "486" },
	rom = rom("Bios"),
	vgaRom = rom("VgaBios"),
	hdd = hdd,
})
m.ide.fetchHook = function(drive, off, len)
	if drive.image == hdd then
		ensure(off, len)
	end
end
shared.RvpcWin98 = m -- m:pressKey(scancode) / m:releaseKey(scancode) / m:mouseMove(dx, dy, buttons)

-- Full-frame presenter in an editor-visible ScreenGui.
const gui = Instance.new("ScreenGui")
gui.Name = "RvpcWin98"
gui.IgnoreGuiInset = true
const bg = Instance.new("Frame")
bg.Size = UDim2.fromScale(1, 1)
bg.BackgroundColor3 = Color3.new(0, 0, 0)
bg.Parent = gui
const label = Instance.new("ImageLabel")
label.AnchorPoint = Vector2.new(0.5, 0.5)
label.Position = UDim2.fromScale(0.5, 0.5)
label.Size = UDim2.fromScale(0.9, 0.9)
label.BackgroundTransparency = 1
label.ResampleMode = Enum.ResamplerMode.Pixelated
const aspect = Instance.new("UIAspectRatioConstraint")
aspect.Parent = label
label.Parent = bg
gui.Parent = game:GetService("StarterGui")
game:GetService("StarterGui").ShowDevelopmentGui = true

local image, w, h = nil, 0, 0
local conn
conn = RunService.Heartbeat:Connect(function()
	if not gui.Parent then
		conn:Disconnect()
		return
	end
	const vw, vh = m.vga:width(), m.vga:height()
	if not image or vw ~= w or vh ~= h then
		if image then
			image:Destroy()
		end
		image = AssetService:CreateEditableImage({ Size = Vector2.new(vw, vh) })
		label.ImageContent = Content.fromObject(image)
		aspect.AspectRatio = vw / vh
		w, h = vw, vh
	end
	const pixels = m.vga:snapshotRGBA()
	if buffer.len(pixels) == vw * vh * 4 then
		image:WritePixelsBuffer(Vector2.zero, Vector2.new(vw, vh), pixels)
	end
end)

task.spawn(function()
	local steps, started = 0, os.clock()
	while gui.Parent and gui:GetAttribute("Run") ~= false do
		const t0 = os.clock()
		const ok, err = pcall(function()
			repeat
				steps += m:run(20000)
			until os.clock() - t0 > 0.05
		end)
		if not ok then
			gui:SetAttribute("Error", tostring(err))
			break
		end
		gui:SetAttribute("Steps", steps)
		gui:SetAttribute("Pc", m:bootPc())
		gui:SetAttribute("Blocks", fetched)
		gui:SetAttribute("Seconds", math.floor(os.clock() - started))
		task.wait()
	end
end)
