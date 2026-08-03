-- Server-side client anti-cheat watchdog.
-- Creates remotes, tracks client heartbeat/session state, and kicks on confirmed client AC failure.

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ClientWatchdog = {}

local Config = nil
local settings = nil

local started = false
local enabled = false
local accumulator = 0
local states = {}
local connections = {}
local remotesFolder = nil
local heartbeatRemote = nil
local reportRemote = nil
local criticalReportTypes = {}
local missingScriptReportTypes = {}
local suspiciousReportTypes = {}

local function now()
	return os.clock()
end

local function buildLookup(values)
	local lookup = {}

	for _, value in ipairs(values or {}) do
		if type(value) == "string" then
			lookup[string.lower(value)] = true
		end
	end

	return lookup
end

local function trimText(value, maxLength)
	local text = tostring(value or "")
	text = text:gsub("[\r\n]", " ")

	if #text > maxLength then
		return text:sub(1, maxLength)
	end

	return text
end

local function debugLog(message)
	if settings and settings.DebugClientAntiCheat then
		warn("[ClientWatchdog] " .. message)
	end
end

local function isWatchdogEnabled()
	if settings.Enabled == false or settings.EnableClientWatchdog == false then
		return false
	end

	if settings.EnableClientWatchdog == true then
		return true
	end

	return settings.Enabled == true
end

local function ensureFolder()
	local folderName = settings.RemotesFolderName or "AntiCheatRemotes"
	local folder = ReplicatedStorage:FindFirstChild(folderName)

	if folder and not folder:IsA("Folder") then
		folder:Destroy()
		folder = nil
	end

	if not folder then
		folder = Instance.new("Folder")
		folder.Name = folderName
		folder.Parent = ReplicatedStorage
	end

	folder:SetAttribute("HeartbeatInterval", settings.HeartbeatInterval or 1)
	folder:SetAttribute("HeartbeatMinInterval", settings.HeartbeatMinInterval or 0.25)
	folder:SetAttribute("HeartbeatTimeout", settings.HeartbeatTimeout or 6)
	folder:SetAttribute("StartupGraceDuration", settings.StartupGraceDuration or settings.HeartbeatTimeout or 6)
	folder:SetAttribute("RespawnGraceDuration", settings.RespawnGraceDuration or 4)
	folder:SetAttribute("ReportCooldown", settings.ReportCooldown or 2)
	folder:SetAttribute("SuspiciousReportCooldown", settings.SuspiciousReportCooldown or settings.ReportCooldown or 2)
	folder:SetAttribute("CriticalReportCooldown", settings.CriticalReportCooldown or 0)
	folder:SetAttribute("CharacterScanInterval", settings.CharacterScanInterval or 0.25)
	folder:SetAttribute("PropertyRestoreCooldown", settings.PropertyRestoreCooldown or 0.5)
	folder:SetAttribute("DebugClientAntiCheat", settings.DebugClientAntiCheat == true)

	remotesFolder = folder
	return folder
end

local function ensureRemoteEvent(parent, remoteName)
	local remote = parent:FindFirstChild(remoteName)

	if remote and not remote:IsA("RemoteEvent") then
		remote:Destroy()
		remote = nil
	end

	if not remote then
		remote = Instance.new("RemoteEvent")
		remote.Name = remoteName
		remote.Parent = parent
	end

	return remote
end

local function ensureRemotes()
	local folder = ensureFolder()

	heartbeatRemote = ensureRemoteEvent(folder, settings.HeartbeatRemoteName or "ClientHeartbeat")
	reportRemote = ensureRemoteEvent(folder, settings.ReportRemoteName or "ClientReport")
end

local function getOrCreateState(player)
	local state = states[player]
	if state then
		return state
	end

	local currentTime = now()
	state = {
		sessionId = HttpService:GenerateGUID(false),
		joinedAt = currentTime,
		lastHeartbeatTime = currentTime,
		lastHeartbeatReceivedAt = 0,
		lastHeartbeatSequence = 0,
		lastReportTime = 0,
		lastReportLogTime = 0,
		lastReportByKey = {},
		reportWindowStart = currentTime,
		reportWindowCount = 0,
		reportWindowLogTime = 0,
		heartbeatCount = 0,
		reportCount = 0,
		kicked = false,
		kickReason = nil,
		graceUntil = currentTime + (settings.StartupGraceDuration or settings.HeartbeatTimeout or 6),
		lastCharacterAddedAt = 0,
	}

	states[player] = state
	return state
end

