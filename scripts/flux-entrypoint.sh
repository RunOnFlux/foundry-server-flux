#!/bin/bash
# PID 1, and the supervisor of the FOUNDRY server.
#
# The game runs as a CHILD, never exec, so a stop reaches us first and becomes a save, and a
# server that ends on its own is followed by the next one in place:
#
#   - every start: a restore the panel asked for, a backup of the worlds, app.cfg from the environment and
#     the panel (fluxfoundry.py apply), then SteamCMD (the Windows build, anonymous, from the BRANCH the owner
#     chose: public, experimental_..., legacy_...), then the server under Wine on a virtual display
#   - SIGTERM/SIGINT from Docker: SIGINT to the server, which reaches the Windows process as a Ctrl+C: the
#     game logs "GameRoot.OnApplicationQuit" and "Autosave created: <world>\_autosave_N" about a second later
#     (measured). Once the save is on disk the teardown is cut short, so a stop stays well inside the 10
#     seconds Flux gives a container. The SIGINT is sent ONLY once the server is up: a quit during loading, or
#     after a load that failed, would save whatever is in memory into the next slot of the autosave ring
#   - a save the game cannot read ("ERROR: Failed to load save file"): the game sits at its main menu, not
#     listening, and never starts a new world by itself. The state becomes needs-fix with what to do, the
#     server is KILLED (never saved) and the container waits for the panel's restart
#   - a new build on the chosen branch: an outdated server refuses players on the new client, so it is
#     restarted onto it, as soon as nobody is playing or after FLUX_UPDATE_WAIT_MINUTES
#   - FOUNDRY_RESTART_TIME: a daily restart at that time (in TZ, UTC when unset), on an empty server
#     if one comes within FLUX_RESTART_WAIT_MINUTES
#   - the server ending on its own: a new generation in the same container; FLUX_RESTART_MAX_ATTEMPTS
#     unplanned ones inside FLUX_RESTART_WINDOW seconds end the container with 42
#   - a backup on start (unless one is under an hour old) and every FLUX_BACKUP_HOURS, kept on the data
#     volume (flux/backups), and a backup restored when the panel asked for one
#   - the panel's restart (flux-foundry restart) is a marker: the supervisor stops the server for it
#
# Same shape as runonflux/sotf-server-flux; the Wine part as runonflux/vrising-server-flux.

set -uo pipefail
# shellcheck source=scripts/flux-lib.sh
source /opt/flux/flux-lib.sh

FLUX_RESTART_MAX_ATTEMPTS="${FLUX_RESTART_MAX_ATTEMPTS:-5}"
FLUX_RESTART_WINDOW="${FLUX_RESTART_WINDOW:-3600}"
FLUX_RESTART_BACKOFF="${FLUX_RESTART_BACKOFF:-10}"
# How long a server asked to stop may take before it is killed. Docker's own deadline on Flux is
# ten seconds, so a stop from Docker (SIGTERM to us) gets FLUX_STOP_GRACE (8 s: it kills the game
# before Docker kills us, and the save has been on disk about 2 s after the signal, measured).
# A restart the panel or the daily timer asked for has nobody waiting on a deadline and gets
# FLUX_RESTART_GRACE, for a slow save of a big world.
FLUX_STOP_GRACE="${FLUX_STOP_GRACE:-8}"
FLUX_RESTART_GRACE="${FLUX_RESTART_GRACE:-60}"
# Once the save after a stop request is on disk, how long the game may go on tearing down.
FLUX_STOP_AFTER_SAVE="${FLUX_STOP_AFTER_SAVE:-2}"
FLUX_BACKUP_HOURS="${FLUX_BACKUP_HOURS:-6}"
export FLUX_BACKUP_KEEP="${FLUX_BACKUP_KEEP:-10}"
FLUX_UPDATE_CHECK_MINUTES="${FLUX_UPDATE_CHECK_MINUTES:-30}"
FLUX_UPDATE_WAIT_MINUTES="${FLUX_UPDATE_WAIT_MINUTES:-60}"
FLUX_RESTART_WAIT_MINUTES="${FLUX_RESTART_WAIT_MINUTES:-60}"
# The line the game prints once the world is up and players can join (build 26518).
FLUX_READY_LINE="${FLUX_READY_LINE:-Dedicated server is now running!}"
# The line a save prints: "Autosave created: <world>\_autosave_N". On SIGINT it comes about a second after
# the signal (measured).
FLUX_SAVED_LINE="${FLUX_SAVED_LINE:-Autosave created:}"
# The line a world that cannot be read prints: "ERROR: Failed to load save file: world=W, save=_autosave_N".
FLUX_LOADFAIL_LINE="${FLUX_LOADFAIL_LINE:-ERROR: Failed to load save file}"
# Markers in /tmp (gone with the container, which is what a new generation needs them to be).
FLUX_READY_MARKER="${FLUX_READY_MARKER:-/tmp/flux-server-ready}"
FLUX_LOADFAIL_MARKER="${FLUX_LOADFAIL_MARKER:-/tmp/flux-load-failed}"

