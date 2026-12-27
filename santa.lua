local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local VirtualInputManager = game:GetService("VirtualInputManager")

local player = Players.LocalPlayer

-- ▼ 武器・難易度設定
local TARGET_WEAPON_NAME = "Katana"
local BOSS_DIFFICULTY = "Xmas:Easy"

-- ▼ 試合開始（Xmas確認後）の待機設定
local XMAS_START_DELAY = 22.0 -- Xmas 確認から接近・攻撃開始までの待機（秒）

-- ▼ 接近・浮遊設定（Xmas にかなり近づく）
local MOVE_SPEED = 45        -- Xmas へ接近する速度（スタッド/秒）
local FLOAT_HEIGHT = 4.0     -- 接近中に地面から浮く高さ（スタッド）
local STOP_DISTANCE = 6.0    -- Xmas の何スタッド手前まで寄るか
local APPROACH_OFFSET = 3.5  -- 目標位置の手前オフセット
local ATTACK_RANGE = 16.0    -- MeleeSwing を許可する最大距離

-- ▼ 狙い・攻撃・クールタイム設定
local AIM_Y_OFFSET = 0.0         -- 狙う高さ補正（0で中心、マイナスで足元）
local KATANA_COOLDOWN = 0.35     -- Katana 攻撃間隔（秒）
local ATTACK_SETTLE_WAIT = 0.04  -- 着地・壁貫通解除してから斬るまでの短い待ち（秒）

-- ▼ 武器装備・必殺設定
local EQUIP_RETRY_INTERVAL = 1.2
local TAG_SKILL_COOLDOWN = 27.0

-- ▼ 他人死亡の誤爆防止設定
local DROP_IGNORE_AFTER_XMAS = 40.0    -- Xmas 出現からこの秒数未満の drop は無視
local MIN_MATCH_DURATION = 15.0        -- 試合開始からこの秒数未満の終了イベントは無視
local END_CONFIRM_DELAY = 2.5          -- 終了検知後、本当に終了したか確認する待ち時間
local REQUIRE_XMAS_GONE_ON_DROP = true -- drop 時に Xmas が残っていたら他人扱いして弾くか

-- ▼ 試合終了後のキュータイミング設定（秒）
local BOSS_SELECT_DELAY = 3.0    -- 試合終了確定から交互送信開始まで（3秒）
local ALTERNATE_INTERVAL = 0.7   -- boss と rematch を交互に送る間隔（0.7秒）
local ALTERNATE_MAX_TRIES = 20   -- 交互送信の最大回数（暴走防止）
local READY_AFTER_SUCCESS = 1.0  -- どちらか成功してから ready まで（1秒）
local GO_AFTER_READY = 14.0      -- ready から go まで（14秒）
local RESUME_AFTER_GO = 5.0      -- go からファーム再開まで（5秒）
local QUEUE_TRIGGER_DEBOUNCE = 3.0

-- ▼ ready / go 失敗時の再送設定
local QUEUE_RETRY_INTERVAL = 1.0
local MAX_QUEUE_RETRIES = 5

-- ▼ 状態管理
local isAutoFarming = true
local pausedForQueue = false
local isQueueSequenceRunning = false
local isConfirmingEnd = false
local lastQueueTriggerTime = 0
local matchStartTime = os.clock()
local currentTarget = nil
local trackedXmasRef = nil
local xmasDetectedAt = nil
local isPhaseMoving = false
local savedCanCollide = {}

local fixedGroundY = nil
local lastAttackTime = -KATANA_COOLDOWN
local isPreparingAttack = false
local attackPrepStartTime = 0
local swingToggle = false

local lastEquipTime = 0
local matchStartEquipDone = false
local lastArenaRef = nil

local lastTagSkillTime = -TAG_SKILL_COOLDOWN
local isCastingTagSkill = false

local function getRemotesFolder()
	return ReplicatedStorage:FindFirstChild("Remotes")
end

local function pressKeyOne()
	pcall(function()
		VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.One, false, game)
		task.delay(0.05, function()
			pcall(function()
				VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.One, false, game)
			end)
		end)
	end)