local function kickPlayer(player, state, reason, message)
	if state.kicked then
		return
	end

	state.kicked = true
	state.kickReason = reason

	warn(("[ClientWatchdog] Kicking %s session=%s reason=%s heartbeats=%s reports=%s")
		:format(
			player.Name,
			tostring(state.sessionId),
			reason,
			tostring(state.heartbeatCount or 0),
			tostring(state.reportCount or 0)
		))

	player:Kick(message or settings.KickMessage or "Client anti-cheat integrity check failed")
end

local function normalizeReport(reportType, details)
	local kind = reportType
	local detailText = details

	if type(reportType) == "table" then
		kind = reportType.Type or reportType.type or reportType.Kind or reportType.kind or reportType.Reason or reportType.reason
		detailText = reportType.Details or reportType.details or reportType.Message or reportType.message
	end

	kind = trimText(kind, settings.MaxReportTypeLength or 80)
	detailText = trimText(detailText, settings.MaxReportDetailLength or 240)

	return string.lower(kind), detailText
end

local function classifyReport(kind)
	if criticalReportTypes[kind] then
		return "critical"
	end

	if missingScriptReportTypes[kind] then
		return "missing"
	end

	if suspiciousReportTypes[kind] then
		return "suspicious"
	end

	return "unknown"
end

local function shouldLogReport(state, category, kind, detailText, currentTime)
	if category == "critical" or category == "missing" then
		return true
	end

	if not settings.DebugClientAntiCheat then
		return false
	end

	local logCooldown = settings.ReportLogCooldown or 1
	if currentTime - (state.lastReportLogTime or 0) < logCooldown then
		return false
	end

	local dedupeWindow = settings.ReportDedupeWindow or 10
	local reportKey = ("%s:%s:%s"):format(category, kind, detailText)
	local lastAt = state.lastReportByKey[reportKey]
	if lastAt and currentTime - lastAt < dedupeWindow then
		return false
	end

	state.lastReportByKey[reportKey] = currentTime
	state.lastReportLogTime = currentTime
	return true
end

local function updateReportWindow(state, currentTime)
	local window = settings.ReportRateWindow or 10
	if window <= 0 then
		return
	end

	if currentTime - (state.reportWindowStart or 0) > window then
		state.reportWindowStart = currentTime
		state.reportWindowCount = 0
		state.reportWindowLogTime = 0
	end

	state.reportWindowCount += 1

	local maxReports = settings.MaxReportsPerWindow or 20
	if state.reportWindowCount > maxReports and settings.DebugClientAntiCheat then
		local lastLog = state.reportWindowLogTime or 0
		if currentTime - lastLog >= window then
			state.reportWindowLogTime = currentTime
			warn(("[ClientWatchdog] %s report rate high session=%s count=%s window=%.1fs")
				:format(
					state.playerName or "unknown",
					tostring(state.sessionId),
					tostring(state.reportWindowCount),
					window
				))
		end
	end
end

local function handleHeartbeat(player, payload)
	if not enabled then
		return
	end

	local state = getOrCreateState(player)
	if state.kicked then
		return
	end

	local currentTime = now()
	state.lastHeartbeatTime = currentTime
	state.heartbeatCount += 1
	state.lastHeartbeatPayloadType = typeof(payload)

	if type(payload) == "table" then
		state.lastHeartbeatSequence = tonumber(payload.Sequence) or state.lastHeartbeatSequence
	end

	local minInterval = settings.HeartbeatMinInterval or 0.25
	local previousHeartbeatAt = state.lastHeartbeatReceivedAt or 0
	state.lastHeartbeatReceivedAt = currentTime
	if previousHeartbeatAt > 0 and currentTime - previousHeartbeatAt < minInterval then
		state.fastHeartbeatCount = (state.fastHeartbeatCount or 0) + 1
	end

	local logEvery = math.max(settings.DebugHeartbeatLogEvery or 20, 1)
	if settings.DebugClientAntiCheat and (state.heartbeatCount == 1 or state.heartbeatCount % logEvery == 0) then
		debugLog(("%s heartbeat #%s session=%s seq=%s")
			:format(
				player.Name,
				tostring(state.heartbeatCount),
				tostring(state.sessionId),
				tostring(state.lastHeartbeatSequence or 0)
			))
	end
end

