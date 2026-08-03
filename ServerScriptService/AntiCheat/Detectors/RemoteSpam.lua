-- RemoteSpam detector.
-- Server-side API for tracking RemoteEvent / RemoteFunction usage from trusted handlers.

local Detector = {}

Detector.Name = "RemoteSpam"

local Config = nil
local State = nil
local Actions = nil
local settings = nil
local cleanupAccumulator = 0

local function loadFallbackContext()
	local root = script.Parent.Parent

	Config = Config or require(root.Config)
	State = State or require(root.State)
	Actions = Actions or require(root.Actions)
	settings = settings or (Config.Detectors and Config.Detectors[Detector.Name])
end

local function ensureReady()
	if not Config or not State or not Actions or not settings then
		loadFallbackContext()
	end

	return settings and settings.Enabled ~= false
end

local function isPlayer(player)
	return typeof(player) == "Instance" and player:IsA("Player")
end

local function normalizeRemoteName(remoteName)
	if typeof(remoteName) == "Instance" then
		return remoteName.Name:sub(1, settings.RemoteNameMaxLength)
	end

	local name = tostring(remoteName or "UnknownRemote")
	if name == "" then
		name = "UnknownRemote"
	end

	return name:sub(1, settings.RemoteNameMaxLength)
end

local function copyLimits(source)
	local copy = {}

	for key, value in pairs(source or {}) do
		copy[key] = value
	end

	return copy
end

local function getLimits(remoteName)
	local limits = copyLimits(settings.DefaultLimits)
	local remoteOverrides = settings.RemoteLimits and settings.RemoteLimits[remoteName]

	if remoteOverrides then
		for key, value in pairs(remoteOverrides) do
			limits[key] = value
		end
	end

	return limits
end

local function trimWindow(timestamps, now, window)
	local firstValidIndex = 1

	while timestamps[firstValidIndex] and (now - timestamps[firstValidIndex]) > window do
		firstValidIndex += 1
	end

	if firstValidIndex > 1 then
		for index = firstValidIndex, #timestamps do
			timestamps[index - firstValidIndex + 1] = timestamps[index]
		end

		for index = #timestamps, #timestamps - firstValidIndex + 2, -1 do
			timestamps[index] = nil
		end
	end
end

local function appendTimestamp(timestamps, now, window)
	table.insert(timestamps, now)
	trimWindow(timestamps, now, window)

	return #timestamps
end

local function getDetectorState(player)
	return State.GetDetectorState(player, Detector.Name, {
		remotes = {},
		lastCleanup = 0,
	})
end

local function getRemoteState(detectorState, remoteName)
	local remoteState = detectorState.remotes[remoteName]
	if remoteState then
		return remoteState
	end

	remoteState = {
		burstCalls = {},
		spamCalls = {},
		sustainedCalls = {},
		abuseEvents = {},
		lastFlagAt = {},
		totalCalls = 0,
		totalFlags = 0,
		lastSeen = 0,
	}

	detectorState.remotes[remoteName] = remoteState
	return remoteState
end

local function canFlag(remoteState, kind, now, cooldown)
	local lastFlagAt = remoteState.lastFlagAt[kind] or 0

	return (now - lastFlagAt) >= cooldown
end

local function flag(player, remoteState, kind, now, points, reason, cooldown)
	if not canFlag(remoteState, kind, now, cooldown) then
		return false
	end

	remoteState.lastFlagAt[kind] = now
	remoteState.totalFlags += 1

	Actions.FlagPlayer(player, points, reason)
	return true
end

