#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# nas-lib.sh: helpers shared by the step scripts (2026-12_10). Sourced, never run:
#     . "$(dirname "${BASH_SOURCE[0]}")/nas-lib.sh"
# The calling script must define log, warn and die before sourcing it.
#
# Function names start with nas_ / rpc_ / pj so they cannot collide with OMV's
# own helper-functions (omv_*), which step 03 also sources.
#
#   pj CMD ...            small JSON tool (python3, which every OMV system has)
#   nas_rpc SERVICE METHOD [JSON]   omv-rpc as the admin user
#   nas_rpc_try ...       the same, quiet; OMV's error text ends up in NAS_RPC_ERR
#   nas_rpc_wait S M [T]  wait up to T seconds until that RPC answers
#   rpc_fit ID            stdin: object -> only the properties that RPC accepts
#   rpc_fit_any ID...     the same, trying several possible ids
#   rpc_build ID          stdin: known values -> complete payload for that RPC,
#                         built from OMV's own datamodel of the installed
#                         version (so plugin updates that add fields still work)
#   has_line REGEX        pipefail-safe replacement for "... | grep -q"
#   nas_apply_pending     does what the yellow "pending configuration changes"
#                         banner in the web UI does
#   need_internet         opens the NAS firewall's Internet switch if it is
#                         closed; restore_internet closes it again
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------

NAS_OMV_DATAMODELS="${NAS_OMV_DATAMODELS:-/usr/share/openmediavault/datamodels}"
NAS_OMV_DIRTY="${NAS_OMV_DIRTY:-/var/lib/openmediavault/dirtymodules.json}"
OMV_NEW_UUID="${OMV_NEW_UUID:-fa4b1c66-ef79-11e5-87a0-0002b3a176b4}"

NAS_PYJSON="$(cat <<'PY'
import glob, json, os, re, sys

def load():
    raw = sys.stdin.read()
    return json.loads(raw) if raw.strip() else None

def out(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":"), ensure_ascii=False) + "\n")

def raw(val):
    if isinstance(val, bool):
        return "true" if val else "false"
    if val is None:
        return ""
    if isinstance(val, (str, int, float)):
        return str(val)
    return json.dumps(val, separators=(",", ":"), ensure_ascii=False)

def schema(rpc_id):
    base = os.environ.get("NAS_OMV_DATAMODELS", "/usr/share/openmediavault/datamodels")
    for path in sorted(glob.glob(os.path.join(base, "rpc.*.json"))):
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except Exception:
            continue
        for model in (data if isinstance(data, list) else [data]):
            if isinstance(model, dict) and str(model.get("id", "")).lower() == rpc_id.lower():
                props = (model.get("params") or {}).get("properties")
                if isinstance(props, dict):
                    return props
    return None

def default_for(spec):
    if not isinstance(spec, dict):
        return ""
    if "default" in spec:
        return spec["default"]
    enum = spec.get("enum")
    if isinstance(enum, list) and enum:
        return enum[0]
    kind = spec.get("type", "string")
    if isinstance(kind, list):
        kind = next((k for k in kind if k != "null"), "null")
    return {"boolean": False, "integer": 0, "number": 0, "array": [],
            "object": {}, "null": None}.get(kind, "")

def fit_enum(value, spec):
    enum = spec.get("enum") if isinstance(spec, dict) else None
    if not isinstance(enum, list) or not enum or value in enum:
        return value
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        nums = sorted(x for x in enum if isinstance(x, (int, float)) and not isinstance(x, bool))
        lower = [x for x in nums if x <= value]
        if lower:
            return lower[-1]
        if nums:
            return nums[0]
    return enum[0]

