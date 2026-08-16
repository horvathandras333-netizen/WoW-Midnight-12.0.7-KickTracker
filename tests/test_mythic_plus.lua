-- End-to-end simulation of the restrictions KickTracker encounters in M+.
-- This proves secret-safe control flow and addon behavior; only a real client
-- run can prove which events Blizzard actually delivers in a live key.

local scriptDir = (arg and arg[0] or ""):match("^(.*[/\\])") or ""
dofile(scriptDir .. "wow_mock.lua")
local M = MOCK

local passed, failed = 0, 0
local function check(condition, label)
    if condition then
        passed = passed + 1
        M.realprint("PASS  " .. label)
    else
        failed = failed + 1
        M.realprint("FAIL  " .. label)
    end
end

local function anyRowText(pattern)
    for _, fs in ipairs(M.fontstrings) do
        if type(fs.__text) == "string" and fs.__text:find(pattern) then
            return fs.__text
        end
    end
end

local function findPrint(pattern)
    for _, line in ipairs(M.prints) do
        if line:find(pattern) then return line end
    end
end

M.units = {
    player = { guid = "Player-MPLUS-ME", name = "Tank", class = "WARRIOR" },
    party1 = { guid = "Player-MPLUS-P1", name = "Mage", class = "MAGE" },
    party2 = { guid = "Player-MPLUS-P2", name = "Shaman", class = "SHAMAN" },
}
M.knownSpells[6552] = true
M.instanceType = "party"
M.aurasSecret = true

dofile(scriptDir .. "../KickTracker/KickTracker.lua")
M.FireEvent("ADDON_LOADED", "KickTracker")
M.FireEvent("PLAYER_ENTERING_WORLD")
SlashCmdList["KICKTRACKER"]("debug")

check(KickTrackerFrame and KickTrackerFrame.__shown,
      "M+: tracker loads and is visible in a party instance")

-- Current API form: a readable own cast broadcasts normally.
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "player", "mplus-own-1", 6552, 1)
check(#M.sentMessages == 1 and M.sentMessages[1].chan == "PARTY",
      "M+: own interrupt use broadcasts over PARTY")

-- The own cooldown remains readable and refines the synced duration.
M.cooldowns[6552] = { start = M.time, duration = 14 }
M.Advance(0.35)
check(#M.sentMessages == 2 and M.sentMessages[2].msg:find(":%d+%.%d+$"),
      "M+: own cooldown polling sends measured refinement")
check(anyRowText("Tank  %(1%)") ~= nil,
      "M+: direct event plus polling counts the own use once")

-- Party spell and aura payloads are secret. Correlation must fail closed,
-- and the fully secret UNIT_AURA payload must not throw.
local SECRET = setmetatable({}, { __tostring = function() return "<secret>" end })
M.secrets[SECRET] = true
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "party1", "mplus-party-secret", SECRET, 2)
M.FireEvent("UNIT_SPELLCAST_INTERRUPTED", "nameplate1")
M.FireEvent("UNIT_AURA", SECRET, SECRET)
M.Advance(0.1)
check(findPrint("correlation unavailable") ~= nil,
      "M+: secret aura context disables unsafe correlation")
check(anyRowText("Mage  %(1%)") == nil,
      "M+: secret signals do not create a false party kick")

-- Exact party data comes through group sync from another installed client.
M.FireEvent("CHAT_MSG_ADDON", "KICKTRK", "2139:Player-MPLUS-P1:21.50", "PARTY", "Mage-Realm")
M.Advance(0.05)
check(anyRowText("Mage  %(1%)") ~= nil,
      "M+: party sync records the group member")
check(anyRowText("^22s$") ~= nil,
      "M+: party sync displays the measured remote cooldown")

-- Confirm the compatibility-wrapper return shape does not trigger fallbacks.
M.Advance(3)
M.legacyAddonReturn = true
local beforeWrapped = #M.sentMessages
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "player", "mplus-own-2", 6552, 3)
check(#M.sentMessages == beforeWrapped + 1
      and M.sentMessages[#M.sentMessages].chan == "PARTY",
      "M+: wrapped success result does not cause duplicate fallback sends")

-- Lockdown result 11 must fall back to per-roster whispers.
M.Advance(3)
M.legacyAddonReturn = false
M.sendResults.PARTY = 11
M.sendResults.WHISPER = 0
local beforeLockdown = #M.sentMessages
M.FireEvent("UNIT_SPELLCAST_SUCCEEDED", "player", "mplus-own-3", 6552, 4)
local lockdownCalls = #M.sentMessages - beforeLockdown
check(lockdownCalls == 3,
      "M+: PARTY lockdown falls back to one whisper per party member")
check(M.sentMessages[#M.sentMessages - 1].chan == "WHISPER"
      and M.sentMessages[#M.sentMessages].chan == "WHISPER",
      "M+: lockdown fallback uses WHISPER transport")

M.realprint(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
