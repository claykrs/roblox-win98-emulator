--!nonstrict
-- FreeDosBoot.luau -- RvpcBoot module for the local FreeDOS Studio test place:
-- SeaBIOS + VGA BIOS + the FreeDOS boot CD, embedded as base64 chunks in Roms.

const Roms = script:WaitForChild("Roms")
const Enc = game:GetService("EncodingService")

local function blob(prefix: string): buffer
	local parts, i = {}, 1
	while Roms:FindFirstChild(string.format("%s%02d", prefix, i)) do
		parts[i] = require(Roms[string.format("%s%02d", prefix, i)])
		i += 1
	end
	return Enc:Base64Decode(buffer.fromstring(table.concat(parts)))
end

return function(Rvpc: any)
	return Rvpc.Machine.new({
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
		Xms = Rvpc.Xms,
		Uart = Rvpc.Uart,
		Lpt = Rvpc.Lpt,
		Gameport = Rvpc.Gameport,
	}, {
		memorySize = 16 * 1024 * 1024,
		cpu = { cpuLevel = "486" },
		rom = blob("Bios"),
		vgaRom = blob("VgaBios"),
		cdrom = blob("Cd"),
	})
end
