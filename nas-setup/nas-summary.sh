#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# nas-summary: write an overview of this NAS setup to /root/NAS-SETUP-SUMMARY.txt
# (mode 0600) and print it. Safe to run any time; it only reads the system. (2026-12_12)
# Installed as /usr/local/sbin/nas-summary by 00-install-all.sh, or manually:
#   install -m 0755 nas-summary.sh /usr/local/sbin/nas-summary
# Reads the configuration from /etc/nas-setup/nas.conf (installed by the master
# script) with /usr/local/lib/nas-setup/nas-conf.sh.
#
# It starts with the NAS at a glance, then ten sections: system and answers,
# the encryption key, pool and snapshots, services, users and shares, apps,
# firewall, disk health and admin access, file locations, a checklist.
#
# The summary does NOT contain the encryption key itself, only where it is,
# its SHA-256 fingerprint and how to restore it. Copy the summary AND the
# encrypted key backup to off-server storage.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------
set -uo pipefail
case "${1:-}" in
    "") ;;
    -h|--help) awk 'NR > 2 && /^# ---/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "Unknown option '$1' (see --help)." >&2; exit 2 ;;
esac
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

[[ "$EUID" -eq 0 ]] || { echo "Run as root." >&2; exit 1; }

# ------------------------------- Configuration --------------------------------
CONF_OK=0
for lib in "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/nas-conf.sh" /usr/local/lib/nas-setup/nas-conf.sh; do
    if [[ -r "$lib" ]]; then
        # shellcheck disable=SC1090
        . "$lib"
        NAS_CONF="${NAS_CONF:-/etc/nas-setup/nas.conf}"
        [[ -r "$NAS_CONF" ]] && nas_conf_load "$NAS_CONF" 2>/dev/null && CONF_OK=1
        break
    fi
done
if (( CONF_OK == 0 )); then
    echo "Note: no valid configuration (${NAS_CONF:-/etc/nas-setup/nas.conf}); users, datasets and access are not listed." >&2
    POOL_NAME="${ZFS_POOL:-tank}"; POOL_MOUNT="${ZFS_ROOT:-/${POOL_NAME}}"
    NAS_USERS=(); DS_NAMES=(); PHOTOSTRUCTURE="no"; DOCKER="no"; APPS_DATASET=""
fi
ZFS_POOL="$POOL_NAME"; ZFS_ROOT="$POOL_MOUNT"
export ZFS_POOL ZFS_ROOT
ZFS_KEYFILE="${ZFS_KEYFILE:-/etc/zfs/keys/${ZFS_POOL}.key}"
KEY_BACKUP="${KEY_BACKUP:-/root/zfs-key-backups/${ZFS_POOL}.key.enc}"               # encrypted
KEY_BACKUP_PLAIN="${KEY_BACKUP_PLAIN:-/root/zfs-key-backups/${ZFS_POOL}.key.bak}"   # older versions
KEY_SHEET="${KEY_SHEET:-/root/nas-key-sheet.txt.enc}"                               # encrypted
KEY_SHEET_PLAIN="${NAS_KEY_SHEET:-/root/nas-key-sheet.txt}"                         # a copy to print
OUT="${OUT:-/root/NAS-SETUP-SUMMARY.txt}"
IDS_PROP="nas-setup:ids"
ID_GROUPS=()
if (( CONF_OK )); then mapfile -t ID_GROUPS < <(nas_managed_groups); fi
ID_GROUPS+=("users")
PHOTO_DATA=""
[[ "$PHOTOSTRUCTURE" == "yes" ]] && PHOTO_DATA="${ZFS_ROOT}/${APPS_DATASET}/photostructure"

# ---------------------------------- Layout ------------------------------------
# Every section starts with its title between two full-width rules; inside it,
# sub-headings, "label   value" lines and tables. All values start in the same
# column; a long value continues on the next line.
WIDTH=78
RULE="$(printf '%*s' "$WIDTH" '' | tr ' ' '=')"
have()    { command -v "$1" >/dev/null 2>&1; }
# Is Docker running? (Only then is the docker command used: with Docker's
# socket activation, the command alone would start Docker and its containers.)
docker_up() { have docker && systemctl is-active --quiet docker.service 2>/dev/null; }
indent()  { sed 's/^/    /'; }
section() { printf '\n\n%s\n %s\n%s\n' "$RULE" "$1" "$RULE"; }
sub()     { printf '\n  %s\n' "$1"; }
# wrap WIDTH: breaks the lines of stdin at spaces so that they fit WIDTH
# (a single long word, such as a fingerprint, is never cut).
wrap() {
    awk -v w="$1" '{
        line = ""; n = split($0, word, " ")
        for (i = 1; i <= n; i++) {
            if (line != "" && length(line) + 1 + length(word[i]) > w) { print line; line = word[i] }
            else line = (line == "" ? word[i] : line " " word[i])
        }
        print line }'
}
VALUE_COL=21   # where every value starts
kv_at() {   # kv_at INDENT LABEL VALUE: "Label   value", long values wrapped; no value: "-"
    local pad=$(( VALUE_COL - $1 - 1 )) first=1 line
    [[ -n "${3//[[:space:]]/}" ]] || set -- "$1" "$2" "-"
    while IFS= read -r line; do
        if (( first )); then printf '%*s%-*s %s\n' "$1" '' "$pad" "$2" "$line"; first=0
        else printf '%*s%-*s %s\n' "$1" '' "$pad" "" "$line"; fi
    done < <(printf '%s\n' "$3" | wrap $((WIDTH - VALUE_COL)))
}
kv()  { kv_at 2 "$1" "$2"; }   # a line of a section
kvs() { kv_at 4 "$1" "$2"; }   # a line below a sub-heading
kv_lines() {   # kv_lines INDENT LABEL < lines: the label before the first line, the others aligned
    local first=1 line pad=$(( VALUE_COL - $1 - 1 ))
    while IFS= read -r line; do
        [[ -n "${line//[[:space:]]/}" ]] || continue
        if (( first )); then printf '%*s%-*s %s\n' "$1" '' "$pad" "$2" "$line"; first=0
        else printf '%*s%-*s %s\n' "$1" '' "$pad" "" "$line"; fi
    done
    (( first == 0 )) || printf '%*s%-*s %s\n' "$1" '' "$pad" "$2" "-"
}
squeeze() {   # squeeze TEXT: without spaces at the start and end, runs of spaces as one
    local t="${1#"${1%%[![:space:]]*}"}"
    printf '%s' "${t%"${t##*[![:space:]]}"}" | tr -s ' '
}
# smart_layout < "nas-smart status": every disk as label and value lines, then
# the findings - one that several disks share (a VM's virtual disks) once.
smart_layout() {
    local line dev rest role model serial vals mon="" tests last i k sep=$'\x1f'
    local re_find='^[[:space:]]+\[([A-Z]+)\][[:space:]]+(.*)$'
    local re_hint='^[[:space:]]+->[[:space:]]+(.*)$'
    local re_disk='^([a-z0-9]+ \([^)]*\)): (.*)$'
    local -a f_key=() f_disks=()
    local f_n=0 findings=0 level="" disk="" what=""
    # the finding read so far: added, or merged with an equal one of other disks
    add_finding() {
        [[ -n "$level" ]] || return 0
        k="${level}${sep}${what}${sep}${1:-}"
        for (( i = 0; i < f_n; i++ )); do
            if [[ "${f_key[i]}" == "$k" ]]; then f_disks[i]+="${disk:+, ${disk}}"; level=""; return 0; fi
        done
        f_key[f_n]="$k"; f_disks[f_n]="$disk"; f_n=$((f_n + 1)); level=""
    }
    while IFS= read -r line; do
        if (( findings )); then
            if [[ "$line" =~ $re_find ]]; then
                add_finding ""
                level="${BASH_REMATCH[1]}"; what="${BASH_REMATCH[2]}"; disk=""
                if [[ "$what" =~ $re_disk ]]; then disk="${BASH_REMATCH[1]}"; what="${BASH_REMATCH[2]}"; fi
            elif [[ "$line" =~ $re_hint ]]; then
                add_finding "${BASH_REMATCH[1]}"
            fi
            continue
        fi
        case "$line" in
            "S.M.A.R.T. monitoring"*) ;;
            "    OMV setting:"*)
                vals="$(squeeze "${line#*OMV setting:}")"
                kvs "Monitoring" "OMV setting ${vals/ smartd: /; smartd }" ;;
            "    /dev/"*)
                rest="${line#    }"
                dev="$(squeeze "${rest:0:14}")"; rest="${rest:15}"
                role="$(squeeze "${rest:0:8}")"; rest="${rest:9}"
                model="$(squeeze "${rest%  S/N *}")"; serial="$(squeeze "${rest##*  S/N }")"
                if [[ "${model:-?}${serial:-?}" == "??" ]]; then
                    kvs "$dev" "${role}: model and S/N unknown"
                else
                    kvs "$dev" "${role}: ${model:-?} (S/N ${serial:-?})"
                fi ;;
            "        monitored:"*)
                vals="$(squeeze "$line")"
                mon="${vals#monitored: }"; mon="${mon%% health:*}"
                vals="$(sed -E 's/ (wear|spare|media errors|temp): /, \1 /g' <<<"health ${vals#* health: }")"
                if [[ -z "$(sed -E 's/(health|wear|spare|media errors|temp) //g; s/[?, ]//g' <<<"$vals")" ]]; then
                    vals="no S.M.A.R.T. values readable"
                fi
                kvs "" "$vals" ;;
            "        self-tests:"*)
                tests="$(squeeze "$line")"; tests="${tests#self-tests: }"
                last="${tests##* last: }"; tests="${tests% last: *}"
                if [[ "$last" == "none yet" ]]; then last="none run yet"; else last="last test ${last}"; fi
                kvs "" "monitored ${mon:-?}; self-tests ${tests}; ${last}" ;;
            "    Pool disks wear:"*)
                kvs "Pool disks wear" "$(squeeze "${line#*Pool disks wear:}")" ;;
            "    Findings:"*) findings=1 ;;
            "    No findings."*) kvs "Findings" "none" ;;
            *) [[ -z "${line//[[:space:]]/}" ]] || kvs "" "$(squeeze "$line")" ;;
        esac
    done
    add_finding ""
    for (( i = 0; i < f_n; i++ )); do
        IFS="$sep" read -r level what k <<<"${f_key[i]}"
        kvs "$( (( i == 0 )) && echo Findings)" "[${level}] ${f_disks[i]:+${f_disks[i]}: }${what}${k:+$'\n'"-> ${k}"}"
    done
}
# notify_layout < "nas-notify status": its "Label: value" lines as label and
# value; an indented line without a label continues the value above it.
notify_layout() {
    local line label="" value="" first="Phone"
    local re_lv='^[[:space:]]*([A-Za-z][A-Za-z ]*):[[:space:]]+(.*)$'
    flush_kv() {
        [[ -n "$label$value" ]] || return 0
        kvs "${label:-$first}" "$(squeeze "$value")"
        label=""; value=""; first=""
    }
    while IFS= read -r line; do
        [[ -n "${line//[[:space:]]/}" ]] || continue
        if [[ "$line" =~ $re_lv ]]; then
            flush_kv
            label="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
            [[ "$label" == "Phone notifications" ]] && label="Phone"
        elif [[ "$line" == [[:space:]]* && -n "$label" ]]; then
            value+=" ${line}"
        else
            flush_kv
            value="$line"
        fi
    done
    flush_kv
}

