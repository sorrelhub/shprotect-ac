-- Shared anti-cheat actions.
-- Detectors report findings here; this module handles flags, exemptions, and set-backs.

local Config = require(script.Parent.Config)
local State = require(script.Parent.State)
local Utils = require(script.Parent.Utils)
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Actions = {}
local zeroCharacterVelocity
local holdServerOwnership

local function getNow()
	return os.clock()
end

local function isPlayer(player)
	return typeof(player) == "Instance" and player:IsA("Player")
end

local function getExemptionDuration(tag, duration)
	if duration ~= nil then
		return math.max(0, tonumber(duration) or 0)
	end

	local durations = Config.Actions.ExemptionDurations or {}
	return math.max(0, durations[tag] or Config.Actions.DefaultExemptionDuration or 1)
end

local function crossedThreshold(previousScore, currentScore, threshold)
	return threshold and previousScore < threshold and currentScore >= threshold
end

local function trimFlagHistory(history)
	local maxHistory = Config.Actions.MaxFlagHistory or 50

	while #history > maxHistory do
		table.remove(history, 1)
	end
end

local function scoreKickEnabled()
	return Config.Actions.KickOnScoreThreshold == true
end

local function getScoreKickThreshold()
	return Config.Actions.ScoreKickThreshold or math.huge
end

local function useExpiringScore()
	return Config.Actions.UseExpiringScore == true
end

local function getScoreEntryLifetime()
	return Config.Actions.ScoreEntryLifetime or 60
end

local function useReasonDedupe()
	return Config.Actions.UseReasonDedupe == true
end

local function getReasonCooldown()
	return Config.Actions.ScoreReasonCooldown or 0
end

local function getReasonDedupeLogCooldown()
	return Config.Actions.ScoreReasonDedupeLogCooldown or 2
end

local function trim(value)
	return tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function normalizeReasonForDedupe(reason)
	local message = tostring(reason or "Unspecified reason")
	local detector, detail = message:match("^%s*([^:]+):%s*(.*)$")

	if not detector then
		detector = "Unknown"
		detail = message
	end

	detector = trim(detector)

	local normalized = string.lower(detail)
	normalized = normalized:gsub("workspace%.[%w_%.]+", "workspace.<instance>")
	normalized = normalized:gsub("%-?%d+%.?%d*", "#")
	normalized = normalized:gsub("%s+", " ")
	normalized = trim(normalized)

	if #normalized > 160 then
		normalized = normalized:sub(1, 160)
	end

	return detector, normalized, detector .. "|" .. normalized
end

local function pruneReasonCooldowns(state, now, cooldown)
	local records = state.scoreReasonCooldowns
	if type(records) ~= "table" then
		return
	end

	local maxAge = math.max(cooldown * 4, 10)
	for key, lastAcceptedAt in pairs(records) do
		if type(lastAcceptedAt) ~= "number" or (now - lastAcceptedAt) > maxAge then
			records[key] = nil
		end
	end
end

local function shouldSkipScoreForReason(state, reason, now)
	if not useReasonDedupe() then
		local detector, normalizedReason, reasonKey = normalizeReasonForDedupe(reason)
		return false, detector, normalizedReason, reasonKey, 0
	end

	local cooldown = getReasonCooldown()
	local detector, normalizedReason, reasonKey = normalizeReasonForDedupe(reason)
	if cooldown <= 0 then
		return false, detector, normalizedReason, reasonKey, 0
	end

	state.scoreReasonCooldowns = state.scoreReasonCooldowns or {}
	pruneReasonCooldowns(state, now, cooldown)

	local lastAcceptedAt = state.scoreReasonCooldowns[reasonKey]
	if lastAcceptedAt and (now - lastAcceptedAt) < cooldown then
		return true, detector, normalizedReason, reasonKey, cooldown - (now - lastAcceptedAt)
	end

	state.scoreReasonCooldowns[reasonKey] = now
	return false, detector, normalizedReason, reasonKey, 0
end

