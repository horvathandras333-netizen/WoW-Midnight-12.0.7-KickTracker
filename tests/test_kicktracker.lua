-- test_kicktracker.lua
-- Offline behavioral tests for KickTracker.lua: loads the real addon file
-- against wow_mock.lua and drives its event handlers, asserting on the
-- observable outputs (frame state, broadcast messages, debug prints, row
-- text). Run with any Lua 5.x:
--   lua test_kicktracker.lua       (from the tests/ directory)
--
-- What this can NOT verify: Blizzard's actual event delivery in 12.1
-- (whether spellcast events fire for nameplate units, which payloads arrive
-- secret in which content). Those need /kt debug in a real M+ run.

local scriptDir = (arg and arg[0] or ""):match("^(.*[/\\])") or ""
dofile(scriptDir .. "wow_mock.lua")
local M = MOCK

---------------------------------------------------------------------------
-- Test scaffolding
---------------------------------------------------------------------------
local passed, failed = 0, 0
local function check(cond, label)
    if cond then
        passed = passed + 1
        M.realprint("PASS  " .. label)
    else
        failed = failed + 1
        M.realprint("FAIL  " .. label)
    end
end

local function findPrint(pattern)
    for _, line in ipairs(M.prints) do
        if line:find(pattern) then return line end
    end
    return nil
end

local function clearPrints() wipe(M.prints) end

local function anyRowText(pattern)
    for _, fs in ipairs(M.fontstrings) do
        if type(fs.__text) == "string" and fs.__text:find(pattern) then
            return fs.__text
        end
    end
    return nil
end

---------------------------------------------------------------------------
-- World setup: player (Shaman) + mage + warrior + feral druid, in a dungeon
---------------------------------------------------------------------------
M.units = {
    player = { guid = "Player-1-ME", name = "Memfx",  class = "SHAMAN" },
    party1 = { guid = "Player-1-P1", name = "Alice",  class = "MAGE" },
    party2 = { guid = "Player-1-P2", name = "Bob",    class = "WARRIOR" },
    party3 = { guid = "Player-1-P3", name = "Cleo",   class = "DRUID", specID = 103 },
}
M.knownSpells[57994] = true  -- player knows Wind Shear
M.instanceType = "party"

dofile(scriptDir .. "../KickTracker/KickTracker.lua")

---------------------------------------------------------------------------
-- Boot
---------------------------------------------------------------------------
M.FireEvent("ADDON_LOADED", "KickTracker")
M.FireEvent("PLAYER_ENTERING_WORLD")

check(KickTrackerFrame ~= nil, "boot: main frame created")
check(KickTrackerFrame.__shown == true, "boot: frame auto-shown inside dungeon")
check(M.lastInspect == "party3", "boot: druid (multi-interrupt class) queued for spec inspection")

M.FireEvent("INSPECT_READY", "Player-1-P3")  -- resolves Cleo's spec (103 Feral)

-- Patch 12.1 can return secret class/spec values for secret unit identities.
-- Roster refresh and inspection must tolerate them without branching on a
-- secret or indexing a lookup table with one.
local IDENTITY_SECRET = setmetatable({}, { __tostring = function() return "<identity-secret>" end })
M.secrets[IDENTITY_SECRET] = true
M.units.party4 = { guid = "Player-1-P4", name = "Dana", class = IDENTITY_SECRET, specID = 102 }
M.FireEvent("GROUP_ROSTER_UPDATE")
check(M.lastInspect == "party3", "12.1 identity secrecy: secret class is not inspected or indexed")

M.units.party4.class = "DRUID"
M.units.party4.specID = IDENTITY_SECRET
M.FireEvent("GROUP_ROSTER_UPDATE")
check(M.lastInspect == "party4", "12.1 identity secrecy: readable class can queue inspection")
M.FireEvent("INSPECT_READY", "Player-1-P4")
check(true, "12.1 identity secrecy: secret inspection result is safely ignored")
M.units.party4 = nil
M.FireEvent("GROUP_ROSTER_UPDATE")

SlashCmdList["KICKTRACKER"]("debug")  -- observable diagnostics from here on

---------------------------------------------------------------------------
-- T1: own kick — direct event, single broadcast, poll refinement
---------------------------------------------------------------------------
clearPrints()
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "player", "cast-1", 57994, 1)

