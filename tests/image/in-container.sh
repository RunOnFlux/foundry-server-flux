#!/bin/bash
# shellcheck disable=SC2016  # wait_for conditions are single-quoted and eval-ed later, on purpose
# Runs INSIDE the image (tests/test-image.sh). The repository's tests/ folder is mounted at /t
# and scripts/ at /s.
set -uo pipefail
export LC_ALL=C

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
wait_for() {
  local _
  for _ in $(seq 1 $(($2 * 5))); do
    eval "$1" && return 0
    sleep 0.2
  done
  return 1
}
newest_in() { # folder: the newest file's name by mtime
  find "$1" -maxdepth 1 -type f -printf '%T@ %f\n' | sort -n | tail -1 | cut -d' ' -f2
}
jget() { # file, python expression over d
  python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(eval(sys.argv[2]))' "$1" "$2" 2>/dev/null
}
fstatus() { # python expression over d, from flux-foundry status; a tuple prints space separated
  flux-foundry status | python3 -c 'import json,sys;d=json.load(sys.stdin);r=eval(sys.argv[1]);print(*r) if isinstance(r,tuple) else print(r)' "$1" 2>/dev/null
}

# --- What the scripts need is in the image -----------------------------------------------------
for tool in steamcmd python3 Xvfb wine wineboot wineserver pgrep pkill tail tar; do
  check "${tool} is installed" "0" "$(status command -v "${tool}")"
done
check "wine is the pinned build" "0" "$(status bash -c 'wine --version | grep -q "wine-10.0"')"
check "flux-foundry is on the PATH" "0" "$(status command -v flux-foundry)"
check "flux-foundry starts (usage)" "64" "$(status flux-foundry)"
for script in flux-entrypoint.sh flux-lib.sh; do
  check "${script} parses" "0" "$(status bash -n "/opt/flux/${script}")"
done
check "the image's scripts are the repository's" "0" "$(status diff -r --exclude=__pycache__ /s /opt/flux)"
check "the unit tests pass with the image's Python" "0" "$(status bash -c 'cd /tmp && rm -rf repo && mkdir repo && cp -r /s repo/scripts && cp -r /t repo/tests && cd repo && ./tests/test-flux.sh')"

# --- The supervisor, around a stand-in Steam and a stand-in server -----------------------------
# steamcmd "installs" the exe and an appmanifest (BetaKey only when -beta <name> arrives as SEPARATE
# arguments, like the real one); wine runs a stand-in that behaves like the server where it matters:
# it reads app.cfg, loads the newest save by mtime, prints the ready line, answers A2S, saves into the
# next slot of the autosave ring on SIGINT (only when it is up) and then takes its time.
mkdir -p /usr/local/bin /opt/standin
cat >/usr/local/bin/steamcmd <<'STUB'
#!/bin/bash
dir="" beta="" infoprint=0
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [ "${args[i]}" = "+force_install_dir" ] && dir="${args[i + 1]}"
  [ "${args[i]}" = "-beta" ] && beta="${args[i + 1]}"
  [ "${args[i]}" = "+app_info_print" ] && infoprint=1
done
if [ "${infoprint}" = 1 ]; then
  cat <<'VDF'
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
					"gid"		"1"
				}
			}
		}
		"branches"
		{
			"public"
			{
				"buildid"		"100"
			}
			"experimental_update5"
			{
				"buildid"		"200"
			}
			"legacy_update_1"
			{
				"buildid"		"50"
			}
		}
	}
	"x"
	{
		"branches"
		{
			"public"
			{
				"buildid"		"100"
			}
			"experimental_update5"
			{
				"buildid"		"200"
			}
			"legacy_update_1"
			{
				"buildid"		"50"
			}
		}
	}
}
VDF
  exit 0
fi
[ -n "${dir}" ] || exit 0
echo "app_update beta=[${beta}]" >>/tmp/steamcmd-calls
if [ -f /tmp/.slow ]; then sleep 60; exit 8; fi
if [ -f /tmp/.fail-always ]; then echo "Error! failing on purpose"; exit 8; fi
# Like SteamCMD: an installed build is updated from its manifest in the depot cache; without it the
# manifest is asked of Steam, which refuses any build but the one being installed's public one.
build=100
[ "${beta}" = "experimental_update5" ] && build=200
[ "${beta}" = "legacy_update_1" ] && build=50
[ -f /tmp/standin-build ] && build="$(cat /tmp/standin-build)"
acf="${dir}/steamapps/appmanifest_2915550.acf"
steam="${HOME:-/root}/.local/share/Steam"
installed="$(awk -F'"' '$2 == "buildid" { print $4 }' "${acf}" 2>/dev/null)"
if [ -n "${installed}" ] && [ "${installed}" != "${build}" ] && [ ! -f "${steam}/depotcache/2915551_${installed}.manifest" ]; then
  mkdir -p "${steam}/logs"
  echo "[now] CDepotDownloadMgr::BYldRequestDepotManifest(App: 2915550, Depot: 2915551, Manifest: ${installed}, branch: ): Failed to get manifest request code, 'Access Denied'" >>"${steam}/logs/content_log.txt"
  echo "Error! App '2915550' state is 0x6 after update job."
  exit 8
