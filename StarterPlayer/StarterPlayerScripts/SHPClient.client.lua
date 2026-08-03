-- SHPClient client watchdog.
-- Keeps server heartbeat alive and locally restores obvious client-side character property tampering.
-- Enforcement decisions and kicks stay server-side in ClientWatchdog.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local localPlayer = Players.LocalPlayer

local REMOTES_FOLDER_NAME = "AntiCheatRemotes"
local HEARTBEAT_REMOTE_NAME = "ClientHeartbeat"
local REPORT_REMOTE_NAME = "ClientReport"

local REMOTE_WAIT_TIMEOUT = 15
local DEFAULT_HEARTBEAT_INTERVAL = 1
local DEFAULT_CHARACTER_SCAN_INTERVAL = 0.25
local DEFAULT_REPORT_COOLDOWN = 2
local DEFAULT_RESTORE_COOLDOWN = 0.5

local remotesFolder = nil
local heartbeatRemote = nil
local reportRemote = nil

local heartbeatInterval = DEFAULT_HEARTBEAT_INTERVAL
local characterScanInterval = DEFAULT_CHARACTER_SCAN_INTERVAL
local reportCooldown = DEFAULT_REPORT_COOLDOWN
local suspiciousReportCooldown = DEFAULT_REPORT_COOLDOWN
local criticalReportCooldown = 0
local propertyRestoreCooldown = DEFAULT_RESTORE_COOLDOWN
local debugEnabled = false

local alive = true
local startedAt = os.clock()
local heartbeatSequence = 0
local lastReportAt = {}
local lastRestoreAt = {}
local currentBaseline = nil

local function debugLog(message)
	if debugEnabled then
		warn("[SHPClient] " .. message)
	end
end

local function cleanText(value, maxLength)
	local text = tostring(value or "")
	text = text:gsub("[\r\n]", " ")

	if #text > maxLength then
		return text:sub(1, maxLength)
	end

	return text
end

local function readNumberAttribute(attributeName, fallback, minValue, maxValue)
	if not remotesFolder then
		return fallback
	end

	local value = tonumber(remotesFolder:GetAttribute(attributeName))
	if not value then
		return fallback
	end

	if minValue or maxValue then
		value = math.clamp(value, minValue or value, maxValue or value)
	end

	return value
end

local function refreshServerSettings()
	if not remotesFolder then
		return
	end

	heartbeatInterval = readNumberAttribute("HeartbeatInterval", DEFAULT_HEARTBEAT_INTERVAL, 0.25, 10)
	characterScanInterval = readNumberAttribute("CharacterScanInterval", DEFAULT_CHARACTER_SCAN_INTERVAL, 0.1, 5)
	reportCooldown = readNumberAttribute("ReportCooldown", DEFAULT_REPORT_COOLDOWN, 0, 60)
	suspiciousReportCooldown = readNumberAttribute("SuspiciousReportCooldown", reportCooldown, 0, 60)
	criticalReportCooldown = readNumberAttribute("CriticalReportCooldown", 0, 0, 10)
	propertyRestoreCooldown = readNumberAttribute("PropertyRestoreCooldown", DEFAULT_RESTORE_COOLDOWN, 0.1, 10)
	debugEnabled = remotesFolder:GetAttribute("DebugClientAntiCheat") == true
end

local function waitForChildOfClass(parent, childName, className, timeout)
	local deadline = os.clock() + timeout

	while os.clock() < deadline do
		local child = parent:FindFirstChild(childName)
		if child and child:IsA(className) then
			return child
		end

		task.wait(0.1)
	end

	return nil
end

