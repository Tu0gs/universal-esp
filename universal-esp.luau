--[[
	Universal ESP
	Works with R6, R15 and most custom rigs. Running it again replaces the old copy.

	= or End         master on/off
	Delete           unload
	Hold RightCtrl and press:
	  B box        V box style    F fill        N name       M name source
	  G distance   H health       K skeleton    L snapline   O snapline origin
	  J look dir   C chams        R radar       T team check
	  Y wall mode  P NPCs         U distance limit
]]

local Config = {
	Enabled = true,

	Box = true,
	BoxStyle = "Full", -- "Full" | "Corner"
	BoxFilled = true,
	Name = true,
	NameSource = "Display", -- "Display" | "Username"
	Distance = true,
	Health = true,
	HealthText = true,
	Skeleton = false,
	Snapline = false,
	SnapOrigin = "Bottom", -- "Bottom" | "Center" | "Top"
	LookDirection = false,
	LookLength = 6,
	Chams = true,
	Radar = false,
	RadarRadius = 90, -- pixels
	RadarRange = 300, -- studs

	TeamCheck = false, -- hide teammates
	HideDead = true,
	WallMode = "Color", -- "Off" | "Color" (recolor when blocked) | "Hide"
	NPCs = false,
	LimitDistance = false,
	MaxDistance = 600,

	TextSize = 13,
	FillOpacity = 0.24,

	Colors = {
		Visible = Color3.fromRGB(77, 163, 255),
		Blocked = Color3.fromRGB(240, 80, 80),
		Name = Color3.fromRGB(255, 255, 255),
		Distance = Color3.fromRGB(210, 220, 235),
		Skeleton = Color3.fromRGB(255, 255, 255),
		Snapline = Color3.fromRGB(255, 255, 255),
		Look = Color3.fromRGB(255, 200, 80),
	},
}

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local StarterGui = game:GetService("StarterGui")

local LocalPlayer = Players.LocalPlayer
local env: any = getgenv()
if env.UniversalESP then
	pcall(env.UniversalESP.Unload)
end

local BIND_NAME = "UniversalESP_Render"
local REFRESH_INTERVAL = 1
local WALL_INTERVAL = 0.15
local BLACK = Color3.new(0, 0, 0)
local LOW_HEALTH = Color3.fromRGB(255, 60, 60)
local FULL_HEALTH = Color3.fromRGB(80, 255, 120)

local BONES = {
	-- R15
	{ "Head", "UpperTorso" }, { "UpperTorso", "LowerTorso" },
	{ "UpperTorso", "LeftUpperArm" }, { "LeftUpperArm", "LeftLowerArm" }, { "LeftLowerArm", "LeftHand" },
	{ "UpperTorso", "RightUpperArm" }, { "RightUpperArm", "RightLowerArm" }, { "RightLowerArm", "RightHand" },
	{ "LowerTorso", "LeftUpperLeg" }, { "LeftUpperLeg", "LeftLowerLeg" }, { "LeftLowerLeg", "LeftFoot" },
	{ "LowerTorso", "RightUpperLeg" }, { "RightUpperLeg", "RightLowerLeg" }, { "RightLowerLeg", "RightFoot" },
	-- R6
	{ "Head", "Torso" }, { "Torso", "Left Arm" }, { "Torso", "Right Arm" },
	{ "Torso", "Left Leg" }, { "Torso", "Right Leg" },
}

local entries: { [Instance]: any } = {} -- keyed by Player or NPC Humanoid
local connections: { RBXScriptConnection } = {}
local npcConnections: { RBXScriptConnection } = {}
local highlightParent: Instance = (gethui and gethui()) or game:GetService("CoreGui")
local frameId = 0
local loaded = true

---------------------------------------------------------------- drawing pool

local function newPool()
	return { objects = {}, stamps = {}, shown = {} }
end

-- Fetches or creates an object and marks it as used this frame.
local function use(pool, key: string, class: string, zIndex: number): any
	local object = pool.objects[key]
	if not object then
		object = (Drawing.new :: any)(class)
		object.Visible = false
		object.ZIndex = zIndex
		pool.objects[key] = object
	end
	pool.stamps[key] = frameId
	return object
