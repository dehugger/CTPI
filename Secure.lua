local addonName, ns = ...

-- =====================================================================
-- CTPI / Secure.lua
-- Mouse-button bindings while mouselook is engaged. Mostly NATIVE action
-- bindings (SetOverrideBinding); the left-click-on-enemies option points
-- BUTTON1 at a secure macro button instead (SetOverrideBindingClick).
--
-- PERFORMANCE: every binding change fires UPDATE_BINDINGS, which makes the
-- default UI redraw the hotkey text on every action button. So bindings are
-- applied as a diff (only keys whose action actually changed are touched)
-- and never cleared + re-set wholesale.
--
--   LEFT  (BUTTON1) -> db.leftAction   (default INTERACTMOUSEOVER)
--   RIGHT (BUTTON2) -> db.rightAction  (default TOGGLEAUTORUN)
--   each one of:
--     INTERACTMOUSEOVER  interact with whatever the reticle is over
--                        (attack / npc / vendor / mailbox / corpse / node)
--     MOVEFORWARD        hold to run
--     TOGGLEAUTORUN      tap to run / tap to stop
--     ""                 nothing (game default for that button)
--     "NATIVE"           (left only, experimental) leave BUTTON1 unbound and
--                        turn on the game's own interactOnLeftClick, so the
--                        game handles it: tap interacts, hold runs (the
--                        game treats left-held-while-mouselooking as move)
--   one action per button: movement and interact are protected, so an
--   addon cant split a tap from a hold on the same button.
--
-- Both are bound only while mouselooking; cleared when the cursor frees
-- (dialog / panel) so normal UI clicking works.
--
-- HARD RULE: SetOverrideBinding* is out-of-combat only. Guarded by
-- InCombatLockdown(); re-synced on PLAYER_REGEN_ENABLED (Core.lua).
-- =====================================================================

local owner = CreateFrame("Frame", "CTPIBindingOwner", UIParent)
ns.secureOwner = owner

-- diff-based override bindings. bound[key] = "A:<ACTION>" | "C:<button>" | nil
local function makeBinder(ownerFrame)
  local bound = {}
  return function(key, kind, value)
    local desc = kind and (kind .. ":" .. value) or nil
    if bound[key] == desc then return end
    if not desc then
      SetOverrideBinding(ownerFrame, true, key, nil)
    elseif kind == "C" then
      SetOverrideBindingClick(ownerFrame, true, key, value)
    else
      SetOverrideBinding(ownerFrame, true, key, value)
    end
    bound[key] = desc
  end
end
local setClick = makeBinder(owner)

local CLICK_ACTIONS = { INTERACTMOUSEOVER = true, MOVEFORWARD = true, TOGGLEAUTORUN = true,
                        FLIPCAMERAYAW = true }

-- Shift-click / Shift-right-click (db.shiftLeft / db.shiftRight). "" leaves
-- them alone: the game falls back to the plain click with Shift held, which
-- is what [mod:shift] macros (rogue Sap / Garrote) rely on.
local SHIFT_KEYS = { shiftLeft = "SHIFT-BUTTON1", shiftRight = "SHIFT-BUTTON2" }
local SHIFT_TARGETS = {
  INTERACTMOUSEOVER = { "A", "INTERACTMOUSEOVER" },
  MOVEFORWARD       = { "A", "MOVEFORWARD" },
  TOGGLEAUTORUN     = { "A", "TOGGLEAUTORUN" },
  FLIPCAMERAYAW     = { "A", "FLIPCAMERAYAW" },             -- the game's Flip Camera
  UNLOCK            = { "C", "CTPITabUnlockButton" },   -- one-press /cleartarget ("Clear target")
  FREECURSOR        = { "A", "CTPI_FREECURSOR" },       -- same as the free-cursor key
  TARGET            = { "C", "CTPITabLockButton" },     -- target what you look at
  RADIAL            = { "C", "CTPIRadialOpenButton" },  -- Radial.lua
}

-- the key that opens the radial by clicking, if one is set to "Radial"
function ns.RadialClickKey()
  local db = ns.db
  if not (db and db.radial and db.radial.enabled) then return nil end
  if db.shiftLeft == "RADIAL" then return "SHIFT-BUTTON1" end
  if db.shiftRight == "RADIAL" then return "SHIFT-BUTTON2" end
  return nil
end

-- "NATIVE" left-click leans on the game's interactOnLeftClick. turn it on
-- while that mode is picked, and put your old value back when it isnt.
-- out of combat only (called from the binding functions, which guard it).
local function applyNativeClick()
  local db = ns.db
  if not db then return end
  if db.leftAction == "NATIVE" then
    if db.savedInteractOnLeftClick == nil then
      db.savedInteractOnLeftClick = ns.GetCVar("interactOnLeftClick") or "0"
    end
    if ns.GetCVar("interactOnLeftClick") ~= "1" then pcall(ns.SetCVar, "interactOnLeftClick", 1) end
  elseif db.savedInteractOnLeftClick ~= nil then
    pcall(ns.SetCVar, "interactOnLeftClick", db.savedInteractOnLeftClick)
    db.savedInteractOnLeftClick = nil
  end
end
ns.ApplyNativeClick = applyNativeClick

