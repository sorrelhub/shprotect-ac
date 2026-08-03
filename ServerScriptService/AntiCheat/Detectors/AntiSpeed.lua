-- AntiSpeed detector.
-- Detects sustained server-observed horizontal speed abuse without replacing AntiTeleport.

local Detector = {}

Detector.Name = "AntiSpeed"

local Config = nil
local State = nil
local Actions = nil
local Utils = nil
local settings = nil

local function getDetectorState(player)
	return State.GetDetectorState(player, Detector.Name, {
		lastPos = nil,
		lastSeenAt = 0,
		ignoreUntil = 0,
		samples = {},
		abuseEvents = {},
		lastFlagAt = {},
	})
end

local function resetSample(detectorState, root)
	detectorState.lastPos = root and root.Position or nil
	detectorState.lastSeenAt = os.clock()
end

local function clearWindow(detectorState)
	table.clear(detectorState.samples)
end

local function ignoreFor(detectorState, duration)
	detectorState.ignoreUntil = math.max(detectorState.ignoreUntil or 0, os.clock() + duration)
	clearWindow(detectorState)
end

local function shouldIgnore(player, detectorState)
	if Actions.HasMovementExemption(player) then
		return true
	end

	return (detectorState.ignoreUntil or 0) > os.clock()
end

local function getHorizontalDistance(fromPos, toPos)
	local delta = toPos - fromPos

	return Vector3.new(delta.X, 0, delta.Z).Magnitude
end

local function trimTimedList(list, now, window)
	local firstValidIndex = 1

	while list[firstValidIndex] and (now - list[firstValidIndex].time) > window do
		firstValidIndex += 1
	end

	if firstValidIndex <= 1 then
		return
	end

	for index = firstValidIndex, #list do
		list[index - firstValidIndex + 1] = list[index]
	end

	for index = #list, #list - firstValidIndex + 2, -1 do
		list[index] = nil
	end
end

local function trimNumberTimes(list, now, window)
	local firstValidIndex = 1

	while list[firstValidIndex] and (now - list[firstValidIndex]) > window do
		firstValidIndex += 1
	end

	if firstValidIndex <= 1 then
		return
	end

	for index = firstValidIndex, #list do
		list[index - firstValidIndex + 1] = list[index]
	end

	for index = #list, #list - firstValidIndex + 2, -1 do
		list[index] = nil
	end
end

local function addSample(detectorState, now, speed)
	table.insert(detectorState.samples, {
		time = now,
		speed = speed,
		high = speed > settings.MaxHorizontalSpeed,
		extreme = speed > settings.ExtremeHorizontalSpeed,
	})

	trimTimedList(detectorState.samples, now, settings.WindowDuration)
end

local function getWindowStats(samples)
	local count = #samples
	local highCount = 0
	local extremeCount = 0
	local speedTotal = 0

	for _, sample in ipairs(samples) do
		speedTotal += sample.speed

		if sample.high then
			highCount += 1
		end

		if sample.extreme then
			extremeCount += 1
		end
	end

	local averageSpeed = 0
	if count > 0 then
		averageSpeed = speedTotal / count
	end

	return count, highCount, extremeCount, averageSpeed
end

local function canFlag(detectorState, kind, now, cooldown)
	local lastFlagAt = detectorState.lastFlagAt[kind] or 0

	return (now - lastFlagAt) >= cooldown
end

local function flagSpeed(player, detectorState, kind, now, points, reason, cooldown)
	if not canFlag(detectorState, kind, now, cooldown) then
		return false
	end

	detectorState.lastFlagAt[kind] = now
	Actions.FlagPlayer(player, points, reason)

	return true
end