sha() {  # the SHA-256 fingerprint of a file (or MISSING)
    if [[ -r "$1" ]]; then
        sha256sum "$1" | awk '{print $1}'
    else
        echo "MISSING"
    fi
}
ordinal() {   # 1 -> 1st, 2 -> 2nd, 3 -> 3rd, 4 -> 4th, 11 -> 11th, 22 -> 22nd
    local n=$((10#$1)) s="th"
    case $((n % 100)) in 11|12|13) ;; *) case $((n % 10)) in 1) s="st" ;; 2) s="nd" ;; 3) s="rd" ;; esac ;; esac
    printf '%d%s' "$n" "$s"
}
DAYS=(Sunday Monday Tuesday Wednesday Thursday Friday Saturday Sunday)
cron_words() {   # cron_words MIN HOUR DAY-OF-MONTH MONTH DAY-OF-WEEK -> "daily at 02:00"
    local m="$1" h="$2" dom="$3" mon="$4" dow="$5" t
    if [[ "$m" =~ ^[0-9]+$ && "$mon" == "*" ]]; then
        if [[ "$h" == "*" && "$dom" == "*" && "$dow" == "*" ]]; then
            printf 'hourly at :%02d' "$((10#$m))"; return 0
        fi
        if [[ "$h" =~ ^[0-9]+$ ]]; then
            t="$(printf '%02d:%02d' "$((10#$h))" "$((10#$m))")"
            if [[ "$dom" == "*" && "$dow" == "*" ]]; then printf 'daily at %s' "$t"; return 0; fi
            if [[ "$dom" == "*" && "$dow" =~ ^[0-7]$ ]]; then printf 'weekly on %s at %s' "${DAYS[dow]}" "$t"; return 0; fi
            if [[ "$dom" =~ ^[0-9]+$ && "$dow" == "*" ]]; then printf 'monthly on the %s at %s' "$(ordinal "$dom")" "$t"; return 0; fi
        fi
    fi
    printf "cron '%s %s %s %s %s'" "$m" "$h" "$dom" "$mon" "$dow"
}
svc_row() {   # svc_row UNIT DESCRIPTION: one line of the services table
    local on now
    on="$(systemctl is-enabled "${1}.service" 2>/dev/null || true)"
    now="$(systemctl is-active "${1}.service" 2>/dev/null || true)"
    if [[ -z "$on" ]]; then
        printf '    %-18s %-9s %-14s %s\n' "$1" "-" "not installed" "$2"
        return 0
    fi
    case "$on" in enabled) on="on" ;; disabled) on="off" ;; esac
    case "$now" in active) now="running" ;; inactive) now="stopped" ;; failed) now="FAILED" ;; esac
    printf '    %-18s %-9s %-14s %s\n' "$1" "$on" "$now" "$2"
}

# --------------------------- What the sections need ---------------------------
IPV4="$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR == 1 { split($4, a, "/"); print a[1] }')"
IPV4="${IPV4:-<server-ip>}"
HOST="$(hostname 2>/dev/null || echo unknown)"
# The folder of the setup's scripts, as 00-install-all.sh recorded it (for the commands).
SETUP_DIR="$(awk 'index($0, "scripts=") == 1 { v = substr($0, 9) } END { print v }' /var/lib/nas-setup/state 2>/dev/null)"
SETUP_DIR="${SETUP_DIR:-/root/nas-setup}"

# Is the OS disk encrypted (LUKS below the root filesystem)?
OS_ENCRYPTED="no"
ROOT_SRC="$(findmnt -no SOURCE / 2>/dev/null || true)"
if [[ -n "$ROOT_SRC" ]]; then
    ROOT_TYPES="$(lsblk -nrso TYPE "$ROOT_SRC" 2>/dev/null || true)"
    if [[ $'\n'"$ROOT_TYPES"$'\n' == *$'\n'crypt$'\n'* ]]; then OS_ENCRYPTED="yes"; fi
fi

