--[[
  AutoSkillCheck for Matcha (with WabiSabi UI)

  Автонажатие Space (действие skillcheck) на генераторах и при лечении.

  Окна (из декомпила Skillcheck-gen / Skillcheck-player):
    success / perfect:  Goal.Rotation + 102 <= Line.Rotation <= Goal.Rotation + 116
    neutral / non-perf: Goal.Rotation + 116 <  Line.Rotation <= Goal.Rotation + 159
    fail:               всё остальное

  Rotation читается из памяти инстанса: Address + 0xD0 (float32, градусы).

  Хуманизация:
    - по умолчанию 80% чеков целятся в success-зону (звук Great, +1);
    - 20% чеков целятся в neutral-зону (звук Confirm, 0 очков, без фейла);
    - точка нажатия каждый раз случайная внутри безопасного интервала.

  Запуск:  loadstring(readfile("autoskillcheck.lua"))()   (файл в C:/matcha/workspace)
  Стоп:    _G.AutoSkillCheck.stop()
  Меню:    WabiSabi-окно, сворачивается клавишей End, тоггл вкл/выкл — F2.
]]

-- Остановить прошлый запуск (скрипт + старое окно), если перезапускаем
if _G.AutoSkillCheck and _G.AutoSkillCheck.stop then
  pcall(_G.AutoSkillCheck.stop)
end
if _G.WabiSabi and _G.WabiSabi.Stop then
  pcall(function() _G.WabiSabi:Stop() end)
end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local lp = Players.LocalPlayer

local CFG = {
  ROTATION_OFFSET = 0xD0, -- float32 Rotation у GuiObject (проверено)
  VK_SPACE = 0x20,        -- Windows VK_SPACE
  RELEASE_AFTER = 0.04,   -- через сколько отпустить клавишу (сек)
  DEBUG = true,           -- логировать старт/нажатия в консоль Matcha

  ENABLED = true,         -- авто-нажатие вкл/выкл (F2 в меню)

  -- Хуманизация
  NONPERFECT_CHANCE = 0.20, -- 20% — neutral (не перфект), 80% — success (perfect/white)
  -- Смещение от Goal.Rotation, при котором жмём.
  -- Overshoot кадра/ввода добавляет несколько градусов (а при лаге — больше),
  -- поэтому целимся БЛИЖЕ К НИЖНЕЙ границе зоны, с запасом сверху.
  GOOD_MIN = 102.5,         -- успех:  [102 .. 116]  (102.5 + овершут ~3-12° -> 105.5..114.5)
  GOOD_MAX = 104.0,
  NEUTRAL_MIN = 118.0,      -- нейтр:  (116 .. 159]  (118..132 + овершут даже 25° -> <=157)
  NEUTRAL_MAX = 132.0,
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
}

local statusPara, statsPara

local function refreshUI()
  if statusPara then
    pcall(function()
      statusPara:SetContent(string.format(
        "Engine: %s | Auto: %s\nChecks: %d | Presses: %d\nPerfect: %d | Non-perfect: %d | Other/Fail: %d\nLast: %s",
        S.running and "RUNNING" or "STOPPED",
        CFG.ENABLED and "ON" or "OFF (F2)",
        S.checks, S.presses,
        S.perfect, S.nonperfect, S.other,
        S.lastText
      ))
    end)
  end
  if statsPara then
    pcall(function()
      statsPara:SetContent(string.format(
        "Chance: %d%% non-perfect / %d%% perfect\nPerfect target: +%.1f..%.1f deg\nNon-perfect target: +%.1f..%.1f deg\nRelease delay: %d ms\nDebug: %s",
        math.floor(CFG.NONPERFECT_CHANCE * 100 + 0.5),
        math.floor((1 - CFG.NONPERFECT_CHANCE) * 100 + 0.5),
        CFG.GOOD_MIN, CFG.GOOD_MAX,
        CFG.NEUTRAL_MIN, CFG.NEUTRAL_MAX,
        math.floor(CFG.RELEASE_AFTER * 1000 + 0.5),
        CFG.DEBUG and "on" or "off"
      ))
    end)
  end
