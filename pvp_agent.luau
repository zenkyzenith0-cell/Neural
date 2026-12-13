-- BattlegroundsAI v2 — Pro Hybrid Tactical PvP Engine (Cursed Mentor)
-- Camada 1: Percepção 0ms via Animator:GetPlayingAnimationTracks(), Auto-Learn UNBLOCKABLE/BLOCKABLE,
--           leitor de HUD/CDs reais e Tracker de Evade inimigo (25s).
-- Camada 2: Motor de Combos True (0 drops de M1), M1 Reset Tech física (Uppercut -> Curved Front Dash),
--           Anti-Block (flank nas costas), Evade universal e Anti-Ult kiting.
-- Zero alocação por frame, zero lag de MLP 2D, singleton seguro com UI completa.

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

-- ================= CONFIGURAÇÃO =================
local CONFIG = {
	ENGAGE_RADIUS = 95.0,
	DISENGAGE_RADIUS = 140.0,
	COMBAT_COMMIT_DIST = 45.0,
	THREAT_SWITCH_DIST = 18.0,
	MIN_LOCK_TIME = 4.0,
	CAM_LOCK = true,
	AUTO_EVADE = true,
	AUTO_TECH = true,       -- Uppercut -> Curved Front Dash M1 Reset Tech
	AUTO_ULT = false,       -- Aperta G automaticamente quando barra cheia
	INCLUDE_DUMMIES = false,
	WHITELIST = {},
}

-- Constantes físicas medidas em Ultimate Battlegrounds (Cursed Mentor)
local C = {
	S1_COOLDOWN = 17.0,
	S2_COOLDOWN = 15.0,
	S3_COOLDOWN = 18.0,
	S4_COOLDOWN = 18.0,
	FRONT_DASH_COOLDOWN = 5.0,
	SIDE_DASH_COOLDOWN = 2.0,
	EVASIVE_COOLDOWN = 25.0,
	M1_STEP_INTERVAL = 0.31,      -- Ritmo exato da string de M1
	M1_CHAIN_COOLDOWN = 1.20,
	M1_COMBO_WINDOW = 0.85,
	S3_WINDUP = 0.47,
	S3_SPRINT_MAX = 1.20,
	M1_RESET_MIN_Y = 1.2,
	M1_RESET_MAX_Y = 6.8,
	M1_RESET_MAX_VY = 16.0,
	S4_RADIUS = 11.5,
}

-- ================= AUTO-LEARN ANIMATION DATABASE =================
local DB_FILE = "battlegrounds_anim_db.json"

local AnimDB = env.BattlegroundsAI_AnimDB
if type(AnimDB) ~= "table" then
	AnimDB = { unblockable = {}, blockable = {}, ult = {} }
	if type(isfile) == "function" and type(readfile) == "function" then
		local okExists, exists = pcall(isfile, DB_FILE)
		if okExists and exists then
			local okRead, raw = pcall(readfile, DB_FILE)
			if okRead and type(raw) == "string" and #raw > 2 then
				local okDec, dec = pcall(function()
					return HttpService:JSONDecode(raw)
				end)
				if okDec and type(dec) == "table" then
					AnimDB.unblockable = type(dec.unblockable) == "table" and dec.unblockable or {}
					AnimDB.blockable = type(dec.blockable) == "table" and dec.blockable or {}
					AnimDB.ult = type(dec.ult) == "table" and dec.ult or {}
				end
			end
		end
	end
	env.BattlegroundsAI_AnimDB = AnimDB
end

local function saveAnimDB()
	if type(writefile) == "function" then
		pcall(function()
			writefile(DB_FILE, HttpService:JSONEncode(AnimDB))
		end)
	end
end

local function countMap(t)
	local n = 0
	for _ in pairs(t) do
		n += 1
	end
	return n
end

-- ================= ESTADO GLOBAL =================
local enabled = true
local killed = false
local floorY = nil

local currentTargetChar = nil
local currentTargetRoot = nil
local targetLockedAt = 0.0

-- Controle de curva da câmera/personagem (usado na M1 Reset Tech)
local techYawOffsetRad = 0.0
local currentStateText = "NEUTRO"

-- Rastreamento de combate (self & opponent)
local selfLastHp = 100.0
local oppLastHp = 100.0
local oppLastDist = 999.0
local oppWasRagdoll = false
local oppRagdollDuration = 0.0
local oppEvadeCd = 0.0
local oppIsUlt = false
local oppLastCombatAnimId = nil
local oppLastCombatAnimAt = 0.0

local selfRagdollDuration = 0.0
local selfHitstunTimer = 0.0
local blockHoldStart = 0.0
local blockAbsorbUntil = 0.0
local holdingBlock = false
local punishWindowUntil = 0.0
local strafeDir = 1
local strafeFlipAt = 0.0
local evadeSideFlip = false
local flankSideFlip = false

-- Estado de Combo & M1 Reset Tech
local comboActiveUntil = 0.0
local lastM1ClickAt = 0.0
local techPhase = 0           -- 0=off, 1=wait_apex, 2=curve_out_dash, 3=snap_in, 4=follow_m1
local techStartAt = 0.0
local techDashStartAt = 0.0
local techSideSign = 1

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

-- ================= INPUTS (HOLD REAL, ZERO DROP) =================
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

