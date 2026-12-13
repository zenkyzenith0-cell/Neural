-- BattlegroundsAI Proximity PvP Agent (Luau)
-- Singleton seguro + cache de pesos + UI básica + trava de alvo estável

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local HttpService = game:GetService("HttpService")
local CoreGui = game:GetService("CoreGui")

local LocalPlayer = Players.LocalPlayer
local env = (type(getgenv) == "function" and getgenv()) or _G

-- Encerra instância anterior automaticamente para evitar crash em re-execução
if type(env.BattlegroundsAI_Cleanup) == "function" then
	pcall(env.BattlegroundsAI_Cleanup)
end

local CONFIG = {
	ENGAGE_RADIUS = 90.0,       -- Raio para iniciar PvP (studs)
	DISENGAGE_RADIUS = 135.0,   -- Solta o alvo se fugir além disso
	COMBAT_COMMIT_DIST = 45.0,  -- Enquanto alvo estiver <= 45 studs, não troca
	THREAT_SWITCH_DIST = 18.0,  -- Só troca se alvo fugiu (> 45) e outro colou (<= 18)
	MIN_LOCK_TIME = 4.0,        -- Tempo mínimo travado no mesmo alvo (segundos)
	INFERENCE_HZ = 25.0,        -- Taxa de inferência (evita sobrecarga/crash)
	INCLUDE_DUMMIES = false,
	WHITELIST = {},
}

local WEIGHTS_JSON_URLS = {
	"https://raw.githubusercontent.com/zenkyzenith0-cell/Neural/main/policy_weights.json",
	"https://raw.githubusercontent.com/zenkyzenith0-cell/Neural/master/policy_weights.json",
}

local function loadWeights()
	if type(env.BattlegroundsAI_PolicyCache) == "table" and env.BattlegroundsAI_PolicyCache.layers then
		print("[BattlegroundsAI] Pesos carregados do cache em memória")
		return env.BattlegroundsAI_PolicyCache
	end

	for _, url in ipairs(WEIGHTS_JSON_URLS) do
		local okGet, body = pcall(function()
			return game:HttpGet(url)
		end)
		if okGet and type(body) == "string" and #body > 100 and string.sub(body, 1, 1) == "{" then
			local okDec, data = pcall(function()
				return HttpService:JSONDecode(body)
			end)
			if okDec and type(data) == "table" and data.layers then
				env.BattlegroundsAI_PolicyCache = data
				print("[BattlegroundsAI] Pesos JSON carregados de:", url)
				return data
			end
		end
	end

	if script and script.Parent then
		local mod = script.Parent:FindFirstChild("policy_weights")
		if mod then
			return require(mod)
		end
	end

	error("[BattlegroundsAI] Falha ao baixar policy_weights.json")
end

local Policy = loadWeights()

local C = {
	MAX_HP = 100.0,
	S1_COOLDOWN = 17.0,
	S2_COOLDOWN = 15.0,
	S3_COOLDOWN = 18.0,
	S4_COOLDOWN = 18.0,
	FRONT_DASH_COOLDOWN = 5.0,
	SIDE_DASH_COOLDOWN = 2.0,
	EVASIVE_COOLDOWN = 25.0,
	M1_CHAIN_COOLDOWN = 1.25,
	M1_COMBO_RESET_WINDOW = 0.85,
	S3_WINDUP = 0.47,
	S3_SPRINT_MAX = 1.20,
	M1_RESET_MIN_Y = 1.0,
	M1_RESET_MAX_Y = 7.2,
	M1_RESET_MAX_VY = 18.0,
	YAW_TURN_RATE = 10.0,
	S4_RADIUS = 11.0,
}

local FRAME_DIM = 28
local STACK_FRAMES = 4
local OBS_DIM = FRAME_DIM * STACK_FRAMES

local enabled = true
local killed = false
local floorY = nil
local currentTargetChar = nil
local targetLockedAt = 0.0
local inferAccum = 0.0
local frameStack = {}

