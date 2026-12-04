#!/usr/bin/env python3
"""Every decision about the FOUNDRY server's files, and the hub's commands.

    fluxfoundry.py apply             write app.cfg (next to the exe) from the environment and the panel,
                                     make the persistent folder; "# " notes on stdout (the entrypoint logs them)
    fluxfoundry.py state <state> [msg]   record what the supervisor is doing (flux/state.json)

    flux-foundry status              state, players (A2S), the world, build, branch (one JSON document)
    flux-foundry settings            the settings as the panel edits them, with defaults and rules
    flux-foundry set-settings '<json>'   {"server_name": "...", "server_max_players": 12, ...}
                                     validated key by key; written at once, read on the next start
    flux-foundry saves               the worlds: files, sizes, ages, which one is played
    flux-foundry use-world <name>    play an existing world from the next start
    flux-foundry new-world <name> [seed]   a NEW world (a new folder: nothing is ever overwritten)
    flux-foundry delete-world <name> delete a world that is not the one being played
    flux-foundry delete-save <world> <file>   delete ONE save file (a bad newest autosave: the one before it loads)
    flux-foundry load-save <world> <file> [modified]   play from ONE save file of a world (an older autosave) from the next
                                     start (the server is restarted now); a backup of the newer saves first
    flux-foundry import-save <zip> <world>    a save brought from elsewhere (the world folder of a co-op host,
                                     zipped) into a world that does not exist yet
    flux-foundry export-save <world> <out>    a world as one .zip (what import-save takes back)
    flux-foundry branch              installed branch, wanted branch, the branches Steam offers
    flux-foundry set-branch <name>   the Steam branch to run from the next start (public, experimental_...)
    flux-foundry restart             save, stop and start the server again (applies the above)
    flux-foundry backups             the backups in flux/backups (name, size, date, why, worlds)
    flux-foundry restore <backup>    restore one on the next start (the server is restarted now),
                                     after a safety backup of what is there

    fluxfoundry.py backup <why> [force]  make a backup (the supervisor); skipped when the newest is
                                     younger than FLUX_BACKUP_MIN_AGE_MINUTES unless forced
    fluxfoundry.py do-restore        apply a pending restore (the supervisor, before a start)
    fluxfoundry.py do-load           apply a pending load-save (the supervisor, before a start)
    fluxfoundry.py note <key> [value]    a field of flux/state.json (nextRestart, updateWaiting, ...)
    fluxfoundry.py wanted-branch     the branch to install (the env or the panel), "public" when none
    fluxfoundry.py note-branches name=build ...   the branches Steam offered at the last update step
    fluxfoundry.py update-target <b> remember the build a planned update restart is for
    fluxfoundry.py update-check      after the update step: a target not reached is remembered
    fluxfoundry.py update-skip <b>   exit 0 when that build failed less than 6 hours ago
    fluxfoundry.py load-failed <world> <file>   the game could not read that save: state needs-fix
    fluxfoundry.py newer-save <saveCL> <serverCL> <world> <file>   the save is from a newer build: state needs-fix
    fluxfoundry.py players           the player count (A2S, else the game log), or nothing when neither can say

What the game does with its files (measured on build 26518, anonymous SteamCMD, Wine 10.0):

  * app.cfg is read once, as it starts (`-key=value` flags are the same keys). The game never writes it.
  * The world is the folder save/<server_world_name>/ under server_persistent_data_override_folder. A world
    is a RING of autosave files `_autosave_0` to `_autosave_4`: each save goes to the next slot, and a start
    loads the NEWEST BY MODIFICATION TIME. A folder with no save is a new world (mapseed applies then).
  * A stop that is a SIGINT (Ctrl+C under Wine) makes the game save at once: "GameRoot.OnApplicationQuit",
    then "Autosave created: <world>\\_autosave_N" about a second later (4.4 MB for an empty world).
    The periodic autosave (autosave_interval) did not fire in an empty server within 150 s.
  * A save the game cannot read makes it log "ERROR: Failed to load save file: world=..., save=..." and sit at
    the main menu, not listening. It does NOT start a new world and does not touch the files. It does not
    fall back to an older autosave either: the unreadable file has to go (delete-save) or be restored.
  * A save written by a NEWER build than the server crashes the older one in its native loader (exit 5, log
    `Loading savegame (CL: 29455), on version 26518.` right before). The supervisor reads that line.
  * A SIGINT sent to a server that is still loading, or that failed to load, would SAVE whatever is in
    memory into the next ring slot. The supervisor therefore only sends it once the server is up.

ENVIRONMENT APPLIES WHEN IT CHANGES. A deploy's FOUNDRY_* value is written into the settings on the first
start, and again whenever it is DIFFERENT from the value last applied (flux/env-applied.json): a redeploy
with a new name renames the server, while a name changed in the panel afterwards is not undone by the same
old env on every restart. The ports are the exception: they are written on every start, because the server
must bind exactly the ports Flux publishes.
"""

import json
import os
import re
import shutil
import socket
import struct
import sys
import tarfile
import tempfile
import time
import zipfile

SERVER_DIR = os.environ.get("FLUX_SERVER_DIR", "/mnt/foundry/server")
DATA_DIR = os.environ.get("FLUX_DATA_DIR", "/mnt/foundry/data")
USERDATA = os.environ.get("FLUX_USERDATA", os.path.join(DATA_DIR, "persistent"))
SAVES_DIR = os.path.join(USERDATA, "save")
CONFIG_FILE = os.path.join(SERVER_DIR, "app.cfg")
STATE_DIR = os.environ.get("FLUX_STATE_DIR", os.path.join(DATA_DIR, "flux"))
STATE_FILE = os.path.join(STATE_DIR, "state.json")
SETTINGS_FILE = os.path.join(STATE_DIR, "settings.json")
BRANCH_FILE = os.path.join(STATE_DIR, "branch.json")
BRANCHES_FILE = os.path.join(STATE_DIR, "branches.json")
ENV_APPLIED_FILE = os.path.join(STATE_DIR, "env-applied.json")
BACKUP_DIR = os.environ.get("FLUX_BACKUP_DIR", os.path.join(STATE_DIR, "backups"))
BACKUP_INDEX = os.path.join(BACKUP_DIR, "index.json")
RESTORE_FILE = os.path.join(STATE_DIR, "restore-pending.json")
LOAD_FILE = os.path.join(STATE_DIR, "load-pending.json")
LOAD_STAGE = os.path.join(STATE_DIR, "load-pending")
UPDATE_TARGET_FILE = os.path.join(STATE_DIR, "update-target.json")
UPDATE_FAILED_FILE = os.path.join(STATE_DIR, "update-failed.json")
UPDATE_FAILED_SKIP = 6 * 3600
RESTART_MARKER = os.environ.get("FLUX_RESTART_MARKER", "/tmp/flux-restart-requested")
GAME_LOG = os.environ.get("FLUX_GAME_LOG", os.path.join(SERVER_DIR, "flux-logs", "current.log"))
STEAM_APP = os.environ.get("FLUX_STEAM_APP", "2915550")
BACKUP_NAME_RE = re.compile(r"^\d{8}-\d{6}-foundry\.tar\.gz$")
# A save archive bigger than this, once unpacked, is refused (a real one is a few MB to a few hundred).
def env_int(name, default):
    """An integer from the environment; a blank or bad value is the default ("Empty = unset": the hub's
    `docker exec` sees the raw container environment, where a parameter left blank is NAME=)."""
    try:
        return int(str(os.environ.get(name, "")).strip())
    except ValueError:
        return default


IMPORT_MAX_BYTES = env_int("FLUX_IMPORT_MAX_BYTES", 1024 * 1024 * 1024)
# A save file smaller than this cannot be a world (an empty one is 4.4 MB).
SAVE_MIN_BYTES = 1024
# How long after the world loads the server needs before a quit is worth asking for: a stop straight after
# the ready line still saves (measured), so only a few seconds.
SETTLE_SECONDS = 5
# A file written this recently may be half written by the game: a backup takes the newest SETTLED ones.
SETTLED_SECONDS = 15
# The autosaves a backup keeps per world (the ring has five; a restore needs the newest good one).
BACKUP_AUTOSAVES = 3
# The kept backups made before loading an older save (the newer saves): the newest few stay, older ones rotate away.
LOAD_BACKUPS_KEPT = 3
# Before a load, the world as it was left (its newest file, the restart's stop save) is kept IN the world under its own
# name, so the save list offers it back with one click: the picked file may reuse the very ring name the stop save went
# to, and then the list shows that name with the old content (a customer's "the world I left is gone", 2026-12-04).
LEFT_PREFIX = "before_load_"
LEFT_RE = re.compile(r"^before_load_\d{8}_\d{4,6}$")
LEFT_SAVES_KEPT = 2

WORLD_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9_.-]{0,38}[A-Za-z0-9_-])?$")
SAVE_FILE_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_. -]{0,119}$")
AUTOSAVE_RE = re.compile(r"^_autosave_\d+$")
BRANCH_RE = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")

