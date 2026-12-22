--!nonstrict
-- IdeTests.lua -- ATA PIO, MBR parsing and ATAPI PACKET/READ(10).

const fs = require("@lune/fs")
const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift
const Ide = require("../core/Ide")
const Memory = require("../core/Memory")
const Cpu = require("../core/Cpu")
const Pic = require("../core/Pic")
const Cmos = require("../core/Cmos")
const Machine = require("../core/Machine")

const TESTS = {}

-- The live ISO is copyrighted media and is not present in CI. Real-media
-- checks register only when the file exists locally.
local function loadRealIso()
	const path = "media/FD13LIVE.iso"
	local existsOk, exists = pcall(fs.isFile, path)
	if not existsOk or not exists then
		return nil
	end
	local readOk, contents = pcall(fs.readFile, path)
	if not readOk then
		return nil
	end
	return buffer.fromstring(contents)
end

const realIso = loadRealIso()

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function be32(buf, offset)
	return bor(
		lshift(buffer.readu8(buf, offset), 24),
		lshift(buffer.readu8(buf, offset + 1), 16),
		lshift(buffer.readu8(buf, offset + 2), 8),
		buffer.readu8(buf, offset + 3)
	)
end

local function be16(buf, offset)
	return bor(lshift(buffer.readu8(buf, offset), 8), buffer.readu8(buf, offset + 1))
end

local function le16(buf, offset)
	return bor(buffer.readu8(buf, offset), lshift(buffer.readu8(buf, offset + 1), 8))
end

local function le32(buf, offset)
	return bor(
		buffer.readu8(buf, offset),
		lshift(buffer.readu8(buf, offset + 1), 8),
		lshift(buffer.readu8(buf, offset + 2), 16),
		lshift(buffer.readu8(buf, offset + 3), 24)
	)
end

local function expectAscii(expect, buf, offset, text)
	for index = 1, #text do
		const got = buffer.readu8(buf, offset + index - 1)
		const want = string.byte(text, index)
		expect(
			got == want,
			string.format("ASCII at %d: got %02X want %02X", offset + index - 1, got, want)
		)
	end
end

local function compareBytes(expect, label, got, gotOffset, want, wantOffset, count)
	local mismatches = 0
	for index = 0, count - 1 do
		if buffer.readu8(got, gotOffset + index) ~= buffer.readu8(want, wantOffset + index) then
			mismatches += 1
		end
	end
	expect(mismatches == 0, label .. " mismatches=" .. mismatches)
end

local function selectDrive(ide, slave)
	ide:out8(0x1F6, if slave then 0xF0 else 0xE0)
end

local function readWords(ide, count)
	const words = {}
	for index = 1, count do
		words[index] = ide:in16(0x1F0)
	end
	return words
end

local function readBytes(ide, count)
	local out = buffer.create(count)
	local index = 0
	while index + 1 < count do
		buffer.writeu16(out, index, ide:in16(0x1F0))
		index += 2
	end
	if index < count then
		buffer.writeu8(out, index, ide:in8(0x1F0))
	end
	return out
end

local function submitPacket(ide, packet, length)
	for index = 0, (length or 12) - 1, 2 do
		ide:out16(0x1F0, bor(packet[index + 1] or 0, lshift(packet[index + 2] or 0, 8)))
	end
end

local function sendPacket(ide, packet, length)
	selectDrive(ide, true)
	ide:out8(0x1F7, 0xA0)
	submitPacket(ide, packet, length)
	return ide:in8(0x1F7)
end

local function requestSense(ide)
	const status = sendPacket(ide, { 0x03, 0, 0, 0, 18, 0, 0, 0, 0, 0, 0, 0 })
	return status, readBytes(ide, 18)
end

local function readLba(ide, lba, count, opcode)
	local packet = { opcode or 0x28 }
	if opcode == 0x88 then
		for index = 1, 16 do
			packet[index] = 0
		end
		packet[1] = 0x88
		packet[3] = band(rshift(lba, 56), 0xFF)
		packet[4] = band(rshift(lba, 48), 0xFF)
		packet[5] = band(rshift(lba, 40), 0xFF)
		packet[6] = band(rshift(lba, 32), 0xFF)
		packet[7] = band(rshift(lba, 24), 0xFF)
		packet[8] = band(rshift(lba, 16), 0xFF)
		packet[9] = band(rshift(lba, 8), 0xFF)
		packet[10] = band(lba, 0xFF)
		packet[11] = band(rshift(count, 24), 0xFF)
		packet[12] = band(rshift(count, 16), 0xFF)
		packet[13] = band(rshift(count, 8), 0xFF)
		packet[14] = band(count, 0xFF)
		const status = sendPacket(ide, packet, 16)
		return status, readBytes(ide, count * 2048)
	elseif opcode == 0xA8 then
		for index = 1, 12 do
			packet[index] = 0
		end
		packet[1] = 0xA8
		packet[3] = band(rshift(lba, 24), 0xFF)
		packet[4] = band(rshift(lba, 16), 0xFF)
		packet[5] = band(rshift(lba, 8), 0xFF)
		packet[6] = band(lba, 0xFF)
		packet[7] = band(rshift(count, 24), 0xFF)
		packet[8] = band(rshift(count, 16), 0xFF)
		packet[9] = band(rshift(count, 8), 0xFF)
		packet[10] = band(count, 0xFF)
		const status = sendPacket(ide, packet)
		return status, readBytes(ide, count * 2048)
	end
	for index = 1, 12 do
		packet[index] = 0
	end
	packet[1] = 0x28
	packet[3] = band(rshift(lba, 24), 0xFF)
	packet[4] = band(rshift(lba, 16), 0xFF)
	packet[5] = band(rshift(lba, 8), 0xFF)
	packet[6] = band(lba, 0xFF)
	packet[8] = band(rshift(count, 8), 0xFF)
	packet[9] = band(count, 0xFF)
	const status = sendPacket(ide, packet)
	return status, readBytes(ide, count * 2048)
end

local function makeHdd()
	local hdd = buffer.create(1024 * 1024)
	buffer.writeu8(hdd, 446, 0x80) -- bootable
	buffer.writeu8(hdd, 446 + 4, 0x06) -- FAT16
	buffer.writeu32(hdd, 446 + 8, 63)
	buffer.writeu32(hdd, 446 + 12, 100)
	buffer.writeu16(hdd, 510, 0xAA55)
	for index = 0, 15 do
		buffer.writeu8(hdd, 63 * 512 + index, 0xA0 + index)
	end
	return hdd
end

local function makeIso()
	local iso = buffer.create(64 * 1024)
	for index = 0, 2047 do
		buffer.writeu8(iso, index, index % 251)
	end
	buffer.writeu8(iso, 0, 0x46) -- 'F'
	buffer.writeu8(iso, 1, 0x52) -- 'R'
	buffer.writeu8(iso, 2, 0x45) -- 'E'
	buffer.writeu8(iso, 3, 0x45) -- 'E'
	return iso
end

T("ata_identify_and_read", function(expect)
	const hdd = makeHdd()
	const ide = Ide.new({ hdd = hdd })
	selectDrive(ide, false)
	ide:out8(0x1F7, 0xEC)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "IDENTIFY did not assert DRQ")
	const words = readWords(ide, 256)
	expect(words[1] == 0x0040, string.format("word0=%04X", words[1]))
	expect(words[62] == 0, string.format("LBA high=%04X", words[62]))
	expect(words[61] == 2048, string.format("LBA low=%04X", words[61]))
	expect(words[28] == 0x5256, string.format("model word RV=%04X", words[28]))
	expect(ide:takeIrq(), "IRQ14 not raised")
	selectDrive(ide, false)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 63)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x20)
	const sector = readBytes(ide, 512)
	expect(buffer.readu8(sector, 0) == 0xA0, "sector marker")
	expect(buffer.readu8(sector, 15) == 0xAF, "sector tail")
end)

T("fetch_hook_fills_a_lazily_loaded_image_before_a_read", function(expect)
	-- A host can start with a blank image and fill it on demand (the Studio
	-- test streams the disk from localhost); the hook runs before the copy.
	const hdd = makeHdd()
	const blank = buffer.create(buffer.len(hdd))
	const ide = Ide.new({ hdd = blank })
	local seen = nil
	ide.fetchHook = function(drive, offset, length)
		seen = { offset, length }
		buffer.copy(drive.image, offset, hdd, offset, length)
	end
	selectDrive(ide, false)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 63)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x20)
	const sector = readBytes(ide, 512)
	expect(seen and seen[1] == 63 * 512 and seen[2] == 512, "hook not called for the read")
	expect(buffer.readu8(sector, 0) == 0xA0, "read did not see the fetched data")
end)

T("absent_slave_status_reads_zero_when_master_present", function(expect)
	-- ATA: device 0 answers status for a missing device 1 with 00h (BSY
	-- clear). Floating 0xFF made SeaBIOS fail to boot a disk with no slave.
	const ide = Ide.new({ hdd = makeHdd() })
	ide:out8(0x1F6, 0xB0)
	expect(ide:in8(0x1F7) == 0x00, string.format("status=%02X", ide:in8(0x1F7)))
	expect(ide:in8(0x3F6) == 0x00, string.format("alt status=%02X", ide:in8(0x3F6)))
	expect(ide:in8(0x1F2) == 0xFF, "other registers still float")
	const empty = Ide.new({})
	empty:out8(0x1F6, 0xB0)
	expect(empty:in8(0x1F7) == 0xFF, "empty channel must float")
end)

-- Advance the write-commit delay until the device reports ready.
local function settleWrite(ide)
	for _ = 1, 400 do
		ide:advance()
	end
end

T("ata_write_and_flush", function(expect)
	const hdd = makeHdd()
	const ide = Ide.new({ hdd = hdd })
	selectDrive(ide, false)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 100)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x30)
	for index = 0, 255 do
		ide:out16(0x1F0, 0x5A00 + index)
	end
	expect(buffer.readu16(hdd, 100 * 512) == 0x5A00, "first word")
	expect(buffer.readu16(hdd, 100 * 512 + 510) == 0x5AFF, "last word")
	expect(band(ide:in8(0x1F7), 0x80) ~= 0, "device not busy during write commit")
	settleWrite(ide)
	expect(band(ide:in8(0x1F7), 0x40) ~= 0, "not ready after write commit")
	ide:out8(0x1F7, 0xE7)
	expect(band(ide:in8(0x1F7), 0x40) ~= 0, "not ready after flush")
end)

T("ata_write_commit_busy_then_ready", function(expect)
	const hdd = makeHdd()
	const ide = Ide.new({ hdd = hdd })
	selectDrive(ide, false)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 100)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x30)
	-- ATA PIO data-out: the host polls for the first DRQ, no interrupt.
	expect(not ide:takeIrq(), "IRQ before the first sector of a write")
	for index = 0, 255 do
		ide:out16(0x1F0, 0x5A00 + index)
	end
	-- The device holds BSY and raises no interrupt while committing.
	expect(band(ide:in8(0x1F7), 0x80) ~= 0, "commit did not assert BSY")
	expect(not ide:takeIrq(), "commit IRQ fired before the commit period ended")
	for _ = 1, 100 do
		ide:advance()
	end
	expect(band(ide:in8(0x1F7), 0x80) ~= 0, "commit period ended too early")
	-- The completion is signalled exactly once, with the interrupt.
	settleWrite(ide)
	expect(band(ide:in8(0x1F7), 0x40) ~= 0, "commit did not end ready")
	expect(ide:takeIrq(), "commit completion IRQ missing")
	expect(not ide:takeIrq(), "commit completion IRQ latched twice")
end)

T("ata_write_commit_interruptible_by_command", function(expect)
	const hdd = makeHdd()
	const ide = Ide.new({ hdd = hdd })
	selectDrive(ide, false)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 100)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x30)
	for index = 0, 255 do
		ide:out16(0x1F0, 0x5A00 + index)
	end
	ide:advance()
	-- A guest issuing a command during the commit period first gets the
	-- pending completion, then the command runs.
	ide:out8(0x1F7, 0xE7)
	expect(band(ide:in8(0x1F7), 0x40) ~= 0, "flush did not report ready")
	expect(ide:takeIrq(), "pending commit IRQ missing after flush")
