-- BattlegroundsAI Proximity PvP Agent (Luau)
-- Inferência otimizada (unroll 8x + skip ReLU + 0 alocação), câmera orbit sem giro,
-- detecção universal de ragdoll/evade, singleton com cache e UI básica.

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local HttpService = game:GetService("HttpService")
local CoreGui = game:GetService("CoreGui")

local LocalPlayer = Players.LocalPlayer
local env = (type(getgenv) == "function" and getgenv()) or _G

if type(env.BattlegroundsAI_Cleanup) == "function" then
	pcall(env.BattlegroundsAI_Cleanup)
end

local CONFIG = {
	ENGAGE_RADIUS = 90.0,       -- Raio para iniciar PvP (studs)
	DISENGAGE_RADIUS = 135.0,   -- Solta o alvo se fugir além disso
	COMBAT_COMMIT_DIST = 45.0,  -- Enquanto alvo estiver <= 45 studs, mantém foco
	THREAT_SWITCH_DIST = 18.0,  -- Só troca se alvo fugiu (> 45) e outro colou (<= 18)
	MIN_LOCK_TIME = 4.0,        -- Tempo mínimo travado no mesmo alvo (s)
	APPROACH_DIST = 36.0,       -- Acima disso, aproxima direto (rede treinada em curto/médio alcance)
	INFERENCE_HZ = 15.0,        -- 15 Hz (~66ms, bate com latência Sim2Real e evita lag)
	CAM_LOCK = true,            -- Trava câmera suavemente no alvo sem girar aleatoriamente
	AUTO_EVADE = true,          -- Garante Evade (A/D/S + Q) quando ragdolled e fora de CD
	INCLUDE_DUMMIES = false,
	WHITELIST = {},
}

local WEIGHTS_JSON_URLS = {
	"https://raw.githubusercontent.com/zenkyzenith0-cell/Neural/main/policy_weights.json",
	"https://raw.githubusercontent.com/zenkyzenith0-cell/Neural/master/policy_weights.json",
}

local function prepareFastPolicy(raw)
	if raw._fastReady then
		return raw
	end
	local l1 = raw.layers[1]
	local l2 = raw.layers[2]
	local l3 = raw.layers[3]

	-- Transpõe Layer 2 (256x256) e Layer 3 (23x256) para pular neurônios ReLU == 0
	local w2T = table.create(l2.in_features)
	for j = 1, l2.in_features do
		local col = table.create(l2.out_features)
		for i = 1, l2.out_features do
			col[i] = l2.weight[i][j]
		end
		w2T[j] = col
	end

	local w3T = table.create(l3.in_features)
	for j = 1, l3.in_features do
		local col = table.create(l3.out_features)
		for i = 1, l3.out_features do
			col[i] = l3.weight[i][j]
		end
		w3T[j] = col
	end

	raw._w1 = l1.weight
	raw._b1 = l1.bias
	raw._w2T = w2T
	raw._b2 = l2.bias
	raw._w3T = w3T
	raw._b3 = l3.bias
	raw._fastReady = true
	return raw
end

local function loadWeights()
	if type(env.BattlegroundsAI_PolicyCache) == "table" and env.BattlegroundsAI_PolicyCache.layers then
		return prepareFastPolicy(env.BattlegroundsAI_PolicyCache)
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
				env.BattlegroundsAI_PolicyCache = prepareFastPolicy(data)
				return env.BattlegroundsAI_PolicyCache
			end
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
	S4_RADIUS = 11.0,
}

local FRAME_DIM = 28
local STACK_FRAMES = 4
local OBS_DIM = FRAME_DIM * STACK_FRAMES -- 112

local enabled = true
local killed = false
local floorY = nil
local currentTargetChar = nil
local currentTargetRoot = nil
local targetLockedAt = 0.0
local inferAccum = 0.0
local uiAccum = 0.0
local ragdollDuration = 0.0
local evadeSideFlip = false

-- Buffers pré-alocados (0 alocação por tick -> sem stutter de GC)
local frameStack = {
	table.create(FRAME_DIM, 0.0),
	table.create(FRAME_DIM, 0.0),
	table.create(FRAME_DIM, 0.0),
	table.create(FRAME_DIM, 0.0),
}
local stackInitialized = false
local obsBuf = table.create(OBS_DIM, 0.0)
local h1Buf = table.create(256, 0.0)
local h2Buf = table.create(256, 0.0)
local outBuf = table.create(23, 0.0)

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
local tappingKeys = {}