# What the game would use with no app.cfg, as far as measured; None = not written, the game decides.
SETTING_DEFAULTS = {
    "server_name": "FOUNDRY Server",
    "server_password": "",
    "server_max_players": 8,
    "server_is_public": False,
    "server_world_name": "FoundryWorld",
    "autosave_interval": 300,
    "pause_server_when_empty": False,
    "reduce_server_cpu_usage_when_empty": False,
    "max_transfer_rate": None,
    "mapseed": None,
}

# The settings the panel may set, with their rules: (type, choices or (min, max) or max length).
RULES = {
    "server_name": ("text", 100),
    "server_password": ("text", 40),
    # The game's own help text gives 32 as its example and an empty server answers A2S with 32 (measured):
    # the plan's player count is a hardware guide, the owner may raise this to what the game allows.
    "server_max_players": ("int", (1, 32)),
    "server_is_public": ("bool", None),
    "server_world_name": ("world", 40),
    "autosave_interval": ("int", (60, 3600)),
    "pause_server_when_empty": ("bool", None),
    "reduce_server_cpu_usage_when_empty": ("bool", None),
    "max_transfer_rate": ("int", (64, 65536)),
    "mapseed": ("int", (0, 2147483647)),
}

# The FOUNDRY_* variables that seed the settings, and the setting each one writes.
ENV_KEYS = {
    "FOUNDRY_SERVER_NAME": "server_name",
    "FOUNDRY_PASSWORD": "server_password",
    "FOUNDRY_MAX_PLAYERS": "server_max_players",
    "FOUNDRY_PUBLIC": "server_is_public",
    "FOUNDRY_WORLD_NAME": "server_world_name",
    "FOUNDRY_AUTOSAVE_SECONDS": "autosave_interval",
    "FOUNDRY_PAUSE_WHEN_EMPTY": "pause_server_when_empty",
    "FOUNDRY_REDUCE_CPU_WHEN_EMPTY": "reduce_server_cpu_usage_when_empty",
    "FOUNDRY_MAX_TRANSFER_RATE": "max_transfer_rate",
    "FOUNDRY_MAP_SEED": "mapseed",
}


# ------------------------------------------------------------------------------------------------
# Files
# ------------------------------------------------------------------------------------------------

