--!nonstrict
-- Ne2000Tests.lua -- DP8390 registers, remote DMA, transmit and receive ring.

const band = bit32.band
const Ne2000 = require("../core/Ne2000")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function writeReg(n, offset, value)
	n:out8(0x300 + offset, value)
end

local function readReg(n, offset)
	return n:in8(0x300 + offset)
end

local function remoteWrite(n, address, bytes)
	writeReg(n, 8, band(address, 0xFF))
	writeReg(n, 9, band(bit32.rshift(address, 8), 0xFF))
	writeReg(n, 10, band(#bytes, 0xFF))
	writeReg(n, 11, band(bit32.rshift(#bytes, 8), 0xFF))
	writeReg(n, 0, 0x30) -- NODMA | RWRITE
	for index = 1, #bytes do
		n:out8(0x310, bytes[index])
	end
end

local function remoteRead(n, address, count)
	writeReg(n, 8, band(address, 0xFF))
	writeReg(n, 9, band(bit32.rshift(address, 8), 0xFF))
	writeReg(n, 10, band(count, 0xFF))
	writeReg(n, 11, band(bit32.rshift(count, 8), 0xFF))
	writeReg(n, 0, 0x28) -- NODMA | RREAD
	const out = {}
	for index = 1, count do
		out[index] = n:in8(0x310)
	end
	return out
end

T("reset_mac_and_registers", function(expect)
	const n = Ne2000.new({ mac = "52:54:00:AA:BB:CC" })
	expect(n:macString() == "52:54:00:AA:BB:CC", "mac")
	expect(band(readReg(n, 7), 0x80) ~= 0, "reset ISR")
	writeReg(n, 7, 0x80)
	expect(readReg(n, 7) == 0, "ISR clear")
	writeReg(n, 0, 0x40) -- page 1
	expect(readReg(n, 1) == 0x52 and readReg(n, 2) == 0x54, "PAR0/1")
	expect(readReg(n, 3) == 0x00 and readReg(n, 6) == 0xCC, "PAR2..5")
end)

T("remote_dma_write_read", function(expect)
	const n = Ne2000.new()
	remoteWrite(n, 0x4000, { 0x11, 0x22, 0x33, 0x44 })
	const got = remoteRead(n, 0x4000, 4)
	expect(
		got[1] == 0x11 and got[2] == 0x22 and got[3] == 0x33 and got[4] == 0x44,
		table.concat(got, ",")
	)
	expect(band(readReg(n, 7), 0x40) ~= 0, "RDC not set")
end)

T("transmit_frame_and_interrupt", function(expect)
	local sent = nil
	const n = Ne2000.new({
		transmit = function(frame)
			sent = frame
		end,
	})
	const frame = {}
	for index = 1, 60 do
		frame[index] = index
	end
	remoteWrite(n, 0x4000, frame)
	writeReg(n, 4, 0x40) -- TPSR
	writeReg(n, 5, 60)
	writeReg(n, 6, 0)
	writeReg(n, 15, 0x02) -- IMR: TX
	writeReg(n, 0, 0x24) -- NODMA | TXP
	expect(sent ~= nil and buffer.len(sent) == 60, "frame not transmitted")
	expect(band(readReg(n, 4), 0x01) ~= 0, "PTX not set")
	expect(n:irqPending(), "TX IRQ not pending")
	writeReg(n, 7, 0x02)
	expect(not n:irqPending(), "TX IRQ did not clear")
end)

T("receive_ring_header_and_irq", function(expect)
	const n = Ne2000.new()
	writeReg(n, 0, 0x22) -- start: a stopped chip receives nothing
	writeReg(n, 15, 0x01) -- IMR: RX
	const frame = buffer.create(60)
	for index = 0, 59 do
		buffer.writeu8(frame, index, index + 1)
	end
	expect(n:receive(frame), "receive rejected")
	expect(n:irqPending(), "RX IRQ not pending")
	const header = remoteRead(n, 0x4600, 4)
	expect(header[1] == 0x21, "RX status: intact, multicast")
	expect(header[2] == 0x47, "next page")
	expect(header[3] == 64 and header[4] == 0, "length includes the CRC")
	const body = remoteRead(n, 0x4604, 4)
	expect(body[1] == 1 and body[4] == 4, "body")
	expect(n:takeIrq(), "takeIrq")
	expect(not n:takeIrq(), "takeIrq repeated without ack")
	writeReg(n, 7, 0x01)
	expect(not n:irqPending(), "RX IRQ did not clear")
end)

T("receive_rejects_bad_frames", function(expect)
	const n = Ne2000.new()
	expect(not n:receive(buffer.create(60)), "stopped chip received")
	writeReg(n, 0, 0x22)
	expect(not n:receive(buffer.create(10)), "short frame accepted")
	expect(not n:receive(buffer.create(2000)), "oversize frame accepted")
end)

T("prom_reads_back_doubled_and_survives_par_writes", function(expect)
	const n = Ne2000.new({ mac = "52:54:00:AA:BB:CC" })
	writeReg(n, 0, 0x61) -- page 1
	writeReg(n, 1, 0x99)
	expect(n:in8(0x31F) == 0, "reset port")
	const prom = remoteRead(n, 0, 32)
	const want = { 0x52, 0x54, 0x00, 0xAA, 0xBB, 0xCC }
	for index, byte in want do
		expect(
			prom[index * 2 - 1] == byte and prom[index * 2] == byte,
			("PROM byte %d = %02X"):format(index, prom[index * 2 - 1])
		)
	end
	expect(prom[29] == 0x57 and prom[32] == 0x57, "16-bit card signature")
end)

-- Windows 98's NE2000 driver sets word mode (DCR 49h) and reads the station
-- address with six byte INs from a 12-byte remote read: each IN moves one word.
T("word_mode_byte_access_moves_a_word", function(expect)
	const n = Ne2000.new({ mac = "52:54:00:12:34:56" })
	writeReg(n, 14, 0x49) -- DCR: word transfers
	writeReg(n, 10, 12) -- remote byte count: six words
	writeReg(n, 11, 0)
	writeReg(n, 8, 0)
	writeReg(n, 9, 0)
	writeReg(n, 0, 0x0A) -- START | RREAD
	const mac = {}
	for index = 1, 6 do
		mac[index] = n:in8(0x310)
	end
	expect(
		mac[1] == 0x52 and mac[2] == 0x54 and mac[3] == 0x00 and mac[4] == 0x12 and mac[6] == 0x56,
		("station address %02X-%02X-%02X-%02X-%02X-%02X"):format(table.unpack(mac))
	)
	expect(readReg(n, 8) == 12, "remote address advanced by a word per IN")
	remoteWrite(n, 0x4000, { 0xAB, 0xCD }) -- count 2: the first OUT already moves the word
	expect(readReg(n, 8) == 2, "byte OUT stores a word")
	writeReg(n, 14, 0x48) -- byte mode
	const back = remoteRead(n, 0x4000, 2)
	expect(back[1] == 0xAB and back[2] == 0x00, "word written with a zero high byte")
end)

-- A driver: programs a ring, drains frames through remote DMA using the ring
-- headers and BNRY as the DP8390 datasheet describes.
local function openRing(first, stop)
	const n = Ne2000.new()
	writeReg(n, 1, first)
	writeReg(n, 2, stop)
	writeReg(n, 3, first) -- BNRY
	writeReg(n, 0, 0x61)
	writeReg(n, 7, first) -- CURR
	writeReg(n, 0, 0x22)
	writeReg(n, 7, 0xFF)
	return n
end

local function testFrame(length, seed)
	const frame = buffer.create(length)
	for index = 0, length - 1 do
		buffer.writeu8(frame, index, band(index * 7 + seed, 0xFE))
	end
	return frame
end

local function takeFrame(n, page)
	const header = remoteRead(n, page * 256, 4)
	const length = header[3] + header[4] * 256 - 4
	const body = remoteRead(n, page * 256 + 4, length)
	writeReg(n, 3, header[2])
	return body, header[2]
end

T("loopback_keeps_diagnostic_frames_off_the_wire", function(expect)
	const n = openRing(0x46, 0x50)
	local sent = 0
	n.transmit = function()
		sent += 1
	end
	const frame = table.create(60, 0xAA)
	frame[60] = 0x55
	remoteWrite(n, 0x4000, frame)
	writeReg(n, 4, 0x40)
	writeReg(n, 5, 60)
	writeReg(n, 15, 1) -- RX interrupt only
	writeReg(n, 13, 0x02) -- internal loopback
	writeReg(n, 0, 0xA2) -- page 2
	expect(readReg(n, 13) == 0x02, "TCR readback")
	writeReg(n, 0, 0x26)
	expect(sent == 0, "loopback escaped to host")
	expect(band(readReg(n, 7), 3) == 3 and n:irqPending(), "missing RX or TX completion")
	const body = takeFrame(n, 0x46)
	expect(#body == 60 and body[1] == 0xAA and body[60] == 0x55, "loopback payload")
	writeReg(n, 7, 0xFF)
	writeReg(n, 13, 0)
	writeReg(n, 0, 0x26)
	expect(sent == 1 and band(readReg(n, 7), 3) == 2, "normal TX after loopback")
end)

T("long_frames_wrap_at_pstop_and_free_through_bnry", function(expect)
	const n = openRing(0x46, 0x50) -- 10 pages: one full frame at a time
	local page = 0x46
	for round = 1, 12 do
		const frame = testFrame(1514, round)
		expect(n:receive(frame), ("round %d rejected"):format(round))
		const body, nextPage = takeFrame(n, page)
		expect(#body == 1514, "length " .. #body)
		for index = 1, #body do
			if body[index] ~= buffer.readu8(frame, index - 1) then
				expect(false, ("round %d byte %d differs"):format(round, index))
				break
			end
		end
		const want = 0x46 + (page - 0x46 + 6) % 10
		expect(nextPage == want, ("next page %02X want %02X"):format(nextPage, want))
		page = nextPage
	end
	expect(band(readReg(n, 7), 0x10) == 0, "OVW without an overflow")
end)

T("full_ring_sets_ovw_and_keeps_unread_frames", function(expect)
	const n = openRing(0x46, 0x50)
	expect(n:canReceive(1514), "empty ring")
	expect(n:receive(testFrame(1514, 1)), "first frame")
	expect(not n:canReceive(1514), "canReceive with 4 pages free")
	expect(not n:receive(testFrame(1514, 2)), "overflow accepted")
	expect(band(readReg(n, 7), 0x10) ~= 0, "OVW not set")
	const body = takeFrame(n, 0x46)
	expect(body[1] == band(1, 0xFE) and #body == 1514, "unread frame damaged")
	expect(n:receive(testFrame(1514, 3)), "ring not reusable after BNRY")
end)

T("guest_register_garbage_never_throws", function(expect)
	const n = Ne2000.new()
	local seed = 1
	local function nextByte()
		seed = (seed * 1103515245 + 12345) % 0x80000000
		return band(bit32.rshift(seed, 16), 0xFF)
	end
	const ok, err = pcall(function()
		for _ = 1, 20000 do
			n:out8(0x300 + band(nextByte(), 0x17), nextByte())
			n:in16(0x310)
			if band(seed, 0x70000) == 0 then
				n:receive(testFrame(1514, 0))
			end
		end
		-- A transmit buffer that runs past the end of packet memory.
		writeReg(n, 0, 0x22)
		writeReg(n, 4, 0x7F)
		writeReg(n, 5, 0xEA)
		writeReg(n, 6, 0x05)
		writeReg(n, 0, 0x26)
	end)
	expect(ok, tostring(err))
	expect(band(readReg(n, 0), 0x04) == 0, "TXP stuck after a failed transmit")
end)

return TESTS