-- ---------------------------------------------------------------------
-- Left-click on enemies (db.leftEnemy): "interact" | "lock" | "lockattack".
-- Only applies while left-click is Interact. When an enemy is under the
-- reticle, BUTTON1 is pointed at a secure macro button instead:
--   lock        /target the looked-at enemy (a hard target, so it stays put)
--   lockattack  same, then start attacking it (hunters: Auto Shot)
-- Bindings cant change in combat, so out of combat the swap follows what
-- you're looking at, and on entering combat left-click goes into enemy mode
-- for the whole fight (PLAYER_REGEN_DISABLED is the last moment to switch).
-- ---------------------------------------------------------------------
local enemyBtn = CreateFrame("Button", "CTPIEnemyClickButton", UIParent, "SecureActionButtonTemplate")
enemyBtn:RegisterForClicks("AnyUp", "AnyDown")
enemyBtn:SetAttribute("type", "macro")

-- hard lock (db.hardLock): in combat with a live hostile target, left-click
-- acts on that target without retargeting, and right-click unlocks
-- (clears the target, so the next left-click grabs what's under the reticle)
local lockedBtn = CreateFrame("Button", "CTPIEnemyLockedButton", UIParent, "SecureActionButtonTemplate")
lockedBtn:RegisterForClicks("AnyUp", "AnyDown")
lockedBtn:SetAttribute("type", "macro")
-- in-combat friendly click (healers): cast the class's friendSpell on the
-- friendly under the reticle (or the soft friend)
local friendBtn = CreateFrame("Button", "CTPIFriendClickButton", UIParent, "SecureActionButtonTemplate")
friendBtn:RegisterForClicks("AnyUp", "AnyDown")
friendBtn:SetAttribute("type", "macro")
local currentFriend

-- the friend-click spell when that option is on, else nil
function ns.FriendClickSpell()
  local cfg = ns.ClassConfig and ns.ClassConfig()
  if cfg and cfg.friendClick and cfg.friendSpell and cfg.friendSpell ~= "" then return cfg.friendSpell end
end

local unlockBtn = CreateFrame("Button", "CTPIUnlockButton", UIParent, "SecureActionButtonTemplate")
unlockBtn:RegisterForClicks("AnyUp", "AnyDown")
unlockBtn:SetAttribute("type", "macro")
unlockBtn:SetAttribute("macrotext", "/cleartarget")

-- Tab (db.tabLock): whatever key you have on "Target Nearest Enemy" becomes
--   locked on a target  -> unlock (clear it)
--   otherwise           -> target what's under the reticle, else the nearest enemy
-- bound by the aim header below, so it flips mid-combat with the lock
local tabLockBtn = CreateFrame("Button", "CTPITabLockButton", UIParent, "SecureActionButtonTemplate")
tabLockBtn:RegisterForClicks("AnyUp", "AnyDown")
tabLockBtn:SetAttribute("type", "macro")
tabLockBtn:SetAttribute("macrotext", "/target [@mouseover,harm,nodead] mouseover\n"
  .. "/targetenemy [@mouseover,noexists][@mouseover,noharm][@mouseover,dead]")
local tabUnlockBtn = CreateFrame("Button", "CTPITabUnlockButton", UIParent, "SecureActionButtonTemplate")
tabUnlockBtn:RegisterForClicks("AnyUp", "AnyDown")
tabUnlockBtn:SetAttribute("type", "macro")
tabUnlockBtn:SetAttribute("macrotext", "/cleartarget")

-- two-tap unlock: the first right-click only arms it, the second (with no
-- left-click in between) clears the target. a stray right-click in a group
-- fight shouldnt cost you your combo points. counted on the press only, and
-- the release follows whatever the press decided, so it works with either
-- key-down or key-up casting.
local UNLOCK_PRE = [[
  if not self:GetAttribute("ctpi-two") then return end
  if down then
    if self:GetAttribute("ctpi-armed") then
      self:SetAttribute("ctpi-armed", nil)
      self:SetAttribute("ctpi-fire", true)
      return
    end
    self:SetAttribute("ctpi-armed", true)
    self:SetAttribute("ctpi-fire", nil)
    return false
  end
  if self:GetAttribute("ctpi-fire") then
    self:SetAttribute("ctpi-fire", nil)
    return
  end
  return false
]]
-- any left-click on the locked target disarms it
local LOCKED_PRE = [[
  if down then
    local u = self:GetFrameRef("unlock")
    if u then u:SetAttribute("ctpi-armed", nil) end
  end
]]

-- ---------------------------------------------------------------------
-- Context-aware enemy click ("lock + attack" mode).
-- The enemy button's macro is rewritten out of combat whenever the
-- situation changes (cheap: only when the text actually differs). Out of
-- combat, addon code can look at anything: creature type, who you've
-- already pickpocketed, stealth. Shift is checked by the macro itself at
-- click time ([mod:shift]), so that part works everywhere.
--
--   everyone   lock the thing under the reticle, then auto attack
--              (never while stealthed, so a click can't break stealth)
--   hunter     lock, then Auto Shot
--   rogue      stealthed, out of combat (it hasn't noticed you):
--                humanoid you haven't robbed yet -> Pick Pocket, shift: Sap
--                anything else                   -> Ambush,      shift: Garrote
--              stealthed in combat (Vanish)      -> Ambush,      shift: Garrote
--              not stealthed                     -> lock + auto attack
-- In combat the macro can't be rewritten, so the combat version (set on
-- PLAYER_REGEN_DISABLED) uses [stealth] conditionals instead.
-- ---------------------------------------------------------------------
local SPELL = { PICKPOCKET = 921, SAP = 6770, AMBUSH = 8676, GARROTE = 703, AUTOSHOT = 75 }
local FALLBACK_NAME = { [921] = "Pick Pocket", [6770] = "Sap", [8676] = "Ambush",
                        [703] = "Garrote", [75] = "Auto Shot" }

local function spellName(id)
  local n = C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(id)
  if not n and GetSpellInfo then n = GetSpellInfo(id) end
  if not n or ns.IsSecret(n) then n = FALLBACK_NAME[id] end
  return n
end

-- GUIDs you've already pickpocketed (a mob can only be robbed once)
local picked, pickedCount = {}, 0
local function markPickedGUID(g)
  if not g or ns.IsSecret(g) or picked[g] then return end
  picked[g] = true
  pickedCount = pickedCount + 1
  if pickedCount > 500 then wipe(picked); pickedCount = 0 end   -- respawns get new GUIDs anyway
end

-- target what's exactly under the reticle first, then the soft enemy
local TARGET_LINE = "/target [@mouseover,harm,nodead] mouseover; [@softenemy,harm,nodead] softenemy"
-- rogues: Classic-style clients report stealth as stance 1, so check both
-- (the attack line itself lives in Profiles.lua: ns.AttackLine)
local ROGUE_STEALTH = "[stealth][stance:1]"

local function aimUnit()
  local mo = UnitExists("mouseover")
  if not ns.IsSecret(mo) and mo then
    local h, d = UnitCanAttack("player", "mouseover"), UnitIsDead("mouseover")
    if not ns.IsSecret(h) and h and not ns.IsSecret(d) and not d then return "mouseover" end
  end
  local se = UnitExists("softenemy")
  if not ns.IsSecret(se) and se then return "softenemy" end
end

local function isHumanoid(u)
  local name, id = UnitCreatureType(u)
  if ns.IsSecret(name) or ns.IsSecret(id) then return false end
  if type(id) == "number" then return id == 7 end
  return name == "Humanoid"
end

-- returns macrotext, hint ({ main = spellID|name, shift = spellID|name } or nil)
-- the per-class action part comes from Profiles.lua (ns.EnemyActionLines)
local function enemyPlan(forCombat)
  local db = ns.db
  if not db or db.leftEnemy ~= "lockattack" then return TARGET_LINE, nil end
  local class = ns.PlayerClass()
  local action, hint = ns.EnemyActionLines()
  if class == "ROGUE" and db.rogueOpeners then
    local opener = "/cast [stealth,mod:shift][stance:1,mod:shift] " .. spellName(SPELL.GARROTE)
      .. "; " .. ROGUE_STEALTH .. " " .. spellName(SPELL.AMBUSH)
    if not forCombat and ns.PlayerStealthed() and not InCombatLockdown() then
      local u = aimUnit()
      local g = u and UnitGUID(u)
      local robbed = g and not ns.IsSecret(g) and picked[g]
      if u and isHumanoid(u) and not robbed then
        local sap, pp = spellName(SPELL.SAP), spellName(SPELL.PICKPOCKET)
        return "/target [mod:shift,@mouseover,harm,nodead] mouseover; [mod:shift,@softenemy,harm,nodead] softenemy"
          .. "\n/cast [mod:shift] " .. sap
          .. "; [@mouseover,harm,nodead][@softenemy,harm,nodead] " .. pp,
          { main = SPELL.PICKPOCKET, shift = SPELL.SAP }
      end
      return TARGET_LINE .. "\n" .. opener, { main = SPELL.AMBUSH, shift = SPELL.GARROTE }
    end
    return TARGET_LINE .. "\n" .. opener .. "\n" .. action, hint
  end
  return TARGET_LINE .. "\n" .. action, hint
end

local lastClickGUID
enemyBtn:HookScript("OnClick", function()
  local u = aimUnit()
  local g = u and UnitGUID(u)
  if g and not ns.IsSecret(g) then lastClickGUID = g end
end)

local currentMacro, currentLocked, currentHint
-- forCombat: called on PLAYER_REGEN_DISABLED, the last chance to set it
function ns.UpdateEnemyMacro(forCombat)
  if InCombatLockdown() then return end
  local text, hint = enemyPlan(forCombat)
  currentHint = hint
  -- no secure aim header (fallback): hard lock = keep a live hostile target
  -- in combat instead of retargeting, via the macro itself
  local db = ns.db
  if forCombat and db and db.hardLock and not ns.secureAimOK then
    text = text:gsub("^/target ", "/target [@target,harm,nodead] target; ", 1)
  end
  if text ~= currentMacro then
    enemyBtn:SetAttribute("macrotext", text)
    currentMacro = text
  end
  local fs = ns.FriendClickSpell()
  local ftext = fs and ("/cast [@mouseover,help,nodead][@softfriend,help,nodead][] " .. fs) or "/stopmacro"
  if ftext ~= currentFriend then
    friendBtn:SetAttribute("macrotext", ftext)
    currentFriend = ftext
  end
  -- (plain "lock" / interact modes have no action line: the locked click
  -- just attacks the target you already have)
  local locked = text:match("^/target[^\n]*\n(.*)$") or ns.AttackLine()
  if locked ~= currentLocked then
    lockedBtn:SetAttribute("macrotext", locked)
    currentLocked = locked
  end
end

-- "locked" as the label should show it (the secure driver decides the real
-- thing; this mirrors its condition from addon code)
function ns.HardLocked()
  if ns.ComboLocked and ns.ComboLocked() then return true end
  local db = ns.db
  if not (db and db.hardLock and ns.EnemyClickMode() and InCombatLockdown()) then return false end
  local e, h, d = UnitExists("target"), UnitCanAttack("player", "target"), UnitIsDead("target")
  if ns.IsSecret(e) or ns.IsSecret(h) or ns.IsSecret(d) then return true end
  return (e and h and not d) and true or false
end

-- combo lock: in combat, with a live hostile target, nothing under the
-- reticle (another mob, a corpse, a party member) can take your target away.
-- combo points live on the target, so a retarget throws them out.
-- returns active, formIndex (druids: only in cat form)
function ns.ComboLockSpec()
  local db = ns.db
  local mode = db and db.comboLock or "auto"
  if mode == "off" then return false end
  if mode == "on" then return true end
  local class = ns.PlayerClass()
  if class == "ROGUE" then return true end
  if class == "DRUID" then
    local i = ns.FormIndex and ns.FormIndex("cat")
    if i then return true, i end
  end
  return false
end

local function liveHostileTarget()
  local e, h, d = UnitExists("target"), UnitCanAttack("player", "target"), UnitIsDead("target")
  if ns.IsSecret(e) or ns.IsSecret(h) or ns.IsSecret(d) then return true end
  return (e and h and not d) and true or false
end

-- addon-side mirror of the driver's "combo" state, for the label
function ns.ComboLocked()
  if not (ns.AimHeaderActive and ns.AimHeaderActive()) or not InCombatLockdown() then return false end
  local on, form = ns.ComboLockSpec()
  if not on then return false end
  if form then
    local cur = GetShapeshiftForm and GetShapeshiftForm()
    if ns.IsSecret(cur) or cur ~= form then return false end
  end
  return liveHostileTarget()
end

-- the first of two unlock right-clicks has landed
function ns.UnlockArmed()
  return unlockBtn:GetAttribute("ctpi-armed") and true or false
end

-- for the look-at label: what a click / shift-click on an enemy will cast
function ns.EnemyClickHint() return currentHint end
function ns.EnemyMacroText() return currentMacro end
function ns.SpellIcon(id)
  local t = C_Spell and C_Spell.GetSpellTexture and C_Spell.GetSpellTexture(id)
  if ns.IsSecret(t) then return nil end
  return t
end
ns.SpellName = spellName

-- ---------------------------------------------------------------------
-- What's under the reticle, for choosing what left-click does out of
-- combat. Keyed off "mouseover" first: under mouselook that's exactly the
-- unit at screen center, i.e. exactly what INTERACTMOUSEOVER will act on.
-- (the soft-target tokens reach a wide cone, so a live mob NEXT to a
-- corpse used to win and turn your loot click into a lock.)
--   "enemy"  a living hostile unit
--   "other"  something we know isnt that: a corpse, an npc, a player
--   "none"   nothing under the reticle; fall back to the soft targets
-- ---------------------------------------------------------------------
local function plain(v) return (not ns.IsSecret(v)) and v end

local function aimState()
  local mo = UnitExists("mouseover")
  if ns.IsSecret(mo) then return "none" end
  if mo then
    local dead = UnitIsDead("mouseover")
    if ns.IsSecret(dead) or dead then return "other" end   -- corpses: loot / skin
    local harm = UnitCanAttack("player", "mouseover")
    if ns.IsSecret(harm) then return "none" end
    return harm and "enemy" or "other"
  end
  if plain(UnitExists("softinteract")) then return "other" end   -- interactable wins
  if plain(UnitExists("softenemy")) then return "enemy" end
  return "none"
end

-- left-click's current aim out of combat. a known enemy flips to enemy mode
-- right away; a known non-enemy (corpse, npc) flips back right away; empty
-- space waits 0.15s first, so sweeping across a gap between two mobs doesnt
-- flip the binding twice.
local enemyUnder = false
local lastEnemyAt = 0

local function wantEnemy()
  local st = aimState()
  local now = GetTime()
  if st == "enemy" then lastEnemyAt = now; return true end
  if st == "other" then return false end
  return (now - lastEnemyAt) < 0.15
end

-- "lock" / "lockattack" when left-click is acting on enemies right now, else nil
function ns.EnemyClickMode()
  local db = ns.db
  if not db or db.leftAction ~= "INTERACTMOUSEOVER" or ns.autorunSwap then return nil end
  local m = db.leftEnemy or "interact"
  if m == "interact" then return nil end
  return m
end

-- ---------------------------------------------------------------------
-- Secure aim header: lets left-click switch between lock/attack and
-- interact (loot!) DURING combat.
-- Addon code can't change bindings in combat, but a secure state driver
-- can: the game itself re-evaluates the macro condition below (a few times
-- a second) and runs the restricted snippet, which re-points BUTTON1.
--   dead / friendly / neutral thing under the reticle -> INTERACTMOUSEOVER
--   live hostile under the reticle (or near it)         -> lock / attack button
--   nothing, in combat                                  -> lock / attack button
--   nothing, out of combat                              -> INTERACTMOUSEOVER
-- Forever's early builds had broken secure snippets, so this is probed at
-- login (ns.secureAimOK) and the insecure path below is the fallback.
-- ---------------------------------------------------------------------
local AIM_DRIVER = "[@mouseover,dead] interact; [combat,@mouseover,help] friend; [@mouseover,help] interact; "
  .. "[@mouseover,noharm,exists] interact; "
  .. "[combat,@target,harm,nodead] locked; "
  .. "[@mouseover,harm] enemy; "
  .. "[@softinteract,exists] interact; [@softenemy,harm,nodead] enemy; "
  .. "[combat] enemy; interact"
-- (the "locked" state only acts like it when hard lock is on; otherwise the
-- snippet treats it as "enemy")

local header = CreateFrame("Frame", "CTPIAimHeader", UIParent, "SecureHandlerStateTemplate")
header:SetAttribute("apply", [[
  local st = ...
  if self:GetAttribute("ctpi-off") then
    self:ClearBindings()
    return
  end
  local hard = self:GetAttribute("ctpi-hardlock")
  local combo = false
  if st == "combo" then st, combo = "locked", true end
  if st == "locked" and not hard and not combo then st = "enemy" end
  if (st == "enemy" or (st == "locked" and not combo)) and not self:GetAttribute("ctpi-enemy") then st = "interact" end
  if st ~= "locked" then
    local u = self:GetFrameRef("unlock")
    if u then u:SetAttribute("ctpi-armed", nil) end
  end
  if st == "friend" and not self:GetAttribute("ctpi-friend") then st = "interact" end
  -- BUTTON1
  if self:GetAttribute("ctpi-autorun") then
    self:SetBinding(true, "BUTTON1", "MOVEFORWARD")
  elseif st == "locked" then
    self:SetBindingClick(true, "BUTTON1", "CTPIEnemyLockedButton")
  elseif st == "enemy" then
    self:SetBindingClick(true, "BUTTON1", "CTPIEnemyClickButton")
  elseif st == "friend" then
    self:SetBindingClick(true, "BUTTON1", "CTPIFriendClickButton")
  else
    self:SetBinding(true, "BUTTON1", "INTERACTMOUSEOVER")
  end
  -- BUTTON2: unlock while hard-locked, else its normal action
  local right = self:GetAttribute("ctpi-right")
  if st == "locked" then
    self:SetBindingClick(true, "BUTTON2", "CTPIUnlockButton")
  elseif right then
    self:SetBinding(true, "BUTTON2", right)
  else
    self:ClearBinding("BUTTON2")
  end
  -- Tab: unlock while locked, else lock onto what you're looking at
  local tabBtn = (st == "locked") and "CTPITabUnlockButton" or "CTPITabLockButton"
  local t1, t2 = self:GetAttribute("ctpi-tab1"), self:GetAttribute("ctpi-tab2")
  if t1 then self:SetBindingClick(true, t1, tabBtn) end
  if t2 then self:SetBindingClick(true, t2, tabBtn) end
]])
header:SetAttribute("_onstate-aim", [[ self:RunAttribute("apply", newstate) ]])
SecureHandlerSetFrameRef(header, "unlock", unlockBtn)
SecureHandlerSetFrameRef(lockedBtn, "unlock", unlockBtn)
local unlockWrapped = false
local function wrapUnlock()
  if unlockWrapped or InCombatLockdown() then return end
  local ok1 = pcall(SecureHandlerWrapScript, unlockBtn, "OnClick", header, UNLOCK_PRE)
  local ok2 = pcall(SecureHandlerWrapScript, lockedBtn, "OnClick", header, LOCKED_PRE)
  unlockWrapped = ok1 and ok2
end

-- the driver, with the combo lock clause in front when it applies
local function aimDriver()
  local on, form = ns.ComboLockSpec()
  if not on then return AIM_DRIVER end
  return "[combat,@target,harm,nodead" .. (form and (",form:" .. form) or "") .. "] combo; " .. AIM_DRIVER
end

ns.secureAimOK = false
local driverOn, hOff, hAuto, hRight, hHard, hEnemy, hFriend = false, nil, nil, nil, nil, nil, nil
local driverText, hTab
-- the keys on "Target Nearest Enemy" (cached: once Tab is overridden the
-- lookup may stop finding it)
-- ---------------------------------------------------------------------
-- Pings while the camera is locked (db.reticlePing). The game's ping keys
-- aim at the mouse cursor, which is hidden and parked somewhere while the
-- camera is locked, so pings land in the wrong spot. While locked, CTPI
-- takes over the keys you have on the ping wheel and the direct pings and
-- sends /ping at what's under the reticle (the "mouseover" while locked),
-- then the soft target in front of you, then your target. Looking at
-- nothing pings nothing. /ping is a secure command, so it works in combat.
-- The keys go back to the game's own wheel whenever the cursor is free.
-- ---------------------------------------------------------------------
local PING_COMMANDS = {
  TOGGLEPINGLISTENER = { btn = "CTPIPingButton",        kind = "" },   -- contextual
  PINGATTACK         = { btn = "CTPIPingAttackButton",  kind = "1" },
  PINGWARNING        = { btn = "CTPIPingWarningButton", kind = "2" },
  PINGONMYWAY        = { btn = "CTPIPingOnMyWayButton", kind = "3" },
  PINGASSIST         = { btn = "CTPIPingAssistButton",  kind = "4" },
}
local PING_UNITS = { "mouseover", "softenemy", "softfriend", "softinteract", "target" }
for _, info in pairs(PING_COMMANDS) do
  local parts = {}
  for _, u in ipairs(PING_UNITS) do parts[#parts + 1] = "[@" .. u .. ",exists] " .. info.kind end
  local b = CreateFrame("Button", info.btn, UIParent, "SecureActionButtonTemplate")
  b:RegisterForClicks("AnyUp", "AnyDown")
  b:SetAttribute("type", "macro")
  b:SetAttribute("macrotext", "/ping " .. table.concat(parts, "; "))
end

-- key -> button for the ping keys CTPI has taken over. read from your own
-- bindings only while CTPI holds none of them (once overridden, the lookup
-- can stop finding them), and dropped every time the keys are given back.
local pingMap = nil
local function readPingKeys()
  local out = {}
  for cmd, info in pairs(PING_COMMANDS) do
    local k1, k2 = GetBindingKey(cmd)
    if k1 and k1 ~= "" then out[k1] = info.btn end
    if k2 and k2 ~= "" then out[k2] = info.btn end
  end
  return out
end
function ns.PingKeys() return pingMap end

local tabKeys = {}
local function refreshTabKeys()
  local k1, k2 = GetBindingKey("TARGETNEARESTENEMY")
  if k1 then tabKeys = { k1, k2 } end
end
function ns.ResetTabKeys() tabKeys = {} end
function ns.TabKeys()
  local db = ns.db
  if not (db and db.tabLock) then return nil end
  return tabKeys[1], tabKeys[2]
end

function ns.ProbeSecureAim()
  if InCombatLockdown() then return end
  header:SetAttribute("ctpi-probe", nil)
  local ok = pcall(SecureHandlerExecute, header, [[ self:SetAttribute("ctpi-probe", "ok") ]])
  ns.secureAimOK = (ok and header:GetAttribute("ctpi-probe") == "ok") and true or false
  if ns.debug then
    ns.Log("info", "secure aim (loot in combat): " .. (ns.secureAimOK and "working" or "unavailable, using fallback"))
  end
end

-- header mode = a lock/attack option or the friendly click is on, and the
-- secure path works
local function useHeader()
  local db = ns.db
  return ns.secureAimOK and db and db.leftAction == "INTERACTMOUSEOVER"
    and ((db.leftEnemy or "interact") ~= "interact" or ns.FriendClickSpell() ~= nil
         or (ns.ComboLockSpec()) or db.tabLock)
end
ns.AimHeaderActive = function() return useHeader() and driverOn end

local function headerSync(off, autorun)
  if InCombatLockdown() then return end
  local db = ns.db
  local fresh = false
  local want = aimDriver()
  if not driverOn or want ~= driverText then
    RegisterStateDriver(header, "aim", want); driverOn = true; driverText = want; fresh = true
  end
  wrapUnlock()
  local two = (db and (db.unlockClicks or 2) >= 2) and true or nil
  if unlockBtn:GetAttribute("ctpi-two") ~= two then
    unlockBtn:SetAttribute("ctpi-two", two)
    unlockBtn:SetAttribute("ctpi-armed", nil)
  end
  off, autorun = off and true or nil, autorun and true or nil
  local right = (db and CLICK_ACTIONS[db.rightAction]) and db.rightAction or nil
  local hard = (db and db.hardLock) and true or nil
  local enemy = (db and (db.leftEnemy or "interact") ~= "interact") and true or nil
  local friend = ns.FriendClickSpell() and true or nil
  if db and db.tabLock and not tabKeys[1] then refreshTabKeys() end
  local t1, t2 = nil, nil
  if db and db.tabLock then t1, t2 = tabKeys[1], tabKeys[2] end
  local tabSig = tostring(t1) .. "/" .. tostring(t2)
  if tabSig ~= hTab then
    -- keys changed: start from a clean slate so the old ones go back to native
    if hTab ~= nil then ClearOverrideBindings(header) end
    fresh = true
  end
  if fresh or off ~= hOff or autorun ~= hAuto or right ~= hRight or hard ~= hHard
     or enemy ~= hEnemy or friend ~= hFriend or tabSig ~= hTab then
    hOff, hAuto, hRight, hHard, hEnemy, hFriend, hTab = off, autorun, right, hard, enemy, friend, tabSig
    header:SetAttribute("ctpi-tab1", t1)
    header:SetAttribute("ctpi-tab2", t2)
    header:SetAttribute("ctpi-enemy", enemy)
    header:SetAttribute("ctpi-friend", friend)
    header:SetAttribute("ctpi-off", off)
    header:SetAttribute("ctpi-autorun", autorun)
    header:SetAttribute("ctpi-right", right)
    header:SetAttribute("ctpi-hardlock", hard)
    SecureHandlerExecute(header, [[ self:RunAttribute("apply", self:GetAttribute("state-aim")) ]])
  end
end

local function headerStop()
  if InCombatLockdown() or not driverOn then return end
  UnregisterStateDriver(header, "aim")
  driverText, hTab = nil, nil
  driverOn, hOff, hAuto, hRight, hHard, hEnemy, hFriend = false, nil, nil, nil, nil, nil, nil
  ClearOverrideBindings(header)
end

function ns.ApplyClickBindings()
  if InCombatLockdown() then return end
  applyNativeClick()
  local db = ns.db
  if not db then return end
  if useHeader() then
    setClick("BUTTON1", nil)                    -- the secure header owns BUTTON1
    headerSync(false, ns.autorunSwap)
  else
    headerStop()
  end
  if not ns.combatEnemyMode then enemyUnder = wantEnemy() end   -- always a fresh look
  local left = db.leftAction
  if ns.autorunSwap then left = "MOVEFORWARD" end   -- left-click cancels autorun (below)
  if useHeader() then
    -- handled above
  elseif ns.EnemyClickMode() and (ns.combatEnemyMode or enemyUnder) then
    setClick("BUTTON1", "C", "CTPIEnemyClickButton")
  elseif left and CLICK_ACTIONS[left] then
    setClick("BUTTON1", "A", left)
  else
    setClick("BUTTON1", nil)
  end
  if useHeader() then
    setClick("BUTTON2", nil)                    -- header owns BUTTON2 too (unlock)
  elseif CLICK_ACTIONS[db.rightAction] then
    setClick("BUTTON2", "A", db.rightAction)
  else
    setClick("BUTTON2", nil)
  end
  for path, key in pairs(SHIFT_KEYS) do
    local v = db[path]
    local t = SHIFT_TARGETS[v]
    if v == "RADIAL" and ns.RadialClickKey() ~= key then t = nil end   -- radial off, or the other one has it
    if t then setClick(key, t[1], t[2]) else setClick(key, nil) end
  end
  -- pings: what's under the reticle
  if db.enabled and db.reticlePing ~= false then
    pingMap = pingMap or readPingKeys()
    for key, btn in pairs(pingMap) do setClick(key, "C", btn) end
  elseif pingMap then
    for key in pairs(pingMap) do setClick(key, nil) end
    pingMap = nil
  end
end

-- polled from the reconcile loop (Core.lua) and on mouseover / soft-target
-- changes. with the diff binder this is free unless the aim actually changed.
-- never re-aims while the left button is held: swapping a binding mid-press
-- splits the press across two actions (down on one, up on the other).
function ns.TickClickAim()
  if not ns.EnemyClickMode() or InCombatLockdown() or ns.combatEnemyMode
     or not IsMouselooking() or useHeader() then return end
  local want = wantEnemy()
  if want == enemyUnder then return end
  if IsMouseButtonDown and IsMouseButtonDown("LeftButton") then return end   -- next tick
  ns.ApplyClickBindings()
end

-- what currently interacts ("click" / "right-click" / a key / nil), for the
-- look-at label's hint
function ns.InteractButtonLabel()
  local db = ns.db
  if not db then return nil end
  local leftInteracts = (db.leftAction == "INTERACTMOUSEOVER" or db.leftAction == "NATIVE")
    and not ns.autorunSwap and not (ns.combatEnemyMode and ns.EnemyClickMode() and not useHeader())
  if leftInteracts then return "click" end
  if db.rightAction == "INTERACTMOUSEOVER" then return "right-click" end
  if db.interactKey and db.interactKey ~= "" then return db.interactKey end
  return nil
end

function ns.RemoveClickBindings()
  if InCombatLockdown() then return end
  local db = ns.db
  setClick("BUTTON1", nil)
  setClick("BUTTON2", nil)
  -- a Shift-click set to Free cursor stays bound while YOU freed the cursor
  -- with it (or the free-cursor key), so a Shift-click in the world locks
  -- the camera again. freed for any other reason (away from the game, a
  -- window, a popup) it's unbound, so the click that brings you back can't
  -- flip the toggle.
  for path, key in pairs(SHIFT_KEYS) do
    if not (db and db.enabled and db[path] == "FREECURSOR" and ns.freeCursorHeld) then
      setClick(key, nil)
    end
  end
  if pingMap then                             -- the game's own ping wheel again
    for key in pairs(pingMap) do setClick(key, nil) end
    pingMap = nil
  end
  if driverOn then headerSync(true, false) end
end

-- =====================================================================
-- Target / focus tools. Keyboard-bound secure buttons -- they fire under
-- mouselook (unlike mouse-button clicks, which need the cursor mouselook
-- hides) and use static unit tokens only, so they're combat-legal. Bound on
-- a SEPARATE owner so they persist regardless of mouselook engage/disengage.
-- SetOverrideBindingClick is out-of-combat only; re-synced on regen (Core).
--   lock  -> /target [@softenemy]      grab the looked-at mob as hard target
--            (Sticky Targeting then holds it; Esc clears it natively)
--   focus -> /focus  [@target,harm][@softenemy]   harmful target, else look-at
--   clrf  -> /clearfocus
-- =====================================================================
local toolOwner = CreateFrame("Frame", "CTPIToolBindingOwner", UIParent)
local setTool = makeBinder(toolOwner)
local toolKeys = {}   -- key -> true for keys we've bound, so a rebind can drop old ones

local function secureMacroButton(name, macrotext)
  local b = CreateFrame("Button", name, UIParent, "SecureActionButtonTemplate")
  -- modern clients (Forever) only act on the half of a keybound click that
  -- matches the ActionButtonUseKeyDown cvar, so "AnyDown" alone can silently
  -- do nothing. register both halves; it still fires once per press.
  b:RegisterForClicks("AnyUp", "AnyDown")
  b:SetAttribute("type", "macro")
  b:SetAttribute("macrotext", macrotext)
  return b
end

-- only retargets when something hostile is actually under the reticle;
-- the old "/target [@softenemy]" could clear your target when it wasnt
secureMacroButton("CTPILockButton",       "/target [@softenemy,harm,nodead] softenemy")
secureMacroButton("CTPIFocusButton",      "/focus [@target,harm][@softenemy]")
secureMacroButton("CTPIClearFocusButton", "/clearfocus")

function ns.ApplyToolBindings()
  if InCombatLockdown() then return end
  local db = ns.db
  if not db then return end
  local want = {}
  if db.lockKey and db.lockKey ~= "" then want[db.lockKey] = "CTPILockButton" end
  if db.focusKey and db.focusKey ~= "" then want[db.focusKey] = "CTPIFocusButton" end
  if db.clearFocusKey and db.clearFocusKey ~= "" then want[db.clearFocusKey] = "CTPIClearFocusButton" end
  -- interact key: loot / skin / talk from the keyboard, including in combat
  -- when left-click is in lock mode. a native action, not a button click.
  if db.interactKey and db.interactKey ~= "" then want[db.interactKey] = "=INTERACTMOUSEOVER" end
  for key in pairs(toolKeys) do
    if not want[key] then setTool(key, nil); toolKeys[key] = nil end
  end
  for key, target in pairs(want) do
    if target:sub(1, 1) == "=" then setTool(key, "A", target:sub(2))
    else setTool(key, "C", target) end
    toolKeys[key] = true
  end
end

-- =====================================================================
-- Left-click cancels autorun.
-- Stopping autorun is a protected action, but pressing MOVEFORWARD does it
-- natively. So while you're autorunning (and left-click is Interact), the
-- left button is quietly rebound to MOVEFORWARD: a tap stops the autorun,
-- and once you've stopped moving it goes back to Interact.
--
-- Out of combat only: bindings can't change in combat, so on entering
-- combat (PLAYER_REGEN_DISABLED, the last moment it's allowed) left goes
-- back to Interact, and the swap resumes after combat if you're still
-- autorunning.
--
-- Autorun detection: hooks on the autorun functions the keybinds call,
-- plus a fallback for right-click autorun (started moving while the right
-- button is down), and "stopped moving" always clears it.
-- =====================================================================
local autoRunning = false

local function wantSwap()
  local db = ns.db
  return db and db.leftStopsAutorun and db.leftAction == "INTERACTMOUSEOVER"
    and autoRunning and not InCombatLockdown()
end

local function syncAutorunSwap()
  if InCombatLockdown() then return end
  local want = wantSwap() and true or false
  if want ~= (ns.autorunSwap and true or false) then
    ns.autorunSwap = want
    if ns.RefreshBindings then ns.RefreshBindings() end
  end
end
ns.SyncAutorunSwap = syncAutorunSwap

local function setAuto(v)
  autoRunning = v and true or false
  syncAutorunSwap()
end

if ToggleAutoRun then hooksecurefunc("ToggleAutoRun", function() setAuto(not autoRunning) end) end
if StartAutoRun  then hooksecurefunc("StartAutoRun",  function() setAuto(true)  end) end
if StopAutoRun   then hooksecurefunc("StopAutoRun",   function() setAuto(false) end) end

local aev = CreateFrame("Frame")
for _, e in ipairs({ "PLAYER_STARTED_MOVING", "PLAYER_STOPPED_MOVING",
                     "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED", "PLAYER_LOGIN",
                     "PLAYER_SOFT_ENEMY_CHANGED", "PLAYER_SOFT_INTERACT_CHANGED",
                     "UPDATE_MOUSEOVER_UNIT", "UNIT_SPELLCAST_SUCCEEDED", "UI_ERROR_MESSAGE" }) do
  pcall(aev.RegisterEvent, aev, e)
end
aev:SetScript("OnEvent", function(self, event, a1, a2, a3)
  if event == "UNIT_SPELLCAST_SUCCEEDED" then
    -- a1 = unit, a3 = spellID: remember who you've pickpocketed
    if a1 == "player" and not ns.IsSecret(a3) and a3 == SPELL.PICKPOCKET then markPickedGUID(lastClickGUID) end
  elseif event == "UI_ERROR_MESSAGE" then
    -- "no pockets to pick" also means this one's done
    if ERR_ALREADY_PICKPOCKETED and not ns.IsSecret(a2) and a2 == ERR_ALREADY_PICKPOCKETED then
      markPickedGUID(lastClickGUID)
    end
  elseif event == "PLAYER_STARTED_MOVING" then
    -- fallback if the hooks dont fire: right-click autorun just started
    local db = ns.db
    if db and db.rightAction == "TOGGLEAUTORUN" and IsMouseButtonDown
       and IsMouseButtonDown("RightButton") then
      setAuto(true)
    end
  elseif event == "PLAYER_STOPPED_MOVING" then
    setAuto(false)
  elseif event == "PLAYER_REGEN_DISABLED" then
    -- last moment bindings can change. left goes back to Interact (or enemy
    -- mode), and the click bindings are put in place even if the cursor is
    -- free right now: combat often starts with a loot window / bag / dialog
    -- open, and nothing can bind them again until combat ends. (clicks on UI
    -- windows still go to the windows; only world clicks use these.)
    ns.autorunSwap = false
    if ns.EnemyClickMode() then ns.combatEnemyMode = true end
    ns.UpdateEnemyMacro(true)   -- the in-combat version of the click
    if ns.db and ns.db.enabled then ns.ApplyClickBindings() end
  elseif event == "PLAYER_REGEN_ENABLED" then
    ns.combatEnemyMode = false
    if ns.UpdateEnemyMacro then ns.UpdateEnemyMacro() end
    if ns.RefreshBindings then ns.RefreshBindings() end
    syncAutorunSwap()
  elseif event == "PLAYER_LOGIN" then
    ns.ProbeSecureAim()
    ns.UpdateEnemyMacro()
  elseif event == "PLAYER_SOFT_ENEMY_CHANGED" or event == "PLAYER_SOFT_INTERACT_CHANGED"
      or event == "UPDATE_MOUSEOVER_UNIT" then
    ns.TickClickAim()   -- react right away instead of waiting for the next tick
  end
end)