def read_json(path, default=None):
    try:
        with open(path, encoding="utf-8-sig") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def write_json(path, data, indent=2):
    """Written beside and renamed, so a cut-off write never leaves half a file."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".flux-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=indent, ensure_ascii=False)
            f.write("\n")
        os.chmod(tmp, 0o666)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise


def write_text(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".flux-")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(tmp, 0o666)
    os.replace(tmp, path)


def out(data):
    print(json.dumps(data, ensure_ascii=False))


def fail(message, code=1):
    out({"ok": False, "error": message})
    sys.exit(code)


def env_set(name):
    """A variable counts only with a value: the marketplace writes every declared parameter, the
    ones left blank as NAME=, and a blank one must not wipe what the panel set."""
    return str(os.environ.get(name, "")).strip() != ""


def truthy(value):
    return str(value).strip().lower() in ("1", "true", "yes", "on")


def clean_text(value, limit):
    """One line of printable text."""
    text = str(value).encode("utf-8", "ignore").decode("utf-8")  # a lone surrogate cannot be written
    return re.sub(r"[\x00-\x1f\x7f]", " ", text).strip()[:limit]


# ------------------------------------------------------------------------------------------------
# Values
# ------------------------------------------------------------------------------------------------


def coerce(rule, value):
    """(value, None) in the type the file holds, or (None, why)."""
    kind, arg = rule
    if kind == "text":
        if not isinstance(value, (str, int, float)) or isinstance(value, bool):
            return None, "must be text"
        # app.cfg is key=value and the game's parser REJECTS a second `=` ("Invalid arg format: server_name=a=b",
        # measured 2026-12-01: the whole setting is dropped and the game logs it and goes on). Spaces, quotes,
        # `#`, accents and punctuation all pass. Refused here, so the panel says why instead of a silent default.
        if "=" in str(value):
            return None, "cannot contain the = character (the game's settings file cannot hold it)"
        text = str(value)
        # Never cut a value short and say ok: a join password of 50 characters would be saved as its first 40 and
        # nobody could join with the one they typed. Refuse, so the panel says the limit.
        if len(text) > arg:
            return None, f"must be at most {arg} characters"
        if rule is RULES["server_password"] and text != text.strip():
            return None, "cannot start or end with a space"
        return clean_text(value, arg), None
    if kind == "world":
        v = str(value).strip()
        if not WORLD_RE.match(v):
            return None, f"must be 1 to {arg} letters, digits, dots, dashes or underscores, starting with a letter or digit"
        return v, None
    if kind == "bool":
        if isinstance(value, bool):
            return value, None
        if str(value).strip().lower() in ("true", "1", "yes", "on"):
            return True, None
        if str(value).strip().lower() in ("false", "0", "no", "off"):
            return False, None
        return None, "must be true or false"
    if kind == "int":
        try:
            n = int(str(value).strip())
        except ValueError:
            return None, "must be a whole number"
        lo, hi = arg
        if not lo <= n <= hi:
            return None, f"must be from {lo} to {hi}"
        return n, None
    if kind == "choice":
        for choice in arg:
            if str(value).strip().lower() == choice.lower():
                return choice, None
        return None, f"must be one of {', '.join(arg)}"
    return None, "unknown rule"


def world_name(value):
    """A world folder name from what was typed, or None."""
    v = str(value).strip()
    return v if WORLD_RE.match(v) else None


def world_dir(name):
    return os.path.join(SAVES_DIR, name)


def same_world(a, b):
    """Two spellings of one world: the game runs under Wine on Windows rules, where `Alpha` and `alpha` are ONE
    folder (measured: `new-world alpha` loaded the world `Alpha`)."""
    return bool(a) and bool(b) and str(a).lower() == str(b).lower()


def existing_world(name):
    """The folder name a world really has (any spelling of `name`), or None."""
    try:
        for f in os.listdir(SAVES_DIR):
            if same_world(f, name) and os.path.isdir(world_dir(f)):
                return f
    except OSError:
        pass
    return None


# ------------------------------------------------------------------------------------------------
# State
# ------------------------------------------------------------------------------------------------

def load_state():
    data = read_json(STATE_FILE, {})
    return data if isinstance(data, dict) else {}


def cmd_state(args):
    state = load_state()
    new = args[0] if args else "unknown"
    # A generation starts when the supervisor begins preparing it (`updating`), not only when the game starts: a
    # restart that ends in needs-fix (a bad port, a save that cannot be read) never reaches `starting`, and the
    # panel tells a restart that happened from one that did not by this counter.
    prev = state.get("state")
    if (new == "updating" and prev != "updating") or (new == "starting" and prev not in ("updating", "starting")):
        state["generation"] = int(state.get("generation") or 0) + 1
    state["state"] = new
    state["message"] = args[1] if len(args) > 1 else ""
    state["since"] = int(time.time())
    # Whatever state comes next, an unreadable save is no longer what it is about: `load-failed` and `newer-save`
    # write their own state (and loadFailed) directly, so a needs-fix from a bad port later does not show the
    # panel a save problem that was fixed.
    state.pop("loadFailed", None)
    if new == "running":
        state["runningSince"] = int(time.time())
    write_json(STATE_FILE, state)


def cmd_note(args):
    if not args:
        fail("usage: note <key> [value]", 64)
    state = load_state()
    if len(args) > 1 and args[1] != "":
        state[args[0]] = int(args[1]) if args[1].isdigit() else args[1]
    else:
        state.pop(args[0], None)
    write_json(STATE_FILE, state)


# ------------------------------------------------------------------------------------------------
# Settings: flux/settings.json holds what the owner (env or panel) set; app.cfg is written from it
# ------------------------------------------------------------------------------------------------

def load_settings():
    data = read_json(SETTINGS_FILE, {})
    return data if isinstance(data, dict) else {}


def effective(settings):
    """The defaults overlaid with what was set. Every value goes through its rule again: the file can come back from
    a backup, and what it holds reaches app.cfg, so a value that fails its rule is the default."""
    result = dict(SETTING_DEFAULTS)
    for key in SETTING_DEFAULTS:
        if key in settings and settings[key] is not None:
            if key in RULES:
                value, why = coerce(RULES[key], settings[key])
                if why:
                    continue
                settings = dict(settings)
                settings[key] = value
            result[key] = settings[key]
    return result


def merge_settings(settings, change):
    """Writes the settings in `change` into `settings`; returns {key: why} for the ones refused.
    A null value removes the setting (the default applies again). Shared by the panel and the env."""
    errors = {}
    for key, value in change.items():
        if key not in RULES:
            if key in ("server_port", "server_query_port"):
                errors[key] = "is set by the deployment (the ports Flux publishes), not here"
            else:
                errors[key] = "is not a setting the panel can change"
            continue
        if value is None or (isinstance(value, str) and value.strip() == "" and key not in ("server_password",)):
            settings.pop(key, None)
            continue
        v, why = coerce(RULES[key], value)
        if why:
            errors[key] = why
        else:
            settings[key] = v
    return errors


def rules_json(rules):
    result = {}
    for k, (kind, arg) in rules.items():
        r = {"type": "text" if kind == "world" else kind}
        if kind == "choice":
            r["choices"] = arg
        if kind == "int":
            r["min"], r["max"] = arg
        if kind in ("text", "world"):
            r["max"] = arg
        result[k] = r
    return result


def cmd_settings(_args):
    settings = load_settings()
    values = effective(settings)
    out({"config": values, "set": sorted(settings), "defaults": SETTING_DEFAULTS, "rules": rules_json(RULES),
         "envOwned": sorted(k for k in ENV_KEYS if env_set(k)),
         "ports": ports_now(), "passwordSet": bool(values.get("server_password"))})


def cmd_set_settings(args):
    if not args:
        fail("usage: set-settings '<json>'", 64)
    try:
        change = json.loads(args[0])
    except ValueError:
        fail("the settings are not JSON")
    if not isinstance(change, dict):
        fail("the settings must be a JSON object")
    settings = load_settings()
    errors = merge_settings(settings, change)
    if errors:
        out({"ok": False, "error": "Some settings were not accepted.", "fields": errors})
        sys.exit(1)
    write_json(SETTINGS_FILE, settings)
    out({"ok": True, "restartNeeded": True})


def env_ports(notes):
    """The game and query ports from the environment, or None (with a note) when they cannot be used."""
    ports = {}
    for key, name, default in (("server_port", "FOUNDRY_GAME_PORT", 3724), ("server_query_port", "FOUNDRY_QUERY_PORT", 27015)):
        raw = os.environ.get(name, "").strip() or str(default)
        try:
            n = int(raw)
        except ValueError:
            notes.append(f"ERROR {name}={raw!r} is not a port")
            return None
        if not 1024 <= n <= 65535:
            notes.append(f"ERROR {name}={n} is not a port from 1024 to 65535")
            return None
        ports[key] = n
    if ports["server_port"] == ports["server_query_port"]:
        notes.append(f"ERROR the game and query ports must differ: {ports}")
        return None
    return ports


def ports_now():
    ports = env_ports([])
    return ports or {"server_port": 3724, "server_query_port": 27015}


def apply_env(settings, notes):
    """Each FOUNDRY_* value that is set, written when the value differs from the one last applied
    (see the module's notes). Returns True when `settings` changed."""
    applied = read_json(ENV_APPLIED_FILE, {})
    applied = applied if isinstance(applied, dict) else {}
    first = not os.path.exists(SETTINGS_FILE)
    changed = False
    for name, key in ENV_KEYS.items():
        if not env_set(name):
            # A join password the owner HAD set through this variable and then emptied is removed; a variable
            # that was never set (the marketplace writes every declared parameter blank) wipes nothing.
            if name == "FOUNDRY_PASSWORD" and str(applied.get(name, "")).strip() != "" and settings.get(key):
                settings.pop(key, None)
                notes.append("server_password = (none) (FOUNDRY_PASSWORD emptied)")
                applied[name] = ""
                changed = True
            continue
        raw = os.environ[name]
        if applied.get(name) == raw:
            continue
        value, why = coerce(RULES[key], raw)
        if why:
            # A password never goes in a log, the refused one or the one that stays.
            secret = key == "server_password"
            notes.append(f"WARN {name}={'(hidden)' if secret else repr(raw)}: {key} {why}; kept "
                         f"{'(hidden)' if secret else repr(settings.get(key, SETTING_DEFAULTS[key]))}")
        else:
            settings[key] = value
            shown = "(set)" if key == "server_password" else value
            notes.append(f"{key} = {shown} ({name}{', first start' if first else ', changed'})")
        applied[name] = raw
        changed = True
    # FOUNDRY_SETTINGS_JSON: any of the settings above as one JSON object.
    raw = os.environ.get("FOUNDRY_SETTINGS_JSON", "").strip()
    if raw and applied.get("FOUNDRY_SETTINGS_JSON") != raw:
        try:
            change = json.loads(raw)
            if not isinstance(change, dict):
                raise ValueError("not an object")
        except ValueError as e:
            notes.append(f"WARN FOUNDRY_SETTINGS_JSON is not a JSON object ({e}); ignored")
            change = {}
        for key, why in merge_settings(settings, change).items():
            notes.append(f"WARN FOUNDRY_SETTINGS_JSON: {key} {why}; skipped")
        if change:
            notes.append(f"FOUNDRY_SETTINGS_JSON applied ({', '.join(sorted(change))})")
        applied["FOUNDRY_SETTINGS_JSON"] = raw
        changed = True
    # FOUNDRY_BRANCH is the branch's own variable (see wanted_branch).
    branch_raw = os.environ.get("FOUNDRY_BRANCH", "").strip()
    if branch_raw and applied.get("FOUNDRY_BRANCH") != branch_raw:
        clean = clean_branch(branch_raw)
        if clean is None:
            notes.append(f"WARN FOUNDRY_BRANCH={branch_raw!r} is not a branch name; kept {wanted_branch()!r}")
        else:
            write_json(BRANCH_FILE, {"branch": clean, "by": "env", "time": int(time.time())})
            notes.append(f"branch = {clean} (FOUNDRY_BRANCH{', first start' if first else ', changed'})")
        applied["FOUNDRY_BRANCH"] = branch_raw
        changed = True
    if changed:
        write_json(ENV_APPLIED_FILE, applied)
    return changed


def render_config(values, ports, seed_ok):
    """app.cfg: key=value lines, the order the game's own help lists them in."""
    lines = [f"server_name={values['server_name']}"]
    if values.get("server_password"):
        lines.append(f"server_password={values['server_password']}")
    lines.append(f"server_world_name={values['server_world_name']}")
    lines.append(f"server_max_players={values['server_max_players']}")
    lines.append(f"server_is_public={'true' if values['server_is_public'] else 'false'}")
    lines.append(f"server_port={ports['server_port']}")
    lines.append(f"server_query_port={ports['server_query_port']}")
    lines.append(f"autosave_interval={values['autosave_interval']}")
    # The game documents these two as bare flags. A flag is written only when wanted: whether `=false` reads
    # as off is not known, so the absence of the line is what means off.
    if values.get("pause_server_when_empty"):
        lines.append("pause_server_when_empty=true")
    if values.get("reduce_server_cpu_usage_when_empty"):
        lines.append("reduce_server_cpu_usage_when_empty=true")
    if values.get("max_transfer_rate"):
        lines.append(f"max_transfer_rate={values['max_transfer_rate']}")
    if values.get("mapseed") is not None and seed_ok:
        lines.append(f"mapseed={values['mapseed']}")
    lines.append("server_persistent_data_override_folder=" + wine_path(USERDATA))
    return "\n".join(lines) + "\n"


def wine_path(path):
    """A unix path as Wine's Z: drive sees it."""
    return "Z:" + path.replace("/", "\\")


def world_has_saves(name):
    d = world_dir(existing_world(name) or name)  # names are not case sensitive: `alpha` is the folder `Alpha`
    try:
        return any(os.path.isfile(os.path.join(d, f)) for f in os.listdir(d))
    except OSError:
        return False


def apply_config(notes):
    settings = load_settings()
    first = not os.path.exists(SETTINGS_FILE)
    if apply_env(settings, notes) or first:
        write_json(SETTINGS_FILE, settings)
    ports = env_ports(notes)
    if ports is None:
        return None
    values = effective(settings)
    seed_ok = not world_has_saves(values["server_world_name"])
    if values.get("mapseed") is not None and not seed_ok:
        notes.append(f"mapseed {values['mapseed']} not written: world {values['server_world_name']!r} already has a save (a seed only shapes a NEW world)")
    write_text(CONFIG_FILE, render_config(values, ports, seed_ok))
    os.makedirs(SAVES_DIR, exist_ok=True)
    notes.append(f"world {values['server_world_name']!r}, branch {wanted_branch()}, ports game {ports['server_port']} query {ports['server_query_port']}")
    return values


# ------------------------------------------------------------------------------------------------
# Branches
# ------------------------------------------------------------------------------------------------

def clean_branch(value):
    """The Steam branch from what was typed: "public" for empty/public/default/stable, None for a bad name."""
    v = str(value or "").strip()
    if v.lower() in ("", "public", "default", "stable"):
        return "public"
    return v if BRANCH_RE.match(v) else None


def wanted_branch():
    data = read_json(BRANCH_FILE, {})
    if isinstance(data, dict):
        b = clean_branch(data.get("branch"))
        if b:
            return b
    return "public"


def installed_branch():
    path = os.path.join(SERVER_DIR, "steamapps", f"appmanifest_{STEAM_APP}.acf")
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            m = re.search(r'"BetaKey"\s+"([^"]+)"', f.read())
            return m.group(1) if m else "public"
    except OSError:
        return None


def known_branches():
    data = read_json(BRANCHES_FILE, {})
    return data if isinstance(data, dict) else {}


def cmd_branch(_args):
    known = known_branches()
    out({"wanted": wanted_branch(), "installed": installed_branch(), "build": installed_build(),
         "version": installed_version(), "available": known.get("branches") or {},
         "checked": known.get("checked"), "envOwned": env_set("FOUNDRY_BRANCH")})


def cmd_set_branch(args):
    branch = clean_branch(args[0]) if args else None
    if branch is None:
        fail("that is not a branch name")
    known = (known_branches().get("branches") or {})
    if known and branch not in known:
        fail(f"Steam does not offer a branch called {branch}. Available: {', '.join(sorted(known))}.")
    write_json(BRANCH_FILE, {"branch": branch, "by": "panel", "time": int(time.time())})
    # The panel is the owner now: forget the env value so it does not undo this on the next start.
    applied = read_json(ENV_APPLIED_FILE, {}) or {}
    if env_set("FOUNDRY_BRANCH"):
        applied["FOUNDRY_BRANCH"] = os.environ["FOUNDRY_BRANCH"].strip()
        write_json(ENV_APPLIED_FILE, applied)
    out({"ok": True, "branch": branch, "restartNeeded": True})


def cmd_wanted_branch(_args):
    print(wanted_branch())


def cmd_note_branches(args):
    branches = {}
    for a in args:
        name, _, build = a.partition("=")
        if BRANCH_RE.match(name) and build.isdigit():
            branches[name] = int(build)
    if branches:
        write_json(BRANCHES_FILE, {"branches": branches, "checked": int(time.time())})


# ------------------------------------------------------------------------------------------------
# A2S: who is on, asked of the server itself on its query port
# ------------------------------------------------------------------------------------------------

A2S_INFO = b"\xff\xff\xff\xffTSource Engine Query\x00"
A2S_PLAYER = b"\xff\xff\xff\xffU"


def _cstring(data, at):
    end = data.index(b"\x00", at)
    return data[at:end].decode("utf-8", "replace"), end + 1


def parse_info(body):
    """An A2S_INFO reply without its 4-byte header -> dict. ValueError otherwise. FOUNDRY puts its build in
    the server name: "<name> (v0.6.0.26518)" (measured), which is split off into `version`."""
    if len(body) < 2 or body[0] != 0x49:
        raise ValueError("not an A2S_INFO reply")
    at = 2
    name, at = _cstring(body, at)
    game_map, at = _cstring(body, at)
    _folder, at = _cstring(body, at)
    game, at = _cstring(body, at)
    at += 2
    players, max_players, bots = body[at], body[at + 1], body[at + 2]
    at += 3
    _server_type, _env, visibility, _vac = body[at:at + 4]
    version = None
    m = re.match(r"^(.*) \(v([0-9][0-9.]*)\)$", name)
    if m:
        name, version = m.group(1), m.group(2)
    return {"name": name, "map": game_map, "game": game, "players": players, "maxPlayers": max_players,
            "bots": bots, "password": bool(visibility), "version": version}


def parse_players(body):
    """An A2S_PLAYER reply without its header -> [{"name", "seconds"}]."""
    if len(body) < 2 or body[0] != 0x44:
        raise ValueError("not an A2S_PLAYER reply")
    count = body[1]
    at = 2
    players = []
    for _ in range(count):
        at += 1
        name, at = _cstring(body, at)
        _score, seconds = struct.unpack_from("<lf", body, at)
        at += 8
        if name:
            players.append({"name": name, "seconds": int(seconds)})
    return players


def a2s(port, request, host="127.0.0.1", timeout=2.0):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(timeout)
    try:
        sent = request if request != A2S_PLAYER else request + b"\xff\xff\xff\xff"
        for _ in range(3):
            sock.sendto(sent, (host, port))
            data, _ = sock.recvfrom(4096)
            if data[:4] != b"\xff\xff\xff\xff":
                raise ValueError("split or malformed reply")
            body = data[4:]
            if body[:1] == b"\x41" and len(body) >= 5:
                sent = (request if request != A2S_PLAYER else A2S_PLAYER) + body[1:5]
                continue
            return body
        raise ValueError("challenged too often")
    finally:
        sock.close()


def query_port():
    try:
        return int(ports_now()["server_query_port"])
    except (TypeError, ValueError):
        return 27015


def query(port=None):
    """(info, players) from the server, or (None, None) when it does not answer."""
    port = port or query_port()
    try:
        info = parse_info(a2s(port, A2S_INFO))
    except (OSError, ValueError, IndexError, struct.error):
        return None, None
    try:
        players = parse_players(a2s(port, A2S_PLAYER))
    except (OSError, ValueError, IndexError, struct.error):
        players = None
    return info, players


READY_LINE = os.environ.get("FLUX_READY_LINE", "Dedicated server is now running!")
CONNECT_RE = re.compile(r"New client connected \(id: (\d+)\)")
DISCONNECT_RE = re.compile(r"server_clientDisconnectCB, cID: (\d+)")
LOG_TAIL_BYTES = 4 * 1024 * 1024


def _tail_text(path):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - LOG_TAIL_BYTES))
            return f.read().decode("utf-8", "replace")
    except OSError:
        return None


