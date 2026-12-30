local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local Workspace = game:GetService("Workspace")

local player = Players.LocalPlayer

-- ▼ 武器・難易度設定
local TARGET_WEAPON_NAME = "Katana"
local BOSS_DIFFICULTY = "Xmas:Easy"

-- ▼ 試合開始（Xmas確認後）の待機設定
local XMAS_START_DELAY = 22.0 -- Xmas 確認から接近・攻撃開始までの待機（秒）

-- ▼ 移動・浮遊・一定距離キープ設定（Anchorなし・壁抜け・Yubiwa方式）
local MOVE_ENABLED_DEFAULT = true
local MOVE_SPEED = 17.0
local FLOAT_HEIGHT = 4.0
local MIN_FLOAT_HEIGHT = 0.0
local MAX_FLOAT_HEIGHT = 40.0
local FLOAT_HEIGHT_STEP = 1.0

local KEEP_DISTANCE = 4.5           -- Xmas と保つ目標水平距離
local MIN_KEEP_DISTANCE = 0.0
local MAX_KEEP_DISTANCE = 60.0
local KEEP_DISTANCE_STEP = 1.0
local KEEP_DISTANCE_TOLERANCE = 1.5 -- この誤差範囲内なら停止してホバー維持
local USE_VELOCITY_PUSH = true

-- ▼ 狙い・攻撃・クールタイム設定
local ATTACK_RANGE = 16.0    -- MeleeSwing を許可する最大距離
local AIM_Y_OFFSET = 0.0     -- 狙う高さ補正（0で中心、マイナスで足元）
local KATANA_COOLDOWN = 0.35 -- Katana 攻撃間隔（秒）

-- ▼ 武器装備・必殺（合わせ技）設定
local EQUIP_RETRY_INTERVAL = 1.2
local TAG_SKILL_FIRST_DELAY = 13.0 -- 最初の1回目だけ待つ秒数
local TAG_SKILL_COOLDOWN = 27.0    -- 2回目以降のクールタイム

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
local attackEnabled = true
local moveEnabled = MOVE_ENABLED_DEFAULT
local isGlobalPaused = false
local destroyed = false

local pausedForQueue = false
local isQueueSequenceRunning = false
local isConfirmingEnd = false
local lastQueueTriggerTime = 0
local matchStartTime = os.clock()
local currentTarget = nil
local trackedXmasRef = nil
local xmasDetectedAt = nil

local isNoclipActive = false
local savedCanCollide = {}
local hoverForce = nil
local hoverAttachment = nil
local moveLinearVelocity = nil

local lastAttackTime = -KATANA_COOLDOWN
local swingToggle = false

local lastEquipTime = 0
local matchStartEquipDone = false
local lastArenaRef = nil

local lastTagSkillTime = -TAG_SKILL_COOLDOWN
local hasUsedFirstTagSkill = false
local attackPhaseStartTime = nil
local isCastingTagSkill = false

local function getRemotesFolder()
	return ReplicatedStorage:FindFirstChild("Remotes")
end

local function waitIfActive(seconds)
	local elapsed = 0
	while elapsed < seconds do
		if destroyed or isGlobalPaused then
			return false
		end
		elapsed += task.wait(0.05)
	end
	return not (destroyed or isGlobalPaused)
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
	if not char or isGlobalPaused then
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
	local arenas = Workspace:FindFirstChild("Arenas")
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

local function flatDistXZ(a, b)
	return Vector3.new(a.X - b.X, 0, a.Z - b.Z).Magnitude
end

local function findNearestXmas(myPos)
	local arenas = Workspace:FindFirstChild("Arenas")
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
				local d = flatDistXZ(myPos, pos)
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

-- ▼ Anchorなし浮遊・壁抜け（Yubiwaファームと同じ方式）
local function clearHoverConstraints()
	if moveLinearVelocity then
		moveLinearVelocity:Destroy()
		moveLinearVelocity = nil
	end
	if hoverForce then
		hoverForce:Destroy()
		hoverForce = nil
	end
	if hoverAttachment then
		hoverAttachment:Destroy()
		hoverAttachment = nil
	end
end

