-- Server-side chat logger.
-- Mirrors player chat into the server output without trusting client-side code.

local Players = game:GetService("Players")
local TextChatService = game:GetService("TextChatService")

local playerConnections = {}
local recentMessages = {}
local textChatConnection = nil

local function cleanupRecent(now)
	for key, timestamp in pairs(recentMessages) do
		if (now - timestamp) > 2 then
			recentMessages[key] = nil
		end
	end
end

local function logChat(player, message)
	if not player or type(message) ~= "string" then
		return
	end

	local cleanMessage = message:gsub("[\r\n]", " ")
	local now = os.clock()
	local dedupeKey = tostring(player.UserId) .. "\0" .. cleanMessage

	if recentMessages[dedupeKey] and (now - recentMessages[dedupeKey]) < 0.35 then
		return
	end

	recentMessages[dedupeKey] = now
	cleanupRecent(now)

	print(("[Chat] %s: %s"):format(player.Name, cleanMessage))
end

local function hookPlayer(player)
	if playerConnections[player] then
		return
	end

	playerConnections[player] = player.Chatted:Connect(function(message)
		logChat(player, message)
	end)
end

local function unhookPlayer(player)
	local connection = playerConnections[player]
	if connection then
		connection:Disconnect()
		playerConnections[player] = nil
	end
end

local function hookTextChatService()
	local ok, messageReceived = pcall(function()
		return TextChatService.MessageReceived
	end)

	if not ok or typeof(messageReceived) ~= "RBXScriptSignal" then
		return
	end

	local connectOk, connection = pcall(function()
		return messageReceived:Connect(function(textChatMessage)
			local textSource = textChatMessage.TextSource
			if not textSource then
				return
			end

			local player = Players:GetPlayerByUserId(textSource.UserId)
			if player then
				logChat(player, textChatMessage.Text or "")
			end
		end)
	end)

	if connectOk then
		textChatConnection = connection
	end
end

for _, player in ipairs(Players:GetPlayers()) do
	hookPlayer(player)
end

Players.PlayerAdded:Connect(hookPlayer)
Players.PlayerRemoving:Connect(unhookPlayer)
hookTextChatService()

script.Destroying:Connect(function()
	for player in pairs(playerConnections) do
		unhookPlayer(player)
	end

	if textChatConnection then
		textChatConnection:Disconnect()
		textChatConnection = nil
	end
end)
