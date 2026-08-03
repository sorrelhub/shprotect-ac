-- AntiNoclip detector.
-- Adapted from the existing root AntiNoclip.luau without changing its detection model.

local Workspace = game:GetService("Workspace")

local Detector = {}

Detector.Name = "AntiNoclip"

local Config = nil
local State = nil
local Actions = nil
local Utils = nil
local settings = nil

local function getDetectorState(player)
	return State.GetDetectorState(player, Detector.Name, {
		insideWallSince = nil,
		insideWallPart = nil,
		insideWallMaxPenetration = 0,
		slowPenetrationStartedAt = nil,
		slowPenetrationAccumulated = 0,
		lastCorrectionAt = 0,
		lastHugeDeltaFlagAt = 0,
		lastHugeDeltaLogAt = 0,
		lastClearCFrame = nil,
	})
end

local function clearInsideWallState(state)
	state.insideWallSince = nil
	state.insideWallPart = nil
	state.insideWallMaxPenetration = 0
	state.slowPenetrationStartedAt = nil
	state.slowPenetrationAccumulated = 0
end

local function shouldIgnore(player)
	return Actions.HasMovementExemption(player)
end

local function saveSafePosition(player, root)
	Actions.SaveSafePosition(player, root.CFrame, settings.SafeSaveInterval)
end

local function isWallHitConfirmed(hit, direction, horizontalDistance, toPos)
	if not hit or not hit.Instance then
		return false
	end

	if not Utils.IsWorldObstacle(hit.Instance) then
		return false
	end

	if math.abs(hit.Normal.Y) > settings.WallNormalYMax then
		return false
	end

	local horizontalNormal = Vector3.new(hit.Normal.X, 0, hit.Normal.Z)
	if horizontalNormal.Magnitude <= settings.WallNormalEpsilon then
		return false
	end

	local normal = horizontalNormal.Unit
	local approachDot = direction:Dot(-normal)
	if approachDot < settings.WallApproachDotMin then
		return false
	end

	local hitDistance = hit.Distance or horizontalDistance
	local overrunDistance = horizontalDistance - hitDistance
	if overrunDistance < settings.WallCrossOverrunDistance then
		return false
	end

	local finalOffset = Vector3.new(toPos.X - hit.Position.X, 0, toPos.Z - hit.Position.Z)
	local finalPlaneDistance = finalOffset:Dot(normal)
	if finalPlaneDistance > -settings.WallCrossPlaneTolerance then
		return false
	end

	return true
end

local function findConfirmedWallHit(params, fromPos, toPos, direction, horizontalDistance)
	local horizontal = Vector3.new(toPos.X - fromPos.X, 0, toPos.Z - fromPos.Z)
	local side = Vector3.new(-direction.Z, 0, direction.X)
	local hitCount = 0
	local bestHit = nil
	local centerHit = nil

	for _, heightOffset in ipairs(settings.ProbeHeights) do
		local baseStart = Vector3.new(fromPos.X, fromPos.Y + heightOffset, fromPos.Z)

		for _, sideOffset in ipairs(settings.ProbeSideOffsets) do
			local hit = Workspace:Raycast(baseStart + side * sideOffset, horizontal, params)
			if isWallHitConfirmed(hit, direction, horizontalDistance, toPos) then
				hitCount += 1
				bestHit = bestHit or hit

				if math.abs(sideOffset) <= settings.CenterProbeSideOffsetTolerance then
					centerHit = centerHit or hit
				end
			end
		end
	end

	if centerHit then
		return true, centerHit or bestHit, hitCount
	end

	if settings.RequireCenterProbeForWallCross ~= false then
		return false, nil, hitCount
	end

	if hitCount >= settings.RequiredWallProbeHits then
		return true, bestHit, hitCount
	end

	return false, nil, hitCount
end

local function movementCrossedWall(character, fromPos, toPos)
	local horizontal = Vector3.new(toPos.X - fromPos.X, 0, toPos.Z - fromPos.Z)
	local horizontalDistance = horizontal.Magnitude

	if horizontalDistance <= settings.MinHorizontalMoveDistance then
		return false
	end

	local direction = horizontal.Unit
	local params = Utils.MakeWorldRaycastParams(character)

	local confirmed, confirmedHit = findConfirmedWallHit(params, fromPos, toPos, direction, horizontalDistance)
	if not confirmed then
		return false
	end

	return true, confirmedHit
