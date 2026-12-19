#!/bin/bash
# Unit tests: the pure decisions in flux-lib.sh and fluxfoundry.py's file handling. No Docker, no
# Steam, no Wine, no game. Run from the repository root.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
export TZ=UTC

# shellcheck source=scripts/flux-lib.sh
FLUX_LOG="" source scripts/flux-lib.sh

pass=0
fail=0
check() { # description, expected, actual
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  expected: [%s]\n  actual:   [%s]\n' "$1" "$2" "$3"
  fi
}
status() { "$@" >/dev/null 2>&1; echo $?; }
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

# --- Inputs ------------------------------------------------------------------------------------
check "3724 is a port" "3724" "$(flux_port 3724 1)"
check "empty takes the default" "27015" "$(flux_port '' 27015)"
check "a leading zero is not octal" "9700" "$(flux_port 09700 1)"
check "port 80 is refused" "1" "$(status flux_port 80 1)"
check "a word is not a port" "1" "$(status flux_port abc 1)"
check "distinct ports" "0" "$(status flux_ports_distinct 3724 27015 9700)"
check "a port used twice" "1" "$(status flux_ports_distinct 3724 3724 9700)"
check "restart time 5:00" "05:00" "$(flux_restart_time 5:00)"
check "restart time off" "" "$(flux_restart_time off)"
check "restart time 24:00 refused" "1" "$(status flux_restart_time 24:00)"
# 2026-10-11 12:00 UTC = 1791720000
check "next 05:00 after noon is tomorrow" "$((1791720000 - 43200 + 86400 + 18000))" "$(flux_next_daily 1791720000 05:00)"
check "next 13:30 after noon is today" "$((1791720000 + 5400))" "$(flux_next_daily 1791720000 13:30)"
# Clock changes (Europe/Lisbon, 2026): 10-25 a 25 h day, 03-29 a 23 h day; New York 2027-03-14 skips 02:00-03:00.
lis() { TZ=Europe/Lisbon date -d "@$(TZ=Europe/Lisbon flux_next_daily "$(TZ=Europe/Lisbon date -d "$1" +%s)" "$2")" '+%F %H:%M'; }
check "the 25-hour day: 00:15 passed, the next is tomorrow's, not a repeat an hour on" "2026-10-26 00:15" "$(lis '2026-10-25 00:30' 00:15)"
check "the 23-hour day: 23:30 asking for 23:00 gets the next day, not a skipped one" "2026-03-29 23:00" "$(lis '2026-03-28 23:30' 23:00)"
ny() { TZ=America/New_York date -d "@$(TZ=America/New_York flux_next_daily "$(TZ=America/New_York date -d "$1" +%s)" "$2")" '+%F %H:%M'; }
check "a time the clocks skip is taken an hour later, not turned off" "2027-03-14 03:30" "$(ny '2027-03-13 20:00' 02:30)"
check "the wine path of a folder" 'Z:\mnt\foundry\data\persistent' "$(flux_wine_path /mnt/foundry/data/persistent)"

# --- Restart budget ----------------------------------------------------------------------------
check "old restarts drop out of the window" "950 990" "$(flux_restarts_in_window 1000 100 800 950 990)"
check "a crash counts" "0" "$(status flux_restart_counts 'the server ended on its own (exit 139)')"
check "a game update does not count" "1" "$(status flux_restart_counts 'planned: game update 1 -> 2')"
check "a panel restart does not count" "1" "$(status flux_restart_counts 'requested: from the panel')"
check "prune keeps the newest" "c d" "$(flux_files_to_prune 2 a b c d | tr '\n' ' ' | sed 's/ $//')"
check "marker notbefore" "123" "$(printf 'x\nnotbefore=123\n' >"${tmp}/m"; flux_marker_not_before "${tmp}/m")"
check "marker without notbefore" "0" "$(printf 'x\n' >"${tmp}/m"; flux_marker_not_before "${tmp}/m")"

# --- Steam: a refused manifest, the content log ------------------------------------------------
denial="[2026-12-19 02:04:52] CDepotDownloadMgr::BYldRequestDepotManifest(App: 2915550, Depot: 2915551, Manifest: 992661325890226997, branch: ): Failed to get manifest request code, 'Access Denied'"
check "a refused manifest of the app is seen" "0" "$(status flux_manifest_denied 2915550 <<<"${denial}")"
check "one of another app is not" "1" "$(status flux_manifest_denied 228980 <<<"${denial}")"
check "a failure without the refusal is not" "1" "$(status flux_manifest_denied 2915550 <<<"[x] AppID 2915550 update canceled : Failed downloading 1 manifests (No connection)")"
check "an empty log is not" "1" "$(status flux_manifest_denied 2915550 </dev/null)"
printf 'abc' >"${tmp}/sz"
check "the size of a file" "3" "$(flux_file_size "${tmp}/sz")"
check "the size of a missing file is 0" "0" "$(flux_file_size "${tmp}/none")"

# --- Log noise ---------------------------------------------------------------------------------
check "shader warnings are noise" "0" "$(status flux_noise <<<"WARNING: Shader Unsupported: 'Hidden/X' - All subshaders removed")"
check "blank lines are noise" "0" "$(status flux_noise <<<"   ")"
check "the ready line is not noise" "1" "$(status flux_noise <<<"Dedicated server is now running!")"
check "a save is not noise" "1" "$(status flux_noise <<<"Autosave created: W\\_autosave_1")"

