-- BattlegroundsAI Proximity PvP Agent (Luau)
-- Detecta players próximos, trava alvo com histerese e executa inferência MLP
-- usando os pesos exportados em C:\Users\Zenky\Downloads\BattlegroundsAI\ai\policy_weights.lua
-- Hotkeys: F7 = Pausar/Retomar | F8 = Encerrar (Kill Switch)

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")

local LocalPlayer = Players.LocalPlayer

-- Configuração de detecção e PvP
local CONFIG = {
	ENGAGE_RADIUS = 95.0,       -- Distância máxima (studs) para iniciar PvP
	DISENGAGE_RADIUS = 135.0,   -- Distância para soltar alvo atual (histerese)
	SWITCH_MARGIN = 18.0,       -- Só troca de alvo se outro player estiver X studs mais perto
	INCLUDE_DUMMIES = false,    -- true para incluir NPCs/dummies em workspace.Live
	WHITELIST = {},             -- Ex: { ["NomeDoAmigo"] = true }
}

local WEIGHTS_URLS = {
	"https://raw.githubusercontent.com/zenkyzenith0-cell/Neural/main/policy_weights.lua",
	"https://raw.githubusercontent.com/zenkyzenith0-cell/Neural/main/ai/policy_weights.lua",
	"https://raw.githubusercontent.com/zenkyzenith0-cell/Neural/master/policy_weights.lua",
}

local function loadWeights()
	local loader = loadstring or load
	if type(loader) == "function" then
		for _, url in ipairs(WEIGHTS_URLS) do
			local okGet, src = pcall(function()
				return game:HttpGet(url)
			end)
			if okGet and type(src) == "string" and #src > 100 and not string.find(src, "^404:") then
				local chunk, err = loader(src)
				if type(chunk) == "function" then
					local okRun, data = pcall(chunk)
					if okRun and type(data) == "table" and data.layers then
						print("[BattlegroundsAI] Pesos carregados de:", url)
						return data
					end
				else
					warn("[BattlegroundsAI] Erro ao compilar pesos:", err)
				end
			end
		end
	end
	if script and script.Parent then
		local mod = script.Parent:FindFirstChild("policy_weights")
		if mod then
			return require(mod)
		end
	end
	error("[BattlegroundsAI] Falha ao baixar policy_weights.lua de https://github.com/zenkyzenith0-cell/Neural")
end

local Policy = loadWeights()

-- Constantes de física e cooldown (idênticas ao treino em engine/constants.py)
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
local OBS_DIM = FRAME_DIM * STACK_FRAMES -- 112

local paused = false
local killed = false
local floorY = nil
local currentTargetChar = nil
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

-- Detecta players próximos dentro de ENGAGE_RADIUS com trava de alvo (histerese)
local function findNearbyOpponent(myChar, myRoot)
	local myPos = myRoot.Position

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
		if bestChar and bestChar ~= lockedChar and (bestDist + CONFIG.SWITCH_MARGIN) < lockedDist then
			return bestChar, bestRoot, bestHum
		end
		return lockedChar, lockedRoot, lockedHum
	end

	return bestChar, bestRoot, bestHum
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

local heartbeatConn = nil
local inputConn = nil

inputConn = UserInputService.InputBegan:Connect(function(input)
	if input.KeyCode == Enum.KeyCode.F7 then
		paused = not paused
		if paused then
			releaseAllKeys()
			print("[BattlegroundsAI] PAUSADO (F7)")
		else
			table.clear(frameStack)
			print("[BattlegroundsAI] ATIVO (F7)")
		end
	elseif input.KeyCode == Enum.KeyCode.F8 then
		killed = true
		releaseAllKeys()
		if heartbeatConn then
			heartbeatConn:Disconnect()
			heartbeatConn = nil
		end
		if inputConn then
			inputConn:Disconnect()
			inputConn = nil
		end
		print("[BattlegroundsAI] ENCERRADO (F8)")
	end
end)

heartbeatConn = RunService.Heartbeat:Connect(function(dt)
	if killed or paused then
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
		return
	end

	local oppChar, oppRoot, oppHum = findNearbyOpponent(myChar, myRoot)
	if not oppChar or not oppRoot or not oppHum then
		if currentTargetChar ~= nil then
			currentTargetChar = nil
			table.clear(frameStack)
			releaseAllKeys()
		end
		return
	end

	if oppChar ~= currentTargetChar then
		currentTargetChar = oppChar
		table.clear(frameStack)
		print("[BattlegroundsAI] Alvo travado:", oppChar.Name)
	end

	local frame = buildFrame(myChar, myRoot, myHum, oppChar, oppRoot, oppHum)
	local obs = stackObs(frame)
	local aFwd, aStr, aYaw, aAct = predictAction(obs)
	local meRagdoll = frame[21] > 0.5

	executeAction(aFwd, aStr, aYaw, aAct, myRoot, oppRoot, meRagdoll, dt)
end)

print("[BattlegroundsAI] Proximity PvP ativo | Raio:", CONFIG.ENGAGE_RADIUS, "| F7: Pausar | F8: Encerrar")
