# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

KickTracker is a World of Warcraft addon (patch 12.1 "Midnight: Curse of Ula'tek") that displays a movable frame tracking interrupt/kick cooldowns for the player and party members, primarily for Mythic+ use. It's two files: `KickTracker/KickTracker.lua` (all logic) and `KickTracker/KickTracker.toc` (addon manifest). There is no compilation step — the game client loads the `.lua` file directly per the `.toc`.

## Commands

Syntax check (Lua 5.4 parser from `winget install DEVCOM.Lua`, checking Lua 5.1/WoW source — catches syntax errors only):

```
"C:\Users\hAndreX3\AppData\Local\Programs\Lua\bin\luac.exe" -p "KickTracker\KickTracker.lua"
```

Offline behavioral tests — `tests/wow_mock.lua` stubs just enough of the WoW API (widgets, EventRegistry, C_Timer with a steppable clock, units/roster, secrets via `MOCK.secrets`, addon messages) for `tests/test_kicktracker.lua` to load the **real** addon file, fire fake events, and assert on observable output (broadcast messages, debug prints, row FontString text, frame shown-state). Run from the `tests/` directory:

```
cd tests
"C:\Users\hAndreX3\AppData\Local\Programs\Lua\bin\lua.exe" test_kicktracker.lua
"C:\Users\hAndreX3\AppData\Local\Programs\Lua\bin\lua.exe" test_mythic_plus.lua
```

The suite covers all four detection layers, the 12.1 secret-aura fail-closed gate, the debounce/estimate-upgrade logic, correlation ambiguity discards, whisper spoof rejection, reset, and visibility gating. Extend it when touching detection logic — it has already caught real bugs (misattributed correlation broadcasts, reset re-counting an active cooldown). What it *cannot* verify is Blizzard's actual 12.1 event delivery (which spellcast payloads arrive secret where) — that needs an in-game run; the mock encodes assumptions, not ground truth. For that, all meaningful detection diagnostics flow through `Diag()`: `/kt debug` prints them to chat live, and `/kt log` silently records them (timestamped, capped at `LOG_MAX_LINES`) into `KickTrackerDB.log`, which WoW writes to `WTF\Account\<ACCOUNT>\SavedVariables\KickTracker.lua` on logout//reload — `PLAYTEST-INSTRUCTIONS.txt` is the user-facing runbook for this. `DiagChat()` is the chat-only variant for per-cast noise that would drown the log.

## Architecture

### Four-layer, debounced interrupt detection

Midnight's "secret values" system makes `COMBAT_LOG_EVENT_UNFILTERED` unregisterable and makes `UNIT_SPELLCAST_SUCCEEDED` payloads secret for units other than the player in restricted contexts (this is *context-dependent*: normal dungeons often deliver readable payloads, Mythic+/rated content does not). No single event reliably sees every party member's kicks, so detection is layered, and all layers converge on one function:

1. **`UNIT_SPELLCAST_SUCCEEDED`** — reliable for `player`/`pet` always; for party units, reliable outside M+ and secret inside it. The handler checks `issecretvalue(unit)` and `issecretvalue(spellID)` **separately**, since only one half may be secret — a secret `unit` means the event is a dead end, but a secret `spellID` with a readable `unit` can feed layer 4 (below). `PET_OWNER` remaps pet-cast interrupts (Warlock Spell Lock/Axe Toss) back to the owning player's unit token, only *after* the unit-secrecy check. Patch 12.1 also conditionally secrets `UnitClass` and `GetInspectSpecialization`; all roster/spec reads go through open-value guards and unknown values are retried later.
2. **Own-cooldown polling** (`PollOwnCooldowns`, driven off `OnUpdate` at `POLL_INTERVAL`) — reads `C_Spell.GetSpellCooldown` on the interrupts the player actually knows (`ScanOwnInterrupts`, re-run on `SPELLS_CHANGED`). Own cooldown data stays readable even in M+, so this is what keeps the player's own kicks accurate when layer 1 goes dark, and it also yields the *real talented* cooldown duration instead of the baseline table value.
3. **Group sync** — each client broadcasts its own kicks over the `KICKTRK` addon-message prefix as `"spellID:GUID[:remaining]"` (GUID-keyed specifically to avoid cross-realm name-matching bugs). The optional third field is sent once own-cooldown polling observes the real talented/spec-specific remaining cooldown; the original two-field payload is still accepted. `BroadcastKick` tries `INSTANCE_CHAT`/`PARTY` first and falls back to whispering each party member individually if the group channel is locked down. Receivers trust `PARTY`/`INSTANCE_CHAT`/`RAID` outright; a `WHISPER` is only trusted if the sender's name *and* GUID both match the roster entry the message claims to be from (`CHAT_MSG_ADDON` handler) — otherwise a stranger could whisper a fake cooldown at you.
4. **Correlation** (best-effort, for party members who *don't* run KickTracker) — when layer 1's `spellID` is secret but `unit` isn't, the cast can be recorded as a timestamped signal (`PushPartyCastSignal`). Separately, `UNIT_SPELLCAST_INTERRUPTED` on nameplate units and readable `UNIT_AURA` events are recorded as "mob got interrupted" / "suppress — this was a proc, not a kick" signals. `ResolveCorrelation` (deferred `CORREL_DEFER` after any signal) credits a kick only when exactly one party cast lines up with exactly one nameplate interrupt within `CORREL_WINDOW`, with no aura change on that nameplate within `AURA_SUPPRESS_WIN` of it, and exactly one candidate caster — ambiguous cases (0 or 2+ interrupts, 2+ candidate casters) are discarded rather than guessed. In 12.1 restricted contexts `UNIT_AURA` has a fully secret payload, so `AurasAreSecret` disables correlation and fails closed if the secrecy query errors; group sync is the only exact party-member source there. Since the real spell is unknowable in unrestricted correlation, `GuessInterruptSpell` supplies a class-level default (`CLASS_INTERRUPT_GUESS`), refined to the exact spell for Hunter/Druid via inspection. Correlation-sourced rows are marked `data.isEstimate = true`, shown as a `~` prefix on the timer in `UpdateDisplay`.

All four layers call `RecordKick(sourceGUID, spellID, cdEndOverride, isEstimate)`, which owns a 2-second debounce window (`data.lastKickAt`) so the same real kick detected twice (e.g. cast event + poll, correlation + sync echo) doesn't double-count. A duplicate detection still refines state: a more accurate `cdEndOverride` (the talented CD from whoever actually cast it) updates the displayed timer, and a **non-estimate** duplicate always clears a prior estimate's `isEstimate` flag and corrects `spellID` if the guess was wrong — confirmed detections (layers 1/3) outrank guesses (layer 4) regardless of arrival order.

### Data model

`playerData[guid]` is the single source of truth: `{ name, class, kicks, cdEnd, spellID, unit, lastKickAt, seenCD, readyPending, isEstimate }`. `seenCD[spellID]` remembers the highest cooldown-end timestamp already counted for that spell, so `PollOwnCooldowns` never re-records an in-progress cooldown as a new kick. `RefreshRoster` (on `PLAYER_ENTERING_WORLD`/`GROUP_ROSTER_UPDATE`) adds/prunes entries against `player`+`party1..4`, and also queues Hunter/Druid party members for spec inspection (`specCache[guid]`, cleared when they leave the roster); entries can also be created ad hoc by `UNIT_SPELLCAST_SUCCEEDED` (e.g. solo play) or by an incoming sync message.

### UI: fixed 5-row pool, event-driven + per-frame redraw

`rows[1..5]` are pre-created once in `CreateMainFrame`; `UpdateDisplay` (forward-declared local, not global — don't reintroduce a global `UpdateDisplay_`) re-sorts `playerData` into them every call. Sort order is "soonest ready first" (`EntryCompare`): ready/never-kicked players first alphabetically, then cooling players by ascending remaining CD — this determines who occupies the top row, not insertion order. `OnUpdate` calls both `PollOwnCooldowns` (throttled to `POLL_INTERVAL`) and `UpdateDisplay` (every frame, only while the frame is shown) for smooth bar animation; row widgets cache their last-set text/icon (`row.lastLabel`, `row.lastIconSpell`) to avoid redundant `SetText`/`SetTexture` calls every frame.

The frame auto-shows/hides based on `InTrackedInstance()` (`IsInInstance()` returning type `"party"`, which covers normal/heroic/Mythic+ dungeons uniformly) unless `manualOverride` (`/kt show` / `/kt hide`) is set; the override is cleared on the next `PLAYER_ENTERING_WORLD` (i.e., next loading screen).

### Event registration convention

All game events go through `EventRegistry:RegisterFrameEventAndCallback(eventName, callback, eventFrame)` — never `frame:RegisterEvent()`. Per the code comments, `RegisterCallback()` is reserved for custom UI callback events (e.g. `MountJournal.OnShow`), and using it for real frame events is what silently breaks detection. Callback signature is `(owner, ...eventPayload)`, where `owner` is the `eventFrame` object, not a unit.