s="${FLUX_SERVER_DIR}"
foundry() { python3 /opt/flux/fluxfoundry.py "$@"; }

rm -f "${FLUX_RESTART_MARKER}" "${FLUX_READY_MARKER}" "${FLUX_LOADFAIL_MARKER}"
mkdir -p "${s}" "${FLUX_USERDATA}" "${FLUX_STATE_DIR}" "${FLUX_GAME_LOG_DIR}"
# An older image kept flux.log on the synced data volume: move it here, once.
flux_log_migrate "${FLUX_STATE_DIR}/flux.log"
flux_banner "FOUNDRY"
# A container that died while preparing left `updating` behind: the new container's first `updating` must still
# start a new generation, so it begins from a neutral state.
foundry state stopped "The container is starting" >/dev/null 2>&1 || true

if ! restart_at="$(flux_restart_time "${FOUNDRY_RESTART_TIME:-}")"; then
  flux_log "WARN FOUNDRY_RESTART_TIME='${FOUNDRY_RESTART_TIME}' is not HH:MM; no daily restart"
  restart_at=""
fi
flux_log "flux-entrypoint starting (image ${FLUX_IMAGE_VERSION:-dev}, wine ${FLUX_WINE_VERSION:-unknown})"

game_pid=""
tail_pid=""
watch_pid=""
backup_pid=""
cap_pid=""
terminating=0
generation=0
restart_history=()
xvfb_pid=""
stop_saves=""

# shellcheck disable=SC2329  # invoked by the trap below
term_handler() {
  terminating=1
  flux_log "stop requested: saving the world and shutting down, no restart will follow"
  stop_game
}
trap term_handler TERM INT

# SIGINT to the game (a Ctrl+C under Wine: it saves, then quits), remembering how many saves the
# log had, so the wait below knows when the one it asked for is done. Only once the server is up
# (the ready marker): see the header. Returns 1 when it was not sent.
stop_game() {
  local pid
  [ -f "${FLUX_READY_MARKER}" ] && [ ! -f "${FLUX_LOADFAIL_MARKER}" ] || return 1
  stop_saves="$(grep -c -E "${FLUX_SAVED_LINE}" "$(flux_game_log)" 2>/dev/null)"
  pid="$(flux_game_pid)"
  pid="${pid:-${game_pid}}"
  [ -n "${pid}" ] && kill -INT "${pid}" 2>/dev/null
  return 0
}

# The virtual display. One for the container's life; started again if it died.
ensure_display() {
  if [ -n "${xvfb_pid}" ] && kill -0 "${xvfb_pid}" 2>/dev/null; then
    return 0
  fi
  # A display that is already being served (a supervisor that was stopped and started again by hand in the same
  # container leaves its Xvfb running) is used as it is.
  if [ -S "/tmp/.X11-unix/X${FLUX_DISPLAY#:}" ] && pgrep -x Xvfb >/dev/null 2>&1; then
    return 0
  fi
  rm -f "/tmp/.X${FLUX_DISPLAY#:}-lock"
  Xvfb "${FLUX_DISPLAY}" -screen 0 1024x768x24 -nolisten tcp >/dev/null 2>&1 &
  xvfb_pid=$!
  sleep 1
  kill -0 "${xvfb_pid}" 2>/dev/null
}

# The Wine prefix, on the install volume (local to the node, made again on a new one). A prefix a stop cut short
# (`system.reg` of 19 KB, not 3.5 MB) has a drive_c and used to be accepted for ever: the server then never
# reached Steam's backend and logged certificate failures several times a second. So a prefix counts only with the
# marker written after wineboot finished (or, for one made by 1.0.0, a full-size system.reg).
prefix_complete() {
  [ -f "${WINEPREFIX}/.flux-prefix-ok" ] && return 0
  [ -d "${WINEPREFIX}/drive_c" ] && [ "$(stat -c %s "${WINEPREFIX}/system.reg" 2>/dev/null || echo 0)" -gt 1000000 ]
}