end

-- Shows what was used this frame and hides everything else.
local function flush(pool)
	for key, object in pool.objects do
		local visible = pool.stamps[key] == frameId
		if pool.shown[key] ~= visible then
			object.Visible = visible
			pool.shown[key] = visible
		end
	end
end

local function destroyPool(pool)
	for _, object in pool.objects do
		pcall(function()
			object:Remove()
		end)
	end
	table.clear(pool.objects)
end

local function drawLine(pool, key, from: Vector2, to: Vector2, color: Color3, thickness: number, zIndex: number)
	local line = use(pool, key, "Line", zIndex)
	line.From = from
	line.To = to
	line.Color = color
	line.Thickness = thickness
end

local function drawSquare(pool, key, position: Vector2, size: Vector2, color: Color3, filled: boolean, opacity: number, thickness: number, zIndex: number)
	local square = use(pool, key, "Square", zIndex)
	square.Position = position
	square.Size = size
	square.Color = color
	square.Filled = filled
	square.Transparency = opacity
	square.Thickness = thickness
end

local function drawText(pool, key, value: string, position: Vector2, color: Color3)
	local text = use(pool, key, "Text", 5)
	text.Text = value
	text.Position = position
	text.Color = color
	text.Size = Config.TextSize
	text.Center = true
	text.Outline = true
end

local radarPool = newPool()

---------------------------------------------------------------- targets

local function removeEntry(key: Instance)
	local entry = entries[key]
	if not entry then
		return
	end
	entries[key] = nil
	destroyPool(entry.pool)
	if entry.highlight then
		entry.highlight:Destroy()
	end
end

local function addEntry(key: Instance, player: Player?)
	if not entries[key] then
		entries[key] = {
			player = player,
			npcHumanoid = if player then nil else key,
			pool = newPool(),
			nextRefresh = 0,
			nextWall = 0,
			blocked = false,
			bones = {},
		}
	end
end

local function findCharacter(entry): Instance?
	if entry.npcHumanoid then
		return entry.npcHumanoid.Parent
	end
	local character = entry.player.Character
	if character and character.Parent then
		return character
	end
	-- Some games leave Player.Character empty and use a model named after the player.
	local model = workspace:FindFirstChild(entry.player.Name)
	return if model and model:IsA("Model") then model else nil
end

-- The slower per-character work: rig parts, box size and bones. Runs once a second.
local function refresh(entry, character: Instance)
	entry.character = character
	entry.humanoid = character:FindFirstChildOfClass("Humanoid")
	local root: any = character:FindFirstChild("HumanoidRootPart")
		or (character:IsA("Model") and character.PrimaryPart)
		or character:FindFirstChildWhichIsA("BasePart", true)
	entry.root = root
	entry.head = character:FindFirstChild("Head") or root
	if not root then
		return
	end

	-- Bounds in root space, using visible body parts only. This ignores accessories,
	-- held tools and invisible hitbox parts that would inflate the box.
	local low = Vector3.one * math.huge
	local high = -low
	local found = false
	for _, part in character:GetChildren() do
		if part:IsA("BasePart") and part.Transparency < 1 then
			local relative = root.CFrame:ToObjectSpace(part.CFrame)
			local half = part.Size / 2
			local right, up, look = relative.RightVector, relative.UpVector, relative.LookVector
			local extent = Vector3.new(
				math.abs(right.X) * half.X + math.abs(up.X) * half.Y + math.abs(look.X) * half.Z,
				math.abs(right.Y) * half.X + math.abs(up.Y) * half.Y + math.abs(look.Y) * half.Z,
				math.abs(right.Z) * half.X + math.abs(up.Z) * half.Y + math.abs(look.Z) * half.Z
			)
			low = low:Min(relative.Position - extent)
			high = high:Max(relative.Position + extent)
			found = true
		end
	end
	if found then
		entry.center = (low + high) / 2
		entry.half = (high - low) / 2
	else
		entry.center = Vector3.zero
		entry.half = Vector3.new(2, 3, 1)
	end

	table.clear(entry.bones)
	for _, bone in BONES do
		local a, b = character:FindFirstChild(bone[1]), character:FindFirstChild(bone[2])
		if a and b and a:IsA("BasePart") and b:IsA("BasePart") then
			table.insert(entry.bones, { a, b })
		end
	end
	if #entry.bones == 0 then -- custom rig: follow its joints instead
		for _, joint in character:GetDescendants() do
			if #entry.bones >= 24 then
				break
			end
			if joint:IsA("Motor6D") and joint.Part0 and joint.Part1 and joint.Part0 ~= root then
				table.insert(entry.bones, { joint.Part0, joint.Part1 })
			end
		end
	end
