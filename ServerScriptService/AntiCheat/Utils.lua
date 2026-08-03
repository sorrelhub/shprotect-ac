-- Shared server-only helpers for safe character, humanoid, root, and physics checks.
-- Detectors should use these helpers instead of trusting client-provided state.

local Workspace = game:GetService("Workspace")
local Players = game:GetService("Players")

local Utils = {}

function Utils.GetCharacter(playerOrCharacter)
	if typeof(playerOrCharacter) ~= "Instance" then
		return nil
	end

	if playerOrCharacter:IsA("Player") then
		return playerOrCharacter.Character
	end

	if playerOrCharacter:IsA("Model") then
		return playerOrCharacter
	end

	return nil
end

function Utils.GetHumanoid(character)
	if typeof(character) ~= "Instance" or not character:IsA("Model") then
		return nil
	end

	return character:FindFirstChildOfClass("Humanoid")
end

function Utils.GetRootPart(character)
	if typeof(character) ~= "Instance" or not character:IsA("Model") then
		return nil
	end

	local root = character:FindFirstChild("HumanoidRootPart")
	if root and root:IsA("BasePart") then
		return root
	end

	return nil
end

function Utils.GetCharacterParts(playerOrCharacter)
	local character = Utils.GetCharacter(playerOrCharacter)
	if not character then
		return nil, nil, nil
	end

	local humanoid = Utils.GetHumanoid(character)
	local root = Utils.GetRootPart(character)

	if not humanoid or not root then
		return character, nil, nil
	end

	return character, humanoid, root
end

function Utils.GetHumanoidAndRoot(playerOrCharacter)
	local _, humanoid, root = Utils.GetCharacterParts(playerOrCharacter)

	return humanoid, root
end

function Utils.IsAlive(humanoid)
	return humanoid ~= nil and humanoid.Health > 0 and humanoid.Parent ~= nil
end

function Utils.IsFiniteNumber(value)
	return type(value) == "number" and value == value and math.abs(value) < math.huge
end

function Utils.IsFiniteVector3(value)
	return typeof(value) == "Vector3"
		and Utils.IsFiniteNumber(value.X)
		and Utils.IsFiniteNumber(value.Y)
		and Utils.IsFiniteNumber(value.Z)
end

function Utils.IsFiniteCFrame(value)
	if typeof(value) ~= "CFrame" then
		return false
	end

	return Utils.IsFiniteVector3(value.Position)
end

function Utils.IsValidForMovementChecks(playerOrCharacter)
	local character, humanoid, root = Utils.GetCharacterParts(playerOrCharacter)

	if not character or not humanoid or not root then
		return false, character, humanoid, root
	end

	if not Utils.IsAlive(humanoid) then
		return false, character, humanoid, root
	end

	if not character:IsDescendantOf(Workspace) then
		return false, character, humanoid, root
	end

	if not root:IsDescendantOf(Workspace) then
		return false, character, humanoid, root
	end

	if not Utils.IsFiniteVector3(root.Position) then
		return false, character, humanoid, root
	end

	return true, character, humanoid, root
end

function Utils.IsSolidPart(part)
	return typeof(part) == "Instance"
		and part:IsA("BasePart")
		and part.CanCollide
end

function Utils.GetCharacterAncestor(instance)
	if typeof(instance) ~= "Instance" then
		return nil
	end

	local current = instance
	while current and current ~= Workspace do
		if current:IsA("Model")
			and (
				Players:GetPlayerFromCharacter(current) ~= nil
				or current:FindFirstChildOfClass("Humanoid") ~= nil
				or current:FindFirstChild("HumanoidRootPart") ~= nil
			)
		then
			return current
		end

		current = current.Parent
	end

	return nil
end

function Utils.IsAccessoryPart(instance)
	if typeof(instance) ~= "Instance" then
		return false
	end

	local current = instance
	while current and current ~= Workspace do
		if current:IsA("Accessory") then
			return true
		end

		current = current.Parent
	end

	return false
end

function Utils.IsCharacterPart(instance)
	return Utils.GetCharacterAncestor(instance) ~= nil or Utils.IsAccessoryPart(instance)
end

