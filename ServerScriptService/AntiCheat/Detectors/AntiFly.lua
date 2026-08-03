-- AntiFly detector.
-- Detects unsupported hover/float and impossible vertical movement using server-observed physics.

local Detector = {}

Detector.Name = "AntiFly"

local Config = nil
local State = nil
local Actions = nil
local Utils = nil
local settings = nil

local function getDetectorState(player)
	return State.GetDetectorState(player, Detector.Name, {
		airStartedAt = nil,
		lastGroundedAt = 0,
		lastPos = nil,
		lastSeenAt = 0,
		ignoreUntil = 0,
		jumpGraceUntil = 0,
		apexGraceUntil = 0,
		hoverStartedAt = nil,
		floatStartedAt = nil,
		unsupportedStartedAt = nil,
		swimStartedAt = nil,
		climbGraceUntil = 0,
		heightSamples = {},
		lastVerticalSpeed = nil,
		lastFlagAt = 0,
		lastRepeatedFlagAt = 0,
		abuseEvents = {},
	})
end

local function clearAirViolationCandidates(detectorState)
	detectorState.hoverStartedAt = nil
	detectorState.floatStartedAt = nil
	detectorState.unsupportedStartedAt = nil
	detectorState.swimStartedAt = nil
	detectorState.heightSamples = {}
end

local function ignoreFor(detectorState, duration)
	detectorState.ignoreUntil = math.max(detectorState.ignoreUntil or 0, os.clock() + duration)
	detectorState.airStartedAt = nil
	clearAirViolationCandidates(detectorState)
end

local function resetSample(detectorState, root, verticalSpeed)
	detectorState.lastPos = root and root.Position or nil
	detectorState.lastSeenAt = os.clock()

	if verticalSpeed ~= nil then
		detectorState.lastVerticalSpeed = verticalSpeed
	end
end

local function isJumping(humanoid)
	local state = humanoid:GetState()

	return state == Enum.HumanoidStateType.Jumping
end

local function updateJumpGrace(detectorState, humanoid, verticalSpeed, supported, now)
	if supported then
		detectorState.jumpGraceUntil = 0
		detectorState.apexGraceUntil = 0
		return
	end

	if isJumping(humanoid) or verticalSpeed >= settings.JumpUpwardVelocityMin then
		detectorState.jumpGraceUntil = math.max(
			detectorState.jumpGraceUntil or 0,
			now + settings.NormalJumpAirGrace
		)
	end

	local lastVerticalSpeed = detectorState.lastVerticalSpeed
	if lastVerticalSpeed
		and lastVerticalSpeed >= settings.ApexUpwardVelocityMin
		and math.abs(verticalSpeed) <= settings.HoverVerticalSpeedAbsMax
	then
		detectorState.apexGraceUntil = math.max(
			detectorState.apexGraceUntil or 0,
			now + settings.JumpApexGraceDuration
		)
	end
end

local function isNormalAirborneGrace(detectorState, verticalSpeed, now)
	if now < (detectorState.jumpGraceUntil or 0) then
		return true
	end

	if now < (detectorState.apexGraceUntil or 0) then
		return true
	end

	return verticalSpeed <= settings.FreefallDownwardSpeed
end

local function getHorizontalSpeed(detectorState, root, now)
	local lastPos = detectorState.lastPos
	local lastSeenAt = detectorState.lastSeenAt

	if not lastPos or not lastSeenAt or lastSeenAt <= 0 then
		return 0
	end

	local deltaTime = now - lastSeenAt
	if deltaTime <= 0 then
		return 0
	end

	local delta = root.Position - lastPos
	return Vector3.new(delta.X, 0, delta.Z).Magnitude / deltaTime
end

local function hasSupportBelow(character, root)
	return Utils.HasGroundSupport(character, root, {
		Distance = settings.GroundProbeDistance,
		Radius = settings.GroundProbeRadius,
		MinNormalY = settings.GroundMinNormalY,
	})