end

local function findTargetWeaponTool(container)
	if not container then
		return nil
	end
	local lowerTarget = string.lower(TARGET_WEAPON_NAME)
	for _, item in ipairs(container:GetChildren()) do
		if item:IsA("Tool") then
			local lowerName = string.lower(item.Name)
			if lowerName == lowerTarget or string.find(lowerName, lowerTarget, 1, true) then
				return item
			end
		end
	end
	return nil
end

local function isTargetWeaponEquipped(char)
	if not char then
		return false
	end
	return findTargetWeaponTool(char) ~= nil
end

local function equipTargetWeapon(char, hum)
	if not char then
		return
	end
	local backpack = player:FindFirstChildOfClass("Backpack")
	local weapon = findTargetWeaponTool(backpack) or findTargetWeaponTool(char)
	if weapon and hum then
		local ok = pcall(function()
			hum:EquipTool(weapon)
		end)
		if ok and isTargetWeaponEquipped(char) then
			return
		end
	end
	pressKeyOne()
end

local function ensureWeaponEquipped(char, hum, now, forceMatchStart)
	if not char then
		return
	end
	if forceMatchStart and not matchStartEquipDone then
		matchStartEquipDone = true
		lastEquipTime = now
		equipTargetWeapon(char, hum)
		return
	end
	if not isTargetWeaponEquipped(char) and (now - lastEquipTime >= EQUIP_RETRY_INTERVAL) then
		lastEquipTime = now
		equipTargetWeapon(char, hum)
	end
end

local function getEnemyPos(enemy)
	if not enemy or not enemy.Parent then
		return nil
	end
	if enemy:IsA("Model") then
		local torso = enemy:FindFirstChild("Torso") or enemy:FindFirstChild("HumanoidRootPart")
		if torso and torso:IsA("BasePart") then
			return torso.Position
		end
		local ok, pivot = pcall(function() return enemy:GetPivot() end)
		if ok and pivot then
			return pivot.Position
		end
		local part = enemy:FindFirstChildWhichIsA("BasePart", true)
		return part and part.Position or nil
	elseif enemy:IsA("BasePart") then
		return enemy.Position
	end
	return nil
end

local function isEnemyAlive(enemy)
	if not enemy or not enemy.Parent then
		return false
	end

	local hum = enemy:FindFirstChildOfClass("Humanoid")
	if hum and hum.Health <= 0 then
		return false
	end

	local hpAttr = enemy:GetAttribute("Health") or enemy:GetAttribute("HP") or enemy:GetAttribute("CurrentHP")
	if typeof(hpAttr) == "number" and hpAttr <= 0 then
		return false
	end
	if enemy:GetAttribute("Dead") == true or enemy:GetAttribute("IsDead") == true then
		return false
	end

	return getEnemyPos(enemy) ~= nil
end

local function hasAnyXmasAlive()
	local arenas = workspace:FindFirstChild("Arenas")
	if not arenas then
		return false
	end
	for _, arena in ipairs(arenas:GetChildren()) do
		local xmas = arena:FindFirstChild("Xmas")
		if xmas and isEnemyAlive(xmas) then
			return true
		end
	end
	return false
end

local function findNearestXmas(myPos)
	local arenas = workspace:FindFirstChild("Arenas")
	if not arenas then
		return nil, nil
	end

	local nearest = nil
	local nearestArena = nil
	local bestDist = math.huge

	for _, arena in ipairs(arenas:GetChildren()) do
		local xmas = arena:FindFirstChild("Xmas")
		if xmas and isEnemyAlive(xmas) then
			local pos = getEnemyPos(xmas)
			if pos then
				local d = (myPos - pos).Magnitude
				if d < bestDist then
					bestDist = d
					nearest = xmas
					nearestArena = arena
				end
			end
		end
	end

	return nearest, nearestArena
end