ensure_prefix() {
  prefix_complete && return 0
  if [ -e "${WINEPREFIX}" ]; then
    flux_log "the Wine prefix is incomplete (a stop cut it short): making it again"
    rm -rf "${WINEPREFIX}"
  fi
  flux_log "creating the Wine prefix (once per node)"
  mkdir -p "${WINEPREFIX}"
  # In the background and waited for, so a stop (SIGTERM) is handled at once instead of after wineboot.
  DISPLAY="${FLUX_DISPLAY}" wineboot --init >/dev/null 2>&1 &
  local boot=$!
  wait "${boot}"
  if [ "${terminating}" = "1" ]; then
    kill "${boot}" 2>/dev/null
    wineserver -k 2>/dev/null
    rm -rf "${WINEPREFIX}"
    return 1
  fi
  wineserver -w 2>/dev/null
  [ -d "${WINEPREFIX}/drive_c" ] || return 1
  : >"${WINEPREFIX}/.flux-prefix-ok"
}

update_server() {
  local attempt validate steam_home wanted installed offered name build names manifest beta=() sw fresh=0 seen refused
  # SteamCMD's depotcache onto the INSTALL volume (local to the node, never synced). It holds the manifests of
  # the installed build, which the NEXT update needs and which Steam refuses to an anonymous login once a build
  # is old; in the container's own layer they are lost on every redeploy and the first update after it fails
  # with "state is 0x6 after update job" (Icarus, Rust, DST). When they are missing anyway, the fallback below
  # installs over the files once.
  steam_home="${HOME:-/root}/.local/share/Steam"
  mkdir -p "${s}/flux-steam/depotcache" "${steam_home}"
  if [ ! -L "${steam_home}/depotcache" ]; then
    [ -d "${steam_home}/depotcache" ] && cp -an "${steam_home}/depotcache/." "${s}/flux-steam/depotcache/" 2>/dev/null
    rm -rf "${steam_home}/depotcache"
    ln -s "${s}/flux-steam/depotcache" "${steam_home}/depotcache"
  fi
  manifest="${s}/steamapps/appmanifest_${FLUX_STEAM_APP}.acf"
  if flux_truthy "${SKIP_UPDATE:-}" && [ -f "${s}/${FLUX_GAME_EXE}" ]; then
    flux_log "SKIP_UPDATE is set: not updating the server files"
    return 0
  fi
  # A stop in the middle of a fresh install leaves the old build's record only as .pre-fresh.
  [ ! -f "${manifest}" ] && [ -f "${manifest}.pre-fresh" ] && [ -f "${s}/${FLUX_GAME_EXE}" ] && cp -f "${manifest}.pre-fresh" "${manifest}"
  foundry state updating "Downloading the server from Steam"
  unset UPDATED_WANTED

  # The branch the owner wants (the env or the panel), checked against what Steam offers. A branch that is
  # gone (an experimental one ends when its update ships) falls back to public for this start, and the panel
  # says so: the server must not stay down because a branch name is stale.
  wanted="$(foundry wanted-branch)"
  wanted="${wanted:-public}"
  UPDATED_WANTED="${wanted}"
  offered="$(steamcmd +login anonymous +app_info_update 1 +app_info_print "${FLUX_STEAM_APP}" +quit 2>/dev/null)"
  names="$(flux_branch_names <<<"${offered}")"
  if [ -n "${names}" ]; then
    sw=()
    while IFS= read -r name; do
      build="$(flux_branch_build "${name}" <<<"${offered}")"
      [ -n "${build}" ] && sw+=("${name}=${build}")
    done <<<"${names}"
    foundry note-branches "${sw[@]}"
    if ! grep -qxF "${wanted}" <<<"${names}"; then
      flux_log "WARN Steam offers no branch called '${wanted}' (offered: $(tr '\n' ' ' <<<"${names}")): running public this time"
      foundry note branchUnavailable "${wanted}"
      wanted="public"
    else
      foundry note branchUnavailable
    fi
  fi
  installed="$(flux_installed_branch "${manifest}")"
  installed="${installed:-public}"
  mapfile -t beta < <(flux_beta_args "${wanted}" "${installed}")
  if [ -f "${s}/${FLUX_GAME_EXE}" ] && [ "${installed}" != "${wanted}" ]; then
    # Saves are version-sensitive: an older build refuses a newer save ("Failed to load save file"). The way
    # back is this copy, so it is always made.
    flux_log "switching branch: ${installed} -> ${wanted} (a backup of the worlds first)"
    backup_world "before switching branch ${installed} to ${wanted}" force
  fi
  flux_log "updating the server from Steam (app ${FLUX_STEAM_APP}, Windows build, branch ${wanted})"
  # No `validate` on the first attempt: it re-hashes the whole 2.4 GB install on every start. An
  # install that is actually broken fails the first attempt, and every retry validates.
  validate=""
  for attempt in 1 2 3 4 5; do
    [ "${terminating}" = "1" ] && break
    # app_info_update + a second app_update: SteamCMD answers "Missing configuration" to a first
    # app_update of this app on a fresh SteamCMD (measured 2026-10-18 and 2026-12-01), and stops there.
    # The beta words are SEPARATE arguments: `+app_update "2915550 -beta x"` as ONE string installs the PUBLIC
    # build and says "fully installed" (measured 2026-12-01).
    seen="$(flux_file_size "${FLUX_STEAM_CONTENT_LOG}")"
    # shellcheck disable=SC2086  # validate is "" or "validate"
    steamcmd +@sSteamCmdForcePlatformType windows +force_install_dir "${s}" +login anonymous \
      +app_info_update 1 +app_update "${FLUX_STEAM_APP}" "${beta[@]}" +app_update "${FLUX_STEAM_APP}" "${beta[@]}" ${validate} +quit \
      >/tmp/steamcmd.log 2>&1 &
    wait $!
    installed="$(flux_installed_branch "${manifest}")"
    # "fully installed" after a download, "already up to date" otherwise.
    if [ -f "${s}/${FLUX_GAME_EXE}" ] && grep -qE "fully installed|already up to date" /tmp/steamcmd.log; then
      if [ "${installed:-public}" = "${wanted}" ]; then
        rm -f "${manifest}.pre-fresh"
        flux_log "server build $(flux_installed_build "${manifest}") (branch ${installed:-public}, version $(cat "${s}/version.txt" 2>/dev/null))"
        return 0
      fi
      # The install did finish: the appmanifest SteamCMD wrote now describes the files on disk, so the kept-aside
      # record of the OLD build must not be put back over it at the end of the attempts.
      rm -f "${manifest}.pre-fresh"
      fresh=0
      flux_log "WARN Steam installed branch '${installed:-public}', not the '${wanted}' that was asked for (attempt ${attempt}/5)"
    fi
    [ "${terminating}" = "1" ] && break
    if grep -aqE "state is 0x6( |$)" /tmp/steamcmd.log && [ "${fresh}" = "0" ] && [ -f "${manifest}" ]; then
      # An update from build A to B needs A's depot manifests (the depotcache, kept on this volume above). When
      # they are gone Steam does not hand an old manifest to an anonymous login, and neither a retry nor
      # `validate` gets past it: only an install over the top without A's record does (the branch words stay
      # in the command). Once per update.
      refused=""
      if tail -c +"$((seen + 1))" "${FLUX_STEAM_CONTENT_LOG}" 2>/dev/null | flux_manifest_denied "${FLUX_STEAM_APP}"; then
        refused=" (Steam refused the manifest of build $(flux_installed_build "${manifest}"))"
      fi
      fresh=1
      validate=""
      [ -f "${manifest}.pre-fresh" ] || cp -f "${manifest}" "${manifest}.pre-fresh"
      rm -rf "${manifest}" "${s}/steamapps/downloading" "${s}/steamapps/temp"
      flux_log "WARN the installed build cannot be updated${refused}; updating as a new install over its files"
    else
      validate="validate"
    fi
    flux_log "WARN steamcmd failed (attempt ${attempt}/5): $(grep -aE 'ERROR|Error|error' /tmp/steamcmd.log | tail -2 | tr '\n' ' ')retrying in 5s${validate:+ with validate}"
    sleep 5 &
    wait $!
  done
  # The install over the top did not finish: put the old build's record back, so the update watcher
  # still knows which build is running.
  [ "${fresh}" = "1" ] && [ -f "${manifest}.pre-fresh" ] && cp -f "${manifest}.pre-fresh" "${manifest}"
  [ "${terminating}" = "1" ] && return 2
  if [ -f "${s}/${FLUX_GAME_EXE}" ]; then
    flux_log "WARN could not install branch '${wanted}' from Steam; starting the build already installed (branch $(flux_installed_branch "${manifest}"))"
    return 0
  fi
  flux_log "ERROR could not install the server from Steam"
  return 1
}