end

local function hasWallContact(character, root)
	local clear = Utils.HasHorizontalWallClearance(character, root, {
		Distance = settings.WallContactDistance,
		Heights = settings.WallContactHeights,
		NormalYMax = settings.WallContactNormalYMax,
	})

	return clear == false
end

local function isClimbingState(humanoid)
	return humanoid:GetState() == Enum.HumanoidStateType.Climbing
end

local function isAllowedClimbMovement(character, humanoid, root, verticalSpeed, horizontalSpeed)
	if settings.AllowClimbMovement ~= true then
		return false
	end

	if verticalSpeed > (settings.ClimbMaxUpwardVelocity or math.huge) then
		return false
	end

	if horizontalSpeed > (settings.ClimbMaxHorizontalSpeed or math.huge) then
		return false
	end

	if isClimbingState(humanoid) then
		return true
	end

	if not hasWallContact(character, root) then
		return false
	end

	return math.abs(verticalSpeed) >= (settings.ClimbMinVerticalSpeed or 0)
end

local function isInWater(character, root)
	return Utils.IsInWater(character, root, {
		Size = settings.WaterCheckSize,
		Resolution = settings.WaterCheckResolution,
		MinOccupancy = settings.WaterMinOccupancy,
	})
end

local function isSwimmingState(humanoid)
	return humanoid:GetState() == Enum.HumanoidStateType.Swimming
end

local function trimHeightSamples(samples, now)
	while #samples > 0 and (now - samples[1].time) > settings.FloatHeightWindow do
		table.remove(samples, 1)
	end
end

local function recordHeightSample(detectorState, root, now)
	detectorState.heightSamples = detectorState.heightSamples or {}
	table.insert(detectorState.heightSamples, {
		time = now,
		y = root.Position.Y,
	})
	trimHeightSamples(detectorState.heightSamples, now)
end

local function getHeightRange(samples)
	if #samples <= 1 then
		return 0
	end

	local minY = samples[1].y
	local maxY = samples[1].y

	for _, sample in ipairs(samples) do
		minY = math.min(minY, sample.y)
		maxY = math.max(maxY, sample.y)
	end

	return maxY - minY
end

local function canFlag(detectorState, now)
	return (now - (detectorState.lastFlagAt or 0)) >= settings.FlagCooldown
end

local function trimAbuseEvents(events, now)
	local window = settings.RepeatedAbuseWindow or 0
	if window <= 0 then
		return
	end

	while #events > 0 and (now - events[1]) > window do
		table.remove(events, 1)
	end
end

local function recordFlyAbuse(player, detectorState, now, reason)
	detectorState.abuseEvents = detectorState.abuseEvents or {}
	table.insert(detectorState.abuseEvents, now)
	trimAbuseEvents(detectorState.abuseEvents, now)

	local threshold = settings.RepeatedAbuseThreshold or math.huge
	if #detectorState.abuseEvents < threshold then
		return
	end

	local cooldown = settings.RepeatedFlagCooldown or settings.FlagCooldown or 0
	if (now - (detectorState.lastRepeatedFlagAt or 0)) < cooldown then
		return
	end

	detectorState.lastRepeatedFlagAt = now
	Actions.FlagPlayer(
		player,
		settings.RepeatedFlagPoints or settings.FlyFlagPoints,
		("AntiFly: repeated confirmed fly abuse (%s)"):format(reason)
	)
end

local function applyFlyCorrection(player, detectorState, root, reason)
	if not root or not root:IsA("BasePart") then
		return false
	end

	local correctionReason = reason or "AntiFly correction"
	local correctionGrace = settings.PostCorrectionExemptionDuration or 0
	local rolledBack = Actions.ForceMovementCorrection(player, {
		Reason = correctionReason,
		Rollback = settings.RollbackOnDetect,
		ZeroVelocity = settings.ZeroVelocityOnDetect,
		ExemptionDuration = correctionGrace,
		ServerOwnershipDuration = settings.ServerOwnershipDuration,
		DownwardVelocity = settings.CorrectionDownwardVelocity,
		SafeSaveBlockDuration = settings.SafeSaveBlockDuration,
	})

	ignoreFor(detectorState, correctionGrace)

	return rolledBack
