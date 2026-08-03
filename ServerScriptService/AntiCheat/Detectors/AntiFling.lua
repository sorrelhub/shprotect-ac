-- AntiFling detector.
-- Stops server-observed fling behavior and stabilizes victims without trusting the client.

local PhysicsService = game:GetService("PhysicsService")
local Workspace = game:GetService("Workspace")

local Detector = {}

Detector.Name = "AntiFling"

local Config = nil
local State = nil
local Actions = nil
local Utils = nil
local settings = nil

local collisionGroupReady = false
local collisionGroupName = nil

local function getDetectorState(player)
	return State.GetDetectorState(player, Detector.Name, {
		lastSeenAt = 0,
		lastVelocity = nil,
		ignoreUntil = 0,
		lastFlagAt = 0,
		lastRepeatedFlagAt = 0,
		lastVictimCorrectionAt = 0,
		abuseEvents = {},
		collisionConnection = nil,
	})
end

local function ignoreFor(detectorState, duration)
	detectorState.ignoreUntil = math.max(detectorState.ignoreUntil or 0, os.clock() + duration)
end

local function resetSample(detectorState, root)
	detectorState.lastVelocity = root and root.AssemblyLinearVelocity or nil
	detectorState.lastSeenAt = os.clock()
end

local function shouldIgnore(player, detectorState)
	if Actions.HasMovementExemption(player) then
		return true
	end

	return (detectorState.ignoreUntil or 0) > os.clock()
end

local function setupCollisionGroup()
	if not settings.CharacterNoCollisionEnabled then
		return false
	end

	if collisionGroupReady then
		return true
	end

	collisionGroupName = settings.CharacterCollisionGroupName or "AntiCheatCharacters"

	pcall(function()
		PhysicsService:RegisterCollisionGroup(collisionGroupName)
	end)

	local ok = pcall(function()
		PhysicsService:CollisionGroupSetCollidable(collisionGroupName, collisionGroupName, false)
	end)

	collisionGroupReady = ok
	return ok
end

local function setCharacterPartCollisionGroup(part)
	if not settings.CharacterNoCollisionEnabled or not collisionGroupReady then
		return
	end

	if not part:IsA("BasePart") then
		return
	end

	pcall(function()
		part.CollisionGroup = collisionGroupName
	end)
end

local function disconnectCollisionConnection(detectorState)
	local connection = detectorState.collisionConnection
	if connection then
		connection:Disconnect()
		detectorState.collisionConnection = nil
	end
end

local function applyCharacterCollisionProtection(player, character)
	if not settings.CharacterNoCollisionEnabled or not setupCollisionGroup() then
		return
	end

	local detectorState = getDetectorState(player)
	disconnectCollisionConnection(detectorState)

	for _, descendant in ipairs(character:GetDescendants()) do
		setCharacterPartCollisionGroup(descendant)
	end

	detectorState.collisionConnection = character.DescendantAdded:Connect(function(descendant)
		setCharacterPartCollisionGroup(descendant)
	end)
end

local function isDangerousBodyMover(instance)
	for _, className in ipairs(settings.DangerousBodyMoverClasses or {}) do
		if instance:IsA(className) then
			return true
		end
	end

	return false
end

local function removeDangerousBodyMovers(character, canRemove)
	if not settings.RemoveDangerousBodyMovers then
		return 0
	end

	local removed = 0
	for _, descendant in ipairs(character:GetDescendants()) do
		if isDangerousBodyMover(descendant) then
			removed += 1

			if canRemove then
				pcall(function()
					descendant:Destroy()
				end)
			end
		end
	end

	return removed
end

local function getHorizontalSpeed(velocity)
	return Vector3.new(velocity.X, 0, velocity.Z).Magnitude
end

