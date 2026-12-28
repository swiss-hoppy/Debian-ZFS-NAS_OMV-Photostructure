#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Step 09: S.M.A.R.T. monitoring of every disk - the OS disk and the pool disks.
# Run as root on Debian 13 / OMV 8. Safe to repeat; asks no questions and needs
# no Internet access. (2026-12_14)
#
# Why also the pool disks: ZFS and SMART watch different things. ZFS (checksums,
# scrub) finds data that already came back wrong and repairs it from the
# other disks. SMART is the drive's own report on its health: wear ("Percentage
# Used"), spare blocks left, critical warnings, media errors, temperature. It
# warns before ZFS ever sees a bad block. Two mirror SSDs bought together wear
# at the same rate; SMART is the only early warning that both near their end.
# The OS disk has no ZFS at all, so SMART is its only warning.
#
# Everything is set through OMV's own RPCs, exactly as in the web UI, so it
# shows up in Storage > S.M.A.R.T. and OMV writes /etc/smartd.conf itself:
#   Settings         enabled. Power mode "never" when every disk is an SSD
#                    (nothing spins down, so checks cost nothing). Critical
#                    temperature: the lowest "Warning Comp. Temp. Threshold" of
#                    the drives minus 5 C (70 C if a drive does not report one),
#                    set only while OMV's value is 0 (off) - a value you change
#                    in the web UI is kept. SMART_TEMP_CRIT=NN forces one.
#   Devices          "Monitored" switched on for every disk OMV lists there.
#   Scheduled tests  short self-test every Sunday 05:00 on every disk that
#                    supports self-tests; long self-test on the 15th at 05:00
#                    only on disks that are NOT in the pool (the OS disk:
#                    nothing else ever reads all of it; the monthly scrub
#                    already reads every block of the pool disks). The jobs
#                    carry the comment "nas-setup:"; jobs you created yourself
#                    for the same disk and test type are left alone.
# Installs /usr/local/sbin/nas-smart (status | check), which nas-summary and
# nas-after-update use to show each disk's health and wear.
#
#   bash 09-smart-monitoring.sh            set up / repair
#   bash 09-smart-monitoring.sh --status   show settings and every disk's health
#
# Schedule overrides (two digits): SMART_SHORT_DOW=1..7 (1 = Monday),
# SMART_SHORT_HOUR=00..23, SMART_LONG_DOM=01..28, SMART_LONG_HOUR=00..23.
# SMART_FORCE_TESTS=1 also creates the jobs for disks that report no self-test
# support (e.g. virtual disks in a test VM). smartd cannot run them there; it
# only shows the jobs in the web UI. Run again without it to remove them.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------
set -Eeuo pipefail
IFS=$'\n\t'

BIN=/usr/local/sbin/nas-smart
TAG="nas-setup:"
SHORT_DOW="${SMART_SHORT_DOW:-7}"
SHORT_HOUR="${SMART_SHORT_HOUR:-05}"
LONG_DOM="${SMART_LONG_DOM:-15}"
LONG_HOUR="${SMART_LONG_HOUR:-05}"
TEMP_CRIT="${SMART_TEMP_CRIT:-}"
FORCE_TESTS="${SMART_FORCE_TESTS:-0}"
MODE="${1:-}"

# Messages: progress, a problem that does not stop the step, stop with an error.
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

case "$MODE" in
    ""|--status) ;;
    -h|--help) awk 'NR > 2 && /^# ---/ { exit } NR > 1' "$0"; exit 0 ;;
    *) die "Unknown option '$MODE' (use --status or --help)." ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -r "${SCRIPT_DIR}/nas-conf.sh" ]] || die "nas-conf.sh is missing next to this script."
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"   # (what is on the screen: nas_task, nas_note, nas_talk)

[[ -n "$NAS_SCREEN" ]] || printf '%s\n' \
  '=================================================================' \
  ' Step 9: S.M.A.R.T. monitoring (OS disk and pool disks)          ' \
  '================================================================='

nas_task "Looking at the disks"
[[ "$EUID" -eq 0 ]] || die "Run this script as root."
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
for cmd in omv-rpc omv-confdbadm python3 smartctl lsblk systemctl readlink; do
    command -v "$cmd" >/dev/null 2>&1 ||
        die "The program '${cmd}' is missing. It comes with Debian and OpenMediaVault, so step 01 is not complete. Run it again: bash ${SCRIPT_DIR}/00-install-all.sh --rerun 01"
done
[[ "$SHORT_DOW" =~ ^[1-7]$ ]] || die "SMART_SHORT_DOW must be 1..7 (1 = Monday)."
[[ "$SHORT_HOUR" =~ ^([01][0-9]|2[0-3])$ ]] || die "SMART_SHORT_HOUR must be two digits, 00..23."
[[ "$LONG_HOUR" =~ ^([01][0-9]|2[0-3])$ ]] || die "SMART_LONG_HOUR must be two digits, 00..23."
[[ "$LONG_DOM" =~ ^(0[1-9]|1[0-9]|2[0-8])$ ]] || die "SMART_LONG_DOM must be two digits, 01..28 (so it exists in every month)."
[[ -z "$TEMP_CRIT" || "$TEMP_CRIT" =~ ^[4-9][0-9]$ ]] || die "SMART_TEMP_CRIT must be a temperature in C, 40..99."
[[ "$FORCE_TESTS" =~ ^[01]$ ]] || die "SMART_FORCE_TESTS must be 0 or 1."

[[ -r "${SCRIPT_DIR}/nas-lib.sh" ]] || die "nas-lib.sh is missing next to this script."
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-lib.sh"
# The pool: $ZFS_POOL (00 sets it), else the one in nas.conf (this step run on
# its own), else tank. Exported: nas-smart reads it too.
if [[ -z "${ZFS_POOL:-}" ]]; then
    ZFS_POOL="$(nas_conf_load 2>/dev/null && printf '%s' "$POOL_NAME")" || ZFS_POOL=""
fi
ZFS_POOL="${ZFS_POOL:-tank}"
export ZFS_POOL

