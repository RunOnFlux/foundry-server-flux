# CLAUDE.md

Guidance for Claude Code in this repository.

## What this is

A **Docker image repo**, not an application: the FOUNDRY dedicated server for Flux,
`runonflux/foundry-server-flux`. The server is **Windows-only** (Steam app 2915550, anonymous), so it runs
under Wine 10.0 staging-tkg (pinned by checksum) on Xvfb, like `~/work/sotf-server-flux` (this repo was
made from it), `~/work/vrising-server-flux` and `~/work/enshrouded-server-flux`. Not Foundry VTT.
Third-party images (luxusburg/docker-foundry, citizenbilly) were reference only, never shipped.

**PID 1 is `flux-entrypoint.sh`, never the game.** The game is a child, so a stop reaches us first.

## Commands

```bash
./tests/test-flux.sh                                   # unit tests (flux-lib.sh, fluxfoundry.py)
docker build --build-arg FLUX_IMAGE_VERSION=1.0.0 -t foundry-server-flux:local .
./tests/test-image.sh foundry-server-flux:local        # the scripts INSIDE the image, stand-in steamcmd + server
docker run --rm -v "$PWD:/m" -w /m koalaman/shellcheck:v0.11.0 -x scripts/*.sh tests/*.sh tests/image/*.sh .github/ci/*.sh
```

A change to what the image does bumps `VERSION` and adds a line under "Versions" in the README (a version tag
on Docker Hub is written once; the CI publishes `:latest` and the VERSION tag on every push to main).
A real-game test (~3.3 GB RAM idle) needs the install volume: see README "Measured".

## The files

- `scripts/flux-entrypoint.sh`: per generation restore, backup, `flux-foundry apply`, SteamCMD (branch-aware),
  Xvfb, Wine prefix, server; watcher (ready line, load failure, Steam build follow, daily restart), backupper,
  log capper.
- `scripts/fluxfoundry.py`: every rule about the server's files and the hub's commands. `merge_settings`
  is shared by the panel and `FOUNDRY_SETTINGS_JSON`.
- `scripts/flux-lib.sh`: helpers; sourcing it must stay side-effect free.
- `tests/image/in-container.sh`: stand-in steamcmd and server (a Python script named
  `FoundryDedicatedServer.exe`; Python because bash cannot trap a SIGINT that is ignored on entry in a
  background job).

## Things that will bite you (all measured on build 26518 unless noted)

- **`+app_update "2915550 -beta x"` as ONE quoted string installs the PUBLIC build** and says "fully installed":
  the appmanifest has the public buildid and no BetaKey. That is why a customer on luxusburg's image with
  `BETANAME=experimental_update5` stayed on 0.6.0.26518. Pass `-beta` and the name as SEPARATE words
  (`flux_beta_args`), and check `flux_installed_branch` after the install.
- **SteamCMD "Missing configuration"** on a fresh SteamCMD: `+app_info_update 1` and two `app_update`.
- **Steam refuses an anonymous login the manifest of any build but the public one**, and SteamCMD needs the installed
  build's manifest to update from it. So SteamCMD's `depotcache` is a link to `$FLUX_SERVER_DIR/flux-steam/depotcache`
  (it lives as long as the install it describes). An update that still ends `state is 0x6` is retried once as a new
  install over the files (the `appmanifest` kept as `.pre-fresh`, put back if it does not finish, a stop included; the
  `-beta` words stay in the command). `validate` does not help: it starts from the same manifest. It needs room for the
  download (1.3 GB) on top of the 2.4 GB install.
- **The save is a RING**: `save/<world>/_autosave_0` to `_autosave_4`; each save goes to the next slot and a
  start loads the NEWEST BY MTIME. A new world is a new folder name: never wipe or reuse one.
- **SIGINT saves in ~1 s** (`GameRoot.OnApplicationQuit`, then `Autosave created: <world>\_autosave_N`) but
  ONLY a server that is up should get it: during loading, or after a failed load, it would write the
  half-loaded world into the next ring slot. `stop_game` sends it only with the ready marker set; otherwise
  the stop waits for the grace and kills.
- **Loading an older save overwrites the newer ones as the game goes on** (measured on 29455, 2026-12-04): after
  loading `_autosave_1` the next save went to `_autosave_2`; after a non-ring file (`togstart`) to `_autosave_0`. Any
  file name loads when it is the newest. `load-save` copies the pick aside at once (the restart's stop save may land on
  that slot) and `do-load` backs up the world's WHOLE ring (kept, newest 3) before putting it back as the newest.
  Found by the independent check: the usual 3-autosave backup missed the very slot the game overwrites next.
  The state being left is also copied into the world as `before_load_<date>_<HHMM>` (newest 2 kept): a customer could not
  find it when the pick reused the stop save's ring name (1.0.3).