local timers = {
	skillCd = { 0.0, 0.0, 0.0, 0.0 },
	frontDashCd = 0.0,
	sideDashCd = 0.0,
	evasiveCd = 0.0,
	m1Step = 0,
	m1ComboTimer = 0.0,
	m1Cooldown = 0.0,
	s3RecastTimer = 0.0,
	s3WindupTimer = 0.0,
	busyTimer = 0.0,
}

local heldKeys = {}

local function setKey(keyCode, down)
	local prev = heldKeys[keyCode] == true
	if prev == down then
		return
	end
	heldKeys[keyCode] = down
	VirtualInputManager:SendKeyEvent(down, keyCode, false, game)
end

local function tapKey(keyCode)
	VirtualInputManager:SendKeyEvent(true, keyCode, false, game)
	VirtualInputManager:SendKeyEvent(false, keyCode, false, game)
end

local function releaseAllKeys()
	for keyCode, isDown in pairs(heldKeys) do
		if isDown then
			VirtualInputManager:SendKeyEvent(false, keyCode, false, game)
			heldKeys[keyCode] = false
		end
	end
end

local function doM1Click()
	if type(mouse1click) == "function" then
		mouse1click()
	else
		VirtualInputManager:SendMouseButtonEvent(0, 0, 0, true, game, 1)
		VirtualInputManager:SendMouseButtonEvent(0, 0, 0, false, game, 1)
	end
end

local function clamp(x, lo, hi)
	if x < lo then
		return lo
	elseif x > hi then
		return hi
	end
	return x
end

local function hasFlag(char, names)
	for _, n in ipairs(names) do
		if char:GetAttribute(n) == true then
			return true
		end
		local child = char:FindFirstChild(n)
		if child then
			if child:IsA("BoolValue") then
				if child.Value then
					return true
				end
			else
				return true
			end
		end
	end
	return false
end

local function readCharState(char, hum)
	local humState = hum:GetState()
	local isRagdoll = (humState == Enum.HumanoidStateType.Physics)
		or (humState == Enum.HumanoidStateType.FallingDown)
		or (humState == Enum.HumanoidStateType.Ragdoll)
		or hum.PlatformStand
		or hasFlag(char, { "Ragdoll", "Ragdolled", "IsRagdoll" })

	local isBlock = hasFlag(char, { "Blocking", "Block", "IsBlocking" })
	local isHitstun = hasFlag(char, { "Stun", "Stunned", "Hitstun", "NoAction" })
	local isBusy = hasFlag(char, { "Attacking", "UsingMove", "Dashing", "Busy", "InMove" })

	return isHitstun, isRagdoll, isBlock, isBusy
end

local function isValidTarget(char)
	if not char or not char.Parent then
		return false, nil, nil
	end
	local r = char:FindFirstChild("HumanoidRootPart")
	local h = char:FindFirstChildOfClass("Humanoid")
	if not r or not h or h.Health <= 0 then
		return false, nil, nil
	end
	if char:FindFirstChildOfClass("ForceField") then
		return false, nil, nil
	end
	return true, r, h
end