-- 純粋な地面のY座標（+3.0なし）を返す
local function getRawGroundYBelow(pos, character, fallbackY)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local ignoreList = {}
	if character then
		table.insert(ignoreList, character)
	end
	local arenas = workspace:FindFirstChild("Arenas")
	if arenas then
		table.insert(ignoreList, arenas)
	end
	params.FilterDescendantsInstances = ignoreList

	local result = workspace:Raycast(Vector3.new(pos.X, pos.Y + 25, pos.Z), Vector3.new(0, -250, 0), params)
	if result and result.Position then
		return result.Position.Y
	end
	return fallbackY or pos.Y
end

local function setNoclip(char, enabled)
	if not char then
		return
	end
	if enabled then
		savedCanCollide = {}
		for _, part in ipairs(char:GetDescendants()) do
			if part:IsA("BasePart") then
				savedCanCollide[part] = part.CanCollide
				part.CanCollide = false
			end
		end
	else
		for part, origCollide in pairs(savedCanCollide) do
			if part and part.Parent then
				part.CanCollide = origCollide
			end
		end
		savedCanCollide = {}
	end
end

local function beginPhaseMove(char, hum, root)
	if not root or isPhaseMoving then
		return
	end
	isPhaseMoving = true
	setNoclip(char, true)
	root.AssemblyLinearVelocity = Vector3.zero
	root.AssemblyAngularVelocity = Vector3.zero
	if hum then
		hum.PlatformStand = true
	end
	root.Anchored = true
end

local function endPhaseMoveAndLand(char, hum, root, standY)
	if not root then
		return
	end

	if isPhaseMoving then
		isPhaseMoving = false
		if standY then
			local lookCFrame = root.CFrame.Rotation
			root.CFrame = CFrame.new(root.Position.X, standY, root.Position.Z) * lookCFrame
		end
		root.AssemblyLinearVelocity = Vector3.zero
		root.AssemblyAngularVelocity = Vector3.zero
		root.Anchored = false
		if hum then
			hum.PlatformStand = false
		end
		setNoclip(char, false)
	else
		if root.Anchored then
			root.Anchored = false
		end
		if hum and hum.PlatformStand then
			hum.PlatformStand = false
		end
		if next(savedCanCollide) ~= nil then
			setNoclip(char, false)
		end
	end
end

local function fireKatanaSwing(root, targetPos)
	local remotes = getRemotesFolder()
	local meleeSwing = remotes and remotes:FindFirstChild("MeleeSwing")
	if not meleeSwing or not meleeSwing:IsA("RemoteEvent") then
		return false
	end

	local aimPos = targetPos + Vector3.new(0, AIM_Y_OFFSET, 0)
	local swingCFrame = CFrame.lookAt(root.Position, aimPos)
	swingToggle = not swingToggle
	local swingKey = swingToggle and "A" or "B"
	local charge = 0.14059318886651606

	local ok = pcall(function()
		meleeSwing:FireServer(swingKey, charge, swingCFrame)
	end)
	return ok
end

local function tryCastTagSkill()
	if isCastingTagSkill then
		return
	end
	local remotes = getRemotesFolder()
	local tagAction = remotes and remotes:FindFirstChild("TagAction")
	if not tagAction or not tagAction:IsA("RemoteEvent") then
		return
	end

	isCastingTagSkill = true
	lastTagSkillTime = os.clock()

	task.spawn(function()
		pcall(function()
			tagAction:FireServer("switch")
		end)
		task.wait(0.12)
		for _ = 1, 3 do
			if pausedForQueue then
				break
			end
			pcall(function()
				tagAction:FireServer("skill")
			end)
			task.wait(0.12)
		end
		isCastingTagSkill = false
	end)
end

local function isSuccessResponse(ok, res)
	if not ok then
		return false
	end
	if res == false or res == nil then
		return false
	end
	return true
end

local function invokeQueueOnce(argsList)
	local remotes = getRemotesFolder()
	local queueRequest = remotes and remotes:FindFirstChild("QueueRequest")
	if not queueRequest then
		warn("[Queue] QueueRequest が見つからないよ")
		return false, "missing_remote"
	end
	if queueRequest:IsA("RemoteFunction") then
		return pcall(function()
			return queueRequest:InvokeServer(table.unpack(argsList))
		end)
	elseif queueRequest:IsA("RemoteEvent") then
		local ok, err = pcall(function()
			queueRequest:FireServer(table.unpack(argsList))
		end)
		return ok, err
	end
	return false, "invalid_class"