# ============================ nas-smart (the tool) ============================
install_tool() {
cat > "$BIN" <<'TOOL_EOF'
#!/usr/bin/env bash
# nas-smart status | check   (installed by 09-smart-monitoring.sh)
#   status  OMV's SMART settings, and every disk's role, monitoring, health,
#           wear, spare, media errors, temperature, self-tests (read-only)
#   check   the same as lines "LEVEL<TAB>message<TAB>hint" (LEVEL = OK, INFO,
#           WARN or FAIL) for nas-after-update; exit 0 OK, 1 warnings, 2 problems
# WEAR_WARN / WEAR_FAIL (default 70 / 90) are the "Percentage Used" limits.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
[[ "$EUID" -eq 0 ]] || { echo "Run as root." >&2; exit 2; }
case "${1:-status}" in
    status|check) ;;
    *) echo "usage: nas-smart status | check" >&2; exit 2 ;;
esac
exec python3 -I - "${1:-status}" <<'PY'
import json, os, re, subprocess, sys

MODE = sys.argv[1]
POOL = os.environ.get("ZFS_POOL", "tank")
WEAR_WARN = int(os.environ.get("WEAR_WARN", "70"))
WEAR_FAIL = int(os.environ.get("WEAR_FAIL", "90"))
DOW = {"1": "Mon", "2": "Tue", "3": "Wed", "4": "Thu", "5": "Fri", "6": "Sat", "7": "Sun"}
TESTS = {"S": "short", "L": "long", "C": "conveyance", "O": "offline"}
CW_BITS = ["spare below threshold", "temperature out of range", "reliability degraded",
           "read-only mode", "volatile memory backup failed", "persistent memory read-only"]

def run(cmd):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           stdin=subprocess.DEVNULL, text=True, timeout=120)
        return p.returncode, p.stdout
    except Exception:
        return 127, ""

VIRT = run(["systemd-detect-virt", "--vm"])[1].strip()
VIRT = "" if VIRT in ("", "none") else VIRT

def jload(text):
    try:
        return json.loads(text) if text.strip() else None
    except Exception:
        return None

def as_list(d):
    if isinstance(d, list):
        return d
    if isinstance(d, dict):
        return d["data"] if isinstance(d.get("data"), list) else [d]
    return []

def truthy(v):
    return v in (True, 1, "1", "true", "yes")

def canon(p):
    return os.path.realpath(p) if p else ""

def whole_disk(dev):
    out = run(["lsblk", "-no", "PKNAME", dev])[1].split()
    return "/dev/" + out[0] if out else dev

def list_disks():
    # (Not what only looks like a disk: memory and loop devices, software
    # RAID, network block devices and ZFS volumes have no S.M.A.R.T. - the
    # same names as in nas-conf.sh's list of disks for the pool. Nor have
    # eMMC and SD cards; and the empty slots of a card reader have size 0.)
    disks = []
    for line in run(["lsblk", "-dnbpo", "NAME,TYPE,SIZE"])[1].splitlines():
        f = line.split()
        if len(f) >= 3 and f[1] == "disk" and f[2] != "0" and not re.match(
                r"/dev/(zram|loop|ram|sr|md|nbd|rbd|zd|mmcblk)", f[0]):
            disks.append(f[0])
    return disks

def pool_disks():
    s = set()
    for line in run(["zpool", "status", "-P", POOL])[1].splitlines():
        f = line.split()
        if f and f[0].startswith("/"):
            s.add(whole_disk(canon(f[0])))
    return s

def os_disk():
    src = run(["findmnt", "-no", "SOURCE", "/"])[1].strip()
    if not src:
        return ""
    for line in run(["lsblk", "-nrpso", "NAME,TYPE", src])[1].splitlines():
        f = line.split()
        if len(f) >= 2 and f[1] == "disk":
            return f[0]
    return ""

def when(x):
    hour, dom = str(x.get("hour", "*")), str(x.get("dayofmonth", "*"))
    dow, mon = str(x.get("dayofweek", "*")), str(x.get("month", "*"))
    parts = []
    if mon != "*":
        parts.append("month " + mon)
    if dom != "*":
        parts.append("day " + dom)
    if dow != "*":
        parts.append(DOW.get(dow, "weekday " + dow))
    if not parts:
        parts.append("daily")
    return " ".join(parts) + (" %s:00" % hour.zfill(2) if hour != "*" else " hourly")

def omv_state():
    st = {"enable": None, "monitored": None, "jobs": {}}
    d = jload(run(["omv-confdbadm", "read", "conf.service.smartmontools"])[1])
    if isinstance(d, dict):
        st["enable"] = truthy(d.get("enable"))
    d = jload(run(["omv-confdbadm", "read", "conf.service.smartmontools.device"])[1])
    if d is not None:
        st["monitored"] = {canon(x.get("devicefile", "")) for x in as_list(d)
                           if isinstance(x, dict) and truthy(x.get("enable"))}
    for x in as_list(jload(run(["omv-confdbadm", "read", "conf.service.smartmontools.job"])[1])):
        if isinstance(x, dict) and truthy(x.get("enable")):
            t = TESTS.get(str(x.get("type")), str(x.get("type")))
            st["jobs"].setdefault(canon(x.get("devicefile", "")), []).append("%s %s" % (t, when(x)))
    return st

def service_active():
    for unit in ("smartmontools.service", "smartd.service"):
        if run(["systemctl", "is-active", unit])[1].strip() == "active":
            return True
    return False

def num(v):
    return v if isinstance(v, int) and not isinstance(v, bool) else None