# A backup (fluxfoundry.py backup: what goes in, what is skipped and what is kept). $2 = force.
backup_world() {
  local line
  while IFS= read -r line; do
    flux_log "${line#\# }"
  done < <(foundry backup "$1" ${2:+"$2"} 2>&1)
}

# shellcheck disable=SC2329  # run in the background below
backupper() {
  [ "${FLUX_BACKUP_HOURS}" -gt 0 ] 2>/dev/null || exit 0
  while true; do
    sleep $((FLUX_BACKUP_HOURS * 3600))
    backup_world "every ${FLUX_BACKUP_HOURS}h"
  done
}

request_restart() {
  [ -f "${FLUX_RESTART_MARKER}" ] && return 0
  printf '%s\nnotbefore=0\n' "$1" >"${FLUX_RESTART_MARKER}"
  flux_log "$1: restarting the server"
}

# shellcheck disable=SC2329  # run in the background below
# The current game log, capped at FLUX_GAME_LOG_MAX_BYTES: its last 5 MB go to a rotated file and
# the live one is emptied in place (the game keeps writing it).
log_capper() {
  local current size
  current="$(flux_game_log)"
  while true; do
    sleep 60
    size="$(stat -c %s "${current}" 2>/dev/null || echo 0)"
    if [ "${size}" -gt "${FLUX_GAME_LOG_MAX_BYTES}" ] 2>/dev/null; then
      tail -c 5242880 "${current}" >"${FLUX_GAME_LOG_DIR}/$(date -u +%Y%m%d-%H%M%S)-server.log" 2>/dev/null
      : >"${current}"
      flux_prune "${FLUX_GAME_LOG_DIR}" '*-server.log' "${FLUX_GAME_LOG_KEEP}"
      flux_log "the game log reached $((size / 1048576)) MB: rotated"
    fi
  done
}

