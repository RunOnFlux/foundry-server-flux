# foundry-server-flux

FOUNDRY (the factory-building game by Channel 3 Entertainment, not Foundry VTT) dedicated server for Flux:
`runonflux/foundry-server-flux`.

Channel 3 ships the dedicated server for Windows only (Steam app 2915550, anonymous download), so the image
runs it under Wine 10.0 staging-tkg (the Wine of our V Rising, Enshrouded and Sons of the Forest images) on a
virtual display (Xvfb). Base `steamcmd/steamcmd:ubuntu-24`. PID 1 is a bash supervisor
(`flux-entrypoint.sh`); `flux-foundry` (`fluxfoundry.py`) holds every decision about the game's files and is
the hub's CLI. Written from scratch from what was measured on the real server; third-party images were
reference only.

- SteamCMD update of the Windows build on every start (anonymous), from the **branch the owner chose**
  (`public`, `experimental_...`, `legacy_...`), retried with `validate`, verified against the appmanifest.
  SteamCMD's depot cache is kept on the install volume (`flux-steam/depotcache`): it holds the installed build's
  manifest, which an update starts from and which Steam refuses an anonymous login once a newer build is public. An
  update that still ends `state is 0x6` is done once as a new install over the installed files (about 1.3 GB of
  download on top of the 2.4 GB install).
- `app.cfg` written from the environment and the hub's panel.
- **Saves on stop inside Docker's 10 s** (see "The stop"). It never sends that stop to a server that is still
  loading or that failed to load.
- **Never starts a new world over a save it cannot read**: state `needs-fix` with the way out.
- Worlds (a new world is always a new folder), import/export of a save, backups of the worlds, restore.
- Crash restart in place (5 in an hour, then exit 42), game-update following, optional daily restart.
- Players from A2S, or from the game's own log when A2S is silent (see "Players"), and a JSON status for the hub.
- **Settings the environment cannot fix are not a crash**: state `needs-fix`, nothing restarts.

## Volumes

| Path | What | Flux mount |
|---|---|---|
| `/mnt/foundry/server` | game install (2.4 GB), `app.cfg`, Wine prefix (`flux-wine`), game logs | `ml:` (local, never synced). Also `flux-logs/flux.log` (our supervisor log, 5 MB then one `.1`): local, never synced. |
| `/mnt/foundry/data` | `persistent/save/<world>/` (the autosave ring), `persistent/settings`, `flux/` (state, panel settings, backups) | `g:` primary |

## Ports (UDP)

Game port 3724 and query port 27015 (Steam A2S). Each can be changed with `FOUNDRY_GAME_PORT` and
`FOUNDRY_QUERY_PORT` (1024-65535, different from each other).

## Environment

Empty = unset. A value is applied the first time and again whenever it CHANGES from the value last applied,
so the hub's panel edits survive restarts.

