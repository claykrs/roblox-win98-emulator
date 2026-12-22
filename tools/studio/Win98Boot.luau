--!nonstrict
-- Win98Boot.luau -- RvpcBoot module for the local Windows 98 Studio test place.
--
-- The client shell (roblox/client) requires this from ReplicatedStorage and gets
-- a Machine whose hard disk starts blank and is filled on demand: Ide.fetchHook
-- asks the server (Win98DiskBridge.server.luau, RemoteFunction RvpcDisk) for
-- 256 KB blocks, and the server reads them from tools/studio/disk_serve.py on
-- 127.0.0.1. The Windows disk never enters the place. Local testing only.

const ReplicatedStorage = game:GetService("ReplicatedStorage")
const Roms = script:WaitForChild("Roms")

local decode: (string) -> buffer
do
	const okEnc, Enc = pcall(function()
		return game:GetService("EncodingService")
	end)
	if okEnc and Enc then
		decode = function(s: string): buffer
			return Enc:Base64Decode(buffer.fromstring(s))
		end
	else
		const ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
		const DEC = {}
		for i = 1, 64 do
			DEC[string.byte(ALPHA, i)] = i - 1
		end
		decode = function(s: string): buffer
			local pad = 0
			if string.sub(s, -1) == "=" then
				pad += 1
			end
			if string.sub(s, -2, -2) == "=" then
				pad += 1
			end
			const out = buffer.create(#s // 4 * 3 - pad)
			local o = 0
			for i = 1, #s, 4 do
				const a, b, c, d = string.byte(s, i, i + 3)
				const n = DEC[a] * 262144 + DEC[b] * 4096 + (DEC[c] or 0) * 64 + (DEC[d] or 0)
				buffer.writeu8(out, o, n // 65536)
				if o + 1 < buffer.len(out) then
					buffer.writeu8(out, o + 1, (n // 256) % 256)
				end
				if o + 2 < buffer.len(out) then
					buffer.writeu8(out, o + 2, n % 256)
				end
				o += 3
			end
			return out
		end
	end
end

local function rom(prefix: string): buffer
	local parts, i = {}, 1
	while Roms:FindFirstChild(string.format("%s%02d", prefix, i)) do
		parts[i] = require(Roms[string.format("%s%02d", prefix, i)])
		i += 1
	end
	return decode(table.concat(parts))
end

return function(Rvpc: any)
	const disk = ReplicatedStorage:WaitForChild("RvpcDisk") :: RemoteFunction
	const info = disk:InvokeServer("info")
	const BLOCK = info.block
	const hdd = buffer.create(info.size)
	const loaded = {}
	local function ensure(off: number, len: number)
		for i = off // BLOCK, (off + len - 1) // BLOCK do
			if not loaded[i] then
				-- A dropped request must not kill the machine mid-boot: retry a
				-- few times before giving up with a readable error.
				local data = nil
				for attempt = 1, 4 do
					const ok, result = pcall(disk.InvokeServer, disk, "blk", i)
					if ok and type(result) == "buffer" then
						data = result
						break
					end
					if attempt == 4 then
						error(("disk block %d failed: %s"):format(i, tostring(result)), 0)
					end
					task.wait(0.25 * attempt)
				end
				buffer.copy(hdd, i * BLOCK, data :: buffer)
				loaded[i] = true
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
		Gameport = Rvpc.Gameport,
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
	-- A block fetch yields (InvokeServer) in the middle of an instruction; the
	-- shell calls run() every frame, so skip frames until that run resumes.
	const run = m.run
	local busy = false
	m.run = function(self, n)
		if busy then
			return 0
		end
		busy = true
		const ok, result = pcall(run, self, n)
		busy = false
		if not ok then
			error(result, 0)
		end
		return result
	end
	return m
end
