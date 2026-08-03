-- AntiInfiniteJump detector.
-- Focuses on repeated airborne jump transitions and upward impulses without support.

local Detector = {}

Detector.Name = "AntiInfiniteJump"

local Config = nil
local State = nil
local Actions = nil
local Utils = nil
local settings = nil

local function getDetectorState(player)
	return State.GetDetectorState(player, Detector.Name, {
		airStartedAt = nil,
		lastGroundedAt = 0,
		lastHumanoidState = nil,
		lastVerticalSpeed = nil,
		lastImpulseAt = 0,
		lastFlagAt = 0,
		lastRepeatedFlagAt = 0,
		ignoreUntil = 0,
		climbSupportUntil = 0,
		invalidJumpEvents = {},
		abuseEvents = {},
	})
end

local function trimEvents(events, now, window)
	while #events > 0 and (now - events[1].time) > window do
		table.remove(events, 1)
	end
end

local function clearAirEvents(detectorState)
	detectorState.invalidJumpEvents = {}
end

local function ignoreFor(detectorState, duration)
	detectorState.ignoreUntil = math.max(detectorState.ignoreUntil or 0, os.clock() + duration)
	clearAirEvents(detectorState)
end

local function resetAirState(detectorState, now)
	detectorState.airStartedAt = nil
	detectorState.lastGroundedAt = now
	clearAirEvents(detectorState)
end

local function shouldIgnore(player, detectorState)
	if Actions.HasMovementExemption(player) then
		return true
	end

	return (detectorState.ignoreUntil or 0) > os.clock()
end

local function hasSupport(character, root)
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

local function isClimbingState(humanoidState)
	return humanoidState == Enum.HumanoidStateType.Climbing
end

local function hasClimbSupport(character, root, humanoidState, verticalSpeed)
	if settings.AllowClimbMovement ~= true then
		return false
	end

	if verticalSpeed > (settings.ClimbMaxUpwardVelocity or math.huge) then
		return false
	end

	if isClimbingState(humanoidState) then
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

local function isAirborneLongEnough(detectorState, now)
	local airStartedAt = detectorState.airStartedAt
	if not airStartedAt then
		return false, 0
	end

	local airTime = now - airStartedAt
	return airTime >= settings.MinAirTimeBeforeCheck, airTime
end

local function recentlyGrounded(detectorState, now, grace)
	return (now - (detectorState.lastGroundedAt or 0)) <= grace
end

local function recordInvalidJump(detectorState, now, reason)
	table.insert(detectorState.invalidJumpEvents, {
		time = now,
		reason = reason,
	})
	trimEvents(detectorState.invalidJumpEvents, now, settings.AirJumpWindow)
end

local function recordRepeatedAbuse(player, detectorState, now, reason)
	table.insert(detectorState.abuseEvents, {
		time = now,
		reason = reason,
	})
	trimEvents(detectorState.abuseEvents, now, settings.RepeatedAbuseWindow)

	if #detectorState.abuseEvents < settings.RepeatedAbuseThreshold then
		return
	end

	if (now - (detectorState.lastRepeatedFlagAt or 0)) < settings.RepeatedFlagCooldown then
		return
	end

	detectorState.lastRepeatedFlagAt = now
	Actions.FlagPlayer(
		player,
		settings.RepeatedFlagPoints,
		("AntiInfiniteJump: repeated airborne jump abuse (%s)"):format(reason)
	)
end

local function correctPlayer(player, detectorState, now, points, reason)
	recordRepeatedAbuse(player, detectorState, now, reason)

	if (now - (detectorState.lastFlagAt or 0)) >= settings.FlagCooldown then
		detectorState.lastFlagAt = now
		Actions.FlagPlayer(player, points, ("AntiInfiniteJump: %s"):format(reason))
	end

	Actions.ForceMovementCorrection(player, {
		Reason = "AntiInfiniteJump: " .. reason,
		Rollback = settings.RollbackOnDetect,
		ZeroVelocity = settings.ZeroVelocityOnDetect,
		ExemptionDuration = settings.CorrectionExemptionDuration,
		ServerOwnershipDuration = settings.ServerOwnershipDuration,
		DownwardVelocity = settings.DownwardCorrectionVelocity,
		SafeSaveBlockDuration = settings.SafeSaveBlockDuration,
	})

	ignoreFor(detectorState, settings.CorrectionExemptionDuration)
end