# Waits for an empty server for up to $1 minutes, checking every minute.
wait_for_empty() {
  local until=$(($(date -u +%s) + $1 * 60)) n
  while [ "$(date -u +%s)" -lt "${until}" ]; do
    n="$(foundry players 2>/dev/null)"
    [ "${n}" = "0" ] && return 0
    sleep 60
  done
  return 0
}

# shellcheck disable=SC2329  # run in the background below
# Marks the server running once the world is up, then follows Steam for a newer build and keeps
# the daily restart.
watcher() {
  local line build public last_check now next_restart="" wanted fw fs lw="" lf=""
  last_check="$(date -u +%s)"
  while IFS= read -r line; do
    if [[ "${line}" == *"${FLUX_READY_LINE}"* ]]; then
      : >"${FLUX_READY_MARKER}"
      foundry state running
      flux_log "the server is up (generation ${generation})"
      break
    fi
    if [[ "${line}" == *"Loading existing dedicated server save file from World "* ]]; then
      # "...from World W: F." remembered for the line below.
      lw="${line#*from World }"
      lw="${lw%$'\r'}"
      lf="${lw#*: }"
      lw="${lw%%: *}"
      lf="${lf%.}"
    fi
    if [[ "${line}" =~ Loading\ savegame\ \(CL:\ ([0-9]+)\),\ on\ version\ ([0-9]+) ]] && [ "${BASH_REMATCH[1]}" -gt "${BASH_REMATCH[2]}" ]; then
      # A save from a newer build: this older server crashes in its loader a moment later (exit 5).
      : >"${FLUX_LOADFAIL_MARKER}"
      foundry newer-save "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${lw}" "${lf}"
      flux_log "ERROR the world ${lw} was saved by build ${BASH_REMATCH[1]}, newer than this server (build ${BASH_REMATCH[2]}): it cannot read it. Switch to a branch with that build or newer, or restore a backup, then restart."
      exit 0
    fi
    if [[ "${line}" == *"${FLUX_LOADFAIL_LINE}"* ]]; then
      # "...: world=W, save=F". The game now sits at its main menu and never starts a world by itself.
      fw="${line#*world=}"
      fw="${fw%%,*}"
      fs="${line#*save=}"
      fs="${fs%$'\r'}"
      : >"${FLUX_LOADFAIL_MARKER}"
      foundry load-failed "${fw}" "${fs}"
      flux_log "ERROR the game could not read the save ${fs} of world ${fw}: not starting a new world over it. Delete that save file (the one before it loads) or restore a backup, then restart."
      exit 0
    fi
  done < <(tail -n +1 -F "$(flux_game_log)" 2>/dev/null)
  if [ -n "${restart_at}" ]; then
    next_restart="$(flux_next_daily "$(date -u +%s)" "${restart_at}")"
    foundry note nextRestart "${next_restart}"
  else
    foundry note nextRestart
  fi
  foundry note updateWaiting
  while true; do
    sleep 60
    now="$(date -u +%s)"
    if [ "${FLUX_UPDATE_CHECK_MINUTES}" -gt 0 ] 2>/dev/null && [ $((now - last_check)) -ge $((FLUX_UPDATE_CHECK_MINUTES * 60)) ]; then
      last_check="${now}"
      build="$(flux_installed_build "${s}/steamapps/appmanifest_${FLUX_STEAM_APP}.acf")"
      # The build of the branch this server RUNS (the installed one: a wanted branch that is gone ran public).
      wanted="$(flux_installed_branch "${s}/steamapps/appmanifest_${FLUX_STEAM_APP}.acf")"
      public="$(steamcmd +login anonymous +app_info_update 1 +app_info_print "${FLUX_STEAM_APP}" +quit 2>/dev/null | flux_branch_build "${wanted:-public}")"
      if [ -n "${public}" ] && [ -n "${build}" ] && [ "${public}" != "${build}" ] && ! foundry update-skip "${public}"; then
        flux_log "a new server build is on Steam (${build} -> ${public}): restarting onto it when the server is empty, at most ${FLUX_UPDATE_WAIT_MINUTES} min from now"
        foundry note updateWaiting "${public}"
        wait_for_empty "${FLUX_UPDATE_WAIT_MINUTES}"
        foundry update-target "${public}"
        request_restart "planned: game update ${build} -> ${public}"
        exit 0
      fi
    fi
    if [ -n "${next_restart}" ] && [ "${now}" -ge "${next_restart}" ]; then
      flux_log "daily restart (${restart_at} ${TZ:-UTC}): waiting up to ${FLUX_RESTART_WAIT_MINUTES} min for an empty server"
      wait_for_empty "${FLUX_RESTART_WAIT_MINUTES}"
      request_restart "planned: the daily restart (${restart_at} ${TZ:-UTC})"
      exit 0
    fi
  done
}

