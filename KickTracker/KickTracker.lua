-- KickTracker.lua
-- Tracks interrupt ability usage and kick cooldowns for party members.
-- Compatible with WoW Midnight (12.1+) API restrictions.
--
-- Detection strategy (four layers, all feeding RecordKick):
--   1. UNIT_SPELLCAST_SUCCEEDED — reliable for the player/pet always; for
--      party members it's reliable outside Mythic+ and SECRET inside it
--      (see the secrets guard in the handler, which checks unit and
--      spellID separately since only one half may be secret).
--   2. Cooldown polling — C_Spell.GetSpellCooldown on the player's OWN known
--      interrupt spells. Own cooldown data is always readable, so this layer
--      keeps the player's own kicks (and their real, talented CD) accurate
--      even inside M+.
--   3. Group sync — each client broadcasts its own detected kicks (GUID +
--      spellID) over the addon message channel, with an INSTANCE_CHAT ->
--      PARTY -> per-member WHISPER fallback chain, so groupmates running
--      KickTracker get full, exact party coverage even inside M+.
--   4. Correlation (best-effort, for party members NOT running KickTracker) —
--      when aura data is readable, a secret party cast can be correlated with
--      a mob's UNIT_SPELLCAST_INTERRUPTED event. Patch 12.1 makes UNIT_AURA's
--      payload fully secret in restricted contexts, so correlation is disabled
--      there: without its aura/proc veto it would create false kick reports.
--      Rows populated by an allowed correlation show "~" until confirmed.

---------------------------------------------------------------------------
-- Constants
---------------------------------------------------------------------------
local ADDON_NAME  = "KickTracker"
local MSG_PREFIX  = "KICKTRK"  -- addon message channel prefix (<=16 chars)
-- Clean "BigWigs style" layout: no title, no header row.
-- Each row IS the cooldown bar: [icon] [ Name (count)          timer ]
local FRAME_WIDTH = 240
local ROW_HEIGHT  = 34   -- bar height including small internal padding
local ROW_GAP     = 3    -- vertical gap between bars
local PADDING     = 6    -- frame edge inset
local BAR_INSET   = 2    -- gap between bars and the frame's left/right edge
local TEXT_INSET  = 8    -- text padding from the bar's own left/right edge
local ICON_GAP    = 2    -- gap between the spell icon and the bar

local POLL_INTERVAL = 0.25  -- own-cooldown poll cadence (seconds)

local BAR_TEXTURE   = "Interface\\TargetingFrame\\UI-StatusBar"
local SPARK_TEXTURE = "Interface\\CastingBar\\UI-CastingBar-Spark"
local ICON_UNKNOWN  = 134400  -- INV_Misc_QuestionMark

-- Interrupt spell IDs (what players cast, not a generic interrupt ID)
local INTERRUPT_SPELLS = {
    [2139]   = "Counterspell",      -- Mage
    [1766]   = "Kick",              -- Rogue
    [6552]   = "Pummel",            -- Warrior
    [47528]  = "Mind Freeze",       -- Death Knight
    [183752] = "Consume Magic",     -- Demon Hunter
    [57994]  = "Wind Shear",        -- Shaman
    [96231]  = "Rebuke",            -- Paladin
    [116705] = "Spear Hand Strike", -- Monk
    [147362] = "Counter Shot",      -- Hunter (MM)
    [187707] = "Muzzle",            -- Hunter (SV)
    [78675]  = "Solar Beam",        -- Druid (Balance)
    [106839] = "Skull Bash",        -- Druid (Feral/Guardian)
    [351338] = "Quell",             -- Evoker
    [19647]  = "Spell Lock",        -- Warlock Felhunter
    [89766]  = "Axe Toss",          -- Warlock Felguard
    [32747]  = "Interrupt",         -- Generic interrupt fallback (some spells use this)
}