# --- Steam builds and branches ---------------------------------------------------------------
printf '"AppState"\n{\n\t"appid"\t\t"2915550"\n\t"buildid"\t\t"23077596"\n}\n' >"${tmp}/manifest.acf"
check "installed build" "23077596" "$(flux_installed_build "${tmp}/manifest.acf")"
check "no BetaKey is the public branch" "public" "$(flux_installed_branch "${tmp}/manifest.acf")"
printf '"AppState"\n{\n\t"buildid"\t\t"27038313"\n\t"UserConfig"\n\t{\n\t\t"BetaKey"\t\t"experimental_update5"\n\t}\n}\n' >"${tmp}/manifest-beta.acf"
check "a BetaKey is the installed branch" "experimental_update5" "$(flux_installed_branch "${tmp}/manifest-beta.acf")"
# The real app_info_print of app 2915550 (2026-12-01), trimmed: the depots carry a "public" manifest block too.
cat >"${tmp}/appinfo.vdf" <<'VDF'
"2915550"
{
	"depots"
	{
		"2915551"
		{
			"manifests"
			{
				"public"
				{
					"gid"		"835776136045916155"
					"size"		"2436587934"
				}
				"experimental_update5"
				{
					"gid"		"6142894730095536589"
				}
			}
		}
		"branches"
		{
			"public"
			{
				"buildid"		"23077596"
				"timeupdated"		"1777902339"
			}
			"experimental_update5"
			{
				"buildid"		"27038313"
				"description"		"Experimental Update 5"
			}
			"legacy_update_1"
			{
				"buildid"		"20466185"
			}
		}
		"privatebranches"		"1"
	}
}
VDF
check "public build, from the branches section" "23077596" "$(flux_public_build <"${tmp}/appinfo.vdf")"
check "an experimental branch's build" "27038313" "$(flux_branch_build experimental_update5 <"${tmp}/appinfo.vdf")"
check "a legacy branch's build" "20466185" "$(flux_branch_build legacy_update_1 <"${tmp}/appinfo.vdf")"
check "a branch that is not there has no build" "" "$(flux_branch_build nope <"${tmp}/appinfo.vdf")"
check "the branch names" "public experimental_update5 legacy_update_1" "$(flux_branch_names <"${tmp}/appinfo.vdf" | tr '\n' ' ' | sed 's/ $//')"
check "branch: empty is public" "public" "$(flux_branch_clean '')"
check "branch: default is public" "public" "$(flux_branch_clean ' Default ')"
check "branch: a name is kept as typed" "experimental_update5" "$(flux_branch_clean ' experimental_update5 ')"
check "branch: a space inside is refused" "1" "$(status flux_branch_clean 'a b')"
check "branch: a quote is refused" "1" "$(status flux_branch_clean 'a"b')"
check "beta words are SEPARATE arguments" "-beta|experimental_update5" "$(flux_beta_args experimental_update5 public | tr '\n' '|' | sed 's/|$//')"
check "public on a public install: no beta words" "" "$(flux_beta_args public public)"
check "public on a fresh install: no beta words" "" "$(flux_beta_args public '')"
check "back to public from a beta: -beta public" "-beta|public" "$(flux_beta_args public experimental_update5 | tr '\n' '|' | sed 's/|$//')"

# --- fluxfoundry.py ----------------------------------------------------------------------------
data="${tmp}/data"
server="${tmp}/server"
mkdir -p "${server}/steamapps"
cp "${tmp}/manifest.acf" "${server}/steamapps/appmanifest_2915550.acf"
echo "0.6.0.26518" >"${server}/version.txt"
fnd() { # VAR=value... command args: fluxfoundry.py with exactly these variables
  local vars=()
  while [[ "${1:-}" == *=* ]]; do vars+=("$1"); shift; done
  env -i PATH="${PATH}" HOME="${tmp}" FLUX_DATA_DIR="${data}" FLUX_SERVER_DIR="${server}" \
    FLUX_RESTART_MARKER="${tmp}/restart-marker" "${vars[@]}" python3 scripts/fluxfoundry.py "$@"
}
jget() { python3 -c 'import json,sys
d=json.load(sys.stdin)
for k in sys.argv[1].split("."):
    d = d[int(k)] if isinstance(d, list) else d.get(k)
print(d)' "$1"; }
cfg() { sed -n "s/^$1=//p" "${server}/app.cfg"; }

fnd apply >"${tmp}/apply.out"
check "apply writes app.cfg with the defaults" "FOUNDRY Server" "$(cfg server_name)"
check "the default world" "FoundryWorld" "$(cfg server_world_name)"
check "the default ports" "3724 27015" "$(cfg server_port) $(cfg server_query_port)"
check "private by default" "false" "$(cfg server_is_public)"
check "autosave default" "300" "$(cfg autosave_interval)"
check "no password line without one" "0" "$(grep -c '^server_password' "${server}/app.cfg")"
check "no flag lines when off" "0" "$(grep -c 'when_empty' "${server}/app.cfg")"
check "the persistent folder is a Z: path on the data volume" "Z:${data//\//\\}\\persistent" "$(cfg server_persistent_data_override_folder)"
check "steam_appid.txt is the game's own id" "983870" "$(cat "${server}/steam_appid.txt")"
check "the saves folder exists" "0" "$(status test -d "${data}/persistent/save")"

# The environment seeds the settings once, and again only when it CHANGES; the panel wins in between.
fnd FOUNDRY_SERVER_NAME="Env Name" FOUNDRY_MAX_PLAYERS=6 FOUNDRY_PUBLIC=true FOUNDRY_PASSWORD=sesame apply >/dev/null
check "env: name" "Env Name" "$(cfg server_name)"
check "env: players" "6" "$(cfg server_max_players)"
check "env: public" "true" "$(cfg server_is_public)"
check "env: password" "sesame" "$(cfg server_password)"
fnd set-settings '{"server_name":"Panel Name","server_max_players":10}' >/dev/null
fnd FOUNDRY_SERVER_NAME="Env Name" FOUNDRY_MAX_PLAYERS=6 FOUNDRY_PUBLIC=true FOUNDRY_PASSWORD=sesame apply >/dev/null
check "the same old env does not undo the panel (name)" "Panel Name" "$(cfg server_name)"
check "nor the players" "10" "$(cfg server_max_players)"
fnd FOUNDRY_SERVER_NAME="Env Two" FOUNDRY_MAX_PLAYERS=6 FOUNDRY_PUBLIC=true FOUNDRY_PASSWORD=sesame apply >/dev/null
check "a CHANGED env value is applied" "Env Two" "$(cfg server_name)"
check "while the unchanged one still does not override the panel" "10" "$(cfg server_max_players)"
fnd FOUNDRY_SERVER_NAME="Env Two" FOUNDRY_MAX_PLAYERS=6 FOUNDRY_PUBLIC=true FOUNDRY_PASSWORD="" apply >/dev/null
check "an emptied password variable removes the password" "0" "$(grep -c '^server_password' "${server}/app.cfg")"
fnd FOUNDRY_SETTINGS_JSON='{"autosave_interval":120,"max_transfer_rate":2048}' apply >/dev/null
check "FOUNDRY_SETTINGS_JSON: autosave" "120" "$(cfg autosave_interval)"
check "FOUNDRY_SETTINGS_JSON: transfer rate" "2048" "$(cfg max_transfer_rate)"
fnd FOUNDRY_SETTINGS_JSON='{"autosave_interval":9999}' apply >"${tmp}/apply.out"
check "a bad JSON value is skipped with a warning" "1" "$(grep -c 'WARN FOUNDRY_SETTINGS_JSON: autosave_interval' "${tmp}/apply.out")"
fnd FOUNDRY_MAX_PLAYERS=99 apply >"${tmp}/apply.out"
check "a bad env value is refused and the old value kept" "1" "$(grep -c "WARN FOUNDRY_MAX_PLAYERS='99'" "${tmp}/apply.out")"
check "ports: the env wins" "31000 31001" "$(fnd FOUNDRY_GAME_PORT=31000 FOUNDRY_QUERY_PORT=31001 apply >/dev/null; echo "$(cfg server_port) $(cfg server_query_port)")"
check "ports: port 80 is refused" "2" "$(fnd FOUNDRY_GAME_PORT=80 apply >/dev/null 2>&1; echo $?)"
check "ports: the same port twice is refused" "2" "$(fnd FOUNDRY_GAME_PORT=31000 FOUNDRY_QUERY_PORT=31000 apply >/dev/null 2>&1; echo $?)"

# Settings through the panel.
check "set-settings accepts valid values" "True" "$(fnd set-settings '{"pause_server_when_empty":true,"server_is_public":"false"}' | jget ok)"
fnd apply >/dev/null
check "a flag setting writes its line when on" "pause_server_when_empty=true" "$(grep '^pause_server_when_empty' "${server}/app.cfg")"
check "set-settings refuses an unknown key" "False" "$(fnd set-settings '{"nope":1}' | jget ok)"
check "set-settings refuses the ports (the deployment owns them)" "False" "$(fnd set-settings '{"server_port":4000}' | jget ok)"
check "set-settings refuses players over the game's own limit" "False" "$(fnd set-settings '{"server_max_players":33}' | jget ok)"
check "set-settings refuses a bad world name" "False" "$(fnd set-settings '{"server_world_name":"a/b"}' | jget ok)"
check "a refusal changes nothing (atomic)" "10" "$(fnd settings | jget config.server_max_players)"
check "null removes a setting (the default applies again)" "300" "$(fnd set-settings '{"autosave_interval":null}' >/dev/null; fnd settings | jget config.autosave_interval)"
check "settings reports the rules" "1" "$(fnd settings | jget rules.server_max_players.min)"
check "and which settings the env owns" "[]" "$(fnd settings | jget envOwned)"
check "control characters never reach app.cfg" "1" "$(fnd set-settings '{"server_name":"a\nb c"}' >/dev/null; fnd apply >/dev/null; grep -c '^server_name=a b c$' "${server}/app.cfg")"
check "an = in the name is refused (the game's parser drops the whole line)" "False" "$(fnd set-settings '{"server_name":"a=b"}' | jget ok)"
check "and in the password" "False" "$(fnd set-settings '{"server_password":"p=1"}' | jget ok)"
check "the reason is in the answer" "1" "$(fnd set-settings '{"server_name":"a=b"}' | grep -c 'cannot contain the = character')"
check "spaces, quotes, # and accents are fine" "True" "$(fnd set-settings '{"server_name":"Fab'"'"'s \"Test\" #1 (ünï)"}' | jget ok)"
check "an env value with = is refused and the old one kept" "1" "$(fnd FOUNDRY_SERVER_NAME='a=b' apply 2>&1 | grep -c "WARN FOUNDRY_SERVER_NAME='a=b'")"