end

local function getHealth(entry): (number?, number)
	local humanoid = entry.humanoid
	if humanoid then
		return humanoid.Health, math.max(humanoid.MaxHealth, 1)
	end
	local health = entry.character:GetAttribute("Health")
	local maximum = entry.character:GetAttribute("MaxHealth")
	if type(health) == "number" then
		return health, if type(maximum) == "number" then math.max(maximum, 1) else 100
	end
	return nil, 100
end

local function isTeammate(player: Player?): boolean
	return player ~= nil and LocalPlayer.Team ~= nil and player.Team == LocalPlayer.Team
end

local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.IgnoreWater = true

local function isBlocked(entry, origin: Vector3): boolean
	local ignore: { Instance } = { entry.character }
	if LocalPlayer.Character then
		table.insert(ignore, LocalPlayer.Character)
	end
	rayParams.FilterDescendantsInstances = ignore
	return workspace:Raycast(origin, entry.head.Position - origin, rayParams) ~= nil
end

local function setChams(entry, color: Color3?)
	local highlight = entry.highlight
	if not color then
		if highlight then
			highlight.Enabled = false
		end
		return
	end
	if not highlight or not highlight.Parent then
		highlight = Instance.new("Highlight")
		highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
		highlight.FillTransparency = 0.65
		highlight.OutlineTransparency = 0.1
		highlight.Parent = highlightParent
		entry.highlight = highlight
	end
	highlight.Adornee = entry.character
	highlight.FillColor = color
	highlight.OutlineColor = color
	highlight.Enabled = true
end

---------------------------------------------------------------- rendering

local function projectBox(camera: Camera, entry): (Vector2?, Vector2?)
	local cframe: CFrame = entry.root.CFrame * CFrame.new(entry.center)
	if camera:WorldToViewportPoint(cframe.Position).Z <= 0 then
		return nil, nil
	end
	local half: Vector3 = entry.half
	local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
	for x = -1, 1, 2 do
		for y = -1, 1, 2 do
			for z = -1, 1, 2 do
				local point = camera:WorldToViewportPoint(cframe * Vector3.new(half.X * x, half.Y * y, half.Z * z))
				if point.Z > 0 then
					minX, maxX = math.min(minX, point.X), math.max(maxX, point.X)
					minY, maxY = math.min(minY, point.Y), math.max(maxY, point.Y)
				end
			end
		end
	end
	local viewport = camera.ViewportSize
	if minX == math.huge or maxX < 0 or maxY < 0 or minX > viewport.X or minY > viewport.Y then
		return nil, nil
	end
	return Vector2.new(math.floor(minX), math.floor(minY)), Vector2.new(math.ceil(maxX), math.ceil(maxY))
end

local function drawCorners(pool, low: Vector2, high: Vector2, color: Color3)
	local length = math.max(3, math.min(high.X - low.X, high.Y - low.Y) * 0.25)
	local index = 0
	for _, corner in {
		{ low.X, low.Y, 1, 1 }, { high.X, low.Y, -1, 1 },
		{ low.X, high.Y, 1, -1 }, { high.X, high.Y, -1, -1 },
	} do
		local from = Vector2.new(corner[1], corner[2])
		for _, to in { from + Vector2.new(corner[3] * length, 0), from + Vector2.new(0, corner[4] * length) } do
			index += 1
			drawLine(pool, "cornerBack" .. index, from, to, BLACK, 3, 2)
			drawLine(pool, "corner" .. index, from, to, color, 1, 3)
		end
	end
