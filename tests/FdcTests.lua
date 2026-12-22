--!nonstrict
-- FdcTests.lua -- 82077AA register/command, DMA and IRQ behavior.

const band, rshift = bit32.band, bit32.rshift
const Fdc = require("../core/Fdc")
const Dma = require("../core/Dma")
const Memory = require("../core/Memory")
const Machine = require("../core/Machine")
const Cpu = require("../core/Cpu")
const Pic = require("../core/Pic")
const Cmos = require("../core/Cmos")
const Snapshot = require("../core/Snapshot")

const TESTS = {}
const BASE = 0x3F0

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function makeImage()
	const image = buffer.create(Fdc.DRIVE_SIZE)
	for index = 0, 511 do
		buffer.writeu8(image, index, index % 251)
	end
	for index = 0, 511 do
		buffer.writeu8(image, 512 + index, (index * 3 + 7) % 256)
	end
	return image
end

local function newDma()
	const memory = Memory.new(1024 * 1024)
	const dma = Dma.new({
		read8 = function(address)
			return memory:read8(address)
		end,
		read16 = function(address)
			return memory:read16(address)
		end,
		write8 = function(address, value)
			memory:write8(address, value)
		end,
		write16 = function(address, value)
			memory:write16(address, value)
		end,
	})
	return dma, memory
end

local function fresh(config)
	const image = config and config.floppy
	const dma, memory = newDma()
	local captured = nil
	const fdc = Fdc.new({
		floppy = image,
		writeProtected = config and config.writeProtected,
		dma = dma,
		dirty = function(drive, lba, count)
			captured = { drive = drive, lba = lba, count = count }
		end,
	})
	return fdc, dma, memory, captured
end

local function wr(fdc, reg, value)
	fdc:out8(BASE + reg, value)
end

local function rd(fdc, reg)
	return fdc:in8(BASE + reg)
end

local function send(fdc, ...)
	const args = { ... }
	for _, value in ipairs(args) do
		local guard = 0
		while band(rd(fdc, 4), 0x80) == 0 and guard < 1000 do
			guard += 1
		end
		wr(fdc, 5, value)
	end
end

local function result(fdc, count)
	const out = {}
	for index = 1, count do
		local guard = 0
		while band(rd(fdc, 4), 0x80) == 0 and guard < 1000 do
			guard += 1
		end
		out[index] = rd(fdc, 5)
	end
	return out
end

local function resetController(fdc)
	wr(fdc, 2, 0x00)
	wr(fdc, 2, 0x0C)
	const irq = fdc:takeIrq()
	for _ = 1, 4 do
		send(fdc, 0x08)
		result(fdc, 2)
	end
	return irq
end

local function programChannel(dma, address, count, mode)
	dma:out8(0x0C, 0)
	dma:out8(0x04, band(address, 0xFF))
	dma:out8(0x04, band(rshift(address, 8), 0xFF))
	dma:out8(0x0C, 0)
	dma:out8(0x05, band(count - 1, 0xFF))
	dma:out8(0x05, band(rshift(count - 1, 8), 0xFF))
	dma:out8(0x81, band(rshift(address, 16), 0xFF))
	dma:out8(0x0B, mode)
	dma:out8(0x0A, 0x02) -- clear mask bit 2
end

T("reset_version_and_irq_latch", function(expect)
	const fdc = fresh({ floppy = makeImage() })
	expect(resetController(fdc), "reset did not raise IRQ6")
	expect(not fdc:takeIrq(), "IRQ latch did not clear")
	send(fdc, 0x10)
	const version = result(fdc, 1)
	expect(version[1] == 0x90, ("VERSION=%02X"):format(version[1]))
	expect(not fdc:takeIrq(), "VERSION raised IRQ")
end)