-- Cooldown durations in seconds (untalented baseline — the cooldown poll
-- refines the player's own kicks to the real, talented duration)
local INTERRUPT_CD = {
    [2139]   = 24,
    [1766]   = 15,
    [6552]   = 15,
    [47528]  = 15,
    [183752] = 18,
    [57994]  = 12,
    [96231]  = 15,
    [116705] = 15,
    [147362] = 24,
    [187707] = 24,
    [78675]  = 60,
    [106839] = 15,
    [351338] = 40,
    [19647]  = 24,
    [89766]  = 30,
    [32747]  = 15,
}

-- Pet-cast interrupts (Spell Lock, Axe Toss) fire UNIT_SPELLCAST_SUCCEEDED
-- for the PET unit token — map those back to the owning player so the kick
-- lands on the warlock's row.
local PET_OWNER = {
    pet       = "player",
    partypet1 = "party1",
    partypet2 = "party2",
    partypet3 = "party3",
    partypet4 = "party4",
}

-- Classes with more than one possible interrupt spell — everyone else has
-- exactly one entry in INTERRUPT_SPELLS/INTERRUPT_CD and needs no guessing.
-- Keyed by specID, used to refine the class-level guess below once a spec
-- is known (see "Spec inspection").
local SPEC_INTERRUPT = {
    [254] = 147362,  -- Hunter: Marksmanship -> Counter Shot
    [255] = 187707,  -- Hunter: Survival -> Muzzle
    [102] = 78675,   -- Druid: Balance -> Solar Beam
    [103] = 106839,  -- Druid: Feral -> Skull Bash
    [104] = 106839,  -- Druid: Guardian -> Skull Bash
}
local SPEC_GUESS_CLASSES = { HUNTER = true, DRUID = true }

-- Best-effort default per class, used by the correlation layer until (or if)
-- a spec-specific guess above becomes available. Warlock depends on active
-- pet rather than spec (Felhunter vs Felguard) — Felhunter is the default.
local CLASS_INTERRUPT_GUESS = {
    MAGE        = 2139,
    ROGUE       = 1766,
    WARRIOR     = 6552,
    DEATHKNIGHT = 47528,
    DEMONHUNTER = 183752,
    SHAMAN      = 57994,
    PALADIN     = 96231,
    MONK        = 116705,
    HUNTER      = 147362,
    DRUID       = 78675,
    EVOKER      = 351338,
    WARLOCK     = 19647,
}

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------
-- playerData[guid] = { name, class, kicks, cdEnd, spellID, unit,
--                      lastKickAt, seenCD = { [spellID] = cdEnd },
--                      readyPending, isEstimate }
local playerData     = {}
local frame          = nil
local rows           = {}
local debugMode      = false
local locked         = false  -- when true, dragging is disabled
local manualOverride = nil    -- "show" | "hide" | nil (auto: dungeon-only)
local ownInterrupts  = {}     -- interrupt spellIDs the local player knows
local pollAccum      = 0
local secretSkips    = 0      -- events dropped due to secret payloads (debug)
local correlMatches  = 0      -- kicks credited via correlation (debug)
local interruptSignals = 0    -- nameplate UNIT_SPELLCAST_INTERRUPTED events seen
local auraSignals      = 0    -- nameplate UNIT_AURA events seen (suppression input)
local correlAuraBlocks = 0    -- correlation inputs rejected because auras are secret
local specCache      = {}     -- [guid] = specID, from inspection
local inspectQueue   = {}
local inspectPending = nil    -- unit currently awaiting INSPECT_READY

---------------------------------------------------------------------------
-- Saved variables / position
---------------------------------------------------------------------------
KickTrackerDB = KickTrackerDB or {}

local function SavePosition()
    local point, _, relPoint, x, y = frame:GetPoint()
    KickTrackerDB.point    = point
    KickTrackerDB.relPoint = relPoint
    KickTrackerDB.x        = x
    KickTrackerDB.y        = y
end

local function RestorePosition()
    local db = KickTrackerDB
    if type(db.point) == "string" and type(db.x) == "number" and type(db.y) == "number" then
        frame:ClearAllPoints()
        -- pcall: a corrupted anchor string in the DB must not brick the load
        local ok = pcall(frame.SetPoint, frame, db.point, UIParent,
                         db.relPoint or db.point, db.x, db.y)
        if ok then return end
        frame:ClearAllPoints()
    end
    frame:SetPoint("CENTER", UIParent, "CENTER", 0, 200)
end

---------------------------------------------------------------------------
-- Diagnostics: every meaningful detection event goes through Diag, which
-- prints to chat in debug mode AND appends to the SavedVariables log when
-- /kt log capture is on. SavedVariables are written to disk on logout or
-- /reload, landing in WTF\Account\<ACCOUNT>\SavedVariables\KickTracker.lua
-- — so a whole M+ run can be recorded silently and handed over as a file.
---------------------------------------------------------------------------
local LOG_MAX_LINES = 4000  -- cap so a long session can't bloat SavedVariables

local function Diag(msg)
    if debugMode then
        print("|cff00ffffKT dbg:|r " .. msg)
    end
    if KickTrackerDB.logEnabled then
        local log = KickTrackerDB.log
        if not log then
            log = {}
            KickTrackerDB.log = log
        end
        local n = #log
        if n < LOG_MAX_LINES then
            log[n + 1] = string.format("[%s|%.1f] %s",
                date and date("%H:%M:%S") or "", GetTime(), msg)
        elseif n == LOG_MAX_LINES then
            log[n + 1] = "== log limit reached, further lines dropped =="
        end
    end
end

-- Chat-only variant for high-volume lines (every readable cast the player
-- makes) that would drown the log without adding diagnostic value.
local function DiagChat(msg)
    if debugMode then
        print("|cff00ffffKT dbg:|r " .. msg)
    end
end

local function DiagSummary()
    return string.format("secretSkips=%d correlMatches=%d correlAuraBlocks=%d nameplateInterruptSignals=%d nameplateAuraSignals=%d",
        secretSkips, correlMatches, correlAuraBlocks, interruptSignals, auraSignals)
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
local function GetClassColor(class)
    local c = class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[class]
    if c then return c.r, c.g, c.b end
    return 0.7, 0.7, 0.7  -- neutral grey while class is unknown
end

local function GetUnits()
    local units = { "player" }
    for i = 1, 4 do units[#units + 1] = "party" .. i end
    return units
end

-- Patch 12.1 can make UnitClass and GetInspectSpecialization return secret
-- values when the unit's identity is secret. Never branch on, index with, or
-- store one of those values; an unknown class/spec is safe and self-heals on a
-- later roster refresh or inspection.
local function IsSecret(value)
    return issecretvalue and issecretvalue(value) or false
end

local function GetOpenUnitGUID(unit)
    local guid = UnitGUID(unit)
    if IsSecret(guid) then return nil end
    return guid
end

local function GetOpenUnitName(unit)
    local name, realm = UnitName(unit)
    if IsSecret(name) or IsSecret(realm) then return nil, nil end
    return name, realm
end

local function GetOpenUnitClass(unit)
    local _, class = UnitClass(unit)
    if IsSecret(class) then return nil end
    return class
end

local function FormatTime(seconds)
    if seconds >= 60 then
        return string.format("%dm%02ds", math.floor(seconds / 60), math.floor(seconds % 60))
    elseif seconds >= 10 then
        return string.format("%ds", math.ceil(seconds))
    else
        -- sub-10s: one decimal for a smooth countdown
        return string.format("%.1fs", seconds)
    end
end

local function SpellIcon(spellID)
    if C_Spell and C_Spell.GetSpellTexture then
        return C_Spell.GetSpellTexture(spellID)
    end
end

local function GetOwnSpellCooldown(spellID)
    if C_Spell and C_Spell.GetSpellCooldown then
        local info = C_Spell.GetSpellCooldown(spellID)
        if info then return info.startTime, info.duration end
    end
end

-- Patch 12.1 makes UNIT_AURA's entire payload secret whenever general aura
-- secrecy is active. Correlation depends on readable nameplate aura events to
-- reject procs/CC that resemble interrupts, so it is unsafe in that state.
local function AurasAreSecret()
    if not (C_Secrets and C_Secrets.ShouldAurasBeSecret) then return false end
    local ok, secret = pcall(C_Secrets.ShouldAurasBeSecret)
    if not ok then
        Diag("correlation unavailable — aura secrecy query failed; failing closed")
        return true
    end
    return secret
end

---------------------------------------------------------------------------
-- Spec inspection — refines the correlation layer's class-level interrupt
-- guess for classes with more than one kick (Hunter, Druid). Only queried
-- for those two classes; every other class already has a single, certain
-- interrupt spell and needs no inspection. Best-effort: if inspection never
-- resolves (busy queue, unit out of range), the class-level guess stands.
---------------------------------------------------------------------------
local function ProcessInspectQueue()
    if inspectPending or not (NotifyInspect and CanInspect) then return end
    while #inspectQueue > 0 do
        local unit = table.remove(inspectQueue, 1)
        if UnitExists(unit) and CanInspect(unit) then
            inspectPending = unit
            NotifyInspect(unit)
            return
        end
    end
end

local function QueueInspect(unit)
    if not (NotifyInspect and CanInspect) then return end
    local guid = GetOpenUnitGUID(unit)
    if not guid or specCache[guid] then return end
    local class = GetOpenUnitClass(unit)
    if not SPEC_GUESS_CLASSES[class] then return end
    for _, queued in ipairs(inspectQueue) do
        if queued == unit then return end
    end
    inspectQueue[#inspectQueue + 1] = unit
    ProcessInspectQueue()
end

local function GuessInterruptSpell(guid, class)
    local specID = guid and specCache[guid]
    if specID and SPEC_INTERRUPT[specID] then
        return SPEC_INTERRUPT[specID]
    end
    return class and CLASS_INTERRUPT_GUESS[class]
end

---------------------------------------------------------------------------
-- Roster management
---------------------------------------------------------------------------
local function RefreshRoster()
    local seen = {}
    for _, unit in ipairs(GetUnits()) do
        if UnitExists(unit) then
            local guid = GetOpenUnitGUID(unit)
            -- guid can briefly be nil during loading screens even when
            -- UnitExists() is true — a nil table key would hard-error
            if guid then
                local name  = GetOpenUnitName(unit) or "Unknown"
                local class = GetOpenUnitClass(unit)
                seen[guid]     = true
                if not playerData[guid] then
                    playerData[guid] = {
                        name    = name,
                        class   = class,   -- may be nil if unit not loaded yet
                        kicks   = 0,
                        cdEnd   = 0,
                        spellID = nil,
                        unit    = unit,
                    }
                else
                    playerData[guid].unit = unit
                    playerData[guid].name = name
                    -- Class may have been unavailable when first seen (unit not
                    -- fully loaded). Re-read it whenever the roster refreshes.
                    if class then
                        playerData[guid].class = class
                    end
                end
                if unit ~= "player" then
                    QueueInspect(unit)
                end
            end
        end
    end
    for guid in pairs(playerData) do
        if not seen[guid] then
            playerData[guid] = nil
            specCache[guid]  = nil
        end
    end
end

---------------------------------------------------------------------------
-- Record a kick for a GUID
---------------------------------------------------------------------------
local UpdateDisplay  -- forward declaration (defined after the UI code)

-- Returns true when this call counted a NEW kick (as opposed to being a
-- debounced duplicate or a cooldown refinement) — callers use that to decide
-- whether to broadcast. isEstimate marks a correlation-layer guess (see
-- "Correlation-based detection" below) rather than a confirmed detection.
local function RecordKick(sourceGUID, spellID, cdEndOverride, isEstimate)
    local data = playerData[sourceGUID]
    if not data then return false end

    local now   = GetTime()
    local cd    = (spellID and INTERRUPT_CD[spellID]) or 15
    local cdEnd = cdEndOverride or (now + cd)
    local isNew = (now - (data.lastKickAt or -10)) > 2  -- 2s debounce window:
    -- the same kick can arrive via the cast event, the cooldown poll, the
    -- group-sync echo, AND the correlation guess within a fraction of a second

    if isNew then
        data.kicks        = data.kicks + 1
        data.lastKickAt    = now
        data.spellID       = spellID or data.spellID
        data.cdEnd         = cdEnd
        data.isEstimate    = isEstimate or false
        data.readyPending  = true  -- arms the "back up!" flash
    else
        -- Duplicate detection of the same kick. A confirmed source (layer 1
        -- or 3) always outranks an earlier correlation guess: it can correct
        -- a wrongly-guessed spell/icon and clear the "estimate" marker.
        if not isEstimate and data.isEstimate then
            data.isEstimate = false
            if spellID then data.spellID = spellID end
        end
        if cdEndOverride and spellID == data.spellID then
            -- This source knows the REAL (talented) cooldown — refine the
            -- displayed timer with it.
            data.cdEnd = cdEnd
        end
    end

    -- Only an API-observed cooldown belongs in seenCD. A direct cast event
    -- initially uses a baseline estimate; storing that estimate here would
    -- hide a shorter talented cooldown from PollOwnCooldowns.
    if spellID and cdEndOverride then
        data.seenCD = data.seenCD or {}
        if cdEnd > (data.seenCD[spellID] or 0) then
            data.seenCD[spellID] = cdEnd
        end
    end

    if frame then UpdateDisplay() end
    return isNew
end

---------------------------------------------------------------------------
-- Group sync: broadcast own kicks as "spellID:playerGUID[:remaining]".
-- GUID-keyed so receivers don't have to do fragile cross-realm name matching.
-- The optional remaining cooldown is sent after own-cooldown polling observes
-- the real talented/spec-specific value. Receivers still accept the original
-- two-field payload, so v1.2/v1.3.0 clients remain interoperable.
--
-- Group channels can be locked down inside some instanced content (the
-- addon-message equivalent of the secrets restrictions), so on failure we
-- retry PARTY specifically, then fall back to whispering each member
-- individually — the same fallback chain BliZzi/InteruptTracker use.
---------------------------------------------------------------------------
local function TrySendAddonMessage(payload, channel, target)
    -- Some Blizzard compatibility wrappers return (legacySuccess, result)
    -- while the current C API returns only result. The enum is reliably the
    -- final return value in both cases; pcall's own success flag is first.
    local results = { pcall(C_ChatInfo.SendAddonMessage, MSG_PREFIX, payload, channel, target) }
    local callOK = results[1]
    local result = results[#results]
    return callOK and result == 0, result
end

local function BroadcastKick(spellID, remaining)
    if not (IsInGroup and IsInGroup()) then return end
    if not (C_ChatInfo and C_ChatInfo.SendAddonMessage) then return end
    local guid = GetOpenUnitGUID("player")
    if not guid then return end
    local payload = spellID .. ":" .. guid
    if type(remaining) == "number" and not IsSecret(remaining)
       and remaining > 0 and remaining <= 300 then
        payload = payload .. ":" .. string.format("%.2f", remaining)
    end

    local primaryChan = IsInGroup(LE_PARTY_CATEGORY_INSTANCE) and "INSTANCE_CHAT" or "PARTY"
    local sent, ret = TrySendAddonMessage(payload, primaryChan)
    if sent then return end
    Diag(string.format("broadcast via %s failed (ok=%s ret=%s), trying fallbacks",
        primaryChan, tostring(sent), tostring(ret)))

    if primaryChan ~= "PARTY" then
        sent, ret = TrySendAddonMessage(payload, "PARTY")
        if sent then return end
    end

    Diag("broadcast falling back to per-member whispers")
    for i = 1, 4 do
        local unit = "party" .. i
        if UnitExists(unit) then
            local name, realm = GetOpenUnitName(unit)
            if name then
                local target = (realm and realm ~= "") and (name .. "-" .. realm) or name
                TrySendAddonMessage(payload, "WHISPER", target)
            end
        end
    end
end

---------------------------------------------------------------------------
-- UI: row construction — the row IS the bar.
--   [icon] [ Name (kicks)                                    timer ]
-- Bar fills left→right as CD recovers, tinted with the player's class
-- colour, with a spark at the leading edge and a white flash when ready.
---------------------------------------------------------------------------
local function CreateRow(parent, index)
    local row = CreateFrame("Frame", nil, parent)
    row:SetHeight(ROW_HEIGHT)
    local yOff = -PADDING - (index - 1) * (ROW_HEIGHT + ROW_GAP)
    row:SetPoint("TOPLEFT",  parent, "TOPLEFT",  0, yOff)
    row:SetPoint("TOPRIGHT", parent, "TOPRIGHT", 0, yOff)

    -- Spell icon of the last-used interrupt, left of the bar
    local icon = row:CreateTexture(nil, "ARTWORK")
    icon:SetSize(ROW_HEIGHT - 4, ROW_HEIGHT - 4)
    icon:SetPoint("LEFT", row, "LEFT", BAR_INSET, 0)
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)  -- trim the stock icon border

    -- Bar background (dark trough, spans from icon to right edge)
    local barBG = row:CreateTexture(nil, "BACKGROUND")
    barBG:SetPoint("LEFT",  icon, "RIGHT", ICON_GAP, 0)
    barBG:SetPoint("RIGHT", row,  "RIGHT", -BAR_INSET, 0)
    barBG:SetPoint("TOP",    row, "TOP",    0, 0)
    barBG:SetPoint("BOTTOM", row, "BOTTOM", 0, 0)
    barBG:SetColorTexture(0.10, 0.10, 0.10, 0.95)

    -- Bar fill (grows left→right, class-tinted statusbar texture)
    local barFill = row:CreateTexture(nil, "ARTWORK")
    barFill:SetPoint("LEFT",   barBG, "LEFT",   0, 0)
    barFill:SetPoint("TOP",    barBG, "TOP",    0, 0)
    barFill:SetPoint("BOTTOM", barBG, "BOTTOM", 0, 0)
    barFill:SetTexture(BAR_TEXTURE)

    -- Spark at the leading edge of the fill while recovering
    local spark = row:CreateTexture(nil, "OVERLAY")
    spark:SetTexture(SPARK_TEXTURE)
    spark:SetBlendMode("ADD")
    spark:SetSize(16, ROW_HEIGHT + 10)
    spark:SetPoint("CENTER", barFill, "RIGHT", 0, 0)
    spark:Hide()

    -- White additive flash, played once when the cooldown finishes
    local flash = row:CreateTexture(nil, "OVERLAY", nil, 7)
    flash:SetPoint("TOPLEFT",     barBG, "TOPLEFT",     0, 0)
    flash:SetPoint("BOTTOMRIGHT", barBG, "BOTTOMRIGHT", 0, 0)
    flash:SetColorTexture(1, 1, 1, 1)
    flash:SetBlendMode("ADD")
    flash:SetAlpha(0)
    local flashAnim = flash:CreateAnimationGroup()
    local fade = flashAnim:CreateAnimation("Alpha")
    fade:SetFromAlpha(0.8)
    fade:SetToAlpha(0)
    fade:SetDuration(0.5)
    fade:SetSmoothing("OUT")

    -- Timer / RDY text, inside the bar, right-aligned (created before the
    -- name so the name can clamp against it)
    local cdText = row:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    cdText:SetPoint("RIGHT", barBG, "RIGHT", -TEXT_INSET, 0)
    cdText:SetJustifyH("RIGHT")
    cdText:SetShadowOffset(1, -1)
    cdText:SetShadowColor(0, 0, 0, 1)

    -- Name + kick count, inside the bar, left-aligned, clipped at the timer
    local nameText = row:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    nameText:SetPoint("LEFT",  barBG,  "LEFT",  TEXT_INSET, 0)
    nameText:SetPoint("RIGHT", cdText, "LEFT",  -4, 0)
    nameText:SetJustifyH("LEFT")
    nameText:SetWordWrap(false)
    nameText:SetShadowOffset(1, -1)
    nameText:SetShadowColor(0, 0, 0, 1)

    return {
        frame     = row,
        icon      = icon,
        nameText  = nameText,
        barBG     = barBG,
        barFill   = barFill,
        spark     = spark,
        flashAnim = flashAnim,
        cdText    = cdText,
    }
end

---------------------------------------------------------------------------
-- UI: main frame
---------------------------------------------------------------------------
local function CreateMainFrame()
    -- Plain frame — the bars themselves are the only visible surfaces.
    -- A faint outer border gives edge definition against busy game art.
    local f = CreateFrame("Frame", "KickTrackerFrame", UIParent)
    f:SetWidth(FRAME_WIDTH)
    f:SetHeight(5 * ROW_HEIGHT + 4 * ROW_GAP + PADDING * 2)
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", function(self)
        if not locked then self:StartMoving() end
    end)
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        SavePosition()
    end)

    local border = f:CreateTexture(nil, "BACKGROUND")
    border:SetPoint("TOPLEFT",     f, "TOPLEFT",     -1,  1)
    border:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT",  1, -1)
    border:SetColorTexture(0, 0, 0, 0.6)

    for i = 1, 5 do
        rows[i] = CreateRow(f, i)
        rows[i].frame:Hide()
    end

    return f
end

---------------------------------------------------------------------------
-- Visibility: auto-show only inside dungeon-type instances (this includes
-- Mythic+ — same "party" instance type). /kt show and /kt hide override
-- until the next loading screen.
---------------------------------------------------------------------------
local function InTrackedInstance()
    local _, instanceType = IsInInstance()
    return instanceType == "party"
end

local function UpdateVisibility()
    if not frame then return end
    local show
    if manualOverride == "show" then
        show = true
    elseif manualOverride == "hide" then
        show = false
    else
        show = InTrackedInstance()
    end

    if show and not frame:IsShown() then
        frame:Show()
        if UIFrameFadeIn then UIFrameFadeIn(frame, 0.25, 0, 1) end
    elseif not show and frame:IsShown() then
        if UIFrameFade then
            UIFrameFade(frame, {
                mode = "OUT", timeToFade = 0.25,
                startAlpha = frame:GetAlpha(), endAlpha = 0,
                finishedFunc = function()
                    frame:Hide()
                    frame:SetAlpha(1)
                end,
            })
        else
            frame:Hide()
        end
    end
end

---------------------------------------------------------------------------
-- Update display
---------------------------------------------------------------------------
local sorted  = {}  -- reused across redraws to avoid per-frame garbage
local sortNow = 0

-- Soonest-ready first: ready players (and never-kicked ones) sort to the
-- top alphabetically, cooling players follow ordered by remaining CD —
-- so the answer to "who can kick the next cast?" is always the top bar.
local function EntryCompare(a, b)
    local ra = a.data.cdEnd - sortNow
    local rb = b.data.cdEnd - sortNow
    if ra < 0 then ra = 0 end
    if rb < 0 then rb = 0 end
    if ra ~= rb then return ra < rb end
    return (a.data.name or "") < (b.data.name or "")
end

UpdateDisplay = function()
    if not frame then return end
    local now = GetTime()

    wipe(sorted)
    for guid, data in pairs(playerData) do
        sorted[#sorted + 1] = { guid = guid, data = data }
    end
    sortNow = now
    table.sort(sorted, EntryCompare)

    local count = #sorted
    frame:SetHeight(count * ROW_HEIGHT + math.max(0, count - 1) * ROW_GAP + PADDING * 2)

    for i, entry in ipairs(sorted) do
        local row  = rows[i]
        if not row then break end
        local data = entry.data
        row.frame:Show()

        -- Class may still be unresolved from a partial roster load;
        -- retry cheaply on each redraw until we get it
        if not data.class and data.unit and GetOpenUnitGUID(data.unit) == entry.guid then
            local class = GetOpenUnitClass(data.unit)
            if class then data.class = class end
        end

        local r, g, b = GetClassColor(data.class)
        local name    = data.name or "Unknown"

        -- Name + kick count merged, e.g. "Memfx  (4)". No count shown at 0.
        -- Cached so SetText only runs when the string actually changes.
        local label = data.kicks > 0 and (name .. "  (" .. data.kicks .. ")") or name
        if row.lastLabel ~= label then
            row.nameText:SetText(label)
            row.lastLabel = label
        end
        row.nameText:SetTextColor(1, 1, 1)

        -- Spell icon of the last-used interrupt; dim placeholder before
        -- their first kick
        if row.lastIconSpell ~= data.spellID then
            if data.spellID then
                row.icon:SetTexture(SpellIcon(data.spellID) or ICON_UNKNOWN)
                row.icon:SetDesaturated(false)
                row.icon:SetAlpha(1)
            else
                row.icon:SetTexture(ICON_UNKNOWN)
                row.icon:SetDesaturated(true)
                row.icon:SetAlpha(0.35)
            end
            row.lastIconSpell = data.spellID
        end

        -- CD fill bar: fills left→right as cooldown recovers.
        local cdRemaining = 0
        local totalCD     = 0
        if data.spellID and INTERRUPT_CD[data.spellID] then
            totalCD     = INTERRUPT_CD[data.spellID]
            cdRemaining = math.max(0, data.cdEnd - now)
        end

        local bgW = row.barBG:GetWidth()
        if bgW <= 0 then bgW = 160 end

        if not data.spellID then
            -- Never kicked: bar stays empty/dark, no timer text
            row.barFill:Hide()
            row.spark:Hide()
            row.cdText:SetText("")

        elseif cdRemaining > 0 then
            -- data.cdEnd may exceed the baseline table (talented CDs from
            -- the poll), so derive the fraction from whichever is longer
            local span    = math.max(totalCD, cdRemaining)
            local pctDone = 1 - (cdRemaining / span)
            row.barFill:Show()
            row.barFill:SetWidth(math.max(1, bgW * pctDone))

            -- Class colour, dim right after the kick, brightening back to
            -- full as the cooldown recovers
            local brightness = 0.35 + 0.65 * pctDone
            row.barFill:SetVertexColor(r * brightness, g * brightness, b * brightness, 1)
            row.spark:SetShown(pctDone > 0.02 and pctDone < 0.98)

            -- "~" marks a correlation-layer guess (unconfirmed spell/CD) —
            -- clears itself once a stronger signal upgrades data.isEstimate
            local prefix = data.isEstimate and "~" or ""
            row.cdText:SetText(prefix .. FormatTime(cdRemaining))
            row.cdText:SetTextColor(1, 1, 1)
        else
            -- Ready: full-brightness class-coloured bar
            row.barFill:Show()
            row.barFill:SetWidth(bgW)
            row.barFill:SetVertexColor(r, g, b, 1)
            row.spark:Hide()
            row.cdText:SetText(data.isEstimate and "~RDY" or "RDY")
            row.cdText:SetTextColor(1, 1, 1)

            -- One-shot flash on the cooldown→ready transition
            if data.readyPending then
                data.readyPending = nil
                row.flashAnim:Stop()
                row.flashAnim:Play()
            end
        end
    end

    for i = count + 1, 5 do
        if rows[i] then rows[i].frame:Hide() end
    end
end

---------------------------------------------------------------------------
-- Own-cooldown polling — the M+ workaround.
--
-- In Mythic+/rated content UNIT_SPELLCAST_SUCCEEDED payloads are secret and
-- get skipped, so cast events detect nothing. The player's OWN spell
-- cooldowns remain readable, so we poll our known interrupts and record a
-- kick whenever a cooldown newly appears. seenCD remembers each cooldown
-- we've already counted so an ongoing CD is never counted twice.
---------------------------------------------------------------------------
local function ScanOwnInterrupts()
    wipe(ownInterrupts)
    for spellID in pairs(INTERRUPT_SPELLS) do
        local known = false
        if C_SpellBook and C_SpellBook.IsSpellKnown and Enum and Enum.SpellBookSpellBank then
            known = C_SpellBook.IsSpellKnown(spellID, Enum.SpellBookSpellBank.Player)
                 or C_SpellBook.IsSpellKnown(spellID, Enum.SpellBookSpellBank.Pet)
        end
        if known then
            ownInterrupts[#ownInterrupts + 1] = spellID
        end
    end
end

local function PollOwnCooldowns()
    local guid = GetOpenUnitGUID("player")
    local data = guid and playerData[guid]
    if not data then return end

    for i = 1, #ownInterrupts do
        local spellID = ownInterrupts[i]
        local start, duration = GetOwnSpellCooldown(spellID)
        if start and duration
           and not (issecretvalue and (issecretvalue(start) or issecretvalue(duration)))
           and start > 0 and duration > 6           -- >6s filters out the GCD
           and (start + duration) > GetTime() then  -- ignore already-expired CDs
            local cdEnd = start + duration
            local seen  = data.seenCD and data.seenCD[spellID] or 0
            if cdEnd > seen + 0.5 then
                Diag(string.format("poll detected own kick spellID=%d cd=%.1fs", spellID, duration))
                local counted = RecordKick(guid, spellID, cdEnd)
                if counted then
                    -- A polling-only detection still emits the legacy form
                    -- first so older clients receive the kick at baseline CD.
                    BroadcastKick(spellID)
                end
                -- Always send this observation once: it refines an earlier
                -- cast-event broadcast with the real remaining cooldown, or
                -- serves as the first detection if the cast event was secret.
                BroadcastKick(spellID, cdEnd - GetTime())
            end
        end
    end
end

---------------------------------------------------------------------------
-- Correlation-based detection — the fallback for party members who DON'T
-- run KickTracker (so layer 3's sync never reaches us for their kicks).
--
-- When aura data is readable, a party member's secret spellcast can be paired
-- with a mob's readable UNIT_SPELLCAST_INTERRUPTED signal. If exactly one
-- party cast lines up with exactly one nameplate interrupt within a tight
-- window, and no aura changed on that nameplate at the same instant (a
-- proc/buff, not a kick), we credit that member using a class/spec guess.
--
-- In 12.1 restricted contexts UNIT_AURA has a fully secret payload. We disable
-- this layer while C_Secrets.ShouldAurasBeSecret() is true, because silently
-- losing the aura veto would make the tracker confidently report false kicks.
--
-- Ambiguous cases are discarded rather than guessed: zero or multiple
-- simultaneous nameplate interrupts (the latter usually means AoE CC, not a
-- kick), or more than one party cast candidate in the window.
---------------------------------------------------------------------------
local CORREL_WINDOW     = 0.05   -- match a cast <-> interrupt within this
local AURA_SUPPRESS_WIN = 0.028  -- an aura at the same instant = not a kick
local CORREL_DEFER      = 0.03   -- wait this long after a signal before resolving

local pendingPartyCasts = {}  -- [unit] = GetTime()
local pendingInterrupts = {}  -- [nameplateUnit] = GetTime()
local pendingAuras      = {}  -- [nameplateUnit] = GetTime()
local correlPending     = false

local function ResolveCorrelation()
    correlPending = false

    local interruptUnit, interruptCount = nil, 0
    for u in pairs(pendingInterrupts) do
        interruptCount = interruptCount + 1
        interruptUnit  = u
    end

    if interruptCount ~= 1 then
        if interruptCount > 1 then
            Diag("correlation: " .. interruptCount .. " simultaneous nameplate interrupts, treated as AoE CC and discarded")
        end
        wipe(pendingPartyCasts); wipe(pendingInterrupts); wipe(pendingAuras)
        return
    end

    local interruptTime = pendingInterrupts[interruptUnit]

    local auraTime = pendingAuras[interruptUnit]
    if auraTime and math.abs(interruptTime - auraTime) <= AURA_SUPPRESS_WIN then
        Diag("correlation suppressed — aura changed on the same nameplate at the same instant")
        wipe(pendingPartyCasts); wipe(pendingInterrupts); wipe(pendingAuras)
        return
    end

    local matchUnit, matches = nil, 0
    for u, castTime in pairs(pendingPartyCasts) do
        if math.abs(interruptTime - castTime) <= CORREL_WINDOW then
            matchUnit = u
            matches   = matches + 1
        end
    end

    if matches == 1 then
        local guid = GetOpenUnitGUID(matchUnit)
        local data = guid and playerData[guid]
        if data then
            local spellID = GuessInterruptSpell(guid, data.class)
            Diag(string.format("correlation match: %s interrupted %s (guessed spellID=%s)",
                tostring(matchUnit), tostring(interruptUnit), tostring(spellID)))
            if spellID then
                -- No class-level guess (class not yet resolved) means no
                -- displayable spell/icon/CD — skip rather than count a kick
                -- with nothing to show for it.
                --
                -- Deliberately NOT broadcast: the sync payload carries the
                -- local player's GUID (it means "I myself kicked"), so
                -- relaying a guess about someone else would credit the kick
                -- to us on other clients. Every KickTracker client sees the
                -- same public signals and derives this same guess locally.
                local counted = RecordKick(guid, spellID, nil, true)
                if counted then
                    correlMatches = correlMatches + 1
                end
            end
        end
    elseif matches > 1 then
        Diag("correlation: " .. matches .. " candidate casters within window, ambiguous, discarded")
    end

    wipe(pendingPartyCasts); wipe(pendingInterrupts); wipe(pendingAuras)
end

local function ScheduleCorrelation()
    if correlPending then return end
    correlPending = true
    C_Timer.After(CORREL_DEFER, ResolveCorrelation)
end

local function PushPartyCastSignal(unit)
    if AurasAreSecret() then
        correlAuraBlocks = correlAuraBlocks + 1
        Diag("correlation unavailable — 12.1 aura payloads are secret (use group sync for exact party tracking)")
        return
    end
    pendingPartyCasts[unit] = GetTime()
    ScheduleCorrelation()
end

---------------------------------------------------------------------------
-- Event handling
--
-- Midnight 12.0: COMBAT_LOG_EVENT_UNFILTERED is gone. CombatLogGetCurrentEventInfo()
-- returns secret values addons cannot read. RegisterEvent() on CLEU also throws
-- ADDON_ACTION_FORBIDDEN due to taint from other addons on the call stack.
--
-- The correct Midnight replacement is UNIT_SPELLCAST_SUCCEEDED, which fires
-- for unit tokens "player", "party1".."party4" and IS readable in 12.0.
-- IMPORTANT: RegisterCallback() is ONLY for custom UI callback events
-- (e.g. "MountJournal.OnShow"). Real game frame events MUST use
-- RegisterFrameEventAndCallback() — that is why kick detection was silent.
-- Callback args: (owner, ...eventPayload)
---------------------------------------------------------------------------
local eventFrame = CreateFrame("Frame")

-- Roster events via EventRegistry (taint-immune, no RegisterEvent needed)
EventRegistry:RegisterFrameEventAndCallback("ADDON_LOADED", function(_, name)
    if name == ADDON_NAME then
        frame = CreateMainFrame()
        RestorePosition()
        frame:Hide()  -- dungeon-gated; PLAYER_ENTERING_WORLD decides
        -- Register the addon message channel used to share kicks with
        -- groupmates who also run KickTracker (see CHAT_MSG_ADDON below)
        if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then
            C_ChatInfo.RegisterAddonMessagePrefix(MSG_PREFIX)
        end
    end
end, eventFrame)

EventRegistry:RegisterFrameEventAndCallback("PLAYER_ENTERING_WORLD", function()
    manualOverride = nil  -- manual /kt show|hide lasts until a loading screen
    RefreshRoster()
    ScanOwnInterrupts()
    UpdateVisibility()
    if frame then UpdateDisplay() end

    -- Log a context marker so runs are separable in the log file, with the
    -- instance difficulty (distinguishes M+ from normal/heroic)
    local _, instType = IsInInstance()
    local ctx = "entering world: instanceType=" .. tostring(instType)
    if GetInstanceInfo then
        local ok, instName, _, difficultyID, difficultyName = pcall(GetInstanceInfo)
        if ok and instName then
            ctx = ctx .. string.format(" — %s (%s)", tostring(instName), tostring(difficultyName or difficultyID))
        end
    end
    Diag(ctx)
end, eventFrame)

EventRegistry:RegisterFrameEventAndCallback("GROUP_ROSTER_UPDATE", function()
    RefreshRoster()
    if frame then UpdateDisplay() end
end, eventFrame)

EventRegistry:RegisterFrameEventAndCallback("ZONE_CHANGED_NEW_AREA", function()
    UpdateVisibility()
end, eventFrame)

-- Talents/spec/pet changes alter which interrupts we know
EventRegistry:RegisterFrameEventAndCallback("SPELLS_CHANGED", function()
    ScanOwnInterrupts()
end, eventFrame)

-- UNIT_SPELLCAST_SUCCEEDED signature (Midnight 12.0):
--   EventRegistry callback args: owner, unitTarget, castGUID, spellID, castBarID
-- "owner" is the EventRegistry owner object (our eventFrame), not the unit.
-- unitTarget is the unit token e.g. "player", "party1" etc.
-- castGUID is a string GUID of the cast (not the spell ID).
-- spellID is the numeric spell ID we want.
EventRegistry:RegisterFrameEventAndCallback("UNIT_SPELLCAST_SUCCEEDED", function(owner, unit, castGUID, spellID, castBarID)
    -- MIDNIGHT SECRETS GUARD — must run before ANY use of the arguments.
    -- unit and spellID are checked SEPARATELY: unit alone can be secret
    -- (nothing usable — bail out entirely), or spellID alone can be secret
    -- while unit stays readable (the party-member-in-M+ case) — that half
    -- is still useful to the correlation layer below, which never needs
    -- to look at spellID.
    local unitSecret     = issecretvalue and issecretvalue(unit)
    local spellSecret    = issecretvalue and issecretvalue(spellID)
    local castGUIDSecret = issecretvalue and issecretvalue(castGUID)

    if unitSecret then
        secretSkips = secretSkips + 1
        Diag("event skipped — unit token itself is secret (total " .. secretSkips .. ")")
        return
    end

    -- Pet interrupts (Spell Lock, Axe Toss) fire on the pet unit — credit
    -- the owner. Safe to index only AFTER confirming unit isn't secret.
    unit = PET_OWNER[unit] or unit
    local isPartyUnit = (unit == "party1" or unit == "party2" or unit == "party3" or unit == "party4")

    if spellSecret then
        secretSkips = secretSkips + 1
        Diag(string.format("spellID secret for unit=%s castGUIDSecret=%s (total %d)%s",
            tostring(unit), tostring(castGUIDSecret), secretSkips,
            isPartyUnit and " — feeding correlation layer" or ""))
        -- spellID is unusable, but the unit + timing are real signals for
        -- the correlation layer (see "Correlation-based detection" above).
        if isPartyUnit then
            PushPartyCastSignal(unit)
        end
        return
    end

    -- Unit filter (cheap string compares on open values only):
    -- only player and party members are tracked
    if unit ~= "player" and not isPartyUnit then return end

    -- chat-only: fires for EVERY cast by tracked units, too noisy for the log
    DiagChat(string.format("UNIT_SPELLCAST_SUCCEEDED unit=%s spellID=%s castGUID=%s",
        tostring(unit), tostring(spellID), tostring(castGUID)))

    -- Only care about known interrupt spells
    if not INTERRUPT_SPELLS[spellID] then
        DiagChat(" -> not an interrupt spell, ignored")
        return
    end

    Diag(string.format("direct detection: unit=%s spell=%s (%d)", unit, INTERRUPT_SPELLS[spellID], spellID))

    local guid = GetOpenUnitGUID(unit)
    if not guid then return end

    -- Add to roster if we haven't seen them yet (e.g. solo with no party)
    if not playerData[guid] then
        local name  = GetOpenUnitName(unit) or "Unknown"
        local class = GetOpenUnitClass(unit)
        playerData[guid] = {
            name    = name,
            class   = class,   -- may be nil; self-heals on next redraw
            kicks   = 0,
            cdEnd   = 0,
            spellID = nil,
            unit    = unit,
        }
    end

    -- RecordKick debounces duplicates (event double-fire, poll overlap,
    -- sync echo) internally; broadcast only freshly counted own kicks
    local counted = RecordKick(guid, spellID)
    if counted and unit == "player" then
        BroadcastKick(spellID)
    end
end, eventFrame)

-- Correlation layer, signal side: a mob's cast getting interrupted (its
-- nameplate) and an aura changing on that same nameplate (suppression —
-- see "Correlation-based detection" above). In 12.1, UNIT_AURA can have a
-- fully secret payload, so every payload is checked before it is touched.
EventRegistry:RegisterFrameEventAndCallback("UNIT_SPELLCAST_INTERRUPTED", function(_, unit)
    if issecretvalue and issecretvalue(unit) then return end
    if unit and unit:find("^nameplate") then
        interruptSignals = interruptSignals + 1
        Diag("nameplate interrupt signal: " .. unit)
        pendingInterrupts[unit] = GetTime()
        ScheduleCorrelation()
    end
end, eventFrame)

EventRegistry:RegisterFrameEventAndCallback("UNIT_AURA", function(_, unit)
    if issecretvalue and issecretvalue(unit) then return end
    if unit and unit:find("^nameplate") then
        auraSignals = auraSignals + 1  -- counted only; logging each would spam
        pendingAuras[unit] = GetTime()
        ScheduleCorrelation()
    end
end, eventFrame)

-- Spec inspection result — refines the correlation layer's Hunter/Druid
-- interrupt guess (see "Spec inspection" above). Best-effort: if this never
-- fires for a given unit, the class-level guess is used instead.
EventRegistry:RegisterFrameEventAndCallback("INSPECT_READY", function(_, guid)
    local unit = inspectPending
    inspectPending = nil
    if IsSecret(guid) then
        ProcessInspectQueue()
        return
    end
    if unit and GetOpenUnitGUID(unit) == guid and GetInspectSpecialization then
        local specID = GetInspectSpecialization(unit)
        if not IsSecret(specID) and specID and specID > 0 then
            specCache[guid] = specID
        end
    end
    ProcessInspectQueue()
end, eventFrame)

-- Receive kicks broadcast by groupmates running KickTracker.
-- CHAT_MSG_ADDON payload: prefix, text, channel, sender ("Name-Realm")
-- Message format: "spellID:guid[:remaining]" — GUID-keyed, with an optional
-- measured remaining cooldown. The two-field legacy form remains valid.
-- cross-realm ambiguity. PARTY/INSTANCE_CHAT/RAID are trusted outright;
-- WHISPER (BroadcastKick's fallback when group channels are locked down)
-- is only trusted if the whisperer's name AND GUID both match the roster
-- entry the message claims to be from — otherwise a stranger could whisper
-- a fake cooldown at us.
EventRegistry:RegisterFrameEventAndCallback("CHAT_MSG_ADDON", function(owner, prefix, text, channel, sender)
    if prefix ~= MSG_PREFIX then return end

    local sidStr, guid, remainingStr = strsplit(":", text or "", 3)
    local spellID = tonumber(sidStr)
    if not spellID or not INTERRUPT_SPELLS[spellID] then return end
    if not guid or guid == "" then return end
    local remaining = tonumber(remainingStr)
    if remaining and (remaining <= 0 or remaining > 300) then return end
    if guid == GetOpenUnitGUID("player") then return end  -- our own echoed broadcast

    local data = playerData[guid]
    if not data then return end  -- not someone in our party

    if channel == "WHISPER" then
        local senderShort = Ambiguate and Ambiguate(sender, "short") or sender
        if not data.unit or GetOpenUnitGUID(data.unit) ~= guid or GetOpenUnitName(data.unit) ~= senderShort then
            return
        end
    elseif channel ~= "PARTY" and channel ~= "INSTANCE_CHAT" and channel ~= "RAID" then
        return
    end

    Diag(string.format("group sync kick from %s spellID=%d (channel=%s)", tostring(sender), spellID, tostring(channel)))
    local cdEnd = remaining and (GetTime() + remaining) or nil
    RecordKick(guid, spellID, cdEnd)  -- debounced internally vs. direct detection
end, eventFrame)

---------------------------------------------------------------------------
-- OnUpdate: polls own cooldowns (the M+ detection layer — runs even while
-- the frame is hidden so counts stay correct) and redraws the CD bars every
-- rendered frame for smooth animation while visible. With only up to 5 rows
-- the redraw is cheap, and the dungeon gate means it doesn't run at all in
-- the open world.
---------------------------------------------------------------------------
eventFrame:SetScript("OnUpdate", function(self, elapsed)
    pollAccum = pollAccum + elapsed
    if pollAccum >= POLL_INTERVAL then
        pollAccum = 0
        PollOwnCooldowns()
    end
    if frame and frame:IsShown() then
        UpdateDisplay()
    end
end)

---------------------------------------------------------------------------
-- Slash commands  /kt  or  /kicktracker
---------------------------------------------------------------------------
SLASH_KICKTRACKER1 = "/kt"
SLASH_KICKTRACKER2 = "/kicktracker"
SlashCmdList["KICKTRACKER"] = function(msg)
    msg = (msg or ""):lower():trim()
    if msg == "reset" then
        for guid in pairs(playerData) do
            playerData[guid].kicks      = 0
            playerData[guid].cdEnd      = 0
            playerData[guid].spellID    = nil
            playerData[guid].isEstimate = nil
            -- seenCD deliberately survives the reset: it means "cooldowns
            -- already counted", and clearing it while the player's own
            -- interrupt is still cooling down would make the next poll tick
            -- re-count that same cooldown as a fresh kick.
        end
        print("|cff00ffffKickTracker:|r Kick counts reset.")
        UpdateDisplay()
    elseif msg == "hide" then
        manualOverride = "hide"
        UpdateVisibility()
        print("|cff00ffffKickTracker:|r Hidden until the next loading screen. /kt show to restore.")
    elseif msg == "show" then
        manualOverride = "show"
        UpdateVisibility()
        print("|cff00ffffKickTracker:|r Shown until the next loading screen (auto mode: dungeons only).")
    elseif msg == "debug" then
        debugMode = not debugMode
        print("|cff00ffffKickTracker:|r Debug mode " .. (debugMode and "ON — detection events will print to chat" or "OFF")
              .. "  (" .. DiagSummary() .. ")")
    elseif msg == "log" then
        if KickTrackerDB.logEnabled then
            Diag("session summary: " .. DiagSummary())  -- last line of the capture
            KickTrackerDB.logEnabled = nil
            local n = KickTrackerDB.log and #KickTrackerDB.log or 0
            print("|cff00ffffKickTracker:|r Log capture OFF — " .. n .. " lines recorded.")
            print("|cff00ffffKickTracker:|r Now log out or /reload to write the file, then find it at:")
            print("|cff00ffffKickTracker:|r   WTF\\Account\\<ACCOUNT>\\SavedVariables\\KickTracker.lua")
        else
            KickTrackerDB.log = {
                "KickTracker log started " .. (date and date() or "") .. " — " .. DiagSummary(),
            }
            KickTrackerDB.logEnabled = true
            print("|cff00ffffKickTracker:|r Log capture ON — diagnostics recorded silently (no chat spam needed). /kt log again to stop.")
        end
    elseif msg == "lock" then
        locked = not locked
        print("|cff00ffffKickTracker:|r " .. (locked and "Locked — frame will not move." or "Unlocked — drag anywhere on the bars to move it."))
    else
        print("|cff00ffffKickTracker|r  —  /kt reset  |  /kt hide  |  /kt show  |  /kt lock  |  /kt debug  |  /kt log")
    end
end