local function setKey(keyCode, down)
	if tappingKeys[keyCode] and not down then
		return
	end
	local prev = heldKeys[keyCode] == true
	if prev == down then
		return
	end
	heldKeys[keyCode] = down
	VirtualInputManager:SendKeyEvent(down, keyCode, false, game)
end

-- Tap real com hold de 55ms (VirtualInputManager com 0ms falha em Q/Evade/Skills)
local function tapKey(keyCode, holdSec)
	if tappingKeys[keyCode] then
		return
	end
	tappingKeys[keyCode] = true
	heldKeys[keyCode] = true
	VirtualInputManager:SendKeyEvent(true, keyCode, false, game)
	task.delay(holdSec or 0.055, function()
		tappingKeys[keyCode] = nil
		if killed or not enabled then
			VirtualInputManager:SendKeyEvent(false, keyCode, false, game)
			heldKeys[keyCode] = false
			return
		end
		VirtualInputManager:SendKeyEvent(false, keyCode, false, game)
		heldKeys[keyCode] = false
	end)
end

local function releaseAllKeys()
	for keyCode, isDown in pairs(heldKeys) do
		if isDown then
			VirtualInputManager:SendKeyEvent(false, keyCode, false, game)
			heldKeys[keyCode] = false
		end
	end
	table.clear(tappingKeys)
end

local function doM1Click()
	if type(mouse1click) == "function" then
		mouse1click()
	else
		VirtualInputManager:SendMouseButtonEvent(0, 0, 0, true, game, 1)
		task.delay(0.035, function()
			VirtualInputManager:SendMouseButtonEvent(0, 0, 0, false, game, 1)
		end)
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
	for i = 1, #names do
		local n = names[i]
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

local RAGDOLL_FLAGS = { "Ragdoll", "Ragdolled", "IsRagdoll", "Knocked", "Downed", "RagdollTime", "RagdollStun" }
local BLOCK_FLAGS = { "Blocking", "Block", "IsBlocking" }
local STUN_FLAGS = { "Stun", "Stunned", "Hitstun", "NoAction", "ComboStun" }
local BUSY_FLAGS = { "Attacking", "UsingMove", "Dashing", "Busy", "InMove" }

local function readCharState(char, root, hum)
	local humState = hum:GetState()
	local isRagdoll = (humState == Enum.HumanoidStateType.Physics)
		or (humState == Enum.HumanoidStateType.FallingDown)
		or (humState == Enum.HumanoidStateType.Ragdoll)
		or hum.PlatformStand
		or (root.CFrame.UpVector.Y < 0.55)
		or hasFlag(char, RAGDOLL_FLAGS)

	local isBlock = hasFlag(char, BLOCK_FLAGS)
	local isHitstun = hasFlag(char, STUN_FLAGS)
	local isBusy = hasFlag(char, BUSY_FLAGS)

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