def _since_ready(path, cap=64 * 1024 * 1024):
    """(text from the LAST ready line, True), or (the whole file up to `cap`, False) when it has none, or
    (None, False) when it cannot be read. Read backwards in chunks: a session's ready line can be further back
    than any fixed tail (a live log grows to 50 MB), and a tail with no ready line must not be taken for 'this
    session has none'."""
    needle = READY_LINE.encode()
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            pos = f.tell()
            data = b""
            while pos > 0 and len(data) < cap:
                step = min(LOG_TAIL_BYTES, pos)
                pos -= step
                f.seek(pos)
                data = f.read(step) + data
                at = data.rfind(needle)
                if at >= 0:
                    return data[at:].decode("utf-8", "replace"), True
            return data.decode("utf-8", "replace"), False
    except OSError:
        return None, False


def log_player_count(path=None):
    """The players on, from the game's own log, for a server that does not answer A2S: the game only answers
    on its query port when server_is_public is true (measured 2026-12-01: private = silence, public = a
    reply). Client ids come from `New client connected (id: N)` and leave with `server_clientDisconnectCB,
    cID: N`, counted since the last ready line. None when there is no log or the server is not up yet.
    The supervisor caps the live log at 50 MB: it moves the last 5 MB to `<time>-server.log` and empties the
    live one, in the middle of a session. When the WHOLE live log then has no ready line, the newest of those
    files is read before it, but only while the server is running (at a start the newest one is the PREVIOUS
    generation)."""
    path = path or GAME_LOG
    text, found = _since_ready(path)
    if text is None:
        return None
    if not found and load_state().get("state") == "running":
        try:
            rotated = sorted(f for f in os.listdir(os.path.dirname(path)) if f.endswith("-server.log"))
        except OSError:
            rotated = []
        if rotated:
            before, before_found = _since_ready(os.path.join(os.path.dirname(path), rotated[-1]))
            if before is not None and before_found:
                text, found = before + "\n" + text, True
    if not found:
        return None
    on = set()
    for line in text.splitlines():
        m = CONNECT_RE.search(line)
        if m:
            on.add(m.group(1))
            continue
        m = DISCONNECT_RE.search(line)
        if m:
            on.discard(m.group(1))
    return len(on)


def count_players(port=None):
    """(count, names, source): A2S when the server answers it, the log otherwise; (None, None, None) when
    neither can say."""
    info, players = query(port)
    if info is not None:
        return info["players"], players, "a2s"
    n = log_player_count()
    if n is not None:
        return n, None, "log"
    return None, None, None


def cmd_players(_args):
    n, _names, _source = count_players()
    if n is not None:
        print(n)


# ------------------------------------------------------------------------------------------------
# Worlds and saves
# ------------------------------------------------------------------------------------------------

def world_files(name):
    """The files of a world, newest first: [{"name", "size", "modified"}]."""
    d = world_dir(name)
    rows = []
    try:
        names = os.listdir(d)
    except OSError:
        return rows
    for f in names:
        p = os.path.join(d, f)
        if os.path.isfile(p):
            st = os.stat(p)
            rows.append({"name": f, "size": st.st_size, "modified": int(st.st_mtime)})
    rows.sort(key=lambda r: (-r["modified"], r["name"]))
    return rows


def list_worlds():
    worlds = []
    if os.path.isdir(SAVES_DIR):
        for name in sorted(os.listdir(SAVES_DIR)):
            if WORLD_RE.match(name) and os.path.isdir(world_dir(name)):
                files = world_files(name)
                worlds.append({"world": name, "files": files, "count": len(files),
                               "size": sum(f["size"] for f in files),
                               "modified": files[0]["modified"] if files else None,
                               "newest": files[0]["name"] if files else None,
                               "small": bool(files) and files[0]["size"] < SAVE_MIN_BYTES})
    return worlds


def active_world():
    name = effective(load_settings())["server_world_name"]
    return existing_world(name) or name  # the folder's own spelling


