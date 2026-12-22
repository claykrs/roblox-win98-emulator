--!nonstrict
-- Opl3Tests.lua -- YMF262 timers, envelopes, levels, routing and voices.

const band = bit32.band
const Opl3 = require("../core/Opl3")

const RATE = Opl3.SAMPLE_RATE
const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function write(opl, register, value)
	const port = register >= 0x100 and 2 or 0
	opl:out8(port, band(register, 0xFF))
	opl:out8(port + 1, value)
end

local function newMode()
	const opl = Opl3.new()
	write(opl, 0x105, 1)
	return opl
end

-- Channel `index` (0-8) of a bank: modulator silent, carrier a held full-level
-- sine unless overridden.
local function patch(opl, bank, index, options)
	const operator = bank + index // 3 * 8 + index % 3
	write(opl, 0x20 + operator, options.modFlags or 0x21)
	write(opl, 0x23 + operator, options.flags or 0x21)
	write(opl, 0x40 + operator, options.modLevel or 0x3F)
	write(opl, 0x43 + operator, options.level or 0)
	write(opl, 0x60 + operator, options.modAttack or 0xF0)
	write(opl, 0x63 + operator, options.attack or 0xF0)
	write(opl, 0x80 + operator, options.modRelease or 0x0F)
	write(opl, 0x83 + operator, options.release or 0x0F)
	write(opl, 0xE0 + operator, options.modWave or 0)
	write(opl, 0xE3 + operator, options.wave or 0)
	write(opl, 0xC0 + bank + index, options.connection or 0x30)
end