T("specify_recalibrate_seek_read_id", function(expect)
	const fdc = fresh({ floppy = makeImage() })
	resetController(fdc)

	send(fdc, 0x03, 0xAF, 0x02)
	expect(band(rd(fdc, 4), 0x80) ~= 0, "SPECIFY left controller not ready")
	expect(not fdc:takeIrq(), "SPECIFY raised IRQ")

	send(fdc, 0x07, 0x00)
	expect(fdc:takeIrq(), "RECALIBRATE did not raise IRQ")
	send(fdc, 0x08)
	local sense = result(fdc, 2)
	expect(band(sense[1], 0x20) ~= 0, ("RECAL ST0=%02X"):format(sense[1]))
	expect(sense[2] == 0, ("RECAL PCN=%02X"):format(sense[2]))

	send(fdc, 0x04, 0x00)
	const st3 = result(fdc, 1)
	expect(band(st3[1], 0x20) ~= 0, ("ST3 ready=%02X"):format(st3[1]))
	expect(band(st3[1], 0x08) ~= 0, "ST3 two-sided missing")

	send(fdc, 0x0A, 0x00)
	expect(fdc:takeIrq(), "READ ID did not raise IRQ")
	const id = result(fdc, 7)
	expect(band(id[1], 0xC0) == 0, ("READ ID ST0=%02X"):format(id[1]))
	expect(id[4] == 0 and id[5] == 0 and id[6] == 1 and id[7] == 2, "READ ID CHRN")

	send(fdc, 0x0F, 0x00, 0x0A)
	expect(fdc:takeIrq(), "SEEK did not raise IRQ")
	send(fdc, 0x08)
	sense = result(fdc, 2)
	expect(sense[2] == 10, ("SEEK PCN=%02X"):format(sense[2]))
end)

T("read_data_dma2", function(expect)
	const image = makeImage()
	const fdc, dma, memory = fresh({ floppy = image })
	resetController(fdc)
	wr(fdc, 2, 0x1C) -- motor A + IRQ/DMA + normal reset
	programChannel(dma, 0x1000, 512, 0x46) -- single, increment, memory write

	send(fdc, 0x06, 0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0x1B, 0xFF)
	expect(fdc:takeIrq(), "READ DATA did not raise IRQ")
	const status = result(fdc, 7)
	expect(band(status[1], 0xC0) == 0, ("READ ST0=%02X"):format(status[1]))
	expect(status[2] == 0 and status[3] == 0, "READ status")
	for index = 0, 511 do
		if memory:read8(0x1000 + index) ~= buffer.readu8(image, index) then
			expect(false, "DMA read differs at " .. index)
			return
		end
	end
	expect(true, "DMA read data")
	expect(not fdc:takeIrq(), "READ IRQ did not clear")
end)

T("write_data_dma2_and_dirty", function(expect)
	const image = makeImage()
	const fdc, dma, memory = fresh({ floppy = image })
	resetController(fdc)
	wr(fdc, 2, 0x1C)
	for index = 0, 511 do
		memory:write8(0x2000 + index, (index * 5 + 11) % 256)
	end
	programChannel(dma, 0x2000, 512, 0x4A) -- single, increment, memory read

	send(fdc, 0x05, 0x00, 0x00, 0x00, 0x02, 0x02, 0x02, 0x1B, 0xFF)
	expect(fdc:takeIrq(), "WRITE DATA did not raise IRQ")
	const status = result(fdc, 7)
	expect(band(status[1], 0xC0) == 0, ("WRITE ST0=%02X"):format(status[1]))
	for index = 0, 511 do
		if buffer.readu8(image, 512 + index) ~= memory:read8(0x2000 + index) then
			expect(false, "DMA write differs at " .. index)
			return
		end
	end
	expect(true, "DMA write data")
	expect(fdc:driveDirty(0), "write did not set dirty flag")
	expect(fdc.drives[1].dirtyFirstSector == 1, "dirty first sector")
end)