def running_world():
    """The world the server is playing now (the one it started with), or None when it is not up."""
    state = load_state()
    return state.get("world") if state.get("state") in ("running", "starting") else None


def cmd_saves(_args):
    # loadSave: this image takes `load-save` (1.0.2+); the panel shows its Load buttons only when it is there.
    # keepsLeft (1.0.3+): a load keeps the world as it was left in the list (`before_load_...`); the panel says so.
    out({"worlds": list_worlds(), "active": active_world(), "running": running_world(),
         "loadFailed": load_state().get("loadFailed"), "loadSave": True, "keepsLeft": True, "loadPending": _load_pending(),
         "lastLoad": load_state().get("lastLoad")})


def cmd_use_world(args):
    name = world_name(args[0]) if args else None
    if name is None:
        fail("a world name is 1 to 40 letters, digits, dots, dashes or underscores")
    real = existing_world(name)
    if real is None:
        fail("That world does not exist. Make it with new-world, or import a save into it.")
    name = real
    _drop_load()  # a save picked to load before is not what the owner wants played now
    settings = load_settings()
    settings["server_world_name"] = name
    write_json(SETTINGS_FILE, settings)
    out({"ok": True, "world": name, "restartNeeded": True})


def cmd_new_world(args):
    name = world_name(args[0]) if args else None
    if name is None:
        fail("a world name is 1 to 40 letters, digits, dots, dashes or underscores")
    if existing_world(name) is not None:
        fail("A world with that name already exists (names are not case sensitive). A new world always gets a new name: nothing is overwritten.")
    _drop_load()  # a save picked to load before is not what the owner wants played now
    settings = load_settings()
    settings["server_world_name"] = name
    seed = None
    if len(args) > 1 and args[1] != "":
        seed, why = coerce(RULES["mapseed"], args[1])
        if why:
            fail(f"mapseed {why}")
        settings["mapseed"] = seed
    else:
        settings.pop("mapseed", None)
    write_json(SETTINGS_FILE, settings)
    out({"ok": True, "world": name, "mapseed": seed, "restartNeeded": True})


def cmd_delete_world(args):
    name = world_name(args[0]) if args else None
    if name is None:
        fail("a world name is 1 to 40 letters, digits, dots, dashes or underscores")
    if same_world(name, active_world()) or same_world(name, running_world()):
        fail("That is the world the server plays. Switch to another world first.")
    real = existing_world(name)
    if real is None:
        fail("That world does not exist.")
    d = world_dir(real)
    shutil.rmtree(d)
    out({"ok": True, "world": name})


def cmd_delete_save(args):
    if len(args) < 2:
        fail("usage: delete-save <world> <file>", 64)
    name, f = world_name(args[0]), os.path.basename(args[1])
    if name is None or not SAVE_FILE_RE.match(f):
        fail("that is not a world and a save file")
    state = load_state().get("state")
    if (same_world(name, active_world()) or same_world(name, running_world())) and state in ("running", "starting", "updating", "restarting"):
        fail("The server is using that world. Stop it first, or wait until it needs fixing.")
    name = existing_world(name) or name
    p = os.path.join(world_dir(name), f)
    if not os.path.isfile(p):
        fail("That save file does not exist.")
    # A safety copy first: this is the one way to lose a save by hand.
    for line in make_backup(f"before deleting {name}/{f}", force=True):
        print(line, file=sys.stderr)
    os.remove(p)
    state_data = load_state()
    if state_data.get("loadFailed", {}).get("file") == f:
        state_data.pop("loadFailed", None)
        write_json(STATE_FILE, state_data)
    out({"ok": True, "world": name, "file": f, "restartNeeded": True})


def _load_pending():
    pending = read_json(LOAD_FILE)
    if isinstance(pending, dict) and pending.get("world") and pending.get("file"):
        return {"world": pending["world"], "file": pending["file"]}
    return None


def _drop_load():
    for p in (LOAD_FILE,):
        try:
            os.remove(p)
        except OSError:
            pass
    shutil.rmtree(LOAD_STAGE, ignore_errors=True)


def cmd_load_save(args):
    """Play from ONE save file of a world from the next start. The game loads the newest file by modification time
    (any name: a manual save like `togstart` too) and then keeps saving into the ring AFTER the slot it loaded
    (measured on 29455: `_autosave_1` loaded, next save `_autosave_2`; a non-ring file loaded, next save
    `_autosave_0`), so the newer saves are overwritten one by one as the game goes on. Hence:
      - the file is COPIED aside now (the restart's own stop save goes into the next ring slot, which may be the very
        file picked: it must not be lost before it is put back);
      - at the next start, with the game stopped, `do-load` takes a forced backup ("before loading ...", kept: it
        holds the stop save and the newer autosaves), puts the copy back under its own name and makes it the newest."""
    if len(args) < 2:
        fail("usage: load-save <world> <file> [modified]", 64)
    name, f = world_name(args[0]), os.path.basename(args[1])
    if name is None or not SAVE_FILE_RE.match(f):
        fail("that is not a world and a save file")
    real = existing_world(name)
    if real is None:
        fail("That world does not exist.")
    name = real
    p = os.path.join(world_dir(name), f)
    if not os.path.isfile(p):
        fail("That save file does not exist.")
    if os.path.getsize(p) < SAVE_MIN_BYTES:
        fail("That file is too small to be a save.")
    # The ring reuses its file names: the panel sends the time it showed, and a file saved again since is refused
    # (it would load a later point than the one picked).
    if len(args) > 2 and args[2] != "":
        try:
            seen = int(float(args[2]))
        except ValueError:
            fail("modified is a time in seconds")
        if abs(int(os.path.getmtime(p)) - seen) > 2:
            fail("The game has saved into that file again since the list was read. Refresh the list and pick again.")
    if os.path.exists(RESTORE_FILE):
        fail("A backup restore is waiting for the next start. Let it finish first, then pick the save.")
    files = world_files(name)
    playing = same_world(name, running_world())
    if playing and files and files[0]["name"] == f:
        fail("That is the newest save: the server already plays from it. Pick an older one.")
    if playing and time.time() - os.path.getmtime(p) < SETTLED_SECONDS:
        fail("The game has just written that file. Try again in a few seconds.")
    # The copy is made first and renamed into place: a full volume leaves no half file to put back later.
    shutil.rmtree(LOAD_STAGE, ignore_errors=True)
    os.makedirs(LOAD_STAGE, exist_ok=True)
    part = os.path.join(LOAD_STAGE, ".part")
    try:
        shutil.copyfile(p, part)
        os.rename(part, os.path.join(LOAD_STAGE, f))
    except OSError:
        shutil.rmtree(LOAD_STAGE, ignore_errors=True)
        raise
    asked = int(time.time() * 1000)
    write_json(LOAD_FILE, {"world": name, "file": f, "asked": asked})
    settings = load_settings()
    settings["server_world_name"] = name
    write_json(SETTINGS_FILE, settings)
    state = load_state()
    running = state.get("state") in ("running", "starting", "updating", "needs-fix")
    if running and not os.path.exists(RESTART_MARKER):
        with open(RESTART_MARKER, "w", encoding="utf-8") as fh:
            fh.write(f"requested: load {name}/{f}\nnotbefore=0\n")
    out({"ok": True, "world": name, "file": f, "asked": asked, "restarting": running, "restartNeeded": not running})


def _keep_left(name, d):
    """Copies the world's newest file (the state being left: the restart's stop save) to `before_load_<UTC time>`,
    keeping its own time, so it sits in the save list just below the file being loaded. None when there is nothing."""
    files = world_files(name)
    if not files:
        return None
    newest = files[0]
    base = LEFT_PREFIX + time.strftime("%Y%m%d_%H%M", time.gmtime())
    left = base
    if os.path.exists(os.path.join(d, left)):
        left = LEFT_PREFIX + time.strftime("%Y%m%d_%H%M%S", time.gmtime())
    out_path = os.path.join(d, left)
    part = os.path.join(d, ".flux-left.part")
    try:
        shutil.copyfile(os.path.join(d, newest["name"]), part)
        os.utime(part, (newest["modified"], newest["modified"]))
        os.chmod(part, 0o666)
        os.replace(part, out_path)
    except OSError:
        try:
            os.remove(part)
        except OSError:
            pass
        raise
    return left


def _prune_left(name, d):
    """Only the newest LEFT_SAVES_KEPT `before_load_` files stay (each is a whole world; the backups hold older ones)."""
    lefts = [r for r in world_files(name) if LEFT_RE.match(r["name"])]
    for r in lefts[LEFT_SAVES_KEPT:]:
        try:
            os.remove(os.path.join(d, r["name"]))
        except OSError:
            pass


def _note_load(pending, ok, why="", left=None):
    """What the last load did, for the panel (`saves` -> lastLoad): it matches it to its own request by `asked`."""
    state = load_state()
    state["lastLoad"] = {"world": pending.get("world"), "file": pending.get("file"), "asked": pending.get("asked"),
                         "ok": ok, "why": why, "left": left, "time": int(time.time())}
    write_json(STATE_FILE, state)