| Variable | Writes | Default |
|---|---|---|
| `FOUNDRY_SERVER_NAME` | server_name (<= 100, no `=`) | `FOUNDRY Server` |
| `FOUNDRY_PASSWORD` | server_password (<= 40, no `=`); emptied after it was set = removed | none |
| `FOUNDRY_MAX_PLAYERS` | server_max_players 1-32 (the game's own help text gives 32) | 8 |
| `FOUNDRY_PUBLIC` | server_is_public (the Steam server browser) | false |
| `FOUNDRY_WORLD_NAME` | server_world_name (letters, digits, `.` `-` `_`, <= 40) | `FoundryWorld` |
| `FOUNDRY_AUTOSAVE_SECONDS` | autosave_interval 60-3600 | 300 |
| `FOUNDRY_PAUSE_WHEN_EMPTY` | pause_server_when_empty (line written only when on) | off |
| `FOUNDRY_REDUCE_CPU_WHEN_EMPTY` | reduce_server_cpu_usage_when_empty (line written only when on) | off |
| `FOUNDRY_MAX_TRANSFER_RATE` | max_transfer_rate in kB/s for save transfers to joining players, 64-65536 | game default |
| `FOUNDRY_MAP_SEED` | mapseed, written only while the world has no save | random |
| `FOUNDRY_BRANCH` | Steam branch: `public`, `experimental_update5`, `legacy_update_3_0`, ... | public |
| `FOUNDRY_SETTINGS_JSON` | any of the settings above as one JSON object, validated like the panel | none |
| `FOUNDRY_RESTART_TIME` | daily restart `HH:MM` (TZ, UTC if unset) | none |
| `SKIP_UPDATE` | do not run SteamCMD (an install must exist) | off |
| `FLUX_STOP_GRACE` / `FLUX_RESTART_GRACE` | seconds a stop / a planned restart may take | 8 / 60 |
| `FLUX_BACKUP_HOURS`, `FLUX_BACKUP_KEEP` | backup cadence and count | 6, 10 |
| `FLUX_RESTART_MAX_ATTEMPTS`, `FLUX_RESTART_WINDOW` | crash budget | 5 per 3600 s |

The game's settings file is `key=value` and its parser **rejects a value with a second `=`** (`Invalid arg
format: server_name=a=b`: the whole setting is dropped and the game goes on with its default). Spaces, quotes,
`#`, accents and punctuation all pass (measured on the real server). The image refuses an `=` in the name or
the password with a message, from the panel and from the environment (where it keeps the old value).

## Branches

Steam offers the server on `public` (build 23077596, 0.6.0.26518 on 2026-12-01), `experimental_update5`
(0.6.0.29455) and `legacy_update_1`, `legacy_update_2_2`, `legacy_update_3_0`. A client and a server must be
the same version, and an older build refuses a newer save. The image passes `-beta` and the branch name to
SteamCMD as **separate words**: `+app_update "2915550 -beta x"` as one quoted string installs the public
build whatever `x` is (measured: buildid 23077596 and no `BetaKey` in the appmanifest, with the unquoted form
giving buildid 27038313 and the BetaKey). After the install the appmanifest is read back and a branch that
is not the wanted one is said loudly and shown by the status (`branchMismatch`).

- Changing branch takes a backup of the worlds first (`before switching branch X to Y`, never rotated away).
- A branch Steam no longer offers (an experimental one ends when its update ships) runs **public** for that
  start and the state carries `branchUnavailable`, so a stale name never keeps a server down.
- The branches Steam offers are saved at each update step (`flux-foundry branch`).

## The worlds and the saves

A world is the folder `save/<server_world_name>/` and its saves are a ring of five files, `_autosave_0` to
`_autosave_4` (about 4.4 MB for an empty world): each save goes to the next slot and a start loads the
**newest by modification time**. A folder with no save is a new world (`mapseed` shapes it). The image
therefore never reuses a name for a new world: `new-world` needs a name that does not exist and `import-save`
only fills a world that does not exist and is not the one being played (its stop save would win over the
import). **World names are not case sensitive**: under Wine `Alpha` and `alpha` are one folder (measured: `new-world
alpha` loaded the world `Alpha`, and `delete-world Alpha` then deleted the world in play), so every comparison
ignores case, a name cannot end in a dot, and `use-world` stores the folder's real spelling. An import keeps the
archive's order of saves but not its times (an uploader east of UTC would keep the import "newer" than the
server's own saves for hours): they end just before now. It unpacks beside and renames into place, so a bad zip
leaves nothing behind.

**Playing from an older save** (`load-save`). The game loads the newest file by modification time whatever its name
(measured on 29455: a manual save named `togstart` loads too, the log says `Loading existing dedicated server save
file from World W: F.`), and then saves into the ring AFTER the slot it loaded: `_autosave_1` loaded, the next save
went to `_autosave_2` (over a newer one); a non-ring file loaded, the next went to `_autosave_0`. So the newer saves
are overwritten one by one as the game goes on. The restart's own stop save goes to the next slot too, which in a
full ring is the oldest file, the one a player most likely picks. Hence the copy aside at request time, and the
forced, kept backup ("before loading W/F") with the game stopped, which holds that stop save and the newer autosaves.

**A save the game cannot read.** The game logs `ERROR: Failed to load save file: world=W, save=F` and sits at
its main menu, not listening. It starts no new world, touches no file, and does not try an older autosave
either. The supervisor sets `needs-fix` (the message says what to do and the status has `loadFailed`), kills
the game without saving and waits for the panel. The ways out: `delete-save <world> <file>` (a safety backup
first; the autosave before it loads), `restore`, or a switch to the branch the save came from.

**A save from a NEWER game build than the server runs** (a world played on the experimental branch, the server
switched back to public). The older server does not say "Failed to load": its native loader crashes (exit 5),
about two seconds after printing `Loading savegame (CL: 29455), on version 26518.` (measured with the real
server). The supervisor reads that line and sets `needs-fix` with `loadFailed.reason = newer-save` and both
builds, instead of restarting the game in a loop until the budget ends the container. The way out is the
branch with that build or newer, or a restore.

## Players

The game answers A2S on the query port **only when `server_is_public` is true** (measured: private = silence,
public = an answer with the name, the build, the player count and the names). A private server's players are
counted from the game's log instead: `New client connected (id: N)` and `server_clientDisconnectCB, cID: N`
since the last ready line (`playersSource: "log"`, no names). That count is what the restart guards use
(`wait_for_empty`, the daily restart, the update wait), so they work for both. When the supervisor caps the live
log at 50 MB in the middle of a session (the last 5 MB go to `<time>-server.log`, the live file is emptied), the
newest of those files is read before it, but only while the server is running. The connect line also appears for
a client that connects and leaves at once (its disconnect line counts it out again).

## The stop

Docker (and FluxOS) give a container 10 s. On SIGTERM the supervisor sends SIGINT to the server, which under
Wine is a Ctrl+C: the game logs `GameRoot.OnApplicationQuit` and `Autosave created: <world>\_autosave_N`
about a second later. The supervisor waits for that line (`FLUX_SAVED_LINE`), gives the game 2 s more, and
kills it; if the line does not come in 8 s it kills anyway.

**The SIGINT is only sent once the server is up.** A quit during loading (or after a failed load) would write
whatever is in memory into the next ring slot, so a stop that arrives then waits for the grace and kills
without a save. A `kill -9` of the container loses what was played since the last save: the periodic
autosave (`autosave_interval`) did not fire in an empty server within 150 s in the test, so the stop save is
the one that is proven.

## For the hub

`flux-foundry status` (state, generation, world, ports, build, version, branch and wanted branch,
`branchMismatch`, players via A2S, `loadFailed`, pending restart/restore), `settings` / `set-settings '<json>'`,
`saves`, `use-world`, `load-save <world> <file> [modified]`, `new-world <name> [seed]`, `delete-world`, `delete-save <world> <file>`,
`import-save <zip> <world>`, `export-save <world> <zip>`, `branch` / `set-branch <name>`, `players`, `backups`,
`backup`, `restore <name>`, `restart`. States: `updating`, `starting`, `running`, `restarting`, `needs-fix`
(message names what to change), `crashed`, `stopped`. The game log is `/mnt/foundry/server/flux-logs/current.log`;
the container's stdout carries it too. The game has no RCON; the only admin commands are the in-game chat
ones (`/kick`, `/mute`) and a joining player's own account is not an admin of a dedicated server.

## Measured (build 26518 and 29455, Wine 10.0, 2026-12-01, 20-core host)

The image's own scripts around the real server (not the stand-in): a first start on EMPTY volumes (full 1.3 GB
download, Wine prefix) 99 s to `the server is up` on this link (50 s download, 20 s prefix, 17 s boot; 2.9 GB on the
install volume with the prefix), a start on an existing install 15-18 s,
`docker stop` 1.96 s with exit 0 and a new ring file, the reload of that world, a branch switch public to
experimental (backup first, 30 s delta download, version 0.6.0.29455 read back), a newer save on the older
build (needs-fix, no loop), a corrupt save (needs-fix, `delete-save`, the autosave before it loads). Idle empty server 3.2-3.3 GiB RAM and ~21 % of one core
(`docker stats`), with `pause_server_when_empty` on or off. Install 2.4 GB (1.3 GB download). A2S (public servers only) answers
with the build in the name (`<name> (v0.6.0.26518)`) and 32 as the maximum when none is set. SIGINT: save in
about 1 s, container exit 0. Not measured: RAM and CPU with players, a real client joining, a big factory's save time against the 8 s
stop budget, how a real client's co-op save imports (the file names of a manual save are not known).