T("write_protect_and_missing_drive", function(expect)
	const image = makeImage()
	const wp = fresh({ floppy = image, writeProtected = true })
	resetController(wp)
	wr(wp, 2, 0x1C)
	send(wp, 0x05, 0x00, 0x00, 0x00, 0x02, 0x02, 0x02, 0x1B, 0xFF)
	expect(wp:takeIrq(), "write-protected WRITE did not raise IRQ")
	const wpStatus = result(wp, 7)
	expect(band(wpStatus[1], 0x40) ~= 0, ("WP ST0=%02X"):format(wpStatus[1]))
	expect(band(wpStatus[2], 0x02) ~= 0, ("WP ST1=%02X"):format(wpStatus[2]))
	expect(not wp:driveDirty(0), "write-protected write dirtied image")

	const none = fresh({})
	resetController(none)
	send(none, 0x0A, 0x00)
	expect(none:takeIrq(), "missing drive READ ID did not raise IRQ")
	const missing = result(none, 7)
	expect(band(missing[1], 0x40) ~= 0, ("missing ST0=%02X"):format(missing[1]))
	expect(band(missing[2], 0x01) ~= 0, ("missing ST1=%02X"):format(missing[2]))
	send(none, 0x04, 0x00)
	const missingSt3 = result(none, 1)
	expect(band(missingSt3[1], 0x20) == 0, "missing drive reported ready")
end)

T("configure_lock_dumpreg_invalid_format", function(expect)
	const image = makeImage()
	const fdc, dma, memory = fresh({ floppy = image })
	resetController(fdc)

	send(fdc, 0x13, 0x00, 0x0F, 0x00)
	send(fdc, 0x12, 0x00)
	send(fdc, 0x94) -- LOCK, then UNLOCK: one result byte each
	expect(result(fdc, 1)[1] == 0x10, "LOCK result")
	send(fdc, 0x14)
	expect(result(fdc, 1)[1] == 0x00, "UNLOCK result")
	expect(not fdc:takeIrq(), "configuration commands raised IRQ")
	send(fdc, 0x0E)
	const dump = result(fdc, 10)
	expect(dump[1] ~= nil and dump[10] ~= nil, "DUMPREG result length")

	send(fdc, 0xFF)
	const invalid = result(fdc, 1)
	expect(invalid[1] == 0x80, ("INVALID=%02X"):format(invalid[1]))

	wr(fdc, 2, 0x1C)
	for index = 0, 7 do
		memory:write8(0x3000 + index, index % 8)
	end
	-- C/H/R/N descriptors for sector 1 and 2
	memory:write8(0x3000, 0)
	memory:write8(0x3001, 0)
	memory:write8(0x3002, 1)
	memory:write8(0x3003, 2)
	memory:write8(0x3004, 0)
	memory:write8(0x3005, 0)
	memory:write8(0x3006, 2)
	memory:write8(0x3007, 2)
	programChannel(dma, 0x3000, 8, 0x4A)
	send(fdc, 0x0D, 0x00, 0x02, 0x02, 0x6C, 0xE5)
	expect(fdc:takeIrq(), "FORMAT TRACK did not raise IRQ")
	const formatStatus = result(fdc, 7)
	expect(band(formatStatus[1], 0xC0) == 0, ("FORMAT ST0=%02X"):format(formatStatus[1]))
	expect(buffer.readu8(image, 0) == 0xE5 and buffer.readu8(image, 512) == 0xE5, "FORMAT fill")
end)

T("machine_routes_fdc_and_irq6", function(expect)
	const image = makeImage()
	const m = Machine.new({
		Memory = Memory,
		Cpu = Cpu,
		Pic = Pic,
		Cmos = Cmos,
		Dma = Dma,
		Fdc = Fdc,
	}, {
		memorySize = 1024 * 1024,
		floppy = { image = image },
	})
	const cpu = m.cpu
	cpu:loadSeg("cs", 0x600)
	cpu.ip = 0x100
	cpu.halted = false
	const code = {
		0xBA,
		0xF2,
		0x03, -- MOV DX,0x3F2
		0xB0,
		0x00, -- MOV AL,0
		0xEE, -- OUT DX,AL   (enter reset)
		0xB0,
		0x0C, -- MOV AL,0x0C
		0xEE, -- OUT DX,AL   (leave reset, IRQ6)
		0xF4, -- HLT
	}
	for index, byte in ipairs(code) do
		m.mem:write8(0x6000 + 0x100 + index - 1, byte)
	end
	m:run(100)
	expect(m.fdc ~= nil, "machine did not create an FDC")
	expect(m.fdc.dor == 0x0C, ("FDC DOR=%02X"):format(m.fdc.dor))
	expect(m.fdc.drives[1].motor == false, "motor A unexpectedly on")
	expect(band(m.pic.master.irr, 0x40) ~= 0, "IRQ6 not raised through the PIC")
	expect(m.cmos.floppyType == 0x40, ("CMOS 0x10=%02X"):format(m.cmos.floppyType))
end)