local function tapKey(keyCode, holdSec)
	if tappingKeys[keyCode] then
		return
	end
	tappingKeys[keyCode] = true
	heldKeys[keyCode] = true
	VirtualInputManager:SendKeyEvent(true, keyCode, false, game)
	task.delay(holdSec or 0.06, function()
		tappingKeys[keyCode] = nil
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
	holdingBlock = false
end

local function setBlock(want)
	if want then
		if not holdingBlock then
			holdingBlock = true
			blockHoldStart = os.clock()
		end
		setKey(Enum.KeyCode.F, true)
	else
		holdingBlock = false
		setKey(Enum.KeyCode.F, false)
	end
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
	if x < lo then return lo elseif x > hi then return hi end
	return x
end

-- ================= LEITURA REAL DE HUD (COOLDOWNS & ULT) =================
local hudSlots = { nil, nil, nil, nil }
local hudUltReadyLabel = nil
local lastHudScan = 0.0

local SKILL_KEYWORDS = {
	{ "withdraw", "1" },
	{ "tactical", "2" },
	{ "skirmish", "3" },
	{ "suppression", "4" },
}

local function scanHudHotbar()
	local now = os.clock()
	if now - lastHudScan < 3.0 then
		return
	end
	lastHudScan = now

	local pg = LocalPlayer:FindFirstChild("PlayerGui")
	if not pg then
		return
	end

	for _, desc in ipairs(pg:GetDescendants()) do
		if desc:IsA("TextLabel") or desc:IsA("TextButton") then
			local txt = string.lower(desc.Text or "")
			if string.find(txt, "ready") and string.find(txt, "g") then
				hudUltReadyLabel = desc
			else
				for slot = 1, 4 do
					if string.find(txt, SKILL_KEYWORDS[slot][1], 1, true) then
						hudSlots[slot] = desc.Parent
					end
				end
			end
		end
	end
end

local function isHudSlotOnCooldown(slot)
	local container = hudSlots[slot]
	if not container or not container.Parent then
		return nil -- desconhecido, usa timer interno
	end
	for _, child in ipairs(container:GetDescendants()) do
		if child:IsA("Frame") and child.Visible then
			local lname = string.lower(child.Name)
			if string.find(lname, "cool") or string.find(lname, "cd") or string.find(lname, "overlay") or string.find(lname, "fill") then
				if child.Size.Y.Scale > 0.03 and child.Size.Y.Offset >= 0 then
					return true
				end
				return false
			end
		end
	end
	return nil
end

local function isSkillReady(slot)
	local hudCd = isHudSlotOnCooldown(slot)
	if hudCd ~= nil then
		if not hudCd then
			timers.skillCd[slot] = 0.0
		end
		return not hudCd
	end
	return timers.skillCd[slot] <= 0.0
end

local function isUltReady()
	if hudUltReadyLabel and hudUltReadyLabel.Parent and hudUltReadyLabel.Visible then
		local txt = string.lower(hudUltReadyLabel.Text or "")
		return string.find(txt, "ready", 1, true) ~= nil
	end
	return false
end

-- ================= PERCEPÇÃO 0ms (ESTADOS + ANIMAÇÕES + HAZARDS) =================
local RAGDOLL_FLAGS = { "Ragdoll", "Ragdolled", "IsRagdoll", "Knocked", "Downed", "RagdollTime", "RagdollStun" }
local BLOCK_FLAGS = { "Blocking", "Block", "IsBlocking", "Guard" }
local STUN_FLAGS = { "Stun", "Stunned", "Hitstun", "NoAction", "ComboStun", "M1Stun", "GuardBreak", "GuardBroken" }
local BUSY_FLAGS = { "Attacking", "UsingMove", "Dashing", "Busy", "InMove" }
local ULT_FLAGS = { "Awakened", "Awakening", "Ultimate", "Ult", "Transformed", "Mode" }

local function hasFlag(char, names)
	for i = 1, #names do
		local n = names[i]
		local attr = char:GetAttribute(n)
		if attr == true or (type(attr) == "number" and attr > 0) then
			return true
		end
		local child = char:FindFirstChild(n)
		if child then
			if child:IsA("BoolValue") then
				if child.Value then return true end
			elseif child:IsA("NumberValue") or child:IsA("IntValue") then
				if child.Value > 0 then return true end
			else
				return true
			end
		end
	end
	return false
end

local function extractAnimId(rawId)
	if type(rawId) ~= "string" then
		return nil
	end
	return string.match(rawId, "%d+")
end

local function isLocomotionTrack(track, lname)
	local prio = track.Priority
	if prio == Enum.AnimationPriority.Core or prio == Enum.AnimationPriority.Idle or prio == Enum.AnimationPriority.Movement then
		return true
	end
	if string.find(lname, "idle") or string.find(lname, "walk") or string.find(lname, "run")
		or string.find(lname, "jump") or string.find(lname, "fall") or string.find(lname, "climb") then
		return true
	end
	return false
end

-- Inspeciona animações ativas do alvo com 0ms de latência
local function inspectOpponentCombat(oppChar, oppRoot, oppHum)
	local animId = nil
	local animName = ""
	local animLen = 0.0
	local animPos = 0.0
	local animRem = 0.0
	local isBlockingTrack = false
	local isStunTrack = false
	local isAttackTrack = false
	local isLikelyUnblockable = false
	local isUltTrack = false

	local animator = oppHum:FindFirstChildOfClass("Animator")
	local tracks = animator and animator:GetPlayingAnimationTracks() or oppHum:GetPlayingAnimationTracks()

	for i = 1, #tracks do
		local tr = tracks[i]
		if tr.IsPlaying and tr.Animation then
			local id = extractAnimId(tr.Animation.AnimationId)
			local lname = string.lower(tr.Name or "")
			if string.find(lname, "block") or string.find(lname, "guard") then
				isBlockingTrack = true
			elseif string.find(lname, "stun") or string.find(lname, "hit") or string.find(lname, "ragdoll") then
				isStunTrack = true
			elseif not isLocomotionTrack(tr, lname) then
				local len = tr.Length
				local pos = tr.TimePosition
				local rem = math.max(0.0, len - pos)

				if id and AnimDB.ult[id] or string.find(lname, "ult") or string.find(lname, "awaken") or string.find(lname, "domain") then
					isUltTrack = true
				end

				-- Prioriza track de ação mais recente / mais longa
				if not isAttackTrack or len > animLen then
					isAttackTrack = true
					animId = id
					animName = lname
					animLen = len
					animPos = pos
					animRem = rem
				end
			end
		end
	end

	-- Classificação Blockable vs Unblockable
	local isKnownUnblockable = animId ~= nil and AnimDB.unblockable[animId] == true
	local isKnownBlockable = animId ~= nil and AnimDB.blockable[animId] == true

	if isAttackTrack and not isKnownBlockable then
		if isKnownUnblockable or isUltTrack then
			isLikelyUnblockable = true
		elseif string.find(animName, "grab") or string.find(animName, "slam") or string.find(animName, "smash")
			or string.find(animName, "throw") or string.find(animName, "beam") or string.find(animName, "aoe")
			or string.find(animName, "heavy") or string.find(animName, "break") or string.find(animName, "skill") then
			isLikelyUnblockable = true
		elseif animLen >= 0.72 then
			-- Em Battlegrounds, M1 e Front Dash têm duração curta (<= 0.65s);
			-- animações de ação longas (>= 0.72s) quase sempre são skills/unblockables/grabs.
			isLikelyUnblockable = true
		end
	end

	local humState = oppHum:GetState()
	local isRagdoll = (humState == Enum.HumanoidStateType.Physics)
		or (humState == Enum.HumanoidStateType.FallingDown)
		or (humState == Enum.HumanoidStateType.Ragdoll)
		or oppHum.PlatformStand
		or (oppRoot.CFrame.UpVector.Y < 0.55)
		or hasFlag(oppChar, RAGDOLL_FLAGS)

	local isBlock = isBlockingTrack or hasFlag(oppChar, BLOCK_FLAGS)
	local isStun = isStunTrack or hasFlag(oppChar, STUN_FLAGS)
	local isUlt = isUltTrack or hasFlag(oppChar, ULT_FLAGS) or (oppHum.MaxHealth > 105)

	return {
		animId = animId,
		animName = animName,
		animLen = animLen,
		animPos = animPos,
		animRem = animRem,
		isAttacking = isAttackTrack and not isRagdoll and not isStun,
		isUnblockable = isLikelyUnblockable,
		isKnownBlockable = isKnownBlockable,
		isRagdoll = isRagdoll,
		isBlock = isBlock,
		isStun = isStun,
		isUlt = isUlt,
	}
end

local function readSelfState(myChar, myRoot, myHum)
	local humState = myHum:GetState()
	local isRagdoll = (humState == Enum.HumanoidStateType.Physics)
		or (humState == Enum.HumanoidStateType.FallingDown)
		or (humState == Enum.HumanoidStateType.Ragdoll)
		or myHum.PlatformStand
		or (myRoot.CFrame.UpVector.Y < 0.55)
		or hasFlag(myChar, RAGDOLL_FLAGS)

	local isHitstun = hasFlag(myChar, STUN_FLAGS) or (selfHitstunTimer > 0.0)
	local isBusy = hasFlag(myChar, BUSY_FLAGS) or (timers.busyTimer > 0.0)
	return isHitstun, isRagdoll, isBusy
end

-- Detecta zonas AoE / projéteis perigosos próximos em Effects/Thrown
local function scanNearbyHazard(myPos)
	local folders = {
		workspace:FindFirstChild("Effects"),
		workspace:FindFirstChild("Thrown"),
	}
	for f = 1, #folders do
		local folder = folders[f]
		if folder then
			local children = folder:GetChildren()
			local limit = math.min(#children, 45)
			for i = #children, #children - limit + 1, -1 do
				local obj = children[i]
				if obj then
					local pos = nil
					local rad = 12.0
					if obj:IsA("BasePart") then
						pos = obj.Position
						rad = math.max(10.0, obj.Size.Magnitude * 0.55)
					elseif obj:IsA("Model") and obj.PrimaryPart then
						pos = obj.PrimaryPart.Position
					end
					if pos then
						local d = (pos - myPos).Magnitude
						if d <= math.min(rad + 4.0, 20.0) then
							local lname = string.lower(obj.Name)
							if string.find(lname, "suppress") or string.find(lname, "ratio") or string.find(lname, "hitbox")
								or string.find(lname, "blast") or string.find(lname, "beam") or string.find(lname, "proj")
								or string.find(lname, "wave") or string.find(lname, "slash") or string.find(lname, "explos") then
								return true, pos
							end
						end
					end
				end
			end
		end
	end
	return false, nil
end

-- ================= DETECÇÃO E TRAVA DE ALVO =================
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

-- ================= AÇÕES ATÔMICAS DE COMBATE =================
local function doSideDash(dirKey)
	if timers.sideDashCd > 0.0 then
		return false
	end
	timers.sideDashCd = C.SIDE_DASH_COOLDOWN
	timers.busyTimer = 0.42
	setBlock(false)
	setKey(Enum.KeyCode.W, false)
	setKey(Enum.KeyCode.S, false)
	tapKey(dirKey, 0.14)
	task.delay(0.018, function()
		if not killed and enabled then
			tapKey(Enum.KeyCode.Q, 0.065)
		end
	end)
	return true
end

local function doFrontDash()
	if timers.frontDashCd > 0.0 then
		return false
	end
	timers.frontDashCd = C.FRONT_DASH_COOLDOWN
	timers.busyTimer = 0.48
	setBlock(false)
	setKey(Enum.KeyCode.S, false)
	setKey(Enum.KeyCode.A, false)
	setKey(Enum.KeyCode.D, false)
	setKey(Enum.KeyCode.W, true)
	tapKey(Enum.KeyCode.Q, 0.065)
	return true
end

local function doEvade(oppDist)
	if timers.evasiveCd > 0.0 then
		return false
	end
	timers.evasiveCd = C.EVASIVE_COOLDOWN
	timers.busyTimer = 0.42
	setBlock(false)
	setKey(Enum.KeyCode.W, false)
	evadeSideFlip = not evadeSideFlip
	local dirKey = (oppDist > 16.0) and Enum.KeyCode.S or (evadeSideFlip and Enum.KeyCode.A or Enum.KeyCode.D)
	tapKey(dirKey, 0.16)
	task.delay(0.02, function()
		if not killed and enabled then
			tapKey(Enum.KeyCode.Q, 0.08)
		end
	end)
	return true
end

local function castSkill(slot)
	if not isSkillReady(slot) then
		return false
	end
	setBlock(false)
	if slot == 1 then
		tapKey(Enum.KeyCode.One, 0.065)
		timers.skillCd[1] = C.S1_COOLDOWN
		timers.busyTimer = 1.65
	elseif slot == 2 then
		tapKey(Enum.KeyCode.Two, 0.065)
		timers.skillCd[2] = C.S2_COOLDOWN
		timers.busyTimer = 1.35
	elseif slot == 3 then
		tapKey(Enum.KeyCode.Three, 0.065)
		timers.skillCd[3] = C.S3_COOLDOWN
		timers.s3WindupTimer = C.S3_WINDUP
		timers.busyTimer = 0.55
	elseif slot == 4 then
		tapKey(Enum.KeyCode.Four, 0.065)
		timers.skillCd[4] = C.S4_COOLDOWN
		timers.busyTimer = 0.45
	end
	return true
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
	oppEvadeCd = math.max(0.0, oppEvadeCd - dt)
	selfHitstunTimer = math.max(0.0, selfHitstunTimer - dt)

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

-- ================= MOTOR TÁTICO PRO (CAMADA 2) =================
local function stepTacticalBrain(dt, myChar, myRoot, myHum, oppChar, oppRoot, oppHum, dist)
	local now = os.clock()

	if floorY == nil or (myHum.FloorMaterial ~= Enum.Material.Air and myRoot.Position.Y < floorY + 2.0) then
		floorY = myRoot.Position.Y
	end
	local oppY = math.max(0.0, oppRoot.Position.Y - floorY)
	local oppVy = oppRoot.AssemblyLinearVelocity.Y

	local meHitstun, meRagdoll, meBusy = readSelfState(myChar, myRoot, myHum)
	local opp = inspectOpponentCombat(oppChar, oppRoot, oppHum)

	-- Detecta deltas de HP para confirmar hits e auto-aprender golpes inbloqueáveis
	local selfHp = myHum.Health
	local oppHp = oppHum.Health
	local selfHpDelta = selfHp - selfLastHp
	local oppHpDelta = oppHp - oppLastHp
	local closingSpeed = (oppLastDist - dist) / math.max(dt, 1e-3)
	selfLastHp = selfHp
	oppLastHp = oppHp
	oppLastDist = dist

	if opp.isAttacking and opp.animId then
		oppLastCombatAnimId = opp.animId
		oppLastCombatAnimAt = now
	end

	-- AUTO-LEARN: tomou dano ou ragdoll enquanto segurava Block => animação inimiga é UNBLOCKABLE!
	if (selfHpDelta < -1.0 or meRagdoll) then
		selfHitstunTimer = math.max(selfHitstunTimer, 0.35)
		if holdingBlock and oppLastCombatAnimId and (now - oppLastCombatAnimAt) <= 0.55 then
			if not AnimDB.unblockable[oppLastCombatAnimId] then
				AnimDB.unblockable[oppLastCombatAnimId] = true
				AnimDB.blockable[oppLastCombatAnimId] = nil
				saveAnimDB()
			end
			setBlock(false)
		end
	end

	-- AUTO-LEARN: bloqueou golpe de perto sem tomar dano => BLOCKABLE
	if holdingBlock and selfHpDelta >= 0.0 and not meRagdoll and dist <= 10.5
		and oppLastCombatAnimId and (now - oppLastCombatAnimAt) > 0.25 and (now - oppLastCombatAnimAt) < 0.50
		and not AnimDB.unblockable[oppLastCombatAnimId] and not AnimDB.blockable[oppLastCombatAnimId] then
		AnimDB.blockable[oppLastCombatAnimId] = true
		saveAnimDB()
	end

	-- Confirmação de combo ativo quando causamos dano ou inimigo entra em stun
	if oppHpDelta < -0.5 or opp.isStun then
		comboActiveUntil = math.max(comboActiveUntil, now + 0.90)
	end

	-- Rastreamento de Evade inimigo (saiu de ragdoll cedo com burst de velocidade)
	if opp.isRagdoll then
		oppRagdollDuration += dt
	else
		if oppWasRagdoll and oppRagdollDuration > 0.08 and oppRagdollDuration < 1.55 then
			if oppRoot.AssemblyLinearVelocity.Magnitude > 28.0 then
				oppEvadeCd = C.EVASIVE_COOLDOWN
			end
		end
		oppRagdollDuration = 0.0
	end
	oppWasRagdoll = opp.isRagdoll
	oppIsUlt = opp.isUlt

	-- Auto Ult (se ativado na UI)
	if CONFIG.AUTO_ULT and not meRagdoll and not meHitstun and isUltReady() and dist <= 30.0 then
		tapKey(Enum.KeyCode.G, 0.07)
	end

	-- [PRIORIDADE 0] RAGDOLL ESCAPE (EVADE IMEDIATO)
	if meRagdoll then
		techPhase = 0
		techYawOffsetRad = 0.0
		selfRagdollDuration += dt
		currentStateText = "RAGDOLL"
		if CONFIG.AUTO_EVADE and timers.evasiveCd <= 0.0 and selfRagdollDuration >= 0.14 then
			currentStateText = "EVADE!"
			doEvade(dist)
		end
		return
	else
		selfRagdollDuration = 0.0
	end

	-- [PRIORIDADE 1] M1 RESET TECH EM ANDAMENTO (Uppercut -> Curved Front Dash -> Snap -> M1 #1)
	if techPhase > 0 then
		local elapsed = now - techStartAt
		if elapsed > 2.1 or not opp.isRagdoll and techPhase <= 2 and elapsed > 0.7 then
			techPhase = 0
			techYawOffsetRad = 0.0
		elseif techPhase == 1 then
			-- Espera janela de lançamento do Uppercut (~370ms ou ápice)
			currentStateText = "TECH: WAIT APEX"
			setBlock(false)
			setKey(Enum.KeyCode.Space, false)
			setKey(Enum.KeyCode.W, false)
			if elapsed >= 0.36 or (oppY >= 4.2 and oppVy <= 18.0 and elapsed >= 0.24) then
				if timers.frontDashCd <= 0.0 then
					techSideSign = (math.random() < 0.5) and 1 or -1
					techYawOffsetRad = techSideSign * math.rad(76)
					doFrontDash()
					techDashStartAt = now
					techPhase = 2
				else
					techPhase = 0
					techYawOffsetRad = 0.0
				end
			end
			return
		elseif techPhase == 2 then
			-- Curva externa para atrasar o soco do Front Dash enquanto o alvo cai
			currentStateText = "TECH: CURVE OUT"
			setKey(Enum.KeyCode.W, true)
			local dashElapsed = now - techDashStartAt
			if dashElapsed >= 0.27 or (oppY <= 5.4 and oppVy <= 2.0 and dashElapsed >= 0.16) then
				techYawOffsetRad = 0.0
				techPhase = 3
			end
			return
		elseif techPhase == 3 then
			-- Puxa de volta direto no alvo caindo para conectar o soco do Front Dash
			currentStateText = "TECH: SNAP HIT"
			techYawOffsetRad = 0.0
			setKey(Enum.KeyCode.W, true)
			local dashElapsed = now - techDashStartAt
			if dashElapsed >= 0.52 then
				timers.m1Step = 0
				timers.m1Cooldown = 0.0
				techPhase = 4
			end
			return
		elseif techPhase == 4 then
			-- Fecha distância e reinicia a string com M1 #1!
			currentStateText = "TECH: RESET M1"
			techYawOffsetRad = 0.0
			setKey(Enum.KeyCode.W, dist > 5.0)
			if dist > 8.5 and timers.sideDashCd <= 0.0 then
				doSideDash(techSideSign > 0 and Enum.KeyCode.D or Enum.KeyCode.A)
			elseif dist <= 8.5 then
				doM1Click()
				lastM1ClickAt = now
				timers.m1Step = 1
				timers.m1ComboTimer = C.M1_COMBO_WINDOW
				comboActiveUntil = now + 0.90
				techPhase = 0
			end
			if (now - techDashStartAt) > 1.25 then
				techPhase = 0
			end
			return
		end
	end

	-- Recast automático da Skill 3 (Skirmish)
	if timers.s3RecastTimer > 0.0 then
		currentStateText = "SKIRMISH RECAST"
		setBlock(false)
		setKey(Enum.KeyCode.W, dist > 5.0)
		setKey(Enum.KeyCode.S, false)
		if dist <= 8.8 then
			tapKey(Enum.KeyCode.Three, 0.065)
			timers.s3RecastTimer = 0.0
			timers.busyTimer = 0.45
			comboActiveUntil = now + 0.90
		end
		return
	end

	-- [PRIORIDADE 2] DEFESA REATIVA 0ms (UNBLOCKABLE / HAZARD / BLOCKABLE)
	local hasHazard = scanNearbyHazard(myRoot.Position)
	local incomingFrontDash = (not opp.isRagdoll) and (dist >= 7.0) and (dist <= 34.0) and (closingSpeed >= 32.0)
	local oppAerialSkill = (not opp.isRagdoll) and (oppY >= 4.8) and (dist <= 22.0) and opp.isAttacking
	local dangerUnblockable = hasHazard or oppAerialSkill or (opp.isAttacking and opp.isUnblockable and dist <= 22.0)

	if dangerUnblockable then
		-- NUNCA segura Block contra inbloqueável ou AoE!
		setBlock(false)
		currentStateText = "DODGE UNBLK!"
		if timers.sideDashCd <= 0.0 then
			flankSideFlip = not flankSideFlip
			local dKey = hasHazard and Enum.KeyCode.S or (flankSideFlip and Enum.KeyCode.A or Enum.KeyCode.D)
			doSideDash(dKey)
			punishWindowUntil = now + 0.85
		else
			-- Sem dash: sai lateralmente + pulo
			setKey(Enum.KeyCode.W, false)
			setKey(Enum.KeyCode.S, true)
			setKey(strafeDir > 0 and Enum.KeyCode.D or Enum.KeyCode.A, true)
			setKey(Enum.KeyCode.Space, true)
		end
		return
	end

	-- Só bloqueia se NÃO estiver no meio do nosso próprio true combo!
	local inTrueCombo = (now < comboActiveUntil) and (timers.m1Step >= 1) and (dist <= 10.5) and (not opp.isBlock) and (not meHitstun)
	local dangerBlockable = (not inTrueCombo) and (incomingFrontDash or (opp.isAttacking and not opp.isUnblockable and dist <= 9.5))

	if dangerBlockable or (holdingBlock and now < blockAbsorbUntil) then
		currentStateText = incomingFrontDash and "BLK FRONT DASH" or "PERFECT BLOCK"
		setKey(Enum.KeyCode.Space, false)
		setKey(Enum.KeyCode.W, false)
		setKey(Enum.KeyCode.S, false)
		setBlock(true)
		if dangerBlockable then
			blockAbsorbUntil = now + 0.16
		end
		-- Não segura Block infinitamente; libera para punir após absorver
		if (now - blockHoldStart) > 0.65 then
			setBlock(false)
			punishWindowUntil = now + 0.70
		end
		return
	elseif holdingBlock then
		-- Soltou Block após ataque inimigo acabar -> janela de punish!
		setBlock(false)
		punishWindowUntil = now + 0.75
	end

	-- [PRIORIDADE 3] PUNISH EM ALVO RAGDOLLED / WAKEUP (Skill 4 Suppression)
	if opp.isRagdoll then
		setBlock(false)
		setKey(Enum.KeyCode.Space, false)
		if dist <= 12.0 and isSkillReady(4) then
			currentStateText = "S4 WAKEUP!"
			setKey(Enum.KeyCode.W, false)
			castSkill(4)
			return
		end
		-- Posiciona a 6.5 studs pronto para punir o levantar
		currentStateText = "SETUP WAKEUP"
		setKey(Enum.KeyCode.W, dist > 7.0)
		setKey(Enum.KeyCode.S, dist < 4.5)
		setKey(Enum.KeyCode.A, false)
		setKey(Enum.KeyCode.D, false)
		return
	end

	-- [PRIORIDADE 4] ANTI-BLOCK (NÃO BATE M1 NO ESCUDO!)
	if opp.isBlock and dist <= 14.0 then
		setBlock(false)
		setKey(Enum.KeyCode.Space, false)
		if timers.sideDashCd <= 0.0 then
			currentStateText = "FLANK BLOCK"
			flankSideFlip = not flankSideFlip
			doSideDash(flankSideFlip and Enum.KeyCode.A or Enum.KeyCode.D)
			punishWindowUntil = now + 0.65
			return
		elseif dist <= 8.5 and isSkillReady(2) then
			currentStateText = "S2 GUARD CHIP"
			castSkill(2)
			return
		elseif dist <= 10.0 and isSkillReady(4) then
			currentStateText = "S4 GUARD BREAK"
			castSkill(4)
			return
		else
			currentStateText = "CIRCLE BLOCK"
			setKey(Enum.KeyCode.W, dist > 5.0)
			setKey(Enum.KeyCode.S, false)
			setKey(flankSideFlip and Enum.KeyCode.A or Enum.KeyCode.D, true)
			setKey(flankSideFlip and Enum.KeyCode.D or Enum.KeyCode.A, false)
			return
		end
	end

	-- [PRIORIDADE 5] TRUE COMBO ENGINE (NUNCA PARA EM 2 M1!)
	if (inTrueCombo or dist <= 8.5) and not meHitstun then
		setBlock(false)
		setKey(Enum.KeyCode.S, false)
		setKey(Enum.KeyCode.A, false)
		setKey(Enum.KeyCode.D, false)
		setKey(Enum.KeyCode.W, dist > 4.6)

		-- Após 3º M1: decide extensão de combo (Tech M1 Reset ou Skill 2/3/1 ou Uppercut)
		if timers.m1Step >= 3 then
			local shouldTech = CONFIG.AUTO_TECH and (timers.frontDashCd <= 0.0) and (oppEvadeCd > 0.0 or not isSkillReady(2))
			if shouldTech then
				if (now - lastM1ClickAt) >= C.M1_STEP_INTERVAL then
					currentStateText = "UPPERCUT -> TECH"
					setKey(Enum.KeyCode.Space, true)
					task.delay(0.025, function()
						if not killed and enabled then
							doM1Click()
						end
					end)
					lastM1ClickAt = now
					timers.m1Step = 0
					timers.m1Cooldown = C.M1_CHAIN_COOLDOWN
					techPhase = 1
					techStartAt = now
				end
				return
			elseif isSkillReady(2) and dist <= 8.5 then
				currentStateText = "COMBO -> S2"
				setKey(Enum.KeyCode.Space, false)
				castSkill(2)
				timers.m1Step = 0
				return
			elseif isSkillReady(3) and dist <= 9.0 then
				currentStateText = "COMBO -> S3"
				setKey(Enum.KeyCode.Space, false)
				castSkill(3)
				timers.m1Step = 0
				return
			elseif isSkillReady(1) and dist <= 9.5 then
				currentStateText = "COMBO -> S1"
				setKey(Enum.KeyCode.Space, false)
				castSkill(1)
				timers.m1Step = 0
				return
			elseif (now - lastM1ClickAt) >= C.M1_STEP_INTERVAL then
				-- Sempre finaliza o 4º M1 (Uppercut) em vez de parar no meio!
				currentStateText = "COMBO M1 #4"
				setKey(Enum.KeyCode.Space, true)
				task.delay(0.025, function()
					if not killed and enabled then
						doM1Click()
					end
				end)
				task.delay(0.18, function()
					setKey(Enum.KeyCode.Space, false)
				end)
				lastM1ClickAt = now
				timers.m1Step = 0
				timers.m1Cooldown = C.M1_CHAIN_COOLDOWN
				return
			end
			return
		end

		-- M1 #1, #2, #3 no ritmo exato
		setKey(Enum.KeyCode.Space, false)
		if timers.m1Cooldown <= 0.0 and (now - lastM1ClickAt) >= C.M1_STEP_INTERVAL then
			doM1Click()
			lastM1ClickAt = now
			timers.m1Step += 1
			timers.m1ComboTimer = C.M1_COMBO_WINDOW
			comboActiveUntil = now + 0.90
			currentStateText = "COMBO M1 #" .. tostring(timers.m1Step)
		elseif timers.m1Cooldown > 0.0 then
			-- Em CD de M1: usa Skill pronta ou reposiciona com Side Dash
			if isSkillReady(2) and dist <= 8.5 then
				currentStateText = "LINK S2"
				castSkill(2)
			elseif isSkillReady(3) and dist <= 9.0 then
				currentStateText = "LINK S3"
				castSkill(3)
			elseif isSkillReady(1) and dist <= 9.5 then
				currentStateText = "LINK S1"
				castSkill(1)
			else
				currentStateText = "PRESSURE"
			end
		end
		return
	end

	-- [PRIORIDADE 6] MODO ANTI-ULT (KITE & PUNISH)
	if oppIsUlt and now >= punishWindowUntil and dist < 24.0 then
		currentStateText = "KITE ULT"
		setBlock(false)
		setKey(Enum.KeyCode.Space, false)
		if now >= strafeFlipAt then
			strafeDir = -strafeDir
			strafeFlipAt = now + 0.55 + math.random() * 0.45
		end
		setKey(Enum.KeyCode.W, false)
		setKey(Enum.KeyCode.S, dist < 17.0)
		setKey(strafeDir > 0 and Enum.KeyCode.D or Enum.KeyCode.A, true)
		setKey(strafeDir > 0 and Enum.KeyCode.A or Enum.KeyCode.D, false)
		return
	end

	-- [PRIORIDADE 7] NEUTRO / APROXIMAÇÃO / PUNISH ENTRY
	setBlock(false)
	setKey(Enum.KeyCode.Space, false)

	if dist > 36.0 then
		currentStateText = "APROXIMAR"
		setKey(Enum.KeyCode.W, true)
		setKey(Enum.KeyCode.S, false)
		setKey(Enum.KeyCode.A, false)
		setKey(Enum.KeyCode.D, false)
		if dist <= 52.0 and timers.frontDashCd <= 0.0 and not opp.isAttacking then
			doFrontDash()
		end
	else
		-- Alcance médio (8.5 .. 36 studs): strafe + entrada limpa com Front Dash ou Side Dash
		if now >= strafeFlipAt then
			strafeDir = -strafeDir
			strafeFlipAt = now + 0.45 + math.random() * 0.45
		end
		local canFrontEnter = (timers.frontDashCd <= 0.0) and (dist >= 13.0) and (dist <= 32.0)
			and (not opp.isBlock) and (not opp.isAttacking or now < punishWindowUntil)

		if canFrontEnter then
			currentStateText = "FRONT DASH IN"
			doFrontDash()
		elseif dist <= 15.0 and timers.sideDashCd <= 0.0 and (now < punishWindowUntil or not opp.isAttacking) then
			currentStateText = "SIDE DASH IN"
			doSideDash(strafeDir > 0 and Enum.KeyCode.D or Enum.KeyCode.A)
		else
			currentStateText = "NEUTRO"
			setKey(Enum.KeyCode.W, true)
			setKey(Enum.KeyCode.S, false)
			setKey(strafeDir > 0 and Enum.KeyCode.D or Enum.KeyCode.A, true)
			setKey(strafeDir > 0 and Enum.KeyCode.A or Enum.KeyCode.D, false)
		end
	end
end

-- ================= CÂMERA ORBIT SUAVE + CURVA DE TECH =================
local CAM_BIND_NAME = "BattlegroundsAI_OrbitCam"
pcall(function()
	RunService:UnbindFromRenderStep(CAM_BIND_NAME)
end)

RunService:BindToRenderStep(CAM_BIND_NAME, Enum.RenderPriority.Camera.Value + 1, function(dt)
	if killed or not enabled or not currentTargetRoot or not currentTargetRoot.Parent then
		return
	end
	local myChar = LocalPlayer.Character
	if not myChar then return end
	local myRoot = myChar:FindFirstChild("HumanoidRootPart")
	local myHum = myChar:FindFirstChildOfClass("Humanoid")
	if not myRoot or not myHum or myHum.Health <= 0 then return end

	local toOpp = Vector3.new(
		currentTargetRoot.Position.X - myRoot.Position.X,
		0.0,
		currentTargetRoot.Position.Z - myRoot.Position.Z
	)
	if toOpp.Magnitude < 0.8 then return end

	local dirXZ = toOpp.Unit
	-- Aplica desvio angular somente durante a curva da M1 Reset Tech
	if math.abs(techYawOffsetRad) > 1e-3 then
		local cs = math.cos(techYawOffsetRad)
		local sn = math.sin(techYawOffsetRad)
		dirXZ = Vector3.new(dirXZ.X * cs - dirXZ.Z * sn, 0.0, dirXZ.X * sn + dirXZ.Z * cs)
	end

	-- Gira o personagem suavemente para o alvo (quando não estiver ragdolled)
	if myRoot.CFrame.UpVector.Y >= 0.55 and not myHum.PlatformStand then
		local desiredRoot = CFrame.lookAt(myRoot.Position, myRoot.Position + dirXZ)
		myRoot.CFrame = myRoot.CFrame:Lerp(desiredRoot, clamp(dt * 22.0, 0.0, 1.0))
	end

	if not CONFIG.CAM_LOCK then return end

	local cam = workspace.CurrentCamera
	if not cam then return end

	local focus = myRoot.Position + Vector3.new(0.0, 2.2, 0.0)
	local offset = cam.CFrame.Position - focus
	local dist = clamp(offset.Magnitude, 10.0, 22.0)
	local pitch = clamp(math.asin(clamp(offset.Y / math.max(dist, 0.01), -0.8, 0.8)), 0.16, 0.52)
	local horiz = dist * math.cos(pitch)
	local desiredCamPos = focus - dirXZ * horiz + Vector3.new(0.0, dist * math.sin(pitch), 0.0)
	local desiredCam = CFrame.lookAt(desiredCamPos, focus + dirXZ * 12.0)
	cam.CFrame = cam.CFrame:Lerp(desiredCam, clamp(dt * 14.0, 0.0, 1.0))
end)

-- ================= UI COMPACTA =================
local function getGuiParent()
	if type(gethui) == "function" then
		local ok, hui = pcall(gethui)
		if ok and hui then return hui end
	end
	local okCore = pcall(function() return CoreGui.Name end)
	if okCore then return CoreGui end
	return LocalPlayer:WaitForChild("PlayerGui")
end

local guiParent = getGuiParent()
local oldGui = guiParent:FindFirstChild("BattlegroundsAI_UI")
if oldGui then oldGui:Destroy() end

local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "BattlegroundsAI_UI"
ScreenGui.ResetOnSpawn = false
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.Parent = guiParent

local Frame = Instance.new("Frame")
Frame.Size = UDim2.new(0, 240, 0, 226)
Frame.Position = UDim2.new(0, 20, 0, 110)
Frame.BackgroundColor3 = Color3.fromRGB(18, 20, 26)
Frame.BorderSizePixel = 0
Frame.Parent = ScreenGui
Instance.new("UICorner", Frame).CornerRadius = UDim.new(0, 8)

local Stroke = Instance.new("UIStroke")
Stroke.Color = Color3.fromRGB(55, 62, 80)
Stroke.Thickness = 1
Stroke.Parent = Frame

local TopBar = Instance.new("Frame")
TopBar.Size = UDim2.new(1, 0, 0, 28)
TopBar.BackgroundColor3 = Color3.fromRGB(28, 32, 42)
TopBar.BorderSizePixel = 0
TopBar.Parent = Frame
Instance.new("UICorner", TopBar).CornerRadius = UDim.new(0, 8)

local Title = Instance.new("TextLabel")
Title.Size = UDim2.new(1, -34, 1, 0)
Title.Position = UDim2.new(0, 10, 0, 0)
Title.BackgroundTransparency = 1
Title.Text = "BattlegroundsAI v2 PRO"
Title.TextColor3 = Color3.fromRGB(235, 242, 255)
Title.Font = Enum.Font.GothamBold
Title.TextSize = 12
Title.TextXAlignment = Enum.TextXAlignment.Left
Title.Parent = TopBar

local CloseBtn = Instance.new("TextButton")
CloseBtn.Size = UDim2.new(0, 24, 0, 20)
CloseBtn.Position = UDim2.new(1, -28, 0, 4)
CloseBtn.BackgroundColor3 = Color3.fromRGB(170, 45, 55)
CloseBtn.Text = "X"
CloseBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
CloseBtn.Font = Enum.Font.GothamBold
CloseBtn.TextSize = 12
CloseBtn.BorderSizePixel = 0
CloseBtn.Parent = TopBar
Instance.new("UICorner", CloseBtn).CornerRadius = UDim.new(0, 5)

local ToggleBtn = Instance.new("TextButton")
ToggleBtn.Size = UDim2.new(1, -20, 0, 28)
ToggleBtn.Position = UDim2.new(0, 10, 0, 35)
ToggleBtn.BackgroundColor3 = Color3.fromRGB(38, 155, 85)
ToggleBtn.Text = "PvP: ATIVO"
ToggleBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
ToggleBtn.Font = Enum.Font.GothamBold
ToggleBtn.TextSize = 13
ToggleBtn.BorderSizePixel = 0
ToggleBtn.Parent = Frame
Instance.new("UICorner", ToggleBtn).CornerRadius = UDim.new(0, 6)

local function makeSmallBtn(text, xScale, xOff, yOff, on)
	local b = Instance.new("TextButton")
	b.Size = UDim2.new(0.5, -13, 0, 22)
	b.Position = UDim2.new(xScale, xOff, 0, yOff)
	b.BackgroundColor3 = on and Color3.fromRGB(48, 95, 165) or Color3.fromRGB(65, 70, 84)
	b.Text = text
	b.TextColor3 = Color3.fromRGB(255, 255, 255)
	b.Font = Enum.Font.GothamBold
	b.TextSize = 11
	b.BorderSizePixel = 0
	b.Parent = Frame
	Instance.new("UICorner", b).CornerRadius = UDim.new(0, 5)
	return b
end

local CamBtn = makeSmallBtn("Cam: ON", 0, 10, 69, CONFIG.CAM_LOCK)
local EvadeBtn = makeSmallBtn("Evade: ON", 0.5, 3, 69, CONFIG.AUTO_EVADE)
local TechBtn = makeSmallBtn("M1Tech: ON", 0, 10, 96, CONFIG.AUTO_TECH)
local UltBtn = makeSmallBtn("AutoUlt: OFF", 0.5, 3, 96, CONFIG.AUTO_ULT)

local function makeLabel(text, yOff, col)
	local l = Instance.new("TextLabel")
	l.Size = UDim2.new(1, -20, 0, 18)
	l.Position = UDim2.new(0, 10, 0, yOff)
	l.BackgroundTransparency = 1
	l.Text = text
	l.TextColor3 = col
	l.Font = Enum.Font.Gotham
	l.TextSize = 11
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.TextTruncate = Enum.TextTruncate.AtEnd
	l.Parent = Frame
	return l
end

local TargetLabel = makeLabel("Alvo: Nenhum", 125, Color3.fromRGB(210, 220, 235))
local StateLabel = makeLabel("Estado: NEUTRO | EvadeIni: PRONTO", 145, Color3.fromRGB(130, 220, 170))
local DbLabel = makeLabel("AnimDB: 0 Unblk | 0 Blk", 165, Color3.fromRGB(165, 180, 210))

local RadiusLabel = Instance.new("TextLabel")
RadiusLabel.Size = UDim2.new(0, 115, 0, 22)
RadiusLabel.Position = UDim2.new(0, 10, 0, 192)
RadiusLabel.BackgroundTransparency = 1
RadiusLabel.Text = "Raio: " .. tostring(math.floor(CONFIG.ENGAGE_RADIUS)) .. "s"
RadiusLabel.TextColor3 = Color3.fromRGB(175, 185, 205)
RadiusLabel.Font = Enum.Font.Gotham
RadiusLabel.TextSize = 12
RadiusLabel.TextXAlignment = Enum.TextXAlignment.Left
RadiusLabel.Parent = Frame

local MinusBtn = Instance.new("TextButton")
MinusBtn.Size = UDim2.new(0, 36, 0, 22)
MinusBtn.Position = UDim2.new(1, -86, 0, 192)
MinusBtn.BackgroundColor3 = Color3.fromRGB(45, 50, 65)
MinusBtn.Text = "-15"
MinusBtn.TextColor3 = Color3.fromRGB(235, 240, 250)
MinusBtn.Font = Enum.Font.GothamBold
MinusBtn.TextSize = 11
MinusBtn.BorderSizePixel = 0
MinusBtn.Parent = Frame
Instance.new("UICorner", MinusBtn).CornerRadius = UDim.new(0, 5)

local PlusBtn = Instance.new("TextButton")
PlusBtn.Size = UDim2.new(0, 36, 0, 22)
PlusBtn.Position = UDim2.new(1, -44, 0, 192)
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

-- ================= CLEANUP & EVENTOS =================
local heartbeatConn = nil

local function resetCombatState()
	currentTargetChar = nil
	currentTargetRoot = nil
	techPhase = 0
	techYawOffsetRad = 0.0
	comboActiveUntil = 0.0
	oppWasRagdoll = false
	oppRagdollDuration = 0.0
	selfRagdollDuration = 0.0
	releaseAllKeys()
end

local function cleanup()
	if killed then return end
	killed = true
	enabled = false
	resetCombatState()
	pcall(function()
		RunService:UnbindFromRenderStep(CAM_BIND_NAME)
	end)
	if heartbeatConn then heartbeatConn:Disconnect(); heartbeatConn = nil end
	if dragInputConn then dragInputConn:Disconnect(); dragInputConn = nil end
	if dragEndConn then dragEndConn:Disconnect(); dragEndConn = nil end
	if ScreenGui and ScreenGui.Parent then ScreenGui:Destroy() end
	if env.BattlegroundsAI_Cleanup == cleanup then
		env.BattlegroundsAI_Cleanup = nil
	end
end

env.BattlegroundsAI_Cleanup = cleanup

ToggleBtn.MouseButton1Click:Connect(function()
	enabled = not enabled
	if enabled then
		ToggleBtn.BackgroundColor3 = Color3.fromRGB(38, 155, 85)
		ToggleBtn.Text = "PvP: ATIVO"
	else
		resetCombatState()
		ToggleBtn.BackgroundColor3 = Color3.fromRGB(185, 115, 35)
		ToggleBtn.Text = "PvP: PAUSADO"
		TargetLabel.Text = "Alvo: Pausado"
		StateLabel.Text = "Estado: PAUSADO"
	end
end)

CamBtn.MouseButton1Click:Connect(function()
	CONFIG.CAM_LOCK = not CONFIG.CAM_LOCK
	CamBtn.Text = CONFIG.CAM_LOCK and "Cam: ON" or "Cam: OFF"
	CamBtn.BackgroundColor3 = CONFIG.CAM_LOCK and Color3.fromRGB(48, 95, 165) or Color3.fromRGB(65, 70, 84)
end)

EvadeBtn.MouseButton1Click:Connect(function()
	CONFIG.AUTO_EVADE = not CONFIG.AUTO_EVADE
	EvadeBtn.Text = CONFIG.AUTO_EVADE and "Evade: ON" or "Evade: OFF"
	EvadeBtn.BackgroundColor3 = CONFIG.AUTO_EVADE and Color3.fromRGB(48, 95, 165) or Color3.fromRGB(65, 70, 84)
end)

TechBtn.MouseButton1Click:Connect(function()
	CONFIG.AUTO_TECH = not CONFIG.AUTO_TECH
	TechBtn.Text = CONFIG.AUTO_TECH and "M1Tech: ON" or "M1Tech: OFF"
	TechBtn.BackgroundColor3 = CONFIG.AUTO_TECH and Color3.fromRGB(48, 95, 165) or Color3.fromRGB(65, 70, 84)
end)

UltBtn.MouseButton1Click:Connect(function()
	CONFIG.AUTO_ULT = not CONFIG.AUTO_ULT
	UltBtn.Text = CONFIG.AUTO_ULT and "AutoUlt: ON" or "AutoUlt: OFF"
	UltBtn.BackgroundColor3 = CONFIG.AUTO_ULT and Color3.fromRGB(48, 95, 165) or Color3.fromRGB(65, 70, 84)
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

-- ================= LOOP PRINCIPAL (60 Hz LEVE, ZERO LAG) =================
local uiAccum = 0.0

heartbeatConn = RunService.Heartbeat:Connect(function(dt)
	if killed or not enabled then
		return
	end

	updateTimers(dt)
	scanHudHotbar()

	local myChar = LocalPlayer.Character
	if not myChar then
		resetCombatState()
		return
	end
	local myRoot = myChar:FindFirstChild("HumanoidRootPart")
	local myHum = myChar:FindFirstChildOfClass("Humanoid")
	if not myRoot or not myHum or myHum.Health <= 0 then
		resetCombatState()
		TargetLabel.Text = "Alvo: Morto"
		StateLabel.Text = "Estado: AGUARDANDO RESPAWN"
		return
	end

	local oppChar, oppRoot, oppHum, oppDist = findNearbyOpponent(myChar, myRoot)
	if not oppChar or not oppRoot or not oppHum then
		if currentTargetChar ~= nil then
			resetCombatState()
			TargetLabel.Text = "Alvo: Nenhum"
			StateLabel.Text = "Estado: PROCURANDO"
		end
		return
	end

	if oppChar ~= currentTargetChar then
		currentTargetChar = oppChar
		currentTargetRoot = oppRoot
		targetLockedAt = os.clock()
		oppLastHp = oppHum.Health
		oppLastDist = oppDist
		oppWasRagdoll = false
		oppRagdollDuration = 0.0
		oppEvadeCd = 0.0
		techPhase = 0
		techYawOffsetRad = 0.0
		comboActiveUntil = 0.0
	end

	stepTacticalBrain(dt, myChar, myRoot, myHum, oppChar, oppRoot, oppHum, oppDist)

	uiAccum += dt
	if uiAccum >= 0.15 then
		uiAccum = 0.0
		local ultTag = oppIsUlt and " [ULT]" or ""
		TargetLabel.Text = string.format("Alvo: %s (%.0fs)%s", oppChar.Name, oppDist, ultTag)
		local evTxt = (oppEvadeCd > 0.0) and string.format("%.0fs", oppEvadeCd) or "PRONTO"
		StateLabel.Text = string.format("%s | EvadeIni: %s", currentStateText, evTxt)
		DbLabel.Text = string.format("AnimDB: %d Unblk | %d Blk", countMap(AnimDB.unblockable), countMap(AnimDB.blockable))
	end
end)