local function resolveRemotes()
	remotesFolder = waitForChildOfClass(ReplicatedStorage, REMOTES_FOLDER_NAME, "Folder", REMOTE_WAIT_TIMEOUT)
	if not remotesFolder then
		warn("[SHPClient] AntiCheatRemotes folder was not found")
		return false
	end

	heartbeatRemote = waitForChildOfClass(remotesFolder, HEARTBEAT_REMOTE_NAME, "RemoteEvent", REMOTE_WAIT_TIMEOUT)
	reportRemote = waitForChildOfClass(remotesFolder, REPORT_REMOTE_NAME, "RemoteEvent", REMOTE_WAIT_TIMEOUT)

	if not heartbeatRemote or not reportRemote then
		warn("[SHPClient] Client watchdog remotes were not found")
		return false
	end

	refreshServerSettings()
	remotesFolder:GetAttributeChangedSignal("HeartbeatInterval"):Connect(refreshServerSettings)
	remotesFolder:GetAttributeChangedSignal("CharacterScanInterval"):Connect(refreshServerSettings)
	remotesFolder:GetAttributeChangedSignal("ReportCooldown"):Connect(refreshServerSettings)
	remotesFolder:GetAttributeChangedSignal("SuspiciousReportCooldown"):Connect(refreshServerSettings)
	remotesFolder:GetAttributeChangedSignal("CriticalReportCooldown"):Connect(refreshServerSettings)
	remotesFolder:GetAttributeChangedSignal("PropertyRestoreCooldown"):Connect(refreshServerSettings)
	remotesFolder:GetAttributeChangedSignal("DebugClientAntiCheat"):Connect(refreshServerSettings)

	debugLog("remotes resolved heartbeatInterval=" .. tostring(heartbeatInterval))
	return true
end

local function shouldRunWithCooldown(key, cooldown, store)
	local currentTime = os.clock()
	local lastAt = store[key]

	if lastAt and currentTime - lastAt < cooldown then
		return false
	end

	store[key] = currentTime
	return true
end

local function sendReport(reportType, details, cooldown, dedupeKey)
	if not reportRemote then
		return false
	end

	local safeType = cleanText(reportType, 80)
	local safeDetails = cleanText(details, 240)
	local reportKey = safeType .. ":" .. tostring(dedupeKey or safeDetails)

	if not shouldRunWithCooldown(reportKey, cooldown or reportCooldown, lastReportAt) then
		return false
	end

	local ok, err = pcall(function()
		reportRemote:FireServer({
			Type = safeType,
			Details = safeDetails,
			ClientClock = os.clock(),
			Uptime = os.clock() - startedAt,
			ScriptName = script.Name,
		})
	end)

	if not ok then
		warn("[SHPClient] Failed to send report: " .. tostring(err))
		return false
	end

	debugLog("report sent type=" .. safeType .. " details=" .. safeDetails)
	return true
end

local function criticalFailure(reason)
	debugLog("critical failure: " .. tostring(reason))
	sendReport("critical_failure", reason, criticalReportCooldown)
end

local function sendHeartbeat()
	if not heartbeatRemote then
		return false
	end

	heartbeatSequence += 1

	local ok, err = pcall(function()
		heartbeatRemote:FireServer({
			Sequence = heartbeatSequence,
			ClientClock = os.clock(),
			Uptime = os.clock() - startedAt,
			ScriptName = script.Name,
		})
	end)

	if not ok then
		criticalFailure("heartbeat send failed: " .. tostring(err))
		return false
	end

	return true
end

local function heartbeatLoop()
	debugLog("heartbeat started interval=" .. tostring(heartbeatInterval))

	while alive do
		local ok, err = pcall(sendHeartbeat)
		if not ok then
			criticalFailure("heartbeat loop error: " .. tostring(err))
		end

		task.wait(heartbeatInterval)
	end

	debugLog("heartbeat stopped")
end

local function captureBaseline(character, humanoid)
	currentBaseline = {
		Character = character,
		WalkSpeed = humanoid.WalkSpeed,
		JumpPower = humanoid.JumpPower,
		JumpHeight = humanoid.JumpHeight,
		HipHeight = humanoid.HipHeight,
		UseJumpPower = humanoid.UseJumpPower,
	}

	debugLog(("baseline captured WalkSpeed=%.2f JumpPower=%.2f JumpHeight=%.2f HipHeight=%.2f")
		:format(
			currentBaseline.WalkSpeed,
			currentBaseline.JumpPower,
			currentBaseline.JumpHeight,
			currentBaseline.HipHeight
		))
end

local function getCurrentHumanoid()
	local character = localPlayer.Character
	if not character then
		return nil, nil
	end

	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not humanoid then
		return character, nil
	end

	if not currentBaseline or currentBaseline.Character ~= character then
		captureBaseline(character, humanoid)
	end

	return character, humanoid
end

