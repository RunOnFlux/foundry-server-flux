#!/bin/bash
# Shared helpers for the FOUNDRY image.
#
# SOURCING THIS FILE MUST STAY SIDE-EFFECT FREE: tests/test-flux.sh sources it directly and
# calls the functions with made-up inputs. Everything that decides something takes its inputs
# as arguments, so the decision can be tested without a server, Steam, Wine or Docker.

# ---------------------------------------------------------------------------------------------
# Paths. Two volumes: the install (SteamCMD's and Wine's, disposable, local to the node) and the
# data (the server's persistent data folder and ours). The data is the only thing that has to survive.
# ---------------------------------------------------------------------------------------------
FLUX_SERVER_DIR="${FLUX_SERVER_DIR:-/mnt/foundry/server}"
FLUX_DATA_DIR="${FLUX_DATA_DIR:-/mnt/foundry/data}"
# The game's server_persistent_data_override_folder: save/<world>/ (the autosave ring), settings/ and
# the logs it writes itself. app.cfg is NOT here: the game reads it from next to the exe.
FLUX_USERDATA="${FLUX_USERDATA:-${FLUX_DATA_DIR}/persistent}"
FLUX_STATE_DIR="${FLUX_STATE_DIR:-${FLUX_DATA_DIR}/flux}"
# flux.log is on the INSTALL volume (local, never synced): it is written on every line, and on the
# synced data volume that would be constant Syncthing traffic. One rotated copy (flux.log.1).
FLUX_LOG_DIR="${FLUX_LOG_DIR:-${FLUX_SERVER_DIR}/flux-logs}"
FLUX_LOG="${FLUX_LOG-${FLUX_LOG_DIR}/flux.log}"
FLUX_LOG_MAX_BYTES="${FLUX_LOG_MAX_BYTES:-5242880}"
# The game's console output, on the INSTALL volume (local, never synced): Unity prints a warning
# for every shader it cannot use, and on the synced data volume that would be steady Syncthing
# traffic. The current one is capped at FLUX_GAME_LOG_MAX_BYTES.
FLUX_GAME_LOG_DIR="${FLUX_GAME_LOG_DIR:-${FLUX_SERVER_DIR}/flux-logs}"
FLUX_GAME_LOG_MAX_BYTES="${FLUX_GAME_LOG_MAX_BYTES:-52428800}"
FLUX_GAME_LOG_KEEP="${FLUX_GAME_LOG_KEEP:-10}"
FLUX_BACKUP_DIR="${FLUX_BACKUP_DIR:-${FLUX_STATE_DIR}/backups}"
FLUX_GAME_EXE="${FLUX_GAME_EXE:-FoundryDedicatedServer.exe}"
FLUX_STEAM_APP="${FLUX_STEAM_APP:-2915550}"
# The game's own (client) App ID, which the server looks for in steam_appid.txt (Channel 3's
# FoundryDedicatedServerLauncher.bat writes it there and in SteamAppId).
FLUX_GAME_APP_ID="${FLUX_GAME_APP_ID:-983870}"
# SteamCMD's own folder: logs/content_log.txt says why an update job failed where its console does
# not (update_server links its depotcache/ to the install volume).
FLUX_STEAM_HOME="${FLUX_STEAM_HOME:-${HOME:-/root}/.local/share/Steam}"
FLUX_STEAM_CONTENT_LOG="${FLUX_STEAM_CONTENT_LOG:-${FLUX_STEAM_HOME}/logs/content_log.txt}"
FLUX_RESTART_MARKER="${FLUX_RESTART_MARKER:-/tmp/flux-restart-requested}"
FLUX_DISPLAY="${FLUX_DISPLAY:-:99}"
# How the running server is found. Under this Wine (10.0 TKG) the game process's command line is
# the exe's UNIX path and its arguments ("/mnt/foundry/server/FoundryDedicatedServer.exe -log ...";
# measured), while Unity's crash handler, a second Windows process, is UnityCrashHandler64.exe.
# `[F]` keeps pgrep from matching its own command line, and `-log` keeps it off any shell that
# merely mentions the exe.
FLUX_GAME_PATTERN="${FLUX_GAME_PATTERN:-[F]oundryDedicatedServer\.exe -log}"