end

-- boss("Xmas:Easy") と rematch を 0.7秒ごとに交互に送り、どちらか成功したら次へ
local function invokeBossOrRematchAlternating()
	for i = 1, ALTERNATE_MAX_TRIES do
		local isBossTurn = (i % 2 == 1)
		local label = isBossTurn and ("boss, " .. BOSS_DIFFICULTY) or "rematch"
		local args = isBossTurn and { "boss", BOSS_DIFFICULTY } or { "rematch" }

		local ok, res = invokeQueueOnce(args)
		print(string.format("[Queue] 交互送信 %s (試行 %d/%d) -> ok=%s, res=%s", label, i, ALTERNATE_MAX_TRIES, tostring(ok), tostring(res)))

		if isSuccessResponse(ok, res) then
			print(string.format("[Queue] %s が成功！準備フェーズへ進みます", label))
			return true
		end

		if i < ALTERNATE_MAX_TRIES then
			task.wait(ALTERNATE_INTERVAL)
		end
	end

	warn("[Queue] 交互送信が上限まで成功しなかったよ")
	return false
end

local function invokeQueueUntilSuccess(label, argsList)
	for attempt = 1, MAX_QUEUE_RETRIES do
		local ok, res = invokeQueueOnce(argsList)
		print(string.format("[Queue] %s (試行 %d/%d) -> ok=%s, res=%s", label, attempt, MAX_QUEUE_RETRIES, tostring(ok), tostring(res)))

		if isSuccessResponse(ok, res) then
			return true
		end

		if attempt < MAX_QUEUE_RETRIES then
			task.wait(QUEUE_RETRY_INTERVAL)
		end
	end

	warn(string.format("[Queue] %s が上限（%d回）まで成功しなかったよ", label, MAX_QUEUE_RETRIES))
	return false
end

local function isSelfDeadOrLowHp()
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	return (not hum) or (hum.Health <= 0)
end

local function startPostMatchQueueSequence(sourceName, reasonData)
	local now = os.clock()
	if isQueueSequenceRunning or isConfirmingEnd or (now - lastQueueTriggerTime < QUEUE_TRIGGER_DEBOUNCE) then
		return
	end
	if now - matchStartTime < MIN_MATCH_DURATION then
		print(string.format("[AutoFarm] %s を無視（試合開始 %.1f秒経過未満）", sourceName, now - matchStartTime))
		return
	end

	isConfirmingEnd = true
	local reasonText = ""
	if typeof(reasonData) == "table" and reasonData.Reason then
		reasonText = tostring(reasonData.Reason)
	elseif typeof(reasonData) == "string" then
		reasonText = reasonData
	end

	print(string.format("[AutoFarm] %s 受信 (%s)：%.1f秒後に終了確認", sourceName, reasonText, END_CONFIRM_DELAY))

	task.spawn(function()
		task.wait(END_CONFIRM_DELAY)

		local xmasAlive = hasAnyXmasAlive()
		local selfDead = isSelfDeadOrLowHp()
		if sourceName == "WeaponDropFx" and REQUIRE_XMAS_GONE_ON_DROP and xmasAlive and not selfDead then
			print("[AutoFarm] 他人のドロップと判定してキャンセル（Xmas生存中・自機生存）")
			isConfirmingEnd = false
			return
		end

		lastQueueTriggerTime = os.clock()
		isQueueSequenceRunning = true
		isConfirmingEnd = false
		pausedForQueue = true
		currentTarget = nil
		trackedXmasRef = nil
		xmasDetectedAt = nil
		fixedGroundY = nil
		isPreparingAttack = false
		matchStartEquipDone = false

		local char = player.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		local root = char and char:FindFirstChild("HumanoidRootPart")
		if root then
			local groundY = getRawGroundYBelow(root.Position, char, root.Position.Y - 3.0)
			endPhaseMoveAndLand(char, hum, root, groundY + 3.0)
		end

		print(string.format("[AutoFarm] 試合終了確定 → %.0f秒後に %s / rematch 交互送信開始", BOSS_SELECT_DELAY, BOSS_DIFFICULTY))
		task.wait(BOSS_SELECT_DELAY)

		-- 1. boss("Xmas:Easy") と rematch を 0.7秒ごとに交互に送信
		invokeBossOrRematchAlternating()

		-- 2. どちらかが成功したら ready
		task.wait(READY_AFTER_SUCCESS)
		invokeQueueUntilSuccess("ready", { "ready", true })

		-- 3. 14秒後に go
		task.wait(GO_AFTER_READY)
		invokeQueueUntilSuccess("go", { "go", true })
		print(string.format("[AutoFarm] go 送信完了 → %.0f秒後に Xmas ファーム再開", RESUME_AFTER_GO))

		-- 4. 5秒後にファーム再開
		task.wait(RESUME_AFTER_GO)
		currentTarget = nil
		trackedXmasRef = nil
		xmasDetectedAt = nil
		fixedGroundY = nil
		isPreparingAttack = false
		matchStartEquipDone = false
		lastArenaRef = nil
		matchStartTime = os.clock()
		pausedForQueue = false
		isQueueSequenceRunning = false
		print("[AutoFarm] Xmas ファーム再開！")
	end)