def cmd_do_load(_args):
    pending = read_json(LOAD_FILE)
    if not (isinstance(pending, dict) and pending.get("world") and pending.get("file")):
        _drop_load()
        return
    # The request and its copy are taken over first: a load-save that arrives while this runs (the backup of a big
    # world takes a while) stages its own and waits for the next start, instead of both being lost.
    mine = f"{LOAD_STAGE}.applying-{os.getpid()}"
    shutil.rmtree(mine, ignore_errors=True)
    try:
        os.rename(LOAD_STAGE, mine)
    except OSError:
        pass
    try:
        os.remove(LOAD_FILE)
    except OSError:
        pass
    try:
        _apply_load(pending, mine)
    finally:
        shutil.rmtree(mine, ignore_errors=True)


def _apply_load(pending, stage):
    f = os.path.basename(str(pending["file"]))
    staged = os.path.join(stage, f)
    name = existing_world(world_name(str(pending["world"])) or "")
    if name is None or not SAVE_FILE_RE.match(f) or not os.path.isfile(staged):
        print(f"# WARN the save to load is gone: {pending['world']}/{f}")
        _note_load(pending, False, "gone")
        return
    safety = make_backup(f"before loading {name}/{f}", force=True, whole=name)
    for line in safety:
        print(line)
    if any(line.startswith("# WARN the backup could not") for line in safety):
        # No safety copy, no load: the newer saves would be overwritten by the game with nothing to go back to.
        print(f"# WARN not loading {name}/{f}: the backup of the newer saves could not be made")
        _note_load(pending, False, "backup")
        return
    d = world_dir(name)
    target = os.path.join(d, f)
    tmp = os.path.join(d, ".flux-load.part")
    left = None
    try:
        left = _keep_left(name, d)
    except OSError as e:  # the backup holds it all the same; the load goes on
        print(f"# WARN the world as it was left could not be kept in the list ({e.strerror or type(e).__name__}); it is in the backup")
    try:
        # Newer than every file there, even one dated in the future: the game loads the newest by modification time.
        stamp = max([r["modified"] for r in world_files(name)] + [time.time()]) + 2
        shutil.copyfile(staged, tmp)
        os.utime(tmp, (stamp, stamp))
        os.chmod(tmp, 0o666)
        os.replace(tmp, target)
        _prune_left(name, d)
        # The world to play, unless the owner chose another one since (use-world / new-world drop the load, but a
        # load-save of another world staged meanwhile is the next start's business).
        settings = load_settings()
        settings["server_world_name"] = name
        write_json(SETTINGS_FILE, settings)
        print(f"# loading {name}/{f} (the newer saves are in the backup" + (f"; the world as it was left is {left})" if left else ")"))
        _note_load(pending, True, left=left)
    except OSError as e:
        try:
            os.remove(tmp)
        except OSError:
            pass
        print(f"# WARN the save {name}/{f} could not be put in place ({e.strerror or type(e).__name__}); the world is untouched")
        _note_load(pending, False, "copy")


def cmd_load_failed(args):
    """The supervisor saw "ERROR: Failed to load save file: world=W, save=F": the state says what to do."""
    world, f = (args + ["", ""])[:2]
    world, f = clean_text(world, 40), clean_text(f, 120)
    state = load_state()
    state["state"] = "needs-fix"
    state["since"] = int(time.time())
    state["loadFailed"] = {"world": world, "file": f}
    state["message"] = (f"The save {f or '(unknown)'} of the world {world or '(unknown)'} could not be read, so the server did not "
                        "start (it never makes a new world over a save it cannot read). Delete that save file: the one "
                        "before it loads. Or restore a backup, or switch to the public branch if the save came from a "
                        "newer game version. Then restart.")
    write_json(STATE_FILE, state)


def cmd_newer_save(args):
    """The game loaded a save written by a NEWER build than it is (`Loading savegame (CL: X), on version Y.`
    with X > Y): an older build crashes in its native loader (exit 5, measured 2026-12-01 loading a 29455
    save on 26518), so the supervisor stops instead of restarting it in a loop."""
    save_cl, server_cl, world, f = (args + ["", "", "", ""])[:4]
    world, f = clean_text(world, 40), clean_text(f, 120)
    state = load_state()
    state["state"] = "needs-fix"
    state["since"] = int(time.time())
    state["loadFailed"] = {"world": world, "file": f, "reason": "newer-save", "saveBuild": save_cl, "serverBuild": server_cl}
    state["message"] = (f"The world {world or '(unknown)'} was last saved by a newer game version (build {save_cl}) than this server runs "
                        f"(build {server_cl}), and an older server cannot read it. Switch to a branch that runs build {save_cl} or "
                        "newer (the experimental branch usually does) and restart. Or restore a backup made before the newer "
                        "version saved it.")
    write_json(STATE_FILE, state)


def _safe_members(z):
    """The archive's files, refusing paths that leave the folder and archives that are too big."""
    total = 0
    members = []
    for info in z.infolist():
        name = info.filename.replace("\\", "/")
        if info.is_dir():
            continue
        if name.startswith("/") or ".." in name.split("/"):
            raise ValueError(f"unsafe path in the archive: {name}")
        total += info.file_size
        if total > IMPORT_MAX_BYTES:
            raise ValueError("the archive is too big to be a save")
        members.append((info, name))
    return members


TRANSFER_DIRS = ("uploads", "exports")
TRANSFER_MAX_AGE = 3600


def prune_transfers(keep=None):
    """The panel's uploads and exports are on the synced data volume, so a leftover (a failed upload,
    a download taken) is replicated for nothing: remove what is older than an hour, never `keep`."""
    keep = os.path.abspath(keep) if keep else None
    cutoff = time.time() - TRANSFER_MAX_AGE
    for sub in TRANSFER_DIRS:
        base = os.path.join(STATE_DIR, sub)
        try:
            names = os.listdir(base)
        except OSError:
            continue
        for name in names:
            path = os.path.join(base, name)
            try:
                if os.path.abspath(path) != keep and os.path.isfile(path) and os.path.getmtime(path) < cutoff:
                    os.remove(path)
            except OSError:
                pass


def drop_upload(src):
    """The uploaded zip is of no use once an import has been tried: the panel uploads again on a retry."""
    try:
        if os.path.abspath(os.path.dirname(src)) == os.path.join(os.path.abspath(STATE_DIR), "uploads"):
            os.remove(src)
    except OSError:
        pass


def cmd_import_save(args):
    if len(args) < 2:
        fail("usage: import-save <zip> <world>", 64)
    src, name = args[0], world_name(args[1])
    prune_transfers(keep=src)
    if name is None:
        drop_upload(src)
        fail("a world name is 1 to 40 letters, digits, dots, dashes or underscores")
    d = world_dir(name)
    if same_world(name, active_world()) or same_world(name, running_world()):
        drop_upload(src)
        fail("That is the world the server plays: its next save would win over the import. Import under a new name, then switch to it.")
    if existing_world(name) is not None:
        drop_upload(src)
        fail("A world with that name already exists (names are not case sensitive). Pick a new name (an import never overwrites).")
    os.makedirs(SAVES_DIR, exist_ok=True)
    # Unpacked beside, then renamed into place: a zip that fails half way leaves nothing behind (a half world would
    # block the name for a retry), and the world never exists with only some of its files.
    tmp = tempfile.mkdtemp(dir=SAVES_DIR, prefix=".flux-import-")
    try:
        with zipfile.ZipFile(src) as z:
            members = _safe_members(z)
            if not members:
                raise ValueError("the archive is empty")
            # The save files are the archive's files, flat or inside one folder (a co-op host's world folder). The
            # folder is the one holding the game's own `_autosave_N` files (a readme next to the world folder, or a
            # folder of notes, must not pick the folder), else the shallowest one with any save-like file. Two folders
            # side by side (a host's whole save folder) would be flattened into one mixed world: refused.
            cands = [(i, n) for i, n in members if SAVE_FILE_RE.match(os.path.basename(n)) and i.file_size >= SAVE_MIN_BYTES]
            anchor = [c for c in cands if AUTOSAVE_RE.match(os.path.basename(c[1]))] or cands
            chosen = []
            if anchor:
                depth = min(n.count("/") for _, n in anchor)
                parents = {os.path.dirname(n) for _, n in anchor if n.count("/") == depth}
                if len(parents) > 1:
                    raise ValueError("the archive holds more than one world folder: import one world at a time (zip a single world's folder)")
                parent = parents.pop()
                chosen = [(i, os.path.basename(n)) for i, n in cands if os.path.dirname(n) == parent]
            if not chosen:
                raise ValueError(f"no save file found: the archive must hold the save files of one world (each at least {SAVE_MIN_BYTES} bytes)")
            # The game loads the newest by modification time. The archive's own order is kept, but the times are
            # NOT the archive's: they are the uploader's local clock, which east of UTC is in the future here and
            # would keep the import "newer" than every save the server makes for hours. They end just before now.
            chosen.sort(key=lambda t: (t[0].date_time, t[1]))
            now = time.time()
            for rank, (info, base) in enumerate(chosen):
                target = os.path.join(tmp, base)
                with z.open(info) as fin, open(target, "wb") as fout:
                    shutil.copyfileobj(fin, fout)
                stamp = now - (len(chosen) - rank) * 2
                os.utime(target, (stamp, stamp))
        os.rename(tmp, d)
        os.chmod(d, 0o777)
    except Exception as e:  # noqa: BLE001 - a zip can fail in many ways (zlib.error, NotImplementedError, RuntimeError...)
        shutil.rmtree(tmp, ignore_errors=True)
        shutil.rmtree(d, ignore_errors=True) if existing_world(name) is None else None
        drop_upload(src)
        fail(str(e) if isinstance(e, ValueError) else f"the file is not a usable zip ({type(e).__name__}: {e})")
    try:
        os.remove(src)
    except OSError:
        pass
    files = world_files(name)
    out({"ok": True, "world": name, "files": len(files), "size": sum(f["size"] for f in files),
         "newest": files[0]["name"] if files else None})


