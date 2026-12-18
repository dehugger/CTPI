local addonName, ns = ...

-- labels shown in Game Menu > Key Bindings (must be globals)
BINDING_HEADER_CTPI            = "Coffee's Touchpad Improvements"
BINDING_NAME_CTPI_TOGGLE       = "Toggle CTPI (master)"
BINDING_NAME_CTPI_FREECURSOR   = "Toggle free cursor (CTPI)"
BINDING_NAME_CTPI_QUICKMENU    = "Toggle CTPI quick menu"

-- =====================================================================
-- Coffee's Touchpad Improvements (CTPI) / Core.lua
-- Always-on mouselook engine + reticle + cursor-release logic.
--
-- DESIGN
--   Every ~throttle seconds we ask one question: "should the cursor be
--   free right now?" (typing, a panel is open, placing a ground spell,
--   dragging something...). If yes -> MouselookStop. If no -> MouselookStart.
--   That single reconciliation loop also re-engages mouselook after a
--   click drops it, so re-engaging is free.
--
--   MouselookStart/Stop/IsMouselooking are NOT protected, so this whole
--   file is combat-safe. The click bindings live in Secure.lua and are the
--   only part that has to respect combat lockdown.
-- =====================================================================

local MouselookStart, MouselookStop, IsMouselooking =
      MouselookStart, MouselookStop, IsMouselooking

-- ---------------------------------------------------------------------
-- Frames whose presence means "the user needs a normal cursor".
-- Users can add their own via /ctpi block <FrameName>.
-- ---------------------------------------------------------------------
ns.blockFrames = {
  "GameMenuFrame", "MerchantFrame", "MailFrame", "OpenMailFrame",
  "BankFrame", "WorldMapFrame", "QuestFrame", "QuestLogFrame",
  "GossipFrame", "TradeFrame", "CharacterFrame", "SpellBookFrame",
  "TalentFrame", "PVPParentFrame", "FriendsFrame", "WhoFrame",
  "TaxiFrame", "LootFrame", "AuctionFrame", "TradeSkillFrame",
  "CraftFrame", "ClassTrainerFrame", "MacroFrame", "OptionsFrame",
  "VideoOptionsFrame", "InterfaceOptionsFrame", "GuildRegistrarFrame",
  "PetStableFrame", "ItemTextFrame", "StackSplitFrame",
  "KeyBindingFrame", "SettingsPanel", "ChatConfigFrame",
  "ColorPickerFrame", "DressUpFrame", "ReadyCheckFrame",
  -- modern / Forever UI names (any that dont exist on a build are skipped)
  "PlayerSpellsFrame", "ClassTalentFrame", "ProfessionsBookFrame",
  "PVEFrame", "AuctionHouseFrame", "ProfessionsFrame",
  "ProfessionsCustomerOrdersFrame", "CommunitiesFrame", "GuildFrame",
  "CollectionsJournal", "EncounterJournal", "AchievementFrame",
  "CalendarFrame", "InspectFrame", "ChannelFrame", "HelpFrame",
  "EditModeManagerFrame", "QuickKeybindFrame", "BarberShopFrame",
  "WardrobeFrame", "TransmogFrame", "ItemSocketingFrame",
  "ItemUpgradeFrame", "PlayerChoiceFrame", "GenericTraitFrame",
  "BankPanel", "AccountBankPanel", "ContainerFrameCombinedBags",
  "AddonList",
  "CTPIConfigFrame",   -- our own config window
  "CTPIQuickMenu",     -- and the quick toggles menu
  "CTPISetupFrame",    -- and the setup wizard
}

-- IsVisible, not IsShown: modern UI has child panels (BankPanel etc) that
-- stay "shown" while their parent window is closed, which read as always-open
local function visible(f)
  if type(f) ~= "table" then return false end
  if f.IsVisible then return f:IsVisible() and true or false end
  if f.IsShown then return f:IsShown() and true or false end
  return false
end
ns.IsFrameVisible = visible

local function anyStaticPopup()
  for i = 1, 4 do
    local f = _G["StaticPopup"..i]
    if visible(f) then return true end
  end
  return false
end

local function anyBagOpen()
  for i = 1, 13 do
    local f = _G["ContainerFrame"..i]
    if visible(f) then return true end
  end
  return false
end

-- temporary hold-to-free flag, toggled by the binding in Bindings.xml
ns.freeCursorHeld = false

-- ---------------------------------------------------------------------
-- Focus-loss heuristic. WoW exposes no window-focus event to addons, so we
-- infer it from the framerate: when the window is in the background or
-- minimized, the game throttles itself to the background FPS cap.
--
-- The catch: the default background cap (around 30) is a framerate normal
-- play also hits (vsync drops to 30 on a 60/120Hz screen), so it can't be
-- told apart from a heavy fight. So by default CTPI sets the background cap
-- to a distinctive 8 fps while it runs (and puts your own value back on
-- logout or when the option is turned off). "Sitting at ~8 fps or lower for
-- about a second" is then a reliable "you're not in the game window" signal.
-- Without the managed cap we only catch very low fps (minimized / app nap).
--
-- Only works in windowed / borderless; exclusive fullscreen alt-tab freezes
-- OnUpdate entirely. Loading screens are bracketed out.
-- ---------------------------------------------------------------------
local MANAGED_BK = 8
local focusLost = false
local inLoadingScreen = false
local suppressUntil = 0

-- apply / undo the managed background cap. out-of-game state lives in the db
-- (savedMaxFPSBk / savedUseMaxFPSBk) so a crash can't lose your original.
function ns.ApplyBackgroundCap()
  local db = ns.db
  if not db then return end
  if db.enabled and db.unlockOnFocusLoss and db.manageBackgroundFps then
    if db.savedMaxFPSBk == nil then
      db.savedMaxFPSBk    = ns.GetCVar("maxFPSBk") or "30"
      db.savedUseMaxFPSBk = ns.GetCVar("useMaxFPSBk") or "1"
    end
    pcall(ns.SetCVar, "useMaxFPSBk", 1)
    pcall(ns.SetCVar, "maxFPSBk", MANAGED_BK)
    if ns.RefreshFocusLimit then ns.RefreshFocusLimit() end
  else
    ns.RestoreBackgroundCap()
  end
end

function ns.RestoreBackgroundCap()
  local db = ns.db
  if not db or db.savedMaxFPSBk == nil then return end
  pcall(ns.SetCVar, "maxFPSBk", db.savedMaxFPSBk)
  pcall(ns.SetCVar, "useMaxFPSBk", db.savedUseMaxFPSBk or "1")
  db.savedMaxFPSBk, db.savedUseMaxFPSBk = nil, nil
end