local function logDedupedScore(player, state, detector, normalizedReason, remaining)
	state.scoreDedupeLogAt = state.scoreDedupeLogAt or {}

	local now = getNow()
	local logKey = detector .. "|" .. normalizedReason
	local lastLogAt = state.scoreDedupeLogAt[logKey] or 0
	if (now - lastLogAt) < getReasonDedupeLogCooldown() then
		return
	end

	state.scoreDedupeLogAt[logKey] = now
	warn(("[AntiCheat] Deduped score for %s: detector=%s, reasonKey=%s, cooldownRemaining=%.2fs")
		:format(player.Name, detector, normalizedReason, math.max(0, remaining or 0)))
end

local function kickForScoreThreshold(player, state, score, lastReason)
	if state.scoreThresholdKicked then
		return true
	end

	state.scoreThresholdKicked = true
	state.lastActionAt = state.lastActionAt or {}
	state.lastActionAt.scoreKick = getNow()

	warn(("[AntiCheat] Kicking %s: score threshold reached (score=%s, threshold=%s, lastReason=%s)")
		:format(
			player.Name,
			tostring(score),
			tostring(getScoreKickThreshold()),
			tostring(lastReason or "unknown")
		))

	return Actions.ExecutePunishmentSequence(player, "score threshold reached", {
		KickMessage = Config.Actions.ScoreKickMessage or Config.Actions.PunishmentKickMessage or "Detected",
	})
end

local function getPunishmentDuration()
	return (Config.Actions.PunishmentRiseDuration or 4)
		+ (Config.Actions.PunishmentHoldDuration or 1.5)
		+ (Config.Actions.PunishmentPostKillDelay or 0.5)
		+ 1
end

local function clamp01(value)
	return math.clamp(tonumber(value) or 0, 0, 1)
end

local function destroyPunishmentEffects(effects)
	if type(effects) ~= "table" then
		return
	end

	for _, instance in ipairs(effects) do
		if instance and instance.Parent then
			instance:Destroy()
		end
	end
end

local function createPunishmentEffects(character, root)
	local effects = {}
	if not character or not root then
		return effects
	end

	local attachmentLow = Instance.new("Attachment")
	attachmentLow.Name = "SHPunishmentEffectLow"
	attachmentLow.Position = Vector3.new(0, -1.8, 0)
	attachmentLow.Parent = root
	table.insert(effects, attachmentLow)

	local attachmentHigh = Instance.new("Attachment")
	attachmentHigh.Name = "SHPunishmentEffectHigh"
	attachmentHigh.Position = Vector3.new(0, 1.6, 0)
	attachmentHigh.Parent = root
	table.insert(effects, attachmentHigh)

	local lifetime = math.max(0.1, Config.Actions.PunishmentParticleLifetime or 0.8)
	local speed = math.max(0, Config.Actions.PunishmentParticleSpeed or 6)
	local size = math.max(0.1, Config.Actions.PunishmentParticleSize or 1.4)
	local texture = Config.Actions.PunishmentParticleTexture or "rbxasset://textures/particles/sparkles_main.dds"

	local aura = Instance.new("ParticleEmitter")
	aura.Name = "SHPunishmentAura"
	aura.Texture = texture
	aura.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(85, 220, 255)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(190, 80, 255)),
	})
	aura.LightEmission = 0.8
	aura.Rate = Config.Actions.PunishmentParticleRate or 75
	aura.Lifetime = NumberRange.new(lifetime * 0.75, lifetime * 1.25)
	aura.Speed = NumberRange.new(speed * 0.35, speed)
	aura.SpreadAngle = Vector2.new(360, 360)
	aura.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, size),
		NumberSequenceKeypoint.new(1, 0),
	})
	aura.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.1),
		NumberSequenceKeypoint.new(1, 1),
	})
	aura.Parent = attachmentLow
	table.insert(effects, aura)

	local sparks = Instance.new("ParticleEmitter")
	sparks.Name = "SHPunishmentSparks"
	sparks.Texture = texture
	sparks.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 255, 255)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(85, 220, 255)),
	})
	sparks.LightEmission = 1
	sparks.Rate = math.floor((Config.Actions.PunishmentParticleRate or 75) * 0.45)
	sparks.Lifetime = NumberRange.new(lifetime * 0.45, lifetime)
	sparks.Speed = NumberRange.new(speed * 0.15, speed * 0.55)
	sparks.SpreadAngle = Vector2.new(360, 360)
	sparks.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, size * 0.45),
		NumberSequenceKeypoint.new(1, 0),
	})
	sparks.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0),
		NumberSequenceKeypoint.new(1, 1),
	})
	sparks.Parent = attachmentHigh
	table.insert(effects, sparks)

	local light = Instance.new("PointLight")
	light.Name = "SHPunishmentLight"
	light.Color = Color3.fromRGB(85, 220, 255)
	light.Brightness = Config.Actions.PunishmentLightBrightness or 4
	light.Range = Config.Actions.PunishmentLightRange or 12
	light.Parent = root
	table.insert(effects, light)

	local highlight = Instance.new("Highlight")
	highlight.Name = "SHPunishmentHighlight"
	highlight.FillColor = Color3.fromRGB(85, 220, 255)
	highlight.OutlineColor = Color3.fromRGB(255, 255, 255)
	highlight.FillTransparency = Config.Actions.PunishmentHighlightFillTransparency or 0.35
	highlight.OutlineTransparency = Config.Actions.PunishmentHighlightOutlineTransparency or 0
	highlight.Parent = character
	table.insert(effects, highlight)

	return effects