-- Trava no alvo escolhido até finalizar ou ele fugir; só troca em emergência real
local function findNearbyOpponent(myChar, myRoot)
	local myPos = myRoot.Position
	local now = os.clock()

	local lockedChar, lockedRoot, lockedHum, lockedDist = nil, nil, nil, math.huge
	if currentTargetChar then
		local ok, r, h = isValidTarget(currentTargetChar)
		if ok then
			local d = (r.Position - myPos).Magnitude
			if d <= CONFIG.DISENGAGE_RADIUS then
				lockedChar, lockedRoot, lockedHum, lockedDist = currentTargetChar, r, h, d
			end
		end
	end

	-- Se já tem alvo travado em combate próximo ou dentro do tempo mínimo, mantém o foco
	if lockedChar then
		local lockAge = now - targetLockedAt
		if lockedDist <= CONFIG.COMBAT_COMMIT_DIST or lockAge < CONFIG.MIN_LOCK_TIME then
			return lockedChar, lockedRoot, lockedHum, lockedDist
		end
	end

	local bestChar, bestRoot, bestHum = nil, nil, nil
	local bestDist = CONFIG.ENGAGE_RADIUS

	for _, plr in ipairs(Players:GetPlayers()) do
		if plr ~= LocalPlayer and not CONFIG.WHITELIST[plr.Name] and plr.Character then
			local ok, r, h = isValidTarget(plr.Character)
			if ok then
				local d = (r.Position - myPos).Magnitude
				if d < bestDist then
					bestDist = d
					bestChar, bestRoot, bestHum = plr.Character, r, h
				end
			end
		end
	end

	if not bestChar and CONFIG.INCLUDE_DUMMIES then
		local liveFolder = workspace:FindFirstChild("Live") or workspace
		for _, obj in ipairs(liveFolder:GetChildren()) do
			if obj:IsA("Model") and obj ~= myChar then
				local ok, r, h = isValidTarget(obj)
				if ok then
					local d = (r.Position - myPos).Magnitude
					if d < bestDist then
						bestDist = d
						bestChar, bestRoot, bestHum = obj, r, h
					end
				end
			end
		end
	end

	if lockedChar then
		-- Só troca se o alvo atual se afastou (> COMBAT_COMMIT_DIST) e outro player colou (<= THREAT_SWITCH_DIST)
		if bestChar and bestChar ~= lockedChar and bestDist <= CONFIG.THREAT_SWITCH_DIST then
			return bestChar, bestRoot, bestHum, bestDist
		end
		return lockedChar, lockedRoot, lockedHum, lockedDist
	end

	return bestChar, bestRoot, bestHum, bestDist
end

local function readSuppressionDanger(myPos)
	local fxFolder = workspace:FindFirstChild("Effects") or workspace:FindFirstChild("Thrown")
	if not fxFolder then
		return 0.0
	end
	for _, obj in ipairs(fxFolder:GetChildren()) do
		local lname = string.lower(obj.Name)
		if string.find(lname, "suppress") or string.find(lname, "ratio") or string.find(lname, "7:3") then
			local pos = nil
			if obj:IsA("BasePart") then
				pos = obj.Position
			elseif obj:IsA("Model") and obj.PrimaryPart then
				pos = obj.PrimaryPart.Position
			end
			if pos then
				local dx = pos.X - myPos.X
				local dz = pos.Z - myPos.Z
				if math.sqrt(dx * dx + dz * dz) <= C.S4_RADIUS + 4.0 then
					return 1.0
				end
			end
		end
	end
	return 0.0
end

local function updateTimers(dt)
	for i = 1, 4 do
		timers.skillCd[i] = math.max(0.0, timers.skillCd[i] - dt)
	end
	timers.frontDashCd = math.max(0.0, timers.frontDashCd - dt)
	timers.sideDashCd = math.max(0.0, timers.sideDashCd - dt)
	timers.evasiveCd = math.max(0.0, timers.evasiveCd - dt)
	timers.m1Cooldown = math.max(0.0, timers.m1Cooldown - dt)
	timers.busyTimer = math.max(0.0, timers.busyTimer - dt)

	if timers.m1ComboTimer > 0.0 then
		timers.m1ComboTimer -= dt
		if timers.m1ComboTimer <= 0.0 then
			timers.m1Step = 0
		end
	end

	if timers.s3WindupTimer > 0.0 then
		timers.s3WindupTimer -= dt
		if timers.s3WindupTimer <= 0.0 then
			timers.s3RecastTimer = C.S3_SPRINT_MAX
		end
	elseif timers.s3RecastTimer > 0.0 then
		timers.s3RecastTimer = math.max(0.0, timers.s3RecastTimer - dt)
	end
end