# Worlds: a ring of autosaves, the newest by mtime.
w="${data}/persistent/save"
mkdir -p "${w}/Alpha" "${w}/Beta"
head -c 5000 /dev/zero >"${w}/Alpha/_autosave_0"
head -c 5000 /dev/zero >"${w}/Alpha/_autosave_1"
touch -d '2026-12-01 10:00' "${w}/Alpha/_autosave_0"
touch -d '2026-12-01 11:00' "${w}/Alpha/_autosave_1"
head -c 3000 /dev/zero >"${w}/Beta/_autosave_3"
check "saves lists the worlds" "Alpha Beta" "$(fnd saves | python3 -c 'import json,sys;print(" ".join(x["world"] for x in json.load(sys.stdin)["worlds"]))')"
check "saves says this image takes load-save" "True" "$(fnd saves | jget loadSave)"
check "and keeps the world as it was left" "True" "$(fnd saves | jget keepsLeft)"
check "and the newest save of each, by mtime" "_autosave_1" "$(fnd saves | python3 -c 'import json,sys;print(json.load(sys.stdin)["worlds"][0]["newest"])')"
check "use-world refuses a world that does not exist" "1" "$(status fnd use-world Nope)"
check "use-world switches" "Alpha" "$(fnd use-world Alpha >/dev/null; fnd settings | jget config.server_world_name)"
check "new-world refuses an existing name" "1" "$(status fnd new-world Alpha)"
check "new-world makes a name with a seed" "4242" "$(fnd new-world Gamma 4242 >/dev/null; fnd settings | jget config.mapseed)"
fnd apply >/dev/null
check "the seed is written for a world with no save" "4242" "$(cfg mapseed)"
mkdir -p "${w}/Gamma"
head -c 5000 /dev/zero >"${w}/Gamma/_autosave_0"
fnd apply >"${tmp}/apply.out"
check "but not for a world that has one" "0" "$(grep -c '^mapseed' "${server}/app.cfg")"
check "and the note says why" "1" "$(grep -c 'mapseed 4242 not written' "${tmp}/apply.out")"
check "delete-world refuses the world in play" "1" "$(status fnd delete-world Gamma)"
check "delete-world deletes another" "True" "$(fnd delete-world Beta | jget ok)"
check "a path in a world name is refused" "1" "$(status fnd delete-world ../x)"
fnd use-world Alpha >/dev/null

# delete-save: one file, with a safety backup first, refused while the server uses the world.
fnd state running >/dev/null
check "delete-save is refused while the server is using the world" "1" "$(status fnd delete-save Alpha _autosave_1)"
fnd state needs-fix >/dev/null
check "delete-save takes ONE file" "True" "$(fnd delete-save Alpha _autosave_1 2>/dev/null | jget ok)"
check "and the older one is now the newest" "_autosave_0" "$(fnd saves | python3 -c 'import json,sys;print(json.load(sys.stdin)["worlds"][0]["newest"])')"
check "a safety backup was made first" "1" "$(fnd backups | python3 -c 'import json,sys;print(int(any(b["why"].startswith("before deleting") for b in json.load(sys.stdin)["backups"])))')"
check "delete-save refuses a path" "1" "$(status fnd delete-save Alpha ../../x)"
fnd state stopped >/dev/null