# shellcheck disable=SC2329  # run in the background below
# The game's console onto the container's output, without the lines Unity prints for a GPU the
# server does not have (the full output stays in the game log).
log_follower() {
  local line
  while IFS= read -r line; do
    flux_noise <<<"${line}" || printf '%s\n' "${line}"
  done < <(tail -n 0 -F "$1" 2>/dev/null)
}

start_generation() {
  local line current
  generation=$((generation + 1))
  rm -f "${FLUX_RESTART_MARKER}" "${FLUX_READY_MARKER}" "${FLUX_LOADFAIL_MARKER}"
  # A state left by the container that was here before (a kill, a node reboot) is stale from now on.
  foundry state updating "Preparing the server"

  # A restore the panel asked for, before anything reads the settings, then a backup of what is there.
  while IFS= read -r line; do flux_log "restore: ${line#\# }"; done < <(foundry do-restore 2>&1)
  # A save picked in the panel (an older autosave): a kept backup of the newer saves, then that file made the newest.
  while IFS= read -r line; do flux_log "load: ${line#\# }"; done < <(foundry do-load 2>&1)
  backup_world "start"

  # app.cfg and the branch come first: the branch decides what the update step installs.
  local applied
  if applied="$(foundry apply 2>/tmp/flux-apply.err)"; then
    while IFS= read -r line; do [ -n "${line}" ] && flux_log "config: ${line#\# }"; done <<<"${applied}"
  else
    while IFS= read -r line; do [ -n "${line}" ] && flux_log "config: ${line#\# }"; done <<<"${applied}"
    printf '%s\n' "${applied}" >/tmp/flux-apply.out
    flux_log "ERROR the settings could not be applied: $(grep -h ERROR <<<"${applied}" | tr '\n' ' ')$(tail -3 /tmp/flux-apply.err | tr '\n' ' ')"
    return 3
  fi

  update_server
  case $? in 0) ;; 2) return 2 ;; *) return 1 ;; esac
  while IFS= read -r line; do flux_log "${line#\# }"; done < <(foundry update-check 2>&1)
  [ "${terminating}" = "1" ] && return 2
  # steam_appid.txt and app.cfg again: a fresh install may have replaced the server folder's contents, and a setting
  # saved in the panel while the download ran is picked up here. A restart the panel asked for during that time is
  # therefore already satisfied: left standing it would restart this server a second time as soon as it is up
  # (unless it was a restore or a picked save, which only the next start can apply).
  foundry apply >/dev/null 2>&1
  # A branch chosen in the panel during the download is NOT satisfied (the install above is the old branch):
  # its restart marker stays so the next start installs it.
  now_wanted="$(foundry wanted-branch)"
  now_wanted="${now_wanted:-public}"
  if [ ! -f "${FLUX_STATE_DIR}/restore-pending.json" ] && [ ! -f "${FLUX_STATE_DIR}/load-pending.json" ] && [ "${now_wanted}" = "${UPDATED_WANTED-${now_wanted}}" ]; then
    rm -f "${FLUX_RESTART_MARKER}"
  fi

  if ! ensure_display; then
    flux_log "ERROR the virtual display (Xvfb) did not start"
    return 1
  fi
  if ! ensure_prefix; then
    [ "${terminating}" = "1" ] && return 2
    flux_log "ERROR the Wine prefix could not be created"
    return 1
  fi

  current="$(flux_game_log)"
  if [ -s "${current}" ]; then
    mv "${current}" "${FLUX_GAME_LOG_DIR}/$(date -u +%Y%m%d-%H%M%S)-server.log"
  fi
  : >"${current}"
  flux_prune "${FLUX_GAME_LOG_DIR}" '*-server.log' "${FLUX_GAME_LOG_KEEP}"
  [ "${terminating}" = "1" ] && return 2

  foundry state starting "Loading the world"
  flux_banner "FOUNDRY"
  flux_log "starting the server (generation ${generation})"

  log_follower "${current}" &
  tail_pid=$!

  (
    cd "${s}" || exit 1
    export DISPLAY="${FLUX_DISPLAY}" SteamAppId="${FLUX_GAME_APP_ID}" SteamGameId="${FLUX_GAME_APP_ID}"
    # stdin closed: the server has no console. app.cfg (next to the exe) holds every setting, the persistent
    # folder included; `-log` makes the game print its log to the console.
    exec wine "${s}/${FLUX_GAME_EXE}" -log </dev/null >>"${current}" 2>&1
  ) &
  game_pid=$!

  watcher &
  watch_pid=$!
  backupper &
  backup_pid=$!
  log_capper &
  cap_pid=$!
  return 0
}