local function writeFrame(dst, myChar, myRoot, myHum, oppChar, oppRoot, oppHum)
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

	local meHitstun, meRagdoll, meBlock, meBusyFlag = readCharState(myChar, myRoot, myHum)
	local _, oppRagdoll, oppBlock, oppAtkFlag = readCharState(oppChar, oppRoot, oppHum)
	local meBusy = meBusyFlag or (timers.busyTimer > 0.0)

	local oppVy = oppRoot.AssemblyLinearVelocity.Y
	local inResetWin = oppRagdoll
		and (oppY >= C.M1_RESET_MIN_Y)
		and (oppY <= C.M1_RESET_MAX_Y)
		and (oppVy <= C.M1_RESET_MAX_VY)

	local danger = readSuppressionDanger(myPos)

	dst[1] = clamp(relFwd, -2.0, 2.0)
	dst[2] = clamp(relRight, -2.0, 2.0)
	dst[3] = clamp(oppY / 16.0, 0.0, 1.5)
	dst[4] = clamp(dist / 60.0, 0.0, 2.0)
	dst[5] = math.sin(angToOpp)
	dst[6] = math.cos(angToOpp)
	dst[7] = oppHp
	dst[8] = selfHp
	dst[9] = clamp(meY / 16.0, 0.0, 1.5)
	dst[10] = timers.skillCd[1] / C.S1_COOLDOWN
	dst[11] = timers.skillCd[2] / C.S2_COOLDOWN
	dst[12] = timers.skillCd[3] / C.S3_COOLDOWN
	dst[13] = timers.skillCd[4] / C.S4_COOLDOWN
	dst[14] = (timers.s3RecastTimer > 0.0) and 1.0 or 0.0
	dst[15] = timers.frontDashCd / C.FRONT_DASH_COOLDOWN
	dst[16] = timers.sideDashCd / C.SIDE_DASH_COOLDOWN
	dst[17] = timers.evasiveCd / C.EVASIVE_COOLDOWN
	dst[18] = timers.m1Step / 3.0
	dst[19] = timers.m1Cooldown / C.M1_CHAIN_COOLDOWN
	dst[20] = meHitstun and 1.0 or 0.0
	dst[21] = meRagdoll and 1.0 or 0.0
	dst[22] = meBlock and 1.0 or 0.0
	dst[23] = meBusy and 1.0 or 0.0
	dst[24] = oppBlock and 1.0 or 0.0
	dst[25] = oppRagdoll and 1.0 or 0.0
	dst[26] = oppAtkFlag and 1.0 or 0.0
	dst[27] = inResetWin and 1.0 or 0.0
	dst[28] = clamp(danger, 0.0, 1.0)

	return meRagdoll, dist
end

local function pushAndFlattenObs(myChar, myRoot, myHum, oppChar, oppRoot, oppHum)
	local meRagdoll, dist
	if not stackInitialized then
		local f1 = frameStack[1]
		meRagdoll, dist = writeFrame(f1, myChar, myRoot, myHum, oppChar, oppRoot, oppHum)
		for s = 2, STACK_FRAMES do
			local fs = frameStack[s]
			for j = 1, FRAME_DIM do
				fs[j] = f1[j]
			end
		end
		stackInitialized = true
	else
		local recycled = frameStack[1]
		frameStack[1] = frameStack[2]
		frameStack[2] = frameStack[3]
		frameStack[3] = frameStack[4]
		frameStack[4] = recycled
		meRagdoll, dist = writeFrame(recycled, myChar, myRoot, myHum, oppChar, oppRoot, oppHum)
	end

	local idx = 1
	for s = 1, STACK_FRAMES do
		local fr = frameStack[s]
		for j = 1, FRAME_DIM do
			obsBuf[idx] = fr[j]
			idx += 1
		end
	end

	return meRagdoll, dist
end

-- Forward pass otimizado (8x unroll + skip ReLU zero + 0 alocação)
local function predictActionFast()
	local w1 = Policy._w1
	local b1 = Policy._b1
	local w2T = Policy._w2T
	local b2 = Policy._b2
	local w3T = Policy._w3T
	local b3 = Policy._b3
	local x = obsBuf

	-- Layer 1: 112 -> 256 (ReLU)
	for i = 1, 256 do
		local row = w1[i]
		local acc = b1[i]
		for j = 1, 112, 8 do
			acc += row[j] * x[j]
				+ row[j + 1] * x[j + 1]
				+ row[j + 2] * x[j + 2]
				+ row[j + 3] * x[j + 3]
				+ row[j + 4] * x[j + 4]
				+ row[j + 5] * x[j + 5]
				+ row[j + 6] * x[j + 6]
				+ row[j + 7] * x[j + 7]
		end
		h1Buf[i] = if acc > 0.0 then acc else 0.0
	end

	-- Layer 2: 256 -> 256 (ReLU, pula neurônios inativos de h1)
	for i = 1, 256 do
		h2Buf[i] = b2[i]
	end
	for j = 1, 256 do
		local xj = h1Buf[j]
		if xj > 0.0 then
			local col = w2T[j]
			for i = 1, 256, 8 do
				h2Buf[i] += col[i] * xj
				h2Buf[i + 1] += col[i + 1] * xj
				h2Buf[i + 2] += col[i + 2] * xj
				h2Buf[i + 3] += col[i + 3] * xj
				h2Buf[i + 4] += col[i + 4] * xj
				h2Buf[i + 5] += col[i + 5] * xj
				h2Buf[i + 6] += col[i + 6] * xj
				h2Buf[i + 7] += col[i + 7] * xj
			end
		end
	end
	for i = 1, 256 do
		if h2Buf[i] < 0.0 then
			h2Buf[i] = 0.0
		end
	end

	-- Layer 3: 256 -> 23 (linear, pula neurônios inativos de h2)
	for i = 1, 23 do
		outBuf[i] = b3[i]
	end
	for j = 1, 256 do
		local xj = h2Buf[j]
		if xj > 0.0 then
			local col = w3T[j]
			for i = 1, 23 do
				outBuf[i] += col[i] * xj
			end
		end
	end

	-- Argmax MultiDiscrete([3, 3, 4, 13])
	local aFwd = 0
	if outBuf[2] > outBuf[1] then aFwd = 1 end
	if outBuf[3] > outBuf[aFwd + 1] then aFwd = 2 end

	local aStr = 0
	if outBuf[5] > outBuf[4] then aStr = 1 end
	if outBuf[6] > outBuf[aStr + 4] then aStr = 2 end

	local aYaw = 0
	local bestYaw = outBuf[7]
	for k = 2, 4 do
		if outBuf[6 + k] > bestYaw then
			bestYaw = outBuf[6 + k]
			aYaw = k - 1
		end
	end

	local aAct = 0
	local bestAct = outBuf[11]
	for k = 2, 13 do
		if outBuf[10 + k] > bestAct then
			bestAct = outBuf[10 + k]
			aAct = k - 1
		end
	end

	return aFwd, aStr, aYaw, aAct