def examine(dev, role, monitored):
    # "-l devstat": a SATA drive reports its wear only in its device statistics,
    # and -a leaves those out. The option is for ATA drives; an NVMe drive
    # answers as without it.
    # (Seen on a real SATA SSD and on NVMe drives.)
    j = jload(run(["smartctl", "-j", "-a", "-l", "devstat", dev])[1]) or {}
    name = os.path.basename(dev)
    r = {"dev": dev, "name": name, "role": role, "monitored": monitored,
         "model": j.get("model_name") or j.get("model_family") or "?",
         "serial": j.get("serial_number") or "?", "health": "?", "wear": None, "spare": None,
         "spare_thr": None, "media": None, "temp": num((j.get("temperature") or {}).get("current")),
         "temp_warn": None, "last": None, "findings": []}

    def add(level, msg, hint=""):
        r["findings"].append((level, "%s (%s): %s" % (name, role, msg), hint))

    nv = j.get("nvme_smart_health_information_log")
    if "smart_status" not in j and not isinstance(nv, dict) and "ata_smart_attributes" not in j:
        if VIRT:
            add("WARN", "no SMART data could be read",
                "Virtual disk in a VM (%s): SMART exists only on the host or with disk/controller passthrough." % VIRT)
        else:
            add("WARN", "no SMART data could be read", "smartctl -a %s" % dev)
        return r
    passed = (j.get("smart_status") or {}).get("passed")
    r["health"] = "PASSED" if passed is True else ("FAILED" if passed is False else "?")
    if passed is False:
        add("FAIL", "the drive reports its overall health as FAILED",
            "Replace it soon. Details: smartctl -x %s" % dev)
    if isinstance(nv, dict):
        cw = num(nv.get("critical_warning")) or 0
        if cw:
            bits = ", ".join(t for i, t in enumerate(CW_BITS) if cw & (1 << i)) or "unknown bit"
            add("FAIL", "critical warning 0x%02x (%s)" % (cw, bits), "smartctl -x %s" % dev)
        r["wear"] = num(nv.get("percentage_used"))
        r["spare"] = num(nv.get("available_spare"))
        r["spare_thr"] = num(nv.get("available_spare_threshold"))
        r["media"] = num(nv.get("media_errors"))
        r["temp_warn"] = num((j.get("nvme_composite_temperature_threshold") or {}).get("warning"))
        tbl = (j.get("nvme_self_test_log") or {}).get("table") or []
        if tbl and isinstance(tbl[0], dict):
            res = tbl[0].get("self_test_result") or {}
            r["last"] = "%s: %s" % ((tbl[0].get("self_test_code") or {}).get("string", "?"), res.get("string", "?"))
            if res.get("value") in (5, 6, 7):
                add("FAIL", "the last self-test failed (%s)" % r["last"],
                    "smartctl -l selftest %s; plan to replace the disk" % dev)
    else:
        attrs = {a.get("id"): a for a in (j.get("ata_smart_attributes") or {}).get("table", []) if isinstance(a, dict)}
        for aid, label in ((5, "reallocated sectors"), (197, "pending sectors"), (198, "uncorrectable sectors")):
            raw = num(((attrs.get(aid) or {}).get("raw") or {}).get("value")) or 0
            if raw:
                add("WARN", "%d %s" % (raw, label), "Watch whether the number grows; if it does, replace the disk.")
        for page in (j.get("ata_device_statistics") or {}).get("pages", []) or []:
            for e in (page or {}).get("table", []) or []:
                what = str((e or {}).get("name", ""))
                if "Percentage Used" in what:
                    r["wear"] = num(e.get("value"))
                elif what == "Specified Maximum Operating Temperature" and (num(e.get("value")) or 0) >= 40:
                    r["temp_warn"] = num(e.get("value"))   # (a smaller number is no limit)
        tbl = ((j.get("ata_smart_self_test_log") or {}).get("standard") or {}).get("table") or []
        if tbl and isinstance(tbl[0], dict):
            stt = tbl[0].get("status") or {}
            r["last"] = "%s: %s" % ((tbl[0].get("type") or {}).get("string", "?"), stt.get("string", "?"))
            v = num(stt.get("value"))
            if v is not None and 3 <= (v >> 4) <= 8:
                add("FAIL", "the last self-test failed (%s)" % r["last"],
                    "smartctl -l selftest %s; plan to replace the disk" % dev)
    wear = r["wear"]
    if wear is not None:
        if wear >= WEAR_FAIL:
            add("FAIL", "worn out: %d%% of its rated endurance used" % wear,
                "Replace it now; pool disk: one disk at a time (zpool replace).")
        elif wear >= WEAR_WARN:
            add("WARN", "%d%% of its rated endurance used" % wear,
                "Plan a replacement; compare with the other disks (nas-smart status).")
    sp, thr = r["spare"], r["spare_thr"]
    if sp is not None and thr is not None and thr < sp <= thr + 10:
        add("WARN", "spare blocks down to %d%% (the drive's limit is %d%%)" % (sp, thr),
            "Plan a replacement.")
    if r["media"]:
        add("WARN", "%d media/data integrity error(s) recorded by the drive" % r["media"],
            "If the number grows, replace the disk." + (
                " ZFS repairs such blocks from the other disks (zpool status -v)." if role == "pool" else
                " Nothing repairs this disk's data: keep the setup backup current (nas-summary)."))
    t, tw = r["temp"], r["temp_warn"]
    if t is not None and tw and t >= tw:
        add("WARN", "%d C, at or above the drive's own warning limit of %d C" % (t, tw), "Check cooling and airflow.")
    return r

def fmt(v, unit=""):
    return "?" if v is None else "%s%s" % (v, unit)

st = omv_state()
pool, osd, svc = pool_disks(), os_disk(), service_active()
results = []
for d in list_disks():
    role = "pool" if d in pool else ("OS disk" if d == osd else "other")
    mon = None if st["monitored"] is None else d in st["monitored"]
    results.append(examine(d, role, mon))

lines = []
def out(level, msg, hint=""):
    lines.append((level, msg, hint))

if st["enable"] is None:
    out("INFO", "OMV's S.M.A.R.T. settings could not be read (omv-confdbadm).")
elif not st["enable"]:
    out("FAIL", "S.M.A.R.T. monitoring is switched off in OMV.",
        "bash 09-smart-monitoring.sh  (or Storage > S.M.A.R.T. > Settings > Enable)")
