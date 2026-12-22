--!strict
-- CueSheet.lua -- builds an Ide.Disc (data and audio tracks) from a CUE sheet
-- and the files it names.
--
-- Understands BINARY and WAVE files, MODE1/2048, MODE1/2352, MODE2/2352 and
-- AUDIO tracks, INDEX 00/01 and PREGAP/POSTGAP. The caller reads the files.

const RAW_SECTOR = 2352
const FRAMES_PER_SECOND = 75

type Track = { lba: number, audio: boolean }

export type Disc = {
	image: buffer?,
	audio: buffer?,
	audioStart: number,
	sectors: number,
	tracks: { Track },
}

type Entry = {
	mode: string,
	data: buffer,
	from: number, -- byte range of the track's samples in `data`
	to: number,
	pregap: number, -- silent sectors before the track that the file leaves out
	postgap: number,
	indexes: { [number]: number }, -- sector offsets in the file
}

local function frames(text: string): number
	const minute, second, frame = string.match(text, "^(%d+):(%d+):(%d+)$")
	if not minute then
		error("cue: bad time " .. text)
	end
	return ((tonumber(minute) :: number) * 60 + (tonumber(second) :: number)) * FRAMES_PER_SECOND
		+ tonumber(frame) :: number
end

-- The sample data of a 44.1 kHz 16-bit stereo WAV file: offset and end.
local function waveData(wave: buffer, name: string): (number, number)
	const length = buffer.len(wave)
	if length < 12 or buffer.readstring(wave, 0, 4) ~= "RIFF" then
		error("cue: not a WAVE file: " .. name)
	end
	local offset = 12
	local formatOk = false
	while offset + 8 <= length do
		const id = buffer.readstring(wave, offset, 4)
		const size = buffer.readu32(wave, offset + 4)
		if id == "fmt " and size >= 16 then
			formatOk = buffer.readu16(wave, offset + 10) == 2
				and buffer.readu32(wave, offset + 12) == 44100
				and buffer.readu16(wave, offset + 22) == 16
		elseif id == "data" then
			if not formatOk then
				break
			end
			return offset + 8, math.min(length, offset + 8 + size)
		end
		offset += 8 + size + size % 2
	end
	error("cue: a WAVE file must be 44.1 kHz 16-bit stereo: " .. name)
end

local function sectorSize(mode: string): number
	if mode == "AUDIO" then
		return RAW_SECTOR
	end
	const size = string.match(mode, "^MODE[12]/(%d+)$")
	if size == "2048" or size == "2352" then
		return tonumber(size) :: number
	end
	error("cue: unsupported track type " .. mode)
end

-- Where the 2048 user bytes start in a stored sector.
local function userOffset(mode: string): number
	if mode == "MODE1/2352" then
		return 16
	elseif mode == "MODE2/2352" then
		return 24 -- form 1, behind the sub-header
	end
	return 0
end

const CueSheet = {}