end

local function drawRadarBase(camera: Camera): Vector2
	local radius = Config.RadarRadius
	local center = Vector2.new(radius + 20, camera.ViewportSize.Y / 2)
	for _, info in { { "fill", true, 0.5, BLACK }, { "ring", false, 1, Config.Colors.Visible } } do
		local circle = use(radarPool, info[1] :: string, "Circle", if info[2] then 1 else 2)
		circle.Position = center
		circle.Radius = radius
		circle.Filled = info[2]
		circle.Transparency = info[3]
		circle.Color = info[4]
		circle.Thickness = 1
	end
	local me = use(radarPool, "me", "Circle", 4)
	me.Position, me.Radius, me.Filled, me.Color = center, 3, true, Color3.new(1, 1, 1)
	return center
end

local function drawRadarDot(entry, camera: Camera, center: Vector2, origin: Vector3, color: Color3)
	local look = camera.CFrame.LookVector
	local flat = Vector2.new(look.X, look.Z)
	if flat.Magnitude < 0.001 then
		return
	end
	flat = flat.Unit
	local delta = entry.root.Position - origin
	local forward = delta.X * flat.X + delta.Z * flat.Y
	local side = delta.Z * flat.X - delta.X * flat.Y
	local offset = Vector2.new(side, -forward) * (Config.RadarRadius / Config.RadarRange)
	local limit = Config.RadarRadius - 4
	if offset.Magnitude > limit then
		offset = offset.Unit * limit
	end
	local dot = use(entry.pool, "radar", "Circle", 3)
	dot.Position, dot.Radius, dot.Filled, dot.Color = center + offset, 3, true, color
end