# load-save: play from an older save. Copied aside at once (the restart's stop save may land on that very slot),
# put back as the newest at the next start, after a kept backup of the newer saves.
L="${w}/Lsv"
mkdir -p "${L}"
for i in 0 1 2; do head -c 5000 /dev/urandom >"${L}/_autosave_${i}"; done
head -c 5000 /dev/urandom >"${L}/togstart"
touch -d '2026-12-01 09:00' "${L}/togstart"
touch -d '2026-12-01 10:00' "${L}/_autosave_0"
touch -d '2026-12-01 11:00' "${L}/_autosave_1"
touch -d '2099-01-01 12:00' "${L}/_autosave_2"
picked="$(md5sum <"${L}/_autosave_0")"
fnd use-world Alpha >/dev/null
check "load-save refuses a world that does not exist" "1" "$(status fnd load-save Nope _autosave_0)"
check "load-save refuses a file that does not exist" "1" "$(status fnd load-save Lsv _autosave_9)"
check "load-save refuses a path" "1" "$(status fnd load-save Lsv ../../x)"
fnd state running >/dev/null
python3 - "${data}" Lsv <<'PY'
import json, sys
p = sys.argv[1] + "/flux/state.json"; s = json.load(open(p)); s["world"] = sys.argv[2]; json.dump(s, open(p, "w"))
PY
check "load-save refuses the newest of the world in play" "1" "$(status fnd load-save Lsv _autosave_2)"
rm -f "${tmp}/restart-marker"
check "load-save refuses a file saved again since the panel read it" "1" "$(status fnd load-save Lsv _autosave_0 "$(( $(date -d '2026-12-01 10:00' +%s) - 60 ))")"
check "load-save takes an older one (with the time the panel showed)" "True" "$(fnd load-save lsv _autosave_0 "$(date -d '2026-12-01 10:00' +%s)" | jget ok)"
check "and asks a running server to restart" "1" "$(grep -c 'requested: load Lsv/_autosave_0' "${tmp}/restart-marker")"
rm -f "${tmp}/restart-marker"
check "and the world becomes the configured one" "Lsv" "$(fnd settings | jget config.server_world_name)"
check "status says what is pending" "_autosave_0" "$(fnd status | jget loadPending.file)"
# The stop save of the restart overwrites the picked slot: the staged copy still holds the picked save.
head -c 5000 /dev/urandom >"${L}/_autosave_0"
touch -d '2099-01-01 13:00' "${L}/_autosave_0"
stopsave="$(md5sum <"${L}/_autosave_0")"
fnd state stopped >/dev/null
fnd do-load >"${tmp}/load.out" 2>&1
check "do-load puts the picked save back" "${picked}" "$(md5sum <"${L}/_autosave_0")"
check "as the newest of the world, even over a file dated in the future" "_autosave_0" "$(fnd saves | python3 -c 'import json,sys;print([x for x in json.load(sys.stdin)["worlds"] if x["world"]=="Lsv"][0]["newest"])')"
check "the world as it was left (the stop save) stays in the list under its own name" "${stopsave}" "$(cat "${L}"/before_load_* | md5sum)"
check "just below the loaded file, with the stop save's own time" "before_load_" "$(fnd saves | python3 -c 'import json,sys;w=[x for x in json.load(sys.stdin)["worlds"] if x["world"]=="Lsv"][0];print(w["files"][1]["name"][:12])')"
check "and lastLoad names it" "before_load_" "$(fnd saves | python3 -c 'import json,sys;print(json.load(sys.stdin)["lastLoad"]["left"][:12])')"
check "after a kept backup holding the stop save" "${stopsave}" "$(b="$(fnd backups | python3 -c 'import json,sys;print([b for b in json.load(sys.stdin)["backups"] if b["why"]=="before loading Lsv/_autosave_0"][0]["name"])')"; tar -xzOf "${data}/flux/backups/${b}" save/Lsv/_autosave_0 | md5sum)"
check "nothing is pending afterwards" "None" "$(fnd status | jget loadPending)"
check "saves says the last load was made, with the request's id" "True" "$(fnd saves | jget lastLoad.ok)"
check "no staged copy is left" "1" "$(status test -e "${data}/flux/load-pending")"
check "do-load with nothing pending is quiet" "" "$(fnd do-load 2>&1)"
for i in 1 2 3 4; do fnd backup "before loading Lsv/x${i}" force >/dev/null 2>&1; sleep 1; done
check "only the newest 3 backups made before a load are kept" "3" "$(fnd backups | python3 -c 'import json,sys;print(sum(b["why"].startswith("before loading") for b in json.load(sys.stdin)["backups"]))')"
check "the other kept ones stay" "1" "$(fnd backups | python3 -c 'import json,sys;print(int(any(b["why"].startswith("before deleting") for b in json.load(sys.stdin)["backups"])))')"
# A full ring: the backup before a load holds EVERY autosave of that world (the next one written over is newer than the pick).
F="${w}/Full"
mkdir -p "${F}"
for i in 0 1 2 3 4; do head -c 5000 /dev/urandom >"${F}/_autosave_${i}"; touch -d "2026-12-01 1${i}:00" "${F}/_autosave_${i}"; done
fnd load-save Full _autosave_1 >/dev/null
fnd do-load >/dev/null 2>&1
check "the backup before a load holds the whole ring of that world" "5" "$(b="$(fnd backups | python3 -c 'import json,sys;print([b for b in json.load(sys.stdin)["backups"] if b["why"]=="before loading Full/_autosave_1"][0]["name"])')"; tar -tzf "${data}/flux/backups/${b}" | grep -c '^save/Full/_autosave_')"
# A load-save that arrives while do-load runs is kept for the next start, not lost with the first.
fnd load-save Full _autosave_0 >/dev/null
python3 - "${data}" "${PWD}/scripts" >/dev/null 2>&1 <<'PY'
import os, sys, json, subprocess
data, scripts = sys.argv[1], sys.argv[2]
os.environ.update(FLUX_DATA_DIR=data, FLUX_SERVER_DIR=os.path.dirname(data) + "/server", FLUX_RESTART_MARKER=os.path.dirname(data) + "/restart-marker")
sys.path.insert(0, scripts)
sys.argv = ["fluxfoundry.py"]
import fluxfoundry as ff
real = ff.make_backup
def slow(*a, **k):
    subprocess.run([sys.executable, scripts + "/fluxfoundry.py", "load-save", "Full", "_autosave_2"], check=True, capture_output=True)
    return real(*a, **k)