local function handleReport(player, reportType, details)
	if not enabled then
		return
	end

	local state = getOrCreateState(player)
	if state.kicked then
		return
	end

	local currentTime = now()
	local kind, detailText = normalizeReport(reportType, details)
	if kind == "" then
		kind = "unknown"
	end

	local category = classifyReport(kind)
	state.lastReportTime = currentTime
	state.reportCount += 1
	state.lastReportType = kind
	state.lastReportDetails = detailText
	state.lastReportCategory = category
	state.playerName = player.Name

	updateReportWindow(state, currentTime)

	if shouldLogReport(state, category, kind, detailText, currentTime) then
		warn(("[ClientWatchdog] %s report category=%s type=%s session=%s%s")
			:format(
				player.Name,
				category,
				kind,
				tostring(state.sessionId),
				detailText ~= "" and (" details=" .. detailText) or ""
			))
	end

	if settings.KickOnClientTamper and criticalReportTypes[kind] then
		kickPlayer(
			player,
			state,
			"client tamper report: " .. kind,
			settings.TamperKickMessage or settings.KickMessage
		)
		return
	end

	if settings.KickOnClientScriptMissing and missingScriptReportTypes[kind] then
		kickPlayer(
			player,
			state,
			"client watchdog missing/broken report: " .. kind,
			settings.ClientScriptMissingKickMessage or settings.KickMessage
		)
	end
end

function ClientWatchdog.Init(context)
	Config = context.Config
	settings = Config.ClientWatchdog or {}
	enabled = isWatchdogEnabled()

	criticalReportTypes = buildLookup(settings.CriticalReportTypes)
	missingScriptReportTypes = buildLookup(settings.MissingScriptReportTypes)
	suspiciousReportTypes = buildLookup(settings.SuspiciousReportTypes)

	if not enabled then
		return false
	end

	ensureRemotes()
	return true
end

function ClientWatchdog.Start()
	if started or not enabled then
		return
	end

	started = true
	ensureRemotes()

	connections.heartbeat = heartbeatRemote.OnServerEvent:Connect(handleHeartbeat)
	connections.report = reportRemote.OnServerEvent:Connect(handleReport)

	for _, player in ipairs(Players:GetPlayers()) do
		ClientWatchdog.OnPlayerAdded(player)
	end

	debugLog("started")
end

function ClientWatchdog.Stop()
	started = false

	for key, connection in pairs(connections) do
		connection:Disconnect()
		connections[key] = nil
	end

	for player in pairs(states) do
		states[player] = nil
	end
end

function ClientWatchdog.OnPlayerAdded(player)
	if not enabled then
		return
	end

	local state = getOrCreateState(player)
	state.playerName = player.Name
	state.graceUntil = math.max(
		state.graceUntil or 0,
		now() + (settings.StartupGraceDuration or settings.HeartbeatTimeout or 6)
	)
	debugLog(("%s session=%s startup grace until %.2f")
		:format(player.Name, tostring(state.sessionId), state.graceUntil))
end

function ClientWatchdog.OnCharacterAdded(player)
	if not enabled then
		return
	end

	local state = getOrCreateState(player)
	local currentTime = now()
	state.lastCharacterAddedAt = currentTime
	state.graceUntil = math.max(
		state.graceUntil or 0,
		currentTime + (settings.RespawnGraceDuration or 4)
	)

	debugLog(("%s session=%s respawn grace until %.2f")
		:format(player.Name, tostring(state.sessionId), state.graceUntil))
end

function ClientWatchdog.OnPlayerRemoving(player)
	states[player] = nil
end

function ClientWatchdog.Update(dt)
	if not started or not enabled or settings.KickOnMissingHeartbeat ~= true then
		return
	end

	accumulator += dt
	local interval = settings.CheckInterval or 0.5
	if interval > 0 and accumulator < interval then
		return
	end
	accumulator = 0

	local currentTime = now()
	local timeout = settings.HeartbeatTimeout or 6

	for _, player in ipairs(Players:GetPlayers()) do
		local state = getOrCreateState(player)
		if state.kicked then
			continue
		end

		if currentTime < (state.graceUntil or 0) then
			continue
		end

		local elapsed = currentTime - (state.lastHeartbeatTime or state.joinedAt or currentTime)
		if elapsed > timeout then
			warn(("[ClientWatchdog] Timeout %s session=%s elapsed=%.2fs timeout=%.2fs graceUntil=%.2f heartbeats=%s reports=%s")
				:format(
					player.Name,
					tostring(state.sessionId),
					elapsed,
					timeout,
					state.graceUntil or 0,
					tostring(state.heartbeatCount or 0),
					tostring(state.reportCount or 0)
				))

			kickPlayer(
				player,
				state,
				("missing heartbeat for %.2fs, heartbeats=%s")
					:format(elapsed, tostring(state.heartbeatCount or 0)),
				settings.MissingHeartbeatKickMessage or settings.KickMessage
			)
		end
	end
end

function ClientWatchdog.GetState(player)
	return states[player]
end

return ClientWatchdog