end

-- Dispara Evade (direção + Q com delay real para registrar no Roblox)
local function triggerEvade(preferDir)
	if timers.evasiveCd > 0.0 then
		return
	end
	timers.evasiveCd = C.EVASIVE_COOLDOWN
	timers.busyTimer = 0.45

	local dirKey = preferDir
	if not dirKey then
		evadeSideFlip = not evadeSideFlip
		dirKey = evadeSideFlip and Enum.KeyCode.A or Enum.KeyCode.D
	end

	setKey(Enum.KeyCode.W, false)
	setKey(Enum.KeyCode.F, false)
	tapKey(dirKey, 0.14)
	task.delay(0.02, function()
		if not killed and enabled then
			tapKey(Enum.KeyCode.Q, 0.075)
		end
	end)
end

local function executeAction(aFwd, aStr, aAct, meRagdoll, oppDist)
	-- Enquanto ragdolled: prioridade absoluta para Evade
	if meRagdoll then
		if timers.evasiveCd <= 0.0 and (CONFIG.AUTO_EVADE and ragdollDuration >= 0.15 or aAct == 4 or aAct == 5 or aAct == 6 or aAct == 7) then
			local dir = nil
			if aAct == 5 then
				dir = Enum.KeyCode.A
			elseif aAct == 6 then
				dir = Enum.KeyCode.D
			elseif aAct == 7 then
				dir = Enum.KeyCode.S
			elseif oppDist > 16.0 then
				dir = Enum.KeyCode.S
			end
			triggerEvade(dir)
		end
		return
	end

	-- Fora do alcance treinado (> 36 studs): aproxima direto sem deixar a rede girar à toa
	if oppDist > CONFIG.APPROACH_DIST then
		setKey(Enum.KeyCode.W, true)
		setKey(Enum.KeyCode.S, false)
		setKey(Enum.KeyCode.A, false)
		setKey(Enum.KeyCode.D, false)
		setKey(Enum.KeyCode.F, false)
		setKey(Enum.KeyCode.Space, false)
		if oppDist <= 50.0 and timers.frontDashCd <= 0.0 then
			tapKey(Enum.KeyCode.Q, 0.06)
			timers.frontDashCd = C.FRONT_DASH_COOLDOWN
			timers.busyTimer = 0.45
		end
		return
	end

	-- Movimentação (WASD relativo à câmera travada no alvo)
	setKey(Enum.KeyCode.W, aFwd == 2)
	setKey(Enum.KeyCode.S, aFwd == 0)
	setKey(Enum.KeyCode.D, aStr == 2)
	setKey(Enum.KeyCode.A, aStr == 0)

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
			setKey(Enum.KeyCode.S, false)
			setKey(Enum.KeyCode.W, true)
			tapKey(Enum.KeyCode.Q, 0.06)
			timers.frontDashCd = C.FRONT_DASH_COOLDOWN
			timers.busyTimer = 0.45
		end
	elseif aAct == 5 or aAct == 6 or aAct == 7 then
		if timers.sideDashCd <= 0.0 then
			local dKey = (aAct == 5 and Enum.KeyCode.A) or (aAct == 6 and Enum.KeyCode.D) or Enum.KeyCode.S
			tapKey(dKey, 0.12)
			task.delay(0.015, function()
				if not killed and enabled then
					tapKey(Enum.KeyCode.Q, 0.06)
				end
			end)
			timers.sideDashCd = C.SIDE_DASH_COOLDOWN
			timers.busyTimer = 0.43
		end
	elseif aAct == 8 then
		if timers.skillCd[1] <= 0.0 then
			tapKey(Enum.KeyCode.One, 0.06)
			timers.skillCd[1] = C.S1_COOLDOWN
			timers.busyTimer = 1.73
		end
	elseif aAct == 9 then
		if timers.skillCd[2] <= 0.0 then
			tapKey(Enum.KeyCode.Two, 0.06)
			timers.skillCd[2] = C.S2_COOLDOWN
			timers.busyTimer = 1.30
		end
	elseif aAct == 10 then
		if timers.s3RecastTimer > 0.0 then
			tapKey(Enum.KeyCode.Three, 0.06)
			timers.s3RecastTimer = 0.0
			timers.busyTimer = 0.50
		elseif timers.skillCd[3] <= 0.0 then
			tapKey(Enum.KeyCode.Three, 0.06)
			timers.skillCd[3] = C.S3_COOLDOWN
			timers.s3WindupTimer = C.S3_WINDUP
			timers.busyTimer = 0.60
		end
	elseif aAct == 11 then
		if timers.skillCd[4] <= 0.0 then
			tapKey(Enum.KeyCode.Four, 0.06)
			timers.skillCd[4] = C.S4_COOLDOWN
			timers.busyTimer = 0.43
		end
	end