check(#M.sentMessages == 1 and M.sentMessages[1].msg == "57994:Player-1-ME"
      and M.sentMessages[1].chan == "PARTY",
      "own kick: broadcast exactly once, own GUID, PARTY channel")

-- talented CD (13s > 12s baseline) appears on the real cooldown API;
-- the poll must refine the timer WITHOUT recounting or rebroadcasting
M.cooldowns[57994] = { start = M.time, duration = 13 }
M.Advance(0.6)
check(findPrint("poll detected own kick") ~= nil, "own kick: poll saw the talented cooldown")
check(#M.sentMessages == 2 and M.sentMessages[2].msg:find("^57994:Player%-1%-ME:%d+%.%d+$") ~= nil,
      "own kick: poll broadcast the measured cooldown refinement")
check(anyRowText("Memfx  %(1%)") ~= nil, "own kick: counted exactly once")

---------------------------------------------------------------------------
-- T2: correlation — party member without the addon, inside M+
---------------------------------------------------------------------------
M.Advance(3)  -- clear debounce windows
clearPrints()
local SECRET = setmetatable({}, { __tostring = function() return "<secret>" end })
M.secrets[SECRET] = true

M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "party2", "cast-2", SECRET, 2)
M.FireEvent("UNIT_SPELLCAST_INTERRUPTED", "nameplate3")
M.Advance(0.1)

check(findPrint("correlation match: party2 interrupted nameplate3") ~= nil,
      "correlation: single cast + single interrupt credited to party2")
check(#M.sentMessages == 2, "correlation: guess NOT broadcast (would misattribute to us)")
check(anyRowText("Bob  %(1%)") ~= nil, "correlation: Bob's kick counted")
check(anyRowText("^~") ~= nil, "correlation: row marked as estimate (~ prefix)")

---------------------------------------------------------------------------
-- T3: confirmed sync upgrades the estimate
---------------------------------------------------------------------------
M.FireEvent("CHAT_MSG_ADDON", "KICKTRK", "6552:Player-1-P2", "PARTY", "Bob-SomeRealm")
M.Advance(0.05)

check(findPrint("group sync kick from Bob") ~= nil, "sync: Bob's own broadcast accepted")
check(anyRowText("^~") == nil, "sync: estimate marker cleared by confirmed detection")
check(anyRowText("Bob  %(2%)") == nil, "sync: debounced — same kick not double-counted")

M.FireEvent("CHAT_MSG_ADDON", "KICKTRK", "6552:Player-1-P2:9.50", "PARTY", "Bob-SomeRealm")
M.Advance(0.05)
check(anyRowText("^9%.") ~= nil, "sync: measured cooldown refinement updates the receiver")
check(anyRowText("Bob  %(2%)") == nil, "sync: cooldown refinement does not increment the count")

---------------------------------------------------------------------------
-- T4: spec-refined guess for the druid
---------------------------------------------------------------------------
M.Advance(3)
clearPrints()
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "party3", "cast-3", SECRET, 3)
M.FireEvent("UNIT_SPELLCAST_INTERRUPTED", "nameplate4")
M.Advance(0.1)

check(findPrint("guessed spellID=106839") ~= nil,
      "correlation: druid guess refined to Skull Bash via inspected spec (not class default Solar Beam)")

---------------------------------------------------------------------------
-- T5: ambiguity is discarded, never guessed
---------------------------------------------------------------------------
M.Advance(3)
clearPrints()
-- two candidate casters, one interrupt
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "party1", "cast-4", SECRET, 4)
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "party2", "cast-5", SECRET, 5)
M.FireEvent("UNIT_SPELLCAST_INTERRUPTED", "nameplate5")
M.Advance(0.1)
check(findPrint("ambiguous, discarded") ~= nil, "ambiguity: two candidate casters discarded")
check(findPrint("correlation match") == nil, "ambiguity: no kick credited")

-- one caster, two simultaneous interrupts = AoE CC
M.Advance(3)
clearPrints()
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "party1", "cast-6", SECRET, 6)
M.FireEvent("UNIT_SPELLCAST_INTERRUPTED", "nameplate6")
M.FireEvent("UNIT_SPELLCAST_INTERRUPTED", "nameplate7")
M.Advance(0.1)
check(findPrint("treated as AoE CC and discarded") ~= nil, "AoE CC: multiple interrupts discarded")

