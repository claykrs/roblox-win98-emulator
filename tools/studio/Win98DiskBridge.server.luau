--!nonstrict
-- Win98DiskBridge.server.luau -- server half of the local Windows 98 Studio test.
--
-- HttpService only runs on the server, so this proxies the client's block
-- requests to tools/studio/disk_serve.py on 127.0.0.1. Needs HttpEnabled in the
-- local test place. Never publish a place that carries this script.

const ReplicatedStorage = game:GetService("ReplicatedStorage")
const HttpService = game:GetService("HttpService")
const URL = "http://localhost:34990"

-- The test place has no floor; without a character nothing falls or respawns.
game:GetService("Players").CharacterAutoLoads = false

const disk = Instance.new("RemoteFunction")
disk.Name = "RvpcDisk"
disk.OnServerInvoke = function(_player: Player, op: string, index: number?)
	if op == "info" then
		return HttpService:JSONDecode(HttpService:GetAsync(URL .. "/info"))
	elseif
		op == "blk"
		and type(index) == "number"
		and index >= 0
		and index == math.floor(index)
	then
		return HttpService:GetAsync(URL .. "/blk/" .. tostring(index))
	end
	return nil
end
disk.Parent = ReplicatedStorage