def cmd_export_save(args):
    if len(args) < 2:
        fail("usage: export-save <world> <out.zip>", 64)
    name = world_name(args[0])
    name = (existing_world(name) or name) if name is not None else None
    if name is None or not os.path.isdir(world_dir(name)) or not world_files(name):
        fail("That world has no save.")
    dest = args[1]
    prune_transfers(keep=dest)
    os.makedirs(os.path.dirname(dest) or ".", exist_ok=True)
    with zipfile.ZipFile(dest + ".part", "w", zipfile.ZIP_DEFLATED) as z:
        for row in sorted(world_files(name), key=lambda r: r["modified"]):
            z.write(os.path.join(world_dir(name), row["name"]), f"{name}/{row['name']}")
    os.replace(dest + ".part", dest)
    os.chmod(dest, 0o666)
    out({"ok": True, "world": name, "file": dest, "size": os.path.getsize(dest)})


# ------------------------------------------------------------------------------------------------
# Status
# ------------------------------------------------------------------------------------------------

def installed_build():
    path = os.path.join(SERVER_DIR, "steamapps", f"appmanifest_{STEAM_APP}.acf")
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            m = re.search(r'"buildid"\s+"(\d+)"', f.read())
            return m.group(1) if m else None
    except OSError:
        return None


def installed_version():
    """The game's own version, from version.txt next to the exe ("0.6.0.26518")."""
    try:
        with open(os.path.join(SERVER_DIR, "version.txt"), encoding="utf-8", errors="replace") as f:
            v = f.read().strip()
            return v if re.match(r"^[0-9][0-9.]*$", v) else None
    except OSError:
        return None


def cmd_status(_args):
    state = load_state()
    values = effective(load_settings())
    ports = ports_now()
    info, players = (None, None)
    count, source = None, None
    if state.get("state") == "running":
        info, players = query(int(ports["server_query_port"]))
        if info is not None:
            count, source = info["players"], "a2s"
        else:
            count = log_player_count()
            source = "log" if count is not None else None
    wanted, installed = wanted_branch(), installed_branch()
    result = {
        "state": state.get("state") or "unknown",
        "message": state.get("message") or "",
        "since": state.get("since"),
        "runningSince": state.get("runningSince"),
        "generation": int(state.get("generation") or 0),
        "world": state.get("world"),
        "configWorld": values["server_world_name"],
        "serverName": values["server_name"],
        "maxPlayers": values["server_max_players"],
        "passworded": bool(values.get("server_password")),
        "public": bool(values["server_is_public"]),
        "ports": ports,
        "build": installed_build(),
        "version": installed_version() or (info or {}).get("version"),
        "branch": installed,
        "wantedBranch": wanted,
        "branchUnavailable": state.get("branchUnavailable"),
        "branchMismatch": installed is not None and installed != wanted,
        "image": os.environ.get("FLUX_IMAGE_VERSION", "dev"),
        "query": info is not None,
        "playerCount": count,
        "playersSource": source,
        "players": players if players is not None else ([] if info else None),
        "nextRestart": state.get("nextRestart"),
        "updateWaiting": state.get("updateWaiting"),
        "loadFailed": state.get("loadFailed"),
        "restartPending": os.path.exists(RESTART_MARKER),
        "restorePending": os.path.exists(RESTORE_FILE),
        "loadPending": _load_pending(),
        "lastBackup": (list_backups() or [{}])[0].get("time"),
    }
    out(result)


def cmd_restart(_args):
    state = load_state()
    if state.get("state") not in ("running", "starting", "updating", "restarting", "needs-fix"):
        fail("The server is not running.")
    if not os.path.exists(RESTART_MARKER):
        not_before = 0
        if state.get("state") == "running" and state.get("runningSince"):
            not_before = int(state["runningSince"]) + SETTLE_SECONDS
        with open(RESTART_MARKER, "w", encoding="utf-8") as f:
            f.write(f"requested: from the panel\nnotbefore={not_before}\n")
    out({"ok": True, "restarting": True})


# ------------------------------------------------------------------------------------------------
# Backups: every world's newest settled autosaves, plus the panel's settings, as one .tar.gz
# ------------------------------------------------------------------------------------------------

def load_index():
    data = read_json(BACKUP_INDEX, {})
    return data if isinstance(data, dict) else {}


def list_backups():
    index = load_index()
    rows = []
    if os.path.isdir(BACKUP_DIR):
        for name in sorted(os.listdir(BACKUP_DIR), reverse=True):
            if not BACKUP_NAME_RE.match(name):
                continue
            path = os.path.join(BACKUP_DIR, name)
            st = os.stat(path)
            meta = index.get(name, {})
            rows.append({"name": name, "size": st.st_size, "time": int(meta.get("time") or st.st_mtime),
                         "why": meta.get("why") or "", "worlds": meta.get("worlds") or [], "keep": bool(meta.get("keep"))})
    return rows


def prune_backups(keep):
    """The newest `keep` are kept, plus every one marked keep (made before a restore or a delete),
    plus the newest made while the server was up: a crash loop that backs up on every start can
    never rotate the last good world away. Of the kept ones made before loading an older save only the newest
    LOAD_BACKUPS_KEPT stay: Load is clicked again and again, and each one is a whole world (~200 MB for a big one)."""
    rows = list_backups()
    index = load_index()
    kept = 0
    loads = 0
    good_seen = False
    for row in rows:
        meta = index.get(row["name"], {})
        if meta.get("keep") and str(meta.get("why", "")).startswith("before loading"):
            loads += 1
            if loads <= LOAD_BACKUPS_KEPT:
                continue
            try:
                os.remove(os.path.join(BACKUP_DIR, row["name"]))
            except OSError:
                pass
            index.pop(row["name"], None)
            continue
        if meta.get("keep"):
            continue
        if not good_seen and meta.get("good"):
            good_seen = True
            continue
        kept += 1
        if kept > keep:
            try:
                os.remove(os.path.join(BACKUP_DIR, row["name"]))
            except OSError:
                pass
            index.pop(row["name"], None)
    write_json(BACKUP_INDEX, index)


def backup_files(settle=True, whole=None):
    """[(path, arcname)]: per world the newest BACKUP_AUTOSAVES settled autosaves and every other file. `settle` skips
    a file written in the last SETTLED_SECONDS (the game may be writing it): a FORCED backup (before a restore, a
    branch switch, a delete) is made with the server stopped or the file named, and the newest save is exactly what
    it is for (the stop save of a restart lands seconds before the restore runs)."""
    now = time.time()
    picked = []
    for world in list_worlds():
        autos, others = [], []
        for f in world["files"]:
            (autos if AUTOSAVE_RE.match(f["name"]) else others).append(f)
        settled = [f for f in autos if not settle or now - f["modified"] >= SETTLED_SECONDS]
        # Nothing settled yet (the server has just saved): take what there is rather than nothing.
        # `whole`: every autosave of that world (before a load: the game then writes over the newer ones one by one).
        limit = None if same_world(world["world"], whole) else BACKUP_AUTOSAVES
        for f in (settled or autos)[:limit] + others:
            picked.append((os.path.join(world_dir(world["world"]), f["name"]), f"save/{world['world']}/{f['name']}"))
    return picked