local function getInvalidJumpReason(detectorState, humanoidState, verticalSpeed, now)
	local lastHumanoidState = detectorState.lastHumanoidState
	local transitionedToJumping = humanoidState == Enum.HumanoidStateType.Jumping
		and lastHumanoidState ~= Enum.HumanoidStateType.Jumping

	if transitionedToJumping
		and not recentlyGrounded(detectorState, now, settings.InitialJumpGrace)
	then
		return ("airborne jump transition after %.2fs without support")
			:format(now - (detectorState.lastGroundedAt or now))
	end

	local lastVerticalSpeed = detectorState.lastVerticalSpeed
	if lastVerticalSpeed then
		local impulseDelta = verticalSpeed - lastVerticalSpeed
		local enoughInterval = (now - (detectorState.lastImpulseAt or 0)) >= settings.MinImpulseInterval

		if enoughInterval
			and verticalSpeed >= settings.UpwardVelocityMin
			and impulseDelta >= settings.UpwardImpulseDelta
			and not recentlyGrounded(detectorState, now, settings.InitialJumpGrace)
		then
			detectorState.lastImpulseAt = now
			return ("airborne upward impulse %.2f -> %.2f without support")
				:format(lastVerticalSpeed, verticalSpeed)
		end
	end

	return nil
end

local function updatePlayer(player)
	local detectorState = getDetectorState(player)
	local valid, character, humanoid, root = Utils.IsValidForMovementChecks(player)

	if not valid then
		detectorState.airStartedAt = nil
		detectorState.lastVerticalSpeed = nil
		detectorState.lastHumanoidState = nil
		ignoreFor(detectorState, settings.MissingCharacterGraceDuration)
		return
	end

	local now = os.clock()
	local humanoidState = humanoid:GetState()
	local verticalSpeed = root.AssemblyLinearVelocity.Y
	local supported = hasSupport(character, root)
	local inWater = isInWater(character, root)
	local climbSupported = hasClimbSupport(character, root, humanoidState, verticalSpeed)

	if shouldIgnore(player, detectorState) then
		detectorState.lastHumanoidState = humanoidState
		detectorState.lastVerticalSpeed = verticalSpeed
		return
	end

	if supported or inWater or climbSupported then
		resetAirState(detectorState, now)
		if climbSupported then
			detectorState.climbSupportUntil = math.max(
				detectorState.climbSupportUntil or 0,
				now + (settings.ClimbSupportGrace or 0.35)
			)
		end

		detectorState.lastHumanoidState = humanoidState
		detectorState.lastVerticalSpeed = verticalSpeed

		if supported then
			Actions.SaveSafePosition(player, root.CFrame, settings.SafeSaveInterval)
		end

		return
	end

	if now < (detectorState.climbSupportUntil or 0) then
		detectorState.lastHumanoidState = humanoidState
		detectorState.lastVerticalSpeed = verticalSpeed
		return
	end

	if not detectorState.airStartedAt then
		detectorState.airStartedAt = now
	end

	local readyToCheck = isAirborneLongEnough(detectorState, now)
	if not readyToCheck or recentlyGrounded(detectorState, now, settings.GroundedResetGrace) then
		detectorState.lastHumanoidState = humanoidState
		detectorState.lastVerticalSpeed = verticalSpeed
		return
	end

	if verticalSpeed >= settings.ExtremeUpwardVelocity
		and not recentlyGrounded(detectorState, now, settings.InitialJumpGrace)
	then
		correctPlayer(
			player,
			detectorState,
			now,
			settings.ExtremeFlagPoints,
			("extreme airborne upward velocity %.2f without support"):format(verticalSpeed)
		)
		detectorState.lastHumanoidState = humanoidState
		detectorState.lastVerticalSpeed = verticalSpeed
		return
	end

	local invalidReason = getInvalidJumpReason(detectorState, humanoidState, verticalSpeed, now)
	if invalidReason then
		recordInvalidJump(detectorState, now, invalidReason)
		Actions.BlockSafePositionSave(player, settings.SafeSaveBlockDuration, "AntiInfiniteJump: " .. invalidReason)

		if #detectorState.invalidJumpEvents >= settings.InvalidJumpThreshold then
			correctPlayer(
				player,
				detectorState,
				now,
				settings.FlagPoints,
				("%d invalid airborne jumps in %.2fs; latest: %s")
					:format(#detectorState.invalidJumpEvents, settings.AirJumpWindow, invalidReason)
			)
		end
	end

	detectorState.lastHumanoidState = humanoidState
	detectorState.lastVerticalSpeed = verticalSpeed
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
	detectorState.lastGroundedAt = os.clock()
	detectorState.lastVerticalSpeed = nil
	detectorState.lastHumanoidState = nil
	detectorState.climbSupportUntil = 0
	ignoreFor(detectorState, settings.SpawnGraceDuration)
end

function Detector.OnCharacterAdded(player)
	local detectorState = getDetectorState(player)

	detectorState.airStartedAt = nil
	detectorState.lastGroundedAt = os.clock()
	detectorState.lastVerticalSpeed = nil
	detectorState.lastHumanoidState = nil
	detectorState.climbSupportUntil = 0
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