local function checkRepeatedAbuse(player, remoteState, remoteName, now, limits)
	trimWindow(remoteState.abuseEvents, now, limits.RepeatedAbuseWindow)

	if #remoteState.abuseEvents < limits.RepeatedAbuseThreshold then
		return false
	end

	return flag(
		player,
		remoteState,
		"repeated",
		now,
		limits.RepeatedAbuseFlagPoints,
		("RemoteSpam repeated abuse on %s (%d violations in %.2fs)")
			:format(remoteName, #remoteState.abuseEvents, limits.RepeatedAbuseWindow),
		limits.RepeatedAbuseFlagCooldown
	)
end

local function cleanupPlayerState(player, now)
	local detectorState = State.GetDetectorState(player, Detector.Name, {
		remotes = {},
		lastCleanup = 0,
	})

	if (now - detectorState.lastCleanup) < settings.CleanupInterval then
		return
	end

	detectorState.lastCleanup = now

	for remoteName, remoteState in pairs(detectorState.remotes) do
		if (now - (remoteState.lastSeen or 0)) > settings.RemoteStateTtl then
			detectorState.remotes[remoteName] = nil
		end
	end
end

function Detector.Record(player, remoteName)
	if not ensureReady() then
		return {
			recorded = false,
			reason = "disabled",
		}
	end

	if not isPlayer(player) then
		return {
			recorded = false,
			reason = "invalid_player",
		}
	end

	local normalizedName = normalizeRemoteName(remoteName)
	local limits = getLimits(normalizedName)
	local now = os.clock()
	local detectorState = getDetectorState(player)
	local remoteState = getRemoteState(detectorState, normalizedName)

	remoteState.totalCalls += 1
	remoteState.lastSeen = now

	local burstCount = appendTimestamp(remoteState.burstCalls, now, limits.BurstWindow)
	local spamCount = appendTimestamp(remoteState.spamCalls, now, limits.SpamWindow)
	local sustainedCount = appendTimestamp(remoteState.sustainedCalls, now, limits.SustainedWindow)
	local flagged = false

	if burstCount > limits.BurstLimit then
		flagged = flag(
			player,
			remoteState,
			"burst",
			now,
			limits.BurstFlagPoints,
			("RemoteSpam burst on %s (%d calls in %.2fs)")
				:format(normalizedName, burstCount, limits.BurstWindow),
			limits.FlagCooldown
		) or flagged
	end

	if spamCount > limits.SpamLimit then
		flagged = flag(
			player,
			remoteState,
			"spam",
			now,
			limits.SpamFlagPoints,
			("RemoteSpam rate on %s (%d calls in %.2fs)")
				:format(normalizedName, spamCount, limits.SpamWindow),
			limits.FlagCooldown
		) or flagged
	end

	if sustainedCount > limits.SustainedLimit then
		flagged = flag(
			player,
			remoteState,
			"sustained",
			now,
			limits.SustainedFlagPoints,
			("RemoteSpam sustained on %s (%d calls in %.2fs)")
				:format(normalizedName, sustainedCount, limits.SustainedWindow),
			limits.FlagCooldown
		) or flagged
	end

	if flagged then
		table.insert(remoteState.abuseEvents, now)
		checkRepeatedAbuse(player, remoteState, normalizedName, now, limits)
	end

	return {
		recorded = true,
		remoteName = normalizedName,
		flagged = flagged,
		counts = {
			burst = burstCount,
			spam = spamCount,
			sustained = sustainedCount,
		},
	}
end

function Detector.Init(context)
	Config = context.Config
	State = context.State
	Actions = context.Actions

	settings = Config.Detectors and Config.Detectors[Detector.Name]
	if not settings or settings.Enabled == false then
		return false
	end

	return true
end

function Detector.OnPlayerAdded(player)
	getDetectorState(player)
end

function Detector.OnPlayerRemoving(player)
	State.ClearDetectorState(player, Detector.Name)
end

function Detector.UpdateAll(dt)
	if not ensureReady() then
		return
	end

	cleanupAccumulator += dt
	if cleanupAccumulator < settings.CleanupInterval then
		return
	end

	cleanupAccumulator = 0
	local now = os.clock()

	for player in pairs(State.Players) do
		cleanupPlayerState(player, now)
	end
end

return Detector