end

-- ================= CÂMERA ORBIT SUAVE (ZERO GIRO ALEATÓRIO) =================
local CAM_BIND_NAME = "BattlegroundsAI_OrbitCam"
pcall(function()
	RunService:UnbindFromRenderStep(CAM_BIND_NAME)
end)

RunService:BindToRenderStep(CAM_BIND_NAME, Enum.RenderPriority.Camera.Value + 1, function(dt)
	if killed or not enabled or not currentTargetRoot or not currentTargetRoot.Parent then
		return
	end
	local myChar = LocalPlayer.Character
	if not myChar then
		return
	end
	local myRoot = myChar:FindFirstChild("HumanoidRootPart")
	local myHum = myChar:FindFirstChildOfClass("Humanoid")
	if not myRoot or not myHum or myHum.Health <= 0 then
		return
	end

	local toOpp = Vector3.new(
		currentTargetRoot.Position.X - myRoot.Position.X,
		0.0,
		currentTargetRoot.Position.Z - myRoot.Position.Z
	)
	if toOpp.Magnitude < 0.8 then
		return
	end
	local dirXZ = toOpp.Unit

	-- Alinha personagem horizontalmente ao alvo quando não estiver ragdolled
	if myRoot.CFrame.UpVector.Y >= 0.55 and not myHum.PlatformStand then
		local desiredRoot = CFrame.lookAt(myRoot.Position, myRoot.Position + dirXZ)
		myRoot.CFrame = myRoot.CFrame:Lerp(desiredRoot, clamp(dt * 18.0, 0.0, 1.0))
	end

	if not CONFIG.CAM_LOCK then
		return
	end

	local cam = workspace.CurrentCamera
	if not cam then
		return
	end

	-- Órbita limpa atrás do personagem olhando para o alvo (preserva zoom e inclinação)
	local focus = myRoot.Position + Vector3.new(0.0, 2.0, 0.0)
	local offset = cam.CFrame.Position - focus
	local dist = clamp(offset.Magnitude, 8.0, 22.0)
	local pitch = clamp(math.asin(clamp(offset.Y / math.max(dist, 0.01), -0.8, 0.8)), 0.12, 0.55)
	local horiz = dist * math.cos(pitch)
	local desiredCamPos = focus - dirXZ * horiz + Vector3.new(0.0, dist * math.sin(pitch), 0.0)
	local desiredCam = CFrame.lookAt(desiredCamPos, focus + dirXZ * 12.0)
	cam.CFrame = cam.CFrame:Lerp(desiredCam, clamp(dt * 12.0, 0.0, 1.0))
end)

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
Frame.Size = UDim2.new(0, 226, 0, 162)
Frame.Position = UDim2.new(0, 20, 0, 120)
Frame.BackgroundColor3 = Color3.fromRGB(20, 22, 28)
Frame.BorderSizePixel = 0
Frame.Parent = ScreenGui
Instance.new("UICorner", Frame).CornerRadius = UDim.new(0, 8)