def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "schema":                       # exit 0 if the RPC datamodel exists
        sys.exit(0 if schema(args[0]) is not None else 3)
    if cmd == "obj":                          # obj s:KEY STRING j:KEY JSON ...
        obj = {}
        for i in range(0, len(args) - 1, 2):
            kind, key = args[i].split(":", 1)
            obj[key] = json.loads(args[i + 1]) if kind == "j" else args[i + 1]
        out(obj)
        return
    data = load()
    if cmd == "fit":                          # keep only what the RPC accepts
        if not isinstance(data, dict):
            sys.exit(2)
        props = schema(args[0])
        out(data if props is None else {k: v for k, v in data.items() if k in props})
    elif cmd == "build":                      # every RPC property: known value or type default
        props = schema(args[0])
        if props is None:
            sys.exit(3)
        known = data if isinstance(data, dict) else {}
        out({k: (fit_enum(known[k], s) if k in known else default_for(s)) for k, s in props.items()})
    elif cmd == "get":                        # get KEY [SUBKEY ...]
        for key in args:
            if not isinstance(data, dict) or key not in data:
                sys.exit(1)
            data = data[key]
        print(raw(data))
    elif cmd == "has":                        # all keys present?
        sys.exit(0 if isinstance(data, dict) and all(k in data for k in args) else 1)
    elif cmd == "set":                        # set s:KEY STRING j:KEY JSON ... (existing keys only)
        if not isinstance(data, dict):
            sys.exit(2)
        for i in range(0, len(args) - 1, 2):
            kind, key = args[i].split(":", 1)
            if key not in data:
                sys.exit(4)
            data[key] = json.loads(args[i + 1]) if kind == "j" else args[i + 1]
        out(data)
    elif cmd == "put":                        # put s:KEY STRING j:KEY JSON ... (adds keys that are missing)
        if not isinstance(data, dict):
            sys.exit(2)
        for i in range(0, len(args) - 1, 2):
            kind, key = args[i].split(":", 1)
            data[key] = json.loads(args[i + 1]) if kind == "j" else args[i + 1]
        out(data)
    elif cmd == "carry":                      # carry OLD-JSON KEY...: copy these keys from OLD where stdin lacks them
        if not isinstance(data, dict):
            sys.exit(2)
        try:
            old = json.loads(args[0])
        except Exception:
            old = {}
        if isinstance(old, dict):
            for key in args[1:]:
                if key in old and key not in data:
                    data[key] = old[key]
        out(data)
    elif cmd == "drop":                       # remove keys
        if isinstance(data, dict):
            for key in args:
                data.pop(key, None)
        out(data)
    elif cmd == "boolkey":                    # first boolean key whose name matches REGEX
        if isinstance(data, dict):
            for key, val in data.items():
                if isinstance(val, bool) and re.search(args[0], key, re.I):
                    print(key)
                    return
        sys.exit(1)
    elif cmd == "rows":                       # list result ({"data":[...]} or [...]) -> one object per line
        rows = data.get("data", []) if isinstance(data, dict) else data
        for row in rows or []:
            out(row)
    elif cmd == "find":                       # find KEY VALUE: first row of a list result with row[KEY] == VALUE
        rows = data.get("data", []) if isinstance(data, dict) else data
        for row in rows or []:
            if isinstance(row, dict) and raw(row.get(args[0])) == args[1]:
                out(row)
                return
        sys.exit(1)
    elif cmd == "pick":                       # pick KEY...: object reduced to these keys
        if not isinstance(data, dict):
            sys.exit(2)
        out({k: data[k] for k in args if k in data})
    elif cmd == "uuids":                      # uuid of every row of a list result
        rows = data.get("data", []) if isinstance(data, dict) else data
        for row in rows or []:
            if isinstance(row, dict) and row.get("uuid"):
                print(row["uuid"])
    elif cmd == "lines":                      # array -> one item per line
        for item in (data if isinstance(data, list) else []):
            print(raw(item))
    elif cmd == "compact":
        out(data)
    else:
        sys.exit(64)

main()
PY
)"

# pj: run the JSON tool above (python3) with its command, e.g. pj set s:name x.
pj() { NAS_OMV_DATAMODELS="$NAS_OMV_DATAMODELS" python3 -I -c "$NAS_PYJSON" "$@"; }

# has_line PATTERN: reads all of stdin, then says whether an extended regular
# expression matches. Use this instead of piping into 'grep -q': grep -q stops
# reading at the first match, the writer is then killed by SIGPIPE, and with
# 'set -o pipefail' the whole test counts as failed although the text matched.
has_line() {
    local text
    text="$(cat)"
    grep -Eq -- "$1" <<<"$text"
}

nas_rpc() {   # nas_rpc SERVICE METHOD [JSON]
    local service="$1" method="$2" params="${3-}"
    [[ -n "$params" ]] || params='{}'
    omv-rpc -u admin "$service" "$method" "$params"
}

