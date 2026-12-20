--!nonstrict
-- Emulator.client.lua -- Roblox entrypoint for the RVPC shell.
--
-- Maps under StarterPlayerScripts via default.project.json. The core and UI
-- trees live in ReplicatedStorage as Rvpc and RvpcUi.

const ReplicatedStorage = game:GetService("ReplicatedStorage")

const Rvpc = require(ReplicatedStorage:WaitForChild("Rvpc"))
const RvpcUi = require(ReplicatedStorage:WaitForChild("RvpcUi"))
const Shell = require(script.Parent:WaitForChild("Shell"))

-- A place can tune the shell with a ModuleScript ReplicatedStorage.RvpcShellConfig
-- that returns a table of Shell.Options (targetFps, minBudget, maxBudget,
-- timeBudget, presentRate, maxStepsPerFrame, stepChunk).
local options = nil
const configModule = ReplicatedStorage:FindFirstChild("RvpcShellConfig")
if configModule and configModule:IsA("ModuleScript") then
	const ok, value = pcall(require, configModule)
	if ok and type(value) == "table" then
		options = value
	end
end

const handle = Shell.start(Rvpc, RvpcUi, options)

if handle then
	script.Destroying:Connect(function()
		handle:Destroy()
	end)
end