sweep_generation() {
  local pid
  for pid in "${tail_pid}" "${watch_pid}" "${backup_pid}" "${cap_pid}"; do
    [ -n "${pid}" ] && kill "${pid}" 2>/dev/null
  done
  tail_pid="" watch_pid="" backup_pid="" cap_pid=""
  pkill -f "tail -n [0+1]* -F $(flux_game_log)" 2>/dev/null
  pkill -KILL -f "${FLUX_GAME_PATTERN}" 2>/dev/null
  # Whatever Wine left behind for this generation (services.exe, explorer.exe, the crash handler).
  wineserver -k 2>/dev/null
  game_pid=""
}

# Waits for the game to end. A stop or restart asked for is SIGINT (stop_game), sent once the server is up; once
# its save is in the log the game gets FLUX_STOP_AFTER_SAVE seconds to finish, and FLUX_STOP_GRACE (a stop) or
# FLUX_RESTART_GRACE (a restart) in all. A server that is still loading when asked to stop is NOT interrupted
# (a quit during loading would save the half-loaded world into the ring): it is waited for until the grace
# runs out, then killed without a save. A save the game could not read ends the wait at once, killed: returns 77.
wait_for_generation() {
  local asked_at=0 saved_at=0 now signalled=0 saves grace int_sent=0 rc
  while kill -0 "${game_pid}" 2>/dev/null; do
    sleep 0.5 &
    wait $!
    if [ -f "${FLUX_LOADFAIL_MARKER}" ]; then
      kill -KILL "${game_pid}" 2>/dev/null
      pkill -KILL -f "${FLUX_GAME_PATTERN}" 2>/dev/null
      wait "${game_pid}" 2>/dev/null
      return 77
    fi
    if [ "${signalled}" = "0" ] && [ "${terminating}" = "0" ] && [ -f "${FLUX_RESTART_MARKER}" ] \
      && [ "$(date -u +%s)" -ge "$(flux_marker_not_before "${FLUX_RESTART_MARKER}")" ]; then
      signalled=1
    fi
    if [ "${terminating}" = "1" ] || [ "${signalled}" = "1" ]; then
      now="$(date -u +%s)"
      [ "${asked_at}" = "0" ] && asked_at="${now}"
      if [ "${int_sent}" = "0" ] && stop_game; then
        int_sent=1
      fi
      if [ "${int_sent}" = "1" ] && [ "${saved_at}" = "0" ]; then
        saves="$(grep -c -E "${FLUX_SAVED_LINE}" "$(flux_game_log)" 2>/dev/null)"
        if [ "${saves:-0}" -gt "${stop_saves:-0}" ] 2>/dev/null; then
          saved_at="${now}"
          flux_log "the world is saved ($((now - asked_at))s after the stop request)"
        fi
      fi
      if [ "${saved_at}" != "0" ] && [ $((now - saved_at)) -ge "${FLUX_STOP_AFTER_SAVE}" ]; then
        kill -KILL "${game_pid}" 2>/dev/null
        pkill -KILL -f "${FLUX_GAME_PATTERN}" 2>/dev/null
        break
      fi
      grace="${FLUX_RESTART_GRACE}"
      [ "${terminating}" = "1" ] && grace="${FLUX_STOP_GRACE}"
      if [ $((now - asked_at)) -ge "${grace}" ]; then
        if [ "${int_sent}" = "1" ]; then
          flux_log "WARN the server was asked to stop ${grace}s ago and has not; ending it"
        else
          flux_log "WARN the server was still loading ${grace}s after the stop request; ending it without a save (nothing was loaded to save)"
        fi
        kill -KILL "${game_pid}" 2>/dev/null
        pkill -KILL -f "${FLUX_GAME_PATTERN}" 2>/dev/null
        break
      fi
    fi
  done
  wait "${game_pid}" 2>/dev/null
  rc=$?
  # A server that ended on its own may have printed why a moment before: the watcher reads the log a few tenths
  # of a second behind the game. Not for a stop we asked for.
  if [ "${terminating}" = "0" ] && [ "${signalled}" = "0" ]; then
    sleep 1.5
    [ -f "${FLUX_LOADFAIL_MARKER}" ] && return 77
  fi
  return "${rc}"
}