# One line, to the container's output and (when FLUX_LOG is set) to flux.log, rotated at
# FLUX_LOG_MAX_BYTES (the old file becomes flux.log.1).
flux_log_raw() {
  printf '%s\n' "$1"
  if [ -n "${FLUX_LOG}" ] && mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null; then
    printf '%s\n' "$1" >>"${FLUX_LOG}" 2>/dev/null || return 0
    flux_rotate_log "${FLUX_LOG}" "${FLUX_LOG_MAX_BYTES}"
  fi
  return 0
}

flux_log() {
  flux_log_raw "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [flux] $*"
}

# Moves $1 to $1.1 (replacing the previous one) once it is larger than $2 bytes.
flux_rotate_log() {
  local size
  size="$(stat -c %s "$1" 2>/dev/null || echo 0)"
  if [ "${size}" -gt "$2" ] 2>/dev/null; then
    mv -f "$1" "$1.1" 2>/dev/null
  fi
  return 0
}

# The start-up banner, through the normal log path (docker logs, the panel's log). ASCII only.
# $1 = the game's name.
flux_banner() {
  local rule='====================================================================='
  flux_log_raw "${rule}"
  flux_log_raw " $1 server image by FluxCloud - https://runonflux.com"
  flux_log_raw " Host this and 30+ other games in one click: https://runonflux.com/games"
  flux_log_raw "${rule}"
}

# Once per start: a flux.log an older image left on the synced data volume ($@) is appended to
# the new one and deleted there, so Syncthing stops carrying it.
flux_log_migrate() {
  local old
  [ -n "${FLUX_LOG}" ] || return 0
  for old in "$@"; do
    [ -f "${old}" ] && [ "${old}" != "${FLUX_LOG}" ] || continue
    mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null
    if [ -s "${old}" ]; then
      cat "${old}" >>"${FLUX_LOG}" 2>/dev/null || continue
    fi
    rm -f "${old}" "${old}.tmp"
  done
  return 0
}

flux_truthy() {
  case "${1,,}" in
    1 | true | yes | on) return 0 ;;
    *) return 1 ;;
  esac
}

# $1 = a port as given, $2 = the default when it is empty. Prints the port; returns 1 for a value
# that is not a port from 1024 to 65535.
flux_port() {
  local value="${1:-$2}"
  [[ "${value}" =~ ^[0-9]{1,5}$ ]] || return 1
  value=$((10#${value}))
  [ "${value}" -ge 1024 ] && [ "${value}" -le 65535 ] || return 1
  printf '%s' "${value}"
}

# $1 $2 $3 = the three ports. Returns 1 when two of them are the same (the server binds each).
flux_ports_distinct() {
  [ "$1" != "$2" ] && [ "$1" != "$3" ] && [ "$2" != "$3" ]
}

# ---------------------------------------------------------------------------------------------
# The supervisor's restart budget: a server that keeps dying is not fixed by restarting it in
# the same container forever.
# ---------------------------------------------------------------------------------------------

# $1 = now (epoch seconds), $2 = window in seconds, $3.. = the times of earlier restarts.
# Prints the restarts that are still inside the window, space separated.
flux_restarts_in_window() {
  local now="$1" window="$2" t kept=()
  shift 2
  for t in "$@"; do
    [ "${t}" -gt $((now - window)) ] && kept+=("${t}")
  done
  printf '%s' "${kept[*]}"
}

# $1 = why the last generation ended. A restart the supervisor planned (a game update, the
# daily restart, one the panel asked for) is the plan working, not a crash.
flux_restart_counts() {
  case "$1" in
    planned* | requested*) return 1 ;;
    *) return 0 ;;
  esac
}

# ---------------------------------------------------------------------------------------------
# The daily restart. There is no console to warn players through, so it waits for an empty
# server, up to FLUX_RESTART_WAIT_MINUTES.
# ---------------------------------------------------------------------------------------------