end)

T("ata_write_commit_cancelled_by_srst", function(expect)
	const hdd = makeHdd()
	const ide = Ide.new({ hdd = hdd })
	selectDrive(ide, false)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 100)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x30)
	for index = 0, 255 do
		ide:out16(0x1F0, 0x5A00 + index)
	end
	ide:advance()
	-- SRST cancels the pending completion without signalling it.
	ide:out8(0x3F6, 0x06)
	expect(ide.writeDoneCycles == 0, "SRST left the commit pending")
	ide:out8(0x3F6, 0x02)
	expect(band(ide:in8(0x1F7), 0x40) ~= 0, "SRST did not clear busy")
	expect(not ide:takeIrq(), "cancelled commit raised an interrupt")
end)

local function writeSectors(ide, lba, count, firstWord)
	selectDrive(ide, false)
	ide:out8(0x1F2, band(count, 0xFF))
	ide:out8(0x1F3, band(lba, 0xFF))
	ide:out8(0x1F4, band(rshift(lba, 8), 0xFF))
	ide:out8(0x1F5, band(rshift(lba, 16), 0xFF))
	ide:out8(0x1F6, 0xE0)
	ide:out8(0x1F7, 0x30)
	for index = 0, count * 256 - 1 do
		ide:out16(0x1F0, firstWord + index)
	end
end

T("ata_write_dirty_tracking", function(expect)
	const hdd = makeHdd()
	const ide = Ide.new({ hdd = hdd })
	expect(not ide:diskDirty(), "fresh image marked dirty")
	local first, last = ide:dirtySectorRange()
	expect(first == nil and last == nil, "fresh image has a dirty range")

	writeSectors(ide, 100, 1, 0x5A00)
	expect(ide:diskDirty(), "write did not mark the image dirty")
	first, last = ide:dirtySectorRange()
	expect(
		first == 100 and last == 100,
		string.format("range=%s..%s", tostring(first), tostring(last))
	)
	ide:out8(0x1F7, 0xE7)
	expect(ide:diskDirty(), "ATA FLUSH cleared host dirty state")

	writeSectors(ide, 150, 2, 0x6B00)
	first, last = ide:dirtySectorRange()
	expect(
		first == 100 and last == 151,
		string.format("merged range=%s..%s", tostring(first), tostring(last))
	)

	ide:clearDiskDirty()
	expect(not ide:diskDirty(), "clearDiskDirty left the dirty flag set")
	first, last = ide:dirtySectorRange()
	expect(first == nil and last == nil, "clearDiskDirty left a range behind")

	writeSectors(ide, 200, 1, 0x7C00)
	ide:reset()
	expect(ide:diskDirty(), "reset dropped unsaved dirty state")
end)

T("ata_write_rejects_cdrom", function(expect)
	const iso = makeIso()
	const ide = Ide.new({ cdrom = iso })
	const before = buffer.readu8(iso, 0)
	selectDrive(ide, true)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 0)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x30)
	expect(band(ide:in8(0x1F7), 0x01) ~= 0, "ATA WRITE to CD did not fail")
	expect(not ide:diskDirty(), "CD write marked the disk dirty")
	expect(buffer.readu8(iso, 0) == before, "CD image was mutated by ATA WRITE")
end)

T("ata_identify_32m_geometry", function(expect)
	const hdd = buffer.create(32 * 1024 * 1024)
	const ide = Ide.new({ hdd = hdd })
	selectDrive(ide, false)
	ide:out8(0x1F7, 0xEC)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "IDENTIFY did not assert DRQ")
	const words = readWords(ide, 256)
	expect(words[61] == 0 and words[62] == 1, "LBA28 capacity words are not 65536")
	expect(band(words[50], 0x0100) ~= 0, "DMA capability bit missing")
	expect(band(words[64], 0x0007) == 0x0007, "multiword DMA modes missing")
	expect(band(words[83], 0x0100) ~= 0, "word82 DMA bit missing")
	expect(words[2] == 65, "cylinders=" .. words[2])
	expect(words[4] == 16, "heads=" .. words[4])
	expect(words[7] == 63, "sectors/track=" .. words[7])
	-- Word 53 bit 0 vouches for the current CHS words 54-58; they must match.
	expect(band(words[54], 0x0001) ~= 0, "word53 bit0 (current CHS valid) missing")
	expect(words[55] == 65 and words[56] == 16 and words[57] == 63, "current CHS words")
	expect(words[58] + words[59] * 65536 == 65 * 16 * 63, "current CHS capacity")

	-- Last sector of the 32 MiB image exercises the LBA28 register path.
	writeSectors(ide, 65535, 1, 0xBEE0)
	expect(buffer.readu16(hdd, 65535 * 512) == 0xBEE0, "last-sector write")
	local first, last = ide:dirtySectorRange()
	expect(first == 65535 and last == 65535, "last-sector dirty range")

	-- DRIVE_HEAD bit 6 carries LBA27..24. Check the register latch directly;
	-- a 32 MiB image cannot reach those sectors.
	ide:out8(0x1F3, 0)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F6, 0xE1)
	expect(ide.lba == 0x01000000, string.format("LBA high nibble=%08X", ide.lba))
	ide:out8(0x1F6, 0xE0)
	expect(ide.lba == 0, string.format("LBA high nibble clear=%08X", ide.lba))
end)

T("ata_lba_high_nibble", function(expect)
	const ide = Ide.new({ hdd = makeHdd() })
	selectDrive(ide, false)
	ide:out8(0x1F6, 0xE1) -- stale high LBA nibble
	ide:out8(0x1F6, 0xE0) -- must clear it before the next command
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 63)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x20)
	expect(band(ide:in8(0x1F7), 0x01) == 0, "read failed with stale LBA high nibble")
	const sector = readBytes(ide, 512)
	expect(buffer.readu8(sector, 0) == 0xA0, "sector marker after high nibble reset")
end)

T("mbr_parser", function(expect)
	const hdd = makeHdd()
	const parts = Ide.parseMbr(hdd)
	expect(#parts == 1, "partition count=" .. #parts)
	if #parts == 1 then
		expect(parts[1].status == 0x80, "status")
		expect(parts[1].kind == 0x06, "type")
		expect(parts[1].lba == 63, "lba")
		expect(parts[1].sectors == 100, "sectors")
	end
end)

T("atapi_identify_and_read10", function(expect)
	const iso = makeIso()
	const ide = Ide.new({ hdd = makeHdd(), cdrom = iso })
	selectDrive(ide, true)
	ide:out8(0x1F7, 0xA1)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "IDENTIFY PACKET did not assert DRQ")
	const id = readWords(ide, 256)
	expect(id[1] == 0x85C0, string.format("ATAPI word0=%04X", id[1]))
	local idSum = 0
	for index = 1, 256 do
		idSum += id[index]
	end
	expect(band(idSum, 0xFFFF) == 0, "ATAPI IDENTIFY checksum")
	expect(band(id[54], 0x0002) ~= 0, "ATAPI word53 model valid")
	-- READ(10): LBA 0, one 2048-byte block.
	ide:out8(0x1F7, 0xA0)
	submitPacket(ide, { 0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0 })
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "READ(10) did not assert DRQ")
	const data = readBytes(ide, 2048)
	expect(buffer.readu8(data, 0) == 0x46 and buffer.readu8(data, 3) == 0x45, "ISO marker")
	expect(buffer.readu8(data, 17) == 17, "ISO body")
end)

T("atapi_signature_and_device_reset", function(expect)
	const ide = Ide.new({ hdd = makeHdd(), cdrom = makeIso() })
	-- After reset the selected master reports the ATA signature.
	expect(ide:in8(0x1F2) == 0x01, "master sector count")
	expect(ide:in8(0x1F4) == 0x00, "master cylinder low")
	expect(ide:in8(0x1F5) == 0x00, "master cylinder high")
	-- The CD slave reports the ATAPI signature DOS drivers probe for.
	selectDrive(ide, true)
	expect(ide:in8(0x1F4) == 0x14, "ATAPI cylinder low")
	expect(ide:in8(0x1F5) == 0xEB, "ATAPI cylinder high")
	-- A task-file write hands the registers to the guest.
	ide:out8(0x1F4, 0x77)
	expect(ide:in8(0x1F4) == 0x77, "register write did not clear signature")
	-- DEVICE RESET reloads the signature and stays error-free.
	ide:out8(0x1F7, 0x08)
	expect(band(ide:in8(0x1F7), 0x09) == 0, "DEVICE RESET left BSY or ERR set")
	expect(ide:in8(0x1F4) == 0x14, "DEVICE RESET did not reload ATAPI cylinder low")
	expect(ide:in8(0x1F5) == 0xEB, "DEVICE RESET did not reload ATAPI cylinder high")
	expect(ide:takeIrq(), "DEVICE RESET did not assert IRQ")
end)