else:
    out("OK", "S.M.A.R.T. monitoring is enabled in OMV.")
    if svc:
        out("OK", "smartd is running.")
    else:
        out("FAIL", "smartd is not running although monitoring is enabled.",
            "systemctl status smartmontools; journalctl -u smartmontools -b")
unmon = [r["name"] for r in results if r["monitored"] is False]
if unmon:
    out("WARN", "Not monitored in OMV: %s" % " ".join(unmon),
        "bash 09-smart-monitoring.sh  (or Storage > S.M.A.R.T. > Devices > Edit > Monitored)")
elif results and st["monitored"] is not None:
    out("OK", "All %d disks are monitored." % len(results))
notest = [r["name"] for r in results if not st["jobs"].get(r["dev"])]
if notest:
    out("INFO", "No scheduled self-test for: %s" % " ".join(notest),
        "bash 09-smart-monitoring.sh adds them where the drive supports self-tests.")
for r in results:
    for f in r["findings"]:
        out(*f)
    if not any(f[0] in ("WARN", "FAIL") for f in r["findings"]):
        out("OK", "%s (%s): health %s, wear %s." % (r["name"], r["role"], r["health"], fmt(r["wear"], "%")))
pw = [(r["name"], r["wear"]) for r in results if r["role"] == "pool" and r["wear"] is not None]
if len(pw) >= 2 and max(w for _, w in pw) - min(w for _, w in pw) >= 15:
    out("INFO", "Pool disks wear unevenly: %s" % ", ".join("%s %d%%" % p for p in pw),
        "Normal for different ages; replace the most worn one first when the time comes.")

if MODE == "check":
    for level, msg, hint in lines:
        print("%s\t%s\t%s" % (level, msg, hint))
    levels = {l for l, _, _ in lines}
    sys.exit(2 if "FAIL" in levels else (1 if "WARN" in levels else 0))

print("S.M.A.R.T. monitoring (OMV: Storage > S.M.A.R.T.)")
print("    OMV setting: %s   smartd: %s" % (
    {None: "unknown", True: "enabled", False: "DISABLED"}[st["enable"]], "running" if svc else "NOT running"))
for r in results:
    print("    %-14s %-8s %s  S/N %s" % (r["dev"], r["role"], r["model"], r["serial"]))
    mon = {None: "?", True: "yes", False: "NO"}[r["monitored"]]
    spare = fmt(r["spare"], "%") + ("" if r["spare_thr"] is None else " (limit %d%%)" % r["spare_thr"])
    print("        monitored: %s   health: %s   wear: %s   spare: %s   media errors: %s   temp: %s" % (
        mon, r["health"], fmt(r["wear"], "%"), spare, fmt(r["media"]), fmt(r["temp"], " C")))
    print("        self-tests: %s   last: %s" % (", ".join(st["jobs"].get(r["dev"], [])) or "none scheduled",
                                                r["last"] or "none yet"))
if pw:
    print("    Pool disks wear: %s (they wear together: replace one at a time)" % ", ".join("%s %d%%" % p for p in pw))
bad = [(l, m, h) for l, m, h in lines if l in ("WARN", "FAIL")]
if bad:
    print("    Findings:")
    for l, m, h in bad:
        print("      [%s] %s" % (l, m))
        if h:
            print("             -> %s" % h)
else:
    print("    No findings.")
PY
TOOL_EOF
chmod 0755 "$BIN"
}

install_tool
if [[ "$MODE" == "--status" ]]; then
    exec "$BIN" status
fi

START_TS="$(date '+%Y-%m-%d %H:%M:%S')"
SMARTD_STATE="not checked"
MANUAL=()     # what is left to do in the web page: "page:", a line break, what to do there
REFUSED=0     # 1: OMV refused to switch the monitoring on. MANUAL then says what is not watched
# What nas-smart finds and a message of this step says already (a pattern; so far nothing).
SAID='^$'

# smart_payload RPC-ID < known values -> complete payload for this OMV version
smart_payload() {
    local known
    known="$(cat)"
    rpc_build "$1" <<<"$known" 2>/dev/null || pj compact <<<"$known"
}
ver_ge() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | awk 'NR == 1')" == "$2" ]]; }   # ver_ge A B: A >= B

# state_line LABEL TEXT: a line of the final message; a long text goes on below it.
state_line() {
    local label
    printf -v label '  %-17s ' "$1"
    fold -s -w 58 <<<"$2" | sed -e "1s/^/${label}/" -e "2,\$s/^/${label//?/ }/"
}

