# ins_votes — Player Voting Plugin for Insurgency: MIC

A lightweight SourceMod player voting plugin (`!vote`) designed for *Insurgency: Modern Infantry Combat* (Source 2006) servers running `insbots`.

## Features
- **Single non-conflicting command:** `!vote` / `/vote` (`sm_vote`) opens a 3-category menu (coexists cleanly alongside SourceMod's stock `basevotes.smx`, with no forced keybinds).
- **Kick Player (30-min temp ban):**
  - Lists only active play-team human players (excludes bots, spectators/unassigned, self, and immune admins via `CanUserTarget`).
  - Excludes the target from voting on their own kick.
  - By default, eligible voters who don't vote count as No (`sm_insvote_nonvote_as_no 1`), and votes end early as soon as the outcome is mathematically decided.
  - **Anti-evasion:** captures SteamID and IP at vote start and falls back to `BanIdentity` if the target disconnects mid-vote.
  - **SourceBans++ compatible:** uses `SBPP_BanPlayer` (and `sm_addban`/`sm_banip` for mid-vote disconnect evasion) attributed to Console (`0`) when `sbpp_main.smx` is loaded so bans sync across all connected servers (toggleable to local-only via `sm_insvote_ban_sourcebans 0`).
- **Live Tally & Caller Auto-Yes:**
  - Starting a vote automatically casts a `Yes` vote for the caller and keeps a live-updating Yes/No panel on screen (without revealing voter names; weapon keys `1`–`9` stay free after voting, press `0` to dismiss).
  - Active play teams (`1` & `2`) only: non-admin spectators/unassigned players cannot start votes and are excluded from the eligible voter pool.
- **Bot Difficulty (`Easy`, `Normal`, `Hard`, `Hell`):**
  - Integrates with `insbots` (`insbot difficulty_raw` / `insbot difficulty <preset>`).
  - Tags and disables the currently active preset; hides itself automatically if `insbots` is not loaded.
  - Applies for the current map only (`server.cfg` restores your default on map change).
- **Change Map Immediately:**
  - Reads maps via SourceMod's `ReadMapList` (`"ins_votes"` in `maplists.cfg` → `mapcycle.txt` → `maps/`), excluding the current map.
  - Announces the result in chat + hint text before calling `ForceChangeLevel`.
- **Localized:** English and Russian (`translations/ins_votes.phrases.txt`).

## Installation
1. Copy `ins_votes.smx` → `insurgency/addons/sourcemod/plugins/ins_votes.smx`
2. Copy `translations/ins_votes.phrases.txt` → `insurgency/addons/sourcemod/translations/ins_votes.phrases.txt`
3. Optional: add an `"ins_votes"` section to `insurgency/addons/sourcemod/configs/maplists.cfg` (otherwise it uses `mapcycle.txt`).

## ConVars (`cfg/sourcemod/ins_votes.cfg`)

| ConVar | Default | Description |
|---|---:|---|
| `sm_insvote_enabled` | `1` | Enable/disable `!vote` |
| `sm_insvote_duration` | `20` | Vote duration (seconds) |
| `sm_insvote_ratio` | `0.60` | Minimum Yes fraction for Difficulty/Map |
| `sm_insvote_kick_ratio` | `0.65` | Minimum Yes fraction for Kick |
| `sm_insvote_min_turnout` | `0.50` | Minimum fraction of eligible humans who must vote (when `nonvote_as_no` is off for that vote) |
| `sm_insvote_nonvote_as_no` | `1` | Count non-voters as No (`0` = off, `1` = kick only, `2` = all votes) |
| `sm_insvote_cooldown` | `45` | Global cooldown (seconds) after any vote finishes |
| `sm_insvote_fail_cooldown` | `120` | Caller cooldown (seconds) after a failed vote |
| `sm_insvote_kick_target_cooldown` | `180` | Target cooldown (seconds) after a failed kick vote |
| `sm_insvote_map_delay` | `60` | Map-start grace period (seconds) before map votes unlock |
| `sm_insvote_map_change_delay` | `3.0` | Countdown (seconds) before `ForceChangeLevel` |
| `sm_insvote_kick_min_humans` | `3` | Minimum eligible humans required to start a kick vote |
| `sm_insvote_kick_teamonly` | `0` | `0` = all humans vote on kicks, `1` = target's team only |
| `sm_insvote_ban_time` | `30` | Temporary ban duration in minutes (`0` = kick only) |
| `sm_insvote_ban_sourcebans` | `1` | `1` = use SourceBans++ (`SBPP_BanPlayer` / `sm_addban`) when loaded for network-wide bans, `0` = local server only |

Admins with `ADMFLAG_VOTE` (overrideable via `sm_insvote_bypass`) bypass cooldowns and map-start grace periods.