T("ata_srst_clears_stale_error_and_reloads_signature", function(expect)
	const ide = Ide.new({ hdd = makeHdd(), cdrom = makeIso() })
	-- What OAKCDROM does to an ATA master while looking for an ATAPI device:
	-- IDENTIFY PACKET aborts and leaves ERR/ABRT behind.
	selectDrive(ide, false)
	ide:out8(0x1F7, 0xA1)
	expect(band(ide:in8(0x1F7), 0x01) ~= 0, "A1 on ATA did not report ERR")
	expect(ide.master.error == 0x04, "A1 on ATA did not report ABRT")
	-- Put the channel in a transfer/IRQ state on the CD.
	selectDrive(ide, true)
	ide:out8(0x1F7, 0xA0)
	submitPacket(ide, { 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
	expect(ide.irqPending, "CD packet did not latch IRQ")
	-- Assert SRST with nIEN set. Both signatures must reload, the transfer and
	-- IRQ must clear, and the host's drive select/nIEN must survive.
	ide:out8(0x3F6, 0x06)
	expect(ide.master.status == 0x50 and ide.master.error == 0x01, "SRST left ATA master in error")
	expect(ide.slave.status == 0x50 and ide.slave.error == 0x01, "SRST left ATAPI slave in error")
	expect(ide.transfer == nil, "SRST left a transfer armed")
	expect(not ide.irqPending, "SRST left IRQ pending")
	expect(ide.selectedIndex == 1, "SRST changed the host's selected drive")
	expect(band(ide.deviceControl, 0x02) ~= 0, "SRST cleared nIEN")
	expect(ide:in8(0x1F2) == 0x01, "SRST did not reload sector count")
	expect(ide:in8(0x1F4) == 0x14 and ide:in8(0x1F5) == 0xEB, "SRST did not reload ATAPI signature")
	selectDrive(ide, false)
	expect(ide:in8(0x1F4) == 0x00 and ide:in8(0x1F5) == 0x00, "SRST did not reload ATA signature")
	-- The falling edge must not reset a drive that has a real error.
	ide.master.error = 0x04
	ide.master.status = 0x41
	ide:out8(0x3F6, 0x02)
	expect(ide.master.error == 0x04, "SRST falling edge reset the drive")
end)

T("ata_identify_recovers_after_atapi_probe", function(expect)
	const ide = Ide.new({ hdd = makeHdd() })
	selectDrive(ide, false)
	ide:out8(0x1F7, 0xA0)
	expect(band(ide:in8(0x1F7), 0x01) ~= 0, "PACKET on ATA did not fail")
	-- A normal ATA IDENTIFY must clear the stale ABRT and return data.
	ide:out8(0x1F7, 0xEC)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "IDENTIFY after PACKET probe did not assert DRQ")
	expect(ide:in8(0x1F1) == 0x00, "IDENTIFY kept stale error")
	const words = readWords(ide, 256)
	expect(words[1] == 0x0040, string.format("IDENTIFY word0=%04X", words[1]))
end)

T("atapi_capacity_and_toc", function(expect)
	const iso = makeIso()
	const ide = Ide.new({ cdrom = iso })
	selectDrive(ide, true)
	ide:out8(0x1F7, 0xA0)
	submitPacket(ide, { 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
	const cap = readBytes(ide, 8)
	expect(be32(cap, 0) == 31, "last LBA=" .. be32(cap, 0))
	expect(be32(cap, 4) == 2048, "block size=" .. be32(cap, 4))

	ide:out8(0x1F7, 0xA0)
	submitPacket(ide, { 0x43, 0, 0, 0, 0, 0, 0, 0x00, 0xFF, 0, 0, 0 })
	const toc = readBytes(ide, 20)
	expect(be16(toc, 0) == 18, "TOC length=" .. be16(toc, 0))
	expect(buffer.readu8(toc, 2) == 1 and buffer.readu8(toc, 3) == 1, "TOC tracks")
	expect(buffer.readu8(toc, 14) == 0xAA, "leadout track")
	expect(be32(toc, 16) == 32, "leadout LBA=" .. be32(toc, 16))
end)

T("atapi_read12_read16_verify", function(expect)
	const iso = makeIso()
	const ide = Ide.new({ cdrom = iso })
	for _, spec in ipairs({ { 0x28, 0, 2 }, { 0xA8, 3, 2 }, { 0x88, 5, 2 } }) do
		const status, data = readLba(ide, spec[2], spec[3], spec[1])
		expect(band(status, 0x08) ~= 0, string.format("opcode %02X did not assert DRQ", spec[1]))
		expect(band(status, 0x01) == 0, string.format("opcode %02X error", spec[1]))
		compareBytes(
			expect,
			string.format("opcode %02X data", spec[1]),
			data,
			0,
			iso,
			spec[2] * 2048,
			spec[3] * 2048
		)
		expect(band(ide:in8(0x1F7), 0x08) == 0, string.format("opcode %02X left DRQ set", spec[1]))
	end

	local status = sendPacket(ide, { 0x2F, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0 })
	expect(band(status, 0x41) == 0x40, string.format("VERIFY(10) status=%02X", status))
	status = sendPacket(ide, { 0x2F, 0, 0, 0, 0, 31, 0, 0, 2, 0, 0, 0 })
	expect(band(status, 0x01) ~= 0, "VERIFY(10) out of range did not fail")
	const _, sense = requestSense(ide)
	expect(buffer.readu8(sense, 2) == 0x05, "VERIFY sense key")
	expect(buffer.readu8(sense, 12) == 0x21, "VERIFY sense ASC")
end)

T("atapi_error_sense", function(expect)
	const ide = Ide.new({ cdrom = makeIso() })
	local status = sendPacket(ide, { 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
	expect(status == 0x50, string.format("TEST UNIT READY status=%02X", status))

	status = sendPacket(ide, { 0x28, 0, 0, 0, 0, 32, 0, 0, 1, 0, 0, 0 })
	expect(band(status, 0x01) ~= 0, "out-of-range READ(10) did not fail")
	-- Sense key 5 (illegal request) in bits 7-4, ABRT in bit 2.
	expect(ide:in8(0x1F1) == 0x54, string.format("ATAPI error reg=%02X", ide:in8(0x1F1)))
	local senseStatus, sense = requestSense(ide)
	expect(band(senseStatus, 0x08) ~= 0, "REQUEST SENSE did not assert DRQ")
	expect(buffer.readu8(sense, 0) == 0xF0, "sense response code")
	expect(buffer.readu8(sense, 2) == 0x05, "sense key")
	expect(buffer.readu8(sense, 7) == 10, "sense additional length")
	expect(buffer.readu8(sense, 12) == 0x21, "sense ASC")
	expect(buffer.readu8(sense, 13) == 0, "sense ASCQ")

	local _, cleared = requestSense(ide)
	expect(buffer.readu8(cleared, 2) == 0, "sense not cleared")
	expect(buffer.readu8(cleared, 12) == 0, "sense ASC not cleared")

	status = sendPacket(ide, { 0xDE, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
	expect(band(status, 0x01) ~= 0, "unknown opcode did not fail")
	const _, opcodeSense = requestSense(ide)
	expect(buffer.readu8(opcodeSense, 2) == 0x05, "opcode sense key")
	expect(buffer.readu8(opcodeSense, 12) == 0x20, "opcode sense ASC")

	status = sendPacket(ide, { 0x28, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
	expect(status == 0x50, string.format("zero-length READ(10) status=%02X", status))
end)

T("atapi_inquiry_mode_sense_configuration", function(expect)
	const ide = Ide.new({ cdrom = makeIso() })

	local status = sendPacket(ide, { 0x12, 0, 0, 0, 36, 0, 0, 0, 0, 0, 0, 0 })
	expect(band(status, 0x08) ~= 0, "INQUIRY did not assert DRQ")
	const inquiry = readBytes(ide, 36)
	expect(buffer.readu8(inquiry, 0) == 0x05, "INQUIRY device type")
	expect(buffer.readu8(inquiry, 1) == 0x80, "INQUIRY removable")
	expectAscii(expect, inquiry, 8, "RVPC")
	expectAscii(expect, inquiry, 16, "VIRTUAL CD")

	status = sendPacket(ide, { 0x12, 1, 0, 0, 36, 0, 0, 0, 0, 0, 0, 0 })
	expect(band(status, 0x08) ~= 0, "INQUIRY EVPD did not assert DRQ")
	const vpd = readBytes(ide, 5)
	expect(buffer.readu8(vpd, 0) == 0x05, "EVPD device type")
	expect(buffer.readu8(vpd, 1) == 0, "EVPD page")
	expect(buffer.readu8(vpd, 3) == 1 and buffer.readu8(vpd, 4) == 0, "EVPD page list")

	status = sendPacket(ide, { 0x5A, 0, 0x2A, 0, 0, 0, 0, 0, 64, 0, 0, 0 })
	expect(band(status, 0x08) ~= 0, "MODE SENSE(10) did not assert DRQ")
	const mode10 = readBytes(ide, 30)
	expect(be16(mode10, 0) == 28, "MODE SENSE(10) length=" .. be16(mode10, 0))
	expect(buffer.readu8(mode10, 8) == 0x2A, "MODE SENSE(10) page")
	expect(buffer.readu8(mode10, 9) == 0x14, "MODE SENSE(10) page length")

	status = sendPacket(ide, { 0x1A, 0, 0x3F, 0, 64, 0, 0, 0, 0, 0, 0, 0 })
	expect(band(status, 0x08) ~= 0, "MODE SENSE(6) did not assert DRQ")
	const mode6 = readBytes(ide, 50)
	expect(buffer.readu8(mode6, 0) == 49, "MODE SENSE(6) length=" .. buffer.readu8(mode6, 0))
	expect(buffer.readu8(mode6, 4) == 0x01, "MODE SENSE(6) first page")
	expect(buffer.readu8(mode6, 28) == 0x2A, "MODE SENSE(6) capabilities page")

	status = sendPacket(ide, { 0x46, 0, 0, 0, 0, 0, 0, 0, 64, 0, 0, 0 })
	expect(band(status, 0x08) ~= 0, "GET CONFIGURATION did not assert DRQ")
	const config = readBytes(ide, 16)
	expect(be32(config, 0) == 12, "GET CONFIGURATION data length")
	expect(be16(config, 6) == 0x0008, "GET CONFIGURATION current profile")
	expect(be16(config, 8) == 0, "GET CONFIGURATION feature code")
	expect(buffer.readu8(config, 10) == 0x03, "GET CONFIGURATION feature flags")
	expect(buffer.readu8(config, 11) == 4, "GET CONFIGURATION feature length")
	expect(be16(config, 12) == 0x0008, "GET CONFIGURATION profile")
	expect(buffer.readu8(config, 14) == 1, "GET CONFIGURATION current flag")
end)

T("atapi_toc_formats_and_read_header", function(expect)
	const ide = Ide.new({ cdrom = makeIso() })
	local function tocPacket(format, msf, startTrack, allocation, legacy)
		local packet = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }
		packet[1] = 0x43
		packet[2] = if msf then 0x02 else 0
		packet[3] = if legacy then 0 else format
		packet[7] = startTrack
		packet[8] = band(rshift(allocation, 8), 0xFF)
		packet[9] = band(allocation, 0xFF)
		packet[10] = band(lshift(if legacy then format else 0, 6), 0xFF)
		return packet
	end

	local status = sendPacket(ide, tocPacket(0, false, 0, 255, false))
	expect(band(status, 0x08) ~= 0, "READ TOC did not assert DRQ")
	local toc = readBytes(ide, 20)
	expect(be16(toc, 0) == 18, "READ TOC length=" .. be16(toc, 0))
	expect(buffer.readu8(toc, 2) == 1 and buffer.readu8(toc, 3) == 1, "READ TOC tracks")
	expect(buffer.readu8(toc, 5) == 0x14, "track 1 control")
	expect(buffer.readu8(toc, 6) == 1, "track 1 number")
	expect(be32(toc, 8) == 0, "track 1 LBA")
	expect(buffer.readu8(toc, 14) == 0xAA, "leadout track")
	expect(be32(toc, 16) == 32, "leadout LBA")

	status = sendPacket(ide, tocPacket(0, true, 0, 255, false))
	expect(band(status, 0x08) ~= 0, "MSF READ TOC did not assert DRQ")
	toc = readBytes(ide, 20)
	expect(buffer.readu8(toc, 8) == 0 and buffer.readu8(toc, 9) == 0, "track 1 MSF high")
	expect(buffer.readu8(toc, 10) == 2 and buffer.readu8(toc, 11) == 0, "track 1 MSF")
	expect(buffer.readu8(toc, 16) == 0 and buffer.readu8(toc, 17) == 0, "leadout MSF high")
	expect(buffer.readu8(toc, 18) == 2 and buffer.readu8(toc, 19) == 32, "leadout MSF")

	status = sendPacket(ide, tocPacket(1, false, 0, 255, false))
	expect(band(status, 0x08) ~= 0, "multi-session TOC did not assert DRQ")
	local multi = readBytes(ide, 12)
	expect(be16(multi, 0) == 10, "multi-session length")
	expect(buffer.readu8(multi, 2) == 1 and buffer.readu8(multi, 3) == 1, "session numbers")
	expect(buffer.readu8(multi, 5) == 0x14 and buffer.readu8(multi, 6) == 1, "last session track")

	status = sendPacket(ide, tocPacket(2, false, 0, 255, false))
	expect(band(status, 0x08) ~= 0, "full TOC did not assert DRQ")
	local full = readBytes(ide, 48)
	expect(be16(full, 0) == 46, "full TOC length=" .. be16(full, 0))
	expect(buffer.readu8(full, 7) == 0xA0, "full TOC A0")
	expect(buffer.readu8(full, 18) == 0xA1, "full TOC A1")
	expect(buffer.readu8(full, 29) == 0xA2, "full TOC A2")
	expect(
		buffer.readu8(full, 34) == 0
			and buffer.readu8(full, 35) == 2
			and buffer.readu8(full, 36) == 32,
		"full TOC leadout"
	)
	expect(buffer.readu8(full, 40) == 0x01, "full TOC track 1")

	status = sendPacket(ide, tocPacket(2, false, 0, 255, true))
	expect(band(status, 0x08) ~= 0, "legacy full TOC did not assert DRQ")
	full = readBytes(ide, 48)
	expect(buffer.readu8(full, 7) == 0xA0, "legacy full TOC A0")

	status = sendPacket(ide, tocPacket(3, false, 0, 255, false))
	expect(band(status, 0x08) ~= 0, "PMA did not assert DRQ")
	const pma = readBytes(ide, 4)
	expect(be16(pma, 0) == 0, "PMA length")

	status = sendPacket(ide, tocPacket(4, false, 0, 255, false))
	expect(band(status, 0x08) ~= 0, "ATIP did not assert DRQ")
	const atip = readBytes(ide, 4)
	expect(be16(atip, 0) == 0, "ATIP length")

	status = sendPacket(ide, { 0x44, 0, 0, 0, 0, 5, 0, 0, 8, 0, 0, 0 })
	expect(band(status, 0x08) ~= 0, "READ HEADER did not assert DRQ")
	local header = readBytes(ide, 8)
	expect(buffer.readu8(header, 0) == 0x01, "READ HEADER mode")
	expect(be32(header, 4) == 5, "READ HEADER LBA=" .. be32(header, 4))

	status = sendPacket(ide, { 0x44, 2, 0, 0, 0, 5, 0, 0, 8, 0, 0, 0 })
	expect(band(status, 0x08) ~= 0, "MSF READ HEADER did not assert DRQ")
	header = readBytes(ide, 8)
	expect(buffer.readu8(header, 5) == 0 and buffer.readu8(header, 6) == 2, "READ HEADER MSF")
	expect(buffer.readu8(header, 7) == 5, "READ HEADER MSF frame")

	status = sendPacket(ide, { 0x44, 0, 0, 0, 0, 32, 0, 0, 8, 0, 0, 0 })
	expect(band(status, 0x01) ~= 0, "out-of-range READ HEADER did not fail")
end)

T("atapi_start_stop_and_prevent_allow", function(expect)
	const ide = Ide.new({ cdrom = makeIso() })
	local status = sendPacket(ide, { 0x1E, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 })
	expect(status == 0x50, string.format("PREVENT status=%02X", status))
	status = sendPacket(ide, { 0x1B, 0, 0, 0, 0x02, 0, 0, 0, 0, 0, 0, 0 })
	expect(band(status, 0x01) ~= 0, "locked eject did not fail")
	local _, sense = requestSense(ide)
	expect(buffer.readu8(sense, 2) == 0x02, "eject sense key")
	expect(buffer.readu8(sense, 12) == 0x53, "eject sense ASC")

	status = sendPacket(ide, { 0x1B, 0, 0, 0, 0x03, 0, 0, 0, 0, 0, 0, 0 })
	expect(status == 0x50, string.format("START STOP load status=%02X", status))
	status = sendPacket(ide, { 0x1E, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
	expect(status == 0x50, string.format("ALLOW status=%02X", status))
	status = sendPacket(ide, { 0x1B, 0, 0, 0, 0x02, 0, 0, 0, 0, 0, 0, 0 })
	expect(status == 0x50, string.format("unlocked eject status=%02X", status))
	status = sendPacket(ide, { 0xBB, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
	expect(status == 0x50, string.format("SET SPEED status=%02X", status))
end)

T("ata_mbr_boot_partition", function(expect)
	const hdd = makeHdd()
	const boot = Ide.findBootPartition(hdd)
	expect(boot ~= nil, "no boot partition found")
	if boot then
		expect(boot.status == 0x80, "boot status")
		expect(boot.kind == 0x06, "boot type")
		expect(boot.lba == 63, "boot LBA")
	end
	buffer.writeu8(hdd, 446, 0)
	expect(Ide.findBootPartition(hdd) == nil, "inactive MBR returned a boot partition")
end)

local function pciRead32(m, device, func, offset)
	m.cpu.io.out32(0xCF8, bor(0x80000000, lshift(device, 11), lshift(func, 8), band(offset, 0xFC)))
	return m.cpu.io.in32(0xCFC)
end

local function pciWrite32(m, device, func, offset, value)
	m.cpu.io.out32(0xCF8, bor(0x80000000, lshift(device, 11), lshift(func, 8), band(offset, 0xFC)))
	m.cpu.io.out32(0xCFC, value)
end

local function readPortBytes(io, port, count)
	const out = buffer.create(count)
	local index = 0
	while index + 1 < count do
		buffer.writeu16(out, index, io.in16(port))
		index += 2
	end
	if index < count then
		buffer.writeu8(out, index, io.in8(port))
	end
	return out
end

local function sendAtaCommand(m, base, lba, count, command)
	const io = m.cpu.io
	io.out8(base + 6, 0xE0)
	io.out8(base + 2, band(count, 0xFF))
	io.out8(base + 3, band(lba, 0xFF))
	io.out8(base + 4, band(rshift(lba, 8), 0xFF))
	io.out8(base + 5, band(rshift(lba, 16), 0xFF))
	io.out8(base + 7, command)
end

T("piix3_pci_topology_and_bar_sizing", function(expect)
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Ide = Ide }, {
		memorySize = 16 * 1024 * 1024,
		cpu = { cpuLevel = "486" },
	})
	expect(pciRead32(m, 1, 0, 0x00) == 0x70008086, "ISA bridge ID")
	expect(pciRead32(m, 1, 0, 0x08) == 0x06010000, "ISA bridge class")
	expect(pciRead32(m, 1, 0, 0x0C) == 0x00800000, "ISA bridge multifunction header")
	expect(pciRead32(m, 1, 1, 0x00) == 0x70108086, "IDE ID")
	expect(pciRead32(m, 1, 1, 0x08) == 0x01018000, "IDE class/prog_if")
	expect(pciRead32(m, 1, 1, 0x3C) == 0x0000010E, "IDE IRQ14/INTA#")
	-- IDETIM keeps both words: Win98 reads bit 15 of each as the channel's
	-- decode enable, and with it clear runs every drive in compatibility mode.
	expect(pciRead32(m, 1, 1, 0x40) == 0x80008000, "IDETIM decode enables after POST")
	pciWrite32(m, 1, 1, 0x40, 0xA307E307)
	expect(pciRead32(m, 1, 1, 0x40) == 0xA307E307, "IDETIM keeps the secondary word")

	const bars = { 0x1F0, 0x3F6, 0x170, 0x376, 0xC000 }
	const masks = { 0xFFFFFFF9, 0xFFFFFFFF, 0xFFFFFFF9, 0xFFFFFFFF, 0xFFFFFFF1 }
	for index = 1, 5 do
		const offset = 0x10 + (index - 1) * 4
		expect(
			pciRead32(m, 1, 1, offset) == bor(bars[index], 1),
			("BAR%d default=%08X"):format(index - 1, pciRead32(m, 1, 1, offset))
		)
		pciWrite32(m, 1, 1, offset, 0xFFFFFFFF)
		expect(
			pciRead32(m, 1, 1, offset) == masks[index],
			("BAR%d size mask=%08X"):format(index - 1, pciRead32(m, 1, 1, offset))
		)
		pciWrite32(m, 1, 1, offset, bars[index])
		expect(
			pciRead32(m, 1, 1, offset) == bor(bars[index], 1),
			("BAR%d restore=%08X"):format(index - 1, pciRead32(m, 1, 1, offset))
		)
	end
end)

-- SeaBIOS reads CMOS 0x39 to see which disks need more than INT 13h's 1024 cylinders.
T("cmos_disk_translation", function(expect)
	const LIMIT = 1024 * 16 * 63 * 512
	const small, big = buffer.create(LIMIT), buffer.create(LIMIT + 16 * 63 * 512)
	local function partitioned(lastHead: number, entry: number): buffer
		const image = buffer.create(buffer.len(big))
		buffer.writeu16(image, 0x1FE, 0xAA55)
		buffer.writeu8(image, 0x1BE + entry * 16 + 5, lastHead)
		buffer.writeu32(image, 0x1BE + entry * 16 + 12, 1000000)
		return image
	end
	local function flags(hdd: buffer?, hdd2: buffer?): number
		const m = Machine.new(
			{ Memory = Memory, Cpu = Cpu, Cmos = Cmos, Ide = Ide },
			{ memorySize = 16 * 1024 * 1024, hdd = hdd, hdd2 = hdd2 }
		)
		m.cpu.io.out8(0x70, 0x39)
		return m.cpu.io.in8(0x71)
	end
	expect(flags(nil, nil) == 0, "no disks")
	expect(flags(small, small) == 0, "1024 cylinders need no translation")
	expect(flags(big, nil) == 0x01, "a blank big primary disk")
	expect(flags(small, big) == 0x10, "a blank big secondary disk")
	expect(flags(partitioned(15, 0), partitioned(31, 0)) == 0x10, "16 heads stay, 32 do not")
	expect(flags(partitioned(15, 3), nil) == 0, "the partition in the last entry")
end)

T("ata_secondary_channel_and_irq15", function(expect)
	const hdd = makeHdd()
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Pic = Pic, Ide = Ide }, {
		memorySize = 16 * 1024 * 1024,
		cpu = { cpuLevel = "486" },
		hdd2 = hdd,
	})
	expect(m.ide2 ~= nil, "secondary IDE missing")
	if not m.ide2 then
		return
	end
	expect(m.ide2.base == 0x170, ("secondary base=%04X"):format(m.ide2.base))
	expect(m.ide2.irq == 15, ("secondary irq=%d"):format(m.ide2.irq))
	const io = m.cpu.io

	io.out8(0x176, 0xE0)
	io.out8(0x177, 0xEC)
	expect(band(io.in8(0x177), 0x08) ~= 0, "secondary IDENTIFY did not assert DRQ")
	const words = {}
	for index = 1, 256 do
		words[index] = io.in16(0x170)
	end
	expect(words[1] == 0x0040, ("secondary word0=%04X"):format(words[1]))
	expect(words[61] == 2048 and words[62] == 0, "secondary capacity is not 1 MiB")
	expect(m.ide2:takeIrq(), "secondary IDENTIFY IRQ missing")

	sendAtaCommand(m, 0x170, 63, 1, 0x20)
	const sector = readPortBytes(io, 0x170, 512)
	expect(buffer.readu8(sector, 0) == 0xA0, "secondary read marker")
	expect(m.ide2.irqPending, "secondary read IRQ not pending")

	m.pic.master.imr = 0
	m.pic.slave.imr = 0
	m.cpu.halted = true
	m.cpu.flags = bor(band(m.cpu.flags, 0xFFFF), 0x202)
	m.cpu.ss = 0
	m.cpu:setSP(0x7000)
	m:run(1)
	expect(m.irqCount == 1, "irqCount=" .. m.irqCount)
	expect(band(m.pic.slave.isr, 0x80) ~= 0, "IRQ15 not in service")
	expect(band(m.pic.master.isr, 0x04) ~= 0, "IRQ15 cascade not in service")
	expect(not m.ide2:takeIrq(), "secondary IRQ was not consumed by Machine.run")
end)

T("absent_drive_command_does_not_run_or_interrupt", function(expect)
	const ide = Ide.new({ hdd = makeHdd() })
	selectDrive(ide, true)
	ide:out8(0x1F7, 0xEC)
	-- Device 0 answers for the missing device 1 with status 00h; the command
	-- does not run (no DRQ, no data) and raises no IRQ.
	expect(ide:in8(0x1F7) == 0x00, "absent drive status should read 00h")
	expect(not ide.irqPending, "absent drive asserted the channel IRQ")
end)

T("ata_nien_suppresses_irq", function(expect)
	const ide = Ide.new({ hdd = makeHdd() })
	ide.deviceControl = 0x02
	ide:out8(0x1F6, 0xE0)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 0)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x20)
	expect(ide.irqPending, "PIO read did not latch IRQ")
	expect(not ide:takeIrq(), "nIEN did not suppress the IRQ")
	ide.deviceControl = 0
	expect(ide:takeIrq(), "IRQ did not appear after clearing nIEN")
end)

T("atapi_packet_phase_interrupt_reason", function(expect)
	const ide = Ide.new({ hdd = makeHdd(), cdrom = makeIso() })
	selectDrive(ide, true)
	ide:out8(0x1F7, 0xA0)
	-- CDB accept: CoD=1, I/O=0, byte count limit 12.
	expect(ide:in8(0x1F2) == 0x01, "CDB accept phase")
	expect(ide:in8(0x1F4) == 0x0C, "CDB accept byte count low")
	submitPacket(ide, { 0x12, 0, 0, 0, 36, 0 })
	-- Data ready: CoD=0, I/O=1.
	expect(ide:in8(0x1F2) == 0x02, "data phase")
	-- Draining the data completes the command; the interrupt reason must
	-- then report CoD=1 with I/O=1 (the Win9x drivers require this).
	readBytes(ide, 36)
	expect(ide:in8(0x1F2) == 0x03, "completion phase")
	expect(band(ide:in8(0x1F7), 0x09) == 0, "completion left BSY or ERR")
	-- A non-data packet command completes straight into the completion phase.
	sendPacket(ide, { 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
	expect(ide:in8(0x1F2) == 0x03, "non-data completion phase")
	-- A rejected opcode reports the completion phase with ERR set.
	sendPacket(ide, { 0xEE, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
	expect(ide:in8(0x1F2) == 0x03, "failed packet completion phase")
	expect(band(ide:in8(0x1F7), 0x01) ~= 0, "bad opcode did not report ERR")
	-- The next PACKET command restarts the phases.
	sendPacket(ide, { 0x12, 0, 0, 0, 36, 0 })
	expect(ide:in8(0x1F2) == 0x02, "data phase after resend")
end)

T("atapi_completion_irq_survives_slave_mask", function(expect)
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Pic = Pic, Ide = Ide }, {
		memorySize = 16 * 1024 * 1024,
		cpu = { cpuLevel = "486" },
		cdrom = makeIso(),
	})
	const io = m.cpu.io
	m.pic.master.imr = 0
	m.pic.slave.imr = 0
	selectDrive(m.ide, true)
	io.out8(0x1F7, 0xA0)
	submitPacket(m.ide, { 0x12, 0, 0, 0, 36, 0 })
	expect(m.ide.irqPending, "INQUIRY data-ready IRQ missing")
	m.cpu.halted = true
	m.cpu.flags = bor(band(m.cpu.flags, 0xFFFF), 0x202)
	m.cpu.ss = 0
	m.cpu:setSP(0x7000)
	m:run(1)
	expect(m.irqCount == 1, ("data-ready irqCount=%d"):format(m.irqCount))
	-- The driver's handler ends with a slave EOI followed by a master EOI.
	io.out8(0xA0, 0x20)
	io.out8(0x20, 0x20)
	-- The OTI-91x driver masks IRQ14 around the data phase and unmasks it
	-- only when it is ready to wait for completion. The request raised while
	-- masked must not assert the master cascade, and it must surface once the
	-- slave is unmasked instead of being dropped.
	io.out8(0xA1, 0x40)
	readPortBytes(io, 0x1F0, 36)
	m.cpu.halted = true
	m:run(1)
	expect(band(m.pic.slave.irr, 0x40) ~= 0, "completion request lost while masked")
	expect(band(m.pic.master.irr, 0x04) == 0, "cascade asserted for a masked slave request")
	expect((m.cpu.intCounts[0x0A] or 0) == 0, "spurious cascade vector 0x0A dispatched")
	io.out8(0xA1, 0x00)
	m.cpu.halted = true
	m.cpu.flags = bor(band(m.cpu.flags, 0xFFFF), 0x202)
	m:run(1)
	expect(m.irqCount == 2, ("completion irqCount=%d"):format(m.irqCount))
	expect(band(m.pic.slave.isr, 0x40) ~= 0, "IRQ14 not in service")
	expect(band(m.pic.master.isr, 0x04) ~= 0, "IRQ14 cascade not in service")
	expect(io.in8(0x1F2) == 0x03, "completion phase register")
end)

T("piix3_bmdma_read_write", function(expect)
	const hdd = makeHdd()
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Ide = Ide }, {
		memorySize = 16 * 1024 * 1024,
		cpu = { cpuLevel = "486" },
		hdd = hdd,
	})
	const io = m.cpu.io
	const bm = 0xC000

	-- PRDT at 0x40000, one 512-byte entry at 0x50000, EOT set.
	m.mem:write32(0x40000, 0x50000)
	m.mem:write32(0x40004, bor(0x80000000, 512))
	io.out32(bm + 4, 0x40000)
	io.out8(bm + 2, 0x06)
	io.out8(bm, 0x09) -- start + disk-to-memory
	sendAtaCommand(m, 0x1F0, 0, 1, 0xC8)
	expect(band(io.in8(0x1F7), 0x09) == 0, "DMA read left DRQ/ERR set")
	expect(band(io.in8(bm + 2), 0x04) ~= 0, "BMIDE read INT missing")
	expect(band(io.in8(bm + 2), 0x01) == 0, "BMIDE read still active")
	compareBytes(expect, "BMIDE read", m.mem:copyTo(0x50000, 512), 0, hdd, 0, 512)
	expect(m.ide:takeIrq(), "BMIDE read IRQ missing")

	const source = buffer.create(512)
	for index = 0, 511 do
		buffer.writeu8(source, index, (index * 7 + 3) % 256)
	end
	m.mem:copyFrom(0x51000, source)
	m.mem:write32(0x40000, 0x51000)
	m.mem:write32(0x40004, bor(0x80000000, 512))
	io.out8(bm + 2, 0x06)
	io.out8(bm, 0x01) -- start + memory-to-disk
	sendAtaCommand(m, 0x1F0, 1, 1, 0xCA)
	expect(band(io.in8(0x1F7), 0x09) == 0, "DMA write left DRQ/ERR set")
	expect(band(io.in8(bm + 2), 0x04) ~= 0, "BMIDE write INT missing")
	compareBytes(expect, "BMIDE write", hdd, 512, source, 0, 512)
	expect(m.ide:diskDirty(), "DMA write did not mark the disk dirty")
	local first, last = m.ide:dirtySectorRange()
	expect(first == 1 and last == 1, ("DMA dirty=%s..%s"):format(tostring(first), tostring(last)))
	expect(m.ide:takeIrq(), "BMIDE write IRQ missing")
end)

T("atapi_bmdma_read", function(expect)
	const iso = makeIso()
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Ide = Ide }, {
		memorySize = 16 * 1024 * 1024,
		cpu = { cpuLevel = "486" },
		cdrom = iso,
	})
	const io = m.cpu.io
	m.mem:write32(0x40000, 0x60000)
	m.mem:write32(0x40004, bor(0x80000000, 2048))
	io.out32(0xC004, 0x40000)
	io.out8(0xC002, 0x06)
	io.out8(0xC000, 0x09) -- start + disk-to-memory
	io.out8(0x1F6, 0xF0) -- slave (CD)
	io.out8(0x1F1, 0x01) -- PACKET DMA bit
	io.out8(0x1F7, 0xA0)
	const packet = { 0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0 }
	for index = 1, 12, 2 do
		io.out16(0x1F0, bor(packet[index], lshift(packet[index + 1] or 0, 8)))
	end
	expect(band(io.in8(0x1F7), 0x08) == 0, "ATAPI DMA left DRQ set")
	expect(band(io.in8(0xC002), 0x04) ~= 0, "ATAPI DMA INT missing")
	const got = m.mem:copyTo(0x60000, 2048)
	expect(buffer.readu8(got, 0) == 0x46 and buffer.readu8(got, 3) == 0x45, "ATAPI DMA image")
	expect(m.ide:takeIrq(), "ATAPI DMA IRQ missing")
end)

T("ata_identify_checksum_and_extended_words", function(expect)
	const ide = Ide.new({ hdd = makeHdd() })
	selectDrive(ide, false)
	ide:out8(0x1F7, 0xEC)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "IDENTIFY did not assert DRQ")
	const words = readWords(ide, 256)
	local sum = 0
	for index = 1, 256 do
		sum += words[index]
	end
	expect(band(sum, 0xFFFF) == 0, "IDENTIFY checksum word 255")
	expect(band(words[54], 0x0006) == 0x0006, "word53 extended words valid")
	expect(band(words[65], 0x0003) == 0x0003, "word64 PIO modes 3/4")
	expect(words[61] == 2048 and words[62] == 0, "1 MiB LBA capacity changed")
end)

T("polled_status_read_clears_masked_interrupt", function(expect)
	const hdd = buffer.create(1024 * 1024)
	const ide = Ide.new({ hdd = hdd })
	-- a BIOS-style polled write: nIEN set, completion found by reading Status
	ide:out8(0x3F6, 0x0A)
	writeSectors(ide, 5, 1, 0x1234)
	ide:in8(0x1F7)
	ide:out8(0x3F6, 0x08)
	expect(not ide:takeIrq(), "a status read must drop the interrupt that nIEN was holding back")
end)

T("ata_high_lba_pio_and_dirty_range", function(expect)
	const hdd = buffer.create(4 * 1024 * 1024)
	const ide = Ide.new({ hdd = hdd })
	writeSectors(ide, 8191, 1, 0xBEE0)
	settleWrite(ide)
	expect(ide:takeIrq(), "high-LBA write IRQ")
	local first, last = ide:dirtySectorRange()
	expect(
		first == 8191 and last == 8191,
		("high-LBA dirty=%s..%s"):format(tostring(first), tostring(last))
	)

	selectDrive(ide, false)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, band(8191, 0xFF))
	ide:out8(0x1F4, band(rshift(8191, 8), 0xFF))
	ide:out8(0x1F5, band(rshift(8191, 16), 0xFF))
	ide:out8(0x1F6, 0xE0)
	ide:out8(0x1F7, 0x20)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "high-LBA read did not assert DRQ")
	const sector = readBytes(ide, 512)
	expect(buffer.readu16(sector, 0) == 0xBEE0, "high-LBA first word")
	expect(buffer.readu16(sector, 510) == band(0xBEE0 + 255, 0xFFFF), "high-LBA last word")
	expect(band(ide:in8(0x1F7), 0x08) == 0, "high-LBA read left DRQ set")
	expect(ide:takeIrq(), "high-LBA read IRQ")

	ide:clearDiskDirty()
	writeSectors(ide, 8000, 1, 0x1234)
	ide:takeIrq()
	writeSectors(ide, 8191, 1, 0x5678)
	ide:takeIrq()
	first, last = ide:dirtySectorRange()
	expect(
		first == 8000 and last == 8191,
		("high-LBA union dirty=%s..%s"):format(tostring(first), tostring(last))
	)
end)

T("ata_pio_multi_sector_boundaries", function(expect)
	const hdd = buffer.create(1024 * 1024)
	const ide = Ide.new({ hdd = hdd })

	-- 130 sectors starting at LBA 127 crosses both the 64 KiB and 128 KiB
	-- byte offsets of the image in one PIO transfer.
	writeSectors(ide, 127, 130, 0x1000)
	expect(ide:takeIrq(), "130-sector write IRQ")
	local first, last = ide:dirtySectorRange()
	expect(first == 127 and last == 256, "130-sector dirty range")

	selectDrive(ide, false)
	ide:out8(0x1F2, 130)
	ide:out8(0x1F3, 127)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F6, 0xE0)
	ide:out8(0x1F7, 0x20)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "130-sector read did not assert DRQ")
	const cross = readBytes(ide, 130 * 512)
	local crossMismatches = 0
	for index = 0, 130 * 256 - 1 do
		if buffer.readu16(cross, index * 2) ~= band(0x1000 + index, 0xFFFF) then
			crossMismatches += 1
		end
	end
	expect(crossMismatches == 0, "130-sector data mismatches=" .. crossMismatches)
	expect(band(ide:in8(0x1F7), 0x08) == 0, "130-sector read left DRQ set")
	expect(ide:takeIrq(), "130-sector read IRQ")

	-- Sector count 0 means 256 sectors (128 KiB) for ATA READ/WRITE.
	writeSectors(ide, 512, 256, 0x2000)
	expect(ide:takeIrq(), "count-0 write IRQ")
	selectDrive(ide, false)
	ide:out8(0x1F2, 0)
	ide:out8(0x1F3, band(512, 0xFF))
	ide:out8(0x1F4, band(rshift(512, 8), 0xFF))
	ide:out8(0x1F5, 0)
	ide:out8(0x1F6, 0xE0)
	ide:out8(0x1F7, 0x20)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "count-0 read did not assert DRQ")
	const zero = readBytes(ide, 256 * 512)
	local zeroMismatches = 0
	for index = 0, 256 * 256 - 1 do
		if buffer.readu16(zero, index * 2) ~= band(0x2000 + index, 0xFFFF) then
			zeroMismatches += 1
		end
	end
	expect(zeroMismatches == 0, "count-0 data mismatches=" .. zeroMismatches)
	expect(band(ide:in8(0x1F7), 0x08) == 0, "count-0 read left DRQ set")
	expect(ide:takeIrq(), "count-0 read IRQ")
