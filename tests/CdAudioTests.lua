--!nonstrict
-- CdAudioTests.lua -- CD audio: CUE sheets, table of contents, play commands,
-- position reports, volume, raw reads and disc changes.

const band, bor, lshift, rshift = bit32.band, bit32.bor, bit32.lshift, bit32.rshift
const CueSheet = require("../core/CueSheet")
const Ide = require("../core/Ide")
const Memory = require("../core/Memory")

const RAW = 2352
const COUNTS_PER_SECOND = 1193182

const TESTS = {}

local function T(name, run)
	TESTS[#TESTS + 1] = { name = name, run = run }
end

local function be32(buf, offset)
	return bit32.byteswap(buffer.readu32(buf, offset))
end

-- Raw audio whose left samples hold the sector number and right ones its
-- negative, starting at `first`.
local function pcm(sectors, first)
	const data = buffer.create(sectors * RAW)
	for offset = 0, buffer.len(data) - 4, 4 do
		const value = (first or 0) + offset // RAW
		buffer.writei16(data, offset, value)
		buffer.writei16(data, offset + 2, -value)
	end
	return data
end

-- 20 data sectors, then audio tracks of 150 and 75 sectors.
local function mixedDisc()
	const image = buffer.create(20 * 2048)
	for sector = 0, 19 do
		buffer.fill(image, sector * 2048, sector + 1, 2048)
	end
	return {
		image = image,
		audio = pcm(225, 1),
		audioStart = 20,
		sectors = 245,
		tracks = {
			{ lba = 0, audio = false },
			{ lba = 20, audio = true },
			{ lba = 170, audio = true },
		},
	}
end

local function send(ide, packet)
	ide:out8(0x1F6, 0xF0)
	ide:out8(0x1F7, 0xA0)
	for index = 0, 10, 2 do
		ide:out16(0x1F0, bor(packet[index + 1] or 0, lshift(packet[index + 2] or 0, 8)))
	end
	return ide:in8(0x1F7)
end

local function drain(ide)
	const bytes = {}
	while band(ide:in8(0x1F7), 0x08) ~= 0 do
		bytes[#bytes + 1] = string.char(ide:in8(0x1F0))
	end
	return buffer.fromstring(table.concat(bytes))
end

local function sense(ide)
	send(ide, { 0x03, 0, 0, 0, 18 })
	const data = drain(ide)
	return buffer.readu8(data, 2), buffer.readu8(data, 12)
end

local function subChannel(ide, msf)
	send(ide, { 0x42, if msf then 2 else 0, 0x40, 1, 0, 0, 0, 0, 16 })
	return drain(ide)
end

local function playLba(lba, count)
	return { 0x45, 0, 0, 0, rshift(lba, 8), band(lba, 0xFF), 0, rshift(count, 8), band(count, 0xFF) }
end

local function recorder()
	const heard = { bytes = 0, parts = {} }
	return heard,
		function(samples, format)
			heard.bytes += buffer.len(samples)
			heard.format = format
			table.insert(heard.parts, samples)
		end
end

T("toc_lists_data_and_audio_tracks", function(expect)
	const ide = Ide.new({ cdrom = mixedDisc() })
	send(ide, { 0x43, 0, 0, 0, 0, 0, 0, 0, 255 })
	const toc = drain(ide)
	expect(buffer.len(toc) == 4 + 8 * 4, "length " .. buffer.len(toc))
	expect(buffer.readu8(toc, 2) == 1 and buffer.readu8(toc, 3) == 3, "first and last track")
	expect(buffer.readu8(toc, 5) == 0x14 and buffer.readu8(toc, 13) == 0x10, "control nibbles")
	expect(be32(toc, 16) == 20 and be32(toc, 24) == 170, "track addresses")
	expect(buffer.readu8(toc, 30) == 0xAA and be32(toc, 32) == 245, "lead-out")
	send(ide, { 0x43, 2, 0, 0, 0, 0, 3, 0, 255 })
	const tail = drain(ide)
	expect(buffer.len(tail) == 20 and buffer.readu8(tail, 6) == 3, "from track 3")
	expect(buffer.readu8(tail, 10) == 4 and buffer.readu8(tail, 11) == 20, "MSF 00:04:20")
	send(ide, { 0x43, 0, 2, 0, 0, 0, 0, 0, 255 })
	const full = drain(ide)
	expect(buffer.len(full) == 4 + 11 * 6, "full TOC length")
	expect(buffer.readu8(full, 4 + 8) == 1 and buffer.readu8(full, 15 + 8) == 3, "A0 and A1")
	expect(band(send(ide, { 0x43, 0, 0, 0, 0, 0, 4, 0, 255 }), 1) == 1, "track 4 must fail")
end)

T("plays_in_guest_time_and_reports_the_position", function(expect)
	const heard, sink = recorder()
	const ide = Ide.new({ cdrom = mixedDisc(), audioSink = sink })
	expect(buffer.readu8(subChannel(ide), 1) == 0x15, "no status at first")
	expect(send(ide, playLba(170, 75)) == 0x50, "PLAY AUDIO")
	expect(ide:takeIrq(), "completion interrupt")
	for _ = 1, 50 do
		ide:advanceAudio(COUNTS_PER_SECOND / 100)
	end
	const position = subChannel(ide)
	expect(buffer.readu8(position, 1) == 0x11, "playing")
	expect(buffer.readu8(position, 5) == 0x10 and buffer.readu8(position, 6) == 3, "track 3")
	expect(math.abs(be32(position, 8) - 207) <= 1, "absolute " .. be32(position, 8))
	expect(be32(position, 12) == be32(position, 8) - 170, "relative")
	const msf = subChannel(ide, true)
	const frame = buffer.readu8(msf, 10) * 75 + buffer.readu8(msf, 11)
	expect(frame == be32(position, 8) + 150, "absolute MSF")
	expect(buffer.readu8(msf, 14) == 0 and buffer.readu8(msf, 15) == frame - 320, "relative MSF")
	ide:advanceAudio(COUNTS_PER_SECOND)
	expect(heard.bytes == 75 * RAW, "sound of 75 sectors, got " .. heard.bytes)
	expect(heard.format.source == "cd" and heard.format.rate == 44100, "format")
	expect(buffer.readi16(heard.parts[1], 0) == 151, "first sample is track 3's")
	expect(buffer.readi16(heard.parts[1], 2) == -151, "right channel")
	expect(buffer.readu8(subChannel(ide), 1) == 0x13, "completed once")
	expect(buffer.readu8(subChannel(ide), 1) == 0x15, "then no status")
end)

T("msf_track_pause_resume_and_stop", function(expect)
	const ide = Ide.new({ cdrom = mixedDisc() })
	-- 00:02:20 to 00:04:20 is track 2.
	expect(send(ide, { 0x47, 0, 0, 0, 2, 20, 0, 4, 20 }) == 0x50, "PLAY AUDIO MSF")
	expect(ide.playLba == 20 and ide.playEnd == 170, "span")
	ide:advanceAudio(COUNTS_PER_SECOND)
	expect(send(ide, { 0x4B }) == 0x50, "PAUSE")
	const at = ide.playLba
	ide:advanceAudio(COUNTS_PER_SECOND)
	expect(ide.playLba == at and at > 90, "paused at " .. at)
	expect(buffer.readu8(subChannel(ide), 1) == 0x12, "paused status")
	expect(send(ide, { 0x4B, 0, 0, 0, 0, 0, 0, 0, 1 }) == 0x50, "RESUME")
	ide:advanceAudio(COUNTS_PER_SECOND / 10)
	expect(ide.playLba > at, "resumed")
	expect(send(ide, { 0x4E }) == 0x50 and not ide.playing, "STOP PLAY")
	expect(band(send(ide, { 0x4B, 0, 0, 0, 0, 0, 0, 0, 1 }), 1) == 1, "nothing to resume")
	expect(send(ide, { 0x48, 0, 0, 0, 2, 1, 0, 3, 1 }) == 0x50, "PLAY AUDIO TRACK")
	expect(ide.playLba == 20 and ide.playEnd == 245, "tracks 2 and 3")
	expect(send(ide, { 0x1B }) == 0x50 and not ide.playing, "STOP UNIT")
end)

T("play_rejects_data_tracks_and_bad_spans", function(expect)
	const ide = Ide.new({ cdrom = mixedDisc() })
	expect(band(send(ide, playLba(0, 5)), 1) == 1, "data track")
	local key, asc = sense(ide)
	expect(key == 5 and asc == 0x64, "illegal mode for this track")
	expect(band(send(ide, playLba(245, 5)), 1) == 1, "past the lead-out")
	key, asc = sense(ide)
	expect(key == 5 and asc == 0x21, "address out of range")
	expect(band(send(ide, { 0x47, 0, 0, 0, 5, 0, 0, 4, 0 }), 1) == 1, "ends before it starts")
	expect(send(ide, playLba(20, 0)) == 0x50 and not ide.playing, "zero length plays nothing")
	expect(band(send(ide, { 0x28, 0, 0, 0, 0, 19, 0, 0, 2 }), 1) == 1, "READ into an audio track")
	key, asc = sense(ide)
	expect(key == 5 and asc == 0x64, "data read of audio")
	send(ide, playLba(20, 50))
	expect(send(ide, { 0x28, 0, 0, 0, 0, 1, 0, 0, 1 }) == 0x58, "READ of data")
	expect(buffer.readu8(drain(ide), 0) == 2, "sector 1")
	expect(not ide.playing, "a data read ends play")
end)

const VOLUME_LIST =
	{ 0, 0, 0, 0, 0, 0, 0, 0, 0x0E, 14, 4, 0, 0, 0, 0, 75, 1, 0x80, 2, 0, 0, 0, 0, 0 }

T("mode_select_sets_the_volume_of_each_channel", function(expect)
	const heard, sink = recorder()
	const ide = Ide.new({ cdrom = mixedDisc(), audioSink = sink })
	expect(band(send(ide, { 0x55, 0x10, 0, 0, 0, 0, 0, 0, 24 }), 0x08) ~= 0, "wants data")
	expect(ide:in8(0x1F2) == 0 and ide:in8(0x1F4) == 24, "data-out reason and byte count")
	expect(ide:takeIrq(), "data request interrupt")
	for index = 1, 24, 2 do
		ide:out16(0x1F0, bor(VOLUME_LIST[index], lshift(VOLUME_LIST[index + 1], 8)))
	end
	expect(ide:in8(0x1F7) == 0x50 and ide:takeIrq(), "MODE SELECT done")
	send(ide, { 0x5A, 0, 0x0E, 0, 0, 0, 0, 0, 64 })
	const page = drain(ide)
	expect(buffer.readu8(page, 8 + 9) == 0x80 and buffer.readu8(page, 8 + 11) == 0, "reads back")
	send(ide, { 0x5A, 0, 0x4E, 0, 0, 0, 0, 0, 64 })
	const mask = drain(ide)
	expect(buffer.readu8(mask, 8 + 9) == 0xFF and buffer.readu8(mask, 8 + 7) == 0, "changeable")
	send(ide, { 0x5A, 0, 0x8E, 0, 0, 0, 0, 0, 64 })
	expect(buffer.readu8(drain(ide), 8 + 9) == 0xFF, "default volume")
	expect(band(send(ide, { 0x5A, 0, 0xCE, 0, 0, 0, 0, 0, 64 }), 1) == 1, "no saved pages")
	send(ide, playLba(120, 1))
	ide:advanceAudio(COUNTS_PER_SECOND / 50)
	expect(buffer.readi16(heard.parts[1], 0) == 51, "left at half volume (101)")
	expect(buffer.readi16(heard.parts[1], 2) == 0, "right muted")
end)

T("mode_select_by_dma", function(expect)
	const mem = Memory.new(1024 * 1024)
	const ide = Ide.new({ cdrom = mixedDisc(), mem = mem })
	for index, value in VOLUME_LIST do
		mem:write8(0x2000 + index - 1, value)
	end
	mem:write32(0x1000, 0x2000)
	mem:write32(0x1004, bor(0x80000000, 24))
	ide:bmOut32(0xC004, 0x1000)
	ide:out8(0x1F6, 0xF0)
	ide:out8(0x1F1, 1)
	send(ide, { 0x55, 0x10, 0, 0, 0, 0, 0, 0, 24 })
	expect(ide.audioPage[8] == 0xFF, "waits for START")
	ide:bmOut8(0xC000, 0x01)
	expect(ide.audioPage[8] == 0x80 and ide.audioPage[10] == 0, "volume taken from memory")
	expect(ide:in8(0x1F7) == 0x50, "status")
end)

T("read_cd_returns_raw_sectors", function(expect)
	const ide = Ide.new({ cdrom = mixedDisc() })
	send(ide, { 0xBE, 0x04, 0, 0, 0, 170, 0, 0, 2, 0xF8 })
	const audio = drain(ide)
	expect(buffer.len(audio) == 2 * RAW, "two audio sectors")
	expect(buffer.readi16(audio, 0) == 151 and buffer.readi16(audio, RAW) == 152, "samples")
	send(ide, { 0xBE, 0, 0, 0, 0, 3, 0, 0, 1, 0xF8 })
	const raw = drain(ide)
	expect(buffer.len(raw) == RAW, "raw data sector")
	expect(be32(raw, 0) == 0x00FFFFFF and be32(raw, 8) == 0xFFFFFF00, "sync")
	expect(be32(raw, 12) == 0x00020301, "header 00:02:03 mode 1")
	expect(buffer.readu8(raw, 16) == 4, "user data")
	send(ide, { 0xBE, 0, 0, 0, 0, 3, 0, 0, 1, 0x10 })
	expect(buffer.len(drain(ide)) == 2048, "user data only")
	expect(band(send(ide, { 0xBE, 0x04, 0, 0, 0, 3, 0, 0, 1, 0xF8 }), 1) == 1, "CD-DA expected")
end)

T("a_disc_change_is_reported_once", function(expect)
	const ide = Ide.new({ cdrom = buffer.create(32 * 2048) })
	expect(send(ide, { 0x00 }) == 0x50, "ready")
	ide:insertCd({
		audio = pcm(300),
		audioStart = 0,
		sectors = 300,
		tracks = { { lba = 0, audio = true } },
	})
	expect(band(send(ide, { 0x00 }), 1) == 1, "UNIT ATTENTION")
	const key, asc = sense(ide)
	expect(key == 6 and asc == 0x28, "medium may have changed")
	expect(send(ide, { 0x00 }) == 0x50, "ready again")
	send(ide, { 0x25 })
	expect(be32(drain(ide), 0) == 299, "an audio disc has a capacity")
	expect(send(ide, playLba(0, 300)) == 0x50 and ide.playing, "and plays")
	ide:reset()
	expect(not ide.playing, "a reset stops it")
end)

T("eject_opens_the_tray_until_it_is_closed", function(expect)
	const ide = Ide.new({ cdrom = mixedDisc() })
	send(ide, { 0x1E, 0, 0, 0, 1 })
	expect(band(send(ide, { 0x1B, 0, 0, 0, 2 }), 1) == 1, "locked")
	expect(send(ide, { 0x00 }) == 0x50, "a refused eject keeps the disc")
	send(ide, { 0x1E, 0, 0, 0, 0 })
	send(ide, playLba(20, 100))
	expect(send(ide, { 0x1B, 0, 0, 0, 2 }) == 0x50 and ide.trayOpen, "ejected")
	expect(not ide.playing, "ejecting stops the sound")
	for _, op in { 0x00, 0x25, 0x28, 0x43 } do
		expect(band(send(ide, { op, 0, 0, 0, 0, 0, 0, 0, 1 }), 1) == 1, "no medium")
		const key, asc = sense(ide)
		expect(key == 2 and asc == 0x3A, "medium not present")
	end
	send(ide, { 0x12, 0, 0, 0, 36 })
	expect(buffer.len(drain(ide)) == 36, "INQUIRY needs no disc")
	send(ide, { 0x5A, 0, 0x2A, 0, 0, 0, 0, 0, 30 })
	expect(buffer.len(drain(ide)) == 30, "nor does MODE SENSE")
	expect(send(ide, { 0x1B, 0, 0, 0, 3 }) == 0x50 and not ide.trayOpen, "closed")
	expect(band(send(ide, { 0x00 }), 1) == 1, "UNIT ATTENTION")
	expect(sense(ide) == 6, "medium may have changed")
	send(ide, { 0x28, 0, 0, 0, 0, 2, 0, 0, 1 })
	expect(buffer.readu8(drain(ide), 0) == 3, "the disc reads again")
	send(ide, { 0x1B, 0, 0, 0, 2 })
	ide:insertCd(buffer.create(32 * 2048))
	expect(not ide.trayOpen, "a new disc goes in with the tray closed")
	send(ide, { 0x00 })
	expect(send(ide, { 0x00 }) == 0x50, "and is ready")
end)

T("cue_sheet_with_one_raw_file", function(expect)
	-- 4 MODE1/2352 sectors, a 2-sector pregap in the file, 5 audio sectors,
	-- then 3 more behind a 75-sector pregap that is not in the file.
	const file = buffer.create(14 * RAW)
	for sector = 0, 3 do
		buffer.fill(file, sector * RAW + 16, 0x40 + sector, 2048)
	end
	buffer.copy(file, 4 * RAW, pcm(10, 100))
	const disc = CueSheet.parse(
		table.concat({
			'FILE "my game.bin" BINARY',
			"  TRACK 01 MODE1/2352",
			"    INDEX 01 00:00:00",
			"  TRACK 02 AUDIO",
			"    INDEX 00 00:00:04",
			"    INDEX 01 00:00:06",
			"  TRACK 03 AUDIO",
			'    TITLE "x"',
			"    PREGAP 00:01:00",
			"    INDEX 01 00:00:11",
		}, "\r\n"),
		function(name)
			expect(name == "my game.bin", "file name " .. name)
			return file
		end
	)
	expect(#disc.tracks == 3 and disc.sectors == 14 + 75, "lead-out " .. disc.sectors)
	expect(not disc.tracks[1].audio and disc.tracks[2].audio, "kinds")
	expect(disc.tracks[2].lba == 6 and disc.tracks[3].lba == 86, "index 1 addresses")
	expect(buffer.len(disc.image) == 4 * 2048, "cooked data")
	expect(buffer.readu8(disc.image, 3 * 2048 + 2047) == 0x43, "last data byte")
	expect(disc.audioStart == 4, "audio from the pregap on")
	const function sample(lba)
		return buffer.readi16(disc.audio, (lba - 4) * RAW)
	end
	expect(sample(6) == 102 and sample(10) == 106, "track 2")
	expect(sample(11) == 0 and sample(85) == 0, "silent pregap")
	expect(sample(86) == 107 and sample(88) == 109, "track 3")
end)

T("cue_sheet_with_wave_files", function(expect)
	local function wave(sound)
		return buffer.fromstring(
			"RIFF"
				.. string.pack("<I4", 36 + #sound)
				.. "WAVEfmt "
				.. string.pack("<I4I2I2I4I4I2I2", 16, 1, 2, 44100, 176400, 4, 16)
				.. "data"
				.. string.pack("<I4", #sound)
				.. sound
		)
	end
	const files = {
		["1.wav"] = wave(buffer.tostring(pcm(2, 7)) .. string.rep("\1", 100)),
		["2.wav"] = wave(buffer.tostring(pcm(4, 50))),
	}
	const sheet = "FILE 1.wav WAVE\nTRACK 01 AUDIO\nINDEX 01 00:00:00\n"
		.. "FILE 2.wav WAVE\nTRACK 02 AUDIO\nINDEX 01 00:00:00\n"
	const disc = CueSheet.parse(sheet, function(name)
		return files[name]
	end)
	expect(disc.image == nil, "no data track")
	expect(disc.sectors == 7 and disc.tracks[2].lba == 3, "a partial sector is padded")
	expect(buffer.readi16(disc.audio, 0) == 7, "track 1")
	expect(buffer.readi16(disc.audio, 3 * RAW) == 50, "track 2")
	const ok = pcall(CueSheet.parse, "FILE x MP3\nTRACK 01 AUDIO\nINDEX 01 00:00:00", function()
		return files["1.wav"]
	end)
	expect(not ok, "MP3 is refused")
end)

return TESTS
