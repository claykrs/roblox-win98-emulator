--!nonstrict
-- LptTests.lua -- LPT1 data/control/strobe and status bytes.

const Lpt = require("../core/Lpt")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

T("data_latch_and_status", function(expect)
	const lpt = Lpt.new()
	lpt:out8(0x378, 0x41)
	expect(lpt:in8(0x378) == 0x41, "data latch")
	expect(lpt:in8(0x379) == 0xD8, "status")
	expect(lpt:in8(0x37A) == 0x0C, "control reset value")
end)

-- SeaBIOS INT 17h returns the status port XOR 48h in AH, where bit 0 means
-- timeout and bit 3 an I/O error; DOS then reports "Not ready writing device LPT1".
T("bios_status_reads_ready_without_timeout", function(expect)
	const lpt = Lpt.new()
	const ah = bit32.bxor(lpt:in8(0x379), 0x48)
	expect(ah == lpt:intStatus(), ("AH=%02X"):format(ah))
end)

-- INT 17h AH=00 waits after the strobe until it reads ACK (bit 6) low; without
-- the pulse it times out after every byte.
T("strobe_is_acknowledged_once", function(expect)
	const lpt = Lpt.new()
	lpt:out8(0x37A, 0x0D)
	expect(lpt:in8(0x379) == 0xD8, "acknowledged before the byte was latched")
	lpt:out8(0x37A, 0x0C)
	const status = lpt:in8(0x379)
	expect(status == 0x98, ("no ACK pulse: %02X"):format(status))
	expect(lpt:in8(0x379) == 0xD8, "ACK did not end")
	lpt:out8(0x37A, 0x0D)
	lpt:out8(0x37A, 0x0C)
	lpt:reset()
	expect(lpt:in8(0x379) == 0xD8, "ACK survived reset")
end)

T("strobe_emits_centronics_byte", function(expect)
	local output = ""
	const lpt = Lpt.new({
		write = function(_backend, text)
			output ..= text
		end,
	})
	lpt:out8(0x378, string.byte("Z"))
	lpt:out8(0x37A, 0x0D) -- STROBE high
	lpt:out8(0x37A, 0x0C) -- falling edge latches
	expect(output == "Z", "output=" .. output)
	expect(lpt.bytes == 1, "byte count")
	lpt:writeText("RV")
	expect(output == "ZRV", "writeText=" .. output)
end)

return TESTS