-- Returns false when the target should be hidden entirely.
local function drawEntry(entry, camera: Camera, now: number, origin: Vector3, radarCenter: Vector2?): boolean
	if Config.TeamCheck and isTeammate(entry.player) then
		return false
	end

	if now >= entry.nextRefresh or not entry.character or not entry.character.Parent
		or (entry.player and entry.player.Character and entry.player.Character ~= entry.character) then
		local character = findCharacter(entry)
		if not character then
			entry.character = nil
			return false
		end
		entry.nextRefresh = now + REFRESH_INTERVAL + math.random() * 0.25
		refresh(entry, character)
	end
	if not entry.root or not entry.root:IsDescendantOf(workspace) then
		return false
	end

	local health, maxHealth = getHealth(entry)
	if Config.HideDead and health and health <= 0 then
		return false
	end
	local distance = (entry.root.Position - origin).Magnitude
	if Config.LimitDistance and distance > Config.MaxDistance then
		return false
	end

	if Config.WallMode == "Off" then
		entry.blocked = false
	elseif now >= entry.nextWall then
		entry.nextWall = now + WALL_INTERVAL
		entry.blocked = isBlocked(entry, camera.CFrame.Position)
	end
	if entry.blocked and Config.WallMode == "Hide" then
		return false
	end

	local colors, pool = Config.Colors, entry.pool
	local color = if entry.blocked then colors.Blocked else colors.Visible
	setChams(entry, if Config.Chams then color else nil)
	if radarCenter then
		drawRadarDot(entry, camera, radarCenter, origin, color)
	end

	local low, high = projectBox(camera, entry)
	if not low or not high then
		return true
	end
	local size = high - low
	local middle = (low.X + high.X) / 2

	if Config.Box then
		if Config.BoxFilled then
			drawSquare(pool, "fill", low, size, color, true, Config.FillOpacity, 1, 1)
		end
		if Config.BoxStyle == "Corner" then
			drawCorners(pool, low, high, color)
		else
			drawSquare(pool, "boxBack", low, size, BLACK, false, 1, 3, 2)
			drawSquare(pool, "box", low, size, color, false, 1, 1, 3)
		end
	end

	if Config.Name then
		local owner: any = entry.player
		local name = if not owner then entry.character.Name
			elseif Config.NameSource == "Username" then owner.Name
			else owner.DisplayName
		drawText(pool, "name", name, Vector2.new(middle, low.Y - Config.TextSize - 4), colors.Name)
	end
	if Config.Distance then
		drawText(pool, "distance", string.format("%d studs", distance), Vector2.new(middle, high.Y + 2), colors.Distance)
	end

	if Config.Health and health then
		local ratio = math.clamp(health / maxHealth, 0, 1)
		local healthColor = LOW_HEALTH:Lerp(FULL_HEALTH, ratio)
		local barHeight = size.Y * ratio
		drawSquare(pool, "healthBack", Vector2.new(low.X - 7, low.Y - 1), Vector2.new(4, size.Y + 2), BLACK, true, 1, 1, 2)
		drawSquare(pool, "health", Vector2.new(low.X - 6, high.Y - barHeight), Vector2.new(2, barHeight), healthColor, true, 1, 1, 3)
		if Config.HealthText and ratio < 1 then
			drawText(pool, "healthText", tostring(math.ceil(health)), Vector2.new(low.X - 20, high.Y - barHeight - 6), healthColor)
		end
	end

	if Config.Skeleton then
		for index, bone in entry.bones do
			local a = camera:WorldToViewportPoint(bone[1].Position)
			local b = camera:WorldToViewportPoint(bone[2].Position)
			if a.Z > 0 and b.Z > 0 then
				drawLine(pool, "bone" .. index, Vector2.new(a.X, a.Y), Vector2.new(b.X, b.Y), colors.Skeleton, 1, 4)
			end
		end
	end

	if Config.LookDirection then
		local head = entry.head
		local a = camera:WorldToViewportPoint(head.Position)
		local b = camera:WorldToViewportPoint(head.Position + head.CFrame.LookVector * Config.LookLength)
		if a.Z > 0 and b.Z > 0 then
			drawLine(pool, "look", Vector2.new(a.X, a.Y), Vector2.new(b.X, b.Y), colors.Look, 1, 4)
		end
	end

	if Config.Snapline then
		local viewport = camera.ViewportSize
		local y = if Config.SnapOrigin == "Top" then 0
			elseif Config.SnapOrigin == "Center" then viewport.Y / 2
			else viewport.Y
		drawLine(pool, "snap", Vector2.new(viewport.X / 2, y), Vector2.new(middle, high.Y), colors.Snapline, 1, 1)
	end
	return true
end

local function render()
	local camera = workspace.CurrentCamera
	if not camera then
		return
	end
	frameId += 1
	local now = os.clock()
	local character = LocalPlayer.Character
	local myRoot = character and character:FindFirstChild("HumanoidRootPart")
	local origin = if myRoot and myRoot:IsA("BasePart") then myRoot.Position else camera.CFrame.Position
	local radarCenter = if Config.Enabled and Config.Radar then drawRadarBase(camera) else nil

	for _, entry in entries do
		if not (Config.Enabled and drawEntry(entry, camera, now, origin, radarCenter)) then
			setChams(entry, nil)
		end
		flush(entry.pool)
	end
	flush(radarPool)
end

---------------------------------------------------------------- NPC tracking

local function considerNPC(instance: Instance)
	if not instance:IsA("Humanoid") then
		return
	end
	local model = instance.Parent
	if model and model:IsA("Model") and model ~= LocalPlayer.Character
		and model.Name ~= LocalPlayer.Name
		and not Players:GetPlayerFromCharacter(model)
		and not Players:FindFirstChild(model.Name) then
		addEntry(instance, nil)
	end
end

local function setNPCs(enabled: boolean)
	Config.NPCs = enabled
	for _, connection in npcConnections do
		connection:Disconnect()
	end
	table.clear(npcConnections)
	if not enabled then
		for key in table.clone(entries) do
			if not key:IsA("Player") then
				removeEntry(key)
			end
		end
		return
	end
	table.insert(npcConnections, workspace.DescendantAdded:Connect(function(instance)
		if instance:IsA("Humanoid") then
			task.delay(0.5, function() -- let Player.Character get assigned first
				if loaded and Config.NPCs and instance:IsDescendantOf(workspace) then
					considerNPC(instance)
				end
			end)
		end
	end))
	table.insert(npcConnections, workspace.DescendantRemoving:Connect(function(instance)
		if entries[instance] then
			removeEntry(instance)
		end
	end))
	for _, instance in workspace:GetDescendants() do
		considerNPC(instance)
	end
