-- AntiTeleport detector.
-- Detects impossible server-observed position deltas without replacing AntiSpeed/AntiFly.

local Workspace = game:GetService("Workspace")

local Detector = {}

Detector.Name = "AntiTeleport"

local Config = nil
local State = nil
local Actions = nil
local Utils = nil
local settings = nil

local function getDetectorState(player)
	return State.GetDetectorState(player, Detector.Name, {
		lastPos = nil,
		lastCFrame = nil,
		lastSeenAt = 0,
		ignoreUntil = 0,
		lastFlagAt = 0,
	})
end

local function resetSample(detectorState, root)
	local now = os.clock()

	detectorState.lastPos = root and root.Position or nil
	detectorState.lastCFrame = root and root.CFrame or nil
	detectorState.lastSeenAt = now

	return now
end

local function ignoreFor(detectorState, duration)
	detectorState.ignoreUntil = math.max(detectorState.ignoreUntil or 0, os.clock() + duration)
end

local function getWeightedDistance(fromPos, toPos)
	local delta = toPos - fromPos
	local horizontal = Vector3.new(delta.X, 0, delta.Z).Magnitude
	local vertical = math.abs(delta.Y) * settings.VerticalDistanceWeight

	return horizontal + vertical
end

local function getHorizontalDistance(fromPos, toPos)
	local delta = toPos - fromPos

	return Vector3.new(delta.X, 0, delta.Z).Magnitude
end

local function shouldIgnore(player, detectorState)
	if Actions.HasMovementExemption(player) then
		return true
	end

	return (detectorState.ignoreUntil or 0) > os.clock()
end

local function isTeleportDelta(distance, deltaTime)
	if deltaTime < settings.MinSampleDeltaTime then
		return false
	end

	if deltaTime > settings.MaxSampleDeltaTime then
		return false
	end

	if distance < settings.MinTeleportDistance then
		return false
	end

	local speed = distance / deltaTime
	return speed > settings.MaxAllowedSpeed, speed
end

local function isShortWallHitConfirmed(hit, probeStart, direction, horizontalDistance, toPos)
	if not hit or not hit.Instance then
		return false
	end

	if not Utils.IsSolidPart(hit.Instance) then
		return false
	end

	if math.abs(hit.Normal.Y) > settings.ShortWallNormalYMax then
		return false
	end

	local horizontalNormal = Vector3.new(hit.Normal.X, 0, hit.Normal.Z)
	if horizontalNormal.Magnitude <= settings.ShortWallNormalEpsilon then
		return false
	end

	local normal = horizontalNormal.Unit
	if direction:Dot(-normal) < settings.ShortWallTeleportApproachDotMin then
		return false
	end

	local hitOffset = Vector3.new(hit.Position.X - probeStart.X, 0, hit.Position.Z - probeStart.Z)
	local horizontalHitDistance = hitOffset:Dot(direction)
	if horizontalHitDistance <= 0 then
		return false
	end

	local overrunDistance = horizontalDistance - horizontalHitDistance
	if overrunDistance < settings.ShortWallTeleportOverrun then
		return false
	end

	local finalOffset = Vector3.new(toPos.X - hit.Position.X, 0, toPos.Z - hit.Position.Z)
	local finalPlaneDistance = finalOffset:Dot(normal)
	if finalPlaneDistance > -settings.ShortWallTeleportPlaneTolerance then
		return false
	end

	return true
end

local function findShortWallTeleport(character, fromPos, toPos, deltaTime)
	local horizontalDistance = getHorizontalDistance(fromPos, toPos)
	local minDistance = settings.ShortWallTeleportMinDistance or settings.ShortWallTeleportDistance or 0
	local maxDistance = settings.ShortWallTeleportMaxDistance or settings.MinTeleportDistance or math.huge

	if horizontalDistance < minDistance or horizontalDistance > maxDistance then
		return false, nil
	end

	if deltaTime < settings.MinSampleDeltaTime or deltaTime > settings.MaxSampleDeltaTime then
		return false, nil
	end

	local horizontalSpeed = horizontalDistance / deltaTime
	if horizontalSpeed < (settings.ShortWallTeleportMinSpeed or 0) then
		return false, nil
	end

	local horizontal = Vector3.new(toPos.X - fromPos.X, 0, toPos.Z - fromPos.Z)
	if horizontal.Magnitude <= 0 then
		return false, nil
	end

	local direction = horizontal.Unit
	local side = Vector3.new(-direction.Z, 0, direction.X)
	local params = Utils.MakeRaycastParams(character)

	for _, heightOffset in ipairs(settings.ShortWallProbeHeights) do
		local fromBase = Vector3.new(fromPos.X, fromPos.Y + heightOffset, fromPos.Z)
		local toBase = Vector3.new(toPos.X, toPos.Y + heightOffset, toPos.Z)

		for _, sideOffset in ipairs(settings.ShortWallProbeSideOffsets) do
			local probeStart = fromBase + side * sideOffset
			local probeEnd = toBase + side * sideOffset
			local probeDelta = probeEnd - probeStart

			local hit = Workspace:Raycast(probeStart, probeDelta, params)
			if isShortWallHitConfirmed(hit, probeStart, direction, horizontalDistance, toPos) then
				return true, hit
			end
		end
	end

	return false, nil
end

local function flagTeleport(player, detectorState, distance, speed, deltaTime, reason)
	local now = os.clock()
	if (now - (detectorState.lastFlagAt or 0)) < settings.CooldownAfterFlag then
		return
	end

	detectorState.lastFlagAt = now

	Actions.FlagPlayer(
		player,
		settings.FlagPoints,
		("AntiTeleport: %s %.2f studs in %.3fs (%.2f studs/s)")
			:format(reason, distance, deltaTime, speed)
	)

	if settings.RollbackOnDetect then
		Actions.SetBackToLastSafePosition(player)
	end
end

local function updatePlayer(player)
	local detectorState = getDetectorState(player)
	local valid, character, _, root = Utils.IsValidForMovementChecks(player)

	if not valid then
		detectorState.lastPos = nil
		detectorState.lastCFrame = nil
		detectorState.lastSeenAt = 0
		ignoreFor(detectorState, settings.MissingCharacterGraceDuration)
		return
	end

	local now = os.clock()
	local currentPos = root.Position

	if shouldIgnore(player, detectorState) then
		resetSample(detectorState, root)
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
	local distance = getWeightedDistance(lastPos, currentPos)
	local horizontalDistance = getHorizontalDistance(lastPos, currentPos)
	local isTeleport, speed = isTeleportDelta(distance, deltaTime)

	if isTeleport then
		flagTeleport(player, detectorState, distance, speed, deltaTime, "impossible delta")
		resetSample(detectorState, root)
		return
	end

	local crossedWall = findShortWallTeleport(character, lastPos, currentPos, deltaTime)
	if crossedWall then
		local wallSpeed = horizontalDistance / math.max(deltaTime, settings.MinSampleDeltaTime)
		flagTeleport(player, detectorState, horizontalDistance, wallSpeed, deltaTime, "short wall teleport")
		resetSample(detectorState, root)
		return
	end

	resetSample(detectorState, root)
	Actions.SaveSafePosition(player, root.CFrame, settings.SafeSaveInterval)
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
	detectorState.lastCFrame = nil
	detectorState.lastSeenAt = 0
	ignoreFor(detectorState, settings.SpawnGraceDuration)
end

function Detector.OnCharacterAdded(player)
	local detectorState = getDetectorState(player)

	detectorState.lastPos = nil
	detectorState.lastCFrame = nil
	detectorState.lastSeenAt = 0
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