local function flagRepeatedAbuse(player, detectorState, now)
	trimNumberTimes(detectorState.abuseEvents, now, settings.RepeatedAbuseWindow)

	if #detectorState.abuseEvents < settings.RepeatedAbuseThreshold then
		return false
	end

	return flagSpeed(
		player,
		detectorState,
		"repeated",
		now,
		settings.RepeatedFlagPoints,
		("AntiSpeed: repeated speed abuse (%d violations in %.2fs)")
			:format(#detectorState.abuseEvents, settings.RepeatedAbuseWindow),
		settings.RepeatedFlagCooldown
	)
end

local function evaluateWindow(player, detectorState, now)
	local count, highCount, extremeCount, averageSpeed = getWindowStats(detectorState.samples)
	if count < settings.MinWindowSamples then
		return
	end

	local highRatio = highCount / count
	local sustained = highCount >= settings.RequiredHighSamples
		and highRatio >= settings.RequiredHighRatio
		and averageSpeed > settings.AverageSpeedLimit

	local extreme = extremeCount >= settings.RequiredHighSamples
	if not sustained and not extreme then
		return
	end

	local flagged = false
	if extreme then
		flagged = flagSpeed(
			player,
			detectorState,
			"extreme",
			now,
			settings.ExtremeFlagPoints,
			("AntiSpeed: repeated extreme horizontal speed (avg %.2f, %d/%d high samples)")
				:format(averageSpeed, highCount, count),
			settings.FlagCooldown
		) or flagged
	end

	if sustained then
		flagged = flagSpeed(
			player,
			detectorState,
			"sustained",
			now,
			settings.SustainedFlagPoints,
			("AntiSpeed: sustained horizontal speed (avg %.2f, %d/%d high samples)")
				:format(averageSpeed, highCount, count),
			settings.FlagCooldown
		) or flagged
	end

	if flagged then
		table.insert(detectorState.abuseEvents, now)
		flagRepeatedAbuse(player, detectorState, now)

		if settings.RollbackOnSustained then
			Actions.SetBackToLastSafePosition(player)
		end

		clearWindow(detectorState)
	end
end

local function updatePlayer(player)
	local detectorState = getDetectorState(player)
	local valid, _, _, root = Utils.IsValidForMovementChecks(player)

	if not valid then
		detectorState.lastPos = nil
		detectorState.lastSeenAt = 0
		ignoreFor(detectorState, settings.MissingCharacterGraceDuration)
		return
	end

	local now = os.clock()
	local currentPos = root.Position

	if shouldIgnore(player, detectorState) then
		resetSample(detectorState, root)
		clearWindow(detectorState)
		Actions.SaveSafePosition(player, root.CFrame, settings.SafeSaveInterval)
		return
	end

	local lastPos = detectorState.lastPos
	local lastSeenAt = detectorState.lastSeenAt
	if not lastPos or not lastSeenAt or lastSeenAt <= 0 then
		resetSample(detectorState, root)
		Actions.SaveSafePosition(player, root.CFrame, settings.SafeSaveInterval)
		return
	end

	local deltaTime = now - lastSeenAt
	if deltaTime < settings.MinSampleDeltaTime then
		return
	end

	if deltaTime > settings.MaxSampleDeltaTime then
		resetSample(detectorState, root)
		clearWindow(detectorState)
		Actions.SaveSafePosition(player, root.CFrame, settings.SafeSaveInterval)
		return
	end

	local horizontalDistance = getHorizontalDistance(lastPos, currentPos)
	if horizontalDistance >= settings.TeleportDistanceCutoff then
		resetSample(detectorState, root)
		clearWindow(detectorState)
		return
	end

	local horizontalSpeed = horizontalDistance / deltaTime

	addSample(detectorState, now, horizontalSpeed)
	evaluateWindow(player, detectorState, now)

	resetSample(detectorState, root)

	if horizontalSpeed <= settings.MaxHorizontalSpeed then
		Actions.SaveSafePosition(player, root.CFrame, settings.SafeSaveInterval)
	end
end

function Detector.Init(context)
	Config = context.Config
	State = context.State
	Actions = context.Actions
	Utils = context.Utils

	settings = Config.Detectors and Config.Detectors[Detector.Name]
	if not settings or settings.Enabled == false then
		return false
	end

	return true
end

function Detector.OnPlayerAdded(player)
	local detectorState = getDetectorState(player)

	detectorState.lastPos = nil
	detectorState.lastSeenAt = 0
	clearWindow(detectorState)
	ignoreFor(detectorState, settings.SpawnGraceDuration)
end

function Detector.OnCharacterAdded(player)
	local detectorState = getDetectorState(player)

	detectorState.lastPos = nil
	detectorState.lastSeenAt = 0
	clearWindow(detectorState)
	ignoreFor(detectorState, settings.SpawnGraceDuration)
end

function Detector.OnPlayerRemoving(player)
	State.ClearDetectorState(player, Detector.Name)
end

function Detector.Update(player)
	if not settings or settings.Enabled == false then
		return
	end

	updatePlayer(player)
end

return Detector
