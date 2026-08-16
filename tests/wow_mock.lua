-- wow_mock.lua
-- Minimal WoW API mock, just enough to load KickTracker.lua under plain Lua
-- and drive its event handlers from test_kicktracker.lua. Not a general
-- purpose emulator: unknown widget methods silently no-op, unknown globals
-- stay nil (so a typo'd API name still crashes the load, which is desirable).

local M = {
    time         = 1000.0,
    timers       = {},   -- { at, fn }
    events       = {},   -- [event] = { {cb, owner}, ... }
    onUpdate     = {},   -- { {frame, fn}, ... }
    prints       = {},   -- captured addon print() output
    sentMessages = {},   -- captured C_ChatInfo.SendAddonMessage calls
    sendResults  = {},   -- [channel] = Enum.SendAddonMessageResult
    legacyAddonReturn = false, -- return (legacySuccess, result) wrapper form
    instanceGroup = false,
    fontstrings  = {},   -- every FontString ever created (for text assertions)
    secrets      = {},   -- [value] = true marks a value as "secret"
    aurasSecret  = false, -- C_Secrets.ShouldAurasBeSecret() result
    auraSecretError = false, -- make the secrecy predicate throw
    cooldowns    = {},   -- [spellID] = { start, duration } for GetSpellCooldown
    knownSpells  = {},   -- [spellID] = true for IsSpellKnown/IsPlayerSpell
    instanceType = "party",
    units        = {},   -- [unitToken] = { guid, name, class, specID }
    lastInspect  = nil,
}
MOCK = M
M.realprint = print

---------------------------------------------------------------------------
-- Widgets
---------------------------------------------------------------------------
local function NewWidget(kind, name)
    local w = { __kind = kind, __name = name, __shown = true }
    setmetatable(w, { __index = function(t, k)
        local noop = function() end
        rawset(t, k, noop)
        return noop
    end })

    function w:Show() self.__shown = true end
    function w:Hide() self.__shown = false end
    function w:SetShown(s) self.__shown = not not s end
    function w:IsShown() return self.__shown end
    function w:IsVisible() return self.__shown end
    function w:GetWidth() return 200 end
    function w:GetAlpha() return 1 end
    function w:SetAlpha() end
    function w:GetPoint() return "CENTER", nil, "CENTER", 12, 34 end
    function w:SetScript(ev, fn)
        self["__script_" .. ev] = fn
        if ev == "OnUpdate" and fn then
            table.insert(M.onUpdate, { frame = self, fn = fn })
        end
    end
    function w:GetScript(ev) return self["__script_" .. ev] end
    function w:CreateTexture() return NewWidget("Texture") end
    function w:CreateFontString()
        local fs = NewWidget("FontString")
        fs.__text = ""
        function fs:SetText(s) self.__text = s end
        function fs:GetText() return self.__text end
        table.insert(M.fontstrings, fs)
        return fs
    end
    function w:CreateAnimationGroup()
        local ag = NewWidget("AnimationGroup")
        function ag:CreateAnimation() return NewWidget("Animation") end
        return ag
    end
    return w
end
M.NewWidget = NewWidget

function CreateFrame(ftype, name)
    local f = NewWidget("Frame", name)
    if name then _G[name] = f end
    return f
end

UIParent = NewWidget("Frame", "UIParent")

---------------------------------------------------------------------------
-- Events / timers / time
---------------------------------------------------------------------------
function GetTime() return M.time end

EventRegistry = {}
function EventRegistry:RegisterFrameEventAndCallback(event, cb, owner)
    M.events[event] = M.events[event] or {}
    table.insert(M.events[event], { cb = cb, owner = owner })
end

function M.FireEvent(event, ...)
    for _, e in ipairs(M.events[event] or {}) do
        e.cb(e.owner, ...)
    end
end

C_Timer = {
    After = function(delay, fn)
        table.insert(M.timers, { at = M.time + delay, fn = fn })
    end,
}

-- Advance mock time in small steps, firing due C_Timer callbacks and every
-- registered OnUpdate script along the way (like the game's frame loop).
function M.Advance(total, step)
    step = step or 0.016
    local target = M.time + total
    while M.time < target do
        M.time = math.min(M.time + step, target)
        local i = 1
        while i <= #M.timers do
            local t = M.timers[i]
            if t.at <= M.time then
                table.remove(M.timers, i)
                t.fn()
                i = 1  -- restart: fn may have queued/removed timers
            else
                i = i + 1
            end
        end
        for _, h in ipairs(M.onUpdate) do
            h.fn(h.frame, step)
        end
    end
end

---------------------------------------------------------------------------
-- Units / group
---------------------------------------------------------------------------
function UnitExists(u) return M.units[u] ~= nil end
function UnitGUID(u) return M.units[u] and M.units[u].guid end
function UnitName(u) return M.units[u] and M.units[u].name end
function UnitClass(u)
    local d = M.units[u]
    if d then return d.class, d.class end
end

LE_PARTY_CATEGORY_INSTANCE = 2
function IsInGroup(category)
    if category == LE_PARTY_CATEGORY_INSTANCE then return M.instanceGroup end
    return true
end
function IsInInstance() return M.instanceType ~= "none", M.instanceType end

function Ambiguate(name, mode) return (name:gsub("%-.*$", "")) end

function NotifyInspect(unit) M.lastInspect = unit end
function CanInspect(unit) return true end
function GetInspectSpecialization(unit)
    return M.units[unit] and M.units[unit].specID or 0
end

---------------------------------------------------------------------------
-- Spells / secrets
---------------------------------------------------------------------------
function issecretvalue(v) return M.secrets[v] == true end

C_Secrets = {
    ShouldAurasBeSecret = function()
        if M.auraSecretError then error("mock aura secrecy failure") end
        return M.aurasSecret
    end,
}

C_Spell = {
    GetSpellTexture = function(spellID) return 136075 end,
    GetSpellCooldown = function(spellID)
        local cd = M.cooldowns[spellID]
        if cd then return { startTime = cd.start, duration = cd.duration } end
        return { startTime = 0, duration = 0 }
    end,
}

Enum = { SpellBookSpellBank = { Player = 0, Pet = 1 } }
C_SpellBook = {
    IsSpellKnown = function(spellID, spellBank)
        return M.knownSpells[spellID] == true
    end,
}

function IsSpellKnown(spellID, isPet) return M.knownSpells[spellID] == true end
function IsPlayerSpell(spellID) return M.knownSpells[spellID] == true end

---------------------------------------------------------------------------
-- Chat / addon messages
---------------------------------------------------------------------------
C_ChatInfo = {
    RegisterAddonMessagePrefix = function(prefix) return true end,
    SendAddonMessage = function(prefix, msg, chan, target)
        table.insert(M.sentMessages, { prefix = prefix, msg = msg, chan = chan, target = target })
        local result = M.sendResults[chan]
        if result == nil then result = 0 end
        if M.legacyAddonReturn then return result == 0, result end
        return result
    end,
}

---------------------------------------------------------------------------
-- UI misc
---------------------------------------------------------------------------
RAID_CLASS_COLORS = setmetatable({}, {
    __index = function() return { r = 1, g = 1, b = 1 } end,
})

function UIFrameFadeIn(frame, t, from, to) end
function UIFrameFade(frame, info)
    if info and info.finishedFunc then info.finishedFunc() end
end

SlashCmdList = {}

---------------------------------------------------------------------------
-- Lua extensions Blizzard adds to its Lua 5.1
---------------------------------------------------------------------------
function wipe(t)
    for k in pairs(t) do t[k] = nil end
    return t
end

function strsplit(delim, s, pieces)
    local out, from = {}, 1
    while true do
        if pieces and #out == pieces - 1 then
            out[#out + 1] = s:sub(from)
            break
        end
        local pos = s:find(delim, from, true)
        if not pos then
            out[#out + 1] = s:sub(from)
            break
        end
        out[#out + 1] = s:sub(from, pos - 1)
        from = pos + #delim
    end
    return table.unpack(out)
end

function string.trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

date = os.date

-- Capture addon print() output for assertions
function print(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
    table.insert(M.prints, table.concat(parts, " "))
end