# Small reader for OMV's configuration (python3 is part of every OMV system):
# the enabled Scrub Jobs of the ZFS plugin that cover the pool (tab-separated).
omv_xml() {
    [[ -r /etc/openmediavault/config.xml ]] || return 0
    python3 -I - "$ZFS_POOL" <<'PY' 2>/dev/null || true
import sys, xml.etree.ElementTree as ET
pool = sys.argv[1]
root = ET.parse("/etc/openmediavault/config.xml").getroot()
for job in root.findall("services/zfs/scrubjobs/job"):
    if (job.findtext("enable") or "0") == "1" and (job.findtext("pool") or "") in ("*", pool):
        print("\t".join(job.findtext(k) or "" for k in ("pool", "minute", "hour", "dayofmonth", "month", "dayofweek")))
PY
}

POOL_OK=0
if have zpool && zpool list -H "$ZFS_POOL" >/dev/null 2>&1; then POOL_OK=1; fi
KEY_SHA="$(sha "$ZFS_KEYFILE")"
BAK_SHA="$(sha "$KEY_BACKUP")"
# The key's backup: encrypted (64 bytes, "Salted__"); an unencrypted copy that
# an older version made should not be there.
BAK_ENC=0
if [[ "$(stat -c %s "$KEY_BACKUP" 2>/dev/null)" == "64" && "$(head -c 8 "$KEY_BACKUP" 2>/dev/null)" == "Salted__" ]]; then
    BAK_ENC=1
fi
PLAIN_THERE=0
[[ -e "$KEY_BACKUP_PLAIN" ]] && PLAIN_THERE=1
# The recovery sheet: encrypted (longer than the backup, "Salted__"); a plain
# copy to print should not stay.
SHEET_SHA="$(sha "$KEY_SHEET")"
SHEET_ENC=0
if [[ "$(stat -c %s "$KEY_SHEET" 2>/dev/null || echo 0)" -gt 64 && "$(head -c 8 "$KEY_SHEET" 2>/dev/null)" == "Salted__" ]]; then
    SHEET_ENC=1
fi
[[ -e "$KEY_SHEET_PLAIN" ]] && PLAIN_THERE=1

# The web UI: https only, https and http, or plain http (step 08).
WG=""
if have omv-rpc && have jq; then
    WG="$(omv-rpc -u admin WebGui getSettings '{}' 2>/dev/null | jq -r '"\(.enablessl) \(.forcesslonly)"' 2>/dev/null || true)"
fi
case "$WG" in
    "true "*) WEB_URL="https://${IPV4}/" ;;
    *)        WEB_URL="http://${IPV4}/" ;;
esac

# The snapshot jobs of OMV's ZFS plugin, one per line: dataset, schedule
# prefix, how many are kept, on/off and the five cron fields.
SJ_JSON=""
SJ_TSV=""
if have omv-confdbadm && have jq; then
    SJ_JSON="$(omv-confdbadm read conf.service.zfs.snapshotjob 2>/dev/null || true)"
    SJ_TSV="$(jq -r 'def f: if type == "array" then join(",") else tostring end;
        if type == "array" then . elif type == "object" then [.] else [] end
        | sort_by(.dataset, ({"hourly_": 1, "daily_": 2, "weekly_": 3, "monthly_": 4}[.prefix] // 9))
        | .[] | [.dataset, .prefix, (.retention | tostring), (if .enable then "on" else "off" end),
                 (.minute | f), (.hour | f), (.dayofmonth | f), (.month | f), (.dayofweek | f)] | @tsv' \
        <<<"${SJ_JSON:-[]}" 2>/dev/null || true)"
fi
SJ_COUNT=0
[[ -z "$SJ_TSV" ]] || SJ_COUNT="$(grep -c . <<<"$SJ_TSV")"
# The times step 07 uses; a job at another time shows its own.
declare -A STD_TIME=([hourly_]="hourly at :00" [daily_]="daily at 02:00"
                     [weekly_]="weekly on Monday at 03:00" [monthly_]="monthly on the 1st at 04:00")
declare -A SJ_TEXT=()
while IFS=$'\t' read -r ds pfx keep en m h dom mon dow; do
    [[ -n "$ds" ]] || continue
    words="$(cron_words "$m" "$h" "$dom" "$mon" "$dow")"
    item="${pfx%_} ${keep}"
    [[ "$words" == "${STD_TIME[$pfx]:-}" ]] || item+=" (${words})"
    [[ "$en" == "on" ]] || item+=" (OFF)"
    SJ_TEXT[$ds]="${SJ_TEXT[$ds]:+${SJ_TEXT[$ds]}, }${item}"
done <<<"$SJ_TSV"

# Snapshots per dataset: how many, and when the newest was taken.
declare -A SNAP_N=() SNAP_NEW=()
NEWEST_ALL=0
if (( POOL_OK )) && have zfs; then
    while IFS=$'\t' read -r ds n t; do
        [[ -n "$ds" ]] || continue
        SNAP_N[$ds]="$n"; SNAP_NEW[$ds]="$t"
        (( t > NEWEST_ALL )) && NEWEST_ALL="$t"
    done < <(zfs list -Hp -t snapshot -o name,creation -r "$ZFS_POOL" 2>/dev/null |
             awk -F'\t' '{ ds = $1; sub(/@.*/, "", ds); n[ds]++; if ($2 + 0 > t[ds] + 0) t[ds] = $2 }
                         END { for (d in n) print d "\t" n[d] "\t" t[d] }')
fi
when() {   # when EPOCH -> "2026-11-24 02:00"
    date -d "@$1" '+%F %H:%M' 2>/dev/null || echo "?"
}

# The firewall's own status (step 04) and the disks' health (step 09), once.
FW_STATUS=""
have nas-firewall && FW_STATUS="$(nas-firewall status 2>&1 || true)"
SMART_STATUS=""
have nas-smart && SMART_STATUS="$(nas-smart status 2>&1 || true)"

PS_ID=""
if docker_up; then
    PS_ID="$(docker ps -aq --filter label=com.docker.compose.service=photostructure 2>/dev/null | awk 'NR == 1')"
fi

umask 077
TMP="$(mktemp)" || {
    echo "nas-summary: could not make a temporary file (is /tmp or the disk full? df -h). No summary was written." >&2
    exit 1
}
trap 'rm -f "$TMP"' EXIT

{
printf '%s\n NAS SETUP SUMMARY%s\n%s\n' "$RULE" "${NAS_NAME:+ - ${NAS_NAME}}" "$RULE"
printf '  Made %s on host %s. A new one any time: nas-summary\n' "$(date '+%F %H:%M %Z')" "$HOST"
printf '  Keep a copy OFF the server. It holds no secrets (not the key itself).\n'

# ------------------------------------------------------------------------------
sub "At a glance"
kvs "Address" "${IPV4} - web UI ${WEB_URL}"
if (( POOL_OK )); then
    read -r p_health p_size p_free p_cap < <(zpool list -H -o health,size,free,capacity "$ZFS_POOL" 2>/dev/null)
    # (zpool counts the redundancy of raidz, too; zfs says what files can use.)
    if read -r p_used p_avail < <(zfs list -Hp -o used,available "$ZFS_POOL" 2>/dev/null); then
        p_size="$(nas_hsize $((p_used + p_avail)))"
        p_free="$(nas_hsize "$p_avail")"
    fi
    kvs "Pool" "${ZFS_POOL}: ${p_health:-?}, ${p_free:-?} free of ${p_size:-?} (${p_cap:-?} used)"
else
    kvs "Pool" "${ZFS_POOL}: NOT imported"
fi
if [[ "$KEY_SHA" == "MISSING" ]]; then
    kvs "Encryption key" "!!! the key of the disks is MISSING on this NAS: do not restart it. What to do: nas key"
elif (( PLAIN_THERE )); then
    kvs "Encryption key" "!!! unprotected copy of the key on this NAS (section 2). This replaces it with an encrypted one: nas key $( [[ -e "$KEY_BACKUP_PLAIN" ]] && echo backup || echo sheet )"
elif (( ! BAK_ENC )); then
    kvs "Encryption key" "!!! NO backup of the key on this NAS: if its system disk breaks, the data is lost. Make it now: nas key backup"
elif (( ! SHEET_ENC )); then
    kvs "Encryption key" "!!! no recovery sheet for the key. Make it: nas key sheet"
else
    kvs "Encryption key" "in place; backup and sheet (encrypted) ready to copy off"
fi
if [[ -z "$SMART_STATUS" ]]; then
    kvs "Disks" "S.M.A.R.T. not set up by this setup (step 09)"
elif [[ "$SMART_STATUS" == *"No findings."* ]]; then
    kvs "Disks" "S.M.A.R.T.: no findings"
else
    kvs "Disks" "S.M.A.R.T. has findings - see section 8"
fi
if (( SJ_COUNT > 0 )); then
    kvs "Snapshots" "${SJ_COUNT} jobs$( (( NEWEST_ALL > 0 )) && echo "; the newest snapshot: $(when "$NEWEST_ALL")")"
else
    kvs "Snapshots" "no snapshot jobs (the plan: nas snapshots)"
fi
fw_net="$(awk -F': *' '/^Internet:/ { print $2; exit }' <<<"$FW_STATUS")"
if [[ -z "$FW_STATUS" ]]; then
    kvs "Internet" "no firewall of this setup (step 04)"
elif [[ "$FW_STATUS" == *"NOT ACTIVE"* ]]; then
    kvs "Internet" "!!! the firewall is NOT active: every network reaches the NAS, and its apps reach the Internet. Switch it on:"$'\n'"systemctl restart nas-firewall"$'\n'"(if that fails, or KEEP was not typed in step 04, set it up again:)"$'\n'"bash ${SETUP_DIR}/00-install-all.sh --rerun 04"
elif [[ "$fw_net" == BLOCKED* ]]; then
    kvs "Internet" "blocked (open it for a while: nas internet on)"
else
    kvs "Internet" "${fw_net:-unknown}"
fi
case "${NOTIFY:-}" in
    android|iphone)
        phone="$( [[ "$NOTIFY" == android ]] && echo Android || echo iPhone )"
        if systemctl is-active --quiet ntfy.service >/dev/null 2>&1; then
            kvs "Phone" "${phone}: notifications running (a test: nas notify test)"
        else
            kvs "Phone" "${phone}: the ntfy server is NOT running (nas notify)"
        fi ;;
    no) kvs "Phone" "no notifications (nas notify setup)" ;;
    *)  kvs "Phone" "not set up yet (step 10: nas notify setup)" ;;
esac
if [[ "$DOCKER" == "yes" ]] && docker_up; then
    n_all="$(docker ps -aq 2>/dev/null | grep -c . || true)"
    n_up="$(docker ps -q 2>/dev/null | grep -c . || true)"
    kvs "Apps" "Docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '(not running)'): ${n_all:-0} container(s), ${n_up:-0} running"
elif [[ "$DOCKER" == "yes" ]] && have docker; then
    kvs "Apps" "Docker is not running (systemctl status docker)"
else
    kvs "Apps" "no Docker"
fi
# (The version that 00-install-all.sh has brought onto the NAS, as it recorded it.)
version="$(awk 'index($0, "version=") == 1 { v = substr($0, 9) } END { print v }' /var/lib/nas-setup/state 2>/dev/null)"
[[ -z "$version" ]] || kvs "Setup" "version ${version} (its scripts: ${SETUP_DIR})"
kvs "Anything wrong?" "nas check - it looks at everything and says what to do"

# ------------------------------------------------------------------------------
section "1. SYSTEM AND YOUR ANSWERS"
. /etc/os-release 2>/dev/null
kv "OS" "${PRETTY_NAME:-unknown}"
kv "Kernel" "$(uname -r)"
kv "OS disk" "$( [[ "$OS_ENCRYPTED" == yes ]] && echo "LUKS-encrypted" || echo "not encrypted" )"
kv "OMV" "$(dpkg-query -W -f='${Version}' openmediavault 2>/dev/null || echo 'not installed')"
kv "Time zone" "$(timedatectl show -p Timezone --value 2>/dev/null || echo unknown)"
kv "IPv4" "$(ip -4 -o addr show scope global 2>/dev/null | awk '{ printf "%s%s on %s", (NR > 1 ? ", " : ""), $4, $2 }')"
V6_IFS="$(ip -6 -o addr show 2>/dev/null | awk '$2 != "lo" { print $2 }' | sort -u | tr '\n' ' ')"
if [[ -z "$V6_IFS" ]]; then
    kv "IPv6" "off (no network interface has an IPv6 address)"
else
    kv "IPv6" "ACTIVE on ${V6_IFS% } (switch it off: step 04, ALLOW_IPV6=\"no\")"
fi
case "$WG" in
    "true true")  kv "Web UI" "https://${IPV4}/ (https only)" ;;
    "true false") kv "Web UI" "https://${IPV4}/ (http still open as well: step 08)" ;;
    *)            kv "Web UI" "http://${IPV4}/ (https:// once step 08 enabled it)" ;;