function Utils.IsPlayerCharacterPart(instance)
	local character = Utils.GetCharacterAncestor(instance)
	if not character then
		return false
	end

	return Players:GetPlayerFromCharacter(character) ~= nil
end

function Utils.IsWorldObstacle(part)
	return Utils.IsSolidPart(part)
		and not Utils.IsCharacterPart(part)
		and not Utils.IsAccessoryPart(part)
end

function Utils.GetWorldObstacleIgnoreList(extraIgnore)
	local ignoreList = {}

	if typeof(extraIgnore) == "Instance" then
		table.insert(ignoreList, extraIgnore)
	end

	for _, player in ipairs(Players:GetPlayers()) do
		local character = player.Character
		if character then
			table.insert(ignoreList, character)
		end
	end

	for _, child in ipairs(Workspace:GetChildren()) do
		if child:IsA("Model")
			and (
				child:FindFirstChildOfClass("Humanoid") ~= nil
				or child:FindFirstChild("HumanoidRootPart") ~= nil
			)
		then
			table.insert(ignoreList, child)
		end
	end

	return ignoreList
end

Utils.GetPlayerCharacterIgnoreList = Utils.GetWorldObstacleIgnoreList

function Utils.MakeRaycastParams(ignoreInstance)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { ignoreInstance }
	params.IgnoreWater = true
	params.RespectCanCollide = true
	return params
end

function Utils.MakeWorldRaycastParams(ignoreInstance)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = Utils.GetWorldObstacleIgnoreList(ignoreInstance)
	params.IgnoreWater = true
	params.RespectCanCollide = true
	return params
end

function Utils.MakeOverlapParams(ignoreInstance, maxParts)
	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { ignoreInstance }
	params.MaxParts = maxParts or 20
	return params
end

function Utils.MakeWorldOverlapParams(ignoreInstance, maxParts)
	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = Utils.GetWorldObstacleIgnoreList(ignoreInstance)
	params.MaxParts = maxParts or 20
	return params
end

function Utils.GetPointPenetration(part, worldPoint)
	if not Utils.IsWorldObstacle(part) or not Utils.IsFiniteVector3(worldPoint) then
		return 0
	end

	local localPoint = part.CFrame:PointToObjectSpace(worldPoint)
	local halfSize = part.Size * 0.5

	local xDepth = halfSize.X - math.abs(localPoint.X)
	local yDepth = halfSize.Y - math.abs(localPoint.Y)
	local zDepth = halfSize.Z - math.abs(localPoint.Z)

	if xDepth <= 0 or yDepth <= 0 or zDepth <= 0 then
		return 0
	end

	return math.min(xDepth, yDepth, zDepth)
end

function Utils.IsInsideSolidGeometry(character, root, options)
	if typeof(character) ~= "Instance" or typeof(root) ~= "Instance" then
		return false, nil, 0
	end

	if not root:IsA("BasePart") then
		return false, nil, 0
	end

	options = options or {}

	local heightOffset = options.HeightOffset or 0
	local boxSize = options.BoxSize or root.Size
	local maxParts = options.MaxParts
	local sampleHalfHeight = options.SampleHalfHeight or (root.Size.Y * 0.25)
	local tolerance = options.PenetrationTolerance or 0

	local params = Utils.MakeWorldOverlapParams(character, maxParts)
	local checkCFrame = root.CFrame + Vector3.new(0, heightOffset, 0)
	local parts = Workspace:GetPartBoundsInBox(checkCFrame, boxSize, params)

	local basePoint = root.Position + Vector3.new(0, heightOffset, 0)
	local bestPart = nil
	local bestPenetration = 0

	for _, part in ipairs(parts) do
		if Utils.IsWorldObstacle(part) then
			local penetration = Utils.GetPointPenetration(part, basePoint)

			if sampleHalfHeight > 0 then
				penetration = math.max(
					penetration,
					Utils.GetPointPenetration(part, basePoint + Vector3.new(0, sampleHalfHeight, 0)),
					Utils.GetPointPenetration(part, basePoint - Vector3.new(0, sampleHalfHeight, 0))
				)
			end

			if penetration > bestPenetration then
				bestPart = part
				bestPenetration = penetration
			end
		end
	end

	if bestPart and bestPenetration >= tolerance then
		return true, bestPart, bestPenetration
	end

	return false, nil, 0