ff.make_backup = slow
ff.cmd_do_load([])
PY
check "a load asked during do-load stays pending" "_autosave_2" "$(fnd status | jget loadPending.file)"
check "with its own copy" "0" "$(status test -f "${data}/flux/load-pending/_autosave_2")"
check "and the first load was made" "True" "$(fnd saves | jget lastLoad.ok)"
check "use-world drops a pending load" "None" "$(fnd use-world Full >/dev/null; fnd status | jget loadPending)"
check "and its copy" "1" "$(status test -e "${data}/flux/load-pending")"
rm -rf "${F}"
fnd use-world Lsv >/dev/null
# Only the newest 2 kept-left files stay per world.
for i in 1 2 3; do head -c 5000 /dev/urandom >"${L}/before_load_2026120${i}_1000"; touch -d "2026-12-0${i} 10:00" "${L}/before_load_2026120${i}_1000"; done
fnd load-save Lsv _autosave_1 >/dev/null
fnd do-load >/dev/null 2>&1
check "only the newest 2 kept-left files stay" "2" "$(find "${L}" -maxdepth 1 -name 'before_load_*' | wc -l)"
check "the two kept are the newest (both made today, the old dated ones went)" "2" "$(find "${L}" -maxdepth 1 -name "before_load_$(date -u +%Y%m%d)_*" | wc -l)"
check "a non-ring save (a manual one) can be picked too" "True" "$(fnd load-save Lsv togstart | jget ok)"
fnd restore "$(fnd backups | python3 -c 'import json,sys;print(json.load(sys.stdin)["backups"][0]["name"])')" >/dev/null
check "a restore drops a pending load (it would land on the restored world)" "None" "$(fnd status | jget loadPending)"
check "load-save refuses while a restore waits" "1" "$(status fnd load-save Lsv togstart)"
rm -f "${data}/flux/restore-pending.json"
fnd load-save Lsv togstart >/dev/null
rm -rf "${L}"
check "a world deleted before the start: do-load warns and drops it" "1" "$(fnd do-load 2>&1 | grep -c 'WARN the save to load is gone')"
check "and leaves nothing pending" "None" "$(fnd status | jget loadPending)"
check "and tells the panel the load was not made" "False gone" "$(fnd saves | python3 -c 'import json,sys;l=json.load(sys.stdin)["lastLoad"];print(l["ok"],l["why"])')"
fnd use-world Alpha >/dev/null

# load-failed: the state names what to do.
fnd load-failed Alpha _autosave_0 >/dev/null
check "load-failed sets needs-fix" "needs-fix" "$(fnd status | jget state)"
check "with the file" "_autosave_0" "$(fnd status | jget loadFailed.file)"
check "and the way out in the message" "1" "$(fnd status | jget message | grep -c 'Delete that save file')"
fnd state running >/dev/null
check "running again clears it" "None" "$(fnd status | jget loadFailed)"
fnd load-failed Alpha _autosave_0 >/dev/null
fnd state needs-fix "bad port" >/dev/null
check "a later needs-fix for another reason does not keep the save problem" "None" "$(fnd status | jget loadFailed)"
fnd state stopped >/dev/null

fnd newer-save 29455 26518 Alpha _autosave_3 >/dev/null
check "newer-save sets needs-fix with the reason" "newer-save" "$(fnd status | jget loadFailed.reason)"
check "and the builds in the message" "1" "$(fnd status | jget message | grep -c 'build 29455.*build 26518')"
fnd state stopped >/dev/null

# Export, import.
mkdir -p "${data}/flux/exports" "${data}/flux/uploads"
check "export-save writes a zip" "True" "$(fnd export-save Alpha "${data}/flux/exports/alpha.zip" | jget ok)"
check "import-save refuses a world that has a save" "1" "$(status fnd import-save "${data}/flux/exports/alpha.zip" Alpha)"
cp "${data}/flux/exports/alpha.zip" "${data}/flux/uploads/in.zip"
check "import-save makes a new world from it" "True" "$(fnd import-save "${data}/flux/uploads/in.zip" Delta | jget ok)"
check "with the files" "_autosave_0" "$(ls "${w}/Delta")"
check "and removes the upload" "1" "$(status test -e "${data}/flux/uploads/in.zip")"
python3 - "${data}/flux/uploads/evil.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("../evil", "x" * 5000)
PY
check "import-save refuses a path that leaves the folder" "1" "$(status fnd import-save "${data}/flux/uploads/evil.zip" Evil)"
check "and leaves no world behind" "1" "$(status test -e "${w}/Evil")"
python3 - "${data}/flux/uploads/tiny.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("W/_autosave_0", "x")
PY
check "import-save refuses a file too small to be a save" "1" "$(status fnd import-save "${data}/flux/uploads/tiny.zip" Tiny)"
python3 - "${data}/flux/uploads/flat.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("_autosave_2", "x" * 5000)
    z.writestr("notes.txt", "x" * 5000)
PY
python3 - "${data}/flux/uploads/two.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("A/_autosave_0", "x" * 3000)
    z.writestr("B/_autosave_0", "x" * 4000)
    z.writestr("B/_autosave_1", "x" * 4000)
PY
check "import-save refuses an archive with two world folders" "1" "$(status fnd import-save "${data}/flux/uploads/two.zip" Two)"
check "and leaves no world behind for it" "1" "$(status test -e "${w}/Two")"
check "import-save takes a flat archive too" "True" "$(fnd import-save "${data}/flux/uploads/flat.zip" Flat | jget ok)"
check "a bad world name is refused on import" "1" "$(status fnd import-save "${data}/flux/uploads/flat.zip" 'a b')"