local function restoreHumanoidProperty(humanoid, propertyName, currentValue, expectedValue, threshold)
	if expectedValue == nil or math.abs(currentValue - expectedValue) <= threshold then
		return
	end

	local key = "humanoid:" .. propertyName
	if shouldRunWithCooldown(key, propertyRestoreCooldown, lastRestoreAt) then
		pcall(function()
			humanoid[propertyName] = expectedValue
		end)

		debugLog(("%s restored from %.2f to %.2f"):format(propertyName, currentValue, expectedValue))
	end

	sendReport(
		"suspicious_property",
		("%s %.2f expected %.2f"):format(propertyName, currentValue, expectedValue),
		suspiciousReportCooldown,
		propertyName
	)
end

local function restoreBooleanProperty(instance, propertyName, expectedValue, reportName)
	local ok, currentValue = pcall(function()
		return instance[propertyName]
	end)

	if not ok or currentValue == expectedValue then
		return
	end

	local key = instance.Name .. ":" .. propertyName
	if shouldRunWithCooldown(key, propertyRestoreCooldown, lastRestoreAt) then
		pcall(function()
			instance[propertyName] = expectedValue
		end)

		debugLog(("%s restored on %s to %s"):format(propertyName, instance.Name, tostring(expectedValue)))
	end

	sendReport(
		"suspicious_property",
		reportName .. ": " .. instance.Name,
		suspiciousReportCooldown,
		reportName .. ":" .. instance.Name
	)
end

local function checkAnchoredCoreParts(character)
	local corePartNames = {
		HumanoidRootPart = true,
		UpperTorso = true,
		LowerTorso = true,
		Torso = true,
	}

	for _, descendant in ipairs(character:GetDescendants()) do
		if descendant:IsA("BasePart") and corePartNames[descendant.Name] then
			restoreBooleanProperty(descendant, "Anchored", false, "anchored core part")
		end
	end
end

local function checkCharacterProperties()
	local character, humanoid = getCurrentHumanoid()
	if not character or not humanoid or not currentBaseline then
		return
	end

	restoreHumanoidProperty(humanoid, "WalkSpeed", humanoid.WalkSpeed, currentBaseline.WalkSpeed, 2.5)

	if humanoid.UseJumpPower or currentBaseline.UseJumpPower then
		restoreHumanoidProperty(humanoid, "JumpPower", humanoid.JumpPower, currentBaseline.JumpPower, 8)
	else
		restoreHumanoidProperty(humanoid, "JumpHeight", humanoid.JumpHeight, currentBaseline.JumpHeight, 1.5)
	end

	restoreHumanoidProperty(humanoid, "HipHeight", humanoid.HipHeight, currentBaseline.HipHeight, 2)
	restoreBooleanProperty(humanoid, "PlatformStand", false, "PlatformStand enabled")
	checkAnchoredCoreParts(character)
end

local function characterLoop()
	while alive do
		local ok, err = pcall(checkCharacterProperties)
		if not ok then
			criticalFailure("property monitor error: " .. tostring(err))
		end

		task.wait(characterScanInterval)
	end
end

local function hookSelfIntegrity()
	local ancestryConnection
	ancestryConnection = script.AncestryChanged:Connect(function()
		if not script:IsDescendantOf(game) then
			alive = false
			if ancestryConnection then
				ancestryConnection:Disconnect()
			end

			debugLog("integrity failure: script removed from DataModel")
			sendReport("client_script_missing", "SHPClient removed from DataModel", criticalReportCooldown)
		end
	end)

	local enabledOk, signal = pcall(function()
		return script:GetPropertyChangedSignal("Enabled")
	end)

	if enabledOk and signal then
		signal:Connect(function()
			local ok, isEnabled = pcall(function()
				return script.Enabled
			end)

			if ok and isEnabled == false then
				debugLog("integrity failure: script disabled")
				sendReport("watchdog_broken", "SHPClient disabled", criticalReportCooldown)
			end
		end)
	end
end

local function hookCharacterLifecycle()
	localPlayer.CharacterAdded:Connect(function(character)
		currentBaseline = nil
		table.clear(lastRestoreAt)

		local humanoid = character:WaitForChild("Humanoid", 10)
		if humanoid then
			captureBaseline(character, humanoid)
		end
	end)

	local character, humanoid = getCurrentHumanoid()
	if character and humanoid then
		captureBaseline(character, humanoid)
	end
end

local function start()
	if not resolveRemotes() then
		return
	end

	hookSelfIntegrity()
	hookCharacterLifecycle()

	task.spawn(heartbeatLoop)
	task.spawn(characterLoop)

	debugLog("started")
end

local ok, err = pcall(start)
if not ok then
	criticalFailure("SHPClient startup error: " .. tostring(err))
end