fi
[ -f /tmp/standin-wrong-branch ] && beta="$(cat /tmp/standin-wrong-branch)"
mkdir -p "${dir}/steamapps" "${steam}/depotcache"
cp /opt/standin/FoundryDedicatedServer.exe "${dir}/FoundryDedicatedServer.exe"
: >"${steam}/depotcache/2915551_${build}.manifest"
if [ -n "${beta}" ] && [ "${beta}" != "public" ]; then
  printf '"AppState"\n{\n\t"buildid"\t\t"%s"\n\t"UserConfig"\n\t{\n\t\t"BetaKey"\t\t"%s"\n\t}\n}\n' "${build}" "${beta}" >"${dir}/steamapps/appmanifest_2915550.acf"
else
  printf '"AppState"\n{\n\t"buildid"\t\t"%s"\n}\n' "${build}" >"${dir}/steamapps/appmanifest_2915550.acf"
fi
echo "0.6.0.${build}" >"${dir}/version.txt"
if [ "${installed}" = "${build}" ]; then echo "Success! App '2915550' already up to date."; else echo "Success! App '2915550' fully installed."; fi
STUB
cat >/opt/standin/FoundryDedicatedServer.exe <<'GAME'
#!/usr/bin/env python3
# Named like the server so the supervisor finds it by `FoundryDedicatedServer.exe -log`.
# Python, not bash: a job started with & from a script has SIGINT ignored, and bash cannot trap a
# signal ignored on entry. Wine sets its own handler, as this does (signal.signal resets it).
import builtins, os, re, signal, socket, struct, sys, threading, time
# The real game under Wine ends its lines with \r\n (measured): so does the stand-in.
_print = builtins.print
print = lambda *a, **k: _print(*a, end="\r\n", **k)
exe_dir = os.path.dirname(os.path.abspath(sys.argv[0]))
cfg = {}
for line in open(os.path.join(exe_dir, "app.cfg")):
    k, _, v = line.rstrip("\n").partition("=")
    cfg[k] = v
persist = cfg["server_persistent_data_override_folder"].replace("Z:", "", 1).replace("\\", "/")
world = cfg["server_world_name"]
d = os.path.join(persist, "save", world)
state = {"up": False, "next": 0}
def save():
    os.makedirs(d, exist_ok=True)
    name = "_autosave_%d" % (state["next"] % 5)
    with open(os.path.join(d, name), "w") as f:
        f.write("save of %s at %s %s\n" % (world, time.time(), "x" * 2000))
    print("[LOG][1] 000:00:01:  Autosave created: %s\\%s" % (world, name), flush=True)
def on_int(*_):
    print("[LOG][1] 000:00:01:  GameRoot.OnApplicationQuit", flush=True)
    if state["up"]:
        save()
    else:
        open(os.path.join(persist, "WRONGLY-SAVED"), "w").close()
    time.sleep(6)
    sys.exit(0)
signal.signal(signal.SIGINT, on_int)
print("WARNING: Shader Unsupported: 'Hidden/Noise' - All subshaders removed", flush=True)
print("[LOG][1] 000:00:00:  Loading App.cfg", flush=True)
if not os.environ.get("DISPLAY") or os.environ.get("SteamAppId") != "983870":
    print("no display or app id", flush=True)
    sys.exit(1)
files = []
if os.path.isdir(d):
    files = sorted((os.path.getmtime(os.path.join(d, f)), f) for f in os.listdir(d) if os.path.isfile(os.path.join(d, f)))
if not files:
    print("[LOG][1] 000:00:07:  Found no existing saves in World %s, proceeding to start a new game." % world, flush=True)
else:
    newest = files[-1][1]
    print("[LOG][1] 000:00:07:  Loading existing dedicated server save file from World %s: %s." % (world, newest), flush=True)
    state["next"] = (int(newest.rsplit("_", 1)[-1]) + 1) if re.match(r"_autosave_\d+$", newest) else 0
    if open(os.path.join(d, newest)).read().startswith("NEWER"):
        print("[LOG][1] 000:00:07:  Loading savegame (CL: 200), on version 100.", flush=True)
        time.sleep(0.4)
        sys.exit(5)
    if open(os.path.join(d, newest)).read().startswith("BAD"):
        print("[LOG][1] 000:00:07:  ERROR: Failed to load save file: world=%s, save=%s" % (world, newest), flush=True)
        while True:
            time.sleep(0.2)