function CueSheet.parse(text: string, readFile: (name: string) -> buffer): Disc
	const entries: { Entry } = {}
	local data: buffer? = nil
	local from, to = 0, 0
	local entry: Entry? = nil
	for line in string.gmatch(text, "[^\r\n]+") do
		const keyword, rest = string.match(line, "^%s*(%a+)%s*(.-)%s*$")
		const word = string.upper(keyword or "")
		if word == "FILE" then
			const quoted, name, type = string.match(rest :: string, '^("?)(.-)%1%s+(%S+)$')
			if not quoted or not name or not type then
				error("cue: bad FILE line")
			end
			const contents = readFile(name)
			data = contents
			const kind = string.upper(type)
			if kind == "WAVE" then
				from, to = waveData(contents, name)
			elseif kind == "BINARY" then
				from, to = 0, buffer.len(contents)
			else
				error("cue: unsupported file type " .. kind)
			end
			entry = nil
		elseif word == "TRACK" then
			const number, mode = string.match(rest :: string, "^(%d+)%s+(%S+)$")
			if not data or not number or not mode then
				error("cue: bad TRACK line")
			end
			if tonumber(number) ~= #entries + 1 then
				error("cue: tracks must be numbered from 1")
			end
			const added: Entry = {
				mode = string.upper(mode),
				data = data,
				from = from,
				to = to,
				pregap = 0,
				postgap = 0,
				indexes = {},
			}
			entries[#entries + 1] = added
			entry = added
		elseif entry and word == "INDEX" then
			const number, time = string.match(rest :: string, "^(%d+)%s+(%S+)$")
			if not number or not time then
				error("cue: bad INDEX line")
			end
			entry.indexes[tonumber(number) :: number] = frames(time)
		elseif entry and word == "PREGAP" then
			entry.pregap = frames(rest :: string)
		elseif entry and word == "POSTGAP" then
			entry.postgap = frames(rest :: string)
		end
	end
	if #entries == 0 then
		error("cue: no tracks")
	end

	-- Cut the files into tracks: each runs to the first index of the next track
	-- in the same file, or to the end of the file.
	const base: { number } = {} -- byte offset of each track's first stored sector
	const stored: { number } = {} -- its length in sectors
	const start: { number } = {} -- the LBA of that first stored sector
	const tracks: { Track } = {}
	local lba = 0
	local fileByte, fileSector = 0, 0
	for index, item in entries do
		const size = sectorSize(item.mode)
		const first = item.indexes[0] or item.indexes[1]
		if not first or not item.indexes[1] then
			error(("cue: track %d has no INDEX 01"):format(index))
		end
		const previous = entries[index - 1]
		if not previous or previous.data ~= item.data then
			fileByte, fileSector = item.from, 0
		end
		-- Sectors before a file's first index belong to no track.
		fileByte += (first - fileSector) * size
		const after = entries[index + 1]
		local count = (item.to - fileByte) // size
		if after and after.data == item.data then
			count = (after.indexes[0] or after.indexes[1] or first) - first
		elseif item.mode == "AUDIO" and (item.to - fileByte) % size > 0 then
			count += 1 -- a WAVE rarely ends on a sector boundary
		end
		if count < item.indexes[1] - first or fileByte + (count - 1) * size >= item.to then
			error(("cue: track %d runs past the end of its file"):format(index))
		end
		base[index], stored[index] = fileByte, count
		fileByte += count * size
		fileSector = first + count
		lba += item.pregap
		start[index] = lba
		tracks[index] = { lba = lba + item.indexes[1] - first, audio = item.mode == "AUDIO" }
		lba += count + item.postgap
	end

	local dataEnd, audioStart, audioEnd = 0, -1, 0
	for index, track in tracks do
		const finish = start[index] + stored[index]
		if track.audio then
			if audioStart < 0 then
				audioStart = start[index] - entries[index].pregap
			end
			audioEnd = finish + entries[index].postgap
		else
			dataEnd = finish + entries[index].postgap
		end
	end
	const image = if dataEnd > 0 then buffer.create(dataEnd * 2048) else nil
	const audio = if audioStart >= 0
		then buffer.create((audioEnd - audioStart) * RAW_SECTOR)
		else nil
	for index, item in entries do
		const size = sectorSize(item.mode)
		if tracks[index].audio then
			const length = math.min(stored[index] * RAW_SECTOR, item.to - base[index])
			const target = (start[index] - audioStart) * RAW_SECTOR
			buffer.copy(audio :: buffer, target, item.data, base[index], length)
		elseif size == 2048 then
			const length = stored[index] * 2048
			buffer.copy(image :: buffer, start[index] * 2048, item.data, base[index], length)
		else
			const skip = userOffset(item.mode)
			for sector = 0, stored[index] - 1 do
				const target = (start[index] + sector) * 2048
				const source = base[index] + sector * size + skip
				buffer.copy(image :: buffer, target, item.data, source, 2048)
			end
		end
	end
	return {
		image = image,
		audio = audio,
		audioStart = math.max(0, audioStart),
		sectors = lba,
		tracks = tracks,
	}
end

return CueSheet