local function buildFrame(myChar, myRoot, myHum, oppChar, oppRoot, oppHum)
	local myPos = myRoot.Position
	local oppPos = oppRoot.Position

	if floorY == nil or (myHum.FloorMaterial ~= Enum.Material.Air and myPos.Y < floorY + 2.0) then
		floorY = myPos.Y
	end

	local meY = math.max(0.0, myPos.Y - floorY)
	local oppY = math.max(0.0, oppPos.Y - floorY)

	local look = myRoot.CFrame.LookVector
	local fx, fz = look.X, look.Z
	local flen = math.sqrt(fx * fx + fz * fz)
	if flen > 1e-6 then
		fx, fz = fx / flen, fz / flen
	else
		fx, fz = 0.0, -1.0
	end
	local rx, rz = -fz, fx

	local dx = oppPos.X - myPos.X
	local dz = oppPos.Z - myPos.Z
	local dist = math.sqrt(dx * dx + dz * dz)

	local localFwd = dx * fx + dz * fz
	local localRight = dx * rx + dz * rz
	local relFwd = localFwd / 50.0
	local relRight = localRight / 50.0
	local angToOpp = math.atan2(localRight, localFwd)

	local oppHp = clamp(oppHum.Health / math.max(1.0, oppHum.MaxHealth), 0.0, 1.0)
	local selfHp = clamp(myHum.Health / math.max(1.0, myHum.MaxHealth), 0.0, 1.0)

	local meHitstun, meRagdoll, meBlock, meBusyFlag = readCharState(myChar, myHum)
	local _, oppRagdoll, oppBlock, oppAtkFlag = readCharState(oppChar, oppHum)
	local meBusy = meBusyFlag or (timers.busyTimer > 0.0)

	local oppVy = oppRoot.AssemblyLinearVelocity.Y
	local inResetWin = oppRagdoll
		and (oppY >= C.M1_RESET_MIN_Y)
		and (oppY <= C.M1_RESET_MAX_Y)
		and (oppVy <= C.M1_RESET_MAX_VY)

	local danger = readSuppressionDanger(myPos)

	return {
		clamp(relFwd, -2.0, 2.0),
		clamp(relRight, -2.0, 2.0),
		clamp(oppY / 16.0, 0.0, 1.5),
		clamp(dist / 60.0, 0.0, 2.0),
		math.sin(angToOpp),
		math.cos(angToOpp),
		oppHp,
		selfHp,
		clamp(meY / 16.0, 0.0, 1.5),
		timers.skillCd[1] / C.S1_COOLDOWN,
		timers.skillCd[2] / C.S2_COOLDOWN,
		timers.skillCd[3] / C.S3_COOLDOWN,
		timers.skillCd[4] / C.S4_COOLDOWN,
		(timers.s3RecastTimer > 0.0) and 1.0 or 0.0,
		timers.frontDashCd / C.FRONT_DASH_COOLDOWN,
		timers.sideDashCd / C.SIDE_DASH_COOLDOWN,
		timers.evasiveCd / C.EVASIVE_COOLDOWN,
		timers.m1Step / 3.0,
		timers.m1Cooldown / C.M1_CHAIN_COOLDOWN,
		meHitstun and 1.0 or 0.0,
		meRagdoll and 1.0 or 0.0,
		meBlock and 1.0 or 0.0,
		meBusy and 1.0 or 0.0,
		oppBlock and 1.0 or 0.0,
		oppRagdoll and 1.0 or 0.0,
		oppAtkFlag and 1.0 or 0.0,
		inResetWin and 1.0 or 0.0,
		clamp(danger, 0.0, 1.0),
	}
end

local function stackObs(frame)
	if #frameStack == 0 then
		for i = 1, STACK_FRAMES do
			frameStack[i] = frame
		end
	else
		table.remove(frameStack, 1)
		frameStack[STACK_FRAMES] = frame
	end

	local obs = table.create(OBS_DIM)
	local idx = 1
	for f = 1, STACK_FRAMES do
		local fr = frameStack[f]
		for j = 1, FRAME_DIM do
			obs[idx] = fr[j]
			idx += 1
		end
	end

	local norm = Policy.norm
	if norm ~= nil then
		local mean = norm.mean
		local var = norm.var
		local eps = norm.epsilon
		local clipObs = norm.clip_obs
		for i = 1, OBS_DIM do
			local v = (obs[i] - mean[i]) / math.sqrt(var[i] + eps)
			obs[i] = clamp(v, -clipObs, clipObs)
		end
	end

	return obs
end