def make_backup(why, force=False, whole=None):
    """Returns the notes. Skipped when there is nothing to back up, or the newest is younger
    than FLUX_BACKUP_MIN_AGE_MINUTES (unless forced)."""
    # A forced backup skips the settle rule only while the game is not running: with the server up a file
    # written seconds ago may be half written (a restore loads the newest by mtime).
    files = backup_files(settle=not force or running_world() is not None, whole=whole)
    if not files:
        return ["# backup skipped: nothing saved yet"]
    min_age = env_int("FLUX_BACKUP_MIN_AGE_MINUTES", 60) * 60
    rows = list_backups()
    if not force and rows and time.time() - rows[0]["time"] < min_age:
        return [f"# backup skipped: the newest is {int((time.time() - rows[0]['time']) / 60)} min old"]
    # One part file per process: the supervisor's backupper and the panel's "Back up now" can run in the same second.
    part = os.path.join(BACKUP_DIR, f".{os.getpid()}.part")
    name = path = None
    try:
        os.makedirs(BACKUP_DIR, exist_ok=True)
        for old in os.listdir(BACKUP_DIR):  # a part file a killed process left behind
            if old.endswith(".part"):
                fp = os.path.join(BACKUP_DIR, old)
                if time.time() - os.path.getmtime(fp) > 3600:
                    os.remove(fp)
        with tarfile.open(part, "w:gz") as t:
            for full, arc in files:
                t.add(full, arcname=arc)
            for f in (SETTINGS_FILE, BRANCH_FILE):
                if os.path.isfile(f):
                    t.add(f, arcname=f"flux/{os.path.basename(f)}")
        for _ in range(10):
            name = time.strftime("%Y%m%d-%H%M%S", time.gmtime()) + "-foundry.tar.gz"
            path = os.path.join(BACKUP_DIR, name)
            try:
                os.link(part, path)  # link, not replace: a backup that took this name a moment ago is never overwritten
                break
            except FileExistsError:
                time.sleep(1)
        else:
            return ["# WARN the backup could not be named; nothing was changed"]
    except OSError as e:  # a full or read-only volume: a clean message, and no half archive left
        return [f"# WARN the backup could not be written ({e.strerror or type(e).__name__}); nothing was changed"]
    finally:
        try:
            os.remove(part)
        except OSError:
            pass
    index = load_index()
    state = load_state()
    index[name] = {"time": int(time.time()), "why": why, "worlds": sorted({a.split("/")[1] for _, a in files}),
                   "keep": why.startswith("before"), "good": state.get("state") == "running"}
    write_json(BACKUP_INDEX, index)
    prune_backups(env_int("FLUX_BACKUP_KEEP", 10))
    return [f"# backup {name} ({why}, {os.path.getsize(path) // 1024} KB)"]


def cmd_backup(args):
    why = args[0] if args else "by hand"
    for line in make_backup(why, force=len(args) > 1 and args[1] == "force"):
        print(line)


def cmd_backups(_args):
    out({"backups": list_backups()})


def cmd_restore(args):
    name = os.path.basename(args[0]) if args else ""
    if not BACKUP_NAME_RE.match(name) or not os.path.isfile(os.path.join(BACKUP_DIR, name)):
        fail("No such backup.")
    # A restore replaces whole worlds: a save picked to load before it would land on top of the restored world.
    _drop_load()
    write_json(RESTORE_FILE, {"name": name, "asked": int(time.time())})
    state = load_state()
    running = state.get("state") in ("running", "starting", "updating", "needs-fix")
    if running and not os.path.exists(RESTART_MARKER):
        with open(RESTART_MARKER, "w", encoding="utf-8") as f:
            f.write(f"requested: restore {name}\nnotbefore=0\n")
    out({"ok": True, "restarting": running, "name": name})


def cmd_do_restore(_args):
    pending = read_json(RESTORE_FILE)
    if not isinstance(pending, dict):
        return
    try:
        os.remove(RESTORE_FILE)
    except OSError:
        pass
    name = os.path.basename(str(pending.get("name", "")))
    path = os.path.join(BACKUP_DIR, name)
    if not BACKUP_NAME_RE.match(name) or not os.path.isfile(path):
        print(f"# WARN the backup to restore is gone: {name}")
        return
    safety = make_backup(f"before restoring {name}", force=True)
    for line in safety:
        print(line)
    if any(line.startswith("# WARN the backup could not") for line in safety):
        # No safety copy, no restore: the worlds are untouched and the request is dropped (it would otherwise
        # fail the same way at every start).
        print(f"# WARN not restoring {name}: the safety backup of how things are now could not be made")
        return
    tmp = tempfile.mkdtemp(dir=DATA_DIR, prefix=".flux-restore-")
    try:
        with tarfile.open(path) as t:
            for member in t.getmembers():
                parts = member.name.split("/")
                if member.name.startswith("/") or ".." in parts or parts[0] not in ("save", "flux"):
                    raise ValueError(f"unsafe path {member.name}")
                if not (member.isfile() or member.isdir()):
                    raise ValueError(f"not a file: {member.name}")
            t.extractall(tmp)  # noqa: S202 - every member checked above
        restored = os.path.join(tmp, "save")
        if os.path.isdir(restored):
            # Whole worlds replace the worlds of the same name; a world the backup does not hold is left alone.
            for world in os.listdir(restored):
                if not WORLD_RE.match(world):
                    continue
                dest = world_dir(world)
                shutil.rmtree(dest, ignore_errors=True)
                os.makedirs(SAVES_DIR, exist_ok=True)
                shutil.move(os.path.join(restored, world), dest)
                # The newest by mtime loads: a restored file keeps its original time, which is what ordered it.
        # settings.json only: the branch is the owner's CURRENT choice (the Game Version tab). A backup made "before
        # switching branch X to Y" is taken after the choice of Y was written, so restoring its branch.json would send
        # the server to Y again, and the restore that a newer-save asks for would undo the switch back to X.
        for f in ("settings.json",):
            src = os.path.join(tmp, "flux", f)
            if os.path.isfile(src):
                shutil.copyfile(src, os.path.join(STATE_DIR, f))
        print(f"# restored {name}")
    except Exception as e:  # noqa: BLE001 - a truncated archive raises EOFError, zlib.error...
        print(f"# WARN the restore of {name} failed ({type(e).__name__}: {e}); the worlds are untouched")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


# ------------------------------------------------------------------------------------------------
# Game updates that did not install
# ------------------------------------------------------------------------------------------------

def cmd_update_target(args):
    if args:
        write_json(UPDATE_TARGET_FILE, {"build": args[0], "time": int(time.time())})


def cmd_update_check(_args):
    target = read_json(UPDATE_TARGET_FILE)
    if not isinstance(target, dict):
        return
    try:
        os.remove(UPDATE_TARGET_FILE)
    except OSError:
        pass
    build = installed_build()
    if build != str(target.get("build")):
        write_json(UPDATE_FAILED_FILE, {"build": str(target.get("build")), "time": int(time.time())})
        print(f"# WARN the update to build {target.get('build')} did not install (still {build}); not retried for 6 hours")


def cmd_update_skip(args):
    failed = read_json(UPDATE_FAILED_FILE)
    if isinstance(failed, dict) and args and str(failed.get("build")) == args[0] \
            and time.time() - float(failed.get("time") or 0) < UPDATE_FAILED_SKIP:
        sys.exit(0)
    sys.exit(1)


# ------------------------------------------------------------------------------------------------

def cmd_apply(_args):
    notes = []
    os.makedirs(USERDATA, exist_ok=True)
    os.makedirs(STATE_DIR, exist_ok=True)
    values = apply_config(notes)
    # The game looks for its own (client) App ID next to the exe (Channel 3's launcher writes it).
    try:
        if os.path.isdir(SERVER_DIR):
            write_text(os.path.join(SERVER_DIR, "steam_appid.txt"), os.environ.get("FLUX_GAME_APP_ID", "983870"))
    except OSError as e:
        notes.append(f"WARN steam_appid.txt: {e}")
    for line in notes:
        print(f"# {line}")
    if values is None:
        sys.exit(2)
    state = load_state()
    state["world"] = values["server_world_name"]
    write_json(STATE_FILE, state)
    prune_transfers()


COMMANDS = {
    "apply": cmd_apply, "state": cmd_state, "note": cmd_note, "status": cmd_status,
    "settings": cmd_settings, "set-settings": cmd_set_settings, "saves": cmd_saves,
    "use-world": cmd_use_world, "new-world": cmd_new_world, "delete-world": cmd_delete_world,
    "delete-save": cmd_delete_save, "load-failed": cmd_load_failed, "newer-save": cmd_newer_save, "import-save": cmd_import_save, "export-save": cmd_export_save,
    "branch": cmd_branch, "set-branch": cmd_set_branch, "wanted-branch": cmd_wanted_branch,
    "note-branches": cmd_note_branches, "restart": cmd_restart, "backups": cmd_backups,
    "restore": cmd_restore, "backup": cmd_backup, "do-restore": cmd_do_restore,
    "load-save": cmd_load_save, "do-load": cmd_do_load,
    "update-target": cmd_update_target, "update-check": cmd_update_check,
    "update-skip": cmd_update_skip, "players": cmd_players,
}


def main(argv):
    if len(argv) < 2 or argv[1] not in COMMANDS:
        print(__doc__, file=sys.stderr)
        return 64
    try:
        COMMANDS[argv[1]](argv[2:])
    except SystemExit:
        raise
    except OSError as e:  # a full, read-only or vanished volume: one JSON line the panel can show, not a traceback
        out({"ok": False, "error": f"The server's files could not be read or written ({e.strerror or type(e).__name__}). Check the free space of the app's volume."})
        return 1
    except (RecursionError, ValueError, TypeError, KeyError) as e:
        out({"ok": False, "error": f"The request could not be handled ({type(e).__name__})."})
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