T("verify_checks_sectors_and_returns_a_result_phase", function(expect)
	const fdc = fresh({ floppy = makeImage() })
	resetController(fdc)
	send(fdc, 0x16, 0x00, 0, 0, 1, 2, 18, 0x1B, 0xFF)
	expect(fdc:takeIrq(), "VERIFY raised no IRQ")
	expect(rd(fdc, 4) == 0xD0, ("MSR=%02X"):format(rd(fdc, 4)))
	local status = result(fdc, 7)
	expect(status[1] == 0 and status[2] == 0, "VERIFY status")
	expect(status[4] == 1 and status[5] == 0 and status[6] == 1, "VERIFY end position")
	expect(rd(fdc, 4) == 0x80, "not idle after the results")
	send(fdc, 0x16, 0x80, 0, 0, 3, 2, 18, 0x1B, 2) -- EC: two sectors
	status = result(fdc, 7)
	expect(status[4] == 0 and status[6] == 5, "VERIFY with a sector count")
	fdc:takeIrq()
	send(fdc, 0x16, 0x01, 0, 0, 1, 2, 18, 0x1B, 0xFF) -- drive B is empty
	expect(band(result(fdc, 7)[1], 0x41) == 0x41, "VERIFY on an empty drive")
end)

T("specify_nd_selects_pio_transfers", function(expect)
	const image = makeImage()
	const fdc, dma, memory = fresh({ floppy = image })
	resetController(fdc)
	wr(fdc, 2, 0x1C)
	programChannel(dma, 0x1000, 512, 0x46)
	send(fdc, 0x03, 0xAF, 0x03) -- ND = 1
	send(fdc, 0x46, 0x00, 0, 0, 2, 2, 2, 0x1B, 0xFF)
	expect(rd(fdc, 4) == 0xF0, ("PIO read MSR=%02X"):format(rd(fdc, 4)))
	const data = result(fdc, 512)
	expect(data[1] == 7 and data[2] == 10, "PIO data")
	expect(result(fdc, 7)[1] == 0, "PIO status")
	expect(memory:read8(0x1001) == 0, "DMA ran in non-DMA mode")
	fdc:takeIrq()
	send(fdc, 0x03, 0xAF, 0x02)
	send(fdc, 0x46, 0x00, 0, 0, 2, 2, 2, 0x1B, 0xFF)
	expect(rd(fdc, 4) == 0xD0 and memory:read8(0x1001) == 10, "DMA read after ND = 0")
	result(fdc, 7)
	send(fdc, 0x0E)
	const dump = result(fdc, 10)
	expect(dump[5] == 0xAF and dump[6] == 0x02 and dump[7] == 2, "DUMPREG parameters")
end)

T("sense_interrupt_sequences", function(expect)
	const fdc = fresh({ floppy = makeImage() })
	local function sense()
		send(fdc, 0x08)
		const st0 = rd(fdc, 5)
		return st0, if rd(fdc, 4) == 0xD0 then rd(fdc, 5) else nil
	end
	local function checkReset(label)
		expect(fdc:takeIrq(), label .. " IRQ")
		for unit = 0, 3 do
			const st0, pcn = sense()
			expect(
				st0 == 0xC0 + unit and pcn == 0,
				("%s unit %d ST0=%02X"):format(label, unit, st0)
			)
		end
		const st0, pcn = sense()
		expect(st0 == 0x80 and pcn == nil, label .. ": sense without an interrupt")
	end
	wr(fdc, 2, 0x00)
	expect(rd(fdc, 4) == 0x00, "ready while held in reset")
	wr(fdc, 2, 0x0C)
	checkReset("DOR reset")
	wr(fdc, 4, 0x80)
	checkReset("DSR reset")
	send(fdc, 0x0F, 0x04, 12)
	const st0, pcn = sense()
	expect(st0 == 0x24 and pcn == 12, "SEEK sense")
end)