esac
kv "SSH" "ssh root@${IPV4}"
if [[ -r /var/lib/nas-setup/omv-install.sha256 ]]; then
    kv "OMV installer" "SHA-256 $(cat /var/lib/nas-setup/omv-install.sha256)"
fi
if (( CONF_OK )); then
    sub "Your answers (nas.conf)"
    kvs "File" "${NAS_CONF_FILE}"
    kvs "A copy" "${ZFS_ROOT}/.nas-setup/nas.conf (on the pool)"
    nas_conf_summary | indent
fi

# ------------------------------------------------------------------------------
section "2. ENCRYPTION KEY - the most important part of this document"
halves() { printf '%s\n%s' "${1:0:32}" "${1:32}"; }   # a fingerprint on two lines
sub "The key (the pool unlocks with it at every boot)"
if [[ -e "$ZFS_KEYFILE" ]]; then
    kvs "File" "${ZFS_KEYFILE}"$'\n'"$(stat -c '%s bytes, %A %U:%G' "$ZFS_KEYFILE")"
    kvs "Fingerprint" "$(halves "$KEY_SHA") (SHA-256)"
else
    kvs "File" "${ZFS_KEYFILE} - MISSING (see: nas key)"
fi
if (( POOL_OK )) && have zfs; then
    IFS=$'\t' read -r z_enc z_fmt z_loc z_ks z_root < <(zfs get -H -o value encryption,keyformat,keylocation,keystatus,encryptionroot "$ZFS_POOL" 2>/dev/null | paste -sd $'\t' -)
    kvs "Encryption" "${z_enc:-?}, key format ${z_fmt:-?}, encryption root ${z_root:-?}"
    if [[ "${z_loc:-}" == "file://${ZFS_KEYFILE}" ]]; then
        kvs "At boot" "unlocks itself with this file; now: ${z_ks:-?}"
    else
        kvs "At boot" "!!! the pool reads its key from ${z_loc:-?}, not from the key file of this NAS. What to do: nas key"
    fi
fi

sub "Its backup and recovery sheet - encrypted: copy them anywhere"
if (( BAK_ENC )); then
    kvs "Backup" "${KEY_BACKUP}"
    kvs "File checksum" "$(halves "$BAK_SHA")"$'\n'"(SHA-256 - every copy must have it)"
elif [[ -e "$KEY_BACKUP" ]]; then
    kvs "Backup" "${KEY_BACKUP}"$'\n'"!!! NOT an encrypted key backup - make it again: nas key backup"
else
    kvs "Backup" "${KEY_BACKUP}"$'\n'"!!! MISSING - make it: nas key backup"
fi
if (( SHEET_ENC )); then
    kvs "Sheet" "${KEY_SHEET}"$'\n'"(the key as text, its fingerprint and the way back)"
    kvs "File checksum" "$(halves "$SHEET_SHA")"