## Versions

- 1.0.4: game updates install again: SteamCMD's depotcache is kept on the install volume (`flux-steam/depotcache`), an update that ends `state is 0x6` (Steam refuses an old build's manifest to an anonymous login) is retried once as a new install over the files (the `appmanifest` kept as `.pre-fresh` and put back if it does not finish), and a stop in the middle of that install leaves the old build's record put back.
- 1.0.3: before a load the world as it was left (its newest file, the restart's stop save) is also kept IN the world as
  `before_load_<UTC date>_<HHMM>`, so the save list offers it back with one Load (the picked file can reuse the ring
  name the stop save went to, and the list then showed that name with the old content). The newest 2 stay per world;
  `lastLoad.left` names it, `saves.keepsLeft` tells the panel.
- 1.0.2: `load-save <world> <file>` plays from an older save of a world (any file of it, a manual save too): the file
  is copied aside at once, and the next start takes a kept backup of the newer saves, puts the copy back and makes it
  the newest. An optional third word is the file's time as the panel showed it: a ring slot saved again since is
  refused. The backup before a load holds that world's WHOLE ring (the slot the game writes next is newer than
  the pick); the newest 3 of them are kept. `saves` also says `lastLoad` (made or not, and why, matched by `asked`).
  A `load-save` that arrives while a load is applied waits for the next start; `use-world` and `new-world` drop a
  pending load. `saves` says `loadSave` (the
  panel's Load buttons) and `loadPending`; a restore drops a pending load.
- 1.0.1: a stop while the Wine prefix is being made no longer leaves a broken prefix (it is checked by a marker and
  made again; the stop is handled at once); restoring a backup keeps the branch you chose now (it brings back worlds
  and settings, not the branch); a password is never written to a log; a text over its limit, or a password with a
  space at its ends, is refused instead of saved cut; players from the log are right when the log passed 4 MB; backups
  in the same second no longer collide, a full or read-only data volume gives a clean message (and a restore that
  cannot make its safety backup is not applied); world names are matched whatever the case in set-settings and
  export-save; an import picks the folder that holds the `_autosave_N` files; CI pins shellcheck and only publishes
  from main.
- 1.0.0: first release.