# Branches.
check "the wanted branch is public by default" "public" "$(fnd wanted-branch)"
fnd note-branches public=100 experimental_update5=200 bad=x >/dev/null
check "set-branch refuses a name Steam does not offer" "1" "$(status fnd set-branch nope)"
check "set-branch refuses a bad name" "1" "$(status fnd set-branch 'a b')"
check "set-branch takes an offered one" "experimental_update5" "$(fnd set-branch experimental_update5 >/dev/null; fnd wanted-branch)"
check "branch lists what Steam offers" "200" "$(fnd branch | jget available.experimental_update5)"
check "status shows the mismatch (installed public, wanted experimental)" "True" "$(fnd status | jget branchMismatch)"
check "FOUNDRY_BRANCH sets it when it changes" "legacy_update_1" "$(fnd FOUNDRY_BRANCH=legacy_update_1 apply >/dev/null; fnd wanted-branch)"
check "the panel then owns it: the same env does not undo it" "public" "$(fnd set-branch public >/dev/null; fnd FOUNDRY_BRANCH=legacy_update_1 apply >/dev/null; fnd wanted-branch)"
check "'default' means public" "public" "$(fnd FOUNDRY_BRANCH=default apply >/dev/null; fnd wanted-branch)"
check "status version comes from version.txt" "0.6.0.26518" "$(fnd status | jget version)"
check "status installed branch" "public" "$(fnd status | jget branch)"

# Backups: the newest settled autosaves of every world + the settings.
rm -rf "${data}/flux/backups"
mkdir -p "${w}/Big"
for i in 0 1 2 3 4; do
  head -c 4000 /dev/zero >"${w}/Big/_autosave_${i}"
  touch -d "2026-12-01 1${i}:00" "${w}/Big/_autosave_${i}"
done
head -c 4000 /dev/zero >"${w}/Big/manual_save"
fnd backup test >/dev/null
b="$(fnd backups | jget backups.0.name)"
check "a backup is named for the game" "1" "$(grep -c -- '-foundry.tar.gz$' <<<"${b}")"
check "it keeps only the newest 3 autosaves per world" "3" "$(tar -tzf "${data}/flux/backups/${b}" | grep -c 'save/Big/_autosave_')"
check "and the newest ones" "1" "$(tar -tzf "${data}/flux/backups/${b}" | grep -c 'save/Big/_autosave_4')"
check "and every other file" "1" "$(tar -tzf "${data}/flux/backups/${b}" | grep -c 'save/Big/manual_save')"
check "and the settings" "1" "$(tar -tzf "${data}/flux/backups/${b}" | grep -c 'flux/settings.json')"
check "a second backup within the hour is skipped" "1" "$(fnd backup again | grep -c skipped)"
check "unless forced" "1" "$(fnd backup forced force | grep -c 'backup 2')"
# A forced backup while the game RUNS still skips a file written seconds ago (it may be half written).
fnd note world Big >/dev/null
fnd state running >/dev/null
touch "${w}/Big/_autosave_4"
fnd backup live force >/dev/null
bl="$(fnd backups | jget backups.0.name)"
check "a forced backup with the server up leaves out a save written just now" "0" "$(tar -tzf "${data}/flux/backups/${bl}" | grep -c 'save/Big/_autosave_4')"
check "and still takes the settled ones" "1" "$(tar -tzf "${data}/flux/backups/${bl}" | grep -c 'save/Big/_autosave_3')"
fnd state stopped >/dev/null
touch -d "2026-12-01 14:00" "${w}/Big/_autosave_4"
rm -rf "${w}/Big"
check "restore asks for the backup" "True" "$(fnd restore "${b}" | jget ok)"
fnd do-restore >/dev/null
check "do-restore brings the world back" "0" "$(status ls "${w}/Big/_autosave_4")"
check "and takes a safety backup first" "1" "$(fnd backups | python3 -c 'import json,sys;print(int(any(x["why"].startswith("before restoring") for x in json.load(sys.stdin)["backups"])))')"
check "restore refuses a name that is not a backup" "1" "$(status fnd restore ../../etc/passwd)"
check "a backup of an empty install is skipped" "1" "$(rm -rf "${w:?}"/*; fnd backup empty force | grep -c 'nothing saved')"

# --- Found by the independent check (each one reproduced on the real server or in the harness first) ---
rm -rf "${data}/persistent/save" "${data}/flux/backups"; mkdir -p "${data}/persistent/save/Alpha" "${data}/flux/uploads"
head -c 5000 /dev/zero >"${data}/persistent/save/Alpha/_autosave_1"
fnd set-settings '{"server_world_name":"Alpha"}' >/dev/null
check "world names are not case sensitive: new-world alpha is refused while Alpha exists" "1" "$(status fnd new-world alpha)"
check "and a trailing dot is not a different world" "1" "$(status fnd new-world 'Alpha.')"
check "a world name cannot end in a dot (Windows strips it)" "False" "$(fnd set-settings '{"server_world_name":"a."}' | jget ok)"
check "delete-world refuses the played world under another spelling" "1" "$(status fnd delete-world ALPHA)"
mkdir -p "${data}/persistent/save/Beta"; head -c 5000 /dev/zero >"${data}/persistent/save/Beta/_autosave_0"
check "use-world takes any spelling and stores the real one" "Beta" "$(fnd use-world beta >/dev/null; fnd settings | jget config.server_world_name)"
fnd use-world Alpha >/dev/null

# import-save: never into the played world, times are not the archive's, a bad zip leaves nothing.
python3 - "${data}/flux/uploads" <<'PY'
import sys, zipfile, os
d = sys.argv[1]
def mk(name, entries, date=(2030, 1, 1, 12, 0, 0)):
    with zipfile.ZipFile(os.path.join(d, name), "w", zipfile.ZIP_DEFLATED) as z:
        for n, data in entries:
            zi = zipfile.ZipInfo(n, date_time=date)
            zi.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(zi, data)
mk("ok.zip", [("W/_autosave_0", "a" * 5000), ("W/_autosave_1", "b" * 5000)])
mk("bad.zip", [("W/_autosave_0", os.urandom(6000))])
PY
python3 - "${data}/flux/uploads/bad.zip" <<'PY'
import sys
b = bytearray(open(sys.argv[1], "rb").read())
# damage the deflate stream (after the 30-byte local header + the name), keep the directory intact
i = 30 + len("W/_autosave_0")
for k in range(i + 20, i + 120):
    b[k] ^= 0xFF