end)

T("bmide_multi_prdt_crosses_boundaries", function(expect)
	const hdd = buffer.create(1024 * 1024)
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Ide = Ide }, {
		memorySize = 16 * 1024 * 1024,
		cpu = { cpuLevel = "486" },
		hdd = hdd,
	})
	m.mem:setA20(true)
	const io = m.cpu.io
	const bm = 0xC000
	const source = buffer.create(25 * 512)
	for index = 0, buffer.len(source) - 1 do
		buffer.writeu8(source, index, (index * 13 + 7) % 256)
	end
	buffer.copy(hdd, 1000 * 512, source, 0, buffer.len(source))
	const entries = {
		{ 0x1FF000, 0x2000 },
		{ 0x20FF00, 0x200 },
		{ 0x21F800, 0x1000 },
	}
	for index, entry in ipairs(entries) do
		const addr = 0x40000 + (index - 1) * 8
		m.mem:write32(addr, entry[1])
		m.mem:write32(addr + 4, bor(if index == #entries then 0x80000000 else 0, entry[2]))
	end
	io.out32(bm + 4, 0x40000)
	io.out8(bm + 2, 0x06)
	io.out8(bm, 0x09)
	sendAtaCommand(m, 0x1F0, 1000, 25, 0xC8)
	expect(band(io.in8(0x1F7), 0x01) == 0, "multi-PRDT ATA error")
	const bmStatus = io.in8(bm + 2)
	expect(band(bmStatus, 0x04) ~= 0, "multi-PRDT BMIDE INT")
	expect(band(bmStatus, 0x01) == 0, "multi-PRDT BMIDE still active")
	expect(band(bmStatus, 0x02) == 0, "multi-PRDT BMIDE error")
	const got = buffer.create(25 * 512)
	local offset = 0
	for _, entry in ipairs(entries) do
		const piece = m.mem:copyTo(entry[1], entry[2])
		buffer.copy(got, offset, piece, 0, entry[2])
		offset += entry[2]
	end
	compareBytes(expect, "multi-PRDT data", got, 0, source, 0, buffer.len(source))
	expect(m.ide:takeIrq(), "multi-PRDT BMIDE IRQ")
end)

T("bmide_high_lba_dirty_range", function(expect)
	const hdd = buffer.create(4 * 1024 * 1024)
	const m = Machine.new({ Memory = Memory, Cpu = Cpu, Ide = Ide }, {
		memorySize = 16 * 1024 * 1024,
		cpu = { cpuLevel = "486" },
		hdd = hdd,
	})
	m.mem:setA20(true)
	const io = m.cpu.io
	const bm = 0xC000
	const lba, sectors = 8000, 26
	const data = buffer.create(sectors * 512)
	for index = 0, buffer.len(data) - 1 do
		buffer.writeu8(data, index, (index * 17 + 3) % 256)
	end
	const entries = {
		{ 0x23F000, 0x2000 },
		{ 0x24FE00, 0x400 },
		{ 0x25F000, 0x1000 },
	}
	local offset = 0
	for index, entry in ipairs(entries) do
		const piece = buffer.create(entry[2])
		buffer.copy(piece, 0, data, offset, entry[2])
		m.mem:copyFrom(entry[1], piece)
		const addr = 0x40000 + (index - 1) * 8
		m.mem:write32(addr, entry[1])
		m.mem:write32(addr + 4, bor(if index == #entries then 0x80000000 else 0, entry[2]))
		offset += entry[2]
	end
	io.out32(bm + 4, 0x40000)
	io.out8(bm + 2, 0x06)
	io.out8(bm, 0x01)
	sendAtaCommand(m, 0x1F0, lba, sectors, 0xCA)
	expect(band(io.in8(0x1F7), 0x01) == 0, "high-LBA BMIDE write ATA error")
	const bmStatus = io.in8(bm + 2)
	expect(band(bmStatus, 0x04) ~= 0, "high-LBA BMIDE write INT")
	expect(band(bmStatus, 0x01) == 0, "high-LBA BMIDE write still active")
	const slice = buffer.create(sectors * 512)
	buffer.copy(slice, 0, hdd, lba * 512, sectors * 512)
	compareBytes(expect, "high-LBA BMIDE write data", slice, 0, data, 0, buffer.len(data))
	const first, last = m.ide:dirtySectorRange()
	expect(first == lba and last == lba + sectors - 1, "high-LBA BMIDE dirty range")
	expect(m.ide:takeIrq(), "high-LBA BMIDE write IRQ")
end)

T("ata_out_of_range_no_wrap", function(expect)
	const hdd = buffer.create(1024 * 1024)
	const ide = Ide.new({ hdd = hdd })
	local function expectFailure(lba, count, cmd, label)
		ide:out8(0x1F6, bor(0xE0, band(rshift(lba, 24), 0x0F)))
		ide:out8(0x1F2, band(count, 0xFF))
		ide:out8(0x1F3, band(lba, 0xFF))
		ide:out8(0x1F4, band(rshift(lba, 8), 0xFF))
		ide:out8(0x1F5, band(rshift(lba, 16), 0xFF))
		ide:out8(0x1F7, cmd)
		const status = ide:in8(0x1F7)
		expect(band(status, 0x01) ~= 0, label .. " did not set ERR")
		expect(ide:in8(0x1F1) == 0x04, label .. " error register (ABRT)")
		expect(band(status, 0x08) == 0, label .. " left DRQ set")
		expect(ide:takeIrq(), label .. " did not raise IRQ")
	end
	expectFailure(2048, 1, 0x20, "read at total")
	expectFailure(2047, 2, 0x30, "write crossing end")
	expectFailure(0x0F000000, 1, 0x20, "LBA28 high nibble")
	expect(not ide:diskDirty(), "failed writes marked the disk dirty")
	const first, last = ide:dirtySectorRange()
	expect(first == nil and last == nil, "failed writes left a dirty range")

	ide:out8(0x1F6, 0xEF)
	ide:out8(0x1F3, 0)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	expect(ide.lba == 0x0F000000, string.format("LBA28 high latch=%08X", ide.lba))
	ide:out8(0x1F6, 0xE0)
	expect(ide.lba == 0, string.format("LBA28 high clear=%08X", ide.lba))

	selectDrive(ide, false)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 0)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F6, 0xE0)
	ide:out8(0x1F7, 0x20)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "valid read after failures did not assert DRQ")
	readBytes(ide, 512)
	expect(band(ide:in8(0x1F7), 0x01) == 0, "recovery read reported an error")
	expect(ide:takeIrq(), "recovery read IRQ")
end)