local function getCharacterMotion(character, root)
	local rootLinearVelocity = root.AssemblyLinearVelocity
	local maxLinearSpeed = rootLinearVelocity.Magnitude
	local maxAngularSpeed = root.AssemblyAngularVelocity.Magnitude

	for _, descendant in ipairs(character:GetDescendants()) do
		if descendant:IsA("BasePart") then
			maxLinearSpeed = math.max(maxLinearSpeed, descendant.AssemblyLinearVelocity.Magnitude)
			maxAngularSpeed = math.max(maxAngularSpeed, descendant.AssemblyAngularVelocity.Magnitude)
		end
	end

	return {
		rootLinearVelocity = rootLinearVelocity,
		linearSpeed = maxLinearSpeed,
		angularSpeed = maxAngularSpeed,
		horizontalSpeed = getHorizontalSpeed(rootLinearVelocity),
		verticalSpeed = rootLinearVelocity.Y,
	}
end

local function hasGroundSupport(character, root)
	local params = Utils.MakeRaycastParams(character)
	local hit = Workspace:Raycast(
		root.Position,
		Vector3.new(0, -settings.SourceGroundProbeDistance, 0),
		params
	)

	return hit ~= nil and Utils.IsSolidPart(hit.Instance)
end

local function isSourceLikeLinearMotion(character, humanoid, root, motion)
	local linearSpeed = math.max(motion.linearSpeed, 0.001)
	local horizontalRatio = motion.horizontalSpeed / linearSpeed
	if horizontalRatio < settings.SourceHorizontalDominanceRatio then
		return false
	end

	if math.abs(motion.verticalSpeed) >= settings.VictimVerticalLaunchSpeed then
		return false
	end

	if hasGroundSupport(character, root) then
		return true
	end

	local humanoidState = humanoid:GetState()
	return humanoidState == Enum.HumanoidStateType.Running
		or humanoidState == Enum.HumanoidStateType.RunningNoPhysics
		or humanoidState == Enum.HumanoidStateType.Landed
end

local function getImpulseDelta(detectorState, motion, now)
	local lastVelocity = detectorState.lastVelocity
	local lastSeenAt = detectorState.lastSeenAt

	if not lastVelocity or not lastSeenAt or lastSeenAt <= 0 then
		return 0
	end

	if now <= lastSeenAt then
		return 0
	end

	return (motion.rootLinearVelocity - lastVelocity).Magnitude
end

local function trimAbuseEvents(events, now)
	while #events > 0 and (now - events[1]) > settings.RepeatedAbuseWindow do
		table.remove(events, 1)
	end
end

local function recordSourceAbuse(player, detectorState, now, reason)
	detectorState.abuseEvents = detectorState.abuseEvents or {}
	table.insert(detectorState.abuseEvents, now)
	trimAbuseEvents(detectorState.abuseEvents, now)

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
		("AntiFling: repeated source fling behavior (%s)"):format(reason)
	)
end

local function zeroCharacterVelocity(character)
	if not settings.ZeroVelocityOnDetect then
		return
	end

	for _, descendant in ipairs(character:GetDescendants()) do
		if descendant:IsA("BasePart") then
			descendant.AssemblyLinearVelocity = Vector3.zero
			descendant.AssemblyAngularVelocity = Vector3.zero
		end
	end
end

local function applyCorrection(player, detectorState, character)
	zeroCharacterVelocity(character)

	if settings.RollbackOnDetect then
		Actions.SetBackToLastSafePosition(player)
	end

	local currentCharacter = Utils.GetCharacter(player)
	if currentCharacter then
		zeroCharacterVelocity(currentCharacter)
	end

	local correctionGrace = settings.PostCorrectionExemptionDuration or 0
	if correctionGrace > 0 then
		Actions.IgnoreMovement(player, correctionGrace, Config.Exemptions.Tags.Movement)
		ignoreFor(detectorState, correctionGrace)
	end
end

local function flagSourceFling(player, detectorState, character, now, points, reason)
	recordSourceAbuse(player, detectorState, now, reason)

	if (now - (detectorState.lastFlagAt or 0)) >= settings.FlagCooldown then
		detectorState.lastFlagAt = now
		Actions.FlagPlayer(player, points, reason)
	end

	applyCorrection(player, detectorState, character)
end

local function correctVictimLaunch(player, detectorState, character, now)
	if (now - (detectorState.lastVictimCorrectionAt or 0)) < settings.VictimCorrectionCooldown then
		return
	end

	detectorState.lastVictimCorrectionAt = now
	applyCorrection(player, detectorState, character)
end