time.sleep(float(open("/tmp/.load-seconds").read()) if os.path.exists("/tmp/.load-seconds") else 0)
def a2s():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("0.0.0.0", int(cfg["server_query_port"])))
    while True:
        data, addr = s.recvfrom(1024)
        if data[4:5] == b"T":
            if data.endswith(b"\x00") and len(data) == 25:
                s.sendto(b"\xff\xff\xff\xffA\x01\x02\x03\x04", addr)
            else:
                name = ("%s (v0.6.0.26518)" % cfg["server_name"]).encode()
                s.sendto(b"\xff\xff\xff\xffI\x11" + name + b"\x00Procedural\x00Foundry\x00Foundry\x00\x00\x00" +
                         bytes([2, int(cfg["server_max_players"]), 0]) + b"dw\x00\x01" + b"1.0.0.0\x00", addr)
        elif data[4:5] == b"U":
            if data[5:9] == b"\xff\xff\xff\xff":
                s.sendto(b"\xff\xff\xff\xffA\x01\x02\x03\x04", addr)
            else:
                body = b"\x44\x02"
                for n in (b"Ada", b"Bob"):
                    body += b"\x00" + n + b"\x00" + struct.pack("<lf", 0, 61.0)
                s.sendto(b"\xff\xff\xff\xff" + body, addr)
threading.Thread(target=a2s, daemon=True).start()
state["up"] = True
print("[LOG][1] 000:00:13:  Dedicated server is now running!", flush=True)
while True:
    time.sleep(0.2)
GAME
chmod +x /usr/local/bin/steamcmd /opt/standin/FoundryDedicatedServer.exe
cat >/usr/local/bin/wine <<'STUB'
#!/bin/bash
# The real wine is given the exe; the stand-in is a Python script that is run by its path.
exe="$1"
shift
exec python3 "${exe}" "$@"
STUB
chmod +x /usr/local/bin/wine
export PATH="/usr/local/bin:${PATH}"
mkdir -p "${WINEPREFIX}/drive_c"
data=/mnt/foundry/data
srv=/mnt/foundry/server
persist="${data}/persistent"
wcfg() { sed -n "s/^$1=//p" "${srv}/app.cfg"; }

export FLUX_RESTART_BACKOFF=1 FLUX_UPDATE_CHECK_MINUTES=0 FOUNDRY_SERVER_NAME="Image Test" FOUNDRY_MAX_PLAYERS=4 \
  FOUNDRY_GAME_PORT=31000 FOUNDRY_QUERY_PORT=31001 FOUNDRY_WORLD_NAME=Alpha
/opt/flux/flux-entrypoint.sh >/tmp/entry.log 2>&1 &
entry=$!
check "the server comes up" "0" "$(status wait_for 'grep -q "\"running\"" ${data}/flux/state.json 2>/dev/null' 30)"
check "on the virtual display" "0" "$(status pgrep -x Xvfb)"
check "app.cfg has the name" "Image Test" "$(wcfg server_name)"
check "and the ports" "31001" "$(wcfg server_query_port)"
check "and the game port" "31000" "$(wcfg server_port)"
check "and the persistent folder on the data volume, as Wine sees it" 'Z:\mnt\foundry\data\persistent' "$(wcfg server_persistent_data_override_folder)"
check "the world is the env's" "Alpha" "$(wcfg server_world_name)"
check "no password line without a password" "0" "$(grep -c '^server_password' "${srv}/app.cfg")"
check "steam_appid.txt holds the game's own app id" "983870" "$(cat "${srv}/steam_appid.txt")"
check "shader noise stays out of the container log" "0" "$(grep -c 'Shader Unsupported' /tmp/entry.log)"
check "but the game's lines reach it" "1" "$(grep -c 'Dedicated server is now running' /tmp/entry.log)"
check "the game log is on the install volume" "0" "$(status test -s /mnt/foundry/server/flux-logs/current.log)"
check "a first start of a new world says so" "1" "$(grep -c 'Found no existing saves in World Alpha' /tmp/entry.log)"
check "status sees the players through A2S" "2" "$(fstatus 'd["playerCount"]')"
check "with their names" "Ada" "$(fstatus 'd["players"][0]["name"]')"
check "and the game's version out of the server name" "0.6.0.100" "$(fstatus 'd["version"]')"
check "the installed branch is public" "public" "$(fstatus 'd["branch"]')"
check "no branch mismatch" "False" "$(fstatus 'd["branchMismatch"]')"
check "the max players from the env" "4" "$(fstatus 'd["maxPlayers"]')"