T("ata_pio_ignores_armed_bmide", function(expect)
	const hdd = buffer.create(1024 * 1024)
	for index = 0, 1023 do
		buffer.writeu8(hdd, index, index % 251)
	end
	const mem = Memory.new(16 * 1024 * 1024)
	mem:setA20(true)
	const ide = Ide.new({ hdd = hdd, mem = mem })
	const guard = buffer.create(512)
	for index = 0, 511 do
		buffer.writeu8(guard, index, 0xCC)
	end
	mem:copyFrom(0x50000, guard)
	mem:write32(0x40000, 0x50000)
	mem:write32(0x40004, bor(0x80000000, 512))
	ide:bmOut32(0xC004, 0x40000)
	ide:bmOut8(0xC002, 0x06)
	ide:bmOut8(0xC000, 0x09) -- start + disk-to-memory

	selectDrive(ide, false)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 0)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F6, 0xE0)
	ide:out8(0x1F7, 0x20)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "PIO read with armed BMIDE did not assert DRQ")
	const got = readBytes(ide, 512)
	compareBytes(expect, "PIO read with armed BMIDE", got, 0, hdd, 0, 512)
	compareBytes(
		expect,
		"PIO read did not touch PRDT buffer",
		mem:copyTo(0x50000, 512),
		0,
		guard,
		0,
		512
	)
	expect(band(ide:bmIn8(0xC002), 0x04) == 0, "PIO read set BMIDE INT")
	expect(ide:takeIrq(), "PIO read with armed BMIDE IRQ")

	const source = buffer.create(512)
	for index = 0, 511 do
		buffer.writeu8(source, index, 0xCC)
	end
	mem:copyFrom(0x60000, source)
	mem:write32(0x40000, 0x60000)
	mem:write32(0x40004, bor(0x80000000, 512))
	ide:bmOut8(0xC002, 0x06)
	ide:bmOut8(0xC000, 0x01) -- start + memory-to-disk
	selectDrive(ide, false)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 1)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F6, 0xE0)
	ide:out8(0x1F7, 0x30)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "PIO write with armed BMIDE did not assert DRQ")
	const wrote = buffer.create(512)
	for index = 0, 255 do
		const word = band(0x5A00 + index, 0xFFFF)
		ide:out16(0x1F0, word)
		buffer.writeu16(wrote, index * 2, word)
	end
	compareBytes(expect, "PIO write with armed BMIDE", hdd, 512, wrote, 0, 512)
	compareBytes(
		expect,
		"PIO write did not consume PRDT source",
		mem:copyTo(0x60000, 512),
		0,
		source,
		0,
		512
	)
	expect(band(ide:bmIn8(0xC002), 0x04) == 0, "PIO write set BMIDE INT")
	settleWrite(ide)
	expect(ide:takeIrq(), "PIO write with armed BMIDE IRQ")