elif [[ -e "$KEY_SHEET" ]]; then
    kvs "Sheet" "${KEY_SHEET}"$'\n'"!!! NOT an encrypted recovery sheet - make it again: nas key sheet"
else
    kvs "Sheet" "${KEY_SHEET}"$'\n'"!!! MISSING - make it: nas key sheet"
fi
if (( BAK_ENC || SHEET_ENC )); then
    kvs "Open with" "your passphrase only (AES-256; PBKDF2, 1,000,000 rounds)"
    kvs "Test a copy" "nas key test FILE - asks for the passphrase"
fi
if [[ -e "$KEY_BACKUP_PLAIN" ]]; then
    kvs "!!! Unencrypted" "${KEY_BACKUP_PLAIN}"$'\n'"holds the key in plain text: nas key backup makes the encrypted files and deletes this copy"
fi
if [[ -e "$KEY_SHEET_PLAIN" ]]; then
    kvs "!!! Unencrypted" "${KEY_SHEET_PLAIN}"$'\n'"the recovery sheet in plain text: nas key sheet makes the encrypted one and deletes this copy"
fi

sub "What the encryption protects"
{
    echo "Data disks that are removed, stolen, sold or sent in for warranty are unreadable without the key."
    if [[ "$OS_ENCRYPTED" == "yes" ]]; then
        echo "The OS disk is LUKS-encrypted, so the key file on it is protected as well while the server is switched off: a stolen server cannot open the pool without the LUKS passphrase. While the server is running, the pool is unlocked."
    else
        echo "It does NOT protect a stolen complete server: the key sits on the unencrypted OS disk and the pool unlocks automatically at boot."
    fi
} | wrap $((WIDTH - 4)) | indent

sub "Copies OFF the NAS - at least two, the passphrase apart from them"
cat <<EOF
    Without the key file on the NAS, the backup and its passphrase, the data
    is lost forever. From a PC in the LAN (WinSCP works the same way):
        scp root@${IPV4}:${KEY_BACKUP} .
        scp root@${IPV4}:${KEY_SHEET} .
    At the console, to a USB stick (check the device first: lsblk):
        mount /dev/sdX1 /mnt
        cp ${KEY_BACKUP} /mnt/
        cp ${KEY_SHEET} /mnt/
        umount /mnt
    Check a copy: its SHA-256 is the file checksum above (Windows:
    certutil -hashfile FILE SHA256), and 'nas key test FILE' opens it with
    your passphrase. The sheet opens on any PC with openssl (Windows: Git
    Bash or WSL):
        openssl enc -d -aes-256-cbc -pbkdf2 -iter 1000000 -md sha256 \\
            -in nas-key-sheet.txt.enc -out nas-key-sheet.txt
    or 'nas key sheet' writes a plain copy to print. Keep the passphrase in
    a password manager or a sealed envelope, not next to the copies.
EOF

sub "RECOVERY when the OS disk dies (the data disks are fine)"
cat <<'EOF'
    1. Install Debian 13 as the first time (no desktop, SSH server, a root
       password), on the NEW system disk. Its installer ERASES the disk that
       you choose there: never choose a data disk. Safest: unplug the data
       disks, install Debian, switch the NAS off and connect them again.
       Copy the folder nas-setup (keep it with this file) to the NAS, the
       key's backup with it, and run:
           bash nas-setup/00-install-all.sh
       It runs step 01 and asks for a reboot.
    2. It finds the pool: type IMPORT (never WIPE). Step 02 --import asks
       for the key backup (the .enc file, e.g. on a USB stick) and its
       passphrase - or press Enter twice and type the key from the sheet. It
       imports, unlocks and mounts the pool and offers the configuration
       stored on the pool (nas.conf). Compare the key's fingerprint with
       the one above.
    3. Step 03 recreates the users and groups with the numeric IDs recorded
       on the pool (section 5), so the files keep their owners, and asks for
       new passwords; step 07 recreates the snapshot jobs. Data and
       snapshots stay.
    Step 02 by hand: bash 02-setup-zfs-native-crypto.sh --import
EOF

# ------------------------------------------------------------------------------
section "3. POOL, DATASETS AND SNAPSHOTS"
if (( POOL_OK )); then
    kv "Pool" "${ZFS_POOL}: ${p_health:-?}, size ${p_size:-?}, ${p_free:-?} free (${p_cap:-?} used)"
    sub "Layout (disks by persistent ID - use these names when replacing a disk)"
    zpool status -P "$ZFS_POOL" 2>/dev/null | expand -t 4 | sed '/^[[:space:]]*$/d' | indent
    sub "Datasets"
    printf '    %-16s %8s  %-10s %-11s %s\n' "Dataset" "Used" "Recordsize" "Compression" "Mounted at"
    zfs list -H -r -o name,used,recordsize,compression,mounted,mountpoint "$ZFS_POOL" 2>/dev/null |
    while IFS=$'\t' read -r name used rs comp mounted mp; do
        short="${name#"${ZFS_POOL}"/}"
        [[ "$name" == "$ZFS_POOL" ]] && short="(the pool)"
        where="$mp"
        [[ "$mounted" == "yes" ]] || where="not mounted"
        [[ "$short" == "reserved" ]] && where="- (the emergency reserve)"
        printf '    %-16s %8s  %-10s %-11s %s\n' "$short" "$used" "$rs" "$comp" "$where"
    done
    if zfs list -H -o name "${ZFS_POOL}/reserved" >/dev/null 2>&1; then
        printf '\n'
        reserve="$(zfs get -H -o value refreservation "${ZFS_POOL}/reserved" 2>/dev/null)"
        if [[ "$reserve" == "none" ]]; then
            kv "Emergency reserve" "released. Hold it back again: bash ${SETUP_DIR}/02-setup-zfs-native-crypto.sh --refresh"
        else
            kv "Emergency reserve" "${ZFS_POOL}/reserved holds ${reserve} back. If the pool is ever 100% full (nothing can be deleted then), release it: zfs set refreservation=none ${ZFS_POOL}/reserved - and when there is room again: bash ${SETUP_DIR}/02-setup-zfs-native-crypto.sh --refresh"
        fi
    else
        printf '\n'
        kv "Emergency reserve" "none (create it: bash ${SETUP_DIR}/02-setup-zfs-native-crypto.sh --refresh; it needs three times RESERVE_GB free - on a small pool set a smaller RESERVE_GB in nas.conf first)"
    fi
else
    kv "Pool" "${ZFS_POOL} is NOT imported."
fi

sub "Kernels and their ZFS module (a kernel without one cannot open the pool)"
NO_ZFS_KERNEL=0
for k in /lib/modules/*; do
    [[ -d "$k" ]] || continue
    kv_="${k##*/}"
    [[ -e "/boot/vmlinuz-${kv_}" || "$kv_" == "$(uname -r)" ]] || continue
    if [[ -n "$(find "$k" -name 'zfs.ko*' -print -quit 2>/dev/null)" ]]; then z="yes"; else z="NO"; NO_ZFS_KERNEL=1; fi
    mark=""; [[ "$kv_" == "$(uname -r)" ]] && mark="   <- running"
    printf '    %-36s ZFS module: %s%s\n' "$kv_" "$z" "$mark"
done
if (( NO_ZFS_KERNEL == 1 )); then
    cat <<'EOF'
    !!! A kernel marked NO must not be booted: the pool stays closed (Docker and
        Samba then do not start). After a kernel update check this list BEFORE
        rebooting. Remove such a kernel or make sure it is not the default
        (System > Kernel).
EOF
fi
if [[ "$(uname -r)" != *-pve ]]; then
    cat <<'EOF'
    Note: this is a Debian kernel; its ZFS module is rebuilt by DKMS at every
    kernel update. The OMV ZFS plugin recommends the Proxmox kernel (prebuilt
    module): bash 01-prepare-debian-omv.sh --proxmox-kernel
EOF
fi