end

function Utils.HasHorizontalWallClearance(character, root, options)
	if typeof(character) ~= "Instance" or typeof(root) ~= "Instance" then
		return false
	end

	if not root:IsA("BasePart") then
		return false
	end

	options = options or {}

	local distance = options.Distance or 0
	if distance <= 0 then
		return true
	end

	local heights = options.Heights or { 0 }
	local normalYMax = options.NormalYMax or 0.35
	local params = Utils.MakeWorldRaycastParams(character)
	local directions = {
		Vector3.new(1, 0, 0),
		Vector3.new(-1, 0, 0),
		Vector3.new(0, 0, 1),
		Vector3.new(0, 0, -1),
		Vector3.new(1, 0, 1).Unit,
		Vector3.new(-1, 0, 1).Unit,
		Vector3.new(1, 0, -1).Unit,
		Vector3.new(-1, 0, -1).Unit,
	}

	for _, heightOffset in ipairs(heights) do
		local origin = root.Position + Vector3.new(0, heightOffset, 0)

		for _, direction in ipairs(directions) do
			local hit = Workspace:Raycast(origin, direction * distance, params)
			if hit and Utils.IsWorldObstacle(hit.Instance) and math.abs(hit.Normal.Y) <= normalYMax then
				return false, hit
			end
		end
	end

	return true, nil
end

function Utils.HasGroundSupport(character, root, options)
	if typeof(character) ~= "Instance" or typeof(root) ~= "Instance" then
		return false, nil
	end

	if not root:IsA("BasePart") then
		return false, nil
	end

	options = options or {}

	local distance = options.Distance or 4
	local radius = options.Radius or 0
	local minNormalY = options.MinNormalY or 0
	local diagonal = radius * 0.7
	local params = Utils.MakeWorldRaycastParams(character)
	local offsets = {
		Vector3.zero,
		Vector3.new(radius, 0, 0),
		Vector3.new(-radius, 0, 0),
		Vector3.new(0, 0, radius),
		Vector3.new(0, 0, -radius),
		Vector3.new(diagonal, 0, diagonal),
		Vector3.new(-diagonal, 0, diagonal),
		Vector3.new(diagonal, 0, -diagonal),
		Vector3.new(-diagonal, 0, -diagonal),
	}

	for _, offset in ipairs(offsets) do
		local hit = Workspace:Raycast(root.Position + offset, Vector3.new(0, -distance, 0), params)
		if hit and Utils.IsWorldObstacle(hit.Instance) and hit.Normal.Y >= minNormalY then
			return true, hit
		end
	end

	return false, nil
end

function Utils.IsInWater(character, root, options)
	if typeof(root) ~= "Instance" or not root:IsA("BasePart") then
		return false
	end

	options = options or {}

	local terrain = Workspace.Terrain
	if not terrain then
		return false
	end

	local size = options.Size or Vector3.new(4, 5, 4)
	local resolution = options.Resolution or 4
	local minOccupancy = options.MinOccupancy or 0.2
	local region = Region3.new(root.Position - size * 0.5, root.Position + size * 0.5)
	region = region:ExpandToGrid(resolution)

	local ok, materials, occupancies = pcall(function()
		return terrain:ReadVoxels(region, resolution)
	end)

	if not ok or type(materials) ~= "table" or type(occupancies) ~= "table" then
		return false
	end

	for x, column in ipairs(materials) do
		for y, row in ipairs(column) do
			for z, material in ipairs(row) do
				if material == Enum.Material.Water then
					local occupancy = occupancies[x] and occupancies[x][y] and occupancies[x][y][z] or 0
					if occupancy >= minOccupancy then
						return true
					end
				end
			end
		end
	end

	return false
end

function Utils.SafeGetFullName(instance)
	if typeof(instance) ~= "Instance" then
		return tostring(instance)
	end

	local ok, fullName = pcall(function()
		return instance:GetFullName()
	end)

	if ok then
		return fullName
	end

	return instance.Name
end

return Utils