# The final message: what is set up, and what still has to be done in the web page.
# With the progress screen that list is a note: the final message may be only in the log.
report() {
    local head="[OK] Step 09 completed." look=nas_ok todo=""
    if (( ${#MANUAL[@]} > 0 )); then
        head="[!!] Step 09 finished, but some settings must be made by hand."
        look=nas_hl
        todo="The disk monitoring is not complete: OpenMediaVault did not take over every setting. Please do this in the web page of the NAS, then apply the yellow banner there:"$'\n'
        todo+="$(printf -- '- %s\n' "${MANUAL[@]}")"$'\n'"Afterwards this checks it:"$'\n'"  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 09"
        if [[ -n "$NAS_SCREEN" ]]; then nas_note "$todo"; todo=""; fi
    fi
    nas_talk end
    printf '\n%s\n' "$("$look" "$head")"
    state_line "Settings:" "$SETTINGS_STATE"
    state_line "Monitored disks:" "$DEVICES_STATE"
    state_line "Watched now:" "$SMARTD_STATE"
    state_line "Self-tests:" "$TESTS_STATE"
    [[ -z "$todo" ]] || printf '%s\n' "$todo"
    cat <<EOF
See every disk:    nas disks
Check everything:  nas check
Set it up again:   bash ${SCRIPT_DIR}/00-install-all.sh --rerun 09
EOF
}

# findings < "nas-smart status": what it found, as notes (a blank line ends a note): one for
# each disk, with what to do. Without what a message of this step says already.
findings() {
    awk -v said="$SAID" '
        /^    Findings:/ { on = 1; next }
        ! on { next }
        /^      \[/ {   # "      [FAIL] sdb (pool): worn out: ..."
            skip = ($0 ~ said)
            text = substr($0, index($0, "]") + 2)
            if (sub(/^Not monitored in OMV: /, "", text)) {   # (its hint is this step, which has just run)
                unwatched = " " text " "
                if (! skip) last = last sprintf("\nNot watched by the disk monitoring: %s. OpenMediaVault does not list it for that. If it is a USB stick, that does not matter.\n", text)
                skip = 1
            }
            # (Such a disk outside the pool mostly has no data either: that is no news.)
            if (text ~ /^[^ ]+ [(]other[)]: no SMART data/ && index(unwatched, " " substr(text, 1, index(text, " ")))) skip = 1
            if (skip) next
            end = index(text, "): ")
            if (! end) print ""
            else if (substr(text, 1, end) != disk) {
                disk = substr(text, 1, end)
                printf "\nThe disk %s needs your attention (which one it is, with its serial number: nas disks):\n", disk
            }
            print "- " $1 " " (end ? substr(text, end + 3) : text)
            next
        }
        ! skip { sub(/^ +-> /, "  "); print }
        END { printf "%s", last }'   # (what may be a USB stick: below the disks with a problem)
}

# ================================ 1. Disks ====================================
echo
echo "--- 1. Disks ---"
if ! nas_rpc_try Smart enumerateDevices '{}'; then
    log "OMV did not list its SMART devices: ${NAS_RPC_ERR:-no answer}"
    MANUAL+=("Storage > S.M.A.R.T. > Settings:"$'\n'"  switch on \"Enable\", Save."
             "Storage > S.M.A.R.T. > Devices:"$'\n'"  choose a disk, Edit, switch on \"Monitored\", Save; every disk."
             "Storage > S.M.A.R.T. > Scheduled tests:"$'\n'"  Create: a short test once a week, for every disk.")
    SETTINGS_STATE="not done (OMV refused)"; DEVICES_STATE="not done"; TESTS_STATE="not done"
    report
    exit 0
fi
mapfile -t ROWS < <(pj rows <<<"$NAS_RPC_OUT")

POOL_DISKS=""
if command -v zpool >/dev/null 2>&1; then
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        r="$(readlink -f "$p" || true)"
        pk="$(lsblk -no PKNAME "$r" 2>/dev/null | awk 'NR == 1' || true)"
        if [[ -n "$pk" ]]; then POOL_DISKS+="|/dev/${pk}|"; else POOL_DISKS+="|${r}|"; fi
    done < <(zpool status -P "$ZFS_POOL" 2>/dev/null | awk '$1 ~ /^\// { print $1 }' || true)
fi
SMART_VER="$(smartctl -V 2>/dev/null | awk 'NR == 1 { print $2 }' || true)"

DEV_FILE=(); DEV_CANON=(); DEV_INPOOL=(); DEV_SELFTEST=(); DEV_LIMIT=()
ALL_SSD=1
for row in "${ROWS[@]}"; do
    [[ -n "$row" ]] || continue
    df="$(pj get devicefile <<<"$row" 2>/dev/null || true)"
    [[ -n "$df" ]] || continue
    cdf="$(pj get canonicaldevicefile <<<"$row" 2>/dev/null || true)"
    [[ -n "$cdf" ]] || cdf="$(readlink -f "$df" || echo "$df")"
    model="$(pj get model <<<"$row" 2>/dev/null || true)"
    inpool=0; [[ "$POOL_DISKS" == *"|${cdf}|"* ]] && inpool=1
    rota="$(lsblk -dno ROTA "$cdf" 2>/dev/null | awk 'NR == 1 { print $1 }' || true)"
    [[ "$rota" == "0" ]] || ALL_SSD=0

    cap="$(smartctl -c "$cdf" 2>/dev/null || true)"
    selftest="no"
    # (At the start of the line: an ATA drive without self-tests prints
    # "No Self-test supported.")
    if grep -Eqi 'Self_Test|^[[:space:]]*Self-test supported' <<<"$cap"; then
        selftest="yes"
        # smartd runs scheduled NVMe self-tests from smartmontools 7.4 on.
        if [[ "$cdf" == /dev/nvme* ]] && ! ver_ge "${SMART_VER:-0}" "7.4"; then selftest="smartd-too-old"; fi
    elif [[ "$cdf" != /dev/nvme* ]] && ! grep -Eqi '^[[:space:]]*No Self-test supported' <<<"$cap"; then
        # SCSI/SAS (and USB bridges seen as SCSI): "smartctl -c" is ATA-only and
        # prints nothing there, so ask for the self-test log instead. (Not when
        # an ATA drive has just said no: its "SMART Self-test Log not
        # supported" would read as a log here.)
        stl="$(smartctl -l selftest "$cdf" 2>/dev/null || true)"
        if grep -Eqi 'self-test log|no self-tests have been logged' <<<"$stl" \
           && ! grep -Eqi 'does not support self.?test' <<<"$stl"; then
            selftest="yes"
        fi
    fi
    wt="$(awk '/^Warning +Comp\. Temp\. Threshold:/ && !n { print $(NF - 1); n = 1 }' <<<"$cap")"
    limit=70
    if [[ "$wt" =~ ^[0-9]+$ ]]; then
        limit=$(( wt - 5 ))
        if (( limit < 50 )); then limit=50; fi
        if (( limit > 80 )); then limit=80; fi
    fi

    DEV_FILE+=("$df"); DEV_CANON+=("$cdf"); DEV_INPOOL+=("$inpool"); DEV_SELFTEST+=("$selftest"); DEV_LIMIT+=("$limit")
    printf '    %-14s %-10s %-34s self-test: %-4s temp. limit: %s C%s\n' "$cdf" \
        "$( (( inpool == 1 )) && echo "pool disk" || echo "not pool")" "${model:-?}" \
        "$( [[ "$selftest" == "smartd-too-old" ]] && echo "no*" || echo "$selftest")" "$limit" \
        "$(if [[ "$wt" =~ ^[0-9]+$ ]]; then echo " (drive warns at ${wt} C)"; fi)"
done
if (( ${#DEV_FILE[@]} == 0 )); then
    warn "None of the disks reports its health, so the NAS cannot warn you before one fails. In a virtual machine that is normal. On a real computer this shows what is known about the disks: nas disks"
    SETTINGS_STATE="not changed (no SMART disks)"; DEVICES_STATE="none"; TESTS_STATE="none"
    report
    exit 0
fi
for s in "${DEV_SELFTEST[@]}"; do
    if [[ "$s" == "smartd-too-old" ]]; then
        echo "    * smartmontools ${SMART_VER:-?} cannot schedule NVMe self-tests (needs 7.4); those disks are monitored without tests."
        break
    fi
done
(( ${#POOL_DISKS} > 0 )) || log "Pool '${ZFS_POOL}' not found: every disk counts as 'not pool' (long self-tests for all)."

# =============================== 2. Settings ==================================
nas_task "Switching on the disk monitoring"
echo
echo "--- 2. Settings (Storage > S.M.A.R.T. > Settings) ---"
cur="$(nas_rpc Smart getSettings 2>/dev/null || true)"
if [[ -z "$cur" ]] || ! pj has enable <<<"$cur" 2>/dev/null; then
    log "Could not read OMV's SMART settings."
    MANUAL+=("Storage > S.M.A.R.T. > Settings:"$'\n'"  switch on \"Enable\", Save.")
    SETTINGS_STATE="not done (to be made by hand)"
    REFUSED=1
else
    # OMV 7/8 call the critical temperature "tempmax" (smartd -W DIFF,INFO,CRIT);
    # older releases used "tempcrit". Use whichever key this OMV returns.
    crit_key="tempmax"
    if ! pj has tempmax <<<"$cur" 2>/dev/null && pj has tempcrit <<<"$cur" 2>/dev/null; then crit_key="tempcrit"; fi
    crit_now="$(pj get "$crit_key" <<<"$cur" 2>/dev/null || echo 0)"
    crit_auto="${DEV_LIMIT[0]}"
    for l in "${DEV_LIMIT[@]}"; do if (( l < crit_auto )); then crit_auto="$l"; fi; done
    crit_note=""
    if [[ -n "$TEMP_CRIT" ]]; then crit="$TEMP_CRIT"; crit_note="(SMART_TEMP_CRIT)"
    elif [[ ! "$crit_now" =~ ^[0-9]+$ || "$crit_now" == "0" ]]; then crit="$crit_auto"; crit_note="(from the drives)"
    else crit="$crit_now"; crit_note="(kept)"; fi
    pm="$(pj get powermode <<<"$cur" 2>/dev/null || echo standby)"
    (( ALL_SSD == 1 )) && pm="never"
    known="$(pj put j:enable true "j:${crit_key}" "$crit" s:powermode "$pm" <<<"$cur")"
    payload="$(smart_payload rpc.smart.setsettings <<<"$known")"
    if [[ "$(pj get enable <<<"$cur")" == "true" && "$crit_now" == "$crit" \
          && "$(pj get powermode <<<"$cur" 2>/dev/null || true)" == "$pm" ]]; then
        SETTINGS_STATE="already enabled; power mode ${pm}, critical temperature ${crit} C ${crit_note}"
        log "Settings already as wanted."
    elif nas_rpc_try Smart setSettings "$payload"; then
        SETTINGS_STATE="enabled; power mode ${pm}, critical temperature ${crit} C ${crit_note}"
        log "SMART enabled: check interval $(pj get interval <<<"$cur" 2>/dev/null || echo '?') s, power mode ${pm}, critical temperature ${crit} C ${crit_note}."
    else
        log "OMV refused the SMART settings: ${NAS_RPC_ERR}"
        MANUAL+=("Storage > S.M.A.R.T. > Settings:"$'\n'"  switch on \"Enable\", Power mode \"${pm^}\", Critical ${crit}, Save.")
        SETTINGS_STATE="not done (OMV refused; to be made by hand)"
        REFUSED=1
    fi
fi

# =============================== 3. Devices ===================================
echo
echo "--- 3. Monitoring (Storage > S.M.A.R.T. > Devices) ---"
n_on=0; n_new=0; failed=""
for i in "${!DEV_FILE[@]}"; do
    df="${DEV_FILE[i]}"
    cur="$(nas_rpc Smart getDeviceSettings "$(pj obj s:devicefile "$df")" 2>/dev/null || true)"
    if [[ -n "$cur" ]] && pj has uuid <<<"$cur" 2>/dev/null; then
        if [[ "$(pj get enable <<<"$cur" 2>/dev/null || true)" == "true" ]]; then
            n_on=$((n_on + 1))
            continue
        fi
        known="$(pj put j:enable true s:devicefile "$df" <<<"$cur")"
    else
        known="$(pj obj s:uuid "$OMV_NEW_UUID" j:enable true s:devicefile "$df" j:tempdiff 0 j:tempmax 0)"
    fi
    payload="$(smart_payload rpc.smart.setdevicesettings <<<"$known")"
    if nas_rpc_try Smart setDeviceSettings "$payload"; then
        n_on=$((n_on + 1)); n_new=$((n_new + 1))
        log "Monitoring on: ${DEV_CANON[i]}"
    else
        log "OMV refused monitoring for ${DEV_CANON[i]}: ${NAS_RPC_ERR}"
        failed+="${DEV_CANON[i]} "
    fi
done
DEVICES_STATE="${n_on} of ${#DEV_FILE[@]} (${n_new} switched on now)"
if [[ -n "$failed" ]]; then
    DEVICES_STATE+=", NOT: ${failed}"
    MANUAL+=("Storage > S.M.A.R.T. > Devices:"$'\n'"  choose ${failed% } (one after the other),"$'\n'"  Edit, switch on \"Monitored\", Save.")
    REFUSED=1
fi

# ============================ 4. Scheduled tests ==============================
echo
echo "--- 4. Scheduled self-tests (Storage > S.M.A.R.T. > Scheduled tests) ---"
declare -A EXIST_UUID=() EXIST_OURS=() EXIST_SIG=()
jobs_json="$(omv-confdbadm read conf.service.smartmontools.job 2>/dev/null || echo '[]')"
while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    u="$(pj get uuid <<<"$row" 2>/dev/null || true)"
    jdf="$(pj get devicefile <<<"$row" 2>/dev/null || true)"
    jt="$(pj get type <<<"$row" 2>/dev/null || true)"
    jc="$(pj get comment <<<"$row" 2>/dev/null || true)"
    [[ -n "$u" && -n "$jdf" ]] || continue
    key="$(readlink -f "$jdf" || echo "$jdf")|${jt}"
    EXIST_UUID["$key"]="$u"
    EXIST_SIG["$key"]="$(python3 -I -c '
import json, sys
j = json.load(sys.stdin)
print("|".join(str(j.get(k, "")).lower() for k in ("enable", "hour", "dayofmonth", "month", "dayofweek", "comment")))' <<<"$row" 2>/dev/null || true)"
    if [[ "$jc" == "$TAG"* ]]; then EXIST_OURS["$key"]=1; else EXIST_OURS["$key"]=0; fi
done < <(pj rows <<<"$jobs_json" 2>/dev/null || true)

declare -A WANTED=()
n_set=0; n_same=0; n_kept=0; n_del=0; tfail=""
set_job() {   # set_job INDEX TYPE [COMMENT-SUFFIX]
    local i="$1" t="$2" suffix="${3:-}" key uuid comment dom dow hour known payload
    key="${DEV_CANON[i]}|${t}"
    WANTED["$key"]=1
    uuid="$OMV_NEW_UUID"
    if [[ -n "${EXIST_UUID[$key]:-}" ]]; then
        if [[ "${EXIST_OURS[$key]}" != "1" ]]; then
            n_kept=$((n_kept + 1))
            log "Keeping your own ${t} test for ${DEV_CANON[i]}."
            return 0
        fi
        uuid="${EXIST_UUID[$key]}"
    fi
    if [[ "$t" == "S" ]]; then
        comment="${TAG} weekly short self-test"; dom="*"; dow="$SHORT_DOW"; hour="$SHORT_HOUR"
    else
        comment="${TAG} monthly long self-test (disk outside the pool)"; dom="$LONG_DOM"; dow="*"; hour="$LONG_HOUR"
    fi
    comment+="$suffix"
    if [[ -n "${EXIST_SIG[$key]:-}" && "${EXIST_SIG[$key]}" == "true|${hour}|${dom}|*|${dow}|${comment,,}" ]]; then
        n_same=$((n_same + 1))
        return 0
    fi
    known="$(pj obj s:uuid "$uuid" j:enable true s:devicefile "${DEV_FILE[i]}" s:type "$t" \
        s:hour "$hour" s:dayofmonth "$dom" s:month "*" s:dayofweek "$dow" s:comment "$comment")"
    payload="$(smart_payload rpc.smart.setscheduledtest <<<"$known")"
    if nas_rpc_try Smart setScheduledTest "$payload"; then
        n_set=$((n_set + 1))
    else
        log "OMV refused the ${t} test for ${DEV_CANON[i]}: ${NAS_RPC_ERR}"
        tfail+="${DEV_CANON[i]}(${t}) "
    fi
}
n_forced=0
for i in "${!DEV_FILE[@]}"; do
    suffix=""
    case "${DEV_SELFTEST[i]}" in
        yes) ;;
        smartd-too-old) log "No scheduled tests for ${DEV_CANON[i]} (smartmontools too old for NVMe tests)."; continue ;;
        *)
            if [[ "$FORCE_TESTS" != "1" ]]; then
                log "No scheduled tests for ${DEV_CANON[i]}: the drive does not support self-tests (SMART_FORCE_TESTS=1 creates them anyway)."
                continue
            fi
            log "SMART_FORCE_TESTS=1: creating tests for ${DEV_CANON[i]} although it reports no self-test support (they will not run)."
            suffix=" [forced: drive reports no self-test support]"
            n_forced=$((n_forced + 1))
            ;;
    esac
    set_job "$i" S "$suffix"
    if [[ "${DEV_INPOOL[i]}" != "1" ]]; then set_job "$i" L "$suffix"; fi
done
# Our own jobs that are no longer wanted (disk gone, or now part of the pool).
for key in "${!EXIST_UUID[@]}"; do
    [[ "${EXIST_OURS[$key]}" == "1" && -z "${WANTED[$key]:-}" ]] || continue
    if nas_rpc_try Smart deleteScheduledTest "$(pj obj s:uuid "${EXIST_UUID[$key]}")"; then
        n_del=$((n_del + 1)); log "Removed the old test ${key}."
    else
        log "Could not remove the old test ${key}: ${NAS_RPC_ERR}"
    fi
done
SHORT_TXT="short: $(awk -v d="$SHORT_DOW" 'BEGIN { split("Mon Tue Wed Thu Fri Sat Sun", w, " "); print w[d] }') ${SHORT_HOUR}:00"
TESTS_STATE="$((n_set + n_same)) in place, ${n_set} set now (${SHORT_TXT}; long: day ${LONG_DOM} ${LONG_HOUR}:00, disks outside the pool)"
(( n_kept == 0 )) || TESTS_STATE+=", ${n_kept} of your own kept"
(( n_forced == 0 )) || TESTS_STATE+=", forced on ${n_forced} disk(s) without self-test support (will not run)"
[[ -n "$tfail" ]] || (( n_set + n_same + n_kept > 0 || FORCE_TESTS == 1 )) || TESTS_STATE+=" - no disk supports self-tests, so the list in the web UI stays empty"
(( n_del == 0 )) || TESTS_STATE+=", ${n_del} old removed"
if [[ -n "$tfail" ]]; then
    TESTS_STATE+=", NOT: ${tfail}"
    MANUAL+=("Storage > S.M.A.R.T. > Scheduled tests > Create:"$'\n'"  ${tfail% }"$'\n'"  (S = a short test once a week, L = a long test once a month)")
fi

# ================================ 5. Apply ====================================
nas_task "Starting the disk monitoring"
echo
echo "--- 5. Apply and verify ---"
nas_apply_pending || log "Not everything could be applied."
# (When OMV refused something, what follows from that is only in the log: the list of
# what is left to do is the message then, and this step checks it afterwards.)
active=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if systemctl is-active --quiet smartmontools.service 2>/dev/null ||
       systemctl is-active --quiet smartd.service 2>/dev/null; then
        active=1; break
    fi
    sleep 1
done
if (( active == 1 )); then log "smartd is running."
elif (( REFUSED )); then log "smartd is not running."
else
    warn "The disk monitoring does not run, so nobody watches the disks now."$'\n'"This starts it:  systemctl restart smartmontools"$'\n'"If it does not start, these say why:"$'\n'"  systemctl status smartmontools"$'\n'"  journalctl -u smartmontools -b"
    SAID+="|smartd is not running"
fi
CONF_DEVS="|"
if [[ -r /etc/smartd.conf ]]; then
    while IFS= read -r d; do
        CONF_DEVS+="$(readlink -f "$d" || echo "$d")|"
    done < <(awk '$1 ~ /^\// { print $1 }' /etc/smartd.conf)
fi
missing=""
for i in "${!DEV_CANON[@]}"; do
    [[ "$CONF_DEVS" == *"|${DEV_CANON[i]}|"* ]] || missing+="${DEV_CANON[i]} "
done
if [[ -z "$missing" ]]; then
    log "/etc/smartd.conf lists all ${#DEV_CANON[@]} disks."
else
    log "/etc/smartd.conf does not list: ${missing% }"
    (( REFUSED )) || warn "These disks are not watched yet: ${missing% }. In the web page of the NAS apply the yellow banner, then:"$'\n'"  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 09"
fi
if command -v journalctl >/dev/null 2>&1; then
    # What the running smartd said when it started (not only since this run:
    # smartd is not restarted when OMV's configuration did not change).
    jl=""
    for unit in smartmontools.service smartd.service; do
        inv="$(systemctl show -p InvocationID --value "$unit" 2>/dev/null || true)"
        if [[ -n "$inv" ]]; then
            jl="$(journalctl "_SYSTEMD_INVOCATION_ID=${inv}" --no-pager -o cat 2>/dev/null || true)"
            [[ -z "$jl" ]] || break
        fi
    done
    [[ -n "$jl" ]] || jl="$(journalctl -u smartmontools.service -u smartd.service --since "$START_TS" --no-pager -o cat 2>/dev/null || true)"
    mon_line="$(grep -E '^Monitoring [0-9]+ ATA' <<<"$jl" | tail -n 1 || true)"
    if [[ -n "$mon_line" ]]; then
        n_mon="$(grep -Eo '[0-9]+' <<<"$mon_line" | awk '{ s += $1 } END { print s + 0 }')"
        log "smartd: ${mon_line}"
        SMARTD_STATE="${n_mon} of ${#DEV_CANON[@]} disks"
        if (( n_mon < ${#DEV_CANON[@]} )); then
            skipped="$(grep -E 'skip device|Unable to register|not available' <<<"$jl" \
                | grep -Eo '/dev/[^ ,]+' | sort -u | while IFS= read -r d; do readlink -f "$d" || echo "$d"; done \
                | sort -u | tr '\n' ' ' || true)"
            skipped="${skipped% }"
            SMARTD_STATE+="${skipped:+, not: ${skipped}}"
            # (That these disks give no data is said with the message about them. When another
            # disk gives none, it did when the monitoring started: a problem of its own.)
            nodata="${skipped:-none}"
            nodata="${nodata//\/dev\//}"
            nodata=" (${nodata// /|}) [(].*no SMART data could be read"
            virt="$(systemd-detect-virt 2>/dev/null || true)"
            if [[ -n "$virt" && "$virt" != "none" ]]; then
                warn "This NAS runs in a virtual machine (${virt}). Virtual disks do not report their health, so ${n_mon} of ${#DEV_CANON[@]} disks are watched. That is normal here: watch the real disks on the computer that runs the virtual machine, or pass them through to it."
                SMARTD_STATE+=" (virtual disks do not report their health)"
                SAID+="|${nodata}"
            elif (( ! REFUSED )); then
                SAID+="|${nodata}"
                warn "Only ${n_mon} of ${#DEV_CANON[@]} disks can be watched${skipped:+, not: ${skipped}}. The NAS cannot warn you before such a disk fails. Often a USB case or a RAID controller hides the health of a disk: connect it directly if you can. What the monitoring says: journalctl -u smartmontools -b"
            fi
        fi
    fi
    probs="$(grep -Ei -m 5 'not supported|failed|unable|no such device|error' <<<"$jl" || true)"
    if [[ -n "$probs" ]]; then
        log "smartd reported (journalctl -u smartmontools):"
        while IFS= read -r l; do printf '         %s\n' "$l"; done <<<"$probs"
    fi
fi
(( active == 1 )) || SMARTD_STATE="none: the service that watches them (smartd) is NOT running"

nas_task "Checking the health of every disk"
health="$("$BIN" status || true)"
if [[ -n "$NAS_SCREEN" ]]; then
    # The table only into the log (the page of the final message has no room for it), and
    # what it says about a disk as a note: a failing disk must be seen.
    printf '%s\n' "$health"
    (( ! REFUSED )) || SAID+="|in OMV|smartd is not running"
    found="$(findings <<<"$health")"
    [[ -z "$found" ]] || nas_note "$found"
    [[ "$health" == *indings* ]] || warn "The health of the disks could not be read. This shows it, or what is wrong: nas disks"
    report
else
    report
    printf '\n%s\n' "$health"
fi