local function ensureHoverConstraints(char, root)
	if not char or not root then
		return
	end
	if hoverForce and hoverForce.Parent == root and hoverAttachment and hoverAttachment.Parent == root then
		return
	end
	clearHoverConstraints()

	local att = Instance.new("Attachment")
	att.Name = "AutoHoverAttachment"
	att.Parent = root

	local vf = Instance.new("VectorForce")
	vf.Name = "AutoHoverForce"
	vf.Attachment0 = att
	vf.ApplyAtCenterOfMass = true
	vf.RelativeTo = Enum.ActuatorRelativeTo.World
	vf.Parent = root

	local lv = Instance.new("LinearVelocity")
	lv.Name = "AutoHoverVelocity"
	lv.Attachment0 = att
	lv.RelativeTo = Enum.ActuatorRelativeTo.World
	lv.VelocityConstraintMode = Enum.VelocityConstraintMode.Vector
	lv.MaxForce = 1e5
	lv.VectorVelocity = Vector3.zero
	lv.Enabled = USE_VELOCITY_PUSH
	lv.Parent = root

	hoverAttachment = att
	hoverForce = vf
	moveLinearVelocity = lv

	local totalMass = 0
	for _, desc in ipairs(char:GetDescendants()) do
		if desc:IsA("BasePart") and not desc.Massless then
			totalMass += desc:GetMass()
		end
	end
	vf.Force = Vector3.new(0, totalMass * Workspace.Gravity, 0)
end

local function applyNoclip(char, active)
	if not char then
		return
	end
	if active then
		for _, desc in ipairs(char:GetDescendants()) do
			if desc:IsA("BasePart") then
				if savedCanCollide[desc] == nil then
					savedCanCollide[desc] = desc.CanCollide
				end
				if desc.CanCollide then
					desc.CanCollide = false
				end
			end
		end
	else
		for part, orig in pairs(savedCanCollide) do
			if part and part.Parent and part:IsA("BasePart") then
				part.CanCollide = orig
			end
		end
		table.clear(savedCanCollide)
	end
end