sub "Snapshot jobs (Storage > zfs > Snapshot Jobs; made by step 07 from nas.conf)"
if have omv-confdbadm && have jq; then
    if (( SJ_COUNT > 0 )); then
        printf '    %-16s %s\n' "Folder" "Snapshots kept"
        listed=" "
        for ds in "${DS_NAMES[@]}"; do
            printf '    %-16s %s\n' "$ds" "${SJ_TEXT["${ZFS_POOL}/${ds}"]:-none}"
            listed+="${ZFS_POOL}/${ds} "
        done
        # Jobs on datasets that nas.conf does not list (made by hand? Read
        # line by line: such a name can hold a blank).
        while IFS= read -r d; do
            [[ -n "$d" ]] || continue
            [[ "$listed" == *" ${d} "* ]] && continue
            printf '    %-16s %s\n' "${d#"${ZFS_POOL}"/}" "${SJ_TEXT[$d]}"
        done < <(printf '%s\n' "${!SJ_TEXT[@]}" | sort)
        printf '    Times: hourly at :00, daily 02:00, weekly on Monday 03:00, monthly on the\n'
        printf '    1st 04:00 (a job at another time shows it).\n'
    else
        # A plan in which every folder has its answer, and none of them snapshots?
        no_snaps=0
        if (( CONF_OK )) && [[ -z "$(nas_snap_jobs)" ]]; then
            no_snaps=1
            for ds in "${DS_NAMES[@]}"; do [[ -n "${DS_SNAP[$ds]:-}" ]] || no_snaps=0; done
        fi
        if (( no_snaps )); then
            printf '    none: the snapshot plan has no snapshots (change it: nas snapshots)\n'
        else
            printf '    none (run 07-zfs-snapshot-jobs.sh)\n'
        fi
    fi
fi
if (( POOL_OK )) && have zfs; then
    sub "Snapshots now (Space held = what only snapshots keep on the disks)"
    printf '    %-16s %9s %11s   %s\n' "Dataset" "Snapshots" "Space held" "Newest"
    zfs list -H -r -o name,usedbysnapshots "$ZFS_POOL" 2>/dev/null | while IFS=$'\t' read -r ds us; do
        short="${ds#"${ZFS_POOL}"/}"
        [[ "$ds" == "$ZFS_POOL" ]] && short="(the pool)"
        n="${SNAP_N[$ds]:-0}"
        # The pool itself and the reserve only when they have snapshots.
        if [[ "$ds" == "$ZFS_POOL" || "$short" == "reserved" ]] && (( n == 0 )); then continue; fi
        newest="-"
        [[ -n "${SNAP_NEW[$ds]:-}" ]] && newest="$(when "${SNAP_NEW[$ds]}")"
        printf '    %-16s %9s %11s   %s\n' "$short" "$n" "$us" "$newest"
    done
    printf '\n'
    kvs "Restore" "Windows: right-click > Properties > Previous Versions. On the NAS: nas restore <file or folder>, or copy it out of ${ZFS_ROOT}/<Dataset>/.zfs/snapshot/<snapshot>/"
    if have testparm; then
        pv="$(testparm -s 2>/dev/null | grep -c 'shadow_copy2' || true)"
        kvs "Previous Versions" "$( (( ${pv:-0} > 0 )) && echo "enabled on ${pv} share(s)" || echo "not enabled (step 07)" )"
    fi
fi

# ------------------------------------------------------------------------------
section "4. BOOT AND MAINTENANCE SERVICES"
printf '    %-18s %-9s %-14s %s\n' "Service" "At boot" "Now" "What it does"
svc_row zfs-import-cache "imports the pool"
svc_row zfs-load-key     "unlocks the pool with the key file"
svc_row zfs-mount        "mounts the datasets"
svc_row nas-firewall     "the firewall (step 04)"
svc_row nas-cpu-power    "the CPU power policy (step 06)"
svc_row docker           "the apps (step 03)"
svc_row smbd             "the SMB shares"

sub "Scrub (reads all data and repairs damage; exactly one schedule)"
SCRUBS=0
while IFS=$'\t' read -r pool m h dom mon dow; do
    [[ -n "$pool" ]] || continue
    printf '    OMV Scrub Job for %s: %s   (Storage > zfs > Scrub Jobs)\n' "$pool" "$(cron_words "$m" "$h" "$dom" "$mon" "$dow")"
    SCRUBS=$((SCRUBS + 1))
done < <(omv_xml)
if systemctl is-enabled "zfs-scrub-monthly@${ZFS_POOL}.timer" >/dev/null 2>&1; then
    printf '    systemd timer zfs-scrub-monthly@%s: next run %s\n' "$ZFS_POOL" \
        "$(systemctl show -p NextElapseUSecRealtime --value "zfs-scrub-monthly@${ZFS_POOL}.timer" 2>/dev/null || echo unknown)"
    SCRUBS=$((SCRUBS + 1))
fi
DEB_SCRUB="$(grep -Es '^[^#].*zfs-linux/scrub' /etc/cron.d/zfsutils-linux 2>/dev/null || true)"
if [[ -n "$DEB_SCRUB" ]] && have zfs && \
   [[ "$(zfs get -H -o value org.debian:periodic-scrub "$ZFS_POOL" 2>/dev/null || true)" != "disable" ]]; then
    printf '    Debian cron job /etc/cron.d/zfsutils-linux (second Sunday of the month)\n'
    SCRUBS=$((SCRUBS + 1))
fi
if (( SCRUBS == 0 )); then
    printf '    !!! the disks are never checked for silent damage. Fix:\n%18s%s\n' '' \
        "bash ${SETUP_DIR}/02-setup-zfs-native-crypto.sh --refresh"
elif (( SCRUBS > 1 )); then
    printf '    More than one schedule. Fix: bash 02-setup-zfs-native-crypto.sh --refresh\n'
fi
if have zpool; then
    scanline="$(zpool status "$ZFS_POOL" 2>/dev/null | awk '/scan:/ { sub(/^[[:space:]]*scan:[[:space:]]*/, ""); print; exit }')"
    case "$scanline" in
        resilver*) kvs "Last resilver" "$scanline" ;;
        *)         kvs "Last scrub" "${scanline#scrub }" ;;
    esac
fi

sub "Pool guard (Samba and Docker start only when the datasets are mounted)"
for f in /etc/systemd/system/smbd.service.d/10-nas-pool.conf /etc/systemd/system/docker.service.d/10-nas-pool.conf; do
    [[ "$f" == *docker* && "$DOCKER" != "yes" ]] && continue
    u="${f#/etc/systemd/system/}"; u="${u%%.service.d/*}"
    printf '    %-8s %-10s %s\n' "$u" "$( [[ -e "$f" ]] && echo "in place" || echo "MISSING (run step 03)" )" "$f"
done

if have nas-cpu-power; then
    sub "CPU power policy (nas-cpu-power status)"
    nas-cpu-power status 2>&1 | indent
fi

