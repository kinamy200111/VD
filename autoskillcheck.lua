--[[
  AutoSkillCheck for Matcha (humanized, low-overhead, без UI)

  Автонажатие Space (действие skillcheck) на генераторах и при лечении.

  Окна (из декомпила Skillcheck-gen / Skillcheck-player):
    success / perfect:  Goal.Rotation + 102 <= Line.Rotation <= Goal.Rotation + 116
    neutral / non-perf: Goal.Rotation + 116 <  Line.Rotation <= Goal.Rotation + 159
    fail:               всё остальное

  Rotation читается из памяти инстанса: Address + 0xD0 (float32, градусы).

  Хуманизация:
    - 80% чеков целятся в success-зону (звук Great, +1);
    - 20% чеков целятся в neutral-зону (звук Confirm, 0 очков, без фейла);
    - точка нажатия каждый раз случайная внутри безопасного интервала;
    - время удержания Space рандомизируется (±8 мс).

  Почему без меню:
    WabiSabi-меню рендерило сотни Drawing-элементов каждый кадр и в Matcha
    сильно роняло FPS (фризы), из-за чего линия за кадр пролетала 20-25°
    и нажатия улетали из perfect-зоны в neutral. UI полностью выпилен;
    настройки меняются в таблице CFG ниже (плюс F2 для вкл/выкл на лету).

  Клавиши:
    F2      - включить/выключить авто-нажатие (лёгкий опрос iskeypressed)
    Стоп:   _G.AutoSkillCheck.stop()

  Запуск:  loadstring(readfile("autoskillcheck.lua"))()   (файл в C:/matcha/workspace)
]]

-- Остановить прошлый запуск, если перезапускаем
if _G.AutoSkillCheck and _G.AutoSkillCheck.stop then
  pcall(_G.AutoSkillCheck.stop)
end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local lp = Players.LocalPlayer

local CFG = {
  ROTATION_OFFSET = 0xD0, -- float32 Rotation у GuiObject (проверено)
  VK_SPACE = 0x20,        -- Windows VK_SPACE
  VK_TOGGLE = 0x71,       -- Windows VK_F2
  RELEASE_AFTER = 0.04,   -- через сколько отпустить клавишу (сек)
  DEBUG = true,           -- логировать старт/нажатия в консоль Matcha

  ENABLED = true,         -- авто-нажатие вкл/выкл (F2)

  -- Хуманизация
  NONPERFECT_CHANCE = 0.20, -- 20% — neutral (не перфект), 80% — success (perfect/white)
  -- Смещение от Goal.Rotation, при котором жмём.
  -- Overshoot кадра/ввода добавляет несколько градусов (а при лаге — больше),
  -- поэтому целимся БЛИЖЕ К НИЖНЕЙ границе зоны, с запасом сверху.
  GOOD_MIN = 102.2,         -- успех:  [102 .. 116]  — жмём сразу у входа, весь запас (≈13.8°) на овершут
  GOOD_MAX = 103.2,
  NEUTRAL_MIN = 118.0,      -- нейтр:  (116 .. 159]  (118..130 + овершут даже 25° -> <=155)
  NEUTRAL_MAX = 130.0,
}

local S = {
  running = true,
  conn = nil,
  active = false,
  pressed = false,
  goal = 0,
  targetOffset = 103.0,
  mode = "perfect",
  presses = 0,
  checks = 0,
  frames = 0,
  perfect = 0,
  nonperfect = 0,
  other = 0,
  lastText = "-",
  lastFrameAt = 0,
  lastDt = 0,
  maxDt = 0,
  lastLine = 0,
  lastLineValid = false,
  f2Down = false,
}

-- ===== Engine =====

local function pickRandom(lo, hi)
  if hi < lo then lo, hi = hi, lo end
  if hi == lo then return lo end
  return lo + math.random() * (hi - lo)
end

local function rollTarget()
  if math.random() < CFG.NONPERFECT_CHANCE then
    S.mode = "non-perfect"
    S.targetOffset = pickRandom(CFG.NEUTRAL_MIN, CFG.NEUTRAL_MAX)
  else
    S.mode = "perfect"
    S.targetOffset = pickRandom(CFG.GOOD_MIN, CFG.GOOD_MAX)
  end
end

local function getRefs()
  local pg = lp:FindFirstChild("PlayerGui")
  local gui = pg and pg:FindFirstChild("SkillCheckPromptGui")
  local chk = gui and gui:FindFirstChild("Check")
  local line = chk and chk:FindFirstChild("Line")
  local goal = chk and chk:FindFirstChild("Goal")
  return line, goal
end

local line, goal = getRefs()

local function readRot(inst)
  if not inst then return 0 end
  local addr = inst.Address
  if not addr or addr == 0 then return 0 end
  return memory_read("float", addr + CFG.ROTATION_OFFSET)
end

local function log(msg)
  if CFG.DEBUG then print("[AutoSkillCheck] " .. msg) end
end

