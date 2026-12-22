--!nonstrict
-- Sb16Tests.lua -- DSP reset/version, mixer, FM, and 8-bit DMA playback.

const band, rshift = bit32.band, bit32.rshift
const Dma = require("../core/Dma")
const Opl3 = require("../core/Opl3")
const Sb16 = require("../core/Sb16")

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function newDma()
	const memory = buffer.create(0x40000)
	const dma = Dma.new({
		read8 = function(address)
			if address < buffer.len(memory) then
				return buffer.readu8(memory, address)
			end
			return 0xFF
		end,
		write8 = function(address, value)
			if address < buffer.len(memory) then
				buffer.writeu8(memory, address, band(value, 0xFF))
			end
		end,
	})
	return dma, memory
end

local function programPlayback(dma, address, count, page, mode)
	dma:out8(0x0C, 0)
	dma:out8(0x02, band(address, 0xFF))
	dma:out8(0x02, band(rshift(address, 8), 0xFF))
	dma:out8(0x03, band(count, 0xFF))
	dma:out8(0x03, band(rshift(count, 8), 0xFF))
	dma:out8(0x83, page)
	dma:out8(0x0B, mode)
	dma:out8(0x0A, 0x01) -- unmask channel 1
end

local function collectSink()
	const frames = {}
	const sink = function(samples)
		const copy = buffer.create(buffer.len(samples))
		buffer.copy(copy, 0, samples, 0, buffer.len(samples))
		frames[#frames + 1] = copy
	end
	return frames, sink
end

local function resetDsp(sb)
	sb:out8(0x226, 1)
	sb:out8(0x226, 0)
end

local function writeCommand(sb, command, params)
	sb:out8(0x22C, command)
	for _, value in ipairs(params or {}) do
		sb:out8(0x22C, value)
	end
end

T("sb16_reset_signature_and_version", function(expect)
	const sb = Sb16.new()
	resetDsp(sb)
	expect(band(sb:in8(0x22E), 0x80) ~= 0, "DSP status did not report data")
	expect(sb:in8(0x22A) == 0xAA, "DSP reset signature")
	expect(band(sb:in8(0x22E), 0x80) == 0, "DSP status did not clear")
	writeCommand(sb, 0xE1)
	expect(band(sb:in8(0x22E), 0x80) ~= 0, "version data not available")
	expect(sb:in8(0x22A) == 4, "DSP major version")
	expect(sb:in8(0x22A) == 5, "DSP minor version")
end)

T("sb16_mixer", function(expect)
	const sb = Sb16.new()
	sb:out8(0x224, 0x22)
	sb:out8(0x225, 0x1F)
	expect(sb:in8(0x224) == 0x22, "mixer address readback")
	expect(sb:in8(0x225) == 0x1F, "mixer data readback")
	sb:out8(0x224, 0x04)
	sb:out8(0x225, 0x77)
	expect(sb:in8(0x225) == 0x77, "second mixer register")
	sb:out8(0x224, 0x00)
	sb:out8(0x225, 0x00)
	expect(sb:in8(0x225) == 0, "mixer reset register")
end)

-- A stand-in OPL3 that records what reaches it.
local function fakeFm()
	const fm = { SAMPLE_RATE = 49716, writes = {}, active = false, seconds = 0 }
	function fm:in8(offset)
		return 0xC0 + offset
	end
	function fm:out8(offset, value)
		self.writes[#self.writes + 1] = { offset, value }
	end
	function fm:advance(seconds)
		self.seconds += seconds
	end
	function fm:isActive()
		return self.active
	end
	function fm:render(frames)
		return buffer.create(frames * 4)
	end
	return fm
end

T("fm_ports_reach_the_opl3", function(expect)
	const fm = fakeFm()
	const sb = Sb16.new({ fm = fm })
	for index, port in { 0x388, 0x389, 0x38A, 0x38B, 0x220, 0x223, 0x228, 0x229 } do
		const offset = ({ 0, 1, 2, 3, 0, 3, 0, 1 })[index]
		sb:out8(port, index)
		const write = fm.writes[index]
		expect(write[1] == offset and write[2] == index, ("write to %Xh"):format(port))
		expect(sb:in8(port) == 0xC0 + offset, ("read of %Xh"):format(port))
	end
	expect(Sb16.new():in8(0x388) == 0xFF, "no FM chip reads open bus")
end)

T("adlib_detection_within_one_tick", function(expect)
	const sb = Sb16.new({ fm = Opl3.new() })
	local function fmWrite(register, value)
		sb:out8(0x388, register)
		sb:out8(0x389, value)
	end
	sb.tickCounts = 500
	fmWrite(4, 0x60)
	fmWrite(4, 0x80)
	expect(sb:in8(0x388) == 0, "status before")
	fmWrite(2, 0xFF)
	fmWrite(4, 0x21)
	sb.tickCounts += 80 -- 67 us
	expect(sb:in8(0x388) == 0, "timer 1 early")
	sb.tickCounts += 40
	expect(sb:in8(0x388) == 0xC0, "timer 1 did not expire")
	sb:tick()
	expect(sb.fmCounts == 0, "the tick did not catch up")
end)

T("fm_renders_in_guest_time_and_before_register_writes", function(expect)
	const fm = fakeFm()
	local frames, format = 0, nil
	const sb = Sb16.new({
		fm = fm,
		sink = function(samples, sampleFormat)
			frames += buffer.len(samples) / 4
			format = sampleFormat
		end,
	})
	for _ = 1, 100 do
		sb:tick()
	end
	expect(frames == 0 and fm.seconds > 0.085, "a silent chip rendered or its timers stood still")
	fm.active = true
	for _ = 1, 1165 do -- one second
		sb:tick()
	end
	sb:out8(0x388, 0xB0)
	expect(math.abs(frames - 49716) < 50, "frames in one second: " .. frames)
	expect(format.source == "fm" and format.rate == 49716 and format.channels == 2, "format")
end)

T("sb16_single_cycle_dma", function(expect)
	const dma, memory = newDma()
	const frames, sink = collectSink()
	const sb = Sb16.new({ dma = dma, sink = sink })
	resetDsp(sb)
	for index = 0, 3 do
		buffer.writeu8(memory, 0x010100 + index, 0x10 + index)
	end
	programPlayback(dma, 0x0100, 3, 0x01, 0x49) -- single, read, channel 1
	writeCommand(sb, 0xD1) -- speaker on
	writeCommand(sb, 0x14, { 0x03, 0x00 })
	expect(#frames == 1, "no playback frame")
	expect(buffer.len(frames[1]) == 4, "playback length=" .. buffer.len(frames[1]))
	expect(
		buffer.readu8(frames[1], 0) == 0x10 and buffer.readu8(frames[1], 3) == 0x13,
		"playback data"
	)
	expect(sb.irqPending, "playback IRQ not pending")
	expect(sb:takeIrq(), "IRQ not taken")
	expect(not sb:takeIrq(), "IRQ was not cleared")
	expect(not sb.active, "single-cycle playback stayed active")
	expect(dma:read(1, 1) == nil, "DMA request survived single-cycle playback")
end)

T("sb16_autoinit_dma", function(expect)
	const dma, memory = newDma()
	const frames, sink = collectSink()
	const sb = Sb16.new({ dma = dma, sink = sink })
	resetDsp(sb)
	for index = 0, 3 do
		buffer.writeu8(memory, 0x020100 + index, 0x20 + index)
	end
	programPlayback(dma, 0x0100, 3, 0x02, 0x59) -- autoinit, read, channel 1
	writeCommand(sb, 0xD1)
	writeCommand(sb, 0x48, { 0x03, 0x00 }) -- block size; 1Ch has no parameters
	writeCommand(sb, 0x1C)
	expect(#frames == 1 and buffer.len(frames[1]) == 4, "autoinit first block")
	expect(sb:takeIrq(), "autoinit first IRQ")
	sb:in8(0x22E)
	expect(sb.active, "autoinit stopped after first block")
	expect(sb:pump() == 4, "autoinit second pump")
	expect(#frames == 2 and buffer.len(frames[2]) == 4, "autoinit second block")
	expect(buffer.readu8(frames[2], 0) == 0x20, "autoinit second data")
	expect(sb:takeIrq(), "autoinit second IRQ")
end)

-- The card holds its interrupt line up until the acknowledge, and the PC's
-- interrupt controller sees rising edges only. Windows 98 masks IRQ5 for good
-- when an interrupt arrives that mixer register 82h knows nothing about.
T("interrupt_line_stays_up_until_acknowledged", function(expect)
	const dma = newDma()
	const sb = Sb16.new({ dma = dma })
	const function pending(): number
		sb:out8(0x224, 0x82)
		return band(sb:in8(0x225), 0x07)
	end
	resetDsp(sb)
	programPlayback(dma, 0x0100, 3, 0x02, 0x59)
	writeCommand(sb, 0x48, { 0x03, 0x00 })
	writeCommand(sb, 0x1C)
	expect(sb:takeIrq() and pending() == 0x01, "first block")
	sb:pump()
	sb:pump()
	expect(not sb:takeIrq(), "no new edge before the acknowledge")
	sb:in8(0x22E)
	expect(not sb:takeIrq() and pending() == 0, "nothing left after it")
	sb:pump()
	expect(sb:takeIrq() and pending() == 0x01, "the next block interrupts again")
	-- The 16-bit and MIDI interrupts share the line.
	writeCommand(sb, 0xF3)
	expect(not sb:takeIrq() and pending() == 0x03, "16-bit, line already up")
	sb:in8(0x22E)
	writeCommand(sb, 0xF2)
	expect(not sb:takeIrq(), "the 16-bit one still holds it")
	sb:in8(0x22E)
	sb:in8(0x22F)
	writeCommand(sb, 0xF2)
	expect(sb:takeIrq(), "free again")
	-- A new transfer does not take back an interrupt.
	sb:in8(0x22E)
	writeCommand(sb, 0xF2)
	writeCommand(sb, 0x1C)
	expect(sb:takeIrq(), "still there after a new command")
end)

T("sb16_rates_block_and_speaker", function(expect)
	const frames, sink = collectSink()
	const sb = Sb16.new({ sink = sink })
	resetDsp(sb)
	writeCommand(sb, 0x40, { 0xD3 }) -- time constant for ~22.2 kHz
	expect(sb.sampleRate > 22000 and sb.sampleRate < 22500, "time constant rate=" .. sb.sampleRate)
	writeCommand(sb, 0x41, { 0x56, 0x22 }) -- 22050
	expect(sb.sampleRate == 22050, "sample rate=" .. sb.sampleRate)
	writeCommand(sb, 0x48, { 0xFF, 0x00 })
	expect(sb.blockSize == 256, "block size=" .. sb.blockSize)
	writeCommand(sb, 0xD1)
	expect(sb.speakerOn, "speaker did not turn on")
	writeCommand(sb, 0xD3)
	expect(not sb.speakerOn, "speaker did not turn off")
	-- A DSP 4 keeps playing with the speaker "off"; only D8h reports it.
	writeCommand(sb, 0x10, { 0x81 })
	for _ = 1, 20 do
		sb:tick()
	end
	expect(#frames > 0 and buffer.readu8(frames[1], 0) == 0x81, "speaker off muted a DSP 4")
end)

T("the_direct_dac_holds_each_sample_for_its_time", function(expect)
	const levels = {}
	const sb = Sb16.new({
		sink = function(samples, format)
			expect(format.source == "dsp" and format.bits == 8, "format")
			expect(math.abs(format.rate - 49715.9) < 0.1, "rate=" .. format.rate)
			for index = 0, buffer.len(samples) - 1 do
				table.insert(levels, buffer.readu8(samples, index))
			end
		end,
	})
	resetDsp(sb)
	-- A sample every 256 PIT counts, the way a timer interrupt plays them.
	for index = 0, 399 do
		writeCommand(sb, 0x10, { if index % 2 == 0 then 0x40 else 0xC0 })
		sb.tickCounts += 256
		if sb.tickCounts == 1024 then
			sb:tick()
			sb.tickCounts = 0
		end
	end
	for _ = 1, 200 do
		sb:tick()
	end
	const changes = {}
	for index = 2, #levels do
		if levels[index] ~= levels[index - 1] then
			table.insert(changes, index - 1)
		end
	end
	expect(levels[1] == 0x40, "first level")
	expect(#changes == 399, "level changes=" .. #changes)
	for index, at in changes do
		expect(math.abs(at - index * 256 / 24) <= 1, ("change %d at %d"):format(index, at))
	end
	-- The last level is held for a tenth of a second and no longer.
	const tail = (#levels - changes[399]) / 49716
	expect(tail > 0.09 and tail < 0.12, "tail=" .. tail)
	const played = #levels
	sb:tick()
	expect(#levels == played, "the idle DAC keeps playing")
end)

T("adpcm_playback", function(expect)
	const function play(command, bytes, autoinit)
		const dma, memory = newDma()
		const frames, sink = collectSink()
		const sb = Sb16.new({ dma = dma, sink = sink })
		resetDsp(sb)
		for index, byte in bytes do
			buffer.writeu8(memory, 0x0100FF + index, byte)
		end
		programPlayback(dma, 0x0100, #bytes - 1, 0x01, if autoinit then 0x59 else 0x49)
		if autoinit then
			writeCommand(sb, 0x48, { #bytes - 1, 0 })
			writeCommand(sb, command)
		else
			writeCommand(sb, command, { #bytes - 1, 0 })
		end
		expect(sb:takeIrq(), ("%Xh: no IRQ"):format(command))
		expect(sb.active == (autoinit == true), ("%Xh: active"):format(command))
		const heard = {}
		for _, frame in frames do
			for index = 0, buffer.len(frame) - 1 do
				table.insert(heard, buffer.readu8(frame, index))
			end
		end
		return table.concat(heard, " "), sb
	end
	-- 4 bits: 7 -> +7 and a larger step, F -> -15, 7 -> +30, 7 -> +60 at the largest,
	-- 0 -> +4 and back, 8 -> -2.
	expect(play(0x75, { 0x80, 0x7F, 0x77, 0x08 }) == "135 120 150 210 214 212", "4-bit")
	expect(play(0x7D, { 0x80, 0x7F, 0x77, 0x08 }, true) == "135 120 150 210 214 212", "auto-init")
	-- 2 bits: 1 -> +1, 1 -> +3, 3 -> -6, 0 -> +4.
	expect(play(0x17, { 0x80, 0x5C }) == "129 132 126 130", "2-bit")
	expect(play(0x1F, { 0x80, 0x5C }, true) == "129 132 126 130", "2-bit auto-init")
	-- 2.6 bits: 3 -> +3, 7 -> -7, and the two-bit code 1 -> 2 -> +10.
	expect(play(0x77, { 0x80, 0x7D }) == "131 124 134", "2.6-bit")
	-- Levels stop at the ends.
	expect(play(0x75, { 0xFE, 0x77 }) == "255 255", "clamp")
	-- Without a reference the next block goes on where the last one stopped.
	const heard, sb = play(0x74, { 0x70 })
	expect(heard == "135 136", "no reference: " .. heard)
	sb.dma:out8(0x0A, 0x01)
	sb.dma:out8(0x02, 0)
	sb.dma:out8(0x02, 1)
	sb.dma:out8(0x03, 0)
	sb.dma:out8(0x03, 0)
	writeCommand(sb, 0x74, { 0, 0 })
	expect(sb.adpcmSample == 143 + 1, "carried on to " .. sb.adpcmSample)
end)

T("adpcm_takes_its_playing_time", function(expect)
	const dma = newDma()
	const sb = Sb16.new({ dma = dma })
	resetDsp(sb)
	programPlayback(dma, 0x0100, 999, 0x01, 0x49)
	writeCommand(sb, 0x40, { 256 - 125 }) -- 8000 Hz
	writeCommand(sb, 0x74, { 0xE7, 0x03 }) -- 2000 samples in 1000 bytes: 250 ms
	local ticks = 0
	while not sb:takeIrq() and ticks < 1000 do
		sb:tick()
		ticks += 1
	end
	const seconds = ticks * 1024 / 1193182
	expect(math.abs(seconds - 0.25) < 0.006, "took " .. seconds)
end)

T("dma_identification_answers_in_memory", function(expect)
	const dma, memory = newDma()
	const sb = Sb16.new({ dma = dma })
	resetDsp(sb)
	-- Worked out from the table of increments: AAh - 106, then + 165 + 2, ...
	const answers = {}
	for _, value in { 0x00, 0x02, 0xFF, 0x80 } do
		programPlayback(dma, 0x0100, 0, 0x01, 0x45)
		writeCommand(sb, 0xE2, { value })
		table.insert(answers, buffer.readu8(memory, 0x010100))
	end
	expect(table.concat(answers, " ") == "64 231 125 87", table.concat(answers, " "))
	expect(sb.pendingNeeded == 0 and not sb.active, "left something behind")
end)

T("midi_bytes_are_not_commands", function(expect)
	const sb = Sb16.new({})
	resetDsp(sb)
	expect(sb:in8(0x22A) == 0xAA, "reset")
	writeCommand(sb, 0x38, { 0xE1 })
	expect(sb:in8(0x22E) == 0, "38h ran its MIDI byte")
	writeCommand(sb, 0x35, { 0xE1, 0xF2 })
	expect(sb:in8(0x22E) == 0 and not sb.irqPending, "UART mode ran a MIDI byte")
	resetDsp(sb)
	expect(sb:in8(0x22A) == 0xAA, "reset out of UART mode")
	writeCommand(sb, 0xE1)
	expect(sb:in8(0x22A) == 4, "commands work again")
end)

T("dsp_write_status_reads_ready", function(expect)
	const sb = Sb16.new()
	expect(band(sb:in8(0x22C), 0x80) == 0, "22Ch reads busy: drivers' write loops time out")
end)

T("dsp_identification_and_irq_probe", function(expect)
	const sb = Sb16.new()
	resetDsp(sb)
	expect(sb:in8(0x22A) == 0xAA, "reset signature")
	writeCommand(sb, 0xE0, { 0x55 })
	expect(sb:in8(0x22A) == 0xAA, "E0h complement")
	writeCommand(sb, 0xE4, { 0x3C })
	writeCommand(sb, 0xE8)
	expect(sb:in8(0x22A) == 0x3C, "test register")
	expect(not sb:takeIrq(), "IRQ before the probe")
	writeCommand(sb, 0xF2)
	expect(sb:takeIrq(), "F2h raised no IRQ")
	sb:out8(0x224, 0x80)
	expect(sb:in8(0x225) == 0x02, "mixer IRQ setup")
	sb:out8(0x224, 0x81)
	expect(sb:in8(0x225) == 0x22, "mixer DMA setup: DMA 1 and 5")
end)

T("dsp_copyright_string", function(expect)
	const sb = Sb16.new()
	resetDsp(sb)
	sb:in8(0x22A) -- the reset's AAh
	writeCommand(sb, 0xE3)
	local text = ""
	while band(sb:in8(0x22E), 0x80) ~= 0 do
		const byte = sb:in8(0x22A)
		if byte == 0 then
			break
		end
		text ..= string.char(byte)
	end
	expect(text == "COPYRIGHT (C) CREATIVE TECHNOLOGY LTD, 1992.", "E3h: " .. text)
end)

T("asp_registers_answer_and_survive_a_reset", function(expect)
	const sb = Sb16.new()
	resetDsp(sb)
	sb:in8(0x22A) -- the reset's AAh
	writeCommand(sb, 0x0F, { 0x09 })
	expect(sb:in8(0x22A) == 0xF8, "0Fh did not answer")
	writeCommand(sb, 0x0E, { 0x05, 0xAB })
	resetDsp(sb)
	sb:in8(0x22A)
	writeCommand(sb, 0x0F, { 0x05 })
	expect(sb:in8(0x22A) == 0xAB, "ASP register lost on reset")
end)

T("mixer_selects_irq_and_dma_channels", function(expect)
	const sb = Sb16.new()
	sb:out8(0x224, 0x80)
	sb:out8(0x225, 0x04)
	expect(sb.irq == 7 and sb:in8(0x225) == 0x04, "IRQ7 select")
	sb:out8(0x224, 0x81)
	sb:out8(0x225, 0x82)
	expect(sb.dmaChannel == 1 and sb.dma16Channel == 7, "DMA 1/7 select")
	expect(sb:in8(0x225) == 0x82, "81h readback")
	sb:out8(0x224, 0x81)
	sb:out8(0x225, 0x01)
	expect(sb.dmaChannel == 0 and sb.dma16Channel == nil, "no 16-bit channel")
	sb:out8(0x224, 0x00)
	sb:out8(0x225, 0x00) -- mixer reset keeps the resource selection
	expect(sb.irq == 7 and sb.dmaChannel == 0, "mixer reset changed resources")
end)

T("sixteen_bit_playback_uses_the_high_dma_channel", function(expect)
	const dma, memory = newDma()
	const frames, sink = collectSink()
	const sb = Sb16.new({ dma = dma, sink = sink })
	resetDsp(sb)
	-- Two signed 16-bit samples at 0x20000 on DMA 5 (word address, word count).
	buffer.writeu16(memory, 0x20000, 0x7F00)
	buffer.writeu16(memory, 0x20002, 0x8000)
	dma:out8(0xD8, 0) -- clear the flip-flop
	dma:out8(0xC4, 0x00)
	dma:out8(0xC4, 0x00)
	dma:out8(0xC6, 0x01) -- two words
	dma:out8(0xC6, 0x00)
	dma:out8(0x8B, 0x02)
	dma:out8(0xD6, 0x49) -- single, read, channel 5
	dma:out8(0xD4, 0x01) -- unmask channel 5
	-- No D1h first: the Windows 98 driver never turns the speaker on.
	writeCommand(sb, 0xB0, { 0x10, 0x01, 0x00 }) -- signed mono, two samples
	expect(#frames == 1 and buffer.len(frames[1]) == 4, "16-bit block not played")
	expect(
		buffer.readi16(frames[1], 0) == 0x7F00 and buffer.readi16(frames[1], 2) == -0x8000,
		"signed 16-bit samples"
	)
	expect(sb:takeIrq(), "16-bit IRQ")
	sb:out8(0x224, 0x82)
	expect(sb:in8(0x225) == 0x22, "82h reports a 16-bit interrupt")
	sb:in8(0x22F)
	expect(sb:in8(0x225) == 0x20, "22Fh did not acknowledge")
	writeCommand(sb, 0xF2)
	expect(sb:in8(0x225) == 0x21, "82h reports an 8-bit interrupt")
	sb:in8(0x22E)
	expect(sb:in8(0x225) == 0x20, "22Eh did not acknowledge")
end)

T("dsp4_commands_consume_three_parameters", function(expect)
	const dma, memory = newDma()
	const frames, sink = collectSink()
	const sb = Sb16.new({ dma = dma, sink = sink })
	resetDsp(sb)
	buffer.writeu8(memory, 0x010100, 0x77)
	programPlayback(dma, 0x0100, 3, 0x01, 0x49)
	writeCommand(sb, 0xD1)
	writeCommand(sb, 0xC0, { 0x00, 0x03, 0x00 })
	expect(#frames == 1 and buffer.len(frames[1]) == 4, "C0h playback")
	expect(sb:takeIrq(), "C0h IRQ")
	writeCommand(sb, 0xB0, { 0x10, 0xD3, 0x00 }) -- D3h here is a length byte
	expect(sb.speakerOn, "a parameter ran as a command")
end)

T("autoinit_blocks_are_paced_by_the_sample_rate", function(expect)
	const dma = newDma()
	const sb = Sb16.new({ dma = dma })
	resetDsp(sb)
	programPlayback(dma, 0x0100, 1023, 0x01, 0x59)
	writeCommand(sb, 0x41, { 0x2B, 0x11 }) -- 11025 Hz
	writeCommand(sb, 0x48, { 0xFF, 0x03 })
	writeCommand(sb, 0x1C)
	sb:takeIrq()
	local interrupts = 0
	for _ = 1, 1165 do -- one second
		sb:tick()
		if sb:takeIrq() then
			sb:in8(0x22E)
			interrupts += 1
		end
	end
	expect(interrupts >= 10 and interrupts <= 11, "blocks per second: " .. interrupts)
	writeCommand(sb, 0xDA)
	for _ = 1, 400 do
		sb:tick()
	end
	expect(sb:takeIrq() and not sb.active, "exit auto-init finishes the block")
end)

T("playback_waits_for_the_dma_channel", function(expect)
	const dma = newDma()
	const sb = Sb16.new({ dma = dma })
	resetDsp(sb)
	programPlayback(dma, 0x0100, 3, 0x01, 0x49)
	dma:out8(0x0A, 0x05) -- mask channel 1
	writeCommand(sb, 0x14, { 0x03, 0x00 })
	expect(not sb:takeIrq(), "finished without data")
	dma:out8(0x0A, 0x01)
	sb:tick()
	expect(sb:takeIrq(), "never finished after the channel was unmasked")
end)

T("a_block_takes_its_playing_time", function(expect)
	const dma, memory = newDma()
	local bytes, format = 0, nil
	const sb = Sb16.new({
		dma = dma,
		sink = function(samples, sampleFormat)
			bytes += buffer.len(samples)
			format = sampleFormat
		end,
	})
	resetDsp(sb)
	buffer.fill(memory, 0x010000, 0x40, 0x4000)
	programPlayback(dma, 0, 0x3FFF, 0x01, 0x49)
	writeCommand(sb, 0x41, { 0x2B, 0x11 }) -- 11025 Hz
	writeCommand(sb, 0xC0, { 0x20, 0xFF, 0x3F }) -- 8-bit stereo, 16384 samples
	expect(bytes == 0 and not sb:takeIrq(), "the block ended as it started")
	for _ = 1, 400 do
		sb:tick()
	end
	expect(math.abs(bytes - 7571) < 100, "bytes after 0.343 s: " .. bytes)
	expect(not sb:takeIrq(), "early interrupt")
	const left = dma:getChannel(1).currentCount + 1
	expect(left == 0x4000 - bytes, "the DMA count is not the play position")
	for _ = 1, 480 do
		sb:tick()
	end
	expect(bytes == 0x4000 and sb:takeIrq() and not sb.active, "the block did not finish")
	expect(format.rate == 11025 and format.channels == 2 and format.bits == 8, "format")
end)

T("time_constant_counts_both_channels", function(expect)
	const dma = newDma()
	const _, sink = collectSink()
	const sb = Sb16.new({ dma = dma, sink = sink })
	resetDsp(sb)
	sb:out8(0x224, 0x0E)
	sb:out8(0x225, 0x02) -- Sound Blaster Pro stereo
	programPlayback(dma, 0x0100, 1023, 0x01, 0x49)
	writeCommand(sb, 0x40, { 0xE9 }) -- 43478 bytes per second
	writeCommand(sb, 0x48, { 0xFF, 0x03 })
	writeCommand(sb, 0x91) -- high-speed single cycle
	expect(sb.active and sb.format.channels == 2, "91h did not start stereo playback")
	expect(sb.format.rate == 21739, "rate " .. sb.format.rate)
end)

T("silence_block_interrupts_after_its_length", function(expect)
	const frames, sink = collectSink()
	const sb = Sb16.new({ sink = sink })
	resetDsp(sb)
	writeCommand(sb, 0x41, { 0x1F, 0x40 }) -- 8000 Hz
	writeCommand(sb, 0x80, { 0x1F, 0x03 }) -- 800 samples: 0.1 s
	for _ = 1, 110 do
		sb:tick()
	end
	expect(not sb:takeIrq(), "80h ended early")
	for _ = 1, 15 do
		sb:tick()
	end
	expect(sb:takeIrq() and not sb.active and #frames == 0, "80h did not end")
end)

T("recording_without_a_source_is_silent", function(expect)
	const dma, memory = newDma()
	const frames, sink = collectSink()
	const sb = Sb16.new({ dma = dma, sink = sink })
	resetDsp(sb)
	buffer.fill(memory, 0x010100, 0x55, 8)
	programPlayback(dma, 0x0100, 3, 0x01, 0x45) -- single, write to memory, channel 1
	writeCommand(sb, 0xC8, { 0x00, 0x03, 0x00 }) -- unsigned mono
	expect(sb:takeIrq() and not sb.active, "recording never finished")
	expect(buffer.readu32(memory, 0x010100) == 0x80808080, "recorded bytes")
	expect(buffer.readu8(memory, 0x010104) == 0x55, "recording ran past its block")
	expect(#frames == 0, "recording was played")
end)

local function mixer(sb, index, value)
	sb:out8(0x224, index)
	if value then
		sb:out8(0x225, value)
	end
	return sb:in8(0x225)
end

T("pro_volumes_are_a_view_of_the_sb16_ones", function(expect)
	const sb = Sb16.new()
	expect(mixer(sb, 0x22) == 0xFF and mixer(sb, 0x30) == 0xF8, "power-on volume")
	mixer(sb, 0x22, 0xC4)
	expect(mixer(sb, 0x30) == 0xC8 and mixer(sb, 0x31) == 0x48, "22h sets 30h and 31h")
	mixer(sb, 0x35, 0x70)
	expect(mixer(sb, 0x26) == 0xF7, "35h shows in 26h")
	mixer(sb, 0x00, 0)
	expect(mixer(sb, 0x22) == 0xFF, "a mixer reset restores the volume")
	mixer(sb, 0x22, 0)
	resetDsp(sb)
	expect(mixer(sb, 0x22) == 0, "a DSP reset keeps it")
	sb:reset()
	expect(mixer(sb, 0x22) == 0xFF, "a hardware reset restores it")
end)

T("mixer_volumes_set_the_gain_of_each_source", function(expect)
	const sb = Sb16.new()
	const function near(source, left, right)
		const l, r = sb:gains(source)
		expect(
			math.abs(l - left) < 1e-6 and math.abs(r - right) < 1e-6,
			("%s gain %f %f"):format(source, l, r)
		)
	end
	near("dsp", 1, 1)
	mixer(sb, 0x32, 21 * 8) -- -20 dB
	near("dsp", 0.1, 1)
	near("fm", 1, 1)
	mixer(sb, 0x31, 26 * 8) -- master right: -10 dB
	near("dsp", 0.1, 10 ^ -0.5)
	near("cd", 1, 10 ^ -0.5)
	mixer(sb, 0x3C, 0x1B) -- CD left off
	near("cd", 0, 10 ^ -0.5)
	mixer(sb, 0x35, 0)
	near("fm", 1, 0)
	mixer(sb, 0x41, 0x80) -- output gain x4 on the left
	near("fm", 4, 0)
end)

-- Records `blocks` blocks of 441 frames (16-bit stereo, 44.1 kHz) while a source
-- plays one block of `left`/`right` per 10 ms, and returns the last frame.
local function recordLevels(sb, dma, memory, source, left, right)
	const played = buffer.create(441 * 4)
	for frame = 0, 440 do
		buffer.writei16(played, frame * 4, left)
		buffer.writei16(played, frame * 4 + 2, right)
	end
	dma:out8(0xD8, 0)
	dma:out8(0xC4, 0)
	dma:out8(0xC4, 0)
	dma:out8(0xC6, 0xFF)
	dma:out8(0xC6, 0x0F) -- 4096 words
	dma:out8(0x8B, 0x02)
	dma:out8(0xD6, 0x55) -- auto-init write to memory, channel 5
	dma:out8(0xD4, 0x01)
	writeCommand(sb, 0x42, { 0xAC, 0x44 })
	writeCommand(sb, 0xBE, { 0x30, 0xFF, 0x0F })
	local moved = 0
	for tick = 0, 200 do
		if tick % 11 == 0 then -- 9.4 ms: never late
			sb:capture(played, { source = source, rate = 44100 })
		end
		moved += sb:tick()
	end
	const last = (moved - 4) % 8192
	return buffer.readi16(memory, 0x020000 + last), buffer.readi16(memory, 0x020000 + last + 2)
end

T("recording_takes_the_cd_through_the_input_switches", function(expect)
	const dma, memory = newDma()
	const sb = Sb16.new({ dma = dma })
	resetDsp(sb)
	local left, right = recordLevels(sb, dma, memory, "cd", 8000, -4000)
	expect(left == 8000 and right == -4000, ("CD recorded as %d %d"):format(left, right))
	mixer(sb, 0x36, 21 * 8) -- CD left -20 dB
	mixer(sb, 0x3D, 0x06) -- both CD channels to the left
	mixer(sb, 0x3E, 0x00) -- nothing to the right
	mixer(sb, 0x3F, 0x40) -- left input gain x2
	left, right = recordLevels(sb, dma, memory, "cd", 8000, -4000)
	expect(left == -6400 and right == 0, ("switched CD recorded as %d %d"):format(left, right))
	left, right = recordLevels(sb, dma, memory, "fm", 8000, -4000)
	expect(left == 0 and right == 0, "MIDI recorded with its switches off")
	mixer(sb, 0x3D, 0x40)
	mixer(sb, 0x3E, 0x20)
	left, right = recordLevels(sb, dma, memory, "fm", 8000, -4000)
	expect(left == 16000 and right == -4000, ("MIDI recorded as %d %d"):format(left, right))
end)

T("a_recorded_tone_keeps_its_pitch_without_gaps", function(expect)
	const dma, memory = newDma()
	const sb = Sb16.new({ dma = dma })
	resetDsp(sb)
	programPlayback(dma, 0x0000, 0xFFFF, 0x01, 0x55)
	writeCommand(sb, 0x42, { 0x2B, 0x11 }) -- 11025 Hz
	writeCommand(sb, 0xCE, { 0x00, 0xFF, 0x1F }) -- 8-bit unsigned mono
	-- One second of a 441 Hz tone in CD sectors of 588 frames.
	local phase, due, moved = 0, 0, 0
	for _ = 1, 1165 do
		due += 1024 / 1193182 * 75
		if due >= 1 then
			due -= 1
			const sector = buffer.create(588 * 4)
			for frame = 0, 587 do
				const value = math.round(12800 * math.sin(phase * 2 * math.pi / 100))
				buffer.writei16(sector, frame * 4, value)
				phase += 1
			end
			sb:capture(sector, { source = "cd", rate = 44100 })
		end
		moved += sb:tick()
	end
	expect(moved > 10900 and moved <= 11026, "bytes in a second: " .. moved)
	-- 25 samples a period: compare each sample with the one a period later.
	local worst, loudest = 0, 0
	for index = 500, moved - 26 do
		const value = buffer.readu8(memory, 0x010000 + index)
		worst = math.max(worst, math.abs(value - buffer.readu8(memory, 0x010000 + index + 25)))
		loudest = math.max(loudest, math.abs(value - 128))
	end
	expect(worst <= 1, "the tone breaks by " .. worst)
	expect(loudest >= 48 and loudest <= 51, "level: " .. loudest)
end)

T("fm_is_recorded_even_when_the_host_does_not_listen", function(expect)
	const dma, memory = newDma()
	const fm = fakeFm()
	fm.active = true
	function fm:render(frames)
		const samples = buffer.create(frames * 4)
		for index = 0, frames * 2 - 1 do
			buffer.writei16(samples, index * 2, 0x1000)
		end
		return samples
	end
	const sb = Sb16.new({ dma = dma, fm = fm })
	resetDsp(sb)
	mixer(sb, 0x3D, 0x40)
	programPlayback(dma, 0x0100, 799, 0x01, 0x45)
	writeCommand(sb, 0x42, { 0x1F, 0x40 }) -- 8000 Hz
	writeCommand(sb, 0xC8, { 0x00, 0x1F, 0x03 }) -- 0.1 s unsigned mono
	for _ = 1, 130 do
		sb:tick()
	end
	expect(sb:takeIrq(), "recording never finished")
	expect(buffer.readu8(memory, 0x010100 + 40) == 0x80, "FM recorded before it played")
	for index = 300, 799 do
		expect(buffer.readu8(memory, 0x010100 + index) == 0x90, "gap at sample " .. index)
	end
end)

T("recording_asks_the_host_for_the_microphone", function(expect)
	const dma, memory = newDma()
	local asked, askedRate = 0, 0
	const sb = Sb16.new({
		dma = dma,
		microphone = function(frames, rate)
			asked += frames
			askedRate = rate
			const samples = buffer.create(frames * 2)
			for frame = 0, frames - 1 do
				buffer.writei16(samples, frame * 2, 0x2000)
			end
			return samples
		end,
	})
	resetDsp(sb)
	writeCommand(sb, 0x42, { 0x1F, 0x40 }) -- 8000 Hz
	writeCommand(sb, 0xC8, { 0x10, 0x4F, 0x00 }) -- signed mono, 80 samples
	for _ = 1, 50 do
		sb:tick()
	end
	expect(asked == 0, "a masked channel used up the microphone's sound")
	programPlayback(dma, 0x0100, 79, 0x01, 0x45)
	for _ = 1, 50 do
		sb:tick()
	end
	expect(sb:takeIrq() and not sb.active, "recording never finished")
	expect(asked == 80 and askedRate == 8000, ("asked for %d at %d"):format(asked, askedRate))
	expect(buffer.readu8(memory, 0x010100) == 0x20, "first sample")
	expect(buffer.readu8(memory, 0x01014F) == 0x20, "last sample")
	mixer(sb, 0x3D, 0x14) -- microphone off
	programPlayback(dma, 0x0100, 79, 0x01, 0x45)
	writeCommand(sb, 0xC8, { 0x10, 0x4F, 0x00 })
	for _ = 1, 50 do
		sb:tick()
	end
	expect(buffer.readu8(memory, 0x01014F) == 0, "microphone switched off")
end)

T("direct_adc_reads_the_microphone_over_time", function(expect)
	local position = 0 -- seconds
	const sb = Sb16.new({
		microphone = function(frames, rate)
			const samples = buffer.create(frames * 2)
			for frame = 0, frames - 1 do
				position += 1 / rate
				buffer.writei16(samples, frame * 2, 20000 * math.sin(position * 500 * 2 * math.pi))
			end
			return samples
		end,
	})
	resetDsp(sb)
	expect(sb:in8(0x22A) == 0xAA, "reset")
	local low, high, crossings, last = 255, 0, 0, 0x80
	for _ = 1, 4000 do -- every 256 counts: 0.86 s
		sb.tickCounts += 256
		if sb.tickCounts == 1024 then
			sb:tick()
			sb.tickCounts = 0
		end
		writeCommand(sb, 0x20)
		const value = sb:in8(0x22A)
		low, high = math.min(low, value), math.max(high, value)
		if value >= 0x80 and last < 0x80 then
			crossings += 1
		end
		last = value
	end
	expect(low < 52 and high > 204, ("range %d to %d"):format(low, high))
	expect(math.abs(crossings - 429) <= 1, "crossings=" .. crossings)
end)

T("the_sink_gets_the_volume_with_the_samples", function(expect)
	const dma, memory = newDma()
	local out = nil
	const sb = Sb16.new({
		dma = dma,
		sink = function(samples, format)
			out = Sb16.mixdown(samples, format)
		end,
	})
	resetDsp(sb)
	mixer(sb, 0x32, 21 * 8)
	mixer(sb, 0x33, 0)
	buffer.writeu8(memory, 0x010100, 0xC0)
	buffer.writeu8(memory, 0x010101, 0x00)
	programPlayback(dma, 0x0100, 1, 0x01, 0x49)
	writeCommand(sb, 0x14, { 0x01, 0x00 })
	expect(buffer.len(out) == 8, "8-bit mono becomes 16-bit stereo")
	expect(buffer.readi16(out, 0) == 1638 and buffer.readi16(out, 4) == -3277, "left -20 dB")
	expect(buffer.readi16(out, 2) == 0 and buffer.readi16(out, 6) == 0, "right muted")
	const loud = buffer.create(4)
	buffer.writei16(loud, 0, 20000)
	buffer.writei16(loud, 2, -20000)
	const clipped = Sb16.mixdown(loud, { bits = 16, channels = 2, left = 2, right = 2 })
	expect(buffer.readi16(clipped, 0) == 32767, "clips high")
	expect(buffer.readi16(clipped, 2) == -32768, "clips low")
end)

T("sb16_bass_and_treble_shape_each_side", function(expect)
	const sb = Sb16.new({})
	-- The level of a sine on both sides, against what went in, in dB.
	local function levels(hertz: number): (number, number)
		const format: any = { source = "fm", rate = 44100, channels = 2, bits = 16 }
		const block = buffer.create(4410 * 4)
		local left, right = 0, 0
		for part = 0, 3 do
			for frame = 0, 4409 do
				const value =
					math.round(3000 * math.sin((part * 4410 + frame) * 2 * math.pi * hertz / 44100))
				buffer.writei16(block, frame * 4, value)
				buffer.writei16(block, frame * 4 + 2, value)
			end
			sb:mix(format)
			const out = Sb16.mixdown(block, format)
			left, right = 0, 0
			for frame = 0, 4409 do
				left = math.max(left, math.abs(buffer.readi16(out, frame * 4)))
				right = math.max(right, math.abs(buffer.readi16(out, frame * 4 + 2)))
			end
		end
		return 20 * math.log10(left / 3000), 20 * math.log10(right / 3000)
	end
	local function near(value: number, want: number, name: string)
		expect(math.abs(value - want) < 1, ("%s: %.2f dB, want %d"):format(name, value, want))
	end
	local l, r = levels(30)
	expect(l == 0 and r == 0, "flat after power-on")
	mixer(sb, 0x46, 0xF0)
	mixer(sb, 0x47, 0x00)
	l, r = levels(30)
	near(l, 14, "bass left up")
	near(r, -14, "bass right down")
	l, r = levels(15000)
	near(l, 0, "bass leaves the treble alone")
	near(r, 0, "bass leaves the treble alone, right")
	mixer(sb, 0x46, 0x70)
	mixer(sb, 0x47, 0x80)
	mixer(sb, 0x44, 0xB0)
	mixer(sb, 0x45, 0x40)
	l, r = levels(15000)
	near(l, 6, "treble left up")
	near(r, -6, "treble right down")
	l, r = levels(30)
	near(l, 0, "treble leaves the bass alone")
	near(r, 0, "treble leaves the bass alone, right")
	mixer(sb, 0x00, 0)
	l, r = levels(15000)
	expect(l == 0 and r == 0, "a mixer reset is flat")
end)

-- A MIDI device: what it was sent, and what it is about to play.
local function newMidi()
	const midi = { sent = {}, played = {} }
	function midi.writeByte(self, value)
		table.insert(self.sent, value)
	end
	function midi.readByte(self)
		return table.remove(self.played, 1)
	end
	return midi
end

T("mpu401_resets_and_sends_in_uart_mode", function(expect)
	const midi = newMidi()
	const sb = Sb16.new({ midi = midi })
	expect(sb:in8(0x331) == 0xBF, "idle status: nothing to read, ready to write")
	sb:out8(0x330, 0x90)
	expect(#midi.sent == 0, "data before UART mode is dropped")
	sb:out8(0x331, 0xFF)
	expect(sb:takeIrq(), "the answer interrupts")
	sb:out8(0x224, 0x82)
	expect(sb:in8(0x225) == 0x24, "mixer 82h names the MPU-401")
	expect(sb:in8(0x331) == 0x3F, "an answer waits")
	expect(sb:in8(0x330) == 0xFE, "reset is acknowledged")
	expect(sb:in8(0x225) == 0x20 and sb:in8(0x331) == 0xBF, "reading takes it")
	sb:out8(0x331, 0x3F)
	expect(sb:in8(0x330) == 0xFE, "UART mode is acknowledged")
	for _, value in { 0x90, 60, 100 } do
		sb:out8(0x330, value)
	end
	expect(table.concat(midi.sent, " ") == "144 60 100", "note reaches the device")
	resetDsp(sb)
	sb:out8(0x330, 0xF8)
	expect(#midi.sent == 4, "a DSP reset leaves the MPU-401 alone")
	sb:out8(0x331, 0xFF)
	expect(sb:in8(0x331) == 0xBF, "a reset out of UART mode is not acknowledged")
	sb:out8(0x330, 0x90)
	expect(#midi.sent == 4, "but ends UART mode")
	expect(Sb16.new():in8(0x330) == 0xFF, "nothing to read")
end)

T("mpu401_receives_at_the_speed_of_the_cable", function(expect)
	const midi = newMidi()
	const sb = Sb16.new({ midi = midi })
	for value = 1, 100 do
		midi.played[value] = value
	end
	sb:tick()
	expect(#midi.played == 100, "nobody listens")
	sb:out8(0x331, 0x3F)
	sb:in8(0x330)
	sb:takeIrq()
	for _ = 1, 10 do
		sb:tick() -- 8.6 ms: 26 bytes
	end
	expect(#midi.played == 74, "3125 bytes per second")
	expect(sb:takeIrq(), "MIDI input interrupts")
	expect(sb:in8(0x330) == 1 and sb:in8(0x330) == 2, "bytes in order")
	const old = Sb16.new({ midi = midi })
	old:out8(0x331, 0x3F)
	old:reset()
	old:out8(0x330, 0x90)
	expect(#midi.sent == 0 and old:in8(0x331) == 0xBF, "a bus reset ends UART mode")
end)

T("dsp_midi_commands_reach_the_port", function(expect)
	const midi = newMidi()
	const sb = Sb16.new({ midi = midi })
	resetDsp(sb)
	sb:in8(0x22A)
	writeCommand(sb, 0x38, { 0xC0 })
	writeCommand(sb, 0x38, { 5 })
	expect(table.concat(midi.sent, " ") == "192 5", "38h sends one byte")
	writeCommand(sb, 0x31)
	midi.played = { 0x90 }
	sb:tick()
	expect(sb:takeIrq() and sb:in8(0x22E) == 0x80, "31h receives with an interrupt")
	expect(sb:in8(0x22A) == 0x90, "the byte")
	writeCommand(sb, 0x31)
	midi.played = { 0x91 }
	sb:tick()
	expect(#midi.played == 1, "31h again ends it")
	writeCommand(sb, 0x36)
	midi.played = {}
	for _ = 1, 400 do
		sb:tick()
	end
	midi.played = { 0x92 }
	sb:tick()
	-- 401 ticks of 1024 counts are 344.1 ms.
	expect(sb:in8(0x22A) == 344 - 256 and sb:in8(0x22A) == 1, "36h puts the time before it")
	expect(sb:in8(0x22A) == 0 and sb:in8(0x22A) == 0x92, "time stamp and byte")
	expect(not sb:takeIrq(), "36h is polled")
	writeCommand(sb, 0x38)
	expect(midi.sent[3] == 0x38, "UART mode sends commands as MIDI")
	resetDsp(sb)
	sb:in8(0x22A)
	writeCommand(sb, 0xE1)
	expect(sb:in8(0x22A) == 4, "until a DSP reset")
end)

return TESTS
