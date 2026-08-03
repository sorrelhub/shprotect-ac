-- AntiCFrameMovement detector.
-- Catches direct CFrame/PivotTo-style reposition that bypasses velocity-based checks.

local Workspace = game:GetService("Workspace")

local Detector = {}

Detector.Name = "AntiCFrameMovement"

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
		correctionUntil = 0,
		lastFlagAt = 0,
		lastRepeatedFlagAt = 0,
		lastWeakLogAt = 0,
		lastConfirmedLogAt = 0,
		lastKillLogAt = 0,
		lastClearCFrame = nil,
		jumpGraceUntil = 0,
		lastJumpGraceUntil = 0,
		climbGraceUntil = 0,
		lastSuspiciousSupported = nil,
		suspiciousSamples = {},
		pathSamples = {},
		abuseEvents = {},
	})
end

local function trimTimedSamples(samples, now, window)
	while #samples > 0 and (now - samples[1].time) > window do
		table.remove(samples, 1)
	end
end

local function sumSampleDistance(samples)
	local total = 0

	for _, sample in ipairs(samples) do
		total += sample.distance or 0
	end

	return total
end

local function countSamplesByKind(samples, kind)
	local total = 0

	for _, sample in ipairs(samples) do
		if sample.kind == kind then
			total += 1
		end
	end

	return total
end

