-- Owns all server-side anti-cheat state for players.
-- This module is the single place where player state, exemptions, and detector data live.

local State = {}

local playerStates = {}
local LEADERSTATS_NAME = "leaderstats"
local DETECTS_VALUE_NAME = "Detects"

State.Players = playerStates

local function cloneValue(value)
	if type(value) ~= "table" then
		return value
	end

	local copy = {}
	for key, nestedValue in pairs(value) do
		copy[key] = cloneValue(nestedValue)
	end

	return copy
end

local function applyDefaults(target, defaults)
	if type(defaults) ~= "table" then
		return target
	end

	for key, value in pairs(defaults) do
		if target[key] == nil then
			target[key] = cloneValue(value)
		end
	end

	return target
end

function State.CreatePlayerState(player)
	local state = playerStates[player]
	if state then
		State.EnsureLeaderstats(player)
		State.SyncDetectsLeaderstats(player)
		return state
	end

	state = {
		player = player,
		flags = 0,
		suspicionScore = 0,
		flagPoints = 0,
		activeScoreEntries = {},
		scoreReasonCooldowns = {},
		scoreDedupeLogAt = {},
		flagHistory = {},
		lastFlagAt = 0,
		scoreThresholdKicked = false,
		punishmentInProgress = false,
		punishmentKicked = false,
		punishmentStartedAt = 0,
		punishmentReason = nil,
		lastActionAt = {
			warn = 0,
			rollback = 0,
			kick = 0,
		},

		lastPos = nil,
		lastCFrame = nil,
		exemptions = {},
		ignoreUntil = 0,
		serverTeleportUntil = 0,

		safeCFrame = nil,
		prevSafeCFrame = nil,
		lastSafeSave = 0,

		detectorData = {},
	}

	playerStates[player] = state
	State.EnsureLeaderstats(player)
	State.SyncDetectsLeaderstats(player)

	return state
end

function State.GetOrCreatePlayerState(player)
	return State.CreatePlayerState(player)
end

function State.GetPlayerState(player)
	return playerStates[player]
end

function State.EnsureLeaderstats(player)
	if typeof(player) ~= "Instance" or not player:IsA("Player") then
		return nil
	end

	local leaderstats = player:FindFirstChild(LEADERSTATS_NAME)
	if not leaderstats then
		leaderstats = Instance.new("Folder")
		leaderstats.Name = LEADERSTATS_NAME
		leaderstats.Parent = player
	end

	local detects = leaderstats:FindFirstChild(DETECTS_VALUE_NAME)
	if not detects or not detects:IsA("IntValue") then
		if detects then
			detects:Destroy()
		end

		detects = Instance.new("IntValue")
		detects.Name = DETECTS_VALUE_NAME
		detects.Parent = leaderstats
	end

	return detects
end

function State.SyncDetectsLeaderstats(player)
	local state = State.GetPlayerState(player)
	local detects = State.EnsureLeaderstats(player)
	if not state or not detects then
		return false
	end

	detects.Value = math.max(0, math.floor(state.suspicionScore or state.flagPoints or 0))
	return true
end

local function recalculateActiveScore(state)
	local score = 0

	for _, entry in ipairs(state.activeScoreEntries or {}) do
		score += math.max(0, tonumber(entry.points) or 0)
	end

	state.suspicionScore = score
	state.flagPoints = score
	return score
end

function State.PruneExpiredScoreEntries(player, now)
	local state = State.GetPlayerState(player)
	if not state then
		return 0, 0
	end

	now = now or os.clock()
	state.activeScoreEntries = state.activeScoreEntries or {}

	local removed = 0
	for index = #state.activeScoreEntries, 1, -1 do
		local entry = state.activeScoreEntries[index]
		if entry.expiresAt and entry.expiresAt <= now then
			table.remove(state.activeScoreEntries, index)
			removed += 1
		end
	end

	local previousScore = state.suspicionScore or state.flagPoints or 0
	local currentScore = recalculateActiveScore(state)
	if currentScore ~= previousScore then
		State.SyncDetectsLeaderstats(player)
	end

	return currentScore, removed
end

function State.AddScoreEntry(player, points, reason, now, lifetime, metadata)
	local state = State.GetOrCreatePlayerState(player)
	now = now or os.clock()
	metadata = metadata or {}

	local seconds = math.max(0, tonumber(lifetime) or 0)
	local expiresAt = seconds > 0 and (now + seconds) or math.huge

	state.activeScoreEntries = state.activeScoreEntries or {}
	table.insert(state.activeScoreEntries, {
		time = now,
		expiresAt = expiresAt,
		points = math.max(0, tonumber(points) or 0),
		reason = tostring(reason or "Unspecified reason"),
		detector = metadata.Detector,
		reasonKey = metadata.ReasonKey,
		normalizedReason = metadata.NormalizedReason,
	})

	return State.PruneExpiredScoreEntries(player, now)
end

function State.RemovePlayerState(player)
	playerStates[player] = nil
end

function State.ResetCharacterState(player)
	local state = State.GetOrCreatePlayerState(player)

	state.lastPos = nil
	state.lastCFrame = nil
	state.safeCFrame = nil
	state.prevSafeCFrame = nil
	state.lastSafeSave = 0

	return state
end

function State.SetMovementSnapshot(player, position, cframe)
	local state = State.GetOrCreatePlayerState(player)

	if typeof(position) == "Vector3" then
		state.lastPos = position
	end

	if typeof(cframe) == "CFrame" then
		state.lastCFrame = cframe
	end

	return state
end

function State.SetIgnoreUntil(player, untilTime)
	local state = State.GetOrCreatePlayerState(player)
	local targetTime = tonumber(untilTime) or 0

	state.ignoreUntil = math.max(state.ignoreUntil or 0, targetTime)
	return state.ignoreUntil
end

function State.SetIgnoreFor(player, duration)
	local seconds = math.max(0, tonumber(duration) or 0)

	return State.SetIgnoreUntil(player, os.clock() + seconds)
end

function State.GetDetectorState(player, detectorName, defaults)
	local state = State.GetOrCreatePlayerState(player)
	local detectorState = state.detectorData[detectorName]

	if not detectorState then
		detectorState = {}
		state.detectorData[detectorName] = detectorState
	end

	return applyDefaults(detectorState, defaults)
end

function State.ClearDetectorState(player, detectorName)
	local state = State.GetPlayerState(player)
	if not state then
		return
	end

	state.detectorData[detectorName] = nil
end

function State.CleanupExpiredExemptions(player, now)
	local state = State.GetPlayerState(player)
	if not state then
		return 0
	end

	now = now or os.clock()
	local removed = 0

	for tag, expiresAt in pairs(state.exemptions) do
		if expiresAt <= now then
			state.exemptions[tag] = nil
			removed += 1
		end
	end

	return removed
end

function State.CleanupAllExpiredExemptions(now)
	now = now or os.clock()

	local removed = 0
	for player in pairs(playerStates) do
		removed += State.CleanupExpiredExemptions(player, now)
		local _, removedScoreEntries = State.PruneExpiredScoreEntries(player, now)
		removed += removedScoreEntries
	end

	return removed
end

return State