T("dma_terminal_count_ends_a_read_before_eot", function(expect)
	const image = makeImage()
	buffer.writeu8(image, 17 * 512, 0x71)
	buffer.writeu8(image, 18 * 512, 0x72)
	const fdc, dma, memory = fresh({ floppy = image })
	resetController(fdc)
	wr(fdc, 2, 0x1C)
	programChannel(dma, 0x1000, 1024, 0x46)
	send(fdc, 0xE6, 0x00, 0, 0, 1, 2, 18, 0x1B, 0xFF)
	local status = result(fdc, 7)
	expect(status[1] == 0 and status[6] == 3, ("ST0=%02X R=%d"):format(status[1], status[6]))
	expect(memory:read8(0x1200) == 7 and memory:read8(0x1400) == 0, "transfer length")

	-- MT carries on to side 1 after the last sector of side 0.
	programChannel(dma, 0x2000, 1024, 0x46)
	send(fdc, 0xE6, 0x00, 0, 0, 18, 2, 18, 0x1B, 0xFF)
	status = result(fdc, 7)
	expect(band(status[1], 0xC0) == 0 and status[4] == 0, "MT status")
	expect(status[5] == 1 and status[6] == 2, ("MT end H=%d R=%d"):format(status[5], status[6]))
	expect(memory:read8(0x2000) == 0x71 and memory:read8(0x2200) == 0x72, "MT data")
	expect(fdc.drives[1].track == 0, "a read moved the head")
end)

T("units_without_a_drive_and_random_writes_never_throw", function(expect)
	const fdc = fresh({ floppy = makeImage() })
	wr(fdc, 2, 0x0E) -- select unit 2
	expect(rd(fdc, 7) == 0x80, "disk change on an absent unit")
	for register = 0, 7 do
		rd(fdc, register)
	end
	local seed = 7
	const ok, err = pcall(function()
		for _ = 1, 30000 do
			seed = (seed * 1103515245 + 12345) % 0x80000000
			const value = rshift(seed, 16)
			if band(value, 0x700) == 0 then
				wr(fdc, 2, value)
			elseif band(value, 0x400) ~= 0 then
				rd(fdc, band(value, 7))
			else
				wr(fdc, 5, value)
			end
		end
	end)
	expect(ok, tostring(err))
end)

-- An image whose every sector starts with its own number.
local function numbered(sectors)
	const image = buffer.create(sectors * 160 * 512)
	for lba = 0, sectors * 160 - 1 do
		buffer.writeu16(image, lba * 512, lba)
	end
	return image
end

-- READ through DMA: the seven result bytes and the first word of each sector.
local function readSectors(fdc, dma, memory, command, c, h, r, eot, count)
	programChannel(dma, 0x4000, count * 512, 0x46)
	send(fdc, command, h * 4, c, h, r, 2, eot, 0x1B, 0xFF)
	fdc:takeIrq()
	const words = {}
	for index = 0, count - 1 do
		words[index + 1] = memory:read16(0x4000 + index * 512)
	end
	return result(fdc, 7), words
end