# A panel setting + a restart: saved into the ring, applied on the next start.
flux-foundry set-settings '{"server_max_players": 12, "server_password": "pw", "pause_server_when_empty": true}' >/dev/null
flux-foundry restart >/dev/null
check "a panel restart saves the world" "0" "$(status wait_for 'ls ${persist}/save/Alpha/_autosave_0' 20)"
check "and starts again with the panel's players" "0" "$(status wait_for '[ "$(wcfg server_max_players)" = 12 ] && [ "$(fstatus "d[\"state\"],d[\"generation\"]")" = "running 2" ]' 30)"
check "the password is in app.cfg" "pw" "$(wcfg server_password)"
check "and the flag is written only when on" "1" "$(grep -c '^pause_server_when_empty=true' "${srv}/app.cfg")"
check "the env is not applied again over the panel" "12" "$(fstatus 'd["maxPlayers"]')"
check "the world was loaded, not made again" "1" "$(grep -c 'Loading existing dedicated server save file from World Alpha: _autosave_0' /tmp/entry.log)"
check "the save cut the teardown short" "1" "$(grep -c 'the world is saved' /tmp/entry.log)"
check "the restart was not counted as a crash" "0" "$(grep -c 'restarts within' /tmp/entry.log)"
check "an up-to-date install is not retried" "0" "$(grep -c 'steamcmd failed' /tmp/entry.log)"

# Worlds: a new world is a new folder; the old one stays.
check "use-world refuses a world that does not exist" "1" "$(status flux-foundry use-world Nope)"
check "new-world refuses a name that exists" "1" "$(status flux-foundry new-world Alpha)"
flux-foundry new-world Beta 4242 >/dev/null
flux-foundry restart >/dev/null
check "a new world starts under its own name" "0" "$(status wait_for '[ "$(fstatus "d[\"state\"],d[\"generation\"],d[\"world\"]")" = "running 3 Beta" ]' 30)"
check "with the seed written for it" "4242" "$(wcfg mapseed)"
check "and Alpha is untouched" "0" "$(status test -f ${persist}/save/Alpha/_autosave_0)"
check "delete-world refuses the world in play" "1" "$(status flux-foundry delete-world Beta)"
flux-foundry use-world Alpha >/dev/null
flux-foundry restart >/dev/null
check "use-world goes back to Alpha" "0" "$(status wait_for '[ "$(fstatus "d[\"state\"],d[\"generation\"],d[\"world\"]")" = "running 4 Alpha" ]' 30)"
check "no seed for a world that has a save" "0" "$(grep -c '^mapseed' "${srv}/app.cfg")"
check "Beta saved when it stopped, into its own folder" "0" "$(status test -f ${persist}/save/Beta/_autosave_0)"
check "the ring moves on (slot 1 after slot 0)" "0" "$(status wait_for 'ls ${persist}/save/Alpha/_autosave_1' 5)"

# Export and import: a world out as a zip, in under another name.
flux-foundry export-save Alpha /mnt/foundry/data/flux/exports/a.zip >/dev/null
check "export makes a zip" "0" "$(status test -s /mnt/foundry/data/flux/exports/a.zip)"
check "import makes the new world from it" "True" "$(flux-foundry import-save /mnt/foundry/data/flux/exports/a.zip Gamma | python3 -c 'import json,sys;print(json.load(sys.stdin)["ok"])')"
check "with its files" "0" "$(status ls ${persist}/save/Gamma/_autosave_0)"
check "import refuses a name that has a save" "1" "$(status flux-foundry import-save /mnt/foundry/data/flux/exports/a.zip Gamma)"

# A branch: the choice is the panel's, the words reach steamcmd SEPARATELY, the worlds are backed up first.
: >/tmp/steamcmd-calls
check "an unknown branch is refused (Steam does not offer it)" "1" "$(status flux-foundry set-branch nope_branch)"
check "a bad branch name is refused" "1" "$(status flux-foundry set-branch 'a b')"
check "the panel can pick one Steam offers" "True" "$(flux-foundry set-branch experimental_update5 | python3 -c 'import json,sys;print(json.load(sys.stdin)["ok"])')"
flux-foundry restart >/dev/null
check "the restart installs that branch" "0" "$(status wait_for '[ "$(fstatus "d[\"branch\"],d[\"build\"],d[\"generation\"]")" = "experimental_update5 200 5" ] && [ "$(fstatus "d[\"state\"]")" = running ]' 40)"
check "steamcmd got -beta and the name as separate words" "1" "$(grep -c 'beta=\[experimental_update5\]' /tmp/steamcmd-calls | head -1 | awk '{print ($1>=1)?1:0}')"
check "a backup was made before the switch" "1" "$(flux-foundry backups | python3 -c 'import json,sys;print(int(any(b["why"].startswith("before switching branch public to experimental_update5") for b in json.load(sys.stdin)["backups"])))')"
check "the version comes from the install" "0.6.0.200" "$(fstatus 'd["version"] if not d["version"] is None else ""' | head -1)"
check "no mismatch on the chosen branch" "False" "$(fstatus 'd["branchMismatch"]')"
flux-foundry set-branch public >/dev/null
flux-foundry restart >/dev/null
check "and back to public with -beta public" "0" "$(status wait_for '[ "$(fstatus "d[\"branch\"],d[\"build\"]")" = "public 100" ] && [ "$(fstatus "d[\"state\"]")" = running ]' 40)"
check "steamcmd was told -beta public to go back" "1" "$(grep -c 'beta=\[public\]' /tmp/steamcmd-calls | awk '{print ($1>=1)?1:0}')"