end

-- LevelEvent / WeaponDropFx 監視セットアップ
task.spawn(function()
	local remotes = ReplicatedStorage:WaitForChild("Remotes", 15)
	if not remotes then
		warn("[AutoFarm] Remotes が見つからなかったよ")
		return
	end

	local levelEvent = remotes:WaitForChild("LevelEvent", 15)
	if levelEvent and levelEvent:IsA("RemoteEvent") then
		levelEvent.OnClientEvent:Connect(function(data)
			startPostMatchQueueSequence("LevelEvent", data)
		end)
		print("[AutoFarm] LevelEvent 監視開始")
	end

	local weaponDropFx = remotes:WaitForChild("WeaponDropFx", 15)
	if weaponDropFx and weaponDropFx:IsA("RemoteEvent") then
		weaponDropFx.OnClientEvent:Connect(function(action)
			if action == "drop" then
				local now = os.clock()
				if not xmasDetectedAt then
					print("[AutoFarm] Xmas 未確認のため drop を無視")
					return
				end
				local elapsed = now - xmasDetectedAt
				if elapsed < DROP_IGNORE_AFTER_XMAS then
					print(string.format("[AutoFarm] Xmas 出現後 %.1f秒のため drop を無視（%.0f秒未満）", elapsed, DROP_IGNORE_AFTER_XMAS))
					return
				end
				startPostMatchQueueSequence("WeaponDropFx", "defeat_drop")
			end
		end)
		print("[AutoFarm] WeaponDropFx 監視開始")
	end
end)

print(string.format("[AutoFarm] 読み込み完了（%s / %s MeleeSwing %.2fs / Xmas出現後%.0f秒までdrop無視）", BOSS_DIFFICULTY, TARGET_WEAPON_NAME, KATANA_COOLDOWN, DROP_IGNORE_AFTER_XMAS))

