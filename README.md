# KickTracker

KickTracker is a World of Warcraft addon that tracks party-member interrupt ability usage and displays cooldown availability in a movable frame. A used interrupt is tracked even when it misses, because the ability is still unavailable until its cooldown ends.

## Installation

Copy the `KickTracker` folder into your WoW AddOns directory, usually:

```text
World of Warcraft\_retail_\Interface\AddOns\
```

Reload the UI or restart the game after installing.

## Party tracking in patch 12.1

KickTracker tracks your own interrupts locally. It tracks party members exactly when they also run KickTracker, using addon-message synchronization.

Patch 12.1 makes `UNIT_AURA` payloads fully secret in restricted combat. KickTracker therefore disables its best-effort party-cast correlation in those contexts because it can no longer reject proc/CC false positives safely. For complete Mythic+, encounter, and PvP-party coverage, every party member must install and enable the addon.

## Commands

- `/kt reset` — reset kick counts
- `/kt show` / `/kt hide` — show or hide the frame
- `/kt lock` — lock or unlock the frame position
- `/kt debug` — toggle diagnostic messages
- `/kt log` — capture diagnostics for troubleshooting