# A restore through the panel's command.
victim="$(newest_in "${persist}/save/Alpha")"
# A save the game wrote seconds ago is left out of a backup taken while it runs (it may be half written):
# this one is a settled save, so its time is moved back.
touch -d '-2 minutes' "${persist}/save/Alpha/${victim}"
flux-foundry backup "test" force >/dev/null
backup="$(flux-foundry backups | python3 -c 'import json,sys;print(json.load(sys.stdin)["backups"][0]["name"])')"
rm -f "${persist}/save/Alpha/${victim}"
rm -rf "${persist}/save/Gamma"
flux-foundry backup "with-gamma" force >/dev/null
# shellcheck disable=SC2034  # read by the eval-ed wait_for below
gen_r="$(fstatus 'd["generation"]')"
check "restore restarts the running server" "True" "$(flux-foundry restore "${backup}" | python3 -c 'import json,sys;print(json.load(sys.stdin)["restarting"])')"
check "and the files are back" "0" "$(status wait_for '[ "$(fstatus "d[\"generation\"]")" -gt "${gen_r}" ] && test -f ${persist}/save/Alpha/${victim} && [ "$(fstatus "d[\"state\"]")" = running ]' 30)"
check "a safety backup was made before the restore" "1" "$(flux-foundry backups | python3 -c 'import json,sys;print(int(any(b["why"].startswith("before restoring") for b in json.load(sys.stdin)["backups"])))')"

