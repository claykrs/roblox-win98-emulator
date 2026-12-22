--!nonstrict
-- SpeakerTests.lua -- the PC speaker: PIT channel 2 and port 61h, as heard by
-- the audio sink, and channel 2's gate.

const band = bit32.band
const Cpu = require("../core/Cpu")
const Machine = require("../core/Machine")
const Memory = require("../core/Memory")
const Pic = require("../core/Pic")
const Pit = require("../core/Pit")
const Speaker = require("../core/Speaker")

const PIT_HZ = 14318180 / 12

const TESTS = {}
local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

-- A machine running JMP $ and the samples its sink got.
local function fresh()
	const heard = {}
	const formats = {}
	const m = Machine.new({
		Memory = Memory,
		Cpu = Cpu,
		Pic = Pic,
		Pit = Pit,
		Speaker = Speaker,
	}, {
		audioSink = function(samples, format)
			for i = 0, buffer.len(samples) // 2 - 1 do
				heard[#heard + 1] = buffer.readi16(samples, i * 2)
			end
			formats[#formats + 1] = table.clone(format)
		end,
	})
	m.mem:write8(0x1000, 0xEB)
	m.mem:write8(0x1001, 0xFE)
	m.cpu:loadSeg("cs", 0)
	m.cpu.ip = 0x1000
	m.cpu.halted = false
	return m, heard, formats
end

local function program(m, control, count)
	const out8 = m.cpu.io.out8
	out8(0x43, control)
	out8(0x42, band(count, 0xFF))
	out8(0x42, count // 256)
end

local function rises(samples)
	local count = 0
	for i = 2, #samples do
		if samples[i - 1] < 0 and samples[i] >= 0 then
			count += 1
		end
	end
	return count
end

T("speaker_beep_has_the_programmed_pitch_and_stops", function(expect)
	const m, heard, formats = fresh()
	program(m, 0xB6, 1193) -- mode 3, 1000 Hz
	m:run(50000)
	expect(#heard == 0, "heard with port 61h closed")
	m.cpu.io.out8(0x61, 0x03)
	m:run(math.floor(PIT_HZ / 10))
	m.cpu.io.out8(0x61, 0x00)
	m:run(math.floor(PIT_HZ / 5))
	const format = formats[1]
	expect(
		format.source == "speaker" and format.channels == 1 and format.bits == 16,
		"format of the block"
	)
	expect(math.abs(format.rate - 49716) < 1, "rate " .. format.rate)
	-- 100 ms of tone and at most 100 ms of the high-pass settling.
	expect(#heard > 4970 and #heard < 9950, "frames " .. #heard)
	expect(math.abs(rises(heard) - 100) <= 1, "periods " .. rises(heard))
	expect(math.max(table.unpack(heard, 3000, 4000)) > 3000, "too quiet")
	expect(math.abs(heard[#heard]) <= 1, "ends in a click")
	const before = #heard
	m:run(200000)
	expect(#heard == before and not m.speaker.ringing, "never fell silent")
end)

T("speaker_follows_bit_1_with_the_gate_closed", function(expect)
	const m, heard = fresh()
	program(m, 0xB6, 1193)
	for _ = 1, 50 do -- 500 Hz by hand
		m.cpu.io.out8(0x61, 0x02)
		m:run(1193)
		m.cpu.io.out8(0x61, 0x00)
		m:run(1193)
	end
	m:run(200000)
	expect(math.abs(rises(heard) - 50) <= 1, "periods " .. rises(heard))
end)

T("speaker_pulse_width_sets_the_level", function(expect)
	-- Mode 0 pulses: low for `width` of every 72 counts, then high.
	local function mean(width)
		const speaker = Speaker.new(function() end)
		const pit = Pit.new()
		pit:out8(0x43, 0x90) -- LSB only, mode 0
		local driven = 0
		for _ = 1, 100 do
			pit:out8(0x42, width)
			speaker:advance(72, pit, true)
			pit:advance(72)
			driven += 72 - width
		end
		-- The high-pass settles toward the mean drive level.
		return speaker.offset, driven / 7200
	end
	const low, lowShare = mean(54)
	const high, highShare = mean(18)
	expect(math.abs(high / low - highShare / lowShare) < 0.05, "ratio " .. high / low)
end)

T("speaker_split_advances_sound_the_same", function(expect)
	local function render(step)
		const heard = {}
		const speaker = Speaker.new(function(samples)
			heard[#heard + 1] = buffer.tostring(samples)
		end)
		const pit = Pit.new()
		pit:out8(0x43, 0xB6)
		pit:out8(0x42, 0x01)
		pit:out8(0x42, 0x03)
		for i = 1, 65520 // step do
			if (i - 1) * step == 5040 then -- in a high half, without a control word
				pit:out8(0x42, 0x00)
				pit:out8(0x42, 0x02)
			end
			speaker:advance(step, pit, true)
			pit:advance(step)
		end
		return table.concat(heard)
	end
	const whole = render(5040)
	expect(#whole > 4000, "no sound")
	expect(render(16) == whole and render(7) == whole, "depends on the batch size")
end)

T("speaker_one_shot_sounds_the_same_in_any_batch", function(expect)
	for _, batch in { 1, 5, 23 } do
		const speaker = Speaker.new(function() end)
		const pit = Pit.new()
		pit:out8(0x43, 0x90) -- LSB only, mode 0
		pit:out8(0x42, 12) -- low for 12 counts, then high
		local left = 23
		while left > 0 do
			const counts = math.min(batch, left)
			speaker:advance(counts, pit, true)
			pit:advance(counts)
			left -= counts
		end
		expect(speaker.driven == 11, ("batch %d drove %d"):format(batch, speaker.driven))
	end
end)

T("speaker_pitch_change_keeps_whole_half_waves", function(expect)
	-- A sweep rewrites the count mid-wave: no half wave is shorter than the
	-- shortest programmed one.
	local shortest, run, last = math.huge, 0, true
	const pit = Pit.new()
	pit:out8(0x43, 0xB6)
	for step = 0, 40000 do
		if step % 700 == 0 then
			const count = 1000 + step // 100
			pit:out8(0x42, band(count, 0xFF))
			pit:out8(0x42, count // 256)
		end
		const output = pit:output(2)
		if output ~= last then
			shortest, run, last = math.min(shortest, run), 0, output
		end
		run += 1
		pit:advance(1)
	end
	expect(shortest >= 500 and shortest < 700, "shortest half " .. shortest)
end)

T("speaker_reset_silences_it", function(expect)
	const m, heard = fresh()
	program(m, 0xB6, 1193)
	m.cpu.io.out8(0x61, 0x03)
	m:run(100000)
	m:reset()
	const before = #heard
	expect(before > 0 and not m.speaker.ringing, "still ringing")
end)

T("pit_mode_3_output_is_high_for_the_first_half", function(expect)
	const m = fresh()
	local function bit5()
		return band(m.cpu.io.in8(0x61), 0x20) ~= 0
	end
	program(m, 0xB6, 1001)
	expect(bit5(), "starts low")
	m.pit:advance(500)
	expect(bit5(), "odd counts are high one count longer")
	m.pit:advance(1)
	expect(not bit5(), "no low half")
	m.pit:advance(499)
	expect(not bit5(), "low half too short")
	m.pit:advance(1)
	expect(bit5(), "second period")
end)

T("pit_gate_does_not_start_a_channel_without_a_count", function(expect)
	for _, control in { 0xB2, 0xBA } do -- modes 1 and 5
		const m = fresh()
		const pit = m.pit
		program(m, 0xB6, 100)
		pit:setGate2(false)
		pit:out8(0x43, control)
		pit:setGate2(true)
		pit:advance(50)
		expect(pit.channels[3].waiting and pit:output(2), "started with the old count")
		pit:setGate2(false)
		pit:out8(0x42, 40)
		pit:out8(0x42, 0)
		pit:setGate2(true)
		expect(not pit.channels[3].waiting and pit.channels[3].counter == 40, "not started")
	end
end)

T("pit_channel_2_gate", function(expect)
	const m = fresh()
	const channel = m.pit.channels[3]
	const io = m.cpu.io
	local function bit5()
		return band(io.in8(0x61), 0x20) ~= 0
	end
	-- Mode 0: a low gate pauses the count.
	io.out8(0x61, 0x00)
	program(m, 0xB0, 100)
	m.pit:advance(500)
	expect(channel.counter == 100 and not bit5(), "counted with the gate low")
	io.out8(0x61, 0x01)
	m.pit:advance(99)
	expect(not bit5(), "early")
	m.pit:advance(1)
	expect(bit5(), "no terminal count")
	-- Mode 3: low holds the output high, the rising edge starts a new period.
	program(m, 0xB6, 100)
	m.pit:advance(70)
	expect(not bit5(), "low half")
	io.out8(0x61, 0x00)
	expect(bit5(), "gate low must force the output high")
	io.out8(0x61, 0x01)
	expect(channel.counter == 100, "no reload on the rising edge")
	-- Mode 1: the rising edge starts one pulse, and the gate may drop.
	program(m, 0xB2, 100)
	m.pit:advance(500)
	expect(bit5(), "started without a trigger")
	io.out8(0x61, 0x00)
	io.out8(0x61, 0x01)
	expect(not bit5(), "no pulse")
	io.out8(0x61, 0x00)
	m.pit:advance(99)
	expect(not bit5(), "pulse too short")
	m.pit:advance(1)
	expect(bit5(), "pulse too long")
end)

return TESTS