end

-- ===== WabiSabi UI =====
local Library
local function fetchURL(url)
  local ok, res = pcall(function() return game:HttpGet(url) end)
  if ok and type(res) == "string" and #res > 0 then return res end
  return httpget(url)
end

local okUI, errUI = pcall(function()
  local src = fetchURL("https://scripts.wabisabi.mom/wabi-sabi-ui-lib.lua")
  local fn = loadstring(src, "wabi-sabi-ui-lib")
  assert(type(fn) == "function", "loadstring failed")
  fn()
  Library = WabiSabi
  assert(type(Library) == "table", "WabiSabi global missing")

  local Window = Library:CreateWindow({
    Title = "Auto Skillcheck",
    SubTitle = "humanized",
    Size = Vector2.new(580, 480),
    Resize = true,
    ConfigName = "autoskillcheck",
  })

  local Main = Window:AddTab({ Title = "Main", Icon = "crosshair" })

  local ctrl = Main:AddSection("Auto Skillcheck")
  ctrl:AddToggle({
    Id = "asc_enabled", Title = "Enabled", Description = "Toggle with F2",
    Default = true, Keybind = "F2",
    Callback = function(v)
      CFG.ENABLED = v
      refreshUI()
    end,
  })
  ctrl:AddSlider({
    Id = "asc_nonperfect", Title = "Non-perfect chance",
    Description = "Percent of checks aimed at neutral zone instead of perfect",
    Min = 0, Max = 100, Default = 20, Rounding = 0,
    Callback = function(v)
      CFG.NONPERFECT_CHANCE = v / 100
      refreshUI()
    end,
  })
  ctrl:AddSlider({
    Id = "asc_release", Title = "Release delay",
    Description = "How long to hold Space (ms)",
    Min = 10, Max = 150, Default = 40, Rounding = 0,
    Callback = function(v)
      CFG.RELEASE_AFTER = v / 1000
      refreshUI()
    end,
  })
  ctrl:AddToggle({
    Id = "asc_debug", Title = "Debug logs",
    Description = "Print CHECK / PRESS lines to Matcha console",
    Default = true,
    Callback = function(v) CFG.DEBUG = v; refreshUI() end,
  })

  local zones = Main:AddSection("Zone targets (degrees from Goal.Rotation)")
  zones:AddSlider({
    Id = "asc_good_min", Title = "Perfect min",
    Description = "Success window is 102..116",
    Min = 102, Max = 116, Default = 102.5, Rounding = 1,
    Callback = function(v) CFG.GOOD_MIN = v; refreshUI() end,
  })
  zones:AddSlider({
    Id = "asc_good_max", Title = "Perfect max",
    Description = "Success window is 102..116",
    Min = 102, Max = 116, Default = 104.0, Rounding = 1,
    Callback = function(v) CFG.GOOD_MAX = v; refreshUI() end,
  })
  zones:AddSlider({
    Id = "asc_neutral_min", Title = "Non-perfect min",
    Description = "Neutral window is 116..159",
    Min = 117, Max = 150, Default = 118.0, Rounding = 1,
    Callback = function(v) CFG.NEUTRAL_MIN = v; refreshUI() end,
  })
  zones:AddSlider({
    Id = "asc_neutral_max", Title = "Non-perfect max",
    Description = "Neutral window is 116..159",
    Min = 117, Max = 150, Default = 132.0, Rounding = 1,
    Callback = function(v) CFG.NEUTRAL_MAX = v; refreshUI() end,
  })

  local actions = Main:AddSection("Actions")
  actions:AddButton({ Title = "Reset stats", Callback = function()
    S.checks, S.presses = 0, 0
    S.perfect, S.nonperfect, S.other = 0, 0, 0
    S.lastText = "-"
    refreshUI()
  end })
  actions:AddButton({ Title = "Unload UI & stop", Callback = function()
    pcall(function() Library:Destroy() end)
  end })

  local StatsTab = Window:AddTab({ Title = "Stats", Icon = "activity" })
  local statsSection = StatsTab:AddSection("Session")
  statusPara = statsSection:AddParagraph({
    Title = "Live stats", Content = "-", TitleAlignment = "Left", ContentAlignment = "Left",
  })
  statsPara = statsSection:AddParagraph({
    Title = "Settings snapshot", Content = "-", TitleAlignment = "Left", ContentAlignment = "Left",
  })
  statsSection:AddButton({ Title = "Reset stats", Callback = function()
    S.checks, S.presses = 0, 0
    S.perfect, S.nonperfect, S.other = 0, 0, 0
    S.lastText = "-"
    refreshUI()
  end })

  local SettingsTab = Window:AddTab({ Title = "Settings", Icon = "settings" })
  Window:BuildInterfaceSection(SettingsTab)
  Window:BuildConfigSection(SettingsTab)
  pcall(function() Library:LoadAutoloadConfig() end)

  Library:OnUnload(function()
    S.running = false
    if S.conn then
      pcall(function() S.conn:Disconnect() end)
      S.conn = nil
    end
    pcall(keyrelease, CFG.VK_SPACE)
  end)
end)
if not okUI then
  print("[AutoSkillCheck] UI failed: " .. tostring(errUI))