-- the fps below which a frame counts as "background". cached: reading
-- cvars every frame isn't free, and the cap only changes when we set it.
local frameLimit, limitAt = 1 / 10, 0
local function focusThreshold()
  local db = ns.db
  if db and db.focusFpsThreshold and db.focusFpsThreshold > 0 then
    return db.focusFpsThreshold                       -- manual override
  end
  local useBk = ns.GetCVar("useMaxFPSBk") ~= "0"
  local bk = tonumber(ns.GetCVar("maxFPSBk")) or 0
  -- a low cap (like CTPI's 8) is unmistakable; a high one (30+) is a frame
  -- rate normal play hits too, so then only catch minimized / app nap
  if useBk and bk > 0 and bk <= 15 then return bk + 3 end
  return 9
end
local function refreshLimit()
  frameLimit, limitAt = 1 / focusThreshold(), GetTime()
end
ns.RefreshFocusLimit = refreshLimit

-- per-frame check, fed from the driver's OnUpdate. measures every frame's
-- own duration instead of the game's 1-second fps average, so:
--   * focus counts as lost after ~half a second of background-speed
--     frames, and at least two of them in a row: a Cmd-Tab freezes the
--     game for about a second and then runs at the background cap, while
--     one long hitch (a big pull, a loading stall) is a single frame and
--     doesn't count
--   * it comes back once frames are back to full speed AND you clicked or
--     pressed a movement key in the game window since going away. the
--     click that brings the window back usually lands before the frame
--     rate recovers, so it's remembered rather than checked at that moment
local slowFor, fastFor, slowFrames = 0, 0, 0
local lostBy = nil
local sawInput = false

local function lostAway(why)
  focusLost, lostBy, fastFor, sawInput = true, why, 0, false
  -- whether the game had already let go of the mouse on its own by now
  if ns.debug and ns.Log then
    ns.Log("focus", "away: " .. why .. " (mouselook still on: " .. tostring(IsMouselooking()) .. ")")
  end
  ns.ForceReconcile()
end

-- signs you're actually using the game window again: a mouse button, or a
-- movement / jump key. only the focused window gets these.
local RESUME_KEYS = { "W", "A", "S", "D", "Q", "E", "SPACE", "UP", "DOWN", "LEFT", "RIGHT" }
local function playerIsHere()
  if IsMouseButtonDown and (IsMouseButtonDown("LeftButton") or IsMouseButtonDown("RightButton")) then
    return true
  end
  if IsKeyDown then
    for _, k in ipairs(RESUME_KEYS) do
      local ok, down = pcall(IsKeyDown, k)
      if ok and down then return true end
    end
  end
  return false
end
-- idle: no input for db.idleUnlock seconds while the camera is locked (out
-- of combat) frees the cursor, the same "away" state as switching apps.
-- catches what the frame rate can't: Mission Control keeps the game the
-- active app (no background cap), and walking away from the keyboard.
-- input = mouse movement (GetCursorDelta reports it while the camera is
-- locked), turning, moving, casting, modifiers, clicks, movement keys.
local idleFor, lastFacing = 0, nil
function ns.NoteActivity() idleFor = 0 end
local function sawActivity()
  if GetCursorDelta then
    local dx, dy = GetCursorDelta()
    if (dx and dx ~= 0) or (dy and dy ~= 0) then return true end
  end
  local f = GetPlayerFacing and GetPlayerFacing()
  if f and not ns.IsSecret(f) then
    local turned = lastFacing and math.abs(f - lastFacing) > 0.0005
    lastFacing = f
    if turned then return true end
  end
  local spd = GetUnitSpeed and GetUnitSpeed("player")
  if spd and not ns.IsSecret(spd) and spd > 0 then return true end
  if IsModifierKeyDown and IsModifierKeyDown() then return true end
  return false
end

local function feedFrame(elapsed)
  local db = ns.db
  if not (db and db.unlockOnFocusLoss) or inLoadingScreen or GetTime() < suppressUntil then
    slowFor, fastFor, slowFrames = 0, 0, 0
    if focusLost then focusLost, lostBy, sawInput = false, nil, false end
    return
  end
  if GetTime() - limitAt > 2 then refreshLimit() end

  -- (3.1.0 briefly let go of the camera the moment Cmd went down. stopping
  -- mouselook in the middle of a macOS app switch left the cursor hidden for
  -- the whole desktop, so the only trigger is the frame rate again.)

  if focusLost and not sawInput and playerIsHere() then sawInput = true end

  local idleLimit = db.idleUnlock or 0
  if idleLimit > 0 and not focusLost and IsMouselooking() and not InCombatLockdown() then
    if sawActivity() or playerIsHere() then
      idleFor = 0
    else
      idleFor = idleFor + elapsed
      if idleFor >= idleLimit then
        idleFor = 0
        lostAway(string.format("no input for %ds", idleLimit))
      end
    end
  else
    idleFor = 0
  end

  if elapsed >= frameLimit then
    fastFor = 0
    slowFor = slowFor + elapsed
    slowFrames = slowFrames + 1
    if not focusLost and slowFrames >= 2 and slowFor >= (db.focusDwell or 0.5) then
      lostAway(string.format("%.2fs over %d frames slower than %d fps",
        slowFor, slowFrames, math.floor(1 / frameLimit + 0.5)))
    end
  else
    slowFor, slowFrames = 0, 0
    if focusLost then
      fastFor = fastFor + elapsed
      -- back at full speed AND you clicked or moved in the game window.
      -- frame rate alone isn't enough: re-grabbing the mouse while macOS
      -- still has another app in front is what made things go weird.
      if fastFor >= 0.25 and sawInput then
        focusLost, lostBy, fastFor, sawInput = false, nil, 0, false
        if ns.debug then ns.Log("focus", "back (you clicked or moved)") end
        ns.ForceReconcile()
      end
    end
  end
end
-- for the debug window: current fps, the background threshold, how long
-- frames have been slow, and whether focus counts as lost
ns.FocusDebug = function()
  local fps = GetFramerate and GetFramerate() or 0
  return math.floor(fps + 0.5), math.floor(1 / frameLimit + 0.5), slowFor, focusLost, lostBy, idleFor
end
ns.SetLoadingScreen = function(v) inLoadingScreen = v end
ns.SuppressFocusFor = function(sec) suppressUntil = GetTime() + (sec or 3) end

-- returns true + a short reason when the cursor should be free
local function shouldFreeCursor()
  local db = ns.db
  if not db.enabled then return true, "master toggle is off" end
  if ns.RadialOpen and ns.RadialOpen() then return true, "radial menu open" end
  if ns.freeCursorHeld then return true, "free-cursor key is toggled" end
  if focusLost then return true, "away from the game (" .. tostring(lostBy) .. "); click or move to re-lock" end
  if ns.SpellTargeting() then return true, "placing a ground spell" end
  if ns.IsTyping() then return true, "typing / an edit box has focus" end
  if ns.CursorBusy() then return true, "something is on the cursor" end
  if anyStaticPopup() then return true, "a popup is open" end
  if anyBagOpen() then return true, "a bag is open" end
  -- NPC dialogs stay locked while the dialog keys are active (Dialog.lua)
  local skip = ns.DialogSkipFrames and ns.DialogSkipFrames()
  for _, name in ipairs(ns.blockFrames) do
    if not (skip and skip[name]) and visible(_G[name]) then return true, "frame open: " .. name end
  end
  if db.extraBlock then
    for name in pairs(db.extraBlock) do
      if visible(_G[name]) then return true, "frame open (custom): " .. name end
    end
  end
  return false, nil
end
ns.ShouldFreeCursor = shouldFreeCursor
ns.FocusThreshold = function() return focusThreshold() end

-- ---------------------------------------------------------------------
-- Reticle
--   Screen center is where mouselook locks the cursor, which is exactly
--   where INTERACTMOUSEOVER and soft-target resolve. (0,0) marks the real
--   aim point. Users can offset it, but center is the true target point.
-- ---------------------------------------------------------------------
local reticle
local combo

local function clearParts()
  if reticle and reticle.parts then
    for _, t in ipairs(reticle.parts) do
      t:Hide()
      t:SetParent(nil)
    end
  end
  if reticle then reticle.parts = {} end
end

local function roundMask(tex)
  -- round off a square via a circular mask; if masks arent supported on
  -- this client it stays square instead of throwing
  pcall(function()
    local mask = tex:GetParent():CreateMaskTexture()
    mask:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask",
                    "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
    mask:SetAllPoints(tex)
    tex:AddMaskTexture(mask)
  end)
end

ns.RoundMask = roundMask

-- (re)build the reticle textures for the current shape/size/color
local function buildReticleParts()
  if not reticle then return end
  local r = ns.db.reticle
  clearParts()

  local function part(w, h, px, py, round)
    local t = reticle:CreateTexture(nil, "OVERLAY")
    t:SetColorTexture(r.r, r.g, r.b, r.alpha)
    t:SetSize(w, h)
    t:SetPoint("CENTER", reticle, "CENTER", px or 0, py or 0)
    table.insert(reticle.parts, t)
    if round then roundMask(t) end
    return t
  end

  local size = r.size or 6
  if r.shape == "cross" then
    local len = size * 3
    local th  = math.max(2, math.floor(size * 0.34))
    part(len, th)   -- horizontal bar
    part(th, len)   -- vertical bar
  elseif r.shape == "ticks" then
    local len = math.max(3, size * 1.6)
    local th  = math.max(2, math.floor(size * 0.34))
    local off = math.max(2, size) + len / 2
    part(th, len, 0,  off)   -- top
    part(th, len, 0, -off)   -- bottom
    part(len, th,  off, 0)   -- right
    part(len, th, -off, 0)   -- left
  else -- "dot"
    part(size, size, 0, 0, true)
  end
end

local function buildReticleFrame()
  if reticle then return end
  reticle = CreateFrame("Frame", "CTPIReticle", UIParent)
  reticle:SetFrameStrata("TOOLTIP")
  reticle:SetSize(64, 64)   -- container; parts are centered within
  reticle.parts = {}
  reticle:Hide()
end

-- full refresh: geometry + position. called on login and on any config change.
local function refreshReticle()
  if not reticle then return end
  local r = ns.db.reticle
  buildReticleParts()
  reticle:ClearAllPoints()
  reticle:SetPoint("CENTER", UIParent, "CENTER", r.x or 0, r.y or 0)
  if ns.LayoutCombo then ns.LayoutCombo() end   -- ring inside the arc, or row above
  if ns.LayoutHUD then ns.LayoutHUD() end
  if ns.LayoutLook then ns.LayoutLook() end
end
ns.RefreshReticle = refreshReticle

local function updateReticle(looking)
  if not reticle then return end
  local vis = (looking or ns.reticlePreview) and ns.db.reticle.show
  if vis then reticle:Show() else reticle:Hide() end
end

-- keep the reticle visible while the config panel is open (mouselook is off
-- then, so it would normally hide) so changes preview live
-- (also drives the HUD + look-label previews)
function ns.PreviewReticle(on)
  ns.reticlePreview = on and true or false
  updateReticle(IsMouselooking())
  if ns.SetHUDPreview then ns.SetHUDPreview(on) end
  if ns.SetLookPreview then ns.SetLookPreview(on) end
end

-- ---------------------------------------------------------------------
-- Combo points (rogue / druid). A row of pips at the reticle. Reads both
-- the modern player-power value and the old per-target GetComboPoints
-- (whichever this client fills, see Compat.lua). Polled in the reconcile
-- loop (no event-name guessing across client builds).
-- ---------------------------------------------------------------------
local COMBO_MAX = 5
local lastCP = -1

local function buildComboFrame()
  if combo then return end
  combo = CreateFrame("Frame", "CTPIComboFrame", UIParent)
  combo:SetFrameStrata("TOOLTIP")
  combo:SetSize(64, 12)
  combo.pips = {}
  local pip, gap = 7, 4
  local totalW = COMBO_MAX * pip + (COMBO_MAX - 1) * gap
  -- each pip is a tiny StatusBar spanning [i-1, i]. feeding the same combo
  -- count to every pip fills the first N and leaves the rest empty with no
  -- comparisons on our side, so it keeps working when Forever hands us a
  -- secret number (StatusBar:SetValue accepts those natively).
  for i = 1, COMBO_MAX do
    local b = CreateFrame("StatusBar", nil, combo)
    b:SetSize(pip, pip)
    local x = -totalW / 2 + (i - 1) * (pip + gap) + pip / 2
    b:SetPoint("CENTER", combo, "CENTER", x, 0)
    b:SetStatusBarTexture("Interface\\Buttons\\WHITE8X8")
    b:SetStatusBarColor(0.95, 0.25, 0.2, 0.95)        -- lit
    b:SetMinMaxValues(i - 1, i)
    b:SetValue(0)
    local bg = b:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(b)
    bg:SetColorTexture(0.35, 0.35, 0.35, 0.35)          -- empty
    roundMask(bg)
    local fill = b:GetStatusBarTexture()
    if fill then roundMask(fill) end
    combo.pips[i] = b
  end
  combo:Hide()
end

-- "ring": an inner arc just inside the resource arc (same side + span, so
-- each pip lines up with a stretch of the energy dots). "row": the old
-- horizontal row above the reticle.
local function layoutCombo()
  if not combo then return end
  local db = ns.db
  local r = db.reticle
  combo:ClearAllPoints()
  if (db.combo.layout or "ring") == "ring" then
    local H = db.hud or {}   -- the ring moves with the arcs
    combo:SetPoint("CENTER", UIParent, "CENTER", (r.x or 0) + (H.x or 0), (r.y or 0) + (H.y or 0))
    local P = db.power
    local gap = (db.hud and db.hud.gap) or 9      -- one ring inside the resource arc
    local radius = math.max(12, (P.radius or 34) - gap)
    for i = 1, COMBO_MAX do
      local x, y = ns.ArcPoint(P.side or "left", P.span or 110, radius, (i - 0.5) / COMBO_MAX)
      local b = combo.pips[i]
      b:SetSize(6, 6)
      b:ClearAllPoints()
      b:SetPoint("CENTER", combo, "CENTER", x, y)
    end
  else
    combo:SetPoint("CENTER", UIParent, "CENTER", r.x or 0, (r.y or 0) + 24)
    local pip, gap = 7, 4
    local totalW = COMBO_MAX * pip + (COMBO_MAX - 1) * gap
    for i = 1, COMBO_MAX do
      local b = combo.pips[i]
      b:SetSize(pip, pip)
      b:ClearAllPoints()
      b:SetPoint("CENTER", combo, "CENTER", -totalW / 2 + (i - 1) * (pip + gap) + pip / 2, 0)
    end
  end
end
ns.LayoutCombo = layoutCombo

local function updateCombo()
  if not combo then return end
  if not (ns.db and ns.db.combo and ns.db.combo.show) then combo:Hide(); lastCP = -1; return end
  local cp = ns.GetComboPoints()
  if ns.IsSecret(cp) then
    -- cant read it, can only display it. push it to the pips every tick and
    -- show the row while in combat (which is when secrets show up anyway)
    lastCP = -1
    for i = 1, COMBO_MAX do combo.pips[i]:SetValue(cp) end
    if InCombatLockdown() then combo:Show() else combo:Hide() end
    return
  end
  if ns.reticlePreview and cp == 0 then   -- settings preview: 3 sample points
    lastCP = -1
    for i = 1, COMBO_MAX do combo.pips[i]:SetValue(3) end
    combo:Show()
    return
  end
  if cp ~= lastCP then
    lastCP = cp
    for i = 1, COMBO_MAX do combo.pips[i]:SetValue(cp) end
  end
  if cp > 0 then combo:Show() else combo:Hide() end
end
ns.UpdateCombo = updateCombo

-- (the look-at label / tooltip lives in Look.lua)

-- ---------------------------------------------------------------------
-- The reconciliation loop
-- ---------------------------------------------------------------------
-- (3.1.0 dev builds turned the game's cursor centering on to aim ground
-- spells at the crosshair and to bring the cursor back on the reticle.
-- that centering is broken in the game since 10.2: a visible mini cursor
-- while locked, drift, camera jolts. both features are gone; this puts
-- back any values they changed.)
local function undoDevCentering()
  local db = ns.db
  if not db then return end
  if db.savedAimCentering ~= nil then
    pcall(ns.SetCVar, "CursorFreelookCentering", db.savedAimCentering)
    db.savedAimCentering = nil
  end
  if db.savedAimYPos ~= nil then
    pcall(ns.SetCVar, "CursorCenteredYPos", db.savedAimYPos)
    db.savedAimYPos = nil
  end
  if db.savedCursorYPos ~= nil then
    pcall(ns.SetCVar, "CursorCenteredYPos", db.savedCursorYPos)
    db.savedCursorYPos = nil
  end
  db.groundAim = nil
end
ns.UndoDevCentering = undoDevCentering

local warnedML = false
local function engage()
  if not IsMouselooking() then MouselookStart() end
  if ns.debug and not warnedML and not IsMouselooking() then
    warnedML = true
    ns.Log("cursor", "MouselookStart() was called but IsMouselooking() is still false")
  end
  updateReticle(true)
  ns.ApplyClickBindings()   -- Secure.lua (no-op in combat)
end

-- where the cursor shows up when the camera lets go, for /ctpi why
-- (fractions of the screen: 0,0 = bottom-left, 0.5,0.5 = center)
local function recordFreeCursor()
  local x, y = GetCursorPosition()
  local sc = UIParent:GetEffectiveScale()
  local w, h = UIParent:GetWidth(), UIParent:GetHeight()
  if x and w and w > 0 and h > 0 then
    ns.lastFreeCursor = { x = (x / sc) / w, y = (y / sc) / h }
  end
end
ns.RecordFreeCursor = recordFreeCursor

-- cursor when the camera lets go (db.cursorReturn):
--   "game"   leave the game's setting alone
--   "stay"   reappear where it was (CursorFreelookCentering 0)
-- (no "centered" option: the game's centering has been broken since 10.2,
-- see undoDevCentering above)
-- your own value is saved and put back on logout or when set to "game"
function ns.ApplyCursorReturn()
  local db = ns.db
  if not db then return end
  local mode = db.cursorReturn or "game"
  if mode == "game" then
    if db.savedCursorCentering ~= nil then
      pcall(ns.SetCVar, "CursorFreelookCentering", db.savedCursorCentering)
      db.savedCursorCentering = nil
    end
    return
  end
  if db.savedCursorCentering == nil then
    db.savedCursorCentering = ns.GetCVar("CursorFreelookCentering") or "0"
  end
  pcall(ns.SetCVar, "CursorFreelookCentering", 0)
end

local function disengage()
  if IsMouselooking() then
    MouselookStop()
    C_Timer.After(0, recordFreeCursor)
  end
  updateReticle(false)
  if ns.UpdateLook then ns.UpdateLook(false) end
  ns.RemoveClickBindings()  -- Secure.lua (no-op in combat)
end

local accum = 0
local driver = CreateFrame("Frame")
driver:SetScript("OnUpdate", function(self, elapsed)
  feedFrame(elapsed)        -- focus / minimize detection, every frame
  accum = accum + elapsed
  if accum < (ns.db and ns.db.throttle or 0.05) then return end
  accum = 0
  if not ns.db then return end
  local free, why = shouldFreeCursor()
  if free then
    if IsMouselooking() then disengage() end
  else
    if not IsMouselooking() then engage() end
  end
  local looking = IsMouselooking()
  if ns.TickClickAim then ns.TickClickAim() end      -- Secure.lua: left-click lock vs interact
  if ns.UpdateEnemyMacro then ns.UpdateEnemyMacro() end   -- context click (no-op in combat / if unchanged)
  if ns.TickRadial then ns.TickRadial() end               -- radial: don't pop while typing
  if ns.UpdateLook then ns.UpdateLook(looking) end   -- Look.lua
  if ns.UpdateHUD then ns.UpdateHUD(looking) end     -- HUD.lua
  updateCombo()           -- poll combo points (cheap; no event-name guessing)
end)

function ns.ForceReconcile() accum = 999 end

-- re-apply the mouse bindings to match current state (out of combat)
function ns.RefreshBindings()
  if InCombatLockdown() then return end
  if IsMouselooking() then ns.ApplyClickBindings() else ns.RemoveClickBindings() end
end

-- ---------------------------------------------------------------------
-- Soft-target: looking at a mob auto-targets it. Secure cvars -> SetCVar
-- only, never in combat. Wrapped in pcall in case a cvar is absent on a
-- given client build.
-- ---------------------------------------------------------------------
local function setCVarSafe(name, value)
  pcall(ns.SetCVar, name, value)
end

local softTargetPending = false

local function applySoftTarget()
  if InCombatLockdown() then
    softTargetPending = true   -- secure cvars cant be set in combat; do it on exit
    return
  end
  softTargetPending = false
  local db = ns.db

  -- enemy soft-target -> softenemy token (look to target a mob)
  if db.softTargetEnemy then
    setCVarSafe("SoftTargetEnemy", 3)        -- 0 off / 1 gamepad / 2 KBM / 3 always
    setCVarSafe("SoftTargetIconEnemy", 1)    -- reticle marker over the soft target
    setCVarSafe("SoftTargetNameplateEnemy", 1)
  else
    setCVarSafe("SoftTargetEnemy", 0)
    setCVarSafe("SoftTargetIconEnemy", 0)
    setCVarSafe("SoftTargetNameplateEnemy", 0)
  end

  -- friend soft-target -> softfriend token (look to heal an ally). independent
  -- of enemy on purpose: a healer can run friend-only. companion cvars are
  -- pcall-guarded since not every build exposes the friend icon/nameplate ones.
  if db.softTargetFriend then
    setCVarSafe("SoftTargetFriend", 3)
    setCVarSafe("SoftTargetIconFriend", 1)
  else
    setCVarSafe("SoftTargetFriend", 0)
    setCVarSafe("SoftTargetIconFriend", 0)
  end

  -- interact soft-target -> softinteract token (vendors / nodes / mailboxes).
  -- powers left-click interact, so this stays on by default even for healers.
  if db.softTargetInteract then
    setCVarSafe("SoftTargetInteract", 3)
    setCVarSafe("SoftTargetIconInteract", 1)
    setCVarSafe("SoftTargetIconGameObject", 1)   -- modern clients: icon on nodes / mailboxes
  else
    setCVarSafe("SoftTargetInteract", 0)
    setCVarSafe("SoftTargetIconInteract", 0)
    setCVarSafe("SoftTargetIconGameObject", 0)
  end
end
ns.ApplySoftTarget = applySoftTarget

-- ---------------------------------------------------------------------
-- SavedVariables + events
-- ---------------------------------------------------------------------
local DB_VERSION = 8

local defaults = {
  enabled      = true,
  throttle     = 0.05,
  extraBlock   = {},
  -- mouse buttons while mouselooking: INTERACTMOUSEOVER | MOVEFORWARD (hold
  -- to run) | TOGGLEAUTORUN (tap to run) | "" (nothing). see Secure.lua
  leftAction   = "INTERACTMOUSEOVER",
  leftStopsAutorun = true,         -- while autorunning, left-click stops it (Secure.lua)
  leftEnemy    = "interact",       -- left-click on enemies: interact | lock | lockattack
  rogueOpeners = true,
  hardLock     = true,             -- in combat, left-click sticks to your target; right-click unlocks
  comboLock    = "auto",           -- nothing under the reticle steals your target in combat: auto (rogue, cat form) | on | off
  unlockClicks = 2,                -- right-clicks in a row to unlock a locked target (1 or 2)
  tabLock      = false,            -- Tab: unlock while locked, else target what's under the reticle
  shiftLeft    = "",               -- Shift-click: "" (plain click + shift) | an action | UNLOCK | TARGET | RADIAL
  shiftRight   = "",               -- Shift-right-click: same choices
  rightAction  = "TOGGLEAUTORUN",
  softTargetEnemy    = true,       -- look-to-target a mob (softenemy)
  softTargetFriend   = false,      -- look-to-heal an ally (softfriend), opt-in
  softTargetInteract = true,       -- vendors / nodes / mailboxes (softinteract)
  unlockOnFocusLoss  = true,       -- free cursor when the window loses focus (heuristic)
  focusFpsThreshold  = 0,          -- 0 = auto-derive from maxfpsbk; else absolute FPS
  focusDwell         = 0.5,        -- seconds of background-speed frames before we call it focus-lost
  manageBackgroundFps = true,      -- set the background fps cap to 8 so focus loss is detectable
  reticlePing  = true,             -- ping keys ping what's under the reticle while the camera is locked
  idleUnlock   = 20,               -- free the cursor after this many seconds with no input (0 = off)
  cursorReturn = "game",           -- cursor when the camera lets go: game | stay
  lockKey            = "SHIFT-TAB", -- grab look-at mob as hard target ("" = unbound)
  focusKey           = "CTRL-TAB",  -- set focus to target/look-at ("" = unbound)
  clearFocusKey      = "",          -- clear focus ("" = unbound)
  interactKey        = "",          -- keyboard interact (loot / skin / talk), works in combat
  tooltip = {
    mode = "compact", -- "compact" (name + click hint) | "full" (game tooltip) | "off"
    fontSize  = 16,       -- compact label text size (hint is 85% of this)
    hintStyle = "icons",  -- "icons" | "iconsonly" | "text"
    backdrop  = true,     -- dark plate behind the compact label
    x = 0,            -- offset from screen center (label TOP anchors here)
    y = -24,
  },
  gcd = {
    show  = true,
    style = "arc",      -- "arc" (dotted arc, see HUD.lua) | "swipe" (round swipe on the reticle)
    side  = "opposite", -- arc side: "opposite" (of the resource arc) | left | right | below | above
    track = true,       -- arc: keep the empty track visible in combat
    cast  = true,       -- arc: show your casts (fill, gold) and channels (drain, teal)
    size  = 28,         -- swipe size
    alpha = 0.30,       -- swipe opacity
  },
  power = {
    show     = true,  -- dotted resource arc (energy / rage / mana)
    side     = "left", -- "left" | "right" | "below" | "above"
    radius   = 34,
    span     = 110,   -- degrees of arc
    dot      = 4,
    hideIdle = true,  -- hide out of combat when full (or empty, for rage etc)
  },
  dialog = {
    keys = true,      -- quest / gossip by keyboard, camera stays locked (Dialog.lua)
  },
  radial = {
    enabled = true,   -- hold the modifier for a ring of spells (Radial.lua)
    mod     = "shift", -- "shift" | "ctrl" | "alt"
    hideCursor = true, -- hide the cursor while a ring is open (the pointer is the cursor)
    radius  = 170,
    size    = 44,
  },
  minimap = {
    show  = true,     -- minimap button (quick toggles / settings)
    angle = 215,      -- degrees around the minimap edge
  },
  hud = {
    x = 0,            -- offset of the arcs + combo ring from the reticle
    y = 0,
    gap = 9,          -- spacing between stacked rings (GCD / resource / combo)
  },
  camera = {
    mode   = "off",   -- "off" | "always" | "cursor" | "target"  (see Camera.lua)
    offset = 1.2,     -- shoulder offset; negative = other shoulder
  },
  combo = {
    show   = true,    -- rogue/druid combo-point pips at the reticle
    layout = "ring",  -- "ring" (inside the resource arc) | "row" (above the reticle)
  },
  reticle = {
    show  = true,
    shape = "dot",   -- "dot" | "cross" | "ticks"
    size  = 6,
    r = 1, g = 1, b = 1,
    alpha = 0.35,
    x = 0, y = 0,    -- offset from screen center
  },
  dbVersion = DB_VERSION,
}

local function copyDefaults(dst, src)
  for k, v in pairs(src) do
    if type(v) == "table" then
      dst[k] = dst[k] or {}
      copyDefaults(dst[k], v)
    elseif dst[k] == nil then
      dst[k] = v
    end
  end
end

local ev = CreateFrame("Frame")
local handlers = {}

function handlers:ADDON_LOADED(_, name)
  if name ~= addonName then return end
  ev:UnregisterEvent("ADDON_LOADED")
  CTPIDB = CTPIDB or {}

  -- migrate pre-1.0 (FreeLook) configs: drop the old flat crosshair* keys and
  -- adopt the structured reticle table. only runs once.
  if (CTPIDB.dbVersion or 0) < 5 then
    CTPIDB.crosshair, CTPIDB.crosshairScale, CTPIDB.crosshairColor = nil, nil, nil
    CTPIDB.standardMove, CTPIDB.pickpocket, CTPIDB.combatMacro = nil, nil, nil
    CTPIDB.reticle = nil   -- rebuild from defaults below
    CTPIDB.dbVersion = DB_VERSION
  end

  -- v5 -> v6: the single softTarget flag split into enemy / friend / interact.
  -- carry the old value onto enemy + interact; friend starts off (opt-in).
  if (CTPIDB.dbVersion or 0) < 6 then
    if CTPIDB.softTarget ~= nil then
      CTPIDB.softTargetEnemy    = CTPIDB.softTarget
      CTPIDB.softTargetInteract = CTPIDB.softTarget
      CTPIDB.softTarget = nil
    end
    CTPIDB.dbVersion = DB_VERSION
  end

  -- v6 -> v7: tooltip.show (bool) became tooltip.mode
  if (CTPIDB.dbVersion or 0) < 7 then
    if type(CTPIDB.tooltip) == "table" and CTPIDB.tooltip.show ~= nil then
      if CTPIDB.tooltip.show == false then CTPIDB.tooltip.mode = "off" end
      CTPIDB.tooltip.show = nil
    end
    CTPIDB.dbVersion = DB_VERSION
  end

  -- v7 -> v8: interactLeft (bool) became leftAction
  if (CTPIDB.dbVersion or 0) < 8 then
    if CTPIDB.interactLeft == false then CTPIDB.leftAction = "" end
    CTPIDB.interactLeft = nil
    CTPIDB.dbVersion = DB_VERSION
  end

  -- the experimental "NATIVE" left-click was removed (the game doesnt
  -- interact on tap while mouselooking, so it only ever ran). same behavior:
  if CTPIDB.leftAction == "NATIVE" then CTPIDB.leftAction = "MOVEFORWARD" end

  if not CTPIDB.radialV2 then   -- the ring got bigger: old default -> new default
    if type(CTPIDB.radial) == "table" and CTPIDB.radial.radius == 110 then CTPIDB.radial.radius = nil end
    CTPIDB.radialV2 = true
  end
  if not CTPIDB.focusDwellV2 then
    if (CTPIDB.focusDwell or 0) >= 1 then CTPIDB.focusDwell = nil end
    CTPIDB.focusDwellV2 = true
  end

  copyDefaults(CTPIDB, defaults)
  CTPIDB.cmdFrees = nil   -- 3.1.0 dev setting, removed
  -- the centered cursor modes rode on the game's broken centering
  if CTPIDB.cursorReturn == "center" or CTPIDB.cursorReturn == "reticle" then
    CTPIDB.cursorReturn = "stay"
  end
  -- dev builds labeled clear-target "Unlock"; it was meant to free the cursor
  if not CTPIDB.shiftUnlockV2 then
    CTPIDB.shiftUnlockV2 = true
    if CTPIDB.shiftLeft == "UNLOCK" then CTPIDB.shiftLeft = "FREECURSOR" end
    if CTPIDB.shiftRight == "UNLOCK" then CTPIDB.shiftRight = "FREECURSOR" end
  end
  ns.db = CTPIDB
end

function handlers:PLAYER_LOGIN()
  -- 3.0.0's setup turned off the game's Interact on Left Click, which is
  -- what left-click does when CTPI is toggled off. put it back once.
  if (ns.db.setupVersion or 0) >= 3 and not ns.db.fixedInteractOnLeftClick then
    ns.db.fixedInteractOnLeftClick = true
    if ns.GetCVar("interactOnLeftClick") == "0" and ns.db.leftAction ~= "NATIVE" then
      pcall(ns.SetCVar, "interactOnLeftClick", 1)
    end
  end
  applySoftTarget()
  ns.ApplyBackgroundCap()
  undoDevCentering()
  ns.ApplyCursorReturn()
  buildReticleFrame()
  buildComboFrame()
  if ns.BuildHUD then ns.BuildHUD() end
  if ns.BuildLook then ns.BuildLook() end
  refreshReticle()
  updateCombo()
  if ns.BuildOptionsCategory then ns.BuildOptionsCategory() end
  if ns.ApplyToolBindings then ns.ApplyToolBindings() end
  ns.ForceReconcile()
  print("|cFFc8a25eCTPI|r loaded. |cFFFFFF00/ctpi|r for settings. Master is "
        .. (ns.db.enabled and "|cFF00FF00on|r" or "|cFFFF0000off|r") .. ".")
end

-- when we leave combat, re-sync override bindings, and apply any soft-target
-- toggle that was deferred because secure cvars cant be set in combat
function handlers:PLAYER_REGEN_ENABLED()
  ns.RefreshBindings()
  if ns.ApplyToolBindings then ns.ApplyToolBindings() end
  if softTargetPending then applySoftTarget() end
end


-- loading screens tank FPS too, which would false-trigger the focus heuristic.
-- bracket them out. LOADING_SCREEN_* may not exist on every build, so they're
-- registered defensively; PLAYER_ENTERING_WORLD is the reliable backstop.
-- if the client refuses one of our calls, say so instead of failing silently
local function reportBlocked(event, who, fn)
  if who == addonName then
    print("|cFFc8a25eCTPI|r |cFFFF4444" .. event .. "|r: " .. tostring(fn))
  end
end
function handlers:ADDON_ACTION_BLOCKED(e, who, fn)   reportBlocked(e, who, fn) end
function handlers:ADDON_ACTION_FORBIDDEN(e, who, fn) reportBlocked(e, who, fn) end

-- put the player's own background fps cap back (re-applied next login)
function handlers:PLAYER_LOGOUT()
  ns.RestoreBackgroundCap()
  local db = ns.db
  undoDevCentering()
  if db and db.savedCursorCentering ~= nil then   -- put your own value back
    pcall(ns.SetCVar, "CursorFreelookCentering", db.savedCursorCentering)
    db.savedCursorCentering = nil
  end
end

-- casting from a keybind while standing still is input too
function handlers:UNIT_SPELLCAST_SENT(_, unit) if unit == "player" then ns.NoteActivity() end end

function handlers:LOADING_SCREEN_ENABLED()  ns.SetLoadingScreen(true)  end
function handlers:LOADING_SCREEN_DISABLED() ns.SetLoadingScreen(false); ns.SuppressFocusFor(3) end
function handlers:PLAYER_ENTERING_WORLD()   ns.SetLoadingScreen(false); ns.SuppressFocusFor(3) end

ev:SetScript("OnEvent", function(self, event, ...)
  if handlers[event] then handlers[event](handlers, event, ...) end
end)
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("UNIT_SPELLCAST_SENT")
ev:RegisterEvent("PLAYER_REGEN_ENABLED")
ev:RegisterEvent("PLAYER_ENTERING_WORLD")
ev:RegisterEvent("PLAYER_LOGOUT")
pcall(ev.RegisterEvent, ev, "ADDON_ACTION_BLOCKED")
pcall(ev.RegisterEvent, ev, "ADDON_ACTION_FORBIDDEN")
pcall(ev.RegisterEvent, ev, "LOADING_SCREEN_ENABLED")
pcall(ev.RegisterEvent, ev, "LOADING_SCREEN_DISABLED")

-- ---------------------------------------------------------------------
-- Slash commands. Most tuning lives in the /ctpi panel; these are the
-- quick toggles and power-user bits.
-- ---------------------------------------------------------------------
local function p(msg) print("|cFFc8a25eCTPI|r: " .. msg) end

SLASH_CTPI1 = "/ctpi"
SlashCmdList["CTPI"] = function(msg)
  local db = ns.db
  local cmd, rest = msg:match("^(%S*)%s*(.-)$")
  cmd = (cmd or ""):lower()

  if cmd == "" or cmd == "config" or cmd == "options" then
    if ns.ToggleConfig then ns.ToggleConfig() end

  elseif cmd == "toggle" then
    db.enabled = not db.enabled
    ns.ForceReconcile()
    ns.ApplyBackgroundCap()
    if ns.ApplyFreelookCentering then ns.ApplyFreelookCentering() end
    if ns.RebuildRadial then ns.RebuildRadial() end
    if ns.RefreshDialogKeys then ns.RefreshDialogKeys() end
    if ns.UpdateShoulder then ns.UpdateShoulder() end
    p("master " .. (db.enabled and "|cFF00FF00on|r" or "|cFFFF0000off|r"))

  elseif cmd == "run" then
    if InCombatLockdown() then p("cant change this in combat"); return end
    db.rightAction = (rest:lower() == "hold") and "MOVEFORWARD" or "TOGGLEAUTORUN"
    ns.RefreshBindings()
    p("right-click run = |cFFFFFF00" ..
      (db.rightAction == "MOVEFORWARD" and "hold" or "autorun (tap)") .. "|r")

  elseif cmd == "left" or cmd == "right" then
    if InCombatLockdown() then p("cant change this in combat"); return end
    local map = { interact = "INTERACTMOUSEOVER", run = "MOVEFORWARD", hold = "MOVEFORWARD",
                  autorun = "TOGGLEAUTORUN", none = "" }
    local key = rest:lower()
    local v = map[key]
    if v == nil then
      p("usage: /ctpi " .. cmd .. " <interact|run|autorun|none>")
      return
    end
    db[cmd .. "Action"] = v
    ns.RefreshBindings()
    if ns.ApplyNativeClick then ns.ApplyNativeClick() end   -- also when mouselook is off right now
    p(cmd .. "-click = |cFFFFFF00" .. key .. "|r")

  elseif cmd == "leftenemy" then
    if InCombatLockdown() then p("cant change this in combat"); return end
    local v = rest:lower()
    if v ~= "interact" and v ~= "lock" and v ~= "lockattack" then
      p("usage: /ctpi leftenemy <interact|lock|lockattack>"); return
    end
    db.leftEnemy = v
    if ns.UpdateEnemyMacro then ns.UpdateEnemyMacro() end
    ns.RefreshBindings()
    p("left-click on enemies = |cFFFFFF00" .. v .. "|r")

  elseif cmd == "softenemy" or cmd == "softtarget" then
    db.softTargetEnemy = not db.softTargetEnemy
    applySoftTarget()
    p("soft-target enemies " .. (db.softTargetEnemy and "on" or "off"))

  elseif cmd == "softfriend" then
    db.softTargetFriend = not db.softTargetFriend
    applySoftTarget()
    p("soft-target friendlies (look to heal) " .. (db.softTargetFriend and "on" or "off"))

  elseif cmd == "softinteract" then
    db.softTargetInteract = not db.softTargetInteract
    applySoftTarget()
    p("soft-target interact " .. (db.softTargetInteract and "on" or "off"))

  elseif cmd == "focusunlock" then
    db.unlockOnFocusLoss = not db.unlockOnFocusLoss
    ns.ApplyBackgroundCap()
    ns.ForceReconcile()
    p("unlock cursor on focus loss " .. (db.unlockOnFocusLoss and "on" or "off")
      .. " |cFF888888(windowed/borderless only, ~" .. tostring(db.focusDwell or 0.5) .. "s lag)|r")

  elseif cmd == "ping" then
    if InCombatLockdown() then p("can't change that in combat"); return end
    db.reticlePing = not (db.reticlePing ~= false)
    ns.RefreshBindings()
    p("ping what you look at (camera locked): " .. (db.reticlePing and "on" or "off"))

  elseif cmd == "idle" then
    local n = tonumber(rest)
    if n and n >= 0 then
      db.idleUnlock = n
      p("free the cursor after " .. (n == 0 and "never (off)" or (n .. "s with no input")))
    else
      p("usage: /ctpi idle <seconds>  (0 = off, now " .. tostring(db.idleUnlock or 0) .. ")")
    end

  elseif cmd == "focusfps" and rest ~= "" then
    local n = tonumber(rest)
    if n and n >= 0 then
      db.focusFpsThreshold = n
      p("focus FPS threshold = |cFFFFFF00" .. (n == 0 and "auto (from maxfpsbk)" or tostring(n)) .. "|r")
    else
      p("usage: /ctpi focusfps <number>  (0 = auto)")
    end

  elseif cmd == "lockkey" or cmd == "focuskey" or cmd == "clearfocuskey" or cmd == "interactkey" then
    if InCombatLockdown() then p("cant change keybinds in combat"); return end
    local field = (cmd == "lockkey" and "lockKey")
      or (cmd == "focuskey" and "focusKey")
      or (cmd == "interactkey" and "interactKey") or "clearFocusKey"
    local key = rest:upper():gsub("%s+", "")
    if key == "NONE" or key == "OFF" then key = "" end
    db[field] = key
    if ns.ApplyToolBindings then ns.ApplyToolBindings() end
    p(cmd .. " = |cFFFFFF00" .. (key == "" and "(unbound)" or key) .. "|r")

  elseif cmd == "shoulder" or cmd == "camera" then
    local order = { "off", "always", "cursor", "target" }
    local want = rest:lower()
    if want == "" then   -- cycle
      local idx = 1
      for k, v in ipairs(order) do if v == db.camera.mode then idx = k end end
      want = order[idx % #order + 1]
    end
    local valid = false
    for _, v in ipairs(order) do if v == want then valid = true end end
    if not valid then p("usage: /ctpi shoulder [off|always|cursor|target]"); return end
    db.camera.mode = want
    if ns.UpdateShoulder then ns.UpdateShoulder() end
    p("shoulder camera = |cFFFFFF00" .. want .. "|r")

  elseif cmd == "dialogkeys" or cmd == "questkeys" then
    db.dialog.keys = not db.dialog.keys
    if ns.RefreshDialogKeys then ns.RefreshDialogKeys() end
    p("quest / gossip keys " .. (db.dialog.keys and "on" or "off"))

  elseif cmd == "tab" then
    if InCombatLockdown() then p("can't change that in combat"); return end
    db.tabLock = not db.tabLock
    if db.tabLock and ns.ResetTabKeys then ns.ResetTabKeys() end
    ns.RefreshBindings()
    p("Tab lock / unlock " .. (db.tabLock and "on" or "off"))

  elseif cmd == "reticle" then
    if rest:lower() == "undo" then
      if ns.RestoreReticleSpells then ns.RestoreReticleSpells() end
    else
      if ns.PlaceReticleMacros then ns.PlaceReticleMacros() end
    end

  elseif cmd == "radial" then
    db.radial.enabled = not db.radial.enabled
    if ns.ApplyFreelookCentering then ns.ApplyFreelookCentering() end
    if ns.RebuildRadial then ns.RebuildRadial() end
    p("radial menu " .. (db.radial.enabled and "on" or "off")
      .. (InCombatLockdown() and " |cFF888888(applies after combat)|r" or ""))

  elseif cmd == "cursor" then
    local v = rest:lower()
    if v ~= "game" and v ~= "stay" then
      p("usage: /ctpi cursor <game|stay>  (now: " .. tostring(db.cursorReturn or "game") .. ")"); return
    end
    db.cursorReturn = v
    ns.ApplyCursorReturn()
    p("cursor when the camera lets go: |cFFFFFF00" .. v .. "|r")

  elseif cmd == "setup" then
    if ns.OpenSetup then ns.OpenSetup() end

  elseif cmd == "menu" or cmd == "quick" then
    if ns.ToggleQuickMenu then ns.ToggleQuickMenu() end

  elseif cmd == "minimap" then
    db.minimap.show = not db.minimap.show
    if ns.UpdateMinimapButton then ns.UpdateMinimapButton() end
    p("minimap button " .. (db.minimap.show and "shown" or "hidden"))

  elseif cmd == "debug" then
    if ns.ToggleDebugWindow then ns.ToggleDebugWindow() end

  elseif cmd == "why" then
    -- deferred: while the slash runs, the chat box is still active, which
    -- would always read as "typing"
    C_Timer.After(0.6, function()
      local free, why = shouldFreeCursor()
      p("enabled=" .. tostring(db.enabled) .. "  mouselooking=" .. tostring(IsMouselooking()))
      p("cursor should be free? " .. (free and ("|cFFFF8800yes|r -> " .. why)
        or "|cFF00FF00no|r (should be mouselooking)"))
      p("left-click on enemies: " .. tostring(db.leftEnemy) .. "; in-combat click switching (loot / unlock / heal): "
        .. (ns.secureAimOK and "|cFF00FF00working|r" or "|cFFFF8800unavailable on this client (fallback)|r"))
      if ns.ComboLockSpec then
        local on, form = ns.ComboLockSpec()
        p("combo lock (" .. tostring(db.comboLock or "auto") .. "): "
          .. (on and ("|cFF00FF00active|r" .. (form and (" in form " .. form) or "")) or "off")
          .. ", unlock takes " .. tostring(db.unlockClicks or 2) .. " right-click(s)"
          .. ", aim driver state: " .. tostring(CTPIAimHeader and CTPIAimHeader:GetAttribute("state-aim")))
      end
      local _, cls = UnitClass("player")
      local st, how = ns.PlayerStealthed()
      p("class " .. tostring(cls) .. ", stealthed: " .. tostring(st) .. " (" .. how .. ")"
        .. ", form/stance: " .. tostring(GetShapeshiftForm and GetShapeshiftForm()))
      if ns.EnemyMacroText and ns.EnemyMacroText() then
        p("enemy click macro: |cFFAAAAAA" .. ns.EnemyMacroText():gsub("\n", " || ") .. "|r")
      end
      -- cursor diagnostics: where it reappeared, and the game's centering cvars
      local lf = ns.lastFreeCursor
      p("last time the cursor was freed it appeared at " .. (lf and string.format(
        "%d%% across, %d%% up", lf.x * 100 + 0.5, lf.y * 100 + 0.5) or "(not yet)")
        .. "; cursor return mode: " .. tostring(db.cursorReturn or "game"))
      local cv = {}
      for _, name in ipairs({ "CursorFreelookCentering", "CursorCenteredYPos", "CursorStickyCentering",
                              "CursorCenteredEmulation" }) do
        local v = ns.GetCVar(name)
        local d
        if C_CVar and C_CVar.GetCVarDefault then d = C_CVar.GetCVarDefault(name) end
        cv[#cv + 1] = name .. "=" .. tostring(v) .. (d and (" (default " .. tostring(d) .. ")") or "")
      end
      p("|cFFAAAAAA" .. table.concat(cv, ", ") .. "|r")
      local kf = GetCurrentKeyBoardFocus and GetCurrentKeyBoardFocus()
      if kf then p("keyboard focus: " .. tostring(kf.GetName and kf:GetName() or "unnamed frame")) end
      p(string.format("fps %.0f, focus-loss threshold %.0f (background cap %s%s), cursor info: %s",
        GetFramerate() or 0, ns.FocusThreshold() or 0, tostring(ns.GetCVar("maxFPSBk")),
        (ns.GetCVar("useMaxFPSBk") == "0") and ", off" or "",
        tostring((GetCursorInfo and GetCursorInfo()) or "none")))
      if not free and not IsMouselooking() then
        MouselookStart()
        C_Timer.After(0.2, function()
          p("after a manual MouselookStart(): mouselooking=" .. tostring(IsMouselooking()))
        end)
      end
    end)

  elseif cmd == "block" and rest ~= "" then
    db.extraBlock[rest] = true
    p("will free cursor while |cFFFFFF00" .. rest .. "|r is open")

  elseif cmd == "unblock" and rest ~= "" then
    db.extraBlock[rest] = nil
    p("removed |cFFFFFF00" .. rest .. "|r from block list")

  elseif cmd == "reset" then
    if InCombatLockdown() then p("cant reset in combat"); return end
    ns.RestoreBackgroundCap()   -- before the wipe forgets your original value
    wipe(db)
    copyDefaults(db, defaults)
    ns.ApplyBackgroundCap()
    applySoftTarget()
    refreshReticle()
    ns.RefreshBindings()
    ns.ForceReconcile()
    if ns.UpdateShoulder then ns.UpdateShoulder() end
    p("reset to defaults")

  else
    p("|cFFFFFF00/ctpi|r opens settings. also: setup, menu (quick toggles), radial, minimap, toggle, left/right <interact|run|autorun|none>, "
      .. "softenemy, softfriend, softinteract, focusunlock, "
      .. "lockkey/focuskey/clearfocuskey/interactkey <BIND|none>, shoulder [off|always|cursor|target], "
      .. "block/unblock <Frame>, why, debug, reset")
  end
end

-- ---------------------------------------------------------------------
-- Globals for Bindings.xml (it runs in global scope, no access to ns)
-- ---------------------------------------------------------------------
function CTPI_ToggleMaster()
  SlashCmdList["CTPI"]("toggle")
end

function CTPI_ToggleFreeCursor()
  ns.freeCursorHeld = not ns.freeCursorHeld
  ns.ForceReconcile()
  if ns.UpdateShoulder then ns.UpdateShoulder() end   -- "cursor" shoulder mode follows this
end