RunService.Heartbeat:Connect(function(dt)
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local root = char and char:FindFirstChild("HumanoidRootPart")

	if not isAutoFarming or pausedForQueue or not char or not hum or not root or hum.Health <= 0 then
		if root then
			local groundY = fixedGroundY or getRawGroundYBelow(root.Position, char, root.Position.Y - 3.0)
			endPhaseMoveAndLand(char, hum, root, groundY + 3.0)
		end
		isPreparingAttack = false
		return
	end

	local now = os.clock()

	if not isEnemyAlive(currentTarget) then
		currentTarget = nil
		trackedXmasRef = nil
		xmasDetectedAt = nil
		fixedGroundY = nil
		isPreparingAttack = false
	end

	if not currentTarget then
		local nextUnit, nextArena = findNearestXmas(root.Position)
		currentTarget = nextUnit
		if currentTarget then
			if currentTarget ~= trackedXmasRef then
				trackedXmasRef = currentTarget
				xmasDetectedAt = now
				fixedGroundY = nil
				print(string.format("[AutoFarm] Xmas 確認 → %.1f秒後に %s 接近開始", XMAS_START_DELAY, TARGET_WEAPON_NAME))
			end
		end
		if nextArena and nextArena ~= lastArenaRef then
			lastArenaRef = nextArena
			matchStartEquipDone = false
			matchStartTime = now
		end
	end

	if not currentTarget then
		local groundY = getRawGroundYBelow(root.Position, char, root.Position.Y - 3.0)
		endPhaseMoveAndLand(char, hum, root, groundY + 3.0)
		return
	end

	-- Xmas 確認から 22秒間は移動・浮遊・壁貫通・攻撃を停止して待機（転送中バグ防止）
	if not xmasDetectedAt or (now - xmasDetectedAt < XMAS_START_DELAY) then
		local groundY = getRawGroundYBelow(root.Position, char, root.Position.Y - 3.0)
		endPhaseMoveAndLand(char, hum, root, groundY + 3.0)
		return
	end

	local targetPos = getEnemyPos(currentTarget)
	if not targetPos then
		currentTarget = nil
		isPreparingAttack = false
		return
	end

	local groundY = getRawGroundYBelow(targetPos, char, targetPos.Y - 3.0)
	fixedGroundY = groundY
	local standY = groundY + 3.0

	ensureWeaponEquipped(char, hum, now, true)

	local flatDelta = Vector3.new(targetPos.X - root.Position.X, 0, targetPos.Z - root.Position.Z)
	local flatDist = flatDelta.Magnitude

	-- 攻撃準備中：着地・壁貫通解除して MeleeSwing
	if isPreparingAttack then
		endPhaseMoveAndLand(char, hum, root, standY)
		root.CFrame = CFrame.lookAt(root.Position, Vector3.new(targetPos.X, root.Position.Y, targetPos.Z))

		if now - attackPrepStartTime >= ATTACK_SETTLE_WAIT then
			ensureWeaponEquipped(char, hum, now, false)
			local latestPos = getEnemyPos(currentTarget)
			if latestPos and (latestPos - root.Position).Magnitude <= ATTACK_RANGE then
				if fireKatanaSwing(root, latestPos) then
					lastAttackTime = now
					if now - lastTagSkillTime >= TAG_SKILL_COOLDOWN then
						tryCastTagSkill()
					end
				end
			end
			isPreparingAttack = false
		end
		return
	end

	-- Xmas に十分近づいて CT が明けていたら攻撃フェーズへ
	if flatDist <= STOP_DISTANCE and (now - lastAttackTime >= KATANA_COOLDOWN) then
		isPreparingAttack = true
		attackPrepStartTime = now
		endPhaseMoveAndLand(char, hum, root, standY)
		root.CFrame = CFrame.lookAt(root.Position, Vector3.new(targetPos.X, root.Position.Y, targetPos.Z))
		return
	end

	-- それ以外は Xmas にかなり近づく（浮遊・壁貫通ON）
	beginPhaseMove(char, hum, root)
	local dirXZ = flatDist > 0.01 and flatDelta.Unit or Vector3.zero
	local approachGoal = Vector3.new(
		targetPos.X - dirXZ.X * APPROACH_OFFSET,
		groundY + FLOAT_HEIGHT,
		targetPos.Z - dirXZ.Z * APPROACH_OFFSET
	)

	local moveDelta = approachGoal - root.Position
	local moveDist = moveDelta.Magnitude
	if moveDist > 0.01 then
		local step = math.min(moveDist, MOVE_SPEED * dt)
		local nextPos = root.Position + moveDelta.Unit * step
		local lookAtPos = Vector3.new(targetPos.X, nextPos.Y, targetPos.Z)
		root.CFrame = CFrame.lookAt(nextPos, lookAtPos)
	end
end)