# ------------------------------------------------------------------------------
section "5. USERS AND SMB SHARES"
if (( ${#NAS_USERS[@]} > 0 )); then
    sub "Users"
    printf '    %-14s %-12s %s\n' "User" "SMB account" "Groups"
    for u in "${NAS_USERS[@]}"; do
        if id "$u" >/dev/null 2>&1; then
            smb="no"
            pdbedit -L -u "$u" >/dev/null 2>&1 && smb="yes"
            printf '    %-14s %-12s %s\n' "$u" "$smb" "$(id -nG "$u" | sed 's/ /, /g')"
        else
            printf '    %-14s MISSING (run step 03)\n' "$u"
        fi
    done
fi

# The numbers in the files' owners: today's and those recorded on the pool.
declare -A REC=()
rec_raw="-"
have zfs && rec_raw="$(zfs get -H -o value "$IDS_PROP" "$ZFS_POOL" 2>/dev/null || echo '-')"
rec_ok=1
if [[ -n "$rec_raw" && "$rec_raw" != "-" ]]; then
    IFS='/' read -r -a rec <<<"$rec_raw"
    for e in "${rec[@]}"; do
        if [[ "$e" =~ ^([ug]):([^:]+):([0-9]+)$ ]]; then REC["${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"]="${BASH_REMATCH[3]}"
        else rec_ok=0; fi
    done
fi
sub "Numeric IDs (files store these numbers; step 03 re-uses the recorded ones)"
printf '    %-18s %-6s %-6s %s\n' "Name" "Kind" "Now" "Recorded on the pool (${IDS_PROP})"
id_row() {   # id_row KIND(u|g) NAME NOW
    local rec="${REC["${1}:${2}"]:--}" note=""
    [[ "$rec" == "-" || "$rec" == "$3" ]] || note="   !!! differs"
    printf '    %-18s %-6s %-6s %s%s\n' "$2" "$( [[ "$1" == u ]] && echo user || echo group )" "${3:--}" "$rec" "$note"
}
for u in "${NAS_USERS[@]}"; do id_row u "$u" "$(id -u "$u" 2>/dev/null)"; done
for g in "${ID_GROUPS[@]}"; do id_row g "$g" "$(getent group "$g" 2>/dev/null | cut -d: -f3)"; done
if (( rec_ok == 0 )); then
    kvs "As stored" "$rec_raw"
elif [[ "$rec_raw" == "-" || -z "$rec_raw" ]]; then
    printf '    Nothing recorded on the pool yet (step 03 records them).\n'
fi

others=""
while IFS=: read -r name _ uid _ _ _ shell; do
    [[ "$uid" =~ ^[0-9]+$ ]] && (( uid >= 1000 && uid < 60000 )) || continue
    case "$shell" in */nologin|*/false) continue ;; esac
    [[ " ${NAS_USERS[*]} admin photostructure " == *" ${name} "* ]] || others+="${name} "
done < <(getent passwd)
printf '\n'
if [[ -n "$others" ]]; then
    kv "Other logins" "${others% } (the one made while installing Debian? remove it with 05-remove-installer-user.sh)"
else
    kv "Other logins" "none - administer the NAS as root"
fi
if (( CONF_OK && ${#DS_NAMES[@]} > 0 )); then
    sub "Shared folders (access comes from owner, group and mode of each folder)"
    printf '    %-14s %-24s %-11s %s\n' "Folder" "Who may open it" "Network" "On disk (mode, owner:group)"
    for ds in "${DS_NAMES[@]}"; do
        on_disk="-"
        [[ -d "${ZFS_ROOT}/${ds}" ]] && on_disk="$(stat -c '%A %U:%G' "${ZFS_ROOT}/${ds}" 2>/dev/null || echo '?')"
        printf '    %-14s %-24s %-11s %s\n' "$ds" "$(nas_access_text "$ds")" \
            "$( [[ "${DS_SMB[$ds]}" == yes ]] && echo "SMB" || echo "not shared")" "$on_disk"
    done
fi
if have testparm; then
    sub "SMB shares (Windows: \\\\${IPV4}\\<Share>   macOS: smb://${IPV4}/<Share>)"
    testparm -s 2>/dev/null | awk '
        /^\[/ { s = $0; gsub(/[][]/, "", s); next }
        /^[[:space:]]*path = / && s != "global" { sub(/^[[:space:]]*path = /, ""); printf "    %-14s %s\n", s, $0 }'
fi

# ------------------------------------------------------------------------------
section "6. APPS (DOCKER, PHOTOSTRUCTURE)"
if [[ "$DOCKER" != "yes" ]]; then
    kv "Docker" "not part of this setup$( [[ -z "$DOCKER" ]] && echo " (step 03 has not asked yet)" || echo " (answered no in step 03)")"
else
    kv "Docker" "$( { docker_up && docker version --format '{{.Server.Version}}' 2>/dev/null; } || echo 'not running')"
    if [[ -r /usr/share/openmediavault/scripts/helper-functions ]]; then
        compose_root="$(
            # shellcheck disable=SC1091
            . /usr/share/openmediavault/scripts/helper-functions 2>/dev/null
            sf="$(omv_config_get '/config/services/compose/sharedfolderref' 2>/dev/null)"
            omv_isuuid "$sf" && omv_get_sharedfolder_path "$sf" 2>/dev/null
        )"
        kv "Compose Files" "${compose_root:-not configured} (Services > Compose)"
    fi
    if docker_up; then
        docker ps -a --format '{{.Names}}: {{.Status}} ({{.Image}})' 2>/dev/null | kv_lines 2 "Containers"
    fi
fi
if [[ "$PHOTOSTRUCTURE" == "yes" ]]; then
    sub "PhotoStructure"
    if [[ -n "$PS_ID" ]]; then
        ps_port="$(docker port "$PS_ID" 1787/tcp 2>/dev/null | awk -F: 'NR == 1 { print $NF }')"
        kvs "Address" "http://${IPV4}:${ps_port:-${PS_PORT}}/ (keep it LAN-only)"
        ps_env="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$PS_ID" 2>/dev/null)"
        if grep -qx 'PS_AUTH_MODE=none' <<<"$ps_env"; then
            kvs "Sign-in" "none: everyone in your network can open it, see all photos and manage the library (how to change that: README.md, step 03)"
        else
            kvs "Sign-in" "as chosen on its own page. If that says \"Access is paused\": README.md, step 03"
        fi
        kvs "Its tools" "videos and iPhone photos (HEIC) need tools that it offers to download; before that: nas internet on"
        kvs "Container" "$(docker ps -a --filter "id=${PS_ID}" --format '{{.Names}} ({{.Status}}), {{.Image}}' 2>/dev/null)"
        docker inspect -f '{{range .Mounts}}{{.Source}} -> {{.Destination}} ({{if .RW}}read-write{{else}}read-only{{end}}){{"\n"}}{{end}}' "$PS_ID" 2>/dev/null |
            kv_lines 4 "Folders"
        kvs "Settings" "$(grep -E '^(PUID|PGID|TZ|PS_SCAN_PATHS)=' <<<"$ps_env" | tr '\n' ' ')"
    else
        kvs "Container" "none found (start it with step 03 again: nas add - or: nas internet on, then in the web UI: Services > Compose > Files > select it > Up)"
    fi
    ps_acct="$(getent passwd photostructure 2>/dev/null | awk -F: '{ printf "photostructure (uid %s, gid %s, no login)", $3, $4 }')"
    kvs "Account" "${ps_acct:-photostructure account MISSING (run step 03)}"
    kvs "App data" "$PHOTO_DATA"
fi

# ------------------------------------------------------------------------------
section "7. FIREWALL AND INTERNET ACCESS"
if [[ -n "$FW_STATUS" ]]; then
    # nas-firewall status, in this document's layout: "Label: value" lines as
    # label and value, the packet counters as a list of their own.
    fw_counters=()
    re_kv='^([A-Za-z][A-Za-z0-9 ]*):[[:space:]]+(.*)$'
    while IFS= read -r line; do
        [[ -n "${line//[[:space:]]/}" ]] || continue
        if [[ "$line" =~ ^(Dropped|Blocked)[[:space:]].*:[[:space:]] ]]; then fw_counters+=("$line"); continue; fi
        if [[ "$line" =~ $re_kv ]]; then
            label="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
            [[ "$label" == "Containers" ]] && value="${value//  /, }"
            kv "$label" "$(squeeze "$value")"
        else
            kv "" "$(squeeze "$line")"
        fi
    done <<<"$FW_STATUS"
    if (( ${#fw_counters[@]} > 0 )); then
        sub "Blocked since the firewall started"
        for line in "${fw_counters[@]}"; do
            VALUE_COL=46 kvs "${line%%:*}" "$(squeeze "${line#*:}")"
        done
    fi
    sub "How to"
    kvs "Internet on" "nas internet on [MINUTES] (default 60; 0 = until off)"
    kvs "Internet off" "nas internet off"
    kvs "In the web UI" "System > Scheduled Tasks > \"NAS firewall: Internet ON/OFF/status\" > Run"
    kvs "Settings" "/etc/nas-firewall/nas-firewall.conf"$'\n'"then: nas-firewall reload"
    kvs "Emergency" "at the local console: nas-firewall stop"$'\n'"(it removes the rules; back on: systemctl restart nas-firewall)"
else
    printf '    Not installed (run 04-setup-firewall.sh). The NAS is reachable from any network.\n'
fi

# ------------------------------------------------------------------------------
section "8. DISK HEALTH AND ADMIN ACCESS"
printf '  Pool problems show in the login banner; all checks (disks too): nas check\n'
sub "Disks (S.M.A.R.T.; OMV: Storage > S.M.A.R.T.)"
if [[ -n "$SMART_STATUS" ]]; then
    smart_layout <<<"$SMART_STATUS"
else
    kvs "S.M.A.R.T." "$( { systemctl is-active smartmontools.service 2>/dev/null || systemctl is-active smartd.service 2>/dev/null || true; } | awk 'NR == 1') (not set up by the scripts: bash 09-smart-monitoring.sh)"
fi
sub "Problems you hear about"
kvs "ZFS daemon" "$(systemctl is-active zfs-zed.service 2>/dev/null || true) (zed watches the pool; errors: zpool status)"
if (( CONF_OK )) && [[ "${NOTIFY:-}" == "android" || "${NOTIFY:-}" == "iphone" ]] && have nas-notify; then
    # (without the topic: this summary is meant to be copied off the NAS)
    notify_layout < <(nas-notify status 2>&1 | if [[ -n "${NOTIFY_TOPIC:-}" ]]; then
        sed "s/${NOTIFY_TOPIC}/(hidden; on the NAS: nas notify status)/g"; else cat; fi)
    kvs "A new phone" "nas notify phone"
    kvs "A test message" "nas notify test"
elif (( CONF_OK )) && [[ "${NOTIFY:-}" == "no" ]]; then
    kvs "Phone" "no notifications (switch them on: nas notify setup)"
else
    kvs "Phone" "notifications not set up yet (step 10: nas notify setup)"
fi
sub "Admin access"
case "$WG" in
    "true true")  kvs "Web UI" "https only" ;;
    "true false") kvs "Web UI" "https available, http still open (step 08)" ;;
    "false "*)    kvs "Web UI" "plain HTTP - the admin password crosses the LAN unencrypted (step 08)" ;;
    *)            kvs "Web UI" "unknown" ;;
esac
admin_hash="$(getent shadow admin 2>/dev/null | cut -d: -f2 || true)"
if [[ -n "$admin_hash" && "$admin_hash" != '!'* && "$admin_hash" != '*'* ]] && have perl; then
    if [[ "$(printf '%s\n' "$admin_hash" | perl -e 'my $h = <STDIN>; chomp $h; my $c = crypt("openmediavault", $h); print((defined $c && $c eq $h) ? "default" : "ok");' 2>/dev/null)" == "default" ]]; then
        kvs "Web UI password" "!!! STILL THE DEFAULT that everybody knows. Change it:"$'\n'"bash ${SETUP_DIR}/00-install-all.sh --rerun 08"
    else
        kvs "Web UI password" "not the OMV default"
    fi
fi
if have sshd; then
    kvs "SSH" "password login $(sshd -T 2>/dev/null | awk '$1 == "passwordauthentication" { print $2 }'), root login $(sshd -T 2>/dev/null | awk '$1 == "permitrootlogin" { print $2 }')"
fi

# ------------------------------------------------------------------------------
section "9. BACKUPS, LOGS AND FILE LOCATIONS"
files() {   # files LABEL PATTERN...: every existing match, the label before the first
    local label="$1" f
    shift
    for f in "$@"; do
        [[ -e "$f" ]] || continue
        kv "$label" "$f"
        label=""
    done
}
files "Configuration"      /etc/nas-setup/nas.conf
files "  on the pool"      "${ZFS_ROOT}/.nas-setup/nas.conf"
files "OMV config backup"  /root/omv-config.xml.before-step3-*
files "APT sources backup" /etc/apt/debian.sources.bak.* /etc/apt/sources.list.d/debian.sources.bak.*
files "Compose file"       /root/photostructure-omv-import
files "Setup logs"         /var/log/nas-setup
files "Setup progress"     /var/lib/nas-setup/state
important=""
if (( CONF_OK )); then
    for ds in "${DS_NAMES[@]}"; do
        case "${DS_TYPE[$ds]}" in photos|documents|backup|database) important+="${important:+, }${ds}" ;; esac
    done
fi
sub "Backups of the data"
printf '%s\n' "There is NO backup of the data in this setup: redundancy and snapshots live on the same machine. Copy at least ${important:-the datasets you cannot replace} to another disk or machine, ideally one that is encrypted as well." |
    wrap $((WIDTH - 4)) | indent

# ------------------------------------------------------------------------------
section "10. CHECKLIST"
cat <<EOF
    [ ] The key's backup and recovery sheet (both encrypted) copied to two
        places OFF the server, and 'nas key test FILE' opens the copies with
        your passphrase. The passphrase kept apart from the copies.
    [ ] This summary, nas.conf and the folder nas-setup kept off the server
        as well: a recovery starts with that folder.
    [ ] The router always gives the NAS the address ${IPV4} (a setting
        there, such as "always assign the same address").
    [ ] Each SMB user tested: shares work, private folders only for the owner.
    [ ] 'nas check' run now and then (and after every update): it reports
        disk, pool and snapshot problems.
    [ ] S.M.A.R.T.: every disk monitored, self-tests scheduled, no findings
        (section 8; step 09). Check the pool disks' wear now and then.
    [ ] Web UI password is not the default; https enabled (section 8).
    [ ] Web UI, Network > Firewall: the page is empty (the firewall of step
        04 takes its place).
    [ ] After kernel updates: every kernel in section 3 has a ZFS module.
    [ ] A backup of the data exists outside this machine.
    [ ] Once a month: nas update. No update comes by itself, and nothing
        reminds you.
    [ ] Recovery tried once (e.g. in a virtual machine).
    [ ] Internet blocked again after updates (nas-internet status).
    [ ] Phone notifications (step 10): 'nas notify test' arrives on the phone,
        and the weekly note comes every Sunday.
EOF
if [[ "$PHOTOSTRUCTURE" == "yes" ]]; then
    cat <<'EOF'
    [ ] PhotoStructure: who may open it is as you want it (section 6).
EOF
fi

# ------------------------------------------------------------------------------
section "APPENDIX: ZFS BOOT UNIT (recreated by step 02 --import / --refresh)"
systemctl cat zfs-load-key.service 2>/dev/null | indent
true   # (the group's result is then that of a stop inside it, not of its last command)
} | cat > "$TMP"

# A summary that could not be written must not pass for a new one (the old
# file printed as "written", or an empty or cut-off one put in its place).
# cat is what writes the file: its result says whether all of the text got
# there; the group's own result says whether bash got to its end. The new file
# is written next to the summary and moved into place only when it is whole.
if [[ "${PIPESTATUS[0]}" -ne 0 || "${PIPESTATUS[1]}" -ne 0 || ! -s "$TMP" ]] ||
   ! install -m 0600 "$TMP" "${OUT}.new" || ! mv -f "${OUT}.new" "$OUT"; then
    rm -f "${OUT}.new"
    echo "nas-summary: could not write the summary to ${OUT} completely (an error message above says why; if there is none: is the disk or /tmp full? df -h). The summary that was there, if any, stays as it was. When that is put right: nas-summary" >&2
    exit 1
fi
cat "$OUT"
printf '\n[OK] Summary written to %s\n' "$OUT"