-- aura changing on the same nameplate at the same instant = proc, not kick
M.Advance(3)
clearPrints()
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "party1", "cast-7", SECRET, 7)
M.FireEvent("UNIT_SPELLCAST_INTERRUPTED", "nameplate8")
M.FireEvent("UNIT_AURA", "nameplate8")
M.Advance(0.1)
check(findPrint("correlation suppressed") ~= nil, "aura suppression: simultaneous aura change vetoes the match")

-- 12.1 makes UNIT_AURA's whole payload secret in restricted contexts. The
-- correlation layer must fail closed there; accepting an interrupt without
-- the aura/proc veto would generate false positives.
M.Advance(3)
clearPrints()
M.aurasSecret = true
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "party1", "cast-7b", SECRET, 71)
M.FireEvent("UNIT_SPELLCAST_INTERRUPTED", "nameplate8b")
M.FireEvent("UNIT_AURA", SECRET)
M.Advance(0.1)
check(findPrint("correlation unavailable") ~= nil,
      "12.1 aura secrecy: correlation fails closed with an actionable diagnostic")
check(findPrint("correlation match") == nil,
      "12.1 aura secrecy: no unvetoed kick is guessed")
M.aurasSecret = false

M.Advance(3)
clearPrints()
M.auraSecretError = true
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "party1", "cast-7c", SECRET, 72)
M.FireEvent("UNIT_SPELLCAST_INTERRUPTED", "nameplate8c")
M.Advance(0.1)
check(findPrint("aura secrecy query failed; failing closed") ~= nil,
      "12.1 aura secrecy: API failure also fails closed")
check(findPrint("correlation match") == nil,
      "12.1 aura secrecy: API failure cannot create a kick guess")
M.auraSecretError = false

---------------------------------------------------------------------------
-- T6: whisper fallback validation
---------------------------------------------------------------------------
M.Advance(3)
clearPrints()
-- spoof: stranger whispers a kick claiming Bob's GUID
M.FireEvent("CHAT_MSG_ADDON", "KICKTRK", "6552:Player-1-P2", "WHISPER", "Mallory-Evil")
M.Advance(0.05)
check(findPrint("group sync kick") == nil, "whisper: spoofed sender (name/GUID mismatch) rejected")

-- legit: Bob himself whispers (group channel was locked down on his side)
M.FireEvent("CHAT_MSG_ADDON", "KICKTRK", "6552:Player-1-P2", "WHISPER", "Bob-SomeRealm")
M.Advance(0.05)
check(findPrint("group sync kick from Bob") ~= nil, "whisper: matching sender accepted")
check(anyRowText("Bob  %(2%)") ~= nil, "whisper: Bob's second kick counted")

---------------------------------------------------------------------------
-- T6b: /kt log records diagnostics to SavedVariables
---------------------------------------------------------------------------
M.Advance(3)
SlashCmdList["KICKTRACKER"]("log")
check(KickTrackerDB.logEnabled == true and KickTrackerDB.log ~= nil,
      "log: capture enabled with fresh log table")

M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "party2", "cast-8", SECRET, 8)
M.FireEvent("UNIT_SPELLCAST_INTERRUPTED", "nameplate9")
M.Advance(0.1)

local foundCast, foundMatch = false, false
for _, line in ipairs(KickTrackerDB.log) do
    if line:find("feeding correlation layer") then foundCast = true end
    if line:find("correlation match: party2 interrupted nameplate9") then foundMatch = true end
end
check(foundCast, "log: secret party cast recorded in log")
check(foundMatch, "log: correlation match recorded in log")

SlashCmdList["KICKTRACKER"]("log")
check(KickTrackerDB.logEnabled == nil, "log: capture toggles off")
check(KickTrackerDB.log[#KickTrackerDB.log]:find("session summary") ~= nil,
      "log: session summary appended as final line")

---------------------------------------------------------------------------
-- T7: reset + dungeon-gated visibility
---------------------------------------------------------------------------
SlashCmdList["KICKTRACKER"]("reset")
M.Advance(0.05)
check(anyRowText("%(%d+%)") == nil, "reset: all kick counts cleared")

M.instanceType = "none"
M.FireEvent("PLAYER_ENTERING_WORLD")
check(KickTrackerFrame.__shown == false, "visibility: frame hides on leaving the dungeon")

M.instanceType = "party"
M.FireEvent("PLAYER_ENTERING_WORLD")
check(KickTrackerFrame.__shown == true, "visibility: frame returns on entering a dungeon")

---------------------------------------------------------------------------
M.realprint(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