end

local function getPointPenetrationInfo(part, worldPoint)
	local localPoint = part.CFrame:PointToObjectSpace(worldPoint)
	local halfSize = part.Size * 0.5

	local xDepth = halfSize.X - math.abs(localPoint.X)
	local yDepth = halfSize.Y - math.abs(localPoint.Y)
	local zDepth = halfSize.Z - math.abs(localPoint.Z)

	if xDepth <= 0 or yDepth <= 0 or zDepth <= 0 then
		return 0, nil
	end

	local localNormal = Vector3.new(localPoint.X >= 0 and 1 or -1, 0, 0)
	local penetration = xDepth

	if yDepth < penetration then
		penetration = yDepth
		localNormal = Vector3.new(0, localPoint.Y >= 0 and 1 or -1, 0)
	end

	if zDepth < penetration then
		penetration = zDepth
		localNormal = Vector3.new(0, 0, localPoint.Z >= 0 and 1 or -1)
	end

	return penetration, part.CFrame:VectorToWorldSpace(localNormal)
end

local function getMaxPenetration(part, root)
	local basePoint = root.Position + Vector3.new(0, settings.InsideCheckHeightOffset, 0)
	local halfHeight = settings.InsideSampleHalfHeight
	local maxPenetration = 0
	local bestNormal = nil

	local function sample(point)
		local penetration, normal = getPointPenetrationInfo(part, point)
		if penetration > maxPenetration then
			maxPenetration = penetration
			bestNormal = normal
		end
	end

	sample(basePoint)
	sample(basePoint + Vector3.new(0, halfHeight, 0))
	sample(basePoint - Vector3.new(0, halfHeight, 0))

	return maxPenetration, bestNormal
end

local function findInsideWall(character, root)
	local params = Utils.MakeWorldOverlapParams(character, settings.InsideMaxParts)
	local checkCFrame = root.CFrame + Vector3.new(0, settings.InsideCheckHeightOffset, 0)
	local parts = Workspace:GetPartBoundsInBox(checkCFrame, settings.InsideBoxSize, params)
	local bestPart = nil
	local bestPenetration = 0
	local bestNormal = nil

	for _, part in ipairs(parts) do
		if Utils.IsWorldObstacle(part) then
			local penetration, normal = getMaxPenetration(part, root)
			if penetration > bestPenetration then
				bestPart = part
				bestPenetration = penetration
				bestNormal = normal
			end
		end
	end

	if bestPart and bestPenetration >= settings.InsidePenetrationTolerance then
		return true, bestPart, bestPenetration, bestNormal
	end

	return false, nil, 0
end

local function getHorizontalApproachDot(fromPos, toPos, normal)
	if not normal then
		return 0
	end

	local horizontalMove = Vector3.new(toPos.X - fromPos.X, 0, toPos.Z - fromPos.Z)
	local horizontalNormal = Vector3.new(normal.X, 0, normal.Z)

	if horizontalMove.Magnitude <= settings.MinHorizontalMoveDistance
		or horizontalNormal.Magnitude <= settings.WallNormalEpsilon
	then
		return 0
	end

	return horizontalMove.Unit:Dot(-horizontalNormal.Unit)
end

local function isContactOnlyPenetration(penetration, airborne, approachDot)
	if airborne and penetration <= settings.AirborneContactOnlyPenetration then
		return true
	end

	return penetration <= settings.SideContactPenetrationTolerance
		and approachDot < settings.InsideApproachDotMin
end

local function isAirborneCharacter(humanoid, root)
	local humanoidState = humanoid:GetState()
	if humanoidState == Enum.HumanoidStateType.Jumping
		or humanoidState == Enum.HumanoidStateType.Freefall
		or humanoidState == Enum.HumanoidStateType.FallingDown
	then
		return true
	end

	return math.abs(root.AssemblyLinearVelocity.Y) > 4
end