local function press()
  local l = readRot(line)
  local g = readRot(goal)
  local off = l - g

  local actual
  if off >= 102 and off <= 116 then
    actual = "PERFECT"
    S.perfect += 1
  elseif off > 116 and off <= 159 then
    actual = "NON-PERFECT"
    S.nonperfect += 1
  else
    actual = "OUT-OF-ZONE"
    S.other += 1
  end

  S.presses += 1
  S.lastText = string.format("#%d %s (aim=%s, off=+%.1f, dt=%.0fms)", S.presses, actual, S.mode, off, S.lastDt * 1000)
  log(string.format("PRESS #%d [%s -> %s] line=%.2f goal=%.2f (offset=+%.1f, frame=%.0fms, maxFrame=%.0fms)",
    S.presses, S.mode, actual, l, g, off, S.lastDt * 1000, S.maxDt * 1000))

  keypress(CFG.VK_SPACE)
  -- лёгкий рандом времени удержания (±8 мс), чтобы не было идеально одинаковых нажатий
  local hold = CFG.RELEASE_AFTER + (math.random() - 0.5) * 0.016
  if hold < 0.01 then hold = 0.01 end
  task.spawn(function()
    task.wait(hold)
    keyrelease(CFG.VK_SPACE)
  end)
end

local function resetState(reason)
  if reason and S.active then log("RESET (" .. reason .. ")") end
  S.active = false
  S.pressed = false
  S.goal = 0
end

local function onFrame()
  if not S.running then return end
  S.frames += 1

  -- диагностика лагов: длительность кадра
  local now = tick()
  local dt = S.lastFrameAt > 0 and (now - S.lastFrameAt) or 0
  S.lastFrameAt = now
  if dt > 0 and dt < 1 then
    S.lastDt = dt
    if dt > S.maxDt then S.maxDt = dt end
  end

  -- F2: вкл/выкл авто-нажатие (edge-detect, без InputBegan/меню)
  local f2 = iskeypressed(CFG.VK_TOGGLE)
  if f2 and not S.f2Down then
    CFG.ENABLED = not CFG.ENABLED
    print("[AutoSkillCheck] F2 -> " .. (CFG.ENABLED and "ON" or "OFF"))
  end
  S.f2Down = f2

  if not CFG.ENABLED then
    if S.active then resetState("disabled") end
    return
  end

  -- ссылки: обновляем, если пропали/сменились, и раз в ~2 сек (респавн/пересоздание GUI)
  if not line or not goal or not line.Address or not goal.Address or (S.frames % 120 == 0) then
    local l2, g2 = getRefs()
    if l2 and (not line or l2.Address ~= line.Address) then line = l2 end
    if g2 and (not goal or g2.Address ~= goal.Address) then goal = g2 end
    if not line or not goal then return end
  end

  local g = readRot(goal)
  local l = readRot(line)
  -- idle: скрытый GUI (0,0) или артефактные отрицательные значения (goal=-1.83, line=-1)
  local idle = (math.abs(g) < 0.001 and math.abs(l) < 0.001)
    or g < -0.001
    or (g <= 0.001 and l < -0.001)

  if idle then
    S.lastLineValid = false
    if S.active then resetState("idle") else S.pressed = false end
    return
  end

  -- страховка: линия резко ушла назад (новый твин/новый чек) — тоже считаем новым чеком
  local lineDrop = S.lastLineValid and (l < S.lastLine - 15)
  S.lastLine = l
  S.lastLineValid = true

  if not S.active then
    -- новый чек с нуля
    S.active = true
    S.pressed = false
    S.goal = g
    S.checks += 1
    rollTarget()
    log(string.format("CHECK #%d start  goal=%.2f line=%.2f -> aim=%s +%.1f",
      S.checks, g, l, S.mode, S.targetOffset))
  elseif math.abs(g - S.goal) > 0.25 or lineDrop then
    -- следующий чек после успеха/нейтрали (без сброса в 0)
    S.goal = g
    S.pressed = false
    S.checks += 1
    rollTarget()
    log(string.format("CHECK #%d next   goal=%.2f line=%.2f -> aim=%s +%.1f%s",
      S.checks, g, l, S.mode, S.targetOffset, lineDrop and " (line drop)" or ""))
  end

  if not S.pressed then
    if l - S.goal > 159 then
      -- скрипт перезапустили посреди чека, линия уже улетела за обе зоны — пропускаем
      S.pressed = true
      log(string.format("SKIP (mid-check, offset=+%.1f past zones)", l - S.goal))
    else
      local target = S.goal + S.targetOffset
      if l >= target then
        S.pressed = true
        press()
      end
    end
  end
end

pcall(setrobloxinput, true)
S.conn = RunService.RenderStepped:Connect(onFrame)

_G.AutoSkillCheck = {
  state = S,
  config = CFG,
  stop = function()
    S.running = false
    if S.conn then
      pcall(function() S.conn:Disconnect() end)
      S.conn = nil
    end
    pcall(keyrelease, CFG.VK_SPACE)
    print("[AutoSkillCheck] stopped")
  end,
}

print(string.format(
  "[AutoSkillCheck] loaded (no UI); humanized (%d%% non-perfect); F2 toggle; stop: _G.AutoSkillCheck.stop()",
  math.floor(CFG.NONPERFECT_CHANCE * 100 + 0.5)))