end

---------------------------------------------------------------- controls

local function notify(message: string)
	pcall(function()
		StarterGui:SetCore("SendNotification", { Title = "Universal ESP", Text = message, Duration = 2 })
	end)
end

local function unload()
	if not loaded then
		return
	end
	loaded = false
	RunService:UnbindFromRenderStep(BIND_NAME)
	for _, connection in connections do
		connection:Disconnect()
	end
	for _, connection in npcConnections do
		connection:Disconnect()
	end
	for key in table.clone(entries) do
		removeEntry(key)
	end
	destroyPool(radarPool)
	env.UniversalESP = nil
end

local TOGGLES: { [Enum.KeyCode]: string } = {
	[Enum.KeyCode.B] = "Box",
	[Enum.KeyCode.F] = "BoxFilled",
	[Enum.KeyCode.N] = "Name",
	[Enum.KeyCode.G] = "Distance",
	[Enum.KeyCode.H] = "Health",
	[Enum.KeyCode.K] = "Skeleton",
	[Enum.KeyCode.L] = "Snapline",
	[Enum.KeyCode.J] = "LookDirection",
	[Enum.KeyCode.C] = "Chams",
	[Enum.KeyCode.R] = "Radar",
	[Enum.KeyCode.T] = "TeamCheck",
	[Enum.KeyCode.U] = "LimitDistance",
}

local CYCLES: { [Enum.KeyCode]: { key: string, values: { string } } } = {
	[Enum.KeyCode.V] = { key = "BoxStyle", values = { "Full", "Corner" } },
	[Enum.KeyCode.M] = { key = "NameSource", values = { "Display", "Username" } },
	[Enum.KeyCode.O] = { key = "SnapOrigin", values = { "Bottom", "Center", "Top" } },
	[Enum.KeyCode.Y] = { key = "WallMode", values = { "Off", "Color", "Hide" } },
}

local settings: any = Config

local function report(name: string)
	local value = settings[name]
	notify(name .. ": " .. (if type(value) == "boolean" then (if value then "ON" else "OFF") else tostring(value)))
end

table.insert(connections, UserInputService.InputBegan:Connect(function(input)
	if UserInputService:GetFocusedTextBox() then
		return
	end
	local key = input.KeyCode
	if key == Enum.KeyCode.End or key == Enum.KeyCode.Equals then
		Config.Enabled = not Config.Enabled
		report("Enabled")
	elseif key == Enum.KeyCode.Delete then
		unload()
		notify("Unloaded")
	elseif UserInputService:IsKeyDown(Enum.KeyCode.RightControl) then
		local toggle, cycle = TOGGLES[key], CYCLES[key]
		if toggle then
			settings[toggle] = not settings[toggle]
			report(toggle)
		elseif cycle then
			local index = table.find(cycle.values, settings[cycle.key]) or 0
			settings[cycle.key] = cycle.values[index % #cycle.values + 1]
			report(cycle.key)
		elseif key == Enum.KeyCode.P then
			setNPCs(not Config.NPCs)
			report("NPCs")
		end
	end
end))

table.insert(connections, Players.PlayerAdded:Connect(function(player)
	addEntry(player, player)
end))
table.insert(connections, Players.PlayerRemoving:Connect(removeEntry))
for _, player in Players:GetPlayers() do
	if player ~= LocalPlayer then
		addEntry(player, player)
	end
end
if Config.NPCs then
	setNPCs(true)
end

env.UniversalESP = { Config = Config, Unload = unload }
RunService:BindToRenderStep(BIND_NAME, Enum.RenderPriority.Last.Value, render)
notify("Loaded. [=] or [End] on/off, [Delete] unload")