local function setMoveState(char, hum, root, active)
	if active then
		isNoclipActive = true
		if root then
			root.Anchored = false
			ensureHoverConstraints(char, root)
		end
		if hum then
			hum.PlatformStand = true
		end
		applyNoclip(char, true)
	else
		isNoclipActive = false
		clearHoverConstraints()
		if root then
			root.Anchored = false
			root.AssemblyAngularVelocity = Vector3.zero
		end
		if hum and hum.PlatformStand then
			hum.PlatformStand = false
		end
		if next(savedCanCollide) ~= nil then
			applyNoclip(char, false)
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

	return pcall(function()
		meleeSwing:FireServer(swingKey, charge, swingCFrame)
	end)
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
	hasUsedFirstTagSkill = true
	lastTagSkillTime = os.clock()

	task.spawn(function()
		pcall(function()
			tagAction:FireServer("switch")
		end)
		task.wait(0.12)
		for _ = 1, 3 do
			if destroyed or isGlobalPaused or pausedForQueue then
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
	if destroyed or isGlobalPaused then
		return false, "paused"
	end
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

local function invokeBossOrRematchAlternating()
	for i = 1, ALTERNATE_MAX_TRIES do
		if destroyed or isGlobalPaused then
			return false
		end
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
			if not waitIfActive(ALTERNATE_INTERVAL) then
				return false
			end
		end
	end

	warn("[Queue] 交互送信が上限まで成功しなかったよ")
	return false
end

local function invokeQueueUntilSuccess(label, argsList)
	for attempt = 1, MAX_QUEUE_RETRIES do
		if destroyed or isGlobalPaused then
			return false
		end
		local ok, res = invokeQueueOnce(argsList)
		print(string.format("[Queue] %s (試行 %d/%d) -> ok=%s, res=%s", label, attempt, MAX_QUEUE_RETRIES, tostring(ok), tostring(res)))

		if isSuccessResponse(ok, res) then
			return true
		end

		if attempt < MAX_QUEUE_RETRIES then
			if not waitIfActive(QUEUE_RETRY_INTERVAL) then
				return false
			end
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
	if destroyed or isGlobalPaused then
		return
	end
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
		if not waitIfActive(END_CONFIRM_DELAY) then
			isConfirmingEnd = false
			return
		end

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
		attackPhaseStartTime = nil
		hasUsedFirstTagSkill = false
		matchStartEquipDone = false

		local char = player.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		local root = char and char:FindFirstChild("HumanoidRootPart")
		setMoveState(char, hum, root, false)

		print(string.format("[AutoFarm] 試合終了確定 → %.0f秒後に %s / rematch 交互送信開始", BOSS_SELECT_DELAY, BOSS_DIFFICULTY))
		local completed = false
		repeat
			if not waitIfActive(BOSS_SELECT_DELAY) then break end
			invokeBossOrRematchAlternating()
			if not waitIfActive(READY_AFTER_SUCCESS) then break end
			invokeQueueUntilSuccess("ready", { "ready", true })
			if not waitIfActive(GO_AFTER_READY) then break end
			invokeQueueUntilSuccess("go", { "go", true })
			print(string.format("[AutoFarm] go 送信完了 → %.0f秒後に Xmas ファーム再開", RESUME_AFTER_GO))
			if not waitIfActive(RESUME_AFTER_GO) then break end
			completed = true
		until true

		currentTarget = nil
		trackedXmasRef = nil
		xmasDetectedAt = nil
		attackPhaseStartTime = nil
		hasUsedFirstTagSkill = false
		matchStartEquipDone = false
		lastArenaRef = nil
		pausedForQueue = false
		isQueueSequenceRunning = false
		if completed then
			matchStartTime = os.clock()
			print("[AutoFarm] Xmas ファーム再開！")
		end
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

-- ▼ UI構築（Yubiwaファームと同じ操作感）
local function buildUI()
	local parentGui = player:FindFirstChildOfClass("PlayerGui")
	if not parentGui then
		return
	end
	local old = parentGui:FindFirstChild("XmasFloatUI")
	if old then
		old:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "XmasFloatUI"
	gui.ResetOnSpawn = false
	gui.Parent = parentGui

	local frame = Instance.new("Frame")
	frame.Size = UDim2.new(0, 260, 0, 164)
	frame.Position = UDim2.new(0, 20, 0.5, -82)
	frame.BackgroundColor3 = Color3.fromRGB(22, 25, 32)
	frame.BorderSizePixel = 0
	frame.Parent = gui
	Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 10)

	local atkBtn = Instance.new("TextButton")
	atkBtn.Size = UDim2.new(0, 103, 0, 34)
	atkBtn.Position = UDim2.new(0, 6, 0, 6)
	atkBtn.BorderSizePixel = 0
	atkBtn.Font = Enum.Font.GothamBold
	atkBtn.TextSize = 11
	atkBtn.Parent = frame
	Instance.new("UICorner", atkBtn).CornerRadius = UDim.new(0, 7)

	local moveBtn = Instance.new("TextButton")
	moveBtn.Size = UDim2.new(0, 109, 0, 34)
	moveBtn.Position = UDim2.new(0, 114, 0, 6)
	moveBtn.BorderSizePixel = 0
	moveBtn.Font = Enum.Font.GothamBold
	moveBtn.TextSize = 11
	moveBtn.Parent = frame
	Instance.new("UICorner", moveBtn).CornerRadius = UDim.new(0, 7)

	local closeBtn = Instance.new("TextButton")
	closeBtn.Size = UDim2.new(0, 26, 0, 34)
	closeBtn.Position = UDim2.new(1, -32, 0, 6)
	closeBtn.BackgroundColor3 = Color3.fromRGB(145, 48, 56)
	closeBtn.Text = "X"
	closeBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	closeBtn.Font = Enum.Font.GothamBold
	closeBtn.TextSize = 13
	closeBtn.Parent = frame
	Instance.new("UICorner", closeBtn).CornerRadius = UDim.new(0, 7)

	local pauseBtn = Instance.new("TextButton")
	pauseBtn.Size = UDim2.new(1, -12, 0, 34)
	pauseBtn.Position = UDim2.new(0, 6, 0, 46)
	pauseBtn.BorderSizePixel = 0
	pauseBtn.Font = Enum.Font.GothamBold
	pauseBtn.TextSize = 12
	pauseBtn.Parent = frame
	Instance.new("UICorner", pauseBtn).CornerRadius = UDim.new(0, 7)

	local downBtn = Instance.new("TextButton")
	downBtn.Size = UDim2.new(0, 44, 0, 32)
	downBtn.Position = UDim2.new(0, 6, 0, 86)
	downBtn.BackgroundColor3 = Color3.fromRGB(58, 64, 78)
	downBtn.BorderSizePixel = 0
	downBtn.Text = "-"
	downBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	downBtn.Font = Enum.Font.GothamBold
	downBtn.TextSize = 16
	downBtn.Parent = frame
	Instance.new("UICorner", downBtn).CornerRadius = UDim.new(0, 7)

	local heightLabel = Instance.new("TextLabel")
	heightLabel.Size = UDim2.new(0, 148, 0, 32)
	heightLabel.Position = UDim2.new(0, 56, 0, 86)
	heightLabel.BackgroundColor3 = Color3.fromRGB(34, 38, 48)
	heightLabel.BorderSizePixel = 0
	heightLabel.TextColor3 = Color3.fromRGB(230, 236, 245)
	heightLabel.Font = Enum.Font.GothamBold
	heightLabel.TextSize = 12
	heightLabel.Parent = frame
	Instance.new("UICorner", heightLabel).CornerRadius = UDim.new(0, 7)

	local upBtn = Instance.new("TextButton")
	upBtn.Size = UDim2.new(0, 44, 0, 32)
	upBtn.Position = UDim2.new(1, -50, 0, 86)
	upBtn.BackgroundColor3 = Color3.fromRGB(58, 64, 78)
	upBtn.BorderSizePixel = 0
	upBtn.Text = "+"
	upBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	upBtn.Font = Enum.Font.GothamBold
	upBtn.TextSize = 16
	upBtn.Parent = frame
	Instance.new("UICorner", upBtn).CornerRadius = UDim.new(0, 7)

	local distDownBtn = Instance.new("TextButton")
	distDownBtn.Size = UDim2.new(0, 44, 0, 32)
	distDownBtn.Position = UDim2.new(0, 6, 0, 124)
	distDownBtn.BackgroundColor3 = Color3.fromRGB(58, 64, 78)
	distDownBtn.BorderSizePixel = 0
	distDownBtn.Text = "-"
	distDownBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	distDownBtn.Font = Enum.Font.GothamBold
	distDownBtn.TextSize = 16
	distDownBtn.Parent = frame
	Instance.new("UICorner", distDownBtn).CornerRadius = UDim.new(0, 7)

	local distLabel = Instance.new("TextLabel")
	distLabel.Size = UDim2.new(0, 148, 0, 32)
	distLabel.Position = UDim2.new(0, 56, 0, 124)
	distLabel.BackgroundColor3 = Color3.fromRGB(34, 38, 48)
	distLabel.BorderSizePixel = 0
	distLabel.TextColor3 = Color3.fromRGB(230, 236, 245)
	distLabel.Font = Enum.Font.GothamBold
	distLabel.TextSize = 12
	distLabel.Parent = frame
	Instance.new("UICorner", distLabel).CornerRadius = UDim.new(0, 7)

	local distUpBtn = Instance.new("TextButton")
	distUpBtn.Size = UDim2.new(0, 44, 0, 32)
	distUpBtn.Position = UDim2.new(1, -50, 0, 124)
	distUpBtn.BackgroundColor3 = Color3.fromRGB(58, 64, 78)
	distUpBtn.BorderSizePixel = 0
	distUpBtn.Text = "+"
	distUpBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	distUpBtn.Font = Enum.Font.GothamBold
	distUpBtn.TextSize = 16
	distUpBtn.Parent = frame
	Instance.new("UICorner", distUpBtn).CornerRadius = UDim.new(0, 7)

	local function refresh()
		atkBtn.Text = attackEnabled and "ATK : ON" or "ATK : OFF"
		atkBtn.BackgroundColor3 = attackEnabled and Color3.fromRGB(36, 118, 84) or Color3.fromRGB(62, 66, 78)
		atkBtn.TextColor3 = attackEnabled and Color3.fromRGB(235, 255, 245) or Color3.fromRGB(190, 195, 205)

		moveBtn.Text = moveEnabled and "FLOAT : ON" or "FLOAT : OFF"
		moveBtn.BackgroundColor3 = moveEnabled and Color3.fromRGB(42, 96, 156) or Color3.fromRGB(62, 66, 78)
		moveBtn.TextColor3 = moveEnabled and Color3.fromRGB(235, 246, 255) or Color3.fromRGB(190, 195, 205)

		pauseBtn.Text = isGlobalPaused and "ALL PAUSE : ON (停止中)" or "ALL PAUSE : OFF (稼働中)"
		pauseBtn.BackgroundColor3 = isGlobalPaused and Color3.fromRGB(184, 108, 32) or Color3.fromRGB(52, 58, 70)
		pauseBtn.TextColor3 = isGlobalPaused and Color3.fromRGB(255, 248, 232) or Color3.fromRGB(210, 216, 228)

		heightLabel.Text = string.format("HEIGHT : %.1f", FLOAT_HEIGHT)
		distLabel.Text = string.format("DIST : %.1f", KEEP_DISTANCE)
	end
	refresh()

	atkBtn.MouseButton1Click:Connect(function()
		attackEnabled = not attackEnabled
		refresh()
	end)

	moveBtn.MouseButton1Click:Connect(function()
		moveEnabled = not moveEnabled
		if not moveEnabled then
			local char = player.Character
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			local root = char and char:FindFirstChild("HumanoidRootPart")
			setMoveState(char, hum, root, false)
		end
		refresh()
	end)

	pauseBtn.MouseButton1Click:Connect(function()
		isGlobalPaused = not isGlobalPaused
		if isGlobalPaused then
			pausedForQueue = false
			isQueueSequenceRunning = false
			local char = player.Character
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			local root = char and char:FindFirstChild("HumanoidRootPart")
			setMoveState(char, hum, root, false)
		end
		refresh()
	end)

	downBtn.MouseButton1Click:Connect(function()
		FLOAT_HEIGHT = math.max(MIN_FLOAT_HEIGHT, FLOAT_HEIGHT - FLOAT_HEIGHT_STEP)
		refresh()
	end)

	upBtn.MouseButton1Click:Connect(function()
		FLOAT_HEIGHT = math.min(MAX_FLOAT_HEIGHT, FLOAT_HEIGHT + FLOAT_HEIGHT_STEP)
		refresh()
	end)

	distDownBtn.MouseButton1Click:Connect(function()
		KEEP_DISTANCE = math.max(MIN_KEEP_DISTANCE, KEEP_DISTANCE - KEEP_DISTANCE_STEP)
		refresh()
	end)

	distUpBtn.MouseButton1Click:Connect(function()
		KEEP_DISTANCE = math.min(MAX_KEEP_DISTANCE, KEEP_DISTANCE + KEEP_DISTANCE_STEP)
		refresh()
	end)

	closeBtn.MouseButton1Click:Connect(function()
		destroyed = true
		isGlobalPaused = true
		attackEnabled = false
		moveEnabled = false
		pausedForQueue = false
		isQueueSequenceRunning = false
		local char = player.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		local root = char and char:FindFirstChild("HumanoidRootPart")
		setMoveState(char, hum, root, false)
		gui:Destroy()
	end)

	local dragging, dragStart, startPos
	frame.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			dragging = true
			dragStart = input.Position
			startPos = frame.Position
		end
	end)
	UserInputService.InputChanged:Connect(function(input)
		if dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
			local delta = input.Position - dragStart
			frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
		end
	end)
	UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			dragging = false
		end
	end)