local function getSourceFlingReason(character, humanoid, root, motion, bodyMoverCount, impulseDelta)
	if bodyMoverCount > 0 then
		return settings.ExtremeFlagPoints, ("AntiFling: removed %d dangerous body mover(s)"):format(bodyMoverCount)
	end

	if motion.angularSpeed >= settings.ExtremeAngularVelocity then
		return settings.ExtremeFlagPoints,
			("AntiFling: extreme angular velocity %.2f"):format(motion.angularSpeed)
	end

	if motion.angularSpeed >= settings.MaxAngularVelocity then
		return settings.FlagPoints,
			("AntiFling: abnormal angular velocity %.2f"):format(motion.angularSpeed)
	end

	local sourceLikeLinear = isSourceLikeLinearMotion(character, humanoid, root, motion)
	if sourceLikeLinear and motion.linearSpeed >= settings.ExtremeLinearVelocity then
		return settings.ExtremeFlagPoints,
			("AntiFling: extreme source linear velocity %.2f"):format(motion.linearSpeed)
	end

	if sourceLikeLinear and motion.linearSpeed >= settings.MaxLinearVelocity then
		return settings.FlagPoints,
			("AntiFling: abnormal source linear velocity %.2f"):format(motion.linearSpeed)
	end

	if sourceLikeLinear and impulseDelta >= settings.ViolentImpulseDeltaVelocity then
		return settings.FlagPoints,
			("AntiFling: violent source impulse %.2f"):format(impulseDelta)
	end

	return nil, nil
end

local function isVictimLaunch(motion, impulseDelta)
	local upwardLaunch = motion.verticalSpeed >= settings.VictimVerticalLaunchSpeed
	local horizontalLaunch = motion.horizontalSpeed >= settings.VictimLaunchSpeed
	local violentImpulse = impulseDelta >= settings.ViolentImpulseDeltaVelocity

	return upwardLaunch
		or horizontalLaunch
		or violentImpulse
end

local function updatePlayer(player)
	local detectorState = getDetectorState(player)
	local valid, character, humanoid, root = Utils.IsValidForMovementChecks(player)

	if not valid then
		detectorState.lastVelocity = nil
		detectorState.lastSeenAt = 0
		ignoreFor(detectorState, settings.MissingCharacterGraceDuration)
		return
	end

	local now = os.clock()
	local ignored = shouldIgnore(player, detectorState)
	local bodyMoverCount = removeDangerousBodyMovers(character, true)
	local motion = getCharacterMotion(character, root)
	local impulseDelta = getImpulseDelta(detectorState, motion, now)

	if ignored then
		if bodyMoverCount > 0 then
			zeroCharacterVelocity(character)
		end

		resetSample(detectorState, root)
		return
	end

	local points, sourceReason = getSourceFlingReason(
		character,
		humanoid,
		root,
		motion,
		bodyMoverCount,
		impulseDelta
	)

	if sourceReason then
		flagSourceFling(player, detectorState, character, now, points, sourceReason)
		resetSample(detectorState, root)
		return
	end

	if isVictimLaunch(motion, impulseDelta) then
		correctVictimLaunch(player, detectorState, character, now)
	end

	resetSample(detectorState, root)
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

	setupCollisionGroup()
	return true
end

function Detector.OnPlayerAdded(player)
	local detectorState = getDetectorState(player)

	detectorState.lastVelocity = nil
	detectorState.lastSeenAt = 0
	ignoreFor(detectorState, settings.SpawnGraceDuration)
end

function Detector.OnCharacterAdded(player, character)
	local detectorState = getDetectorState(player)

	detectorState.lastVelocity = nil
	detectorState.lastSeenAt = 0
	ignoreFor(detectorState, settings.SpawnGraceDuration)
	applyCharacterCollisionProtection(player, character)
end

function Detector.OnPlayerRemoving(player)
	local detectorState = State.GetDetectorState(player, Detector.Name)
	disconnectCollisionConnection(detectorState)
	State.ClearDetectorState(player, Detector.Name)
end

function Detector.Update(player)
	if not settings or settings.Enabled == false then
		return
	end

	updatePlayer(player)
end

return Detector