local function getSampleTimeSpan(samples)
	if #samples < 2 then
		return 0
	end

	return math.max(0, (samples[#samples].time or 0) - (samples[1].time or 0))
end

local function resetSamples(detectorState)
	detectorState.suspiciousSamples = {}
	detectorState.pathSamples = {}
	detectorState.lastSuspiciousSupported = nil
end

local function resetSnapshot(detectorState, root)
	local now = os.clock()

	detectorState.lastPos = root and root.Position or nil
	detectorState.lastCFrame = root and root.CFrame or nil
	detectorState.lastSeenAt = now
end

local function zeroCharacterVelocity(character)
	if not character then
		return
	end

	for _, descendant in ipairs(character:GetDescendants()) do
		if descendant:IsA("BasePart") then
			descendant.AssemblyLinearVelocity = Vector3.zero
			descendant.AssemblyAngularVelocity = Vector3.zero
		end
	end
end

local function ignoreFor(detectorState, duration)
	detectorState.ignoreUntil = math.max(detectorState.ignoreUntil or 0, os.clock() + duration)
	resetSamples(detectorState)
end

local function hasExternalMovementExemption(player, detectorState, now)
	if (detectorState.correctionUntil or 0) > now then
		return false
	end

	return Actions.HasMovementExemption(player)
end

local function getHorizontalVector(vector)
	return Vector3.new(vector.X, 0, vector.Z)
end

local function getGroundSupport(character, root)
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

local function isAllowedClimbMovement(character, humanoid, root, motion)
	if settings.AllowClimbMovement ~= true then
		return false
	end

	if motion.verticalSpeed > (settings.ClimbMaxUpwardVelocity or math.huge) then
		return false
	end

	if motion.actualHorizontalSpeed > (settings.ClimbMaxHorizontalSpeed or math.huge) then
		return false
	end

	if isClimbingState(humanoid) then
		return true
	end

	if not hasWallContact(character, root) then
		return false
	end

	return math.abs(motion.verticalSpeed) >= (settings.ClimbMinVerticalSpeed or 0)
end

local function updateJumpGrace(detectorState, humanoid, supported, verticalSpeed, now)
	if supported then
		detectorState.jumpGraceUntil = 0
		return
	end

	local humanoidState = humanoid:GetState()
	if humanoidState == Enum.HumanoidStateType.Jumping
		or verticalSpeed >= settings.JumpUpwardVelocityMin
	then
		local graceUntil = math.max(
			detectorState.jumpGraceUntil or 0,
			now + settings.NormalJumpGrace
		)
		detectorState.jumpGraceUntil = graceUntil
		detectorState.lastJumpGraceUntil = math.max(detectorState.lastJumpGraceUntil or 0, graceUntil)
	end
end

local function getMotionStats(root, lastPos, deltaTime)
	local currentPos = root.Position
	local delta = currentPos - lastPos
	local horizontalDelta = getHorizontalVector(delta)
	local velocity = root.AssemblyLinearVelocity
	local horizontalVelocity = getHorizontalVector(velocity)
	local horizontalDistance = horizontalDelta.Magnitude
	local actualHorizontalSpeed = horizontalDistance / deltaTime
	local actualDistance = delta.Magnitude
	local expectedHorizontalDistance = horizontalVelocity.Magnitude * deltaTime
	local expectedVerticalDistance = velocity.Y * deltaTime
	local horizontalMismatch = math.max(0, horizontalDistance - expectedHorizontalDistance)
	local verticalMismatch = math.abs(delta.Y - expectedVerticalDistance)
	local mismatchRatio = 0

	if horizontalDistance > 0 then
		mismatchRatio = horizontalMismatch / horizontalDistance
	end

	return {
		currentPos = currentPos,
		delta = delta,
		horizontalDistance = horizontalDistance,
		actualDistance = actualDistance,
		actualHorizontalSpeed = actualHorizontalSpeed,
		expectedHorizontalDistance = expectedHorizontalDistance,
		expectedVerticalDistance = expectedVerticalDistance,
		velocity = velocity,
		horizontalVelocity = horizontalVelocity,
		horizontalVelocitySpeed = horizontalVelocity.Magnitude,
		verticalSpeed = velocity.Y,
		horizontalMismatch = horizontalMismatch,
		verticalMismatch = verticalMismatch,
		mismatchRatio = mismatchRatio,
	}
end

local function isWallHitConfirmed(hit, probeStart, direction, horizontalDistance, toPos)
	if not hit or not hit.Instance then
		return false, 0, 0
	end

	if not Utils.IsWorldObstacle(hit.Instance) then
		return false, 0, 0
	end

	if math.abs(hit.Normal.Y) > settings.WallNormalYMax then
		return false, 0, 0
	end

	local horizontalNormal = Vector3.new(hit.Normal.X, 0, hit.Normal.Z)
	if horizontalNormal.Magnitude <= settings.WallNormalEpsilon then
		return false, 0, 0
	end

	local normal = horizontalNormal.Unit
	if direction:Dot(-normal) < settings.WallApproachDotMin then
		return false, 0, 0
	end

	local hitOffset = Vector3.new(hit.Position.X - probeStart.X, 0, hit.Position.Z - probeStart.Z)
	local horizontalHitDistance = hitOffset:Dot(direction)
	if horizontalHitDistance <= 0 then
		return false, 0, 0
	end

	local overrunDistance = horizontalDistance - horizontalHitDistance
	if (horizontalDistance - horizontalHitDistance) < settings.WallCrossOverrunDistance then
		return false, overrunDistance, 0
	end

	local finalOffset = Vector3.new(toPos.X - hit.Position.X, 0, toPos.Z - hit.Position.Z)
	local finalPlaneDistance = finalOffset:Dot(normal)
	if finalPlaneDistance > -settings.WallCrossPlaneTolerance then
		return false, overrunDistance, finalPlaneDistance
	end

	return true, overrunDistance, finalPlaneDistance
end

local function findWallCross(character, fromPos, toPos)
	local horizontal = Vector3.new(toPos.X - fromPos.X, 0, toPos.Z - fromPos.Z)
	local horizontalDistance = horizontal.Magnitude

	if horizontalDistance < settings.MinPositionDelta then
		return false, nil
	end

	local direction = horizontal.Unit
	local side = Vector3.new(-direction.Z, 0, direction.X)
	local params = Utils.MakeWorldRaycastParams(character)
	local hitCount = 0
	local bestHit = nil
	local centerHit = nil
	local bestOverrun = 0
	local centerOverrun = 0

	for _, heightOffset in ipairs(settings.WallProbeHeights) do
		local fromBase = Vector3.new(fromPos.X, fromPos.Y + heightOffset, fromPos.Z)
		local toBase = Vector3.new(toPos.X, toPos.Y + heightOffset, toPos.Z)

		for _, sideOffset in ipairs(settings.WallProbeSideOffsets) do
			local probeStart = fromBase + side * sideOffset
			local probeEnd = toBase + side * sideOffset
			local hit = Workspace:Raycast(probeStart, probeEnd - probeStart, params)

			local confirmed, overrun = isWallHitConfirmed(hit, probeStart, direction, horizontalDistance, toPos)
			if confirmed then
				hitCount += 1
				bestHit = bestHit or hit
				bestOverrun = math.max(bestOverrun, overrun or 0)

				if math.abs(sideOffset) <= settings.CenterProbeSideOffsetTolerance then
					centerHit = centerHit or hit
					centerOverrun = math.max(centerOverrun, overrun or 0)
				end
			end
		end
	end

	if centerHit or hitCount >= settings.RequiredWallProbeHits then
		return true, centerHit or bestHit, {
			hitCount = hitCount,
			overrun = centerHit and centerOverrun or bestOverrun,
			hadCenterHit = centerHit ~= nil,
		}
	end

	return false, nil
end

local function isNonPhysicalSample(detectorState, supported, motion, now)
	if motion.horizontalDistance < settings.MinPositionDelta then
		return false, "tiny movement"
	end

	local horizontalMismatch = motion.horizontalMismatch >= settings.VelocityMismatchDistance
	local mismatchRatio = motion.mismatchRatio >= settings.VelocityMismatchRatio
	local lowVelocityDriven = motion.horizontalVelocitySpeed <= settings.LowVelocityForCFrame
	local suspiciousHorizontal = motion.actualHorizontalSpeed >= settings.MinSuspiciousHorizontalSpeed
		and horizontalMismatch
		and (mismatchRatio or lowVelocityDriven)

	if supported then
		local tweenLikeGround = motion.actualHorizontalSpeed >= (settings.GroundedTweenMinHorizontalSpeed or 23)
			and motion.horizontalVelocitySpeed <= (settings.GroundedTweenMaxVelocity or settings.LowVelocityForCFrame)
			and motion.horizontalMismatch >= (settings.GroundedTweenMismatchDistance or settings.VelocityMismatchDistance)
			and motion.mismatchRatio >= (settings.GroundedTweenMismatchRatio or settings.VelocityMismatchRatio)

		if tweenLikeGround then
			return true, ("ground tween-like cframe delta %.2f/s, velocity %.2f/s, mismatch %.2f ratio %.2f")
				:format(
					motion.actualHorizontalSpeed,
					motion.horizontalVelocitySpeed,
					motion.horizontalMismatch,
					motion.mismatchRatio
				), "groundedTween"
		end

		local groundedMismatchDistance = settings.GroundedVelocityMismatchDistance
			or settings.VelocityMismatchDistance
		local groundedMismatchRatio = settings.GroundedVelocityMismatchRatio
			or settings.VelocityMismatchRatio
		local groundedLowVelocity = settings.GroundedLowVelocityForCFrame
			or settings.LowVelocityForCFrame
		local groundedMismatch = motion.horizontalMismatch >= groundedMismatchDistance
		local groundedRatio = motion.mismatchRatio >= groundedMismatchRatio
		local groundedLowVelocityDriven = motion.horizontalVelocitySpeed <= groundedLowVelocity
		local suspiciousGround = motion.actualHorizontalSpeed > settings.MaxGroundedHorizontalSpeed
			and groundedMismatch
			and (groundedRatio or groundedLowVelocityDriven)

		if suspiciousGround then
			return true, ("ground cframe delta %.2f/s, velocity %.2f/s, mismatch %.2f")
				:format(motion.actualHorizontalSpeed, motion.horizontalVelocitySpeed, motion.horizontalMismatch),
				"groundedVelocityMismatch"
		end

		return false, "grounded physical movement"
	end

	if now < (detectorState.jumpGraceUntil or 0) then
		return false, "normal jump grace"
	end

	if motion.actualHorizontalSpeed > settings.MaxAirHorizontalSpeed and motion.verticalSpeed > settings.FreefallDownwardSpeed then
		return true, ("air horizontal %.2f/s without normal fall, vertical %.2f")
			:format(motion.actualHorizontalSpeed, motion.verticalSpeed),
			"airVelocityMismatch"
	end

	if suspiciousHorizontal then
		return true, ("air cframe delta %.2f/s, velocity %.2f/s, mismatch %.2f")
			:format(motion.actualHorizontalSpeed, motion.horizontalVelocitySpeed, motion.horizontalMismatch),
			"airVelocityMismatch"
	end

	local verticalCFrame = math.abs(motion.delta.Y) >= settings.MinSuspiciousVerticalDelta
		and motion.verticalMismatch >= settings.VerticalMismatchDistance
		and math.abs(motion.verticalSpeed) <= settings.LowVelocityForCFrame

	if verticalCFrame then
		return true, ("vertical cframe delta %.2f, velocity %.2f, mismatch %.2f")
			:format(motion.delta.Y, motion.verticalSpeed, motion.verticalMismatch),
			"verticalCFrame"
	end

	return false, "air movement matches physics"
end

local function recordSuspiciousSample(detectorState, now, distance, supported, reason, motion, kind)
	if detectorState.lastSuspiciousSupported ~= nil
		and detectorState.lastSuspiciousSupported ~= supported
	then
		resetSamples(detectorState)
	end

	detectorState.lastSuspiciousSupported = supported

	table.insert(detectorState.suspiciousSamples, {
		time = now,
		distance = distance,
		supported = supported,
		reason = reason,
		kind = kind,
		speed = motion and motion.actualHorizontalSpeed or 0,
		velocity = motion and motion.horizontalVelocitySpeed or 0,
		mismatch = motion and motion.horizontalMismatch or 0,
		mismatchRatio = motion and motion.mismatchRatio or 0,
	})
	table.insert(detectorState.pathSamples, {
		time = now,
		distance = distance,
		supported = supported,
	})

	trimTimedSamples(detectorState.suspiciousSamples, now, settings.SuspiciousWindow)
	trimTimedSamples(detectorState.pathSamples, now, settings.PathAccumulationWindow)
end

local function isInJumpGrace(detectorState, now)
	return now < (detectorState.jumpGraceUntil or 0)
		or now < ((detectorState.lastJumpGraceUntil or 0) + (settings.AirbornePostJumpKillBlockDuration or 0))
end

local function isAirborneKillGrade(detectorState, now, motion, suspiciousDistance, pathDistance, sampleCount)
	if settings.AirborneKillBlockDuringJumpGrace ~= false and isInJumpGrace(detectorState, now) then
		return false
	end

	return sampleCount >= (settings.AirborneKillRequiredSamples or settings.RequiredSuspiciousSamples)
		and getSampleTimeSpan(detectorState.suspiciousSamples) >= (settings.AirborneKillMinSuspiciousDuration or 0)
		and motion.actualHorizontalSpeed >= (settings.AirborneKillMinHorizontalSpeed or settings.MaxAirHorizontalSpeed)
		and motion.horizontalMismatch >= (settings.AirborneKillMinMismatchDistance or settings.VelocityMismatchDistance)
		and suspiciousDistance >= (settings.AirborneKillMinSuspiciousDistance or settings.AccumulatedSuspiciousDistance)
		and pathDistance >= (settings.AirborneKillMinPathDistance or settings.MaxAccumulatedPathDistance)
end

local function isConfirmedNonPhysical(detectorState, now, supported, motion)
	trimTimedSamples(detectorState.suspiciousSamples, now, settings.SuspiciousWindow)
	trimTimedSamples(detectorState.pathSamples, now, settings.PathAccumulationWindow)

	local suspiciousDistance = sumSampleDistance(detectorState.suspiciousSamples)
	local pathDistance = sumSampleDistance(detectorState.pathSamples)
	local sampleCount = #detectorState.suspiciousSamples
	local confirmed = false
	local confirmKind = nil
	local killGrade = false

	if supported then
		local tweenSampleCount = countSamplesByKind(detectorState.suspiciousSamples, "groundedTween")
		local tweenRequiredSamples = settings.GroundedTweenRequiredSamples or settings.RequiredSuspiciousSamples
		local tweenDistance = settings.GroundedTweenAccumulatedDistance or settings.AccumulatedSuspiciousDistance
		local tweenPath = settings.GroundedTweenPathDistance or settings.MaxAccumulatedPathDistance
		local requiredSamples = settings.GroundedRequiredSuspiciousSamples
			or settings.RequiredSuspiciousSamples
		local accumulatedDistance = settings.GroundedAccumulatedSuspiciousDistance
			or settings.AccumulatedSuspiciousDistance
		local accumulatedPath = settings.GroundedMaxAccumulatedPathDistance
			or settings.MaxAccumulatedPathDistance

		if tweenSampleCount >= tweenRequiredSamples
			and suspiciousDistance >= tweenDistance
			and pathDistance >= tweenPath
		then
			confirmed = true
			confirmKind = "groundedTweenMovement"
		end

		if sampleCount >= requiredSamples or suspiciousDistance >= accumulatedDistance then
			confirmed = true
			confirmKind = confirmKind or "groundedVelocityMismatch"
		end

		if pathDistance >= accumulatedPath then
			confirmed = true
			confirmKind = confirmKind or "groundedPathAccumulation"
		end

		if confirmed and confirmKind == "groundedTweenMovement" then
			local killRequiredSamples = settings.GroundedTweenKillRequiredSamples or tweenRequiredSamples
			killGrade = settings.KillOnGroundedTweenMovement == true
				and tweenSampleCount >= killRequiredSamples
				and motion.actualHorizontalSpeed >= settings.GroundedTweenKillMinHorizontalSpeed
				and motion.horizontalMismatch >= settings.GroundedTweenKillMinMismatchDistance
				and suspiciousDistance >= settings.GroundedTweenKillMinSuspiciousDistance
				and pathDistance >= settings.GroundedTweenKillMinPathDistance
		elseif confirmed and settings.KillOnGroundedVelocityMismatch == true then
			local killRequiredSamples = settings.GroundedKillRequiredSamples or requiredSamples
			killGrade = sampleCount >= killRequiredSamples
				and motion.actualHorizontalSpeed >= settings.GroundedKillMinHorizontalSpeed
				and motion.horizontalMismatch >= settings.GroundedKillMinMismatchDistance
				and suspiciousDistance >= settings.GroundedKillMinSuspiciousDistance
				and pathDistance >= settings.GroundedKillMinPathDistance
		end
	else
		if sampleCount >= settings.RequiredSuspiciousSamples then
			confirmed = true
			confirmKind = "velocityMismatch"
		end

		if suspiciousDistance >= settings.AccumulatedSuspiciousDistance then
			confirmed = true
			confirmKind = "velocityMismatch"
		end

		if pathDistance >= settings.MaxAccumulatedPathDistance then
			confirmed = true
			confirmKind = "pathAccumulation"
		end

		killGrade = confirmed
			and isAirborneKillGrade(detectorState, now, motion, suspiciousDistance, pathDistance, sampleCount)
	end

	return confirmed, suspiciousDistance, pathDistance, confirmKind, killGrade, sampleCount
end

local function isWallCrossKillGrade(motion, wallInfo)
	wallInfo = wallInfo or {}

	if motion.horizontalDistance < (settings.WallCrossKillMinDelta or settings.MinPositionDelta) then
		return false
	end

	if (wallInfo.overrun or 0) < (settings.WallCrossKillMinOverrun or settings.WallCrossOverrunDistance) then
		return false
	end

	if (wallInfo.hitCount or 0) < (settings.WallCrossKillMinProbeHits or settings.RequiredWallProbeHits) then
		return false
	end

	return true
end

local function recordAbuse(player, detectorState, now, reason)
	table.insert(detectorState.abuseEvents, {
		time = now,
		distance = 0,
	})
	trimTimedSamples(detectorState.abuseEvents, now, settings.RepeatedAbuseWindow)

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
		("AntiCFrameMovement: repeated non-physical movement (%s)"):format(reason)
	)
end

local function shouldKillConfirmed(confirmKind)
	if settings.KillOnConfirmedExploit ~= true then
		return false
	end

	if settings.KillRequiresConfirmedState ~= true then
		return true
	end

	if confirmKind == "wallCross" then
		return settings.KillOnWallCross == true
	end

	if confirmKind == "velocityMismatch" then
		return settings.KillOnConfirmedVelocityMismatch == true
	end

	if confirmKind == "pathAccumulation" then
		return settings.KillOnAccumulatedPath == true
	end

	if confirmKind == "groundedVelocityMismatch"
		or confirmKind == "groundedPathAccumulation"
	then
		return settings.KillOnGroundedVelocityMismatch == true
	end

	if confirmKind == "groundedTweenMovement" then
		return settings.KillOnGroundedTweenMovement == true
	end

	return false
end

local function logDecision(player, detectorState, classification, reason, supported, motion, suspiciousDistance, pathDistance, sampleCount)
	if classification == "weak suspicious" and settings.DebugLogWeakSamples ~= true then
		return
	end

	local now = os.clock()
	local cooldown = settings.ConfirmedLogCooldown or 0.5
	local key = "lastConfirmedLogAt"

	if classification == "weak suspicious" then
		cooldown = settings.WeakLogCooldown or 2
		key = "lastWeakLogAt"
	elseif classification == "instant kill" then
		key = "lastKillLogAt"
	end

	if (now - (detectorState[key] or 0)) < cooldown then
		return
	end

	detectorState[key] = now

	local movementState = supported and "grounded" or "airborne"
	local delta = motion and motion.actualDistance or 0
	local expected = motion and motion.expectedHorizontalDistance or 0
	local mismatch = motion and motion.horizontalMismatch or 0
	local mismatchRatio = motion and motion.mismatchRatio or 0

	warn(("[AntiCheat] AntiCFrameMovement %s for %s: %s; state=%s; delta=%.2f; expectedVelocityDelta=%.2f; mismatch=%.2f (ratio %.2f); suspicious=%.2f; path=%.2f; samples=%s")
		:format(
			classification,
			player.Name,
			reason,
			movementState,
			delta,
			expected,
			mismatch,
			mismatchRatio,
			suspiciousDistance or 0,
			pathDistance or 0,
			tostring(sampleCount or 0)
		))
end

local function killPlayer(player, reason)
	local character, humanoid = Utils.GetCharacterParts(player)
	if not character or not humanoid then
		return false
	end

	if settings.ZeroVelocityBeforeKill ~= false then
		zeroCharacterVelocity(character)
	end

	humanoid.Health = 0
	pcall(function()
		humanoid:ChangeState(Enum.HumanoidStateType.Dead)
	end)

	if settings.ZeroVelocityBeforeKill ~= false then
		zeroCharacterVelocity(character)
	end

	warn(("[AntiCheat] %s killed by AntiCFrameMovement: %s")
		:format(player.Name, reason))

	return true
end

local function correctPlayer(player, detectorState, root, now, points, reason, confirmKind, killGrade)
	Actions.BlockSafePositionSave(player, settings.SafeSaveBlockDuration, "AntiCFrameMovement: " .. reason)
	recordAbuse(player, detectorState, now, reason)

	if (now - (detectorState.lastFlagAt or 0)) >= settings.FlagCooldown then
		detectorState.lastFlagAt = now
		Actions.FlagPlayer(player, points, ("AntiCFrameMovement: %s"):format(reason))
	end

	if killGrade and shouldKillConfirmed(confirmKind) and killPlayer(player, reason) then
		resetSamples(detectorState)
		resetSnapshot(detectorState, root)
		return
	end

	detectorState.correctionUntil = math.max(
		detectorState.correctionUntil or 0,
		now + settings.CorrectionExemptionDuration
	)

	Actions.ForceMovementCorrection(player, {
		Reason = "AntiCFrameMovement: " .. reason,
		Rollback = settings.RollbackOnDetect,
		ZeroVelocity = settings.ZeroVelocityOnDetect,
		ExemptionDuration = settings.CorrectionExemptionDuration,
		ServerOwnershipDuration = settings.ServerOwnershipDuration,
		DownwardVelocity = settings.DownwardCorrectionVelocity,
		SafeSaveBlockDuration = settings.SafeSaveBlockDuration,
		FallbackCFrame = detectorState.lastClearCFrame,
	})

	resetSamples(detectorState)
	resetSnapshot(detectorState, root)
end

local function updatePlayer(player)
	local detectorState = getDetectorState(player)
	local valid, character, humanoid, root = Utils.IsValidForMovementChecks(player)

	if not valid then
		detectorState.lastPos = nil
		detectorState.lastCFrame = nil
		detectorState.lastSeenAt = 0
		ignoreFor(detectorState, settings.MissingCharacterGraceDuration)
		return
	end

	local now = os.clock()

	if (detectorState.ignoreUntil or 0) > now or hasExternalMovementExemption(player, detectorState, now) then
		resetSnapshot(detectorState, root)
		return
	end

	if (detectorState.correctionUntil or 0) > now then
		Actions.BlockSafePositionSave(player, settings.SafeSaveBlockDuration, "AntiCFrameMovement correction")
		return
	end

	local lastPos = detectorState.lastPos
	local lastSeenAt = detectorState.lastSeenAt
	if not lastPos or not lastSeenAt or lastSeenAt <= 0 then
		resetSnapshot(detectorState, root)
		Actions.SaveSafePosition(player, root.CFrame, settings.SafeSaveInterval)
		return
	end

	local deltaTime = now - lastSeenAt
	if deltaTime < settings.MinSampleDeltaTime then
		return
	end

	if deltaTime > settings.MaxSampleDeltaTime then
		resetSamples(detectorState)
		resetSnapshot(detectorState, root)
		return
	end

	local motion = getMotionStats(root, lastPos, deltaTime)
	local supported = getGroundSupport(character, root)

	if isAllowedClimbMovement(character, humanoid, root, motion) then
		detectorState.climbGraceUntil = math.max(
			detectorState.climbGraceUntil or 0,
			now + (settings.ClimbGraceDuration or 0.5)
		)
		resetSamples(detectorState)
		resetSnapshot(detectorState, root)
		return
	end

	if now < (detectorState.climbGraceUntil or 0) then
		resetSamples(detectorState)
		resetSnapshot(detectorState, root)
		return
	end

	updateJumpGrace(detectorState, humanoid, supported, motion.verticalSpeed, now)

	local wallCrossed, wallHit, wallInfo = findWallCross(character, lastPos, motion.currentPos)
	if wallCrossed then
		local killGrade = isWallCrossKillGrade(motion, wallInfo)
		local reason = ("non-physical wall-cross through %s, delta %.2f studs, overrun %.2f, probes %s")
			:format(
				Utils.SafeGetFullName(wallHit.Instance),
				motion.horizontalDistance,
				(wallInfo and wallInfo.overrun) or 0,
				tostring((wallInfo and wallInfo.hitCount) or 0)
			)
		logDecision(player, detectorState, killGrade and "instant kill" or "confirmed exploit", reason, supported, motion, 0, 0, 0)
		correctPlayer(player, detectorState, root, now, settings.WallCrossFlagPoints, reason, "wallCross", killGrade)
		return
	end

	local suspicious, sampleReason, sampleKind = isNonPhysicalSample(detectorState, supported, motion, now)
	if suspicious then
		recordSuspiciousSample(detectorState, now, motion.actualDistance, supported, sampleReason, motion, sampleKind)
		Actions.BlockSafePositionSave(player, settings.SafeSaveBlockDuration, "AntiCFrameMovement suspicious sample")

		local confirmed, suspiciousDistance, pathDistance, confirmKind, killGrade, sampleCount =
			isConfirmedNonPhysical(detectorState, now, supported, motion)
		if confirmed then
			local reason = ("%s, suspicious %.2f studs, path %.2f studs")
				:format(sampleReason, suspiciousDistance, pathDistance)
			logDecision(
				player,
				detectorState,
				killGrade and "instant kill" or "confirmed exploit",
				reason,
				supported,
				motion,
				suspiciousDistance,
				pathDistance,
				sampleCount
			)
			correctPlayer(player, detectorState, root, now, settings.FlagPoints, reason, confirmKind, killGrade)
			return
		end

		logDecision(
			player,
			detectorState,
			"weak suspicious",
			sampleReason,
			supported,
			motion,
			suspiciousDistance,
			pathDistance,
			sampleCount
		)
	else
		resetSamples(detectorState)
		if supported and Actions.SaveSafePosition(player, root.CFrame, settings.SafeSaveInterval) then
			detectorState.lastClearCFrame = root.CFrame
		end
	end

	resetSnapshot(detectorState, root)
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
	detectorState.lastClearCFrame = nil
	detectorState.jumpGraceUntil = 0
	detectorState.lastJumpGraceUntil = 0
	detectorState.climbGraceUntil = 0
	ignoreFor(detectorState, settings.SpawnGraceDuration)
end

function Detector.OnCharacterAdded(player)
	local detectorState = getDetectorState(player)

	detectorState.lastPos = nil
	detectorState.lastCFrame = nil
	detectorState.lastSeenAt = 0
	detectorState.lastClearCFrame = nil
	detectorState.jumpGraceUntil = 0
	detectorState.lastJumpGraceUntil = 0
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