end

-- ===== Engine =====

-- Выбрать исход и точку нажатия для нового чека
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
  S.lastText = string.format("#%d %s (aim=%s, off=+%.1f)", S.presses, actual, S.mode, off)
  log(string.format("PRESS #%d [%s -> %s] line=%.2f goal=%.2f (offset=+%.1f)",
    S.presses, S.mode, actual, l, g, off))
  refreshUI()

  keypress(CFG.VK_SPACE)
  task.spawn(function()
    task.wait(CFG.RELEASE_AFTER)
    keyrelease(CFG.VK_SPACE)
  end)
end

local function resetState(reason)
  if reason and S.active then log("RESET (" .. reason .. ")") end
  S.active = false
  S.pressed = false
  S.goal = 0
  refreshUI()
end

local function onFrame()
  if not S.running then return end
  S.frames += 1

  if not CFG.ENABLED then
    if S.active then resetState("disabled") end
    return
  end

  -- если ссылки умерли/не созданы — обновить
  if not line or not goal or not line.Address or not goal.Address then
    local l, g = getRefs()
    if l then line = l end
    if g then goal = g end
    if not line or not goal then return end
  end

  local g = readRot(goal)
  local l = readRot(line)
  local idle = math.abs(g) < 0.001 and math.abs(l) < 0.001

  if idle then
    if S.active then resetState("idle") else S.pressed = false end
    return
  end

  if not S.active then
    -- новый чек с нуля
    S.active = true
    S.pressed = false
    S.goal = g
    rollTarget()
    S.checks += 1
    log(string.format("CHECK #%d start  goal=%.2f line=%.2f -> aim=%s +%.1f",
      S.checks, g, l, S.mode, S.targetOffset))
    refreshUI()
  elseif math.abs(g - S.goal) > 0.25 then
    -- следующий чек после успеха/нейтрали (без сброса в 0)
    S.goal = g
    S.pressed = false
    rollTarget()
    S.checks += 1
    log(string.format("CHECK #%d next   goal=%.2f line=%.2f -> aim=%s +%.1f",
      S.checks, g, l, S.mode, S.targetOffset))
    refreshUI()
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

refreshUI()

_G.AutoSkillCheck = {
  state = S,
  config = CFG,
  library = Library,
  refresh = refreshUI,
  stop = function()
    S.running = false
    if S.conn then
      pcall(function() S.conn:Disconnect() end)
      S.conn = nil
    end
    pcall(keyrelease, CFG.VK_SPACE)
    if Library and Library.Stop then pcall(function() Library:Stop() end) end
    print("[AutoSkillCheck] stopped")
  end,
}

print("[AutoSkillCheck] loaded; rotation offset 0xD0; humanized; UI=" .. (Library and "on" or "off"))