# Load an older save from the panel. The picked file is copied aside at once: the restart's stop save goes to the
# next ring slot, which in a full ring is the OLDEST file, the very one picked here.
wait_for '[ "$(fstatus "d[\"state\"]")" = running ]' 20
for f in "${persist}"/save/Alpha/*; do touch -d '-3 minutes' "${f}"; done
oldest="$(find "${persist}/save/Alpha" -maxdepth 1 -type f -printf '%T@ %f\n' | sort -n | head -1 | cut -d' ' -f2)"
touch -d '-4 minutes' "${persist}/save/Alpha/${oldest}"
picked_sum="$(md5sum <"${persist}/save/Alpha/${oldest}")"
# shellcheck disable=SC2034  # read by the eval-ed wait_for below
gen_l="$(fstatus 'd["generation"]')"
check "load-save restarts the running server" "True" "$(flux-foundry load-save Alpha "${oldest}" | python3 -c 'import json,sys;print(json.load(sys.stdin)["restarting"])')"
check "and the game loads the picked save" "0" "$(status wait_for '[ "$(fstatus "d[\"generation\"]")" -gt "${gen_l}" ] && [ "$(fstatus "d[\"state\"]")" = running ]' 30)"
check "the log names it" "1" "$(grep 'Loading existing dedicated server save file' /tmp/entry.log | tail -1 | grep -c "Alpha: ${oldest}\.")"
check "with the content it had when picked" "${picked_sum}" "$(md5sum <"${persist}/save/Alpha/${oldest}")"
check "a kept backup holds the newer saves" "1" "$(flux-foundry backups | python3 -c 'import json,sys;print(int(any(b["why"]=="before loading Alpha/'"${oldest}"'" and b["keep"] for b in json.load(sys.stdin)["backups"])))')"
check "nothing is left pending" "None" "$(fstatus 'd["loadPending"]')"
check "the world as it was left stays in the list as before_load_" "1" "$(find "${persist}/save/Alpha" -maxdepth 1 -name 'before_load_*' | wc -l)"

# An unreadable newest save: the game sits at the menu. Nothing new is saved, the state says what to do,
# and deleting that one file lets the one before it load.
wait_for '[ "$(fstatus "d[\"state\"]")" = running ]' 20
# shellcheck disable=SC2034  # read by the eval-ed wait_for below
gen_before="$(fstatus 'd["generation"]')"
flux-foundry restart >/dev/null
wait_for '[ "$(fstatus "d[\"generation\"]")" -gt "${gen_before}" ]' 30
wait_for '[ "$(fstatus "d[\"state\"]")" = running ]' 30
sleep 1
newest="$(newest_in "${persist}/save/Alpha")"
# The unreadable file is the NEWEST by mtime even after the stop's own save (which goes to the next ring slot).
echo "BAD" >"${persist}/save/Alpha/${newest}"
touch -d '+10 minutes' "${persist}/save/Alpha/${newest}"
flux-foundry restart >/dev/null
check "an unreadable save gives the needs-fix state" "0" "$(status wait_for '[ "$(fstatus "d[\"state\"]")" = needs-fix ]' 40)"
check "that names the file" "${newest}" "$(fstatus 'd["loadFailed"]["file"]')"
check "and the world" "Alpha" "$(fstatus 'd["loadFailed"]["world"]')"
check "and no new world was started by the game" "1" "$(grep -c 'Failed to load save file' /tmp/entry.log | awk '{print ($1>=1)?1:0}')"
check "the supervisor stays up and does not restart it" "0" "$(status kill -0 ${entry})"
check "the stuck server was killed, not saved over the ring" "1" "$(status test -e ${persist}/WRONGLY-SAVED)"
rm -f "${persist}/WRONGLY-SAVED"
check "delete-save refuses while the world is in use" "0" "$(fstatus '0 if d["state"]=="needs-fix" else 1')"
check "delete-save removes ONE file (and takes a safety copy first)" "True" "$(flux-foundry delete-save Alpha "${newest}" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["ok"])')"
flux-foundry restart >/dev/null
check "and the one before it loads" "0" "$(status wait_for '[ "$(fstatus "d[\"state\"],d[\"loadFailed\"]")" = "running None" ]' 40)"

# A save from a NEWER build than the server: the older server crashes in its loader (exit 5) a moment after
# printing the two build numbers. That is not a crash to restart in a loop: needs-fix, with the reason.
gen_n="$(fstatus 'd["generation"]')"
newest="$(newest_in "${persist}/save/Alpha")"
echo "NEWER" >"${persist}/save/Alpha/${newest}"
touch -d '+10 minutes' "${persist}/save/Alpha/${newest}"
flux-foundry restart >/dev/null
check "a newer save gives needs-fix, not a restart loop" "0" "$(status wait_for '[ "$(fstatus "d[\"state\"]")" = needs-fix ]' 40)"
check "with the reason" "newer-save" "$(fstatus 'd["loadFailed"]["reason"]')"
check "the file name has no stray dot or CR (the panel deletes by it)" "1" "$(fstatus 'd["loadFailed"]["file"]' | grep -cE '^_autosave_[0-9]+$')"
check "and both builds" "200 100" "$(fstatus 'd["loadFailed"]["saveBuild"], d["loadFailed"]["serverBuild"]')"
check "and the message says what to do" "1" "$(fstatus 'd["message"]' | grep -c 'Switch to a branch')"
sleep 3
check "the game was not restarted in place" "$((gen_n + 1))" "$(fstatus 'd["generation"]')"
check "no crash was counted" "0" "$(grep -c 'restarts within' /tmp/entry.log)"
flux-foundry delete-save Alpha "${newest}" >/dev/null 2>&1
flux-foundry restart >/dev/null
check "and deleting that save lets the one before load" "0" "$(status wait_for '[ "$(fstatus "d[\"state\"],d[\"loadFailed\"]")" = "running None" ]' 40)"

# A crash: restarted in place.
pkill -KILL -f '[F]oundryDedicatedServer\.exe -log'
check "a crashed server is started again" "0" "$(status wait_for '[ "$(fstatus "d[\"state\"]")" = running ] && grep -q "ended on its own" /tmp/entry.log' 40)"

# A stop asked while the server is still loading: NOT interrupted (a quit during loading saves the half
# world into the ring), killed when the grace ends.
echo 20 >/tmp/.load-seconds
flux-foundry restart >/dev/null
check "a slow load is under way" "0" "$(status wait_for '[ "$(fstatus "d[\"state\"]")" = starting ]' 30)"
start="$(date +%s)"
kill -TERM "${entry}"
check "a stop during loading ends the supervisor" "0" "$(status wait_for '! kill -0 ${entry} 2>/dev/null' 20)"
check "inside Docker's 10 seconds" "0" "$(status test $(($(date +%s) - start)) -le 10)"
check "without a save from a half loaded world" "1" "$(status test -e ${persist}/WRONGLY-SAVED)"
check "and says stopped" "stopped" "$(jget ${data}/flux/state.json 'd["state"]')"
rm -f "${persist}/WRONGLY-SAVED"
rm -f /tmp/.load-seconds

# A stop while up: saves, and ends inside Docker's 10 seconds although the game takes 6 after its save.
/opt/flux/flux-entrypoint.sh >/tmp/entryB.log 2>&1 &
entryB=$!
check "it comes up again" "0" "$(status wait_for '[ "$(fstatus "d[\"state\"]")" = running ]' 40)"
before="$(newest_in "${persist}/save/Alpha")"
start="$(date +%s)"
kill -TERM "${entryB}"
check "a stop ends the supervisor" "0" "$(status wait_for '! kill -0 ${entryB} 2>/dev/null' 20)"
check "inside Docker's 10 seconds although the game takes 6 after its save" "0" "$(status test $(($(date +%s) - start)) -le 5)"
check "and saves the world into a newer ring slot" "1" "$([ "$(newest_in "${persist}/save/Alpha")" != "${before}" ] && echo 1 || echo 0)"
check "and says stopped" "stopped" "$(jget ${data}/flux/state.json 'd["state"]')"

# Steam updates: the depot cache lives on the install volume, and an install whose manifest is gone is updated once as a new install.
acf="/mnt/foundry/server/steamapps/appmanifest_2915550.acf"
acfbuild() { awk -F'"' '$2 == "buildid" { print $4 }' "${acf}"; }
start_once() { # $1 = the log: until the server runs, then a stop
  /opt/flux/flux-entrypoint.sh >"$1" 2>&1 &
  local pid=$!
  wait_for 'grep -q "server is up" '"$1" 40
  kill -TERM "${pid}"
  wait_for '! kill -0 '"${pid}"' 2>/dev/null' 20
}
check "the depotcache is on the install volume" "/mnt/foundry/server/flux-steam/depotcache" "$(readlink "${HOME:-/root}/.local/share/Steam/depotcache")"
check "with the installed build's manifest" "0" "$(status test -f /mnt/foundry/server/flux-steam/depotcache/2915551_100.manifest)"
# A new container (SteamCMD's own folder starts empty) and a new build on Steam.
rm -rf "${HOME:-/root}/.local/share/Steam/depotcache"
echo 200 >/tmp/standin-build
: >/tmp/steamcmd-calls
start_once /tmp/entry7.log
check "a new container updates from the kept cache" "200" "$(acfbuild)"
check "in one app_update call" "1" "$(grep -c 'app_update' /tmp/steamcmd-calls)"
# An install whose cache is gone: Steam refuses its manifest, and the update goes on without it.
rm -f /mnt/foundry/server/flux-steam/depotcache/*
echo 300 >/tmp/standin-build
: >/tmp/steamcmd-calls
start_once /tmp/entry8.log
check "an install without its cached manifest still updates" "300" "$(acfbuild)"
check "on the second call" "2" "$(grep -c 'app_update' /tmp/steamcmd-calls)"
check "which does not validate" "0" "$(grep -c validate /tmp/steamcmd-calls)"
check "the log names the refused build" "1" "$(grep -c 'Steam refused the manifest of build 200' /tmp/entry8.log)"
check "and nothing is left aside" "1" "$(status test -e "${acf}.pre-fresh")"
# Steam refuses and the install over the top then fails: the install keeps its appmanifest.
rm -f /mnt/foundry/server/flux-steam/depotcache/*
echo 400 >/tmp/standin-build
mv /usr/local/bin/steamcmd /usr/local/bin/steamcmd.real
cat >/usr/local/bin/steamcmd <<'STUB'
#!/bin/bash
for a in "$@"; do [ "${prev:-}" = "+force_install_dir" ] && dir="$a"; prev="$a"; done
[ -n "${dir:-}" ] && [ ! -f "${dir}/steamapps/appmanifest_2915550.acf" ] && grep -q app_update <<<"$*" && { echo "Error! App '2915550' state is 0x202 after update job."; exit 8; }
exec /usr/local/bin/steamcmd.real "$@"
STUB
chmod +x /usr/local/bin/steamcmd
start_once /tmp/entry9.log
check "a failed install over the top keeps the install's appmanifest" "300" "$(acfbuild)"
check "and the server starts on it" "1" "$(grep -c 'starting the build already installed' /tmp/entry9.log)"
# A container stopped in the middle of that install: the next start puts the old build's record back.
mv "${acf}" "${acf}.pre-fresh"
start_once /tmp/entry10.log
check "a stop during the install over the top keeps the build's record" "300" "$(acfbuild)"
mv -f /usr/local/bin/steamcmd.real /usr/local/bin/steamcmd
rm -f /tmp/standin-build "${acf}.pre-fresh"

# Steam refuses the old manifest, the install over the top FINISHES but on another branch than the one asked for: the
# new appmanifest is the truth about the files, the old build's record must not be copied back over it.
rm -f /mnt/foundry/server/flux-steam/depotcache/*
echo 500 >/tmp/standin-build
echo legacy_update_1 >/tmp/standin-wrong-branch
: >/tmp/steamcmd-calls
start_once /tmp/entry10b.log
check "a finished install on another branch keeps its own appmanifest" "500" "$(acfbuild)"
check "the wrong branch is said" "1" "$(grep -c "Steam installed branch 'legacy_update_1', not the 'public'" /tmp/entry10b.log | sed 's/^[2-9].*/1/;s/^[1-9][0-9].*/1/')"
check "and no old record is left aside" "1" "$(status test -e "${acf}.pre-fresh")"
rm -f /tmp/standin-build /tmp/standin-wrong-branch "${acf}.pre-fresh"