# $1 = FOUNDRY_RESTART_TIME as given. Prints HH:MM (in TZ), or "" when off. Returns 1 for a value
# that is not a time.
flux_restart_time() {
  local value="${1-}" h m
  case "${value,,}" in
    "" | off | none | false | 0) printf ''; return 0 ;;
  esac
  [[ "${value}" =~ ^([0-9]{1,2}):([0-9]{2})$ ]] || return 1
  h=$((10#${BASH_REMATCH[1]})) m=$((10#${BASH_REMATCH[2]}))
  [ "${h}" -le 23 ] && [ "${m}" -le 59 ] || return 1
  printf '%02d:%02d' "${h}" "${m}"
}

# $1 = day (YYYY-MM-DD), $2 = HH:MM. Prints the epoch of that local time. A time the clocks skip (02:30
# on the night they go forward) is taken an hour later, which is when that moment is on the new clock.
flux_local_epoch() {
  local h m
  date -d "$1 $2" +%s 2>/dev/null && return 0
  h=$((10#${2%%:*}))
  m="${2##*:}"
  [ "${h}" -lt 23 ] || return 1
  date -d "$1 $(printf '%02d' $((h + 1))):${m}" +%s 2>/dev/null
}

# $1 = now (epoch seconds), $2 = HH:MM in the container's time zone (TZ; UTC when unset). Prints
# the epoch of the next time it is $2: today when that is still ahead, tomorrow otherwise. Tomorrow is
# the next CALENDAR day, not now + 86400 s: the day the clocks go back is 25 hours long.
flux_next_daily() {
  local now="$1" at day
  day="$(date -d "@${now}" +%F)"
  at="$(flux_local_epoch "${day}" "$2")" || return 1
  if [ "${at}" -le "${now}" ]; then
    day="$(date -d "${day} + 1 day" +%F 2>/dev/null)" || return 1
    at="$(flux_local_epoch "${day}" "$2")" || return 1
  fi
  printf '%s' "${at}"
}

# ---------------------------------------------------------------------------------------------
# Rotation of the game logs.
# ---------------------------------------------------------------------------------------------

# $1 = number to keep, then the files NEWEST FIRST. Prints the ones to delete.
flux_files_to_prune() {
  local keep="$1" i=0 f
  shift
  for f in "$@"; do
    i=$((i + 1))
    [ "${i}" -gt "${keep}" ] && printf '%s\n' "${f}"
  done
  return 0
}

# $1 = directory, $2 = glob, $3 = number to keep.
flux_prune() {
  local f files=()
  # shellcheck disable=SC2012,SC2086  # $2 is a glob on purpose; names are ours, no spaces
  mapfile -t files < <(ls -t "$1"/$2 2>/dev/null)
  while IFS= read -r f; do
    [ -n "${f}" ] && rm -f "${f}"
  done < <(flux_files_to_prune "$3" "${files[@]}")
}

# ---------------------------------------------------------------------------------------------
# Steam builds: an outdated server refuses players on the new client, so a new build means a
# restart (onto it). The installed buildid (appmanifest) is compared with the public branch's.
# ---------------------------------------------------------------------------------------------

# $1 = an appmanifest_<app>.acf. Prints its buildid.
flux_installed_build() {
  [ -f "$1" ] || return 0
  awk -F'"' '$2 == "buildid" { print $4; exit }' "$1"
}

# $1 = a file. Prints its size in bytes, 0 when it does not exist.
flux_file_size() {
  if [ -f "$1" ]; then wc -c <"$1" | tr -d ' '; else echo 0; fi
}

# stdin = lines of SteamCMD's content log, $1 = the app. True when Steam refused the request code
# for one of the app's depot manifests: the installed build's manifest is not in the depotcache, so
# no update can succeed while appmanifest_<app>.acf names that build.
flux_manifest_denied() {
  awk -v app="BYldRequestDepotManifest(App: $1," '
    index($0, app) && index($0, "Failed to get manifest request code, '"'"'Access Denied'"'"'") { found = 1 }
    END { exit !found }
  '
}

# $1 = a branch name. stdin = steamcmd +app_info_print output. Prints that branch's buildid. Only the
# "branches" section is read: the depots' manifest blocks carry a "public" entry too.
flux_branch_build() {
  awk -v want="${1:-public}" '
    /"branches"/ { inb = 1; next }
    inb && $0 ~ "^[ \t]*\"" want "\"[ \t]*$" { inp = 1; next }
    inp && /"buildid"/ { split($0, a, "\""); print a[4]; exit }
  '
}

# stdin = steamcmd +app_info_print output. Prints the public branch's buildid.
flux_public_build() {
  flux_branch_build public
}

# stdin = steamcmd +app_info_print output. Prints every branch name, one per line.
flux_branch_names() {
  awk '
    /"branches"/ { inb = 1; next }
    inb && /^\t\t\t"[^"]+"[ \t]*$/ { gsub(/[ \t"]/, ""); print; next }
    inb && /^\t\t}/ { exit }
  '
}