- **A save the game cannot read** (`ERROR: Failed to load save file: world=W, save=F`): the game sits at the
  main menu, not listening, makes no new world and does not touch the files, and does NOT fall back to an
  older autosave. The watcher sets `needs-fix` (`fluxfoundry.py load-failed`), the supervisor kills the game
  (never saves) and waits for the panel: `delete-save` (the one before it loads), `restore`, or a branch change.
- **A save from a NEWER build crashes the older server** (exit 5, native loader) right after
  `Loading savegame (CL: 29455), on version 26518.`: the watcher reads that line and sets needs-fix
  (`fluxfoundry.py newer-save`), instead of a restart loop. Real-server finding, 2026-12-01.
- **A value with a second `=` is dropped by the game's own parser** (`Invalid arg format`): the name and the
  password cannot contain `=`; every other character tried (space, quotes, `#`, accents, punctuation) is fine.
- **World names are NOT case sensitive under Wine** (`Alpha` = `alpha`; a trailing dot is dropped too): compare with
  `same_world`, resolve with `existing_world`. `import-save` never targets the played world (the stop save is newer and
  wins) and never trusts the zip's times. Forced backups (before a restore, a branch switch, a delete) skip the
  15 s settle rule: the stop save of a restart lands seconds before `do-restore` runs. Blank env values in the
  CLI are defaults (`env_int`). Found by the independent check on 2026-12-02, each reproduced first.
- **`generation` moves when preparing starts** (state `updating`), once per start, so a restart that ends in
  needs-fix (bad port, unreadable save) is visible to the panel; a restart the panel asks for during the Steam
  download is satisfied by the second `apply` and its marker is dropped (not for a pending restore).
- **A forced backup skips the settle rule only while the game is NOT running** (a file written seconds ago by a running
  server may be half written, and a restore loads the newest by mtime). `import-save` refuses an archive with more than
  one world folder (it would flatten them into one mixed world). The supervisor sets state `stopped` at container start
  so a container that died while `updating` still gets a new generation. A branch chosen during the Steam download keeps
  its restart marker (the install in progress is the old branch). Found by the independent check on 2026-12-02.
- **A Wine prefix cut short by a stop is broken for good** (a `drive_c` and a 19 KB `system.reg`): the server then logs
  Steam certificate failures several times a second and never connects to Steam's backend. `ensure_prefix` trusts only
  the `.flux-prefix-ok` marker (or a full-size `system.reg`) and runs `wineboot` in the background so a stop is handled
  at once. **A restore never brings back `branch.json`**: the backup "before switching branch X to Y" is taken after Y
  was written. **Passwords never go in a log**, and no text is silently cut or stripped. Found by the check of the
  published 1.0.0 image on 2026-12-02.
- **A2S answers only when `server_is_public` is true.** A private server's players come from the game log
  (`log_player_count`); names exist only with A2S.
- **The game's log lines end with `\r\n`** (Wine). Strip the `\r` before parsing a value out of a line
  (the save file name lost its panel button to a stray `.\r`); the stand-in server prints `\r\n` too.
- **The panel's restart can arrive before the supervisor reaches its wait loop** (needs-fix is visible the moment
  the watcher sets it): never `rm` the restart marker on the way into that wait (it ate a restart once).
- **The periodic autosave did not fire** in an EMPTY server within 150 s at `autosave_interval=30`.
  Do not promise "saves every N minutes" in copy; the stop save is what is proven.
- **app.cfg** is read once at start (the same keys as the `-key=value` flags) and never written by the game.
  `server_persistent_data_override_folder` is a Wine path (`Z:\mnt\...`); the world is `<folder>\save\<world>`.
- **`pause_server_when_empty` / `reduce_server_cpu_usage_when_empty`** are documented as bare flags and made
  no difference to the idle CPU (~21 % of a core) of an empty fresh world. The lines are written only when on.
- **A2S** (query port, challenge first) answers with the build in the server NAME: `<name> (v0.6.0.26518)`,
  `maxPlayers` 32 by default. Max players: the game's own help text says 32; hosts sell 10-16.
- **Idle RAM is ~3.3 GB** with zero players (Unity under Wine); plans must be sized from that.
- **Saves are version-sensitive**: an older build refuses a newer save. A branch change always takes a backup
  first (`before switching branch X to Y`).
- **An experimental branch ends when its update ships**: a branch Steam no longer offers falls back to public
  for that start (state note `branchUnavailable`), never a boot loop.
- **Empty env = unset.** Flux stops a container with Docker's default 10 seconds.
- **`flux.log` is local** (`$FLUX_SERVER_DIR/flux-logs/flux.log`, 5 MB then one `.1`), never on the synced data
  volume. `flux_banner` prints the FluxCloud banner at container start and every generation; its text is tested.
- **The scheduled CI run publishes only with something to apply** (`.github/ci/needs-rebuild.sh`).