local Stroke = Instance.new("UIStroke")
Stroke.Color = Color3.fromRGB(55, 60, 75)
Stroke.Thickness = 1
Stroke.Parent = Frame

local TopBar = Instance.new("Frame")
TopBar.Size = UDim2.new(1, 0, 0, 28)
TopBar.BackgroundColor3 = Color3.fromRGB(30, 34, 44)
TopBar.BorderSizePixel = 0
TopBar.Parent = Frame
Instance.new("UICorner", TopBar).CornerRadius = UDim.new(0, 8)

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
Instance.new("UICorner", CloseBtn).CornerRadius = UDim.new(0, 5)

local ToggleBtn = Instance.new("TextButton")
ToggleBtn.Size = UDim2.new(1, -20, 0, 30)
ToggleBtn.Position = UDim2.new(0, 10, 0, 36)
ToggleBtn.BackgroundColor3 = Color3.fromRGB(38, 155, 85)
ToggleBtn.Text = "PvP: ATIVO"
ToggleBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
ToggleBtn.Font = Enum.Font.GothamBold
ToggleBtn.TextSize = 13
ToggleBtn.BorderSizePixel = 0
ToggleBtn.Parent = Frame
Instance.new("UICorner", ToggleBtn).CornerRadius = UDim.new(0, 6)

local CamBtn = Instance.new("TextButton")
CamBtn.Size = UDim2.new(0.5, -13, 0, 24)
CamBtn.Position = UDim2.new(0, 10, 0, 72)
CamBtn.BackgroundColor3 = Color3.fromRGB(48, 95, 165)
CamBtn.Text = "Cam: ON"
CamBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
CamBtn.Font = Enum.Font.GothamBold
CamBtn.TextSize = 11
CamBtn.BorderSizePixel = 0
CamBtn.Parent = Frame
Instance.new("UICorner", CamBtn).CornerRadius = UDim.new(0, 5)

local EvadeBtn = Instance.new("TextButton")
EvadeBtn.Size = UDim2.new(0.5, -13, 0, 24)
EvadeBtn.Position = UDim2.new(0.5, 3, 0, 72)
EvadeBtn.BackgroundColor3 = Color3.fromRGB(48, 95, 165)
EvadeBtn.Text = "Evade: ON"
EvadeBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
EvadeBtn.Font = Enum.Font.GothamBold
EvadeBtn.TextSize = 11
EvadeBtn.BorderSizePixel = 0
EvadeBtn.Parent = Frame
Instance.new("UICorner", EvadeBtn).CornerRadius = UDim.new(0, 5)

local TargetLabel = Instance.new("TextLabel")
TargetLabel.Size = UDim2.new(1, -20, 0, 20)
TargetLabel.Position = UDim2.new(0, 10, 0, 104)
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
RadiusLabel.Position = UDim2.new(0, 10, 0, 130)
RadiusLabel.BackgroundTransparency = 1
RadiusLabel.Text = "Raio: " .. tostring(math.floor(CONFIG.ENGAGE_RADIUS)) .. "s"
RadiusLabel.TextColor3 = Color3.fromRGB(165, 175, 195)
RadiusLabel.Font = Enum.Font.Gotham
RadiusLabel.TextSize = 12
RadiusLabel.TextXAlignment = Enum.TextXAlignment.Left
RadiusLabel.Parent = Frame

local MinusBtn = Instance.new("TextButton")
MinusBtn.Size = UDim2.new(0, 34, 0, 22)
MinusBtn.Position = UDim2.new(1, -84, 0, 130)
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
PlusBtn.Position = UDim2.new(1, -44, 0, 130)
PlusBtn.BackgroundColor3 = Color3.fromRGB(45, 50, 65)
PlusBtn.Text = "+15"
PlusBtn.TextColor3 = Color3.fromRGB(235, 240, 250)
PlusBtn.Font = Enum.Font.GothamBold
PlusBtn.TextSize = 11
PlusBtn.BorderSizePixel = 0
PlusBtn.Parent = Frame
Instance.new("UICorner", PlusBtn).CornerRadius = UDim.new(0, 5)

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