local function shouldFlagInsideWall(state, insidePart, penetration, airborne)
	local now = os.clock()
	local persistenceTime = settings.InsidePersistenceTime
	local immediatePenetration = settings.InsideImmediatePenetration
	local persistentPenetration = settings.InsidePersistentPenetration
	local slowAccumulation = settings.SlowPenetrationAccumulation

	if airborne then
		persistenceTime = settings.AirborneInsidePersistenceTime
		immediatePenetration = settings.AirborneInsideImmediatePenetration
		persistentPenetration = settings.AirborneInsidePersistentPenetration
		slowAccumulation = settings.AirborneSlowPenetrationAccumulation
	end

	if not state.slowPenetrationStartedAt
		or (now - state.slowPenetrationStartedAt) > settings.SlowPenetrationWindow
	then
		state.slowPenetrationStartedAt = now
		state.slowPenetrationAccumulated = 0
	end

	state.slowPenetrationAccumulated += math.max(0, penetration - settings.InsidePenetrationTolerance)

	if state.insideWallPart ~= insidePart then
		state.insideWallPart = insidePart
		state.insideWallSince = now
		state.insideWallMaxPenetration = penetration
	else
		state.insideWallMaxPenetration = math.max(state.insideWallMaxPenetration or 0, penetration)
	end

	local insideDuration = now - (state.insideWallSince or now)
	if penetration >= immediatePenetration then
		return true
	end

	if insideDuration >= persistenceTime
		and (state.insideWallMaxPenetration or 0) >= persistentPenetration
	then
		return true
	end

	return state.slowPenetrationAccumulated >= slowAccumulation
end

local function zeroCharacterVelocity(character)
	for _, descendant in ipairs(character:GetDescendants()) do
		if descendant:IsA("BasePart") then
			descendant.AssemblyLinearVelocity = Vector3.zero
			descendant.AssemblyAngularVelocity = Vector3.zero
		end
	end
end

local function holdServerOwnership(root)
	local duration = settings.ServerOwnershipDuration or 0
	if duration <= 0 or not root or not root:IsA("BasePart") then
		return
	end

	pcall(function()
		root:SetNetworkOwner(nil)
	end)

	task.delay(duration, function()
		if root and root.Parent then
			pcall(function()
				root:SetNetworkOwnershipAuto()
			end)
		end
	end)
end

local function applyCorrectionGrace(player, state, root)
	state.lastCorrectionAt = os.clock()
	holdServerOwnership(root)
	Actions.IgnoreMovement(
		player,
		settings.CorrectionExemptionDuration or Config.Actions.SetBackExemptionDuration,
		Config.Actions.SetBackTag
	)
end

local function setBackToSafe(player, character, root)
	local state = getDetectorState(player)

	zeroCharacterVelocity(character)
	local restored = Actions.SetBackToLastSafePosition(player)

	if restored then
		state.lastPos = root.Position
	elseif Utils.IsFiniteCFrame(state.lastClearCFrame) then
		character:PivotTo(state.lastClearCFrame)
		state.lastPos = state.lastClearCFrame.Position
		State.SetMovementSnapshot(player, state.lastClearCFrame.Position, state.lastClearCFrame)
	end

	zeroCharacterVelocity(character)
	applyCorrectionGrace(player, state, root)
end

local function setBackFromHit(player, character, root, hit, fromPos, toPos)
	local state = getDetectorState(player)

	local horizontal = Vector3.new(toPos.X - fromPos.X, 0, toPos.Z - fromPos.Z)
	if horizontal.Magnitude <= settings.MinCorrectionMoveDistance then
		setBackToSafe(player, character, root)
		return
	end

	local dir = horizontal.Unit
	local correctedPos = hit.Position - dir * settings.WallBuffer
	local finalPos = Vector3.new(correctedPos.X, fromPos.Y, correctedPos.Z)
	local look = root.CFrame.LookVector

	zeroCharacterVelocity(character)

	character:PivotTo(CFrame.lookAt(finalPos, finalPos + look))
	state.lastPos = finalPos
	State.SetMovementSnapshot(player, finalPos, root.CFrame)

	zeroCharacterVelocity(character)
	applyCorrectionGrace(player, state, root)
end

local function flagPlayer(player, reason)
	Actions.FlagPlayer(player, settings.FlagPoints, ("AntiNoclip: %s"):format(reason))
end