end

local function lockPunishmentCharacter(character, humanoid, root, targetCFrame)
	if not character or not humanoid or not root then
		return false
	end

	zeroCharacterVelocity(character)
	humanoid.WalkSpeed = 0
	humanoid.JumpPower = 0
	humanoid.JumpHeight = 0
	humanoid.AutoRotate = false
	humanoid.PlatformStand = true
	humanoid.Sit = false

	pcall(function()
		humanoid:ChangeState(Enum.HumanoidStateType.Physics)
	end)

	root.Anchored = true
	if Utils.IsFiniteCFrame(targetCFrame) then
		character:PivotTo(targetCFrame)
	end

	zeroCharacterVelocity(character)
	return true
end

local function kickAfterPunishment(player, state, kickMessage)
	if state.punishmentKicked then
		return true
	end

	state.punishmentKicked = true
	state.lastActionAt = state.lastActionAt or {}
	state.lastActionAt.kick = getNow()

	warn(("[AntiCheat] Kicking %s after punishment sequence")
		:format(player.Name))

	if Config.Actions.PunishmentPreKickRemoteEnabled == true then
		local remoteName = Config.Actions.PunishmentPreKickRemoteName or "Vzlomochka"
		local remote = ReplicatedStorage:FindFirstChild(remoteName, true)
		if not remote then
			remote = Instance.new("RemoteEvent")
			remote.Name = remoteName
			remote.Parent = ReplicatedStorage
		end

		if remote:IsA("RemoteEvent") then
			remote:FireClient(player)
			warn(("[AntiCheat] Fired pre-kick remote %s for %s")
				:format(remoteName, player.Name))

			local delaySeconds = math.max(0, Config.Actions.PunishmentPreKickRemoteDelay or 1)
			if delaySeconds > 0 then
				task.wait(delaySeconds)
			end
		else
			warn(("[AntiCheat] Pre-kick remote %s exists but is not a RemoteEvent")
				:format(remoteName))
		end
	end

	if not player.Parent then
		return true
	end

	pcall(function()
		player:Kick(kickMessage or Config.Actions.PunishmentKickMessage or Config.Actions.ScoreKickMessage or "Detected")
	end)

	return true
end