local function predictAction(obs)
	local x = obs
	local layers = Policy.layers

	for l = 1, #layers do
		local layer = layers[l]
		local weight = layer.weight
		local bias = layer.bias
		local outDim = layer.out_features
		local inDim = layer.in_features
		local act = layer.activation

		local y = table.create(outDim)
		for i = 1, outDim do
			local row = weight[i]
			local acc = bias[i]
			for j = 1, inDim do
				acc += row[j] * x[j]
			end
			if act == "relu" then
				if acc < 0.0 then
					acc = 0.0
				end
			elseif act == "tanh" then
				acc = math.tanh(acc)
			end
			y[i] = acc
		end
		x = y
	end

	local nvec = Policy.action_nvec
	local actions = table.create(#nvec)
	local offset = 0
	for h = 1, #nvec do
		local size = nvec[h]
		local bestIdx = 0
		local bestVal = x[offset + 1]
		for k = 2, size do
			local v = x[offset + k]
			if v > bestVal then
				bestVal = v
				bestIdx = k - 1
			end
		end
		actions[h] = bestIdx
		offset += size
	end

	return actions[1], actions[2], actions[3], actions[4]
end

local function applyCameraYaw(aYaw, myRoot, oppRoot, dt)
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end

	local camPos = cam.CFrame.Position
	if aYaw == 0 then
		local target = Vector3.new(oppRoot.Position.X, camPos.Y, oppRoot.Position.Z)
		if (target - camPos).Magnitude > 1e-3 then
			cam.CFrame = CFrame.lookAt(camPos, target)
		end
	elseif aYaw == 1 then
		cam.CFrame = cam.CFrame * CFrame.Angles(0, C.YAW_TURN_RATE * dt, 0)
	elseif aYaw == 2 then
		cam.CFrame = cam.CFrame * CFrame.Angles(0, -C.YAW_TURN_RATE * dt, 0)
	elseif aYaw == 3 then
		local toOpp = oppRoot.Position - myRoot.Position
		local baseYaw = math.atan2(toOpp.X, toOpp.Z)
		local targetYaw = baseYaw + math.pi * 0.75
		local dir = Vector3.new(math.sin(targetYaw), 0, math.cos(targetYaw))
		cam.CFrame = CFrame.lookAt(camPos, camPos + dir)
	end
end

local function executeAction(aFwd, aStr, aYaw, aAct, myRoot, oppRoot, meRagdoll, dt)
	setKey(Enum.KeyCode.W, aFwd == 2)
	setKey(Enum.KeyCode.S, aFwd == 0)
	setKey(Enum.KeyCode.D, aStr == 2)
	setKey(Enum.KeyCode.A, aStr == 0)

	applyCameraYaw(aYaw, myRoot, oppRoot, dt)

	setKey(Enum.KeyCode.F, aAct == 3)
	setKey(Enum.KeyCode.Space, aAct == 2 or aAct == 12)

	if aAct == 1 or aAct == 2 then
		if timers.m1Cooldown <= 0.0 then
			doM1Click()
			timers.m1Step += 1
			timers.m1ComboTimer = C.M1_COMBO_RESET_WINDOW
			timers.busyTimer = 0.25
			if timers.m1Step >= 4 then
				timers.m1Step = 0
				timers.m1Cooldown = C.M1_CHAIN_COOLDOWN
			end
		end
	elseif aAct == 4 then
		if timers.frontDashCd <= 0.0 then
			setKey(Enum.KeyCode.W, true)
			tapKey(Enum.KeyCode.Q)
			timers.frontDashCd = C.FRONT_DASH_COOLDOWN
			timers.busyTimer = 0.45
		end
	elseif aAct == 5 or aAct == 6 or aAct == 7 then
		local canDash = (meRagdoll and timers.evasiveCd <= 0.0) or (not meRagdoll and timers.sideDashCd <= 0.0)
		if canDash then
			if aAct == 5 then
				setKey(Enum.KeyCode.A, true)
			elseif aAct == 6 then
				setKey(Enum.KeyCode.D, true)
			else
				setKey(Enum.KeyCode.S, true)
			end
			tapKey(Enum.KeyCode.Q)
			if meRagdoll then
				timers.evasiveCd = C.EVASIVE_COOLDOWN
			else
				timers.sideDashCd = C.SIDE_DASH_COOLDOWN
			end
			timers.busyTimer = 0.43
		end
	elseif aAct == 8 then
		if timers.skillCd[1] <= 0.0 then
			tapKey(Enum.KeyCode.One)
			timers.skillCd[1] = C.S1_COOLDOWN
			timers.busyTimer = 1.73
		end
	elseif aAct == 9 then
		if timers.skillCd[2] <= 0.0 then
			tapKey(Enum.KeyCode.Two)
			timers.skillCd[2] = C.S2_COOLDOWN
			timers.busyTimer = 1.30
		end
	elseif aAct == 10 then
		if timers.s3RecastTimer > 0.0 then
			tapKey(Enum.KeyCode.Three)
			timers.s3RecastTimer = 0.0
			timers.busyTimer = 0.50
		elseif timers.skillCd[3] <= 0.0 then
			tapKey(Enum.KeyCode.Three)
			timers.skillCd[3] = C.S3_COOLDOWN
			timers.s3WindupTimer = C.S3_WINDUP
			timers.busyTimer = 0.60
		end
	elseif aAct == 11 then
		if timers.skillCd[4] <= 0.0 then
			tapKey(Enum.KeyCode.Four)
			timers.skillCd[4] = C.S4_COOLDOWN
			timers.busyTimer = 0.43
		end
	end
end

-- ================= UI BÁSICA =================
local function getGuiParent()
	if type(gethui) == "function" then
		local ok, hui = pcall(gethui)
		if ok and hui then
			return hui
		end
	end
	local okCore = pcall(function()
		return CoreGui.Name
	end)
	if okCore then
		return CoreGui
	end
	return LocalPlayer:WaitForChild("PlayerGui")
end

local guiParent = getGuiParent()
local oldGui = guiParent:FindFirstChild("BattlegroundsAI_UI")
if oldGui then
	oldGui:Destroy()
end

local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "BattlegroundsAI_UI"
ScreenGui.ResetOnSpawn = false
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.Parent = guiParent

local Frame = Instance.new("Frame")
Frame.Size = UDim2.new(0, 220, 0, 128)
Frame.Position = UDim2.new(0, 20, 0, 120)
Frame.BackgroundColor3 = Color3.fromRGB(20, 22, 28)
Frame.BorderSizePixel = 0
Frame.Parent = ScreenGui

local Corner = Instance.new("UICorner")
Corner.CornerRadius = UDim.new(0, 8)
Corner.Parent = Frame

local Stroke = Instance.new("UIStroke")
Stroke.Color = Color3.fromRGB(55, 60, 75)
Stroke.Thickness = 1
Stroke.Parent = Frame

local TopBar = Instance.new("Frame")
TopBar.Size = UDim2.new(1, 0, 0, 28)
TopBar.BackgroundColor3 = Color3.fromRGB(30, 34, 44)
TopBar.BorderSizePixel = 0
TopBar.Parent = Frame

local TopCorner = Instance.new("UICorner")
TopCorner.CornerRadius = UDim.new(0, 8)
TopCorner.Parent = TopBar

local Title = Instance.new("TextLabel")
Title.Size = UDim2.new(1, -34, 1, 0)
Title.Position = UDim2.new(0, 10, 0, 0)
Title.BackgroundTransparency = 1
Title.Text = "BattlegroundsAI"
Title.TextColor3 = Color3.fromRGB(235, 240, 250)
Title.Font = Enum.Font.GothamBold
Title.TextSize = 13
Title.TextXAlignment = Enum.TextXAlignment.Left
Title.Parent = TopBar

local CloseBtn = Instance.new("TextButton")
CloseBtn.Size = UDim2.new(0, 24, 0, 20)
CloseBtn.Position = UDim2.new(1, -28, 0, 4)
CloseBtn.BackgroundColor3 = Color3.fromRGB(165, 45, 55)
CloseBtn.Text = "X"
CloseBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
CloseBtn.Font = Enum.Font.GothamBold
CloseBtn.TextSize = 12
CloseBtn.BorderSizePixel = 0
CloseBtn.Parent = TopBar

local CloseCorner = Instance.new("UICorner")
CloseCorner.CornerRadius = UDim.new(0, 5)
CloseCorner.Parent = CloseBtn

local ToggleBtn = Instance.new("TextButton")
ToggleBtn.Size = UDim2.new(1, -20, 0, 32)
ToggleBtn.Position = UDim2.new(0, 10, 0, 36)
ToggleBtn.BackgroundColor3 = Color3.fromRGB(38, 155, 85)
ToggleBtn.Text = "PvP: ATIVO"
ToggleBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
ToggleBtn.Font = Enum.Font.GothamBold
ToggleBtn.TextSize = 13
ToggleBtn.BorderSizePixel = 0
ToggleBtn.Parent = Frame

local ToggleCorner = Instance.new("UICorner")
ToggleCorner.CornerRadius = UDim.new(0, 6)
ToggleCorner.Parent = ToggleBtn

local TargetLabel = Instance.new("TextLabel")
TargetLabel.Size = UDim2.new(1, -20, 0, 20)
TargetLabel.Position = UDim2.new(0, 10, 0, 74)
TargetLabel.BackgroundTransparency = 1
TargetLabel.Text = "Alvo: Nenhum"
TargetLabel.TextColor3 = Color3.fromRGB(190, 200, 215)
TargetLabel.Font = Enum.Font.Gotham
TargetLabel.TextSize = 12
TargetLabel.TextXAlignment = Enum.TextXAlignment.Left
TargetLabel.TextTruncate = Enum.TextTruncate.AtEnd
TargetLabel.Parent = Frame

local RadiusLabel = Instance.new("TextLabel")
RadiusLabel.Size = UDim2.new(0, 110, 0, 22)
RadiusLabel.Position = UDim2.new(0, 10, 0, 98)
RadiusLabel.BackgroundTransparency = 1
RadiusLabel.Text = "Raio: " .. tostring(math.floor(CONFIG.ENGAGE_RADIUS)) .. "s"
RadiusLabel.TextColor3 = Color3.fromRGB(165, 175, 195)
RadiusLabel.Font = Enum.Font.Gotham
RadiusLabel.TextSize = 12
RadiusLabel.TextXAlignment = Enum.TextXAlignment.Left
RadiusLabel.Parent = Frame

local MinusBtn = Instance.new("TextButton")
MinusBtn.Size = UDim2.new(0, 34, 0, 22)
MinusBtn.Position = UDim2.new(1, -84, 0, 98)
MinusBtn.BackgroundColor3 = Color3.fromRGB(45, 50, 65)
MinusBtn.Text = "-15"
MinusBtn.TextColor3 = Color3.fromRGB(235, 240, 250)
MinusBtn.Font = Enum.Font.GothamBold
MinusBtn.TextSize = 11
MinusBtn.BorderSizePixel = 0
MinusBtn.Parent = Frame
Instance.new("UICorner", MinusBtn).CornerRadius = UDim.new(0, 5)

local PlusBtn = Instance.new("TextButton")
PlusBtn.Size = UDim2.new(0, 34, 0, 22)
PlusBtn.Position = UDim2.new(1, -44, 0, 98)
PlusBtn.BackgroundColor3 = Color3.fromRGB(45, 50, 65)
PlusBtn.Text = "+15"
PlusBtn.TextColor3 = Color3.fromRGB(235, 240, 250)
PlusBtn.Font = Enum.Font.GothamBold
PlusBtn.TextSize = 11
PlusBtn.BorderSizePixel = 0
PlusBtn.Parent = Frame
Instance.new("UICorner", PlusBtn).CornerRadius = UDim.new(0, 5)

-- Arrastar janela pela barra superior
local dragging = false
local dragStart, startPos
local dragInputConn, dragEndConn

TopBar.InputBegan:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 then
		dragging = true
		dragStart = input.Position
		startPos = Frame.Position
	end
end)