end

buildUI()

print(string.format("[AutoFarm] 読み込み完了（%s / Anchorなし浮遊 / 合わせ技初回%.0f秒待ち）", BOSS_DIFFICULTY, TAG_SKILL_FIRST_DELAY))

-- 物理ステップ直前に壁抜け維持
RunService.Stepped:Connect(function()
	if destroyed or isGlobalPaused or pausedForQueue or not moveEnabled or not isNoclipActive then
		return
	end
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not char or not hum or hum.Health <= 0 then
		return
	end
	applyNoclip(char, true)
end)

-- 浮遊移動・攻撃ループ（Yubiwaファーム方式）
RunService.Heartbeat:Connect(function(dt)
	if destroyed then
		return
	end
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local root = char and char:FindFirstChild("HumanoidRootPart")

	if isGlobalPaused or pausedForQueue or not char or not hum or not root or hum.Health <= 0 then
		setMoveState(char, hum, root, false)
		return
	end

	local now = os.clock()

	if not isEnemyAlive(currentTarget) then
		currentTarget = nil
		trackedXmasRef = nil
		xmasDetectedAt = nil
		attackPhaseStartTime = nil
		hasUsedFirstTagSkill = false
	end

	if not currentTarget then
		local nextUnit, nextArena = findNearestXmas(root.Position)
		currentTarget = nextUnit
		if currentTarget and currentTarget ~= trackedXmasRef then
			trackedXmasRef = currentTarget
			xmasDetectedAt = now
			attackPhaseStartTime = nil
			hasUsedFirstTagSkill = false
			print(string.format("[AutoFarm] Xmas 確認 → %.1f秒後に %s 接近開始", XMAS_START_DELAY, TARGET_WEAPON_NAME))
		end
		if nextArena and nextArena ~= lastArenaRef then
			lastArenaRef = nextArena
			matchStartEquipDone = false
			matchStartTime = now
		end
	end

	if not currentTarget then
		setMoveState(char, hum, root, false)
		return
	end

	-- Xmas 確認から 22秒間は待機
	if not xmasDetectedAt or (now - xmasDetectedAt < XMAS_START_DELAY) then
		setMoveState(char, hum, root, false)
		return
	end

	-- 攻撃フェーズ開始時刻を記録（初回合わせ技の13秒待ち基準）
	if not attackPhaseStartTime then
		attackPhaseStartTime = now
	end

	local targetPos = getEnemyPos(currentTarget)
	if not targetPos then
		currentTarget = nil
		return
	end

	ensureWeaponEquipped(char, hum, now, true)

	-- ▼ 浮遊・一定距離キープ移動
	if moveEnabled then
		setMoveState(char, hum, root, true)
		ensureHoverConstraints(char, root)

		local flatVec = Vector3.new(root.Position.X - targetPos.X, 0, root.Position.Z - targetPos.Z)
		local flatDist = flatVec.Magnitude
		local dirXZ = flatDist > 1e-4 and flatVec.Unit or Vector3.new(0, 0, 1)

		local desiredFlatDist = flatDist
		if math.abs(flatDist - KEEP_DISTANCE) > KEEP_DISTANCE_TOLERANCE then
			desiredFlatDist = KEEP_DISTANCE
		end

		local ringPosXZ = Vector3.new(targetPos.X, 0, targetPos.Z) + dirXZ * desiredFlatDist
		local goalPos = Vector3.new(ringPosXZ.X, targetPos.Y + FLOAT_HEIGHT, ringPosXZ.Z)
		local delta = goalPos - root.Position
		local dist = delta.Magnitude

		if dist > 0.25 then
			local step = math.min(dist, MOVE_SPEED * dt)
			local nextPos = root.Position + delta.Unit * step
			root.CFrame = CFrame.lookAt(nextPos, Vector3.new(targetPos.X, nextPos.Y, targetPos.Z))
			local pushVel = delta.Unit * math.min(dist * 3, MOVE_SPEED)
			root.AssemblyLinearVelocity = pushVel
			if moveLinearVelocity then
				moveLinearVelocity.Enabled = true
				moveLinearVelocity.VectorVelocity = pushVel
			end
		else
			root.CFrame = CFrame.lookAt(root.Position, Vector3.new(targetPos.X, root.Position.Y, targetPos.Z))
			if moveLinearVelocity then
				moveLinearVelocity.VectorVelocity = moveLinearVelocity.VectorVelocity * 0.5
			end
		end
	else
		setMoveState(char, hum, root, false)
	end

	-- ▼ Katana 攻撃 & 合わせ技（初回のみ13秒待ち）
	if attackEnabled and (targetPos - root.Position).Magnitude <= ATTACK_RANGE and (now - lastAttackTime >= KATANA_COOLDOWN) then
		ensureWeaponEquipped(char, hum, now, false)
		if fireKatanaSwing(root, targetPos) then
			lastAttackTime = now

			local tagReady
			if not hasUsedFirstTagSkill then
				tagReady = (now - attackPhaseStartTime) >= TAG_SKILL_FIRST_DELAY
			else
				tagReady = (now - lastTagSkillTime) >= TAG_SKILL_COOLDOWN
			end

			if tagReady then
				tryCastTagSkill()
			end
		end
	end
end)