# A stop while SteamCMD is still downloading: stopped, not a crash, quickly.
: >/tmp/.slow
/opt/flux/flux-entrypoint.sh >/tmp/entry5.log 2>&1 &
entry5=$!
wait_for 'grep -q "updating the server from Steam" /tmp/entry5.log' 20
start="$(date +%s)"
kill -TERM "${entry5}"
check "a stop during the download ends the supervisor" "0" "$(status wait_for '! kill -0 ${entry5} 2>/dev/null' 10)"
check "inside Docker's 10 seconds" "0" "$(status test $(($(date +%s) - start)) -le 6)"
check "as stopped, not crashed" "stopped" "$(jget ${data}/flux/state.json 'd["state"]')"
check "and not as an error" "0" "$(grep -c 'could not be prepared' /tmp/entry5.log)"
pkill -f 'sleep 60' 2>/dev/null
rm -f /tmp/.slow

# A stop in the pause after the LAST attempt, game not installed: stopped (exit 0), not "could not install" (42).
mv "${srv}/FoundryDedicatedServer.exe" /tmp/exe.aside
: >/tmp/.fail-always
: >/tmp/steamcmd-calls
/opt/flux/flux-entrypoint.sh >/tmp/entryL.log 2>&1 &
entryL=$!
check "five attempts are made" "0" "$(status wait_for '[ "$(grep -c app_update /tmp/steamcmd-calls)" -ge 5 ]' 40)"
sleep 1
kill -TERM "${entryL}"
check "a stop in the last pause ends the supervisor" "0" "$(status wait_for '! kill -0 ${entryL} 2>/dev/null' 10)"
wait "${entryL}"
check "with exit 0, not 42" "0" "$?"
check "and not as an error" "0" "$(grep -c 'could not install the server\|could not be prepared' /tmp/entryL.log)"
rm -f /tmp/.fail-always
mv /tmp/exe.aside "${srv}/FoundryDedicatedServer.exe"

