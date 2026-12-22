--!nonstrict
-- Win98DiskBridge.server.luau -- server half of the local Windows 98 Studio test.
--
-- HttpService only runs on the server, so this proxies the client's block
-- requests to tools/studio/disk_serve.py on 127.0.0.1. Needs HttpEnabled in the
-- local test place. Never publish a place that carries this script.

const ReplicatedStorage = game:GetService("ReplicatedStorage")
const HttpService = game:GetService("HttpService")
-- By name: Roblox refuses requests to 127.0.0.1.
const URL = "http://localhost:34990"

-- The test place has no floor; without a character nothing falls or respawns.
game:GetService("Players").CharacterAutoLoads = false

-- Block count, read once: requests outside the disk are refused here rather
-- than passed on to the local server.
local blocks: number? = nil

const disk = Instance.new("RemoteFunction")
disk.Name = "RvpcDisk"
disk.OnServerInvoke = function(_player: Player, op: string, index: number?)
	if op == "info" then
		const info = HttpService:JSONDecode(HttpService:GetAsync(URL .. "/info"))
		blocks = math.ceil(info.size / info.block)
		return info
	elseif
		op == "blk"
		and type(index) == "number"
		and index >= 0
		and index == math.floor(index)
		and (blocks == nil or index < blocks)
	then
		-- As a buffer: no base64, and Roblox compresses buffers on the wire.
		return buffer.fromstring(HttpService:GetAsync(URL .. "/raw/" .. tostring(index)))
	end
	return nil
end
disk.Parent = ReplicatedStorage