-- ================= CLEANUP & BOTÕES =================
local heartbeatConn = nil

local function cleanup()
	if killed then
		return
	end
	killed = true
	enabled = false
	currentTargetChar = nil
	currentTargetRoot = nil
	releaseAllKeys()
	pcall(function()
		RunService:UnbindFromRenderStep(CAM_BIND_NAME)
	end)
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
		stackInitialized = false
		ToggleBtn.BackgroundColor3 = Color3.fromRGB(38, 155, 85)
		ToggleBtn.Text = "PvP: ATIVO"
	else
		currentTargetChar = nil
		currentTargetRoot = nil
		stackInitialized = false
		releaseAllKeys()
		ToggleBtn.BackgroundColor3 = Color3.fromRGB(185, 115, 35)
		ToggleBtn.Text = "PvP: PAUSADO"
		TargetLabel.Text = "Alvo: Pausado"
	end
end)

CamBtn.MouseButton1Click:Connect(function()
	CONFIG.CAM_LOCK = not CONFIG.CAM_LOCK
	CamBtn.Text = CONFIG.CAM_LOCK and "Cam: ON" or "Cam: OFF"
	CamBtn.BackgroundColor3 = CONFIG.CAM_LOCK and Color3.fromRGB(48, 95, 165) or Color3.fromRGB(70, 74, 88)
end)

EvadeBtn.MouseButton1Click:Connect(function()
	CONFIG.AUTO_EVADE = not CONFIG.AUTO_EVADE
	EvadeBtn.Text = CONFIG.AUTO_EVADE and "Evade: ON" or "Evade: OFF"
	EvadeBtn.BackgroundColor3 = CONFIG.AUTO_EVADE and Color3.fromRGB(48, 95, 165) or Color3.fromRGB(70, 74, 88)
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

-- ================= LOOP PRINCIPAL (15 Hz) =================
local inferStep = 1.0 / CONFIG.INFERENCE_HZ

heartbeatConn = RunService.Heartbeat:Connect(function(dt)
	if killed or not enabled then
		return
	end

	updateTimers(dt)

	local myChar = LocalPlayer.Character
	if not myChar then
		currentTargetChar = nil
		currentTargetRoot = nil
		return
	end
	local myRoot = myChar:FindFirstChild("HumanoidRootPart")
	local myHum = myChar:FindFirstChildOfClass("Humanoid")
	if not myRoot or not myHum or myHum.Health <= 0 then
		currentTargetChar = nil
		currentTargetRoot = nil
		stackInitialized = false
		ragdollDuration = 0.0
		releaseAllKeys()
		TargetLabel.Text = "Alvo: Morto"
		return
	end

	inferAccum += dt
	if inferAccum < inferStep then
		return
	end
	local stepDt = inferAccum
	inferAccum = 0.0

	local oppChar, oppRoot, oppHum, oppDist = findNearbyOpponent(myChar, myRoot)
	if not oppChar or not oppRoot or not oppHum then
		if currentTargetChar ~= nil then
			currentTargetChar = nil
			currentTargetRoot = nil
			stackInitialized = false
			ragdollDuration = 0.0
			releaseAllKeys()
			TargetLabel.Text = "Alvo: Nenhum"
		end
		return
	end

	if oppChar ~= currentTargetChar then
		currentTargetChar = oppChar
		currentTargetRoot = oppRoot
		targetLockedAt = os.clock()
		stackInitialized = false
	end

	local meRagdoll, dist = pushAndFlattenObs(myChar, myRoot, myHum, oppChar, oppRoot, oppHum)
	if meRagdoll then
		ragdollDuration += stepDt
	else
		ragdollDuration = 0.0
	end

	local aFwd, aStr, _aYaw, aAct = predictActionFast()
	executeAction(aFwd, aStr, aAct, meRagdoll, dist)

	uiAccum += stepDt
	if uiAccum >= 0.2 then
		uiAccum = 0.0
		local status = meRagdoll and " [RAG]" or ""
		TargetLabel.Text = string.format("Alvo: %s (%.0fs)%s", oppChar.Name, oppDist or dist, status)
	end
end)