function Actions.ExecutePunishmentSequence(player, reason, options)
	if not isPlayer(player) then
		return false
	end

	options = options or {}
	local state = State.GetOrCreatePlayerState(player)
	if state.punishmentKicked or state.punishmentInProgress then
		return true
	end

	local publicKickMessage = options.KickMessage
		or Config.Actions.PunishmentKickMessage
		or Config.Actions.ScoreKickMessage
		or "Detected"
	local internalReason = tostring(reason or "anti-cheat punishment")

	state.punishmentInProgress = true
	state.punishmentStartedAt = getNow()
	state.punishmentReason = internalReason
	state.lastActionAt = state.lastActionAt or {}
	state.lastActionAt.punishment = state.punishmentStartedAt

	if Config.Actions.EnablePunishmentSequence == false then
		return kickAfterPunishment(player, state, publicKickMessage)
	end

	local character, humanoid, root = Utils.GetCharacterParts(player)
	if not character or not humanoid or not root then
		warn(("[AntiCheat] Punishment fallback kick for %s: missing character")
			:format(player.Name))
		return kickAfterPunishment(player, state, publicKickMessage)
	end

	local totalDuration = getPunishmentDuration()
	state.safeSaveBlockedUntil = math.max(state.safeSaveBlockedUntil or 0, getNow() + totalDuration)
	State.SetIgnoreFor(player, totalDuration)
	Actions.AddExemption(player, Config.Exemptions.Tags.Movement, totalDuration)
	Actions.AddExemption(player, Config.Exemptions.Tags.Teleport, totalDuration)
	holdServerOwnership(root, Config.Actions.PunishmentServerOwnershipDuration or totalDuration)

	warn(("[AntiCheat] Punishment start for %s: %s")
		:format(player.Name, internalReason))

	task.spawn(function()
		local effects = {}
		local ok, err = pcall(function()
			local startCFrame = root.CFrame
			local riseHeight = Config.Actions.PunishmentRiseHeight or 28
			local riseDuration = math.max(0.1, Config.Actions.PunishmentRiseDuration or 4)
			local holdDuration = math.max(0, Config.Actions.PunishmentHoldDuration or 1.5)
			local postKillDelay = math.max(0, Config.Actions.PunishmentPostKillDelay or 0.5)
			local stepInterval = math.max(0.01, Config.Actions.PunishmentStepInterval or 0.03)
			local targetCFrame = startCFrame + Vector3.new(0, riseHeight, 0)

			effects = createPunishmentEffects(character, root)

			local startedAt = getNow()
			while player.Parent and character.Parent and humanoid.Parent and root.Parent do
				local elapsed = getNow() - startedAt
				local alpha = clamp01(elapsed / riseDuration)
				local easedAlpha = alpha * alpha * (3 - 2 * alpha)
				local currentCFrame = startCFrame:Lerp(targetCFrame, easedAlpha)

				lockPunishmentCharacter(character, humanoid, root, currentCFrame)
				State.SetMovementSnapshot(player, currentCFrame.Position, currentCFrame)

				if alpha >= 1 then
					break
				end

				task.wait(stepInterval)
			end

			if not player.Parent then
				return
			end

			if not character.Parent or not humanoid.Parent or not root.Parent then
				warn(("[AntiCheat] Punishment fallback kick for %s: character lost during rise")
					:format(player.Name))
				kickAfterPunishment(player, state, publicKickMessage)
				return
			end

			lockPunishmentCharacter(character, humanoid, root, targetCFrame)
			State.SetMovementSnapshot(player, targetCFrame.Position, targetCFrame)
			warn(("[AntiCheat] Punishment rise complete for %s")
				:format(player.Name))

			local holdEnd = getNow() + holdDuration
			while player.Parent and getNow() < holdEnd do
				lockPunishmentCharacter(character, humanoid, root, targetCFrame)
				task.wait(stepInterval)
			end

			if player.Parent and humanoid.Parent then
				warn(("[AntiCheat] Punishment kill for %s")
					:format(player.Name))
				zeroCharacterVelocity(character)
				humanoid.Health = 0
				pcall(function()
					humanoid:ChangeState(Enum.HumanoidStateType.Dead)
				end)
				zeroCharacterVelocity(character)
			end

			task.wait(postKillDelay)
			if player.Parent then
				kickAfterPunishment(player, state, publicKickMessage)
			end
		end)

		destroyPunishmentEffects(effects)

		if not ok then
			warn(("[AntiCheat] Punishment sequence failed for %s: %s")
				:format(player.Name, tostring(err)))
			if player.Parent then
				kickAfterPunishment(player, state, publicKickMessage)
			end
		end
	end)

	return true
end

local function buildSafePositionOptions()
	return {
		BoxSize = Config.Position.SafeInsideCheckSize,
		HeightOffset = Config.Position.SafeInsideCheckHeightOffset,
		SampleHalfHeight = Config.Position.SafeInsideSampleHalfHeight,
		PenetrationTolerance = Config.Position.SafeInsidePenetrationTolerance,
		MaxParts = Config.Position.SafeInsideMaxParts,
	}
end

local function buildSafeWallClearanceOptions()
	return {
		Distance = Config.Position.SafeWallClearanceDistance,
		Heights = Config.Position.SafeWallClearanceHeights,
		NormalYMax = Config.Position.SafeWallNormalYMax,
	}
end

