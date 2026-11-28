# Comms_s2m

Mute, gag and silence for CS2 servers as one [Source2Mod](https://source2mod.net) SourcePawn plugin: voice, chat or both, for the session or for a time, the timed ones kept in a database through Source2Mod's SQL (SQLite out of the box, MySQL to share them between servers) — what SourceMod's basecomm does, with SourceComms' timed punishments. The plugin is `comms` (`comms.smx`).

## Install

Drop the release's `addons/source2mod` next to the other Source2Mod files:

- `plugins/comms.smx`
- `translations/comms.phrases.txt`

Then give your admins the permission `admin.comms` (and `admin.comms.permanent` for punishments that never end) in `addons/source2mod/configs/permissions.json`.

Timed punishments go into the table `s2m_comms` of the `default` connection of `addons/source2mod/configs/databases.json` (SQLite `data/source2mod.sq3` unless you change it); the plugin creates the table. Without a database, punishments without a time still work.

On the first start Source2Mod writes `addons/source2mod/configs/comms/config.json`; a change to it is picked up while the server runs.

| Key | Default | |
|---|---|---|
| `Database` | `default` | the connection of `configs/databases.json` |
| `RefreshSeconds` | `60` | how often the punishments in force are read again (other servers' ones, lifts) |
| `Activity/Enabled` | `true` | tell everybody in chat who was muted or gagged |
| `Activity/ShowNames` | `true` | name the admin in it; `false` shows `ADMIN` |

## Commands

Each is `sm_<name>` on the console, as in SourceMod, and `!<name>` / `/<name>` in chat (also without the prefix on the console).

| Command | | Permission |
|---|---|---|
| `sm_mute <target> [time] [reason]` | no voice | `admin.comms` |
| `sm_gag <target> [time] [reason]` | no chat | `admin.comms` |
| `sm_silence <target> [time] [reason]` | neither | `admin.comms` |
| `sm_unmute`, `sm_ungag`, `sm_unsilence <target\|steamid>` | lift it: players on the server, or a SteamID (any form) for somebody who left | `admin.comms` |
| `sm_comms` | who on the server is muted or gagged, and for how long, in the console | `admin.comms` |

The time is minutes, or `30m`, `2h`, `1d`, `1w`; `0` is for good and takes `admin.comms.permanent` (the server console may). Without a time the punishment lasts until the player leaves, as in SourceMod's basecomm; a second argument that is no time starts the reason. Targeting and immunity are the core's, so `@t` or `@all` work too.

## How it works

- Voice: Source2Mod's voice flags (`Muted`); a mute wins over what the game or another plugin would let through. The core drops the flags when a player leaves, and the plugin sets them again when they come back.
- Chat: a gagged player's line is dropped and they are told why and for how long. A `!command` still runs; only the line does not show.
- Timed punishments are kept in memory, read from the database at the start, on every map and every `RefreshSeconds`, and once more for each player who comes in, for one another server wrote since. A player is told when theirs runs out.
- A lift marks the row (`removed`, `removed_by`) instead of deleting it. Every punishment and lift is logged with the admin's SteamID.

## Build

Against the Source2Mod SDK (`SOURCE2MOD_SDK`), same as the other Source2Mod plugins:

```bash
export SOURCE2MOD_SDK=/path/to/source2mod-sdk
# CMake
cmake -S . -B build -G Ninja && cmake --build build
# AMBuild (what the CI uses)
mkdir build && cd build && python ../configure.py && ambuild
```

The include set and spcomp come from the SDK (`SPCOMP` overrides spcomp). The plugin lands in `build/addons/source2mod/plugins/comms.smx`, the phrases next to it in `translations/`.

A line appended to `pushbuild.txt` on `main` makes the CI cut the next tag and publish the release (one archive: a `.smx` is the same on Linux and Windows).

## Translations

`translations/comms.phrases.txt` has every language of the core's `configs/languages.cfg` — the 32 SourceMod shipped for CS:GO, English and Czech included — in that one file; the targeting errors come from the core's `common.phrases`. A language of your own goes next to them in each phrase; a phrase it lacks falls back to English.

## License

GPLv3, with the same linking exception as Source2Mod. See `LICENSE`.