# $1 = the branch as given (FOUNDRY_BRANCH or the panel). Prints it normalised, "public" for "", "public",
# "default" and "stable". Returns 1 for anything that is not a plain branch name.
flux_branch_clean() {
  local b="${1-}"
  b="${b#"${b%%[![:space:]]*}"}"
  b="${b%"${b##*[![:space:]]}"}"
  case "${b,,}" in
    "" | public | default | stable) printf 'public'; return 0 ;;
  esac
  [[ "${b}" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || return 1
  printf '%s' "${b}"
}

# $1 = the branch wanted, $2 = the branch installed ("" when nothing is). The steamcmd words that select it,
# one per line ("-beta", "<name>"): none for public on a public install, `-beta public` to go BACK to public.
# They are SEPARATE arguments, never one quoted string: `+app_update "2915550 -beta x"` installs the PUBLIC
# build (measured 2026-12-01: buildid 23077596 and no BetaKey in the appmanifest; unquoted gives the branch).
flux_beta_args() {
  [ "$1" = "public" ] && [ "${2:-public}" = "public" ] && return 0
  printf '%s\n%s\n' "-beta" "$1"
}

# $1 = an appmanifest. Prints the branch it was installed from ("public" when it has no BetaKey).
flux_installed_branch() {
  local b
  [ -f "$1" ] || return 0
  b="$(awk -F'"' '$2 == "BetaKey" { print $4; exit }' "$1")"
  printf '%s' "${b:-public}"
}

# The game's console output of the current generation.
flux_game_log() {
  printf '%s' "${FLUX_GAME_LOG:-${FLUX_GAME_LOG_DIR}/current.log}"
}

flux_game_pid() {
  pgrep -f "${FLUX_GAME_PATTERN}" 2>/dev/null | head -1
}

# $1 = a unix path. Prints it as Wine's Z: drive sees it ("/mnt/foundry/data" -> "Z:\mnt\foundry\data").
flux_wine_path() {
  local p="${1//\//\\}"
  printf 'Z:%s' "${p}"
}

# stdin = one line of the server's console. Returns 0 when it is noise worth dropping from the
# container log (Unity's warnings about a GPU the server does not have, asset housekeeping). The
# full output stays in the game log on the install volume.
flux_noise() {
  local line
  IFS= read -r line || return 1
  [[ "${line}" =~ ^[[:space:]]*$ ]] && return 0
  case "${line}" in
    *"WARNING: Shader"* | *"ERROR: Shader"* | *"shader is not supported"* | *"No mesh data available"* | \
      *"Couldn't create a Convex Mesh"* | *"The referenced script"* | *"JobTempAlloc"* | \
      *"TextureStreamingBudget"* | "Unloading "* | "UnloadTime: "* | "Total: "*"FindLiveObjects"* | \
      *"OnLevelWasLoaded"* | *"sceneLoaded instead"* | *"will be removed in a later version of Unity"* | \
      *"Could not find video decode shader pass"*) return 0 ;;
  esac
  return 1
}

# $1 = the restart marker. Prints the earliest epoch the server may be stopped for it, 0 when it
# says nothing.
flux_marker_not_before() {
  local value
  value="$(sed -n 's/^notbefore=//p' "$1" 2>/dev/null | head -1)"
  [[ "${value}" =~ ^[0-9]+$ ]] && printf '%s' "${value}" || printf '0'
}