# nas_rpc_try SERVICE METHOD [JSON]: quiet variant for calls that have a manual
# fallback. Output goes to NAS_RPC_OUT; on failure OMV's own message is kept in
# NAS_RPC_ERR so the warning that follows can show WHY OMV refused.
NAS_RPC_OUT=""
NAS_RPC_ERR=""
nas_rpc_try() {
    local out
    NAS_RPC_OUT=""; NAS_RPC_ERR=""
    if out="$(nas_rpc "$@" 2>&1)"; then
        NAS_RPC_OUT="$out"
        return 0
    fi
    NAS_RPC_ERR="$(nas_omv_said "$out")"
    return 1
}
# nas_omv_said ANSWER: the message in OMV's answer to a request that it refused (its
# first 200 characters). While a step works the whole answer goes into the log.
nas_omv_said() {
    if (( ${NAS_WORKING:-0} )); then printf 'The whole answer of OMV: %s\n' "$1" >&2; fi
    tr '\n' ' ' <<<"$1" | sed -E 's/^.*"message":"(([^"\\]|\\.)*).*$/\1/; s/\\n/ /g; s/\\(.)/\1/g; s/[ .]+$//; s/^(.{200}).+/\1 .../'
}

# nas_rpc_wait SERVICE METHOD [SECONDS]: wait until an RPC answers. Installing
# a plugin restarts OMV's engine; its services are not there for a few seconds.
nas_rpc_wait() {
    local i max="${3:-60}"
    for (( i = 0; i < max; i += 2 )); do
        if nas_rpc "$1" "$2" >/dev/null 2>&1; then return 0; fi
        sleep 2
    done
    return 1
}

# Settings for an OMV call: keep only the fields RPC id $1 accepts (rpc_fit),
# or build a full object with OMV's defaults for the missing ones (rpc_build).
rpc_fit()   { pj fit "$1"; }
rpc_build() { pj build "$1"; }
# rpc_fit_any ID...: like rpc_fit with the first of several possible RPC ids that
# this OMV version knows; passes the object through unchanged if it knows none.
rpc_fit_any() {
    local id
    for id in "$@"; do
        if pj schema "$id" </dev/null; then pj fit "$id"; return; fi
    done
    pj compact
}

# Deploys everything that is waiting behind OMV's yellow banner. Never fatal:
# returns 1 if something is still pending, so callers can decide.
nas_apply_pending() {
    local mods m rc=0
    [[ -s "$NAS_OMV_DIRTY" ]] || return 0
    mods="$(pj compact < "$NAS_OMV_DIRTY" 2>/dev/null || true)"
    [[ "$mods" == \[*\] && "$mods" != "[]" ]] || return 0
    log "Applying pending OMV configuration changes: $(pj lines < "$NAS_OMV_DIRTY" | tr '\n' ' ')"
    if omv-rpc -u admin Config applyChanges "{\"modules\":${mods},\"force\":false}" >/dev/null 2>&1; then
        return 0
    fi
    # (No warning: one by one they mostly go through. If not, the last message says so.)
    log "OMV could not apply all pending changes at once; trying the modules one by one."
    while IFS= read -r m; do
        [[ -n "$m" ]] || continue
        omv-salt deploy run "$m" >/dev/null 2>&1 || { log "omv-salt deploy run ${m} failed."; rc=1; }
    done < <(pj lines < "$NAS_OMV_DIRTY")
    if (( rc != 0 )); then
        warn "Some settings of OpenMediaVault are not active yet: open the web page of the NAS and apply the yellow banner."
    fi
    return "$rc"
}

# The NAS firewall (step 04) blocks the Internet by default. need_internet opens
# it for a while when it is closed; restore_internet closes it again (only if
# need_internet opened it). Without the firewall both do nothing.
NAS_INTERNET_OPENED="${NAS_INTERNET_OPENED:-0}"
need_internet() {
    local st
    command -v nas-firewall >/dev/null 2>&1 || return 0
    st="$(nas-firewall status --brief 2>/dev/null || true)"
    [[ "$st" == *BLOCKED* ]] || return 0
    log "The NAS firewall blocks the Internet; opening it for ${1:-30} minutes..."
    if nas-firewall internet on "${1:-30}" >/dev/null 2>&1; then
        NAS_INTERNET_OPENED=1
    else
        warn "The Internet could not be opened for the downloads (the firewall of the NAS blocks it). By hand: nas internet on"
    fi
}
restore_internet() {
    if (( NAS_INTERNET_OPENED == 1 )); then
        NAS_INTERNET_OPENED=0
        # Not to be interrupted: a dropped session sends its hangup signal more
        # than once, and the next one would end nas-firewall before the Internet
        # is closed. (No script that opens the Internet has traps of its own
        # for these signals; one that gets them must set them again after this.)
        trap '' INT TERM HUP
        if nas-firewall internet off >/dev/null 2>&1; then
            log "Internet blocked again."
        else
            warn "The Internet is still open for the NAS: the setup could not close it again. Close it by hand: nas internet off   (check it with: nas internet status)"
        fi
        trap - INT TERM HUP
    fi
    return 0
}