dragEndConn = UserInputService.InputEnded:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 then
		dragging = false
	end
end)

dragInputConn = UserInputService.InputChanged:Connect(function(input)
	if dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
		local delta = input.Position - dragStart
		Frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
	end
end)

-- ================= CONEXÕES E CLEANUP =================
local heartbeatConn = nil

local function cleanup()
	if killed then
		return
	end
	killed = true
	enabled = false
	releaseAllKeys()
	if heartbeatConn then
		heartbeatConn:Disconnect()
		heartbeatConn = nil
	end
	if dragInputConn then
		dragInputConn:Disconnect()
		dragInputConn = nil
	end
	if dragEndConn then
		dragEndConn:Disconnect()
		dragEndConn = nil
	end
	if ScreenGui and ScreenGui.Parent then
		ScreenGui:Destroy()
	end
	if env.BattlegroundsAI_Cleanup == cleanup then
		env.BattlegroundsAI_Cleanup = nil
	end
end

env.BattlegroundsAI_Cleanup = cleanup

ToggleBtn.MouseButton1Click:Connect(function()
	enabled = not enabled
	if enabled then
		table.clear(frameStack)
		ToggleBtn.BackgroundColor3 = Color3.fromRGB(38, 155, 85)
		ToggleBtn.Text = "PvP: ATIVO"
	else
		currentTargetChar = nil
		table.clear(frameStack)
		releaseAllKeys()
		ToggleBtn.BackgroundColor3 = Color3.fromRGB(185, 115, 35)
		ToggleBtn.Text = "PvP: PAUSADO"
		TargetLabel.Text = "Alvo: Pausado"
	end
end)