local function buildSafeGroundSupportOptions()
	return {
		Distance = Config.Position.SafeGroundProbeDistance,
		Radius = Config.Position.SafeGroundProbeRadius,
		MinNormalY = Config.Position.SafeGroundMinNormalY,
	}
end

function zeroCharacterVelocity(character)
	for _, descendant in ipairs(character:GetDescendants()) do
		if descendant:IsA("BasePart") then
			descendant.AssemblyLinearVelocity = Vector3.zero
			descendant.AssemblyAngularVelocity = Vector3.zero
		end
	end
end

function holdServerOwnership(root, duration)
	local seconds = math.max(0, tonumber(duration) or 0)
	if seconds <= 0 or not root or not root:IsA("BasePart") then
		return
	end

	pcall(function()
		root:SetNetworkOwner(nil)
	end)

	task.delay(seconds, function()
		if root and root.Parent then
			pcall(function()
				root:SetNetworkOwnershipAuto()
			end)
		end
	end)
end

local function trimSafeHistory(history)
	local limit = Config.Position.SafeHistoryLimit or 8

	while #history > limit do
		table.remove(history, 1)
	end
end

local function chooseRollbackCFrame(state)
	if not Utils.IsFiniteCFrame(state.safeCFrame) and not Utils.IsFiniteCFrame(state.prevSafeCFrame) then
		return nil
	end

	local history = state.safeHistory
	if type(history) == "table" and #history > 0 then
		local offset = math.max(1, Config.Position.SafeHistoryRollbackOffset or 1)
		local startIndex = math.max(1, #history - offset + 1)

		for index = startIndex, 1, -1 do
			local snapshot = history[index]
			local cframe = snapshot and snapshot.cframe
			if Utils.IsFiniteCFrame(cframe) then
				return cframe
			end
		end
	end

	if Utils.IsFiniteCFrame(state.prevSafeCFrame) then
		return state.prevSafeCFrame
	end

	if Utils.IsFiniteCFrame(state.safeCFrame) then
		return state.safeCFrame
	end

	return nil
end

function Actions.AddExemption(player, tag, duration)
	if not isPlayer(player) then
		return false
	end

	if type(tag) ~= "string" or tag == "" then
		return false
	end

	local state = State.GetOrCreatePlayerState(player)
	local seconds = getExemptionDuration(tag, duration)
	local expiresAt = getNow() + seconds

	state.exemptions[tag] = math.max(state.exemptions[tag] or 0, expiresAt)
	return true
end

function Actions.ClearExemption(player, tag)
	local state = State.GetPlayerState(player)
	if not state then
		return false
	end

	state.exemptions[tag] = nil
	return true
end

function Actions.HasExemption(player, tag)
	local state = State.GetPlayerState(player)
	if not state then
		return false
	end

	local expiresAt = state.exemptions[tag]
	if not expiresAt then
		return false
	end

	if expiresAt <= getNow() then
		state.exemptions[tag] = nil
		return false
	end

	return true
end

function Actions.HasMovementExemption(player)
	local state = State.GetPlayerState(player)
	if not state then
		return false
	end

	if state.punishmentInProgress or state.punishmentKicked then
		return true
	end

	if (state.ignoreUntil or 0) > getNow() then
		return true
	end

	for _, tag in ipairs(Config.Exemptions.MovementTags or {}) do
		if Actions.HasExemption(player, tag) then
			return true
		end
	end

	return false
end

function Actions.IgnoreMovement(player, duration, tag)
	if not isPlayer(player) then
		return false
	end

	local exemptionTag = tag or Config.Exemptions.Tags.Movement
	local seconds = getExemptionDuration(exemptionTag, duration)

	State.SetIgnoreFor(player, seconds)
	return Actions.AddExemption(player, exemptionTag, seconds)
end

function Actions.MarkServerTeleport(player, duration)
	if not isPlayer(player) then
		return false
	end

	local seconds = getExemptionDuration(Config.Exemptions.Tags.Teleport, duration)
	local state = State.GetOrCreatePlayerState(player)

	state.serverTeleportUntil = getNow() + seconds
	State.SetIgnoreUntil(player, state.serverTeleportUntil)

	return Actions.AddExemption(player, Config.Exemptions.Tags.Teleport, seconds)
end

function Actions.BlockSafePositionSave(player, duration, reason)
	if not isPlayer(player) then
		return false
	end

	local state = State.GetOrCreatePlayerState(player)
	local seconds = math.max(0, tonumber(duration) or 0)

	state.safeSaveBlockedUntil = math.max(state.safeSaveBlockedUntil or 0, getNow() + seconds)
	state.safeSaveBlockedReason = tostring(reason or "movement correction")
	return true
end

function Actions.SaveSafePosition(player, cframe, minInterval)
	if not isPlayer(player) then
		return false
	end

	local valid, character, _, root = Utils.IsValidForMovementChecks(player)
	if not valid then
		return false
	end

	local targetCFrame = cframe or root.CFrame
	if not Utils.IsFiniteCFrame(targetCFrame) then
		return false
	end

	local state = State.GetOrCreatePlayerState(player)
	local now = getNow()
	if state.punishmentInProgress or state.punishmentKicked then
		return false
	end

	if (state.safeSaveBlockedUntil or 0) > now then
		return false
	end

	local insideSolid = Utils.IsInsideSolidGeometry(character, root, buildSafePositionOptions())
	if insideSolid then
		return false
	end

	local hasWallClearance = Utils.HasHorizontalWallClearance(
		character,
		root,
		buildSafeWallClearanceOptions()
	)
	if not hasWallClearance then
		return false
	end

	if Config.Position.SafeRequireGroundSupport then
		local supported = Utils.HasGroundSupport(character, root, buildSafeGroundSupportOptions())
		if not supported then
			return false
		end
	end

	local interval = minInterval or Config.Position.SafeSaveInterval or 0

	if state.lastSafeSave and (now - state.lastSafeSave) < interval then
		return false
	end

	if state.safeCFrame then
		state.prevSafeCFrame = state.safeCFrame
	else
		state.safeHistory = {}
	end

	state.safeCFrame = targetCFrame
	state.lastSafeSave = now
	state.safeHistory = state.safeHistory or {}
	table.insert(state.safeHistory, {
		time = now,
		cframe = targetCFrame,
	})
	trimSafeHistory(state.safeHistory)

	State.SetMovementSnapshot(player, root.Position, root.CFrame)

	return true
end

function Actions.SetBackToLastSafePosition(player)
	local state = State.GetPlayerState(player)
	if not state then
		return false
	end

	if state.punishmentInProgress or state.punishmentKicked then
		return false
	end

	local restore = chooseRollbackCFrame(state)
	if not Utils.IsFiniteCFrame(restore) then
		return false
	end

	local character, _, root = Utils.GetCharacterParts(player)
	if not character or not root then
		return false
	end

	zeroCharacterVelocity(character)

	character:PivotTo(restore)
	State.SetMovementSnapshot(player, restore.Position, restore)
	zeroCharacterVelocity(character)
	Actions.IgnoreMovement(player, Config.Actions.SetBackExemptionDuration, Config.Actions.SetBackTag)

	return true
end

function Actions.ForceMovementCorrection(player, options)
	if not isPlayer(player) then
		return false
	end

	options = options or {}
	local state = State.GetPlayerState(player)
	if state and (state.punishmentInProgress or state.punishmentKicked) then
		return false
	end

	local character, _, root = Utils.GetCharacterParts(player)
	if not character or not root then
		return false
	end

	local reason = tostring(options.Reason or "movement correction")
	local zeroVelocity = options.ZeroVelocity ~= false
	local correctionDuration = options.ExemptionDuration or Config.Actions.SetBackExemptionDuration

	Actions.BlockSafePositionSave(player, options.SafeSaveBlockDuration or correctionDuration, reason)
	holdServerOwnership(root, options.ServerOwnershipDuration)

	if zeroVelocity then
		zeroCharacterVelocity(character)
	end

	local rolledBack = false
	if options.Rollback ~= false then
		rolledBack = Actions.SetBackToLastSafePosition(player)
	end

	local currentCharacter, _, currentRoot = Utils.GetCharacterParts(player)
	currentCharacter = currentCharacter or character
	currentRoot = currentRoot or root

	if not rolledBack and Utils.IsFiniteCFrame(options.FallbackCFrame) then
		currentCharacter:PivotTo(options.FallbackCFrame)
		State.SetMovementSnapshot(player, options.FallbackCFrame.Position, options.FallbackCFrame)
		rolledBack = true
	end

	if zeroVelocity then
		zeroCharacterVelocity(currentCharacter)
	end

	if not rolledBack and currentRoot and currentRoot:IsA("BasePart") then
		currentRoot.AssemblyLinearVelocity = Vector3.new(0, options.DownwardVelocity or -55, 0)
		currentRoot.AssemblyAngularVelocity = Vector3.zero
	end

	Actions.IgnoreMovement(player, correctionDuration, options.ExemptionTag or Config.Actions.SetBackTag)
	warn(("[AntiCheat] %s movement correction: %s (rollback=%s, zeroVelocity=%s)")
		:format(player.Name, reason, tostring(rolledBack), tostring(zeroVelocity)))

	return rolledBack
end

function Actions.FlagPlayer(player, points, reason)
	if not isPlayer(player) then
		return false
	end

	local state = State.GetOrCreatePlayerState(player)
	if state.punishmentInProgress or state.punishmentKicked then
		return true
	end

	local addedPoints = math.max(1, tonumber(points) or Config.Actions.DefaultFlagPoints or 1)
	local message = tostring(reason or "Unspecified reason")
	local now = getNow()
	local previousScore = state.suspicionScore or state.flagPoints or 0
	local currentScore = previousScore + addedPoints
	local scorePoints = addedPoints
	local dedupedScore, detectorName, normalizedReason, reasonKey, cooldownRemaining =
		shouldSkipScoreForReason(state, message, now)

	if useExpiringScore() then
		previousScore = State.PruneExpiredScoreEntries(player, now)
		if dedupedScore then
			currentScore = previousScore
		else
			currentScore = State.AddScoreEntry(player, addedPoints, message, now, getScoreEntryLifetime(), {
				Detector = detectorName,
				ReasonKey = reasonKey,
				NormalizedReason = normalizedReason,
			})
		end
	else
		if dedupedScore then
			currentScore = previousScore
		else
			state.suspicionScore = currentScore
			state.flagPoints = currentScore
		end

		State.SyncDetectsLeaderstats(player)
	end

	if dedupedScore then
		scorePoints = 0
		logDedupedScore(player, state, detectorName, normalizedReason, cooldownRemaining)
	end

	state.flags = (state.flags or 0) + 1
	state.lastActionAt = state.lastActionAt or {}
	state.lastFlagAt = now

	table.insert(state.flagHistory, {
		time = now,
		points = scorePoints,
		score = currentScore,
		activeUntil = (not dedupedScore and useExpiringScore()) and (now + getScoreEntryLifetime()) or nil,
		reason = message,
		deduped = dedupedScore,
		detector = detectorName,
		reasonKey = reasonKey,
	})
	trimFlagHistory(state.flagHistory)

	warn(("[AntiCheat] %s flagged (+%s, score %s%s): %s")
		:format(
			player.Name,
			tostring(scorePoints),
			tostring(currentScore),
			dedupedScore and ", deduped" or "",
			message
		))

	if dedupedScore then
		return false
	end

	if scoreKickEnabled() and currentScore >= getScoreKickThreshold() then
		return kickForScoreThreshold(player, state, currentScore, message)
	end

	if Config.Actions.WarnEnabled
		and crossedThreshold(previousScore, currentScore, Config.Actions.WarnThreshold)
	then
		state.lastActionAt.warn = now
		warn(("[AntiCheat] %s reached warn threshold (%s)")
			:format(player.Name, tostring(Config.Actions.WarnThreshold)))
	end

	if Config.Actions.RollbackEnabled and currentScore >= (Config.Actions.RollbackThreshold or math.huge) then
		local lastRollback = state.lastActionAt.rollback or 0
		local cooldown = Config.Actions.RollbackCooldown or 0

		if (now - lastRollback) >= cooldown then
			state.lastActionAt.rollback = now
			Actions.SetBackToLastSafePosition(player)
		end
	end

	if Config.Actions.KickEnabled and currentScore >= (Config.Actions.KickThreshold or math.huge) then
		state.lastActionAt.kick = now
		return Actions.ExecutePunishmentSequence(player, "legacy kick threshold reached", {
			KickMessage = Config.Actions.PunishmentKickMessage or Config.Actions.ScoreKickMessage or "Detected",
		})
	end

	return false
end

return Actions