end)

T("ata_read_rejects_cdrom", function(expect)
	const iso = makeIso()
	const ide = Ide.new({ cdrom = iso })
	selectDrive(ide, true)
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 0)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x20)
	expect(band(ide:in8(0x1F7), 0x01) ~= 0, "ATA READ to CD did not fail")
	expect(ide:in8(0x1F1) == 0x04, "ATA READ to CD error register")
	expect(ide:takeIrq(), "ATA READ to CD IRQ")
	expect(buffer.readu8(iso, 0) == 0x46, "ATA READ mutated the CD image")
end)

T("ata_identify_device_on_atapi_preserves_signature", function(expect)
	const ide = Ide.new({ cdrom = makeIso() })
	selectDrive(ide, true)
	-- Stale task-file values left by the preceding DEVICE RESET probe.
	ide:out8(0x1F4, 0x24)
	ide:out8(0x1F5, 0x00)
	ide:out8(0x1F7, 0xEC) -- IDENTIFY DEVICE, must abort on the ATAPI device
	const status = ide:in8(0x1F7)
	expect(band(status, 0x01) ~= 0, "ATAPI IDENTIFY DEVICE did not set ERR")
	expect(band(status, 0x40) ~= 0, "ATAPI IDENTIFY DEVICE did not stay DRDY")
	expect(ide:in8(0x1F1) == 0x04, "ATAPI IDENTIFY DEVICE error is not ABRT")
	expect(ide:in8(0x1F4) == 0x14, "1F4 did not return ATAPI signature low")
	expect(ide:in8(0x1F5) == 0xEB, "1F5 did not return ATAPI signature high")
	expect(ide.slave.sig, "ATAPI signature state was not preserved")
	expect(ide:takeIrq(), "ATAPI IDENTIFY DEVICE IRQ")

	-- A normal task-file write must clear the signature again.
	ide:out8(0x1F5, 0x00)
	expect(ide:in8(0x1F5) == 0x00, "task-file write did not clear the signature")

	-- The next ATAPI command must still identify normally.
	selectDrive(ide, true)
	ide:out8(0x1F7, 0xA1)
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "IDENTIFY PACKET after probe did not assert DRQ")
	const id = readWords(ide, 256)
	expect(id[1] == 0x85C0, string.format("ATAPI IDENTIFY PACKET word0=%04X", id[1]))
	expect(ide:takeIrq(), "ATAPI IDENTIFY PACKET IRQ")
end)