const A4 = 580 -- F-number of 440 Hz in block 4
local function key(opl, channel, on, fnum, block)
	const pitch = fnum or A4
	write(opl, 0xA0 + channel, band(pitch, 0xFF))
	write(opl, 0xB0 + channel, (on and 0x20 or 0) + (block or 4) * 4 + pitch // 256)
end

-- Peak, minimum, zero crossings and mean square of one side (0 left, 1 right).
local function measure(samples, side)
	local peak, low, crossings, power, last = 0, 0, 0, 0, 0
	const frames = buffer.len(samples) // 4
	for frame = 0, frames - 1 do
		const value = buffer.readi16(samples, frame * 4 + (side or 0) * 2)
		peak = math.max(peak, value)
		low = math.min(low, value)
		power += value * value
		if last < 0 and value >= 0 then
			crossings += 1
		end
		last = value
	end
	return { peak = peak, low = low, crossings = crossings, power = power / frames }
end

local function near(value, wanted, tolerance)
	return math.abs(value - wanted) <= tolerance
end

T("adlib_detection", function(expect)
	const opl = Opl3.new()
	write(opl, 4, 0x60)
	write(opl, 4, 0x80)
	expect(band(opl:in8(0), 0xE0) == 0, "status not clear")
	write(opl, 2, 0xFF)
	write(opl, 4, 0x21)
	opl:advance(40e-6)
	expect(opl:in8(0) == 0, "timer 1 early")
	opl:advance(41e-6)
	expect(opl:in8(0) == 0xC0, "timer 1 status")
	expect(opl:in8(2) == 0xC0 and opl:in8(1) == 0xFF and opl:in8(3) == 0xFF, "port decode")
	write(opl, 4, 0x60)
	write(opl, 4, 0x80)
	expect(opl:in8(0) == 0, "IRQ reset")
end)

T("timers_reload_and_mask", function(expect)
	const opl = Opl3.new()
	write(opl, 3, 0xFE) -- 640 us
	write(opl, 4, 0x02)
	opl:advance(600e-6)
	expect(opl:in8(0) == 0, "timer 2 early")
	opl:advance(50e-6)
	expect(opl:in8(0) == 0xA0, "timer 2 status")
	write(opl, 4, 0x80)
	opl:advance(600e-6)
	expect(opl:in8(0) == 0, "IRQ reset disturbed the running timer")
	opl:advance(40e-6)
	expect(opl:in8(0) == 0xA0, "timer 2 did not reload")
	write(opl, 4, 0x80)
	write(opl, 4, 0x22) -- masked
	opl:advance(1)
	expect(opl:in8(0) == 0, "masked timer set its flag")
	write(opl, 4, 0)
	opl:advance(1)
	expect(opl:in8(0) == 0, "stopped timer ran")
end)

T("silent_until_a_key_and_after_reset", function(expect)
	const opl = newMode()
	expect(not opl:isActive(), "active when new")
	const quiet = opl:render(500)
	expect(buffer.len(quiet) == 2000, "render size")
	expect(measure(quiet).power == 0, "noise when new")
	patch(opl, 0, 0, {})
	expect(not opl:isActive(), "active without a key")
	key(opl, 0, true)
	expect(opl:isActive(), "inactive with a key")
	expect(measure(opl:render(500)).power > 0, "no sound")
	opl:reset()
	expect(not opl:isActive() and opl:in8(0) == 0, "active after reset")
	expect(measure(opl:render(500)).power == 0, "sound after reset")
	write(opl, 0x1A0, 0x55)
	expect(buffer.readu8(opl.regs, 0x1A0) == 0, "reset left NEW set")
end)

T("sine_pitch_and_level", function(expect)
	const opl = newMode()
	patch(opl, 0, 0, {})
	key(opl, 0, true)
	const tone = measure(opl:render(RATE))
	-- 580 * 2^(4 - 20) * 49716 = 440.0 Hz
	expect(near(tone.crossings, 440, 1), "crossings " .. tone.crossings)
	expect(tone.peak == 4084 and tone.low == -4084, "peak " .. tone.peak)
	expect(near(tone.power, 4084 ^ 2 / 2, 4084 ^ 2 / 200), "not a sine")
	key(opl, 0, true, A4, 5)
	expect(near(measure(opl:render(RATE)).crossings, 880, 1), "one block up")
	write(opl, 0x23, 0x20) -- multiplier 0 is one half
	expect(near(measure(opl:render(RATE)).crossings, 440, 1), "half multiplier")
	write(opl, 0x23, 0x23)
	expect(near(measure(opl:render(RATE)).crossings, 2640, 2), "triple multiplier")
end)

T("render_is_independent_of_call_size", function(expect)
	local function build()
		const opl = newMode()
		write(opl, 0xBD, 0xC0)
		patch(opl, 0, 0, {
			modFlags = 0xE2,
			flags = 0xC1,
			modLevel = 0x10,
			attack = 0x95,
			release = 0x46,
			connection = 0x3A,
		})
		key(opl, 0, true)
		return opl
	end
	const whole = build():render(6000)
	const opl = build()
	local at, same = 0, true
	for _, frames in { 1, 63, 64, 65, 7, 1800, 4000 } do
		const part = opl:render(frames)
		for offset = 0, buffer.len(part) - 4, 4 do
			same = same and buffer.readi32(part, offset) == buffer.readi32(whole, at + offset)
		end
		at += buffer.len(part)
	end
	expect(at == 24000 and same, "split rendering differs")
end)

-- Samples until the envelope of the first carrier satisfies a condition.
local function framesUntil(opl, limit, condition)
	for frame = 1, limit do
		opl:render(1)
		if condition(opl.envelope[2]) then
			return frame
		end
	end
	return limit
end

T("attack_and_decay_times", function(expect)
	const opl = newMode()
	patch(opl, 0, 0, { attack = 0x80, release = 0x08 })
	key(opl, 0, true, A4, 0)
	-- Data sheet: rate 4 attacks in 2826 ms, halving every four rates.
	const attack = framesUntil(opl, RATE, function(level)
		return level == 0
	end) / RATE * 1000
	expect(near(attack, 2826 / 128, 4), "attack ms " .. attack)
	expect(measure(opl:render(2000)).peak == 4084, "did not sustain")
	-- Release rate 32: 96 dB in 39280 / 128 ms.
	key(opl, 0, false, A4, 0)
	const release = framesUntil(opl, RATE, function(level)
		return level == 511
	end) / RATE * 1000
	expect(near(release, 39280 / 128, 16), "release ms " .. release)
	expect(not opl:isActive(), "active after the release")
	expect(measure(opl:render(500)).power == 0, "sound after the release")
end)

T("sustain_level_ksr_and_percussive_envelope", function(expect)
	const opl = newMode()
	patch(opl, 0, 0, { attack = 0xFA, release = 0x48 })
	key(opl, 0, true, A4, 0)
	opl:render(RATE)
	expect(opl.envelope[2] == 64, "sustain level " .. opl.envelope[2])
	expect(near(measure(opl:render(2000)).peak, 4084 / 4, 20), "12 dB down")
	write(opl, 0x20, 0x01)
	write(opl, 0x23, 0x01) -- EGT off: keeps falling although the key is held
	opl:render(RATE)
	expect(not opl:isActive(), "percussive note never ended")

	local function decayFrames(flags)
		const other = newMode()
		patch(other, 0, 0, { flags = flags, attack = 0xF6, release = 0xF6 })
		key(other, 0, true, A4, 7)
		return framesUntil(other, RATE, function(level)
			return level >= 384
		end)
	end
	-- Block 7: key code 15 with KSR, 3 without.
	const ratio = decayFrames(0x21) / decayFrames(0x31)
	expect(near(ratio, 8, 0.4), "KSR speed-up " .. ratio)
end)

T("sustain_level_15_and_attack_rate_0_are_inactive", function(expect)
	const opl = newMode()
	patch(opl, 0, 0, { attack = 0xFF, modAttack = 0xFF, release = 0xFF, modRelease = 0xFF })
	key(opl, 0, true)
	opl:render(5000)
	expect(not opl:isActive(), "held note at -93 dB")
	patch(opl, 0, 1, { attack = 0x00, modAttack = 0x00 })
	key(opl, 1, true)
	expect(not opl:isActive(), "attack rate 0")
end)

T("total_level_and_key_scaling", function(expect)
	const opl = newMode()
	patch(opl, 0, 0, {})
	key(opl, 0, true)
	local before = measure(opl:render(4000)).peak
	for level = 1, 24 do
		write(opl, 0x43, level)
		const after = measure(opl:render(4000)).peak
		const decibels = 20 * math.log10(before / after)
		expect(near(decibels, 0.75, 0.12), ("TL %d: %.3f dB"):format(level, decibels))
		before = after
	end
	local function peak(scale, block)
		write(opl, 0x43, scale)
		key(opl, 0, true, 1023, block)
		return measure(opl:render(4000)).peak
	end
	-- KSL codes 1, 2, 3 are 3, 1.5 and 6 dB per octave.
	for scale, octave in { 3, 1.5, 6 } do
		const drop = 20 * math.log10(peak(scale * 64, 4) / peak(scale * 64, 5))
		expect(near(drop, octave, 0.2), ("KSL %d: %.2f dB"):format(scale, drop))
	end
end)

T("tremolo_and_vibrato", function(expect)
	const opl = newMode()
	patch(opl, 0, 0, { flags = 0xA1 })
	key(opl, 0, true)
	local function depth()
		local low, high = 1e9, 0
		for _ = 1, 210 do -- two tremolo periods
			const peak = measure(opl:render(128)).peak
			low, high = math.min(low, peak), math.max(high, peak)
		end
		return 20 * math.log10(high / low)
	end
	const shallow = depth()
	expect(near(shallow, 1, 0.3), "shallow tremolo dB " .. shallow)
	write(opl, 0xBD, 0x80)
	const deep = depth()
	expect(near(deep, 4.8, 0.4), "deep tremolo dB " .. deep)

	opl:reset()
	write(opl, 0x105, 1)
	write(opl, 0xBD, 0x40)
	patch(opl, 0, 0, { flags = 0x61 })
	key(opl, 0, true, 1023, 7)
	opl:render(2048)
	const sharp = measure(opl:render(1024)).crossings
	opl:render(3072)
	const flat = measure(opl:render(1024)).crossings
	-- 1024 samples at 1023 +- 7 in block 7 are 128.75 and 127 cycles.
	expect(sharp > flat, ("vibrato %d %d"):format(sharp, flat))
end)

T("stereo_bits", function(expect)
	const opl = newMode()
	patch(opl, 0, 0, {})
	key(opl, 0, true)
	for pan = 0, 3 do
		write(opl, 0xC0, pan * 16)
		const samples = opl:render(500)
		expect((measure(samples, 0).power > 0) == (band(pan, 1) ~= 0), "left " .. pan)
		expect((measure(samples, 1).power > 0) == (band(pan, 2) ~= 0), "right " .. pan)
	end
	write(opl, 0xC0, 0)
	write(opl, 0x105, 0)
	const samples = opl:render(500)
	expect(measure(samples, 0).power > 0 and measure(samples, 1).power > 0, "OPL2 mode is mono")
end)

T("feedback_and_modulation_change_the_timbre", function(expect)
	const opl = newMode()
	patch(opl, 0, 0, { modLevel = 0 })
	key(opl, 0, true)
	const modulated = measure(opl:render(RATE))
	expect(modulated.crossings > 1000, "FM crossings " .. modulated.crossings)
	-- Additive: both operators are heard, in phase.
	write(opl, 0xC0, 0x31)
	key(opl, 0, false)
	opl:render(2000)
	key(opl, 0, true)
	const sum = measure(opl:render(RATE))
	expect(sum.peak == 2 * 4084 and near(sum.crossings, 440, 1), "additive " .. sum.peak)
	write(opl, 0x43, 0x3F)
	const pure = measure(opl:render(RATE)).crossings
	write(opl, 0xC0, 0x3F)
	const rough = measure(opl:render(RATE)).crossings
	expect(near(pure, 440, 1) and rough > 1000, "feedback crossings " .. rough)
end)

T("four_op_algorithms", function(expect)
	-- Four sines at 1, 2, 3 and 4 times the pitch. Whether an operator is heard
	-- directly shows when it alone has level.
	const audible = {
		[0] = { false, false, false, true },
		[1] = { true, false, false, true },
		[2] = { false, true, false, true },
		[3] = { true, false, true, true },
	}
	for algorithm = 0, 3 do
		for only = 1, 4 do
			const opl = newMode()
			write(opl, 0x104, 1)
			local function level(operator)
				return only == operator and 0 or 0x3F
			end
			patch(opl, 0, 0, {
				modFlags = 0x21,
				flags = 0x22,
				modLevel = level(1),
				level = level(2),
				connection = 0x30 + algorithm % 2,
			})
			patch(opl, 0, 3, {
				modFlags = 0x23,
				flags = 0x24,
				modLevel = level(3),
				level = level(4),
				connection = 0x30 + algorithm // 2,
			})
			key(opl, 0, true)
			const tone = measure(opl:render(RATE))
			const label = ("algorithm %d operator %d"):format(algorithm, only)
			if audible[algorithm][only] then
				expect(tone.peak > 4000, label .. " is silent")
				expect(near(tone.crossings, 440 * only, only), label .. " pitch")
			else
				expect(tone.peak < 100, label .. " is heard")
			end
		end
	end
	-- The second half has no key of its own, and keys off with the first.
	const opl = newMode()
	write(opl, 0x104, 1)
	patch(opl, 0, 3, {})
	key(opl, 3, true)
	expect(not opl:isActive(), "second half keyed itself")
	key(opl, 0, true)
	expect(opl:isActive(), "first half keys all four")
	patch(opl, 0, 0, {})
	key(opl, 0, false)
	opl:render(2000)
	expect(not opl:isActive(), "first half releases all four")
	-- Bank 1 pairs use bits 3-5.
	write(opl, 0x104, 0x08)
	patch(opl, 0x100, 3, {})
	key(opl, 0x100, true)
	expect(near(measure(opl:render(RATE)).crossings, 440, 1), "bank 1 pair")
end)

T("rhythm_voices", function(expect)
	local function drum(bits)
		const opl = newMode()
		for index = 6, 8 do
			patch(opl, 0, index, { modLevel = 0, modRelease = 0x0F })
			key(opl, index, false, A4, 2)
		end
		write(opl, 0xBD, 0x20)
		expect(not opl:isActive(), "rhythm mode alone made sound")
		write(opl, 0xBD, 0x20 + bits)
		return measure(opl:render(RATE // 2)), opl
	end
	for name, bits in { bass = 0x10, snare = 0x08, tom = 0x04, cymbal = 0x02, hihat = 0x01 } do
		const sound, opl = drum(bits)
		expect(sound.peak > 1000 and sound.peak <= 2 * 4084, name .. " peak " .. sound.peak)
		write(opl, 0xBD, 0)
		opl:render(2000)
		expect(not opl:isActive(), name .. " kept sounding")
	end
	-- The tom is a plain sine, the hi-hat broadband.
	expect(near(drum(0x04).crossings, 55, 1), "tom pitch")
	expect(drum(0x01).crossings > 3000, "hi-hat is not noisy")
	-- The snare's noise switches each half cycle between zero and full level.
	const _, snare = drum(0x08)
	const samples = snare:render(2000)
	local jumps = 0
	for frame = 1, 1999 do
		const step = buffer.readi16(samples, frame * 4) - buffer.readi16(samples, frame * 4 - 4)
		if math.abs(step) > 4000 then
			jumps += 1
		end
	end
	expect(near(jumps, 1000, 150), "snare noise " .. jumps)
end)

T("waveforms", function(expect)
	const full = 4084 ^ 2
	-- Lowest sample and mean square of each waveform.
	const expected = {
		[0] = { -4084, full / 2 },
		[1] = { 0, full / 4 },
		[2] = { 0, full / 2 },
		[3] = { 0, full / 4 },
		[4] = { -4084, full / 4 },
		[5] = { 0, full / 4 },
		[6] = { -4084, full },
	}
	const opl = newMode()
	patch(opl, 0, 0, {})
	key(opl, 0, true)
	for wave = 0, 6 do
		write(opl, 0xE3, wave)
		const shape = measure(opl:render(RATE))
		const want = expected[wave]
		expect(shape.peak == 4084 and shape.low == want[1], "range of waveform " .. wave)
		expect(near(shape.power, want[2], full / 100), "power of waveform " .. wave)
	end
	write(opl, 0xE3, 7)
	const saw = measure(opl:render(RATE))
	expect(saw.peak == 4084 and saw.low == -4084 and saw.power < full / 8, "waveform 7")
end)

T("opl2_mode_gates_waveforms_and_bank_1", function(expect)
	const opl = Opl3.new()
	patch(opl, 0, 0, { wave = 1 })
	key(opl, 0, true)
	expect(measure(opl:render(500)).low == -4084, "waveform used without the enable bit")
	write(opl, 0x01, 0x20)
	expect(measure(opl:render(500)).low == 0, "waveform enable")
	write(opl, 0xE3, 6)
	expect(measure(opl:render(500)).low == 0, "waveform 6 is 2 on an OPL2")
	write(opl, 0x105, 1)
	expect(measure(opl:render(500)).low == -4084, "waveform 6 on an OPL3")
	opl:reset()
	patch(opl, 0x100, 0, {})
	key(opl, 0x100, true)
	expect(not opl:isActive(), "bank 1 open with NEW clear")
	write(opl, 0x104, 1)
	expect(buffer.readu8(opl.regs, 0x104) == 0, "104h open with NEW clear")
	write(opl, 0x105, 1)
	patch(opl, 0x100, 0, {})
	key(opl, 0x100, true)
	expect(near(measure(opl:render(RATE)).crossings, 440, 1), "bank 1 channel")
	-- The bank comes from the address write, not from the data port.
	opl:out8(2, 0xB0)
	opl:out8(1, 0)
	opl:render(2000)
	expect(not opl:isActive(), "bank latch")
end)

T("mix_clamps", function(expect)
	const opl = newMode()
	for _, bank in { 0, 0x100 } do
		for index = 0, 8 do
			patch(opl, bank, index, { wave = 6 })
			key(opl, bank + index, true)
		end
	end
	const loud = measure(opl:render(500))
	expect(loud.peak == 32767 and loud.low == -32768, "clamp " .. loud.peak)
end)

return TESTS