T("disk_formats_have_their_own_track_length_and_data_rate", function(expect)
	-- { sectors per track, its data rate code, a rate it cannot be read at }
	for _, format in { { 9, 2, 0 }, { 18, 0, 2 }, { 21, 0, 1 } } do
		const spt, rate, wrongRate = format[1], format[2], format[3]
		const name = spt .. " sectors: "
		const fdc, dma, memory = fresh({ floppy = numbered(spt) })
		resetController(fdc)
		wr(fdc, 2, 0x1C)

		wr(fdc, 7, wrongRate)
		send(fdc, 0x4A, 0x04)
		local status = result(fdc, 7)
		expect(status[1] == 0x44 and status[2] == 0x01, name .. "READ ID at the wrong rate")
		status = readSectors(fdc, dma, memory, 0x46, 0, 0, 1, spt, 1)
		expect(status[1] == 0x40 and status[2] == 0x01, name .. "READ at the wrong rate")

		wr(fdc, 7, rate)
		for id = 1, spt + 1 do
			send(fdc, 0x4A, 0x00)
			status = result(fdc, 7)
			expect(status[1] == 0 and status[6] == (id - 1) % spt + 1, name .. "header " .. id)
		end

		-- With MT the sector after the last one is on side 1.
		local words
		status, words = readSectors(fdc, dma, memory, 0xC6, 3, 0, spt, spt, 2)
		expect(status[1] == 0x04 and status[5] == 1 and status[6] == 2, name .. "MT status")
		expect(words[1] == 7 * spt - 1 and words[2] == 7 * spt, name .. "MT data")

		-- The last sector of the disk; the one after it does not exist.
		status, words = readSectors(fdc, dma, memory, 0x46, 79, 1, spt, spt, 1)
		expect(status[1] == 0x04 and words[1] == spt * 160 - 1, name .. "last sector")
		status = readSectors(fdc, dma, memory, 0x46, 0, 0, spt + 1, spt + 1, 1)
		expect(status[1] == 0x40 and status[2] == 0x04, name .. "a sector past the track")

		send(fdc, 0x4A, 0x00)
		expect(result(fdc, 7)[6] == 1, name .. "READ ID after a missing sector")

		-- A transfer past the end moves the sectors that are there, then fails.
		memory:write16(0x4400, 0xBEEF)
		status, words = readSectors(fdc, dma, memory, 0xC6, 2, 0, spt - 1, spt + 3, 5)
		expect(status[1] == 0x40 and status[2] == 0x04, name .. "track end on side 0")
		expect(status[4] == 2 and status[6] == spt + 1, name .. "the missing sector")
		expect(words[1] == 5 * spt - 2 and words[2] == 5 * spt - 1, name .. "its data")
		expect(words[3] == 0xBEEF, name .. "data after the track's end")
	end
end)

local function formatTrack(fdc, dma, memory, c, h, sectors)
	for r = 1, sectors do
		const at = 0x3000 + (r - 1) * 4
		memory:write8(at, c)
		memory:write8(at + 1, h)
		memory:write8(at + 2, r)
		memory:write8(at + 3, 2)
	end
	programChannel(dma, 0x3000, sectors * 4, 0x4A)
	send(fdc, 0x0F, h * 4, c)
	send(fdc, 0x08)
	result(fdc, 2)
	send(fdc, 0x4D, h * 4, 2, sectors, 0x54, 0xF6)
	fdc:takeIrq()
	return result(fdc, 7)
end