local function routeHugeNonWallDelta(player, state, moveDistance)
	Actions.BlockSafePositionSave(
		player,
		settings.HugeDeltaSafeSaveBlockDuration or settings.CorrectionExemptionDuration or 0.25,
		"AntiNoclip huge non-wall delta routed to AntiCFrameMovement"
	)

	local now = os.clock()
	local cooldown = settings.HugeDeltaLogCooldown or settings.HugeDeltaFlagCooldown or 1
	if (now - (state.lastHugeDeltaLogAt or 0)) >= cooldown then
		state.lastHugeDeltaLogAt = now
		warn(("[AntiCheat] AntiNoclip routed huge non-wall delta for %s to AntiCFrameMovement: %.2f studs")
			:format(player.Name, moveDistance))
	end
end

local function flagHugeDeltaWithCooldown(player, state, moveDistance)
	local now = os.clock()
	local cooldown = settings.HugeDeltaFlagCooldown or 1
	if (now - (state.lastHugeDeltaFlagAt or 0)) < cooldown then
		return false
	end

	state.lastHugeDeltaFlagAt = now
	flagPlayer(player, ("Huge position delta: %.2f"):format(moveDistance))
	return true
end

local function updatePlayer(player)
	local state = getDetectorState(player)
	local character, humanoid, root = Utils.GetCharacterParts(player)

	if not humanoid or not root then
		return
	end

	if not Utils.IsAlive(humanoid) then
		return
	end

	local currentPos = root.Position

	if shouldIgnore(player) then
		state.lastPos = currentPos

		local insideWall = findInsideWall(character, root)
		if not insideWall then
			clearInsideWallState(state)
			state.lastClearCFrame = root.CFrame
			saveSafePosition(player, root)
		else
			clearInsideWallState(state)
		end

		return
	end

	local lastPos = state.lastPos
	if not lastPos then
		state.lastPos = currentPos

		local insideWall = findInsideWall(character, root)
		if not insideWall then
			clearInsideWallState(state)
			state.lastClearCFrame = root.CFrame
			saveSafePosition(player, root)
		end

		return
	end

	local moveDistance = (currentPos - lastPos).Magnitude

	if moveDistance > settings.MaxStepDistance then
		local crossedWall, hit = movementCrossedWall(character, lastPos, currentPos)
		if crossedWall then
			flagPlayer(player, "Moved through wall: " .. Utils.SafeGetFullName(hit.Instance))
			setBackFromHit(player, character, root, hit, lastPos, currentPos)
			return
		end

		if settings.HugeDeltaRouteToCFrame ~= false then
			routeHugeNonWallDelta(player, state, moveDistance)
			clearInsideWallState(state)
			state.lastPos = currentPos
			return
		end

		flagHugeDeltaWithCooldown(player, state, moveDistance)
		setBackToSafe(player, character, root)
		return
	end

	local crossedWall, hit = movementCrossedWall(character, lastPos, currentPos)
	if crossedWall then
		flagPlayer(player, "Moved through wall: " .. Utils.SafeGetFullName(hit.Instance))
		setBackFromHit(player, character, root, hit, lastPos, currentPos)
		return
	end

	local insideWall, insidePart, penetration, insideNormal = findInsideWall(character, root)
	if insideWall then
		local airborne = isAirborneCharacter(humanoid, root)
		local approachDot = getHorizontalApproachDot(lastPos, currentPos, insideNormal)

		if isContactOnlyPenetration(penetration, airborne, approachDot) then
			clearInsideWallState(state)
			state.lastPos = currentPos
			return
		end

		if shouldFlagInsideWall(state, insidePart, penetration, airborne) then
			flagPlayer(player, ("Inside solid part: %s (penetration %.2f)")
				:format(Utils.SafeGetFullName(insidePart), penetration))
			setBackToSafe(player, character, root)
		else
			state.lastPos = currentPos
		end

		return
	end

	clearInsideWallState(state)
	state.lastPos = currentPos
	state.lastClearCFrame = root.CFrame
	saveSafePosition(player, root)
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
	local state = getDetectorState(player)

	state.lastPos = nil
	state.lastClearCFrame = nil
	state.lastHugeDeltaFlagAt = 0
	state.lastHugeDeltaLogAt = 0
	clearInsideWallState(state)
end

function Detector.OnCharacterAdded(player)
	local state = getDetectorState(player)

	state.lastPos = nil
	state.lastClearCFrame = nil
	state.lastHugeDeltaFlagAt = 0
	state.lastHugeDeltaLogAt = 0
	Actions.IgnoreMovement(player, settings.StartupExemptionDuration, Config.Exemptions.Tags.Movement)
	clearInsideWallState(state)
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