CloseBtn.MouseButton1Click:Connect(cleanup)

MinusBtn.MouseButton1Click:Connect(function()
	CONFIG.ENGAGE_RADIUS = clamp(CONFIG.ENGAGE_RADIUS - 15.0, 30.0, 250.0)
	CONFIG.DISENGAGE_RADIUS = CONFIG.ENGAGE_RADIUS + 45.0
	RadiusLabel.Text = "Raio: " .. tostring(math.floor(CONFIG.ENGAGE_RADIUS)) .. "s"
end)

PlusBtn.MouseButton1Click:Connect(function()
	CONFIG.ENGAGE_RADIUS = clamp(CONFIG.ENGAGE_RADIUS + 15.0, 30.0, 250.0)
	CONFIG.DISENGAGE_RADIUS = CONFIG.ENGAGE_RADIUS + 45.0
	RadiusLabel.Text = "Raio: " .. tostring(math.floor(CONFIG.ENGAGE_RADIUS)) .. "s"
end)

-- ================= LOOP PRINCIPAL =================
local inferStep = 1.0 / CONFIG.INFERENCE_HZ

heartbeatConn = RunService.Heartbeat:Connect(function(dt)
	if killed or not enabled then
		return
	end

	updateTimers(dt)

	local myChar = LocalPlayer.Character
	if not myChar then
		return
	end
	local myRoot = myChar:FindFirstChild("HumanoidRootPart")
	local myHum = myChar:FindFirstChildOfClass("Humanoid")
	if not myRoot or not myHum or myHum.Health <= 0 then
		currentTargetChar = nil
		table.clear(frameStack)
		releaseAllKeys()
		TargetLabel.Text = "Alvo: Morto"
		return
	end

	local oppChar, oppRoot, oppHum, oppDist = findNearbyOpponent(myChar, myRoot)
	if not oppChar or not oppRoot or not oppHum then
		if currentTargetChar ~= nil then
			currentTargetChar = nil
			table.clear(frameStack)
			releaseAllKeys()
		end
		TargetLabel.Text = "Alvo: Nenhum"
		return
	end

	if oppChar ~= currentTargetChar then
		currentTargetChar = oppChar
		targetLockedAt = os.clock()
		table.clear(frameStack)
	end

	TargetLabel.Text = string.format("Alvo: %s (%.0fs)", oppChar.Name, oppDist or 0)

	inferAccum += dt
	if inferAccum < inferStep then
		return
	end
	local stepDt = inferAccum
	inferAccum = 0.0

	local frame = buildFrame(myChar, myRoot, myHum, oppChar, oppRoot, oppHum)
	local obs = stackObs(frame)
	local aFwd, aStr, aYaw, aAct = predictAction(obs)
	local meRagdoll = frame[21] > 0.5

	executeAction(aFwd, aStr, aYaw, aAct, myRoot, oppRoot, meRagdoll, stepDt)
end)