T("formatting_the_first_track_sets_the_disk_format", function(expect)
	const fdc, dma, memory = fresh({ floppy = numbered(18) })
	resetController(fdc)
	wr(fdc, 2, 0x1C)
	expect(#fdc:floppyImage(0) == 1474560, "1.44 MB image size")

	wr(fdc, 7, 2)
	expect(formatTrack(fdc, dma, memory, 5, 0, 9)[1] == 0x40, "another format in mid-disk")
	expect(#fdc:floppyImage(0) == 1474560, "a refused track changed the format")
	for c = 0, 1 do
		for h = 0, 1 do
			expect(formatTrack(fdc, dma, memory, c, h, 9)[1] == h * 4, "720 KB track")
		end
	end
	const image = fdc:floppyImage(0)
	expect(#image == 737280, "720 KB image size")
	expect(string.sub(image, 1, 36 * 512) == string.rep(string.char(0xF6), 36 * 512), "720 KB fill")
	expect(string.byte(image, 36 * 512 + 1) == 36, "a track that was not formatted")
	expect(readSectors(fdc, dma, memory, 0x46, 1, 0, 9, 9, 1)[1] == 0, "720 KB read")
	expect(fdc:driveDirty(0), "formatting did not dirty the disk")

	wr(fdc, 7, 0)
	expect(formatTrack(fdc, dma, memory, 0, 0, 18)[1] == 0, "back to 1.44 MB")
	expect(#fdc:floppyImage(0) == 1474560, "size after formatting back")

	-- A 720 KB disk cannot hold 1.44 MB.
	fdc:insertFloppy(0, numbered(9))
	expect(formatTrack(fdc, dma, memory, 0, 0, 18)[1] == 0x40, "1.44 MB on a 720 KB disk")
	expect(#fdc:floppyImage(0) == 737280, "the 720 KB disk changed")
end)

T("disks_go_in_and_out_of_the_drive", function(expect)
	const fdc, dma, memory = fresh({ floppy = numbered(18) })
	resetController(fdc)
	wr(fdc, 2, 0x1C)
	send(fdc, 0x0F, 0x00, 1)
	expect(rd(fdc, 7) == 0x00, "a step clears disk change")

	fdc:ejectFloppy(0)
	send(fdc, 0x0F, 0x00, 2)
	expect(rd(fdc, 7) == 0x80, "disk change stays on while the drive is empty")
	expect(fdc:floppyImage(0) == nil, "an empty drive has an image")
	expect(readSectors(fdc, dma, memory, 0x46, 0, 0, 1, 18, 1)[1] == 0x40, "read without a disk")

	fdc:insertFloppy(0, numbered(9), true)
	expect(rd(fdc, 7) == 0x80, "disk change after inserting")
	send(fdc, 0x0F, 0x00, 0)
	expect(rd(fdc, 7) == 0x00, "a step clears it again")
	send(fdc, 0x04, 0x00)
	expect(band(result(fdc, 1)[1], 0x40) ~= 0, "write protection in ST3")
	wr(fdc, 7, 2)
	send(fdc, 0x45, 0x00, 0, 0, 1, 2, 9, 0x1B, 0xFF)
	expect(result(fdc, 7)[2] == 0x02, "a write to a protected disk")
	expect(formatTrack(fdc, dma, memory, 0, 0, 9)[2] == 0x02, "formatting a protected disk")
end)

T("pio_writes_stop_at_the_end_of_the_track", function(expect)
	const fdc = fresh({ floppy = numbered(9) })
	resetController(fdc)
	wr(fdc, 2, 0x1C)
	wr(fdc, 7, 2)
	send(fdc, 0x03, 0xAF, 0x03) -- SPECIFY: no DMA
	send(fdc, 0x45, 0x00, 0, 0, 8, 2, 11, 0x1B, 0xFF)
	for _ = 1, 1024 do
		wr(fdc, 5, 0x77)
	end
	const status = result(fdc, 7)
	expect(status[1] == 0x40 and status[2] == 0x04 and status[6] == 10, "write past the track")
	const image = fdc.drives[1].image
	expect(buffer.readu8(image, 8 * 512) == 0x77, "the sector that is there")
	expect(buffer.readu16(image, 9 * 512) == 9, "side 1 was overwritten")

	-- The disk is taken out before the last byte: nothing reaches the next one.
	send(fdc, 0x45, 0x00, 0, 0, 1, 2, 1, 0x1B, 0xFF)
	wr(fdc, 5, 0x55)
	const other = numbered(9)
	fdc:insertFloppy(0, other)
	for _ = 2, 512 do
		wr(fdc, 5, 0x55)
	end
	expect(result(fdc, 7)[1] == 0x40, "a write to a disk that is gone")
	expect(buffer.readu8(other, 4) == 0 and not fdc:driveDirty(0), "the next disk was written")
end)

T("a_format_that_gets_no_data_leaves_the_disk", function(expect)
	const fdc, dma = fresh({ floppy = numbered(18) })
	resetController(fdc)
	wr(fdc, 2, 0x1C)
	wr(fdc, 7, 2)
	dma:out8(0x0A, 0x06) -- mask channel 2
	send(fdc, 0x4D, 0x00, 2, 9, 0x54, 0xF6)
	expect(result(fdc, 7)[2] == 0x10, "a format without DMA")
	expect(#fdc:floppyImage(0) == 1474560, "the format changed")
end)

local function floppyMachine(floppy)
	return Machine.new(
		{ Memory = Memory, Cpu = Cpu, Pic = Pic, Dma = Dma, Fdc = Fdc, Cmos = Cmos },
		{ memorySize = 1024 * 1024, floppy = floppy }
	)
end

T("checkpoints_keep_the_disk_in_the_drive", function(expect)
	local function boot()
		return floppyMachine({ image = numbered(18) })
	end
	const live = boot()
	live.fdc:insertFloppy(0, numbered(9), true)
	const restored = boot()
	Snapshot.apply(restored, Snapshot.capture(live, boot()))
	const drive = restored.fdc.drives[1]
	expect(drive.sectors == 9 and drive.writeProtected, "the disk's format")
	expect(restored.fdc:floppyImage(0) == live.fdc:floppyImage(0), "the disk's contents")

	live.fdc:ejectFloppy(0)
	const empty = boot()
	Snapshot.apply(empty, Snapshot.capture(live, boot()))
	expect(empty.fdc.drives[1].image == nil, "the empty drive")
end)

T("an_empty_drive_is_in_the_cmos", function(expect)
	const m = floppyMachine({})
	m.cmos:out8(0x70, 0x10)
	expect(m.cmos:in8(0x71) == 0x40, "drive A: is not a 1.44 MB drive")
end)

T("controller_reset_leaves_the_disk_change_line", function(expect)
	const fdc = fresh({ floppy = makeImage() })
	resetController(fdc)
	wr(fdc, 2, 0x1C)
	expect(rd(fdc, 7) == 0x80, "new disk")
	send(fdc, 0x0F, 0x00, 1)
	expect(rd(fdc, 7) == 0x00, "a step clears disk change")
	resetController(fdc)
	expect(rd(fdc, 7) == 0x00, "reset reported a disk change")
end)

T("clocked_commands_take_time", function(expect)
	const dma, memory = newDma()
	const fdc = Fdc.new({ floppy = makeImage(), dma = dma, clocked = true })
	resetController(fdc)

	send(fdc, 0x0F, 0x00, 0x02) -- seek to track 2
	expect(rd(fdc, 4) == 0x81 and not fdc:takeIrq(), "the seek ended at once")
	fdc:advance(1000)
	expect(not fdc:takeIrq(), "the seek ended early")
	fdc:advance(3000)
	expect(fdc:takeIrq() and rd(fdc, 4) == 0x80, "the seek never ended")
	send(fdc, 0x08)
	const sense = result(fdc, 2)
	expect(sense[1] == 0x20 and sense[2] == 2, "seek status")

	-- Windows 98 reads two headers back to back; each interrupt must come after
	-- the driver had time to wait for it.
	for id = 1, 2 do
		send(fdc, 0x4A, 0x00)
		expect(rd(fdc, 4) == 0x10 and not fdc:takeIrq(), "READ ID ended at once")
		fdc:advance(4000)
		expect(fdc:takeIrq() and rd(fdc, 4) == 0xD0, "READ ID never ended")
		const header = result(fdc, 7)
		expect(header[4] == 2 and header[6] == id, "header " .. id)
	end

	programChannel(dma, 0x2000, 1024, 0x46)
	send(fdc, 0xE6, 0x00, 0x00, 0x00, 0x01, 0x02, 0x12, 0x1B, 0xFF)
	fdc:advance(4000)
	expect(not fdc:takeIrq(), "two sectors read in the time of one")
	fdc:advance(4000)
	expect(fdc:takeIrq() and memory:read8(0x2201) == 10, "the read never ended")
	result(fdc, 7)

	-- Two turns of the disk pass before the controller gives up.
	wr(fdc, 7, 2)
	send(fdc, 0x4A, 0x00)
	fdc:advance(100000)
	expect(not fdc:takeIrq(), "the search ended early")
	fdc:advance(20000)
	expect(fdc:takeIrq() and result(fdc, 7)[2] == 0x01, "the search never ended")

	-- Without a disk no index hole comes by; only a reset ends the command.
	const image = fdc.drives[1].image
	fdc:ejectFloppy(0)
	send(fdc, 0x4A, 0x00)
	fdc:advance(100000000)
	expect(rd(fdc, 4) == 0x10 and not fdc:takeIrq(), "a search ended in an empty drive")
	expect(resetController(fdc) and rd(fdc, 4) == 0x80, "a reset did not end the search")
	fdc:insertFloppy(0, image)
	wr(fdc, 2, 0x1C)

	send(fdc, 0x4A, 0x00)
	wr(fdc, 2, 0x00) -- a reset drops the command
	wr(fdc, 2, 0x0C)
	fdc:takeIrq()
	fdc:advance(4000)
	expect(not fdc:takeIrq() and rd(fdc, 4) == 0x80, "a dropped command still ended")
end)

return TESTS
