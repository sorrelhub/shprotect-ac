-- Core anti-cheat runtime.
-- Loads detectors, wires player lifecycle, and runs one shared Heartbeat loop.

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local Root = script.Parent

local Config = require(Root.Config)
local State = require(Root.State)
local Actions = require(Root.Actions)
local Utils = require(Root.Utils)
local ClientWatchdog = require(Root.ClientWatchdog)

local Core = {}

local started = false
local detectors = {}
local playerConnections = {}
local heartbeatConnection = nil
local playerAddedConnection = nil
local playerRemovingConnection = nil
local clientWatchdogEnabled = false
local coreAccumulator = 0
local stateCleanupAccumulator = 0

local context = {
	Config = Config,
	State = State,
	Actions = Actions,
	Utils = Utils,
	Services = {
		Players = Players,
		RunService = RunService,
		Workspace = Workspace,
	},
}

local function callDetector(record, methodName, ...)
	local method = record.module[methodName]
	if type(method) ~= "function" then
		return nil
	end

	local ok, result = pcall(method, ...)
	if not ok then
		warn(("[AntiCheat] Detector %s.%s failed: %s")
			:format(record.name, methodName, tostring(result)))
		return nil
	end

	return result
end

local function loadDetectors()
	for index = #detectors, 1, -1 do
		detectors[index] = nil
	end

	local detectorsFolder = Root:WaitForChild("Detectors")

	for _, moduleScript in ipairs(detectorsFolder:GetChildren()) do
		if not moduleScript:IsA("ModuleScript") then
			continue
		end

		local ok, detectorOrError = pcall(require, moduleScript)
		if not ok then
			warn(("[AntiCheat] Failed to load detector %s: %s")
				:format(moduleScript.Name, tostring(detectorOrError)))
			continue
		end

		if type(detectorOrError) ~= "table" then
			warn(("[AntiCheat] Detector %s did not return a module table")
				:format(moduleScript.Name))
			continue
		end

		local detector = detectorOrError
		local name = detector.Name or moduleScript.Name
		local detectorConfig = Config.Detectors and Config.Detectors[name]

		if detectorConfig and detectorConfig.Enabled == false then
			warn(("[AntiCheat] Detector %s is disabled by config"):format(name))
			continue
		end

		local interval = Config.Core.HeartbeatInterval
		if detectorConfig and detectorConfig.CheckInterval then
			interval = detectorConfig.CheckInterval
		end

		local record = {
			name = name,
			module = detector,
			interval = interval or Config.Core.HeartbeatInterval or 0,
			elapsed = 0,
		}

		if type(detector.Init) == "function" then
			local initOk, initResult = pcall(detector.Init, context)
			if not initOk then
				warn(("[AntiCheat] Detector %s.Init failed: %s")
					:format(name, tostring(initResult)))
				continue
			end

			if initResult == false then
				warn(("[AntiCheat] Detector %s chose not to start"):format(name))
				continue
			end
		end

		table.insert(detectors, record)
	end
end

local function handleCharacterAdded(player, character)
	State.ResetCharacterState(player)

	if clientWatchdogEnabled then
		ClientWatchdog.OnCharacterAdded(player)
	end

	for _, record in ipairs(detectors) do
		callDetector(record, "OnCharacterAdded", player, character)
	end
end

local function setupPlayer(player)
	State.CreatePlayerState(player)

	if clientWatchdogEnabled then
		ClientWatchdog.OnPlayerAdded(player)
	end

	for _, record in ipairs(detectors) do
		callDetector(record, "OnPlayerAdded", player)
	end

	if playerConnections[player] then
		playerConnections[player]:Disconnect()
	end

	playerConnections[player] = player.CharacterAdded:Connect(function(character)
		handleCharacterAdded(player, character)
	end)

	if player.Character then
		task.defer(function()
			if State.GetPlayerState(player) then
				handleCharacterAdded(player, player.Character)
			end
		end)
	end
end

local function cleanupPlayer(player)
	if playerConnections[player] then
		playerConnections[player]:Disconnect()
		playerConnections[player] = nil
	end

	for _, record in ipairs(detectors) do
		callDetector(record, "OnPlayerRemoving", player)
	end

	if clientWatchdogEnabled then
		ClientWatchdog.OnPlayerRemoving(player)
	end

	State.RemovePlayerState(player)
end

local function updateDetectorForPlayers(record, dt)
	callDetector(record, "UpdateAll", dt)

	if type(record.module.Update) ~= "function" then
		return
	end

	for _, player in ipairs(Players:GetPlayers()) do
		if State.GetPlayerState(player) then
			callDetector(record, "Update", player, dt)
		end
	end
end

local function updateMovementSnapshots()
	for _, player in ipairs(Players:GetPlayers()) do
		if State.GetPlayerState(player) then
			local valid, _, _, root = Utils.IsValidForMovementChecks(player)
			if valid then
				State.SetMovementSnapshot(player, root.Position, root.CFrame)
			end
		end
	end
end

local function onHeartbeat(dt)
	local coreInterval = Config.Core.HeartbeatInterval or 0

	coreAccumulator += dt
	if coreInterval > 0 and coreAccumulator < coreInterval then
		return
	end

	local stepDt = coreAccumulator
	coreAccumulator = 0
	stateCleanupAccumulator += stepDt

	local cleanupInterval = Config.Core.StateCleanupInterval or 1
	if cleanupInterval <= 0 or stateCleanupAccumulator >= cleanupInterval then
		stateCleanupAccumulator = 0
		State.CleanupAllExpiredExemptions()
	end

	for _, record in ipairs(detectors) do
		record.elapsed += stepDt

		if record.interval <= 0 or record.elapsed >= record.interval then
			local detectorDt = record.elapsed
			record.elapsed = 0
			updateDetectorForPlayers(record, detectorDt)
		end
	end

	if clientWatchdogEnabled then
		ClientWatchdog.Update(stepDt)
	end

	updateMovementSnapshots()
end

function Core.Start()
	if started then
		return
	end

	started = true
	loadDetectors()
	clientWatchdogEnabled = ClientWatchdog.Init(context) ~= false
	if clientWatchdogEnabled then
		ClientWatchdog.Start()
	end

	playerAddedConnection = Players.PlayerAdded:Connect(setupPlayer)
	playerRemovingConnection = Players.PlayerRemoving:Connect(cleanupPlayer)

	for _, player in ipairs(Players:GetPlayers()) do
		setupPlayer(player)
	end

	heartbeatConnection = RunService.Heartbeat:Connect(onHeartbeat)
end

function Core.Stop()
	if not started then
		return
	end

	started = false

	if heartbeatConnection then
		heartbeatConnection:Disconnect()
		heartbeatConnection = nil
	end

	if playerAddedConnection then
		playerAddedConnection:Disconnect()
		playerAddedConnection = nil
	end

	if playerRemovingConnection then
		playerRemovingConnection:Disconnect()
		playerRemovingConnection = nil
	end

	for player, connection in pairs(playerConnections) do
		connection:Disconnect()
		playerConnections[player] = nil
	end

	if clientWatchdogEnabled then
		ClientWatchdog.Stop()
		clientWatchdogEnabled = false
	end

	for _, player in ipairs(Players:GetPlayers()) do
		cleanupPlayer(player)
	end

	for index = #detectors, 1, -1 do
		detectors[index] = nil
	end
end

return Core