if realIso then
	T("atapi_real_iso_eltorito", function(expect)
		const totalSectors = math.floor(buffer.len(realIso) / 2048)
		expect(totalSectors == 204870, "ISO sectors=" .. totalSectors)
		const ide = Ide.new({ cdrom = realIso })

		-- scsi_is_ready() runs TEST UNIT READY before cdrom_boot().
		local status = sendPacket(ide, { 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
		expect(status == 0x50, string.format("TUR status=%02X", status))

		-- SeaBIOS cdrom_media_info() reads the PVD and boot record.
		local _, pvd = readLba(ide, 16, 1)
		expectAscii(expect, pvd, 40, "FD13-LiveCD")
		local bootRecord
		status, bootRecord = readLba(ide, 17, 1)
		expect(band(status, 0x08) ~= 0, "LBA 17 did not assert DRQ")
		compareBytes(expect, "boot record", bootRecord, 0, realIso, 17 * 2048, 2048)
		expect(buffer.readu8(bootRecord, 0) == 0, "boot record descriptor type")
		expectAscii(expect, bootRecord, 1, "CD001")
		expectAscii(expect, bootRecord, 7, "EL TORITO SPECIFICATION")
		const catalogLba = le32(bootRecord, 0x47)
		expect(catalogLba == 403, "boot catalog LBA=" .. catalogLba)

		-- El Torito boot catalog validation entry and initial entry.
		const catalogStatus, catalog = readLba(ide, catalogLba, 1)
		expect(band(catalogStatus, 0x08) ~= 0, "boot catalog did not assert DRQ")
		compareBytes(expect, "boot catalog", catalog, 0, realIso, catalogLba * 2048, 2048)
		expect(buffer.readu8(catalog, 0) == 0x01, "validation header id")
		expect(buffer.readu8(catalog, 1) == 0x00, "validation platform")
		expect(
			buffer.readu8(catalog, 30) == 0x55 and buffer.readu8(catalog, 31) == 0xAA,
			"validation key"
		)
		expect(buffer.readu8(catalog, 32) == 0x88, "initial entry bootable")
		expect(buffer.readu8(catalog, 33) == 0x00, "initial entry no-emulation")
		expect(le16(catalog, 34) == 0, "initial entry load segment=" .. le16(catalog, 34))
		const imageSectors = le16(catalog, 38)
		const imageLba = le32(catalog, 40)
		expect(imageSectors == 4, "initial entry sector count=" .. imageSectors)
		expect(imageLba == 404, "initial entry load RBA=" .. imageLba)

		-- The same image through READ(10), READ(12) and READ(16).
		local firstImage
		for _, opcode in ipairs({ 0x28, 0xA8, 0x88 }) do
			const imageStatus, image = readLba(ide, imageLba, imageSectors, opcode)
			expect(
				band(imageStatus, 0x08) ~= 0,
				string.format("image opcode %02X did not assert DRQ", opcode)
			)
			compareBytes(
				expect,
				string.format("image opcode %02X", opcode),
				image,
				0,
				realIso,
				imageLba * 2048,
				imageSectors * 2048
			)
			firstImage = firstImage or image
		end
		expect(
			buffer.readu8(firstImage, 0) == 0xFA
				and buffer.readu8(firstImage, 1) == 0xEA
				and buffer.readu8(firstImage, 2) == 0x6C
				and buffer.readu8(firstImage, 3) == 0x7C,
			"El Torito boot signature"
		)
		expect(band(ide:in8(0x1F7), 0x08) == 0, "image transfer left DRQ set")

		-- READ CAPACITY and READ TOC report the same media size.
		status = sendPacket(ide, { 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
		expect(band(status, 0x08) ~= 0, "READ CAPACITY did not assert DRQ")
		const capacity = readBytes(ide, 8)
		expect(be32(capacity, 0) == totalSectors - 1, "capacity last LBA=" .. be32(capacity, 0))
		expect(be32(capacity, 4) == 2048, "capacity block size")

		status = sendPacket(ide, { 0x43, 0, 0, 0, 0, 0, 0, 0x00, 0xFF, 0, 0, 0 })
		expect(band(status, 0x08) ~= 0, "READ TOC did not assert DRQ")
		const toc = readBytes(ide, 20)
		expect(be16(toc, 0) == 18, "real ISO TOC length=" .. be16(toc, 0))
		expect(buffer.readu8(toc, 14) == 0xAA, "real ISO leadout track")
		expect(be32(toc, 16) == totalSectors, "real ISO leadout LBA=" .. be32(toc, 16))
	end)
end

T("machine_int19_resets_ide_channels", function(expect)
	const m = Machine.new({
		Memory = Memory,
		Cpu = Cpu,
		Pic = Pic,
		Cmos = Cmos,
		Ide = Ide,
	}, {
		memorySize = 1024 * 1024,
		hdd = buffer.create(32 * 1024 * 1024),
	})
	const ide = m.ide
	ide.master.error = 0x04
	ide.master.status = 0x41
	ide.slave.error = 0x04
	ide.slave.status = 0x41
	const cpu = m.cpu
	cpu:loadSeg("cs", 0x600)
	cpu.ip = 0x100
	cpu.halted = false
	m.mem:write8(0x6100, 0xCD)
	m.mem:write8(0x6101, 0x19)
	m.mem:write8(0x6102, 0xF4)
	m:run(8)
	expect(ide.master.error == 0x01, ("master error=%02X"):format(ide.master.error))
	expect(band(ide.master.status, 0x40) ~= 0, "master not ready after INT 19")
	expect(ide.slave.status == 0, "absent slave should stay not-ready")
end)

-- An unpopulated device position must float the ISA/PCI bus: every task-file
-- read returns 0xFF and writes are lost. The OTI-91X boot driver's detect loop
-- (seg0:6ECF) treats status 0xFF as "no device" (ERR bit set -> flip -> fail
-- the slot) and its scratch test (seg0:9548) needs IN 55 after OUT 55; a
-- channel that answers 0x00/0x41 or latches registers makes it probe phantom
-- ATAPI devices on the empty secondary/tertiary/quaternary channels.
T("ide_empty_position_reads_float_ff", function(expect)
	const ide = Ide.new({})
	for _, slave in ipairs({ false, true }) do
		selectDrive(ide, slave)
		const ports = { 0x1F0, 0x1F1, 0x1F2, 0x1F3, 0x1F4, 0x1F5, 0x1F6, 0x1F7, 0x3F6 }
		for _, port in ipairs(ports) do
			expect(
				ide:in8(port) == 0xFF,
				("%s read %03X = %02X, want FF"):format(
					slave and "slave" or "master",
					port,
					ide:in8(port)
				)
			)
		end
		expect(ide:in16(0x1F0) == 0xFFFF, "data word should float")
	end
end)

T("ide_empty_position_writes_are_lost", function(expect)
	const ide = Ide.new({})
	selectDrive(ide, true)
	ide:out8(0x1F2, 0x55)
	ide:out8(0x1F4, 0x55) -- the driver's scratch-register test
	ide:out8(0x1F5, 0x55)
	expect(ide:in8(0x1F2) == 0xFF, "count register did not float")
	expect(ide:in8(0x1F4) == 0xFF, "scratch test: wrote 55, want FF back")
	expect(ide:in8(0x1F5) == 0xFF, "cyl-high did not float")
	-- Commands execute nowhere: no status change, no error register, no IRQ.
	ide:out8(0x1F7, 0xEC) -- IDENTIFY DEVICE
	expect(ide:in8(0x1F7) == 0xFF, "IDENTIFY on empty position changed status")
	expect(ide:in8(0x1F1) == 0xFF, "error register did not float")
	expect(not ide.irqPending, "empty position raised IRQ14")
	ide:out8(0x1F7, 0x08) -- DEVICE RESET
	expect(ide:in8(0x1F7) == 0xFF, "DEVICE RESET on empty position changed status")
	expect(not ide.irqPending, "DEVICE RESET on empty position raised IRQ14")
	ide:out8(0x1F7, 0xA0) -- PACKET
	expect(not ide.irqPending, "PACKET on empty position raised IRQ14")
end)

T("ide_empty_position_hides_atapi_signature", function(expect)
	const ide = Ide.new({})
	selectDrive(ide, true)
	-- SRST is channel-level and still runs, but with no device the task file
	-- keeps floating instead of reloading a signature.
	ide:out8(0x3F6, 0x04)
	ide:out8(0x3F6, 0x00)
	expect(ide:in8(0x1F5) == 0xFF, "cyl-high should float, not report 0xEB")
	expect(ide:in8(0x1F4) == 0xFF, "cyl-low should float, not report 0x14")
	expect(ide:in8(0x1F7) == 0xFF, "status should float after SRST")
end)

T("ide_present_cd_signature_survives", function(expect)
	const ide = Ide.new({ cdrom = makeIso() })
	selectDrive(ide, true)
	ide:out8(0x3F6, 0x04)
	ide:out8(0x3F6, 0x00)
	expect(ide:in8(0x1F5) == 0xEB, "ATAPI signature cyl-high")
	expect(ide:in8(0x1F4) == 0x14, "ATAPI signature cyl-low")
	-- The scratch registers of a live device still latch.
	ide:out8(0x1F4, 0x55)
	expect(ide:in8(0x1F4) == 0x55, "live device scratch test")
end)

T("machine_secondary_channel_is_empty_bus", function(expect)
	const m = Machine.new({
		Memory = Memory,
		Cpu = Cpu,
		Pic = Pic,
		Cmos = Cmos,
		Ide = Ide,
	}, {
		memorySize = 1024 * 1024,
		hdd = buffer.create(32 * 1024 * 1024),
	})
	const io = m.cpu.io
	-- Both secondary positions are empty: the driver probing 0x170 must see
	-- the floating bus, including with the slave selected.
	io.out8(0x176, 0xF0)
	expect(io.in8(0x177) == 0xFF, "secondary slave status should float")
	expect(io.in8(0x174) == 0xFF, "secondary slave cyl-low should float")
	expect(io.in8(0x376) == 0xFF, "secondary alt status should float")
	io.out8(0x177, 0xEC)
	expect(io.in8(0x177) == 0xFF, "secondary IDENTIFY must not answer")
	expect(not m.ide2.irqPending, "secondary probe must not raise IRQ15")
	-- The primary slave position is empty but the master is present, so the
	-- master answers the slave's status with 00h (BSY clear).
	io.out8(0x1F6, 0xF0)
	expect(io.in8(0x1F7) == 0x00, "primary slave status should read 00h")
end)

-- Both devices of a cable take every register write. Windows 98 sends the
-- geometry of a disk with 32 heads as 1F6 = BFh, which selects the slave, and
-- writes the next command's sector and count before it selects the master.
T("ide_registers_written_with_the_absent_slave_selected", function(expect)
	const ide = Ide.new({ hdd = makeHdd() })
	ide:out8(0x1F6, 0xE0)
	for offset = 2, 5 do
		ide:out8(0x1F0 + offset, 7)
	end
	ide:out8(0x1F6, 0xBF)
	ide:out8(0x1F2, 63)
	ide:out8(0x1F7, 0x91)
	expect(ide:in8(0x1F7) == 0 and not ide.irqPending, "the absent slave ran a command")
	ide:out8(0x1F2, 1)
	ide:out8(0x1F3, 63)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	expect(ide:in8(0x1F3) == 0xFF, "the absent slave's registers float")
	ide:out8(0x1F6, 0xE0)
	ide:out8(0x1F7, 0x20)
	expect(ide:in8(0x1F0) == 0xA0, "the master read another sector")
	for _ = 2, 512 do
		ide:in8(0x1F0)
	end
	expect(band(ide:in8(0x1F7), 0x08) == 0, "the master read more than one sector")
end)

T("ata_diagnostic_and_srst_report_code_01_and_signatures", function(expect)
	const ide = Ide.new({ hdd = makeHdd(), cdrom = makeIso() })
	local function checkSignatures(label)
		for _, slave in { false, true } do
			selectDrive(ide, slave)
			expect(ide:in8(0x1F1) == 0x01, ("%s error=%02X"):format(label, ide:in8(0x1F1)))
			expect(ide:in8(0x1F2) == 1 and ide:in8(0x1F3) == 1, label .. " count/sector")
			const signature = ide:in8(0x1F4) + ide:in8(0x1F5) * 256
			expect(
				signature == (if slave then 0xEB14 else 0),
				("%s sig=%04X"):format(label, signature)
			)
		end
	end
	local function disturb()
		for _, slave in { false, true } do
			selectDrive(ide, slave)
			ide:out8(0x1F7, 0xFF) -- unknown command: ABRT
			expect(ide:in8(0x1F1) == 0x04, "setup")
			for offset = 2, 5 do
				ide:out8(0x1F0 + offset, 0x77)
			end
		end
	end
	checkSignatures("power-on")
	disturb()
	ide:out8(0x1F7, 0x90)
	expect(ide:takeIrq(), "diagnostic IRQ")
	checkSignatures("diagnostic")
	disturb()
	ide:out8(0x3F6, 0x04)
	ide:out8(0x3F6, 0x00)
	checkSignatures("SRST")
end)

-- Send a PACKET command with a byte count limit in the cylinder registers.
local function sendLimitedPacket(ide, limit, packet)
	selectDrive(ide, true)
	ide:out8(0x1F4, band(limit, 0xFF))
	ide:out8(0x1F5, rshift(limit, 8))
	ide:out8(0x1F7, 0xA0)
	submitPacket(ide, packet)
end

-- Read a PACKET command's data the way an ATAPI driver does: one interrupt,
-- one interrupt reason and one byte count per block.
local function readBlocks(ide, expect, total)
	const sizes = {}
	const out = buffer.create(total + 1)
	local pos = 0
	for _ = 1, 1000 do
		expect(ide:takeIrq(), "block IRQ missing")
		if band(ide:in8(0x1F7), 0x08) == 0 then
			break
		end
		expect(ide:in8(0x1F2) == 0x02, "data interrupt reason")
		const count = ide:in8(0x1F4) + ide:in8(0x1F5) * 256
		sizes[#sizes + 1] = count
		for offset = 0, count - 1, 2 do
			buffer.writeu16(out, pos + offset, ide:in16(0x1F0))
		end
		pos += count
	end
	expect(ide:in8(0x1F2) == 0x03, "completion interrupt reason")
	expect(ide:in8(0x1F7) == 0x50, "completion status")
	expect(not ide:takeIrq(), "extra IRQ")
	expect(pos == total, ("got %d of %d bytes"):format(pos, total))
	return sizes, out
end

T("atapi_pio_honours_the_byte_count_limit", function(expect)
	const iso = makeIso()
	const ide = Ide.new({ cdrom = iso })
	const read3 = { 0x28, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0 }
	sendLimitedPacket(ide, 2048, read3)
	local sizes, data = readBlocks(ide, expect, 3 * 2048)
	expect(table.concat(sizes, ",") == "2048,2048,2048", "blocks " .. table.concat(sizes, ","))
	compareBytes(expect, "blocked read", data, 0, iso, 0, 3 * 2048)

	-- An odd limit rounds down; the last block is whatever is left.
	sendLimitedPacket(ide, 4001, read3)
	sizes, data = readBlocks(ide, expect, 3 * 2048)
	expect(table.concat(sizes, ",") == "4000,2144", "odd limit " .. table.concat(sizes, ","))
	compareBytes(expect, "odd-limit read", data, 0, iso, 0, 3 * 2048)

	-- An odd total ends in a padded word and still completes.
	sendLimitedPacket(ide, 0xFFFF, { 0x12, 0, 0, 0, 5, 0 })
	sizes, data = readBlocks(ide, expect, 5)
	expect(sizes[1] == 5 and buffer.readu8(data, 4) == 31, "odd byte count")
end)

T("atapi_pio_read_over_64k_is_split", function(expect)
	const iso = buffer.create(40 * 2048)
	for sector = 0, 39 do
		buffer.fill(iso, sector * 2048, sector + 1, 2048)
	end
	const ide = Ide.new({ cdrom = iso })
	sendLimitedPacket(ide, 0, { 0x28, 0, 0, 0, 0, 0, 0, 0, 40, 0, 0, 0 })
	const sizes, data = readBlocks(ide, expect, 40 * 2048)
	expect(table.concat(sizes, ",") == "65534,16386", table.concat(sizes, ","))
	compareBytes(expect, "long read", data, 0, iso, 0, 40 * 2048)
end)

T("bmide_dma_starts_when_the_host_sets_start_after_the_command", function(expect)
	const hdd = makeHdd()
	const iso = makeIso()
	const mem = Memory.new(16 * 1024 * 1024)
	const ide = Ide.new({ hdd = hdd, cdrom = iso, mem = mem })
	local function arm(address, length)
		mem:write32(0x40000, address)
		mem:write32(0x40004, bor(0x80000000, length))
		ide:bmOut8(0xC000, 0)
		ide:bmOut32(0xC004, 0x40000)
		ide:bmOut8(0xC002, 0x06)
	end
	local function command(lba, opcode)
		selectDrive(ide, false)
		ide:out8(0x1F2, 1)
		ide:out8(0x1F3, lba)
		ide:out8(0x1F4, 0)
		ide:out8(0x1F5, 0)
		ide:out8(0x1F7, opcode)
		expect(ide:in8(0x1F7) == 0x80, "waiting command is not busy")
		expect(not ide:takeIrq(), "IRQ before START")
	end
	local function finished(label)
		expect(ide:in8(0x1F7) == 0x50, label .. " status")
		expect(band(ide:bmIn8(0xC002), 0x07) == 0x04, label .. " bus-master status")
		expect(ide:takeIrq(), label .. " IRQ")
	end

	arm(0x50000, 512)
	command(63, 0xC8)
	ide:bmOut8(0xC000, 0x09)
	finished("read")
	compareBytes(expect, "late-start read", mem:copyTo(0x50000, 512), 0, hdd, 63 * 512, 512)

	arm(0x50000, 512)
	command(200, 0xCA)
	ide:bmOut8(0xC000, 0x01)
	finished("write")
	compareBytes(expect, "late-start write", hdd, 200 * 512, hdd, 63 * 512, 512)

	arm(0x60000, 2048)
	selectDrive(ide, true)
	ide:out8(0x1F1, 0x01)
	ide:out8(0x1F7, 0xA0)
	submitPacket(ide, { 0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0 })
	expect(not ide:takeIrq(), "ATAPI IRQ before START")
	ide:bmOut8(0xC000, 0x09)
	finished("ATAPI")
	expect(ide:in8(0x1F2) == 0x03, "ATAPI completion reason")
	compareBytes(expect, "late-start ATAPI", mem:copyTo(0x60000, 2048), 0, iso, 0, 2048)

	-- SRST drops a command that never got its START.
	arm(0x50000, 512)
	command(63, 0xC8)
	ide:out8(0x3F6, 0x04)
	ide:out8(0x3F6, 0x00)
	ide:bmOut8(0xC000, 0x09)
	expect(not ide:takeIrq(), "cancelled DMA ran")
end)

T("ata_chs_addressing_uses_the_current_translation", function(expect)
	const hdd = buffer.create(4 * 1024 * 1024)
	for sector = 0, 8191 do
		buffer.writeu16(hdd, sector * 512, sector)
	end
	const ide = Ide.new({ hdd = hdd })
	local function read(cylinder, head, sector)
		ide:out8(0x1F6, 0xA0 + head)
		ide:out8(0x1F2, 1)
		ide:out8(0x1F3, sector)
		ide:out8(0x1F4, cylinder)
		ide:out8(0x1F5, 0)
		ide:out8(0x1F7, 0x20)
		if band(ide:in8(0x1F7), 0x01) ~= 0 then
			return nil
		end
		return buffer.readu16(readBytes(ide, 512), 0)
	end
	expect(read(0, 0, 1) == 0, "C0 H0 S1")
	expect(read(2, 3, 4) == (2 * 16 + 3) * 63 + 3, "default 16/63 translation")
	expect(read(0, 0, 0) == nil and ide:in8(0x1F1) == 0x10, "sector 0 must report IDNF")
	ide:out8(0x1F6, 0xA3) -- 4 heads
	ide:out8(0x1F2, 17) -- 17 sectors per track
	ide:out8(0x1F7, 0x91)
	expect(read(2, 3, 4) == (2 * 4 + 3) * 17 + 3, "4/17 translation")
	expect(read(0, 4, 1) == nil, "head outside the translation")
	ide:out8(0x1F7, 0xEC)
	const words = readWords(ide, 256)
	expect(words[56] == 4 and words[57] == 17, "IDENTIFY current translation")
	expect(words[4] == 16 and words[7] == 63, "IDENTIFY default translation")
end)

T("ata_mandatory_non_data_commands", function(expect)
	const ide = Ide.new({ hdd = makeHdd() })
	for _, opcode in { 0x10, 0x40, 0x41, 0x70, 0xE1, 0xE5 } do
		selectDrive(ide, false)
		ide:out8(0x1F2, 1)
		ide:out8(0x1F3, 5)
		ide:out8(0x1F4, 0)
		ide:out8(0x1F5, 0)
		ide:out8(0x1F7, opcode)
		expect(ide:takeIrq(), ("%02X raised no IRQ"):format(opcode))
		expect(ide:in8(0x1F7) == 0x50, ("%02X status=%02X"):format(opcode, ide:in8(0x1F7)))
	end
	expect(ide:in8(0x1F2) == 0xFF, "CHECK POWER MODE result")
	ide:out8(0x1F2, 1)
	ide:out8(0x1F5, 0xFF)
	ide:out8(0x1F7, 0x40)
	expect(band(ide:in8(0x1F7), 0x01) ~= 0, "VERIFY past the end passed")
end)

T("ata_write_commit_ends_on_the_disk_when_the_cd_is_selected", function(expect)
	const ide = Ide.new({ hdd = makeHdd(), cdrom = makeIso() })
	writeSectors(ide, 10, 1, 0x1234)
	selectDrive(ide, true)
	settleWrite(ide)
	expect(ide.master.status == 0x50, ("disk status=%02X"):format(ide.master.status))
	expect(ide.slave.status == 0x50, "CD status")
end)

T("ide_a_missing_master_floats_next_to_a_cd_drive", function(expect)
	const ide = Ide.new({ cdrom = makeIso() })
	selectDrive(ide, false)
	expect(ide:in8(0x1F7) == 0x7F, "status of the missing master")
	expect(ide:in8(0x3F6) == 0x7F, "alternate status of the missing master")
	ide:out8(0x1F7, 0xEC)
	expect(not ide:takeIrq(), "the missing master ran a command")
	selectDrive(ide, true)
	expect(ide:in8(0x1F7) == 0x50, "status of the CD drive")
	ide:out8(0x1F7, 0xA1)
	expect(ide:takeIrq() and band(ide:in8(0x1F7), 0x08) ~= 0, "the CD drive identifies itself")
end)

T("ata_pio_interrupts_once_per_sector", function(expect)
	const ide = Ide.new({ hdd = makeHdd() })
	selectDrive(ide, false)
	ide:out8(0x1F2, 3)
	ide:out8(0x1F3, 60)
	ide:out8(0x1F4, 0)
	ide:out8(0x1F5, 0)
	ide:out8(0x1F7, 0x20)
	for sector = 1, 3 do
		expect(ide:takeIrq(), "read IRQ for sector " .. sector)
		expect(not ide:takeIrq(), "second IRQ for sector " .. sector)
		readBytes(ide, 512)
	end
	expect(not ide:takeIrq(), "IRQ after the last sector was read")
	expect(ide:in8(0x1F7) == 0x50, "read completion status")

	ide:out8(0x1F2, 2)
	ide:out8(0x1F7, 0x30)
	for _ = 1, 256 do
		ide:out16(0x1F0, 0x1111)
	end
	expect(ide:takeIrq(), "IRQ between written sectors")
	expect(band(ide:in8(0x1F7), 0x08) ~= 0, "DRQ for the second sector")
	for _ = 1, 256 do
		ide:out16(0x1F0, 0x2222)
	end
	expect(not ide:takeIrq(), "IRQ during the commit")
	settleWrite(ide)
	expect(ide:takeIrq(), "completion IRQ")
end)

return TESTS