# A branch Steam no longer offers (an experimental one that ended): public this time, said loudly.
rm -f "${data}/flux/branch.json" "${data}/flux/env-applied.json"
FOUNDRY_BRANCH=gone_branch /opt/flux/flux-entrypoint.sh >/tmp/entryG.log 2>&1 &
entryG=$!
check "a branch that is gone falls back to public" "0" "$(status wait_for 'grep -q "Steam offers no branch called .gone_branch" /tmp/entryG.log' 40)"
check "and the server still comes up" "0" "$(status wait_for '[ "$(fstatus "d[\"state\"]")" = running ]' 40)"
check "the panel can say why (branchUnavailable)" "gone_branch" "$(jget ${data}/flux/state.json 'd.get("branchUnavailable")')"
kill -TERM "${entryG}"
wait_for '! kill -0 ${entryG} 2>/dev/null' 15

# A port the server cannot use is not a crash: the state says what to change and nothing restarts.
FOUNDRY_GAME_PORT=80 /opt/flux/flux-entrypoint.sh >/tmp/entry2.log 2>&1 &
entry2=$!
check "a bad port gives the needs-fix state" "0" "$(status wait_for 'grep -q "needs-fix" ${data}/flux/state.json 2>/dev/null' 20)"
check "that names the variable" "1" "$(grep -c 'FOUNDRY_GAME_PORT=80' ${data}/flux/state.json)"
check "and keeps the supervisor alive" "0" "$(status kill -0 ${entry2})"
kill -TERM "${entry2}"
check "a stop ends it" "0" "$(status wait_for '! kill -0 ${entry2} 2>/dev/null' 10)"

# --- flux.log is local; the banner ----------------------------------------------------------------
fl_srv=/mnt/foundry/server
fl_data=/mnt/foundry/data
check "flux.log is on the install volume" "0" "$(status test -s "${fl_srv}/flux-logs/flux.log")"
check "and not on the synced data volume" "1" "$(status test -e "${fl_data}/flux/flux.log")"
check "the banner is in the container output" "0" "$(status grep -q 'FOUNDRY server image by FluxCloud - https://runonflux.com' /tmp/entry.log)"
check "and in flux.log" "0" "$(status grep -q 'Host this and 30+ other games in one click: https://runonflux.com/games' "${fl_srv}/flux-logs/flux.log")"
check "at the container start and again for each generation" "1" "$([ "$(grep -c 'server image by FluxCloud' /tmp/entry.log)" -ge 2 ] && echo 1 || echo 0)"

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" = "0" ] || { echo '--- entrypoint log'; cat /tmp/entry.log; exit 1; }
