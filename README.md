# KickTracker

KickTracker is a World of Warcraft addon that tracks party-member interrupts and displays their cooldowns in a movable frame.

## Installation

Copy the `KickTracker` folder into your WoW AddOns directory, usually:

```text
World of Warcraft\_retail_\Interface\AddOns\
```

Reload the UI or restart the game after installing.

## Current testing limitation

**Current testing suggests that KickTracker is not working reliably at the moment when the other party members do not also have the addon installed.** For the most accurate tracking, all party members should install and enable KickTracker.

This behaviour is still being investigated and may change in a future version.

## Commands

- `/kt reset` — reset kick counts
- `/kt show` / `/kt hide` — show or hide the frame
- `/kt lock` — lock or unlock the frame position
- `/kt debug` — toggle diagnostic messages
- `/kt log` — capture diagnostics for troubleshooting