open(sys.argv[1], "wb").write(b)
PY
cp "${data}/flux/uploads/ok.zip" "${data}/flux/uploads/ok2.zip"
cp "${data}/flux/uploads/ok.zip" "${data}/flux/uploads/ok3.zip"
fnd state running >/dev/null
check "import-save into the played world is refused (its stop save would win)" "1" "$(status fnd import-save "${data}/flux/uploads/ok.zip" Alpha)"
fnd state stopped >/dev/null
check "import-save refuses another spelling of an existing world" "1" "$(status fnd import-save "${data}/flux/uploads/ok2.zip" alpha)"
check "import-save into a new name works" "True" "$(fnd import-save "${data}/flux/uploads/ok3.zip" Imp | jget ok)"
check "the imported files are not in the future (the zip said 2030)" "0" "$(find "${data}/persistent/save/Imp" -type f -newermt '+1 minute' | wc -l)"
check "and keep the archive's order (_autosave_1 is the newer)" "_autosave_1" "$(fnd saves | python3 -c 'import json,sys;print([w for w in json.load(sys.stdin)["worlds"] if w["world"]=="Imp"][0]["newest"])')"
check "a corrupt zip is an answer, not a traceback" "False" "$(fnd import-save "${data}/flux/uploads/bad.zip" Bad | jget ok)"
check "and leaves no world behind to block a retry" "1" "$(status test -e "${data}/persistent/save/Bad")"
check "nor a temp folder" "0" "$(find "${data}/persistent/save" -maxdepth 1 -name '.flux-import-*' | wc -l)"
check "nor the upload" "1" "$(status test -e "${data}/flux/uploads/bad.zip")"

# A blank env value is the default (the hub's docker exec sees NAME= for a blank parameter).
check "FLUX_IMPORT_MAX_BYTES= does not break the CLI" "True" "$(fnd FLUX_IMPORT_MAX_BYTES= status | python3 -c 'import json,sys;print("state" in json.load(sys.stdin))')"
check "FLUX_BACKUP_KEEP= does not break delete-save" "True" "$(fnd FLUX_BACKUP_KEEP= delete-save Imp _autosave_0 2>/dev/null | jget ok)"
check "FLUX_BACKUP_MIN_AGE_MINUTES= does not break a backup" "1" "$(fnd FLUX_BACKUP_MIN_AGE_MINUTES= backup blank 2>&1 | grep -c 'backup 2\|skipped')"

# A forced backup holds the newest save (the stop save of a restart lands seconds before a restore runs); a periodic one waits for it to settle.
rm -rf "${data}/flux/backups"
touch -d '-1 hour' "${data}/persistent/save/Alpha/_autosave_1"
head -c 5000 /dev/zero >"${data}/persistent/save/Alpha/_autosave_2"
fnd backup periodic force >/dev/null
b="$(fnd backups | jget backups.0.name)"
check "a forced backup includes a save written a second ago" "1" "$(tar -tzf "${data}/flux/backups/${b}" | grep -c 'save/Alpha/_autosave_2')"
rm -rf "${data}/flux/backups"
fnd backup periodic >/dev/null
b="$(fnd backups | jget backups.0.name)"
check "a periodic one leaves it for the next time (the game may be writing it)" "0" "$(tar -tzf "${data}/flux/backups/${b}" | grep -c 'save/Alpha/_autosave_2')"

# A backup that is damaged is a warning, and the worlds stay.
fnd backup mine force >/dev/null
b="$(fnd backups | jget backups.0.name)"
cp "${data}/flux/backups/${b}" "${data}/flux/backups/20200101-000000-foundry.tar.gz"
truncate -s 100 "${data}/flux/backups/20200101-000000-foundry.tar.gz"
fnd restore 20200101-000000-foundry.tar.gz >/dev/null
check "restoring a truncated backup warns, and does not raise" "1" "$(fnd do-restore 2>&1 | grep -c 'WARN the restore of 20200101-000000-foundry.tar.gz failed')"
check "the world is untouched" "0" "$(status test -f "${data}/persistent/save/Alpha/_autosave_2")"

# Settings from a backup are checked again before they reach app.cfg.
printf '%s' '{"server_name":"a\nserver_port=1","server_world_name":"../../x","server_max_players":"lots","autosave_interval":120}' >"${data}/flux/settings.json"
fnd apply >/dev/null
check "a tampered name cannot add a line to app.cfg" "0" "$(grep -c '^server_port=1$' "${server}/app.cfg")"
check "a tampered world name is the default" "FoundryWorld" "$(sed -n 's/^server_world_name=//p' "${server}/app.cfg")"
check "a value that is not a number is the default" "8" "$(sed -n 's/^server_max_players=//p' "${server}/app.cfg")"
check "and a good one stays" "120" "$(sed -n 's/^autosave_interval=//p' "${server}/app.cfg")"
check "a lone surrogate is dropped, not a traceback" "True" "$(fnd set-settings '{"server_name":"\ud800x"}' | jget ok)"
check "and leaves no temp file on the synced volume" "0" "$(find "${data}/flux" -maxdepth 1 -name '.flux-*' | wc -l)"
fnd set-settings '{"server_world_name":"Alpha"}' >/dev/null

# delete-save checks the world the server RUNS too, not only the configured one.
fnd apply >/dev/null
fnd state running >/dev/null
fnd use-world Beta >/dev/null
check "delete-save refuses the running world after use-world moved the config" "1" "$(status fnd delete-save Alpha _autosave_2)"
fnd state stopped >/dev/null
fnd use-world Alpha >/dev/null

# Players from the log survive the live log being capped mid-session.
mkdir -p "${tmp}/logs"
printf '%s\n' 'Dedicated server is now running!' 'New client connected (id: 1)' 'New client connected (id: 2)' >"${tmp}/logs/20261201-100000-server.log"
printf '%s\n' 'New client connected (id: 3)' 'server_clientDisconnectCB, cID: 1' >"${tmp}/logs/current.log"
fnd state running >/dev/null
check "players after the live log was emptied by the cap (rotated file read first)" "2" "$(fnd FLUX_GAME_LOG="${tmp}/logs/current.log" players)"
fnd state starting >/dev/null
check "but not while a start is under way (the rotated file is the PREVIOUS generation)" "" "$(fnd FLUX_GAME_LOG="${tmp}/logs/current.log" players)"
fnd state stopped >/dev/null
check "status carries branchUnavailable" "gone" "$(fnd note branchUnavailable gone >/dev/null; fnd status | jget branchUnavailable)"
fnd note branchUnavailable >/dev/null