end

local function flagFly(player, detectorState, root, now, points, reason)
	if canFlag(detectorState, now) then
		detectorState.lastFlagAt = now
		Actions.FlagPlayer(player, points, reason)
		recordFlyAbuse(player, detectorState, now, reason)
	end

	applyFlyCorrection(player, detectorState, root, reason)
end

local function shouldIgnore(player, detectorState)
	if Actions.HasExemption(player, Config.Exemptions.Tags.Knockback) then
		ignoreFor(detectorState, settings.GraceAfterKnockback)
		return true
	end

	if Actions.HasMovementExemption(player) then
		return true
	end

	return (detectorState.ignoreUntil or 0) > os.clock()
end

local function updateAirState(detectorState, supported, now)
	if supported then
		detectorState.airStartedAt = nil
		detectorState.lastGroundedAt = now
		detectorState.climbGraceUntil = 0
		clearAirViolationCandidates(detectorState)
		return 0
	end

	if not detectorState.airStartedAt then
		detectorState.airStartedAt = now
	end

	return now - detectorState.airStartedAt
end

local function updatePlayer(player)
	local detectorState = getDetectorState(player)
	local valid, character, humanoid, root = Utils.IsValidForMovementChecks(player)

	if not valid then
		detectorState.airStartedAt = nil
		detectorState.lastPos = nil
		detectorState.lastSeenAt = 0
		ignoreFor(detectorState, settings.MissingCharacterGraceDuration)
		return
	end

	local now = os.clock()
	local supported = hasSupportBelow(character, root)
	local inWater = isInWater(character, root)
	local velocity = root.AssemblyLinearVelocity
	local verticalSpeed = velocity.Y
	local swimming = isSwimmingState(humanoid)

	if shouldIgnore(player, detectorState) then
		resetSample(detectorState, root, verticalSpeed)
		if supported then
			Actions.SaveSafePosition(player, root.CFrame)
		end
		return
	end

	if inWater then
		resetSample(detectorState, root, verticalSpeed)
		clearAirViolationCandidates(detectorState)
		return
	end

	if swimming then
		detectorState.swimStartedAt = detectorState.swimStartedAt or now

		if (now - detectorState.swimStartedAt) >= settings.SwimStateConfirmDuration then
			flagFly(
				player,
				detectorState,
				root,
				now,
				settings.SwimFlagPoints,
				("AntiFly: swim state outside water %.2fs, supported=%s")
					:format(now - detectorState.swimStartedAt, tostring(supported))
			)
			resetSample(detectorState, root, verticalSpeed)
			return
		end

		if supported then
			resetSample(detectorState, root, verticalSpeed)
			return
		end
	else
		detectorState.swimStartedAt = nil
	end

	updateJumpGrace(detectorState, humanoid, verticalSpeed, supported, now)
	local airTime = updateAirState(detectorState, supported, now)
	local horizontalSpeed = getHorizontalSpeed(detectorState, root, now)
	local inNormalAirGrace = isNormalAirborneGrace(detectorState, verticalSpeed, now)

	if isAllowedClimbMovement(character, humanoid, root, verticalSpeed, horizontalSpeed) then
		detectorState.climbGraceUntil = math.max(
			detectorState.climbGraceUntil or 0,
			now + (settings.ClimbGraceDuration or 0.5)
		)
		clearAirViolationCandidates(detectorState)
		resetSample(detectorState, root, verticalSpeed)
		return
	end

	if now < (detectorState.climbGraceUntil or 0) then
		clearAirViolationCandidates(detectorState)
		resetSample(detectorState, root, verticalSpeed)
		return
	end

	if supported then
		resetSample(detectorState, root, verticalSpeed)
		clearAirViolationCandidates(detectorState)
		Actions.SaveSafePosition(player, root.CFrame)
		return
	end

	if verticalSpeed > settings.MaxUpwardVelocity then
		flagFly(
			player,
			detectorState,
			root,
			now,
			settings.FlyFlagPoints,
			("AntiFly: impossible upward velocity %.2f"):format(verticalSpeed)
		)
		resetSample(detectorState, root, verticalSpeed)
		return
	end

	if inNormalAirGrace then
		clearAirViolationCandidates(detectorState)
		resetSample(detectorState, root, verticalSpeed)
		return
	end

	recordHeightSample(detectorState, root, now)
	local heightRange = getHeightRange(detectorState.heightSamples or {})
	local floating = airTime >= settings.FloatMinAirTime
		and math.abs(verticalSpeed) <= settings.FloatVerticalSpeedAbsMax
		and heightRange <= settings.FloatMaxHeightChange

	if floating then
		detectorState.floatStartedAt = detectorState.floatStartedAt or now

		if (now - detectorState.floatStartedAt) >= settings.FloatConfirmDuration then
			flagFly(
				player,
				detectorState,
				root,
				now,
				settings.FlyFlagPoints,
				("AntiFly: confirmed float air %.2fs, still %.2fs, heightRange %.2f, vertical %.2f")
					:format(airTime, now - detectorState.floatStartedAt, heightRange, verticalSpeed)
			)
			resetSample(detectorState, root, verticalSpeed)
			return
		end
	else
		detectorState.floatStartedAt = nil
	end

	local hovering = airTime >= settings.HoverMinAirTime
		and math.abs(verticalSpeed) <= settings.HoverVerticalSpeedAbsMax
		and horizontalSpeed <= settings.HoverHorizontalSpeedMax

	if hovering then
		detectorState.hoverStartedAt = detectorState.hoverStartedAt or now

		if (now - detectorState.hoverStartedAt) >= settings.HoverConfirmDuration then
			flagFly(
				player,
				detectorState,
				root,
				now,
				settings.HoverFlagPoints,
				("AntiFly: confirmed hover air %.2fs, still %.2fs, vertical %.2f, horizontal %.2f")
					:format(airTime, now - detectorState.hoverStartedAt, verticalSpeed, horizontalSpeed)
			)
			resetSample(detectorState, root, verticalSpeed)
			return
		end

		resetSample(detectorState, root, verticalSpeed)
		return
	end

	detectorState.hoverStartedAt = nil

	local unsupportedHold = airTime >= settings.MaxAirTimeWithoutSupport
		and verticalSpeed > settings.FreefallDownwardSpeed

	if unsupportedHold then
		detectorState.unsupportedStartedAt = detectorState.unsupportedStartedAt or now

		if (now - detectorState.unsupportedStartedAt) >= settings.UnsupportedConfirmDuration then
			flagFly(
				player,
				detectorState,
				root,
				now,
				settings.FlyFlagPoints,
				("AntiFly: confirmed unsupported hold air %.2fs, still %.2fs, vertical %.2f")
					:format(airTime, now - detectorState.unsupportedStartedAt, verticalSpeed)
			)
		end
	else
		detectorState.unsupportedStartedAt = nil
	end

	resetSample(detectorState, root, verticalSpeed)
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

	detectorState.airStartedAt = nil
	detectorState.lastPos = nil
	detectorState.lastSeenAt = 0
	detectorState.climbGraceUntil = 0
	ignoreFor(detectorState, settings.SpawnGraceDuration)
end

function Detector.OnCharacterAdded(player)
	local detectorState = getDetectorState(player)

	detectorState.airStartedAt = nil
	detectorState.lastPos = nil
	detectorState.lastSeenAt = 0
	detectorState.climbGraceUntil = 0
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