# The environment holds a port the server cannot use: restarting cannot fix it and exiting would
# only make the platform restart the same container, so the state says what to change and the
# container waits (no restart budget used) for a stop or the panel's restart.
wait_for_fix() {
  local why
  why="$(grep -ah 'ERROR' /tmp/flux-apply.out 2>/dev/null | head -1 | sed 's/^# ERROR //')"
  # An apply that died on a volume it cannot write says so on stderr, not in the output.
  [ -n "${why}" ] || why="$(tail -1 /tmp/flux-apply.err 2>/dev/null | cut -c1-200)"
  foundry state needs-fix "${why:-The settings in the environment cannot be used}. Change it in the app's deployment settings; the server starts after a redeploy."
  flux_log "not restarting: ${why}. Waiting for a redeploy."
  while [ "${terminating}" = "0" ] && [ ! -f "${FLUX_RESTART_MARKER}" ]; do
    sleep 2 &
    wait $!
  done
  rm -f "${FLUX_RESTART_MARKER}"
}

while true; do
  if [ "${terminating}" = "1" ]; then
    flux_log "stopped on request before the server started"
    foundry state stopped
    exit 0
  fi
  start_generation
  started=$?
  if [ "${started}" = "3" ]; then
    wait_for_fix
    continue
  fi
  if [ "${started}" = "2" ]; then
    flux_log "stopped on request before the server started"
    foundry state stopped
    exit 0
  elif [ "${started}" != "0" ]; then
    flux_log "ERROR the server could not be prepared; ending the container (42)"
    foundry state crashed "The server could not be installed or started"
    exit 42
  fi
  wait_for_generation
  rc=$?

  if [ "${rc}" = "77" ]; then
    # The state is already needs-fix, with what to do about it (fluxfoundry.py load-failed). No restart budget
    # is used: restarting cannot fix an unreadable save. Wait for the panel's restart or a stop.
    sweep_generation
    # The marker is NOT removed here: the needs-fix state is visible to the panel the moment the watcher sets it,
    # before this point, so a restart it asked for in between must still count (the loop below sees it at once).
    flux_log "not restarting: the save could not be read. Waiting for the panel (delete the save, restore a backup) and a restart."
    while [ "${terminating}" = "0" ] && [ ! -f "${FLUX_RESTART_MARKER}" ]; do
      sleep 2 &
      wait $!
    done
    rm -f "${FLUX_RESTART_MARKER}"
    continue
  fi

  reason=""
  if [ -f "${FLUX_RESTART_MARKER}" ]; then
    reason="$(head -1 "${FLUX_RESTART_MARKER}" 2>/dev/null)"
  fi
  sweep_generation
  rm -f "${FLUX_RESTART_MARKER}"

  if [ "${terminating}" = "1" ]; then
    flux_log "stopped on request (server exited ${rc})"
    foundry state stopped
    exit 0
  fi

  [ -z "${reason}" ] && reason="the server ended on its own (exit ${rc})"

  if flux_restart_counts "${reason}"; then
    now="$(date -u +%s)"
    read -r -a restart_history <<<"$(flux_restarts_in_window "${now}" "${FLUX_RESTART_WINDOW}" "${restart_history[@]}")"
    restart_history+=("${now}")
    if [ "${#restart_history[@]}" -gt "${FLUX_RESTART_MAX_ATTEMPTS}" ]; then
      flux_log "${reason}: ${#restart_history[@]} restarts within ${FLUX_RESTART_WINDOW}s, so restarting it here is not working. Ending the container so the platform can rebuild or move it (42)."
      foundry state crashed "The server keeps stopping: ${reason}"
      exit 42
    fi
  fi

  foundry state restarting "${reason}"
  flux_log "${reason}: restarting the server in place in ${FLUX_RESTART_BACKOFF}s"
  sleep "${FLUX_RESTART_BACKOFF}" &
  wait $!
done