# The generation counter moves when preparing starts (so a restart that ends in needs-fix is visible), once per start.
rm -f "${data}/flux/state.json"
fnd state running >/dev/null
g0="$(fnd status | jget generation)"
fnd state updating "x" >/dev/null
fnd state starting "x" >/dev/null
fnd state running >/dev/null
check "updating then starting is ONE new generation" "$((g0 + 1))" "$(fnd status | jget generation)"
fnd state updating "x" >/dev/null
fnd state needs-fix "bad port" >/dev/null
check "a restart that ends in needs-fix is still a new generation" "$((g0 + 2))" "$(fnd status | jget generation)"
fnd state needs-fix "bad port" >/dev/null
check "and needs-fix again is not" "$((g0 + 2))" "$(fnd status | jget generation)"
# A container that died while updating: the supervisor starts from `stopped`, so the next `updating` is new.
fnd state updating "x" >/dev/null
fnd state stopped >/dev/null
gq="$(fnd status | jget generation)"
fnd state updating "x" >/dev/null
check "an updating after a container start is a new generation" "$((gq + 1))" "$(fnd status | jget generation)"
fnd state stopped >/dev/null

# Update bookkeeping.
fnd update-target 111 >/dev/null
check "a target that was not reached is remembered as failed" "1" "$(fnd update-check | grep -c 'did not install')"
check "update-skip says to skip that build for hours" "0" "$(status fnd update-skip 111)"
check "but not another build" "1" "$(status fnd update-skip 222)"

# A2S parsing: the build is split off the server name.
check "A2S info: name, version, players" "Hi|0.6.0.26518|3|32" "$(python3 - <<'PY'
import importlib.util
spec = importlib.util.spec_from_file_location("ff", "scripts/fluxfoundry.py")
ff = importlib.util.module_from_spec(spec); spec.loader.exec_module(ff)
body = b"I\x11Hi (v0.6.0.26518)\x00Procedural\x00Foundry\x00Foundry\x00\x00\x00" + bytes([3, 32, 0]) + b"dw\x00\x01" + b"1.0.0.0\x00"
i = ff.parse_info(body)
print("|".join(str(x) for x in (i["name"], i["version"], i["players"], i["maxPlayers"])))
PY
)"

# Players from the game's log (a private server does not answer A2S): the lines are the real ones.
cat >"${tmp}/game.log" <<'LOG'
[LOG][1] 000:00:00:  Foundry CL:26518 (RELEASE)
[LOG][1] 000:00:13:  New client connected (id: 7)
[LOG][1] 000:00:15:  Dedicated server is now running!
[LOG][1] 000:26:31:  11/30/2026 11:32:25 PM: New client connected (id: 1)
[LOG][1] 000:26:31:  server_clientConnectCB, cID: 1
[LOG][1] 000:27:02:  11/30/2026 11:33:00 PM: New client connected (id: 2)
[LOG][1] 000:27:50:  server_clientDisconnectCB, cID: 1
[LOG][1] 000:28:10:  New client connected (id: 3)
LOG
logcount() { python3 - "$1" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("ff", "scripts/fluxfoundry.py")
ff = importlib.util.module_from_spec(spec); spec.loader.exec_module(ff)
print(ff.log_player_count(sys.argv[1]))
PY
}
check "log players: connected minus disconnected since the ready line (the id before it is a past session)" "2" "$(logcount "${tmp}/game.log")"
check "log players: a quick connect and disconnect is nobody" "0" "$(printf '%s\n' 'Dedicated server is now running!' 'New client connected (id: 1)' 'server_clientDisconnectCB, cID: 1' >"${tmp}/g2.log"; logcount "${tmp}/g2.log")"
check "log players: a new generation starts from zero" "0" "$(printf '%s\n' 'Dedicated server is now running!' 'New client connected (id: 1)' 'Dedicated server is now running!' >"${tmp}/g3.log"; logcount "${tmp}/g3.log")"
check "log players: not up yet is unknown" "None" "$(printf '%s\n' 'Loading (3/20)' >"${tmp}/g4.log"; logcount "${tmp}/g4.log")"
check "log players: no log is unknown" "None" "$(logcount "${tmp}/nope.log")"

# --- Found by the check of the published image (2026-12-02) -------------------------------------------------
check "a text longer than its limit is refused, not cut short" "False" "$(fnd set-settings "{\"server_password\":\"$(printf 'x%.0s' $(seq 1 41))\"}" | jget ok)"
check "a password with a space at the end is refused (it would be saved without it)" "False" "$(fnd set-settings '{"server_password":"abc "}' | jget ok)"
check "a name over 100 characters is refused" "False" "$(fnd set-settings "{\"server_name\":\"$(printf 'n%.0s' $(seq 1 101))\"}" | jget ok)"
check "a refused env password never reaches the log" "0" "$(fnd FOUNDRY_PASSWORD='secret=Bad1' apply 2>&1 | grep -c 'secret=Bad1')"
check "and the refusal is still said" "1" "$(fnd FOUNDRY_PASSWORD='secret=Bad2' apply 2>&1 | grep -c 'FOUNDRY_PASSWORD=(hidden)')"
python3 - "${tmp}/big.log" <<'PY'
import sys
with open(sys.argv[1], "w") as f:
    f.write("Dedicated server is now running!\nNew client connected (id: 7)\n")
    f.write("noise line of the game log\n" * 200000)
PY
check "log players: the session's ready line can be further back than 4 MB" "1" "$(logcount "${tmp}/big.log")"
mkdir -p "${w}/Alpha"; head -c 4000 /dev/zero >"${w}/Alpha/_autosave_0"
check "export-save finds the world whatever the case" "True" "$(fnd export-save alpha "${data}/flux/exports/a.zip" | jget ok)"
python3 - "${data}/flux/uploads/readme.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("readme.txt", "x" * 5000)
    z.writestr("World/_autosave_0", "x" * 4000)
    z.writestr("World/_autosave_1", "x" * 4000)
PY
check "import-save picks the folder with the autosaves, not a readme beside it" "2" "$(fnd import-save "${data}/flux/uploads/readme.zip" ReadmeWorld | jget files)"
before="$(fnd backups | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["backups"]))')"
for i in 1 2 3; do fnd backup "same second $i" force >/dev/null 2>&1 & done
wait
check "backups made in the same second all succeed, none overwritten" "$((before + 3))" "$(fnd backups | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["backups"]))')"
check "no part file is left behind" "0" "$(find "${data}/flux/backups" -name '*.part' | wc -l)"
deep="$(python3 -c "print('['*100000)")"
check "a hostile JSON is a JSON refusal, not a traceback" "False" "$(fnd set-settings "${deep}" | jget ok)"

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" = "0" ]
