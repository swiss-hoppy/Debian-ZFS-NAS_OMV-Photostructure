#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# nas-conf.sh: the answers given during the setup - asking, saving, reading and
# checking nas.conf (2026-12_14). Sourced, never run. It needs nothing else, so the
# installed tools (nas, nas-key, nas-notify, nas-summary, nas-after-update,
# nas-banner) use it too; 00-install-all.sh installs a copy as
# /usr/local/lib/nas-setup/nas-conf.sh.
#
# nas.conf is written by the setup itself: 00 creates it at the first run (and
# records the host name), and the steps add the answers to their questions
# (02: pool, 03: users, shared folders, apps, 07: snapshots, 10: the phone).
# Copies: /etc/nas-setup/nas.conf (for the tools) and <pool>/.nas-setup/nas.conf
# (used after an OS reinstall).
#
#   nas_conf_find               path of the configuration in use (nothing if none):
#                               $NAS_CONF, <script folder>/nas.conf, /etc/nas-setup/nas.conf
#   nas_conf_check FILE         grammar check (see below); messages on stderr
#   nas_conf_load [FILE]        check, read and validate; returns 1 with messages
#   nas_conf_require [FILE]     nas_conf_load or exit 1
#   nas_conf_save               write the current settings to the file in use
#                               and its copies (checked first)
#   nas_ask_pool / nas_ask_users / nas_ask_folders / nas_ask_apps /
#   nas_ask_snapshots / nas_ask_notify   the questions of steps 02, 03, 07, 10
#   nas_ensure_datasets         create the datasets the pool does not have yet
#   nas_apt_get ARGS...         apt-get that waits while another program (apt's
#                               daily timer, OMV, an update) uses the package
#                               system, instead of failing on its lock
#   nas_apt_wait                only the waiting (before omv-upgrade, installers)
#   nas_apt_complete            completes an installation that was cut off
#   nas_apt_incomplete          is there one?
#   nas_task / nas_talk / nas_note   the progress screen: what a script does goes
#                               into the log, what it asks is visible (see "Work
#                               and conversation" below)
#   nas_ask_passphrase / nas_key_encrypt / nas_key_decrypt / nas_key_matches /
#   nas_key_paper_lines ...     the encrypted backup of the pool's key (step 02,
#                               nas-key, 00; see "Key backup" below)
#   nas_release_require / nas_release_load / nas_release_omv_ok   the Debian
#                               and OMV release, from release-<id>.conf (00, 03,
#                               04, nas-after-update; see "Release" below)
#
# Not decided yet (the step that asks has not run): NAS_USERS and NAS_DATASETS
# empty, DOCKER, PHOTOSTRUCTURE and NOTIFY "", a dataset's snapshots field "".
# NAS_HOSTNAME "": no host name recorded yet (a file older than 2026-12_06).
#
# nas.conf is plain bash, but only this subset is accepted, so reading it can
# never run a command:   KEY="value"     KEY=(     "value"     )     # comment
# (list items one or more per line; a whole list on one line: KEY=( "a" "b" )).
# Only the settings below are allowed as KEY (so PATH, IFS, ... cannot be set),
# and values must not contain  "  $  `  or a backslash. Windows line endings
# and a UTF-8 byte order mark (files edited with Notepad) are tolerated.
# The file is checked, read and tested byte by byte (LC_ALL=C), so the result
# is the same in every language a session is set to: there [a-z] would also
# match an umlaut, and [0-9] the digits of other scripts.
#
# After loading:
#   NAS_NAME NAS_HOSTNAME POOL_NAME POOL_MOUNT POOL_LAYOUT RESERVE_GB DOCKER
#   APPS_DATASET PHOTOSTRUCTURE PHOTOS_DATASET PS_PORT LAN_V4 NOTIFY NOTIFY_TOPIC
#   NAS_CONF_FILE
#   ZFS_POOL / ZFS_ROOT        the same as POOL_NAME / POOL_MOUNT (older names)
#   NAS_USERS[]                user names, in config order
#   DS_NAMES[]                 dataset names, in config order
#   DS_TYPE[ds] DS_RS[ds] DS_ACCESS[ds] DS_SMB[ds] DS_SNAP[ds] DS_PROPS[ds]
#
# Access model (enforced by owner, group and mode of each dataset root):
#   all          every NAS user          root:sambashare      2775
#   private:U    only user U             U:U-private          2770
#   users:A,B    only the users listed   root:share-<name>    2770
#   none         nobody over SMB         root:root            0755
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------

NAS_CONF_VERSION_SUPPORTED=1
NAS_CONF_SYSTEM="${NAS_CONF_SYSTEM:-/etc/nas-setup/nas.conf}"
NAS_CONF_KEYS=" NAS_CONF_VERSION NAS_NAME POOL_NAME POOL_MOUNT POOL_LAYOUT RESERVE_GB NAS_USERS NAS_DATASETS
    DOCKER APPS_DATASET PHOTOSTRUCTURE PHOTOS_DATASET PS_PORT LAN_V4 NOTIFY NOTIFY_TOPIC NAS_HOSTNAME "

# type | recordsize | snapshot profile | extra ZFS properties | description
NAS_TYPES=(
    "video|1M|media||Video / movies (large files, streamed)"
    "photos|1M|photos||Photos (large files, rarely changed)"
    "music|1M|archive||Music / audio"
    "documents|128K|personal||Documents / personal folder (mixed sizes)"
    "downloads|128K|none||Downloads / scratch space"
    "backup|1M|archive|compression=zstd|Backups / archives (written once)"
    "apps|128K|apps||App data for Docker containers"
    "database|16K|apps||Database files (PostgreSQL, MariaDB, ...)"
    "vm|64K|apps||Virtual machine disk images"
    "other|128K|none||Other (general purpose)"
)

# profile | schedules (schedule=keep) | description
NAS_SNAP_PROFILES=(
    "personal|hourly=24,daily=31,monthly=12|hourly, daily, monthly - reaches back 1 year"
    "photos|daily=31,weekly=8,monthly=12|daily, weekly, monthly - reaches back 1 year"
    "archive|weekly=8,monthly=12|weekly, monthly - reaches back 1 year"
    "media|daily=14,weekly=8|daily, weekly - reaches back 2 months"
    "apps|daily=14,weekly=4|daily, weekly - reaches back 1 month"
    "none||no snapshots"
)

# Names that must not become NAS users (system and OMV accounts, groups used here).
NAS_RESERVED_USERS=" root admin daemon bin sys sync games man lp mail news uucp proxy www-data backup
    list irc gnats nobody _apt messagebus sshd systemd-network systemd-resolve systemd-timesync
    systemd-journal polkitd avahi ntp ntpsec postfix statd openmediavault-webgui openmediavault-notify
    openmediavault photostructure docker users sambashare staff ssh _ssh "

nas_type_field() {   # nas_type_field TYPE FIELD(1=recordsize 2=snap 3=props 4=description)
    local t
    for t in "${NAS_TYPES[@]}"; do
        if [[ "${t%%|*}" == "$1" ]]; then
            local -a f
            IFS='|' read -r -a f <<<"$t"
            printf '%s' "${f[$2]:-}"
            return 0
        fi
    done
    return 1
}

nas_snap_profile() {   # nas_snap_profile PROFILE -> "daily=14,weekly=8" (empty for none)
    local p
    for p in "${NAS_SNAP_PROFILES[@]}"; do
        if [[ "${p%%|*}" == "$1" ]]; then
            p="${p#*|}"; printf '%s' "${p%%|*}"
            return 0
        fi
    done
    return 1
}

# Print the path of the nas.conf to use (nothing if there is none yet):
# $NAS_CONF if set, else the one next to the scripts, else /etc/nas-setup/nas.conf.
nas_conf_find() {
    local here
    if [[ -n "${NAS_CONF:-}" ]]; then
        printf '%s\n' "$NAS_CONF"
        return 0
    fi
    here="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
    if [[ -f "${here}/nas.conf" ]]; then
        printf '%s\n' "${here}/nas.conf"
        return 0
    fi
    if [[ -f "$NAS_CONF_SYSTEM" ]]; then
        printf '%s\n' "$NAS_CONF_SYSTEM"
        return 0
    fi
    return 0
}

nas_conf_check() {   # nas_conf_check FILE
    local f="$1" line n=0 bad=0 in_array=0
    local LC_ALL=C   # byte by byte, the same in every language (see the top)
    # Blanks as bash sees them between words: space and tab only (not CR, VT or
    # FF). A comment after a value needs a blank before its "#": for bash a "#"
    # right after a quote or a bracket belongs to the word, and what follows it
    # would run as a command.
    local b=$'[ \t]'
    local tail="(${b}+#.*)?${b}*\$"
    local re_comment="^${b}*(#.*)?\$"
    local re_scalar='^[A-Z][A-Z0-9_]*="[^"$`\\]*"'"$tail"
    local re_open='^[A-Z][A-Z0-9_]*=\('"$tail"
    local re_item='^('"$b"'*"[^"$`\\]*")+'"$tail"
    local re_close='^('"$b"'*"[^"$`\\]*")*'"$b"'*\)'"$tail"
    # A whole list on one line: KEY=() or KEY=( "a" "b" )
    local re_list='^[A-Z][A-Z0-9_]*=\(('"$b"'*"[^"$`\\]*")*'"$b"'*\)'"$tail"
    local key
    [[ -r "$f" ]] || { _nas_err "cannot read ${f}"; return 1; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        (( n == 1 )) && line="${line#$'\xEF\xBB\xBF'}"
        if [[ "$line" =~ $re_comment ]]; then continue; fi
        if (( in_array )); then
            if [[ "$line" =~ $re_item ]]; then continue; fi
            if [[ "$line" =~ $re_close ]]; then in_array=0; continue; fi
        fi
        if [[ "$line" =~ $re_scalar || "$line" =~ $re_open || "$line" =~ $re_list ]]; then
            if (( in_array )); then   # (the next setting begins: the list above it, ${key}, has no end)
                _nas_err "a line with only ) is missing before line ${n}: the end of the list ${key}"
                bad=1; in_array=0
            fi
            key="${line%%=*}"
            if [[ "$NAS_CONF_KEYS" != *[[:space:]]"${key}"[[:space:]]* ]]; then
                _nas_err "line ${n}: unknown setting '${key}'"
                bad=1
                continue
            fi
            [[ "$line" =~ $re_open ]] && in_array=1
            continue
        fi
        _nas_err "line ${n} is not understood: ${line}"
        bad=1
    done < "$f"
    (( in_array == 0 )) || { _nas_err "a list ( ... ) is not closed"; bad=1; }
    return "$bad"
}

# Report one problem found in nas.conf (and count it).
NAS_CONF_ERRORS=0
NAS_CONF_PROBLEMS=""
_nas_err() {
    echo "nas.conf: $*" >&2
    NAS_CONF_PROBLEMS+="${NAS_CONF_PROBLEMS:+; }$*"   # (for nas_conf_require)
    NAS_CONF_ERRORS=$((NAS_CONF_ERRORS + 1))
}
# Is the first argument one of the others?  Usage: if _nas_in "$x" a b c; then ...
_nas_in() {
    local x n="$1"
    shift
    for x in "$@"; do
        [[ "$x" == "$n" ]] && return 0
    done
    return 1
}
nas_system_dir() {   # nas_system_dir PATH -> 0 if PATH is a folder of the system (no place for the pool)
    _nas_in "$1" /bin /boot /dev /etc /home /lib /lib64 /media /mnt /opt \
                 /proc /root /run /sbin /srv /sys /tmp /usr /var
}

nas_valid_cidr_list() {   # "192.168.1.0/24, 10.8.0.0/24": prefix /8../32, host bits zero (nas.conf, step 04's question)
    local LC_ALL=C   # a digit is 0-9 in every language
    local -          # the next line holds inside this function only
    set -f           # the list is split at its commas; a * in it matches no file name
    local v="${1// /}" net o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])' a b c d n m bits
    [[ -n "$v" ]] || return 1
    local IFS=','
    for net in $v; do
        [[ "$net" =~ ^${o}\.${o}\.${o}\.${o}/([89]|[12][0-9]|3[0-2])$ ]] || return 1
        IFS=. read -r a b c d <<<"${net%/*}"
        bits="${net#*/}"
        n=$(( (a << 24) | (b << 16) | (c << 8) | d ))
        m=$(( (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
        (( (n & ~m & 0xFFFFFFFF) == 0 )) || return 1
    done
}

nas_valid_props() {   # "prop=value,prop=value"
    local p k v
    [[ -z "$1" ]] && return 0
    local IFS=','
    for p in $1; do
        [[ "$p" == *=* ]] || return 1
        k="${p%%=*}"; v="${p#*=}"
        [[ "$k" =~ ^[a-z][a-z0-9_:.]*$ && "$v" =~ ^[A-Za-z0-9_.:+-]+$ ]] || return 1
        case "$k" in encryption|keyformat|keylocation|mountpoint|canmount|recordsize) return 1 ;; esac
    done
}

nas_snap_spec() {   # nas_snap_spec SNAPFIELD -> "daily=14,weekly=8"; 1 if invalid
    local LC_ALL=C   # a digit is 0-9 in every language
    local s="$1" e sched keep seen=" "
    if nas_snap_profile "$s" >/dev/null; then nas_snap_profile "$s"; return 0; fi
    [[ -n "$s" ]] || return 1
    local IFS=','
    for e in $s; do
        sched="${e%%=*}"   # the part before "=" (daily)
        keep="${e#*=}"     # the part after "=" (7)
        [[ "$e" == *=* && "$sched" =~ ^(hourly|daily|weekly|monthly)$ && \
           "$keep" =~ ^[1-9][0-9]{0,2}$ ]] || return 1
        [[ "$seen" != *" ${sched} "* ]] || return 1
        seen+="${sched} "
    done
    printf '%s' "$s"
}

# Read nas.conf (the given file, or the one nas_conf_find finds): check it,
# load its settings and the values derived from them (DS_NAMES, DS_TYPE, ...),
# and print every problem. Returns 1 if there is a problem.
nas_conf_load() {
    local f="${1:-$(nas_conf_find)}" e u ds t rs acc smb snap props list x
    local -a parts=() lst=()
    # The check, the reading and the tests of the values: byte by byte, the
    # same in every language (see the top). Never one of them without the others.
    local LC_ALL=C
    NAS_CONF_ERRORS=0
    NAS_CONF_PROBLEMS=""
    if [[ -z "$f" ]]; then
        echo "nas.conf: no configuration found (00-install-all.sh creates it)" >&2
        return 1
    fi
    nas_conf_check "$f" || return 1
    NAS_CONF_VERSION=""; NAS_NAME=""; POOL_NAME=""; POOL_MOUNT=""; POOL_LAYOUT=""; RESERVE_GB=""
    DOCKER=""; APPS_DATASET=""; PHOTOSTRUCTURE=""; PHOTOS_DATASET=""; PS_PORT=""; LAN_V4=""
    NOTIFY=""; NOTIFY_TOPIC=""; NAS_HOSTNAME=""
    NAS_USERS=(); NAS_DATASETS=()
    # The file passed the check above; read it without Windows line endings / BOM.
    local content
    content="$(<"$f")"
    content="${content#$'\xEF\xBB\xBF'}"
    content="${content//$'\r'/}"
    # shellcheck disable=SC1090
    . <(printf '%s\n' "$content")
    NAS_CONF_FILE="$f"
    POOL_NAME="${POOL_NAME:-tank}"
    POOL_MOUNT="${POOL_MOUNT:-/${POOL_NAME}}"
    POOL_LAYOUT="${POOL_LAYOUT:-mirror}"
    RESERVE_GB="${RESERVE_GB:-10}"
    # DOCKER / PHOTOSTRUCTURE "" = not asked yet (step 03 asks); treated as "no".
    PS_PORT="${PS_PORT:-1787}"

    [[ "${NAS_CONF_VERSION:-1}" == "$NAS_CONF_VERSION_SUPPORTED" ]] || \
        _nas_err "NAS_CONF_VERSION=${NAS_CONF_VERSION} is not supported by these scripts (expected ${NAS_CONF_VERSION_SUPPORTED})."
    # A letter with an accent or an umlaut counts as a letter here: until
    # 2026-12_06 a session in German or French accepted such a name, and that
    # file still loads. In UTF-8 the letter is a byte C3..C9 and a byte 80..BF.
    # The banner leaves it out; a new name is asked for with a-z (nas_ask_name).
    x="${NAS_NAME//[$'\xC3'-$'\xC9'][$'\x80'-$'\xBF']/x}"
    [[ "$x" =~ ^[A-Za-z0-9][A-Za-z0-9\ .-]{0,15}$ || -z "$NAS_NAME" ]] || \
        _nas_err "NAS_NAME '${NAS_NAME}': the name in the welcome banner - letters, digits, space, . and - (at most 16 characters)."
    # (empty: not recorded yet - a file older than 2026-12_06; 00 records it)
    [[ -z "$NAS_HOSTNAME" || "$NAS_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || \
        _nas_err "NAS_HOSTNAME '${NAS_HOSTNAME}': the host name - lower-case letters, digits and - (not at the start or the end), at most 63 characters."
    if [[ ! "$POOL_NAME" =~ ^[a-z][a-z0-9_-]{0,30}$ ]] ||
       _nas_in "$POOL_NAME" mirror raidz raidz1 raidz2 raidz3 spare log cache draid; then
        _nas_err "POOL_NAME '${POOL_NAME}': use lower-case letters, digits, - and _ (not mirror, raidz, spare, log ...)."
    fi
    # (No "//", "." or ".." in it: //etc, /etc/. and /tank/../etc are /etc too.
    # A folder below a system folder, such as /var/lib, is not refused here:
    # zpool create refuses a mount folder that exists and is not empty
    # (measured with OpenZFS 2.4), so step 02 cannot mount a new pool over it.)
    if [[ ! "$POOL_MOUNT" =~ ^/[A-Za-z0-9._/-]+$ || "$POOL_MOUNT" == */ ]] || \
       [[ "${POOL_MOUNT}/" == *//* || "${POOL_MOUNT}/" == */./* || "${POOL_MOUNT}/" == */../* ]] || \
       nas_system_dir "$POOL_MOUNT"; then
        _nas_err "POOL_MOUNT '${POOL_MOUNT}' must be an absolute path of its own, e.g. /${POOL_NAME} (not a system folder; no //, . or .. in it, no / at the end)."
    fi
    _nas_in "$POOL_LAYOUT" mirror raidz1 raidz2 raidz3 single ||
        _nas_err "POOL_LAYOUT must be mirror, raidz1, raidz2, raidz3 or single."
    if [[ "$RESERVE_GB" =~ ^[0-9]{1,5}$ ]]; then
        RESERVE_GB=$((10#$RESERVE_GB))   # 08 is 8, not an octal number
    else
        _nas_err "RESERVE_GB must be a whole number of GiB (0 = none)."
    fi

    # Users
    list=" "
    for u in "${NAS_USERS[@]}"; do
        if [[ ! "$u" =~ ^[a-z_][a-z0-9_-]{0,23}$ ]]; then
            _nas_err "user '${u}': use lower-case letters, digits, - and _ (start with a letter, at most 24 characters)."
        elif [[ "$NAS_RESERVED_USERS" == *[[:space:]]"${u}"[[:space:]]* || "$u" == systemd-* ]]; then
            _nas_err "user '${u}' is a system or reserved name."
        elif [[ "$list" == *" ${u} "* ]]; then
            _nas_err "user '${u}' is listed twice."
        fi
        list+="${u} "
    done
    # An empty list is fine: step 03 asks for the users.

    # Datasets: name|type|recordsize|access|smb|snapshots|properties
    DS_NAMES=()
    unset DS_TYPE DS_RS DS_ACCESS DS_SMB DS_SNAP DS_PROPS
    declare -gA DS_TYPE=() DS_RS=() DS_ACCESS=() DS_SMB=() DS_SNAP=() DS_PROPS=()
    list=" "
    for e in "${NAS_DATASETS[@]}"; do
        IFS='|' read -r -a parts <<<"$e"
        ds="${parts[0]:-}"; t="${parts[1]:-other}"; rs="${parts[2]:-}"; acc="${parts[3]:-none}"
        smb="${parts[4]:-no}"; snap="${parts[5]:-}"; props="${parts[6]:-}"
        if [[ ! "$ds" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,25}$ ]]; then
            _nas_err "dataset '${ds}': letters, digits, - and _ only (no spaces), at most 26 characters."; continue
        fi
        if [[ "$list" == *" ${ds,,} "* ]]; then
            _nas_err "dataset '${ds}' is listed twice (names are compared ignoring case)."
            continue
        fi
        if [[ "${ds,,}" == "reserved" ]]; then
            _nas_err "dataset name 'reserved' is used for the emergency reserve."
            continue
        fi
        list+="${ds,,} "
        nas_type_field "$t" 0 >/dev/null ||
            _nas_err "dataset ${ds}: unknown type '${t}' (one of: $(for x in "${NAS_TYPES[@]}"; do printf '%s ' "${x%%|*}"; done))."
        [[ -n "$rs" ]] || rs="$(nas_type_field "$t" 1 2>/dev/null || echo 128K)"
        _nas_in "$rs" 4K 8K 16K 32K 64K 128K 256K 512K 1M ||
            _nas_err "dataset ${ds}: recordsize '${rs}' (4K ... 1M, a power of two)."
        case "$acc" in
            all|none) ;;
            private:*)
                _nas_in "${acc#private:}" "${NAS_USERS[@]}" ||
                    _nas_err "dataset ${ds}: '${acc}' names a user that is not in NAS_USERS."
                ;;
            users:*)
                IFS=',' read -r -a lst <<<"${acc#users:}"
                (( ${#lst[@]} > 0 )) || _nas_err "dataset ${ds}: 'users:' needs at least one user."
                for x in "${lst[@]}"; do
                    _nas_in "$x" "${NAS_USERS[@]}" || _nas_err "dataset ${ds}: user '${x}' is not in NAS_USERS."
                done
                ;;
            *)
                _nas_err "dataset ${ds}: access '${acc}' must be all, none, private:USER or users:USER1,USER2."
                ;;
        esac
        _nas_in "$smb" yes no || _nas_err "dataset ${ds}: SMB must be yes or no."
        [[ "$smb" == "yes" && "$acc" == "none" ]] &&
            _nas_err "dataset ${ds}: shared over SMB but access 'none' - nobody could open it."
        # (an empty snapshots field: not chosen yet, step 07 asks)
        [[ -z "$snap" ]] || nas_snap_spec "$snap" >/dev/null ||
            _nas_err "dataset ${ds}: snapshots '${snap}' - a profile ($(for x in "${NAS_SNAP_PROFILES[@]}"; do printf '%s ' "${x%%|*}"; done)) or e.g. daily=7,weekly=4."
        nas_valid_props "$props" ||
            _nas_err "dataset ${ds}: ZFS properties '${props}' - prop=value,prop=value (not encryption, mountpoint, recordsize ...)."
        DS_NAMES+=("$ds"); DS_TYPE["$ds"]="$t"; DS_RS["$ds"]="$rs"; DS_ACCESS["$ds"]="$acc"
        DS_SMB["$ds"]="$smb"; DS_SNAP["$ds"]="$snap"; DS_PROPS["$ds"]="$props"
    done
    # An empty list is fine: step 03 asks for the shared folders.

    _nas_in "$DOCKER" yes no "" || _nas_err "DOCKER must be yes or no."
    _nas_in "$PHOTOSTRUCTURE" yes no "" || _nas_err "PHOTOSTRUCTURE must be yes or no."
    if [[ "$DOCKER" == "yes" ]]; then
        [[ -n "$APPS_DATASET" ]] && _nas_in "$APPS_DATASET" "${DS_NAMES[@]}" || \
            _nas_err "DOCKER=yes needs APPS_DATASET: one of the datasets, where the Compose files and app data live."
        if [[ -n "$APPS_DATASET" && "${DS_SMB[$APPS_DATASET]:-}" == "yes" ]]; then
            _nas_err "APPS_DATASET '${APPS_DATASET}' must not be shared over SMB (containers keep their data and secrets there)."
        fi
    fi
    if [[ "$PHOTOSTRUCTURE" == "yes" ]]; then
        [[ "$DOCKER" == "yes" ]] || _nas_err "PHOTOSTRUCTURE=yes needs DOCKER=yes."
        [[ -n "$PHOTOS_DATASET" ]] && _nas_in "$PHOTOS_DATASET" "${DS_NAMES[@]}" || \
            _nas_err "PHOTOSTRUCTURE=yes needs PHOTOS_DATASET: the dataset with the photos."
        [[ "$PS_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && (( PS_PORT <= 65535 )) ||
            _nas_err "PS_PORT must be 1..65535 (without leading zeros)."
        # PhotoStructure's container reads the photos as an "other" user: a private
        # or selected-users dataset (mode 2770) would stay invisible to it.
        # (Not without a name: an empty array subscript is an error of bash.)
        [[ -z "$PHOTOS_DATASET" ]] || case "${DS_ACCESS[$PHOTOS_DATASET]:-all}" in
            private:*|users:*) _nas_err "PHOTOS_DATASET '${PHOTOS_DATASET}' must have access 'all' (or 'none'): PhotoStructure cannot read a private or selected-users dataset." ;;
        esac
    fi
    [[ -z "$LAN_V4" ]] || nas_valid_cidr_list "$LAN_V4" ||
        _nas_err "LAN_V4 '${LAN_V4}' - a network with host bits zero, e.g. 192.168.1.0/24 (several: comma-separated)."
    # Phone notifications (step 10): the phone, and the topic its app subscribes to.
    _nas_in "$NOTIFY" android iphone no "" || _nas_err "NOTIFY must be android, iphone or no."
    [[ -z "$NOTIFY_TOPIC" || "$NOTIFY_TOPIC" =~ ^[A-Za-z0-9_-]{1,64}$ ]] ||
        _nas_err "NOTIFY_TOPIC '${NOTIFY_TOPIC}' - letters, digits, - and _ (at most 64 characters)."
    # Group names derived from the access settings must be valid too. And two
    # folders share a group only with the same access: a user "share" with a
    # private folder and a folder "Private" for chosen users would both get
    # share-private, which can hold the users of only one of them. (Such a
    # clash always ends in -private. Folders without a group of their own
    # share "root" - also one whose access is not understood, which is named
    # above and must not be named again here as a clash.)
    local other
    local -A first=()
    for ds in "${DS_NAMES[@]}"; do
        x="$(nas_ds_group "$ds")"
        (( ${#x} <= 32 )) ||
            _nas_err "dataset ${ds}: its group name '${x}' is longer than 32 characters; shorten the name."
        other="${first[$x]:-}"
        if [[ -z "$other" ]]; then
            first["$x"]="$ds"
        elif [[ "$x" == *-private && "${DS_ACCESS[$other]}" != "${DS_ACCESS[$ds]}" ]]; then
            _nas_err "datasets ${other} ('${DS_ACCESS[$other]}') and ${ds} ('${DS_ACCESS[$ds]}') would both get the group '${x}', which can hold the users of only one. Write 'users:${x%-private}' instead of 'private:${x%-private}'."
        fi
    done

    ZFS_POOL="$POOL_NAME"; ZFS_ROOT="$POOL_MOUNT"
    (( NAS_CONF_ERRORS == 0 ))
}

# Like nas_conf_load, but a problem stops the script (with what to do about it).
nas_conf_require() {
    local f="${1:-$(nas_conf_find)}"
    if ! nas_conf_load "$@"; then
        # (With the progress screen the owner sees only what die says.)
        if [[ -n "$f" && -n "${NAS_SCREEN:-}" ]]; then
            die "The file ${f} with your answers has a mistake. Correct it, then try again:"$'\n'"  ${NAS_CONF_PROBLEMS:0:500}"
        fi
        if [[ -z "$f" ]]; then
            echo "Run 00-install-all.sh first: it creates nas.conf, where the setup keeps your answers." >&2
        else
            echo "Fix what is named above in ${f} (it holds the answers given during the setup) and try again." >&2
        fi
        exit 1
    fi
}

# ------------------------------- Derived values -------------------------------
# The shared folders that are shared on the network (SMB), one per line.
nas_smb_shares() {
    local ds
    for ds in "${DS_NAMES[@]}"; do
        [[ "${DS_SMB[$ds]}" == "yes" ]] && printf '%s\n' "$ds"
    done
    return 0
}

# Owner, group and permissions of a shared folder's top directory, from its
# access setting (the table "Who may open a folder" in the README).
nas_ds_owner() {
    case "${DS_ACCESS[$1]}" in
        private:*) printf '%s' "${DS_ACCESS[$1]#private:}" ;;
        *)         printf 'root' ;;
    esac
}
# The group of a shared folder's top directory.
nas_ds_group() {
    case "${DS_ACCESS[$1]}" in
        all)       printf 'sambashare' ;;
        private:*) printf '%s-private' "${DS_ACCESS[$1]#private:}" ;;
        users:*)   printf 'share-%s' "${1,,}" ;;
        *)         printf 'root' ;;
    esac
}
# The permissions of a shared folder's top directory.
nas_ds_mode() {
    case "${DS_ACCESS[$1]}" in
        all)               printf '2775' ;;
        private:*|users:*) printf '2770' ;;
        *)                 printf '0755' ;;
    esac
}
nas_ds_users() {   # users who may read and write the dataset, one per line
    local -a l=()
    case "${DS_ACCESS[$1]}" in
        all)       printf '%s\n' "${NAS_USERS[@]}" ;;
        private:*) printf '%s\n' "${DS_ACCESS[$1]#private:}" ;;
        users:*)   IFS=',' read -r -a l <<<"${DS_ACCESS[$1]#users:}"; printf '%s\n' "${l[@]}" ;;
    esac
    return 0
}
nas_user_can() {   # nas_user_can USER DATASET
    local u
    while IFS= read -r u; do [[ "$u" == "$1" ]] && return 0; done < <(nas_ds_users "$2")
    return 1
}
nas_user_datasets() {   # datasets a user can write to, one per line
    local ds
    for ds in "${DS_NAMES[@]}"; do nas_user_can "$1" "$ds" && printf '%s\n' "$ds"; done
    return 0
}
nas_managed_groups() {   # the groups this setup creates and fills, one per line
    local ds g seen=" sambashare "
    printf 'sambashare\n'
    for ds in "${DS_NAMES[@]}"; do
        g="$(nas_ds_group "$ds")"
        [[ "$g" == "root" || "$seen" == *" ${g} "* ]] && continue
        seen+="${g} "
        printf '%s\n' "$g"
    done
}
nas_group_members() {   # members a managed group must have, one per line
    local ds
    if [[ "$1" == "sambashare" ]]; then printf '%s\n' "${NAS_USERS[@]}"; return 0; fi
    for ds in "${DS_NAMES[@]}"; do
        if [[ "$(nas_ds_group "$ds")" == "$1" ]]; then nas_ds_users "$ds"; return 0; fi
    done
    return 0
}
nas_group_datasets() {   # datasets whose root belongs to a group, one per line
    local ds
    for ds in "${DS_NAMES[@]}"; do [[ "$(nas_ds_group "$ds")" == "$1" ]] && printf '%s\n' "$ds"; done
    return 0
}
nas_snap_jobs() {   # one line per snapshot job: DATASET|schedule|keep
    local ds spec e
    local -a items=()
    for ds in "${DS_NAMES[@]}"; do
        spec="$(nas_snap_spec "${DS_SNAP[$ds]}")" || continue
        [[ -n "$spec" ]] || continue
        IFS=',' read -r -a items <<<"$spec"
        for e in "${items[@]}"; do printf '%s|%s|%s\n' "$ds" "${e%%=*}" "${e#*=}"; done
    done
    return 0
}
nas_join() {   # nas_join SEP ITEM...
    local sep="$1" out="" x
    shift
    for x in "$@"; do out+="${out:+$sep}${x}"; done
    printf '%s' "$out"
}
nas_access_text() {   # human-readable access of a dataset
    local -a l=()
    case "${DS_ACCESS[$1]}" in
        all)       printf 'all users' ;;
        private:*) printf '%s only' "${DS_ACCESS[$1]#private:}" ;;
        users:*)   IFS=',' read -r -a l <<<"${DS_ACCESS[$1]#users:}"; nas_join ', ' "${l[@]}" ;;
        *)         printf 'nobody (not shared)' ;;
    esac
}
# nas_conf_summary [short]: readable overview of the loaded configuration; short: what
# one needs to recognize it, for a page with a question.
nas_conf_summary() {
    local ds
    if [[ "${1:-}" == "short" ]]; then
        printf '%-16s %s\n' "Name" "${NAS_NAME:-(none)} (host name: ${NAS_HOSTNAME:-not recorded yet})" \
            "Pool" "${POOL_NAME} (${POOL_LAYOUT})" "Users" "$(nas_join ', ' "${NAS_USERS[@]}")"
        for ds in "${DS_NAMES[@]}"; do
            printf '%-16s %-26s %s\n' "$([[ "$ds" != "${DS_NAMES[0]}" ]] || echo "Folders")" "$ds" "$(nas_access_text "$ds")"
        done
        printf '%-16s %s\n' "Apps" "$( [[ "$DOCKER" != "yes" ]] && echo none || echo "Docker$([[ "$PHOTOSTRUCTURE" != "yes" ]] || echo ", PhotoStructure")")"
        return 0
    fi
    printf '%-16s %s\n' "Banner name" "${NAS_NAME:-(none - host name is used)}"
    printf '%-16s %s\n' "Host name" "${NAS_HOSTNAME:-(not recorded yet)}"
    printf '%-16s %s\n' "Pool" "${POOL_NAME}, mounted at ${POOL_MOUNT}, layout ${POOL_LAYOUT}, emergency reserve ${RESERVE_GB} GiB"
    printf '%-16s %s\n' "Users" "$( (( ${#NAS_USERS[@]} )) && nas_join ' ' "${NAS_USERS[@]}" || echo '(none yet - step 03 asks)')"
    if (( ${#DS_NAMES[@]} == 0 )); then
        printf '%-16s %s\n' "Shared folders" "(none yet - step 03 asks)"
    else
        printf 'Shared folders (datasets):\n'
        printf '    %-14s %-10s %-6s %-4s %-28s %s\n' Name Type Record SMB "Who may open it" Snapshots
        for ds in "${DS_NAMES[@]}"; do
            printf '    %-14s %-10s %-6s %-4s %-28s %s%s\n' "$ds" "${DS_TYPE[$ds]}" "${DS_RS[$ds]}" "${DS_SMB[$ds]}" \
                "$(nas_access_text "$ds")" "${DS_SNAP[$ds]:-(step 07 asks)}" "${DS_PROPS[$ds]:+  (${DS_PROPS[$ds]})}"
        done
    fi
    printf '%-16s %s%s\n' "Docker" "${DOCKER:-(step 03 asks)}" "$([[ "$DOCKER" == yes ]] && echo " (app data in ${APPS_DATASET})")"
    printf '%-16s %s%s\n' "PhotoStructure" "${PHOTOSTRUCTURE:-(step 03 asks)}" "$([[ "$PHOTOSTRUCTURE" == yes ]] && echo " (photos in ${PHOTOS_DATASET}, port ${PS_PORT})")"
    printf '%-16s %s\n' "LAN subnet" "${LAN_V4:-asked by step 04}"
    printf '%-16s %s\n' "Notifications" "$(case "${NOTIFY:-}" in android) echo "Android phone" ;; iphone) echo "iPhone" ;;
                                                                no) echo "none" ;; *) echo "(step 10 asks)" ;; esac)"
}

# --------------------------- Disks (00, 02, nas update) -----------------------
# Is Debian's own disk encrypted (it then waits for its passphrase at every start)?
nas_os_disk_encrypted() {
    [[ $'\n'"$(lsblk -nso TYPE "$(findmnt -nvo SOURCE / 2>/dev/null)" 2>/dev/null || true)"$'\n' == *$'\n'crypt$'\n'* ]]
}

# nas_disk_holders DISK: devices built on the disk or on one of its partitions,
# one "NAME (TYPE)" per line - an open LUKS volume (crypt), LVM (lvm), software
# RAID (raid1, ...). lsblk shows them below the disk; partitions do not count.
nas_disk_holders() {
    local name type
    while IFS=' ' read -r name type; do
        if [[ -n "$name" && "$type" != "disk" && "$type" != "part" ]]; then
            printf '%s (%s)\n' "$name" "$type"
        fi
    done < <(lsblk -nrpo NAME,TYPE "$1" 2>/dev/null || true)
}

# nas_disk_pools DISK: the imported ZFS pools that use the disk or one of its
# partitions, one name per line. (ZFS is not a holder, so lsblk does not show it.)
nas_disk_pools() {
    local name p d
    local -a mine=()
    command -v zpool >/dev/null 2>&1 || return 0
    while IFS= read -r name; do
        if [[ -n "$name" ]]; then mine+=("$(readlink -f "$name" 2>/dev/null || printf '%s' "$name")"); fi
    done < <(lsblk -nrpo NAME "$1" 2>/dev/null || true)
    (( ${#mine[@]} > 0 )) || return 0
    while IFS=$'\t' read -r p d; do
        d="$(readlink -f "$d" 2>/dev/null || printf '%s' "$d")"
        if _nas_in "$d" "${mine[@]}"; then printf '%s\n' "$p"; fi
    done < <(zpool status -P 2>/dev/null |
             awk '$1 == "pool:" { p = $2 } $1 ~ /^\/dev\// && p != "" { print p "\t" $1 }') | awk '!seen[$0]++'
}

# nas_zfs_members [DISK...]: the devices with a ZFS label (a pool's disk), one
# "DEVICE POOL" per line (POOL empty when the label does not name it); all
# disks, or those given. lsblk shows what udev's probe found at boot; a
# partition it shows without any filesystem is probed again (blkid -p), so a
# pool is not missed when that first probe failed. Reads only.
nas_zfs_members() {
    command -v lsblk >/dev/null 2>&1 || return 0
    local line name type fstype label k v rest
    while IFS= read -r line; do
        name=""; type=""; fstype=""; label=""; rest="$line"
        while [[ "$rest" =~ ^[[:space:]]*([A-Z]+)=\"([^\"]*)\"(.*)$ ]]; do
            k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"; rest="${BASH_REMATCH[3]}"
            case "$k" in NAME) name="$v" ;; TYPE) type="$v" ;; FSTYPE) fstype="$v" ;; LABEL) label="$v" ;; esac
        done
        [[ -n "$name" ]] || continue
        if [[ -z "$fstype" && "$type" == "part" ]] && command -v blkid >/dev/null 2>&1; then
            while IFS='=' read -r k v; do
                case "$k" in TYPE) fstype="$v" ;; LABEL) label="$v" ;; esac
            done < <(blkid -p -o export "$name" 2>/dev/null || true)
        fi
        if [[ "$fstype" == "zfs_member" ]]; then printf '%s %s\n' "$name" "$label"; fi
    done < <(lsblk -npP -o NAME,TYPE,FSTYPE,LABEL "$@" 2>/dev/null || true)
}

# nas_candidate_disks: whole disks that could join the pool, one per line:
#   DEVICE <TAB> SIZE-BYTES <TAB> MODEL <TAB> SERIAL <TAB> TRANSPORT <TAB> REMOVABLE(0|1) <TAB> CONTENT
# Not listed: loop/zram/optical/md devices, ZFS volumes (zd), the boot areas of an
# eMMC, virtual block devices of size 0, every disk with a mounted partition or active
# swap (the OS disk), and every disk with an open LUKS volume, LVM or RAID on it. CONTENT
# names the filesystems found on the disk ("zfs_member:tank", "vfat", ...), "-"
# if none.
nas_candidate_disks() {
    command -v lsblk >/dev/null 2>&1 || return 0
    local line dev size model serial tran rm type mps content zm k v rest
    while IFS= read -r line; do
        dev=""; size=0; model=""; serial=""; tran=""; rm=0; type=""
        rest="$line"
        while [[ "$rest" =~ ^[[:space:]]*([A-Z-]+)=\"([^\"]*)\"(.*)$ ]]; do
            k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"; rest="${BASH_REMATCH[3]}"
            case "$k" in NAME) dev="$v" ;; SIZE) size="$v" ;; MODEL) model="$v" ;; SERIAL) serial="$v" ;;
                         TRAN) tran="$v" ;; RM) rm="$v" ;; TYPE) type="$v" ;; esac
        done
        [[ "$type" == "disk" && -n "$dev" && "$size" =~ ^[0-9]+$ ]] || continue
        (( size > 0 )) || continue
        [[ "$dev" =~ ^/dev/(loop|zram|ram|sr|md|nbd|rbd|zd|mmcblk[0-9]+boot) ]] && continue
        mps="$(lsblk -nrpo MOUNTPOINTS "$dev" 2>/dev/null || true)"
        [[ -z "${mps//[[:space:]]/}" ]] || continue
        [[ -z "$(nas_disk_holders "$dev")" ]] || continue
        content="$(lsblk -nrpo FSTYPE,LABEL "$dev" 2>/dev/null | awk '
            $1 != "" { e = ($1 == "zfs_member" && $2 != "") ? $1 ":" $2 : $1; if (!seen[e]++) out = out (out ? "," : "") e }
            END { print (out ? out : "-") }')"
        # A pool's disk that udev's probe at boot did not recognize (see nas_zfs_members).
        if [[ "$content" != *zfs_member* ]]; then
            zm="$(nas_zfs_members "$dev" | awk 'NR == 1 { print "zfs_member" ($2 != "" ? ":" $2 : "") }')"
            if [[ -n "$zm" ]]; then
                if [[ "$content" == "-" ]]; then content="$zm"; else content+=",${zm}"; fi
            fi
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$dev" "$size" "${model:--}" "${serial:--}" "${tran:--}" "$rm" "$content"
    done < <(lsblk -dnpP -b -o NAME,SIZE,MODEL,SERIAL,TRAN,RM,TYPE 2>/dev/null || true)
}

nas_hsize() {   # nas_hsize BYTES -> "3.6 TiB"
    awk -v b="$1" 'BEGIN { split("B KiB MiB GiB TiB PiB", u, " "); i = 1
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i] }'
}

nas_layout_min_disks() {   # nas_layout_min_disks LAYOUT -> smallest number of disks
    case "$1" in
        mirror) echo 2 ;;
        raidz1) echo 3 ;;
        raidz2) echo 4 ;;
        raidz3) echo 5 ;;
        single) echo 1 ;;
        *)      echo 2 ;;
    esac
}

# nas_pool_capacity LAYOUT SIZE-BYTES... (in the order chosen) -> usable bytes,
# before ZFS overhead (a few percent). Mirror: each pair gives its smaller disk.
nas_pool_capacity() {
    local layout="$1" i min total=0
    shift
    local -a s=("$@")
    case "$layout" in
        mirror)
            for (( i = 0; i + 1 < ${#s[@]}; i += 2 )); do
                min=$(( s[i] < s[i+1] ? s[i] : s[i+1] )); total=$(( total + min ))
            done ;;
        raidz1|raidz2|raidz3)
            min="${s[0]}"; for i in "${s[@]}"; do (( i < min )) && min="$i"; done
            total=$(( min * (${#s[@]} - ${layout#raidz}) )) ;;
        single) total="${s[0]}" ;;
    esac
    printf '%s\n' "$total"
}

# nas_size_warnings LAYOUT DEVICE=BYTES... -> one warning per line about
# disks of different sizes (the larger ones are only partly used).
nas_size_warnings() {
    local layout="$1" i a b sa sb min max dmin dmax e
    shift
    local -a d=() s=()
    for e in "$@"; do d+=("${e%%=*}"); s+=("${e#*=}"); done
    if [[ "$layout" == "mirror" ]]; then
        for (( i = 0; i + 1 < ${#d[@]}; i += 2 )); do
            sa="${s[i]}"; sb="${s[i+1]}"
            a=$(( sa > sb ? sa : sb )); b=$(( sa < sb ? sa : sb ))
            if (( b > 0 && a * 100 > b * 105 )); then
                printf 'mirror %s + %s: sizes differ (%s / %s); the mirror holds only %s.\n' \
                    "${d[i]}" "${d[i+1]}" "$(nas_hsize "$sa")" "$(nas_hsize "$sb")" "$(nas_hsize "$b")"
            fi
        done
    elif [[ "$layout" == raidz* && ${#s[@]} -gt 1 ]]; then
        min="${s[0]}"; max="${s[0]}"; dmin="${d[0]}"; dmax="${d[0]}"
        for (( i = 1; i < ${#s[@]}; i++ )); do
            (( s[i] < min )) && { min="${s[i]}"; dmin="${d[i]}"; }
            (( s[i] > max )) && { max="${s[i]}"; dmax="${d[i]}"; }
        done
        if (( min > 0 && max * 100 > min * 105 )); then
            printf '%s: disks of different sizes (%s %s ... %s %s); every disk counts as %s.\n' \
                "$layout" "$dmin" "$(nas_hsize "$min")" "$dmax" "$(nas_hsize "$max")" "$(nas_hsize "$min")"
        fi
    fi
    return 0
}

# nas_resolve_disk_tokens "DEV1 DEV2 ..." TOKEN... -> one device per line.
# A token is a number of the list (1 = DEV1) or a device name/path. Returns 1
# (with a message) for a number outside the list.
nas_resolve_disk_tokens() {
    local LC_ALL=C   # a digit is 0-9 in every language
    local -a list=()
    local t
    IFS=' ' read -r -a list <<<"$1"
    shift
    for t in "$@"; do
        if [[ "$t" =~ ^[0-9]+$ ]]; then
            if [[ ! "$t" =~ ^[0-9]{1,3}$ ]] || (( 10#$t < 1 || 10#$t > ${#list[@]} )); then
                echo "There is no disk number ${t} in the list." >&2
                return 1
            fi
            printf '%s\n' "${list[10#$t - 1]}"
        else
            printf '%s\n' "$t"
        fi
    done
}

# ----------------------------- Package installs -------------------------------
# apt's daily timer, OMV's update check or an update started elsewhere can hold
# the package system's locks for minutes; apt-get then stops at once ("Could not
# get lock ..."). nas_apt_get waits for them instead: before apt-get runs, and
# once more if apt-get still met such a lock. The steps and 'nas update' use it.
NAS_APT_LOCKS="${NAS_APT_LOCKS:-/var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock}"

# The calling script's log and warn, or plain messages if it has none.
_nas_log()  { if declare -F log  >/dev/null; then log "$*";  else printf '[+] %s\n' "$*"; fi; }
_nas_warn() { if declare -F warn >/dev/null; then warn "$*"; else printf 'WARNING: %s\n' "$*" >&2; fi; }

# The program that holds one of those locks now, as "apt-get (PID 12687)";
# nothing if none (or if lslocks, part of util-linux, is missing). A program
# in a container holds its own package system's lock, under the same path:
# only programs that see the NAS's own files (the same mount namespace) count.
nas_apt_holder() {
    local pid path name ns ns_self
    command -v lslocks >/dev/null 2>&1 || return 0
    ns_self="$(readlink /proc/self/ns/mnt 2>/dev/null || true)"
    while IFS=' ' read -r pid path; do
        case " ${NAS_APT_LOCKS} " in
            *" ${path} "*)
                ns="$(readlink "/proc/${pid}/ns/mnt" 2>/dev/null || true)"
                [[ -z "$ns" || -z "$ns_self" || "$ns" == "$ns_self" ]] || continue
                name="$(ps -o comm= -p "$pid" 2>/dev/null || true)"
                printf '%s (PID %s)\n' "${name:-a program}" "$pid"
                return 0 ;;
        esac
    done < <(lslocks -n -r -o PID,PATH 2>/dev/null || true)
    return 0
}

# Wait until no other program holds the package system (at most
# NAS_APT_WAIT_MAX seconds, default 15 minutes). 1 if it is still busy then.
nas_apt_wait() {
    local max="${NAS_APT_WAIT_MAX:-900}" waited=0 who
    who="$(nas_apt_holder)"
    [[ -n "$who" ]] || return 0
    _nas_log "Another program is using the package system: ${who}. Waiting until it has finished (at most $(( max / 60 )) min)..."
    if (( NAS_WORKING )); then nas_picture_text "Waiting for another installation"; fi
    while [[ -n "$who" ]] && (( waited < max )); do
        sleep 5
        waited=$(( waited + 5 ))
        if (( waited % 60 == 0 )); then echo "    ... still waiting ($(( waited / 60 )) min): ${who}"; fi
        who="$(nas_apt_holder)"
    done
    if (( NAS_WORKING )); then nas_picture_text "$NAS_TASK"; fi
    if [[ -n "$who" ]]; then
        _nas_warn "${who} still uses the package system after $(( max / 60 )) min; trying anyway."
        return 1
    fi
    _nas_log "The package system is free again."
}

# apt-get as this setup calls it: a configuration file that was changed on this NAS stays
# as it is. dpkg would ask about it, in the middle of the technical output, where nobody
# sees the question. After Ctrl+C apt-get finishes the package at hand, leaves out the
# others and ends as if all were well: the script ends here then, and does not go on
# without them. (One with a trap of its own for Ctrl+C keeps that.)
_nas_apt() {
    local rc=0 own
    own="$(trap -p INT)"
    [[ -n "$own" ]] || trap 'exit 130' INT
    apt-get -o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confdef \
        -o Dpkg::Options::=--force-confold "$@" || rc=$?
    [[ -n "$own" ]] || trap - INT
    return "$rc"
}

# Did an installation stay incomplete? Packages that dpkg names, its journal (the folder is
# empty after a regular end), or packages that do not fit together (apt's own check).
nas_apt_incomplete() {
    [[ -n "$(dpkg --audit 2>/dev/null || true)" ]] ||
        compgen -G "${NAS_DPKG_JOURNAL:-/var/lib/dpkg/updates}/[0-9]*" >/dev/null ||
        ! apt-get -qq -o Debug::NoLocking=true check >/dev/null 2>&1
}

# An installation that was cut off (Ctrl+C, a full disk, a power cut) can leave packages
# half installed, and apt-get then installs nothing more until they are completed ("dpkg
# was interrupted, you must manually run ...", "Unmet dependencies"): done here first.
# dpkg sets up what is unpacked. What was just being unpacked, and the packages that belong
# to it, apt-get fetches again: from lists that it could read completely, and it removes
# nothing. Twice: a package with a name it fetches only once all others fit together. (Its
# newer solver gives up on some of these cases, the classic one, "internal", on none.)
nas_apt_complete() {
    local -a half=() fix=(-y --no-remove -o APT::Solver=internal --fix-broken install)
    nas_apt_incomplete || return 0
    _nas_log "An earlier installation was cut off: completing it first..."
    if (( NAS_WORKING )); then nas_picture_text "Completing an earlier installation"; fi
    dpkg --force-confdef --force-confold --configure -a || true
    if nas_apt_incomplete && _nas_apt update --error-on=any; then
        for _ in 1 2; do
            mapfile -t half < <(dpkg-query -W -f='${db:Status-Eflag} ${binary:Package}\n' | sed -n 's/^reinstreq //p')
            (( ${#half[@]} == 0 )) || _nas_apt --reinstall "${fix[@]}" "${half[@]}" || true
            _nas_apt "${fix[@]}" || true
            nas_apt_incomplete || break
        done
    fi
    if (( NAS_WORKING )); then nas_picture_text "$NAS_TASK"; fi
    ! nas_apt_incomplete || _nas_log "It could not be completed (see above)."
}

# apt-get ARGS, waiting for other package programs first. apt-get gives up on a
# lock at once: if it fails while another program holds one (it started just
# then), it waits for that program and tries again (3 tries). Any other failure
# is returned as it is, and so is one after the waiting ran out.
nas_apt_get() {
    local try rc=0 gave_up=0
    for try in 1 2 3; do
        nas_apt_wait || gave_up=1
        [[ "${1:-}" == update ]] || nas_apt_complete
        rc=0
        _nas_apt "$@" || rc=$?
        (( rc != 0 )) || return 0
        if (( gave_up == 1 )) || [[ -z "$(nas_apt_holder)" ]]; then return "$rc"; fi
        if (( try < 3 )); then _nas_log "apt-get met the lock of another program; trying again when it is free."; fi
    done
    return "$rc"
}

# ================================ Questions ===================================
# The questions of steps 02, 03, 07 and 10. They read from the terminal and
# change the settings in memory (POOL_*, NAS_USERS, NAS_DATASETS, DOCKER, ...);
# the step then saves them with nas_conf_save. The first time a step runs it asks
# everything; when it runs again it only offers additions (existing users and
# folders are kept as they are).

# How the questions work: each nas_ask... function gets the NAME of the
# variable that receives the answer (nas_ask p "Pool name" tank) and sets it
# with printf -v NAME. Their own variables start with __, so they can never be
# the same as that name. An answer in [brackets] is taken on Enter. A question
# that is checked and asked again asks into a variable of its own and sets the
# setting only once the answer is valid: a refused answer must never become
# the next proposal. If the input ends (no terminal, Ctrl-D), nas_no_input
# stops the script.

# -------------------------- Work and conversation -----------------------------
# While the setup (00) runs, the owner sees a picture of the progress in place of
# the technical output; nas-screen.sh draws it. One rule says what is visible:
# everything, until the script calls nas_task; from then on its output goes only
# into the log, until nas_talk - which every question below calls first. Without
# the picture (00 --details, a step started by hand, the everyday tools)
# everything is visible as it comes.
#
#   nas_task "Installing Docker"  the script works; the picture shows this text
#                                 (at most 40 characters)
#   nas_talk ["Title" [nas_hl|nas_ok]]
#                                 it talks to the owner; with a title: a new page
#                                 (without the picture: a blank line), the title in
#                                 that colour. Goes before the FIRST line of the
#                                 text that belongs to a question
#   nas_talk end                  before the closing text of a step: a page when the
#                                 step was asked for by name (nas add), else
#                                 nothing: the text is then only in the log
#   nas_note "Text"               what the owner must read, or do by hand: shown on
#                                 a page when the step is done
#
# In a conversation log, warn and die print plain lines without a date. A warning
# that comes after the last answer, or while the script works, is kept as a note:
# the next picture would wipe it. After a "read" of your own that the owner has
# answered: NAS_UNREAD="" (what stood above it has been read).
#
# 00 hands these over to a step: the folder of the picture (empty: no picture), the
# log, the descriptor of the owner's terminal, and 1 if the step was asked for by
# name. They leave the environment here: what this script starts must not draw.
NAS_SCREEN="${NAS_SCREEN:-}"
NAS_SCREEN_LOG="${NAS_SCREEN_LOG:-}"
NAS_SCREEN_TTY="${NAS_SCREEN_TTY:-}"
NAS_SCREEN_ALONE="${NAS_SCREEN_ALONE:-}"
export -n NAS_SCREEN NAS_SCREEN_LOG NAS_SCREEN_TTY NAS_SCREEN_ALONE
NAS_NOTES=/var/lib/nas-setup/notes   # the notes that no page has shown yet
NAS_WORKING=0                        # 1: the output goes into the log
NAS_TASK=""                          # the text of the work ...
NAS_WORK_SINCE=0                     # ... and since when (seconds since the start)
NAS_UNREAD=""                        # warnings that no question has followed yet

# (All functions of this part: the scripts run with set -e and an IFS of their own,
# so each one sets its own and returns 0. Descriptors only by name: 3 and 9 are in
# use. In a subshell - $( ), a pipe - the output is not the script's own: there
# nothing is switched, and a question would not be seen. Ask outside of it.)

# nas_task TEXT: from here on the script works, at what TEXT says.
nas_task() {
    local IFS=$' \t\n' _
    if [[ "$BASHPID" != "$$" ]]; then   # (not into the text that a $( ) collects)
        printf '[%s] %s...\n' "$(date '+%F %T')" "$1" >&2
        nas_picture_text "$1"
        return 0
    fi
    NAS_TASK="$1"
    if [[ -n "$NAS_SCREEN" ]] && (( ! NAS_WORKING )); then
        nas_keep_unread
        : > "${NAS_SCREEN}/error"   # (an end in a $( ) that this script has put up with)
        # The log is opened once and never again by its name: while step 01 runs, OMV
        # lays a folder in the memory over /var/log, and the name then leads to a
        # copy. If it cannot be opened, everything stays visible.
        if [[ -n "${NAS_LOG_FD:-}" ]] || { exec {NAS_LOG_FD}>>"$NAS_SCREEN_LOG"; } 2>/dev/null; then
            sleep 0.05   # ("script" writes the end of the conversation first)
            # No echo; and Ctrl+S must not stop the terminal: the next question
            # would not appear.
            stty -echo -ixon <&"$NAS_TTY_FD" 2>/dev/null || true
            exec {NAS_OUT_FD}>&1 {NAS_ERR_FD}>&2 >&"$NAS_LOG_FD" 2>&1
            NAS_WORKING=1
            read -r NAS_WORK_SINCE _ < /proc/uptime || true
        else
            NAS_SCREEN=""
        fi
    fi
    printf '[%s] %s...\n' "$(date '+%F %T')" "$1"
    nas_picture_text "$1"
    return 0
}

# nas_talk [TITLE [nas_hl|nas_ok] | end]: from here on everything is visible again.
nas_talk() {
    local IFS=$' \t\n' title="${1:-}" head="" up=0 _
    [[ "$BASHPID" == "$$" ]] || return 0
    if [[ -z "$NAS_SCREEN" ]]; then [[ -z "$title" ]] || echo; return 0; fi
    if [[ "$title" == "end" && -z "$NAS_SCREEN_ALONE" ]]; then nas_keep_unread; return 0; fi
    # A page begins after work, with a title, and with the first words of a script.
    if (( ! NAS_WORKING )) && [[ -z "$title" && -n "${NAS_PAGE_SHOWN:-}" ]]; then return 0; fi
    nas_keep_unread
    nas_picture_text ""
    if (( NAS_WORKING )); then
        nas_visible
        # After a minute of work nobody looks at the screen any more: a bell.
        read -r up _ < /proc/uptime || true
        if (( ${up%.*} - ${NAS_WORK_SINCE%.*} >= 60 )); then printf '\a'; fi
    else
        nas_drop_keys   # (an Enter pressed twice must not answer this page, too)
        if [[ -z "${NAS_PAGE_SHOWN:-}" ]]; then stty "$NAS_STTY" echo <&"$NAS_TTY_FD" 2>/dev/null || true; fi
    fi
    NAS_PAGE_SHOWN=1
    # The head goes to the owner's terminal directly: a log that clears the screen
    # would be hard to read. (With carriage returns: "script" keeps that terminal raw.)
    head="$(cat "${NAS_SCREEN}/head" 2>/dev/null || true)"
    if [[ "$title" == "end" ]]; then head="${head%$'\n'*}"; title=""; fi   # (no bar: this step is done)
    printf '\033[0m\033[?7h\033[?25h\033[H\033[2J%s\r\n\r\n' "${head//$'\n'/$'\r\n'}" >&"$NAS_SCREEN_TTY" || true
    if [[ -n "$title" ]]; then
        title="$("${2:-nas_say}" "$title")"
        if (( NAS_HL )); then printf '\033[1m%s\033[0m\n\n' "$title"; else printf '%s\n\n' "$title"; fi
    fi
    return 0
}

# nas_note TEXT..., or the text on stdin when there are no arguments (never at the
# end of a pipe). Without the picture it is simply printed.
nas_note() {
    local IFS=' ' text
    if (( $# > 0 )); then text="$*"; else text="$(cat)"; fi
    if [[ -z "$NAS_SCREEN" ]]; then
        { echo; nas_wrap <<< "$text"; echo; } >&2
    elif (( NAS_WORKING )); then
        printf '%s\n' "$text" >&2
    fi
    nas_keep_note "$text"
    return 0
}
# nas_keep_note TEXT: keep it for the page "Please read this" (00 shows it). A blank
# line ends a note.
nas_keep_note() {
    [[ -n "$NAS_SCREEN" ]] || return 0
    printf '%s\n\n' "$1" >> "$NAS_NOTES" 2>/dev/null || true
}
# nas_keep_unread: warnings that no question has followed become notes: the next page,
# the picture or the end of the step takes them from the screen.
nas_keep_unread() {
    [[ -z "$NAS_UNREAD" ]] || nas_keep_note "$NAS_UNREAD"
    NAS_UNREAD=""
}
# nas_picture_text TEXT: what the picture shows (nothing: no picture, a conversation).
# Under a lock: when this returns, no picture of before is still on its way.
nas_picture_text() {
    [[ -n "$NAS_SCREEN" ]] || return 0
    ( flock -w 5 9 || true; printf '%s\n' "$1" > "${NAS_SCREEN}/task" ) 9>>"${NAS_SCREEN}/lock" 2>/dev/null || true
}
# nas_visible: the output goes to the terminal again, and the terminal is as before.
nas_visible() {
    (( NAS_WORKING )) || return 0
    exec >&"$NAS_OUT_FD" 2>&"$NAS_ERR_FD" {NAS_OUT_FD}>&- {NAS_ERR_FD}>&-
    NAS_WORKING=0
    NAS_PAGE_SHOWN=1
    nas_drop_keys
    stty "$NAS_STTY" echo <&"$NAS_TTY_FD" 2>/dev/null || true
}
# nas_drop_keys: what was typed while nobody was asked answers nothing. It is read
# and forgotten, never shown and never logged: it can be a password typed too early.
# When the owner's terminal is gone, nobody can answer any more: the script ends.
nas_drop_keys() {   # nas_drop_keys [SECONDS]: until nothing came for so long (0.6: a key held down, too)
    local i keys
    for (( i = 0; i < 25; i++ )); do
        keys=""
        IFS= read -r -s -t "${1:-0.2}" -N 10000 keys <&"$NAS_TTY_FD" 2>/dev/null || true
        [[ -n "$keys" ]] || break
    done
    [[ -t "$NAS_SCREEN_TTY" ]] || nas_no_input
}

# nas_screen_begin: in a script with a picture the messages follow the state (see
# above), and the reason of an end is kept for the page that 00 shows then. Called at
# the end of this file; by 00 once it has made the picture's folder.
nas_screen_begin() {
    [[ -n "$NAS_SCREEN" ]] || return 0
    if ! { exec {NAS_TTY_FD}<&0; } 2>/dev/null || [[ ! -t "$NAS_TTY_FD" || ! -t "${NAS_SCREEN_TTY:-x}" ]] ||
       ! NAS_STTY="$(stty -g <&"$NAS_TTY_FD" 2>/dev/null)"; then
        NAS_SCREEN=""
        return 0
    fi
    printf '\r'   # (nothing to see: "script" begins its log with the first output)
    log() {
        local IFS=' '
        if (( NAS_WORKING )); then printf '[%s] %s\n' "$(date '+%F %T')" "$*"; else printf '%s\n' "$*"; fi
        return 0
    }
    warn() {
        local IFS=' '
        if (( NAS_WORKING )); then
            printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2
            nas_keep_note "$*"
        else
            nas_wrap "    " "  $(nas_hl "!") " <<< "$*" >&2
            NAS_UNREAD+="${NAS_UNREAD:+$'\n\n'}$*"
        fi
        return 0
    }
    die() {
        local IFS=' '
        if (( NAS_WORKING )) || [[ -z "${NAS_PAGE_SHOWN:-}" ]]; then
            printf '%s\n' "$*" > "${NAS_SCREEN}/error" 2>/dev/null || true
            printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2
        else
            { echo; nas_wrap "  " <<< "$*"; } >&2   # (it stays on the page)
        fi
        exit 1
    }
    return 0
}

# Print a line / a heading like "--- Users -------".
nas_say() { printf '%s\n' "$*"; }
# nas_wrap [INDENT [FIRST [WIDTH]]]: the text on stdin, wrapped at blanks for a page (74
# columns). Each line begins with INDENT, the first one with FIRST. The point of a list
# goes on below its own text, and a command stays on one line, so that it can be copied.
nas_wrap() {
    awk -v pad="${1:-}" -v first="${2-${1:-}}" -v width="${3:-74}" '
        # how many words after the word i belong to the command that begins with it
        function more(i,   w, k, max) {
            w = t[i]; sub(/^[^A-Za-z]+/, "", w)
            if (w == "nas") max = t[i + 1] ~ /^(key|notify|internet)$/ ? (t[i + 2] == "test" && t[i + 1] == "key" ? 3 : 2) : 1
            else if (w ~ /^(bash|systemctl|journalctl|omv-salt|dpkg|zfs|zpool|df|cp|faillock|[A-Z_]+=[a-z]+)$/) max = 5
            for (k = 0; k < max && i + k < words && t[i + k] !~ /[.,;:)?]$/ &&
                 t[i + k + 1] !~ /^(and|or|to|for|if|is|it|in|by|shows?|says|tells|now|again|then|once|first)$/; k++) ;
            return k
        }
        function out(text) { print (lines++ ? pad : first) text }
        BEGIN { width -= length(pad) }
        length($0) <= width { out($0); next }
        {
            match($0, /^ *(- |[0-9]+[.] )?/)
            line = substr($0, 1, RLENGTH); below = line; gsub(/./, " ", below)
            words = split(substr($0, RLENGTH + 1), t, / +/)
            empty = 1
            for (i = 1; i <= words; i++) {
                w = t[i]
                for (k = more(i); k > 0; k--) w = w " " t[++i]
                if (! empty && length(line) + 1 + length(w) > width) { out(line); line = below; empty = 1 }
                line = line (empty ? "" : " ") w; empty = 0
            }
            out(line)
        }'
}
# nas_hl TEXT: TEXT in bold red - for the few things that must not be missed
# (log in as root, copy the key off the NAS, data that is destroyed) or are wrong.
# nas_ok TEXT: TEXT in green - what is done, or as it should be. Never the colour
# alone: the words say it too. Plain in a log or a pipe and with NO_COLOR set
# (decided once, when this is loaded, and while a script works).
NAS_HL=0
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then NAS_HL=1; fi
nas_hl() {
    if (( NAS_HL && ! NAS_WORKING )); then printf '\033[1;31m%s\033[0m' "$*"; else printf '%s' "$*"; fi
}
nas_ok() {
    if (( NAS_HL && ! NAS_WORKING )); then printf '\033[32m%s\033[0m' "$*"; else printf '%s' "$*"; fi
}
# nas_head TITLE: the heading above a group of questions ("--- Users ----"); with the
# picture a page of its own.
nas_head() {
    local l
    if [[ -n "$NAS_SCREEN" && "$BASHPID" == "$$" ]]; then nas_talk "$1"; return 0; fi
    l="$(printf '%*s' $(( 66 - ${#1} )) '')"   # spaces to fill the line ...
    printf '\n--- %s %s\n' "$1" "${l// /-}"     # ... drawn as dashes
}
# Input ended where an answer was needed: stop, having changed nothing more.
nas_no_input() {
    echo
    if [[ -n "$NAS_SCREEN" ]]; then die "No input (these questions need a terminal); nothing more was changed."; fi
    echo "No input (these questions need a terminal); nothing more was changed." >&2
    exit 1
}

# nas_enter [TEXT]: "[?] Press Enter to go on: " (an end of the input counts as Enter).
# A command typed or pasted here - the page may name one - does not count as Enter:
# the page with it would be gone, and nothing done.
nas_enter() {
    local typed
    nas_talk
    # (An Enter pressed twice for the page before must not turn over this one unread.)
    if [[ -n "$NAS_SCREEN" && "$BASHPID" == "$$" ]]; then nas_drop_keys 0.6; fi
    while true; do
        typed=""
        IFS= read -r -p "[?] ${1:-Press Enter to go on}: " typed || { echo; break; }
        [[ "$typed" == *[![:space:]]* ]] || break
        [[ -z "$NAS_SCREEN" ]] || nas_drop_keys   # (the other lines that were pasted)
        nas_say "    Just press Enter here. (A command needs a window of its own.)"
    done
    NAS_UNREAD=""
}
nas_ask() {   # nas_ask VAR "question" [default] -> the answer (trimmed), or the default
    local __v="$1" __q="$2" __d="${3:-}" __a
    nas_talk
    IFS= read -r -p "[?] ${__q}${__d:+ [${__d}]}: " __a || nas_no_input
    NAS_UNREAD=""
    __a="${__a#"${__a%%[![:space:]]*}"}"   # remove spaces in front ...
    __a="${__a%"${__a##*[![:space:]]}"}"   # ... and at the end
    printf -v "$__v" '%s' "${__a:-$__d}"
}
nas_ask_yn() {   # nas_ask_yn "question" y|n -> 0 = yes
    local a hint="[y/N]"
    [[ "$2" == "y" ]] && hint="[Y/n]"
    nas_talk
    while true; do
        IFS= read -r -p "[?] $1 ${hint} " a || nas_no_input
        NAS_UNREAD=""
        a="${a:-$2}"
        case "$a" in [Yy]*) return 0 ;; [Nn]*) return 1 ;; esac
        nas_say "    Please answer y or n."
    done
}
nas_ask_menu() {   # nas_ask_menu VAR "question" DEFAULT-NUMBER "label 1" "label 2" ... -> number
    local LC_ALL=C   # a digit is 0-9 in every language
    local __mv="$1" __mq="$2" __md="$3" __mans __mi
    shift 3
    nas_talk
    nas_say "$__mq"
    # the labels, numbered ("${!__mi}" is the label number __mi)
    for (( __mi = 1; __mi <= $#; __mi++ )); do
        printf '    %2d) %s\n' "$__mi" "${!__mi}"
    done
    while true; do
        nas_ask __mans "Choose 1-$#" "$__md"
        if [[ "$__mans" =~ ^[1-9][0-9]{0,2}$ ]] && (( __mans <= $# )); then
            printf -v "$__mv" '%s' "$__mans"
            return 0
        fi
        nas_say "    Enter a number from 1 to $#."
    done
}
nas_ask_password() {   # nas_ask_password USER -> NAS_PW (typed twice, not shown, at least 8 characters)
    local p1 p2
    nas_talk
    while true; do
        IFS= read -r -s -p "[?] Password for '$1': " p1 || nas_no_input
        echo
        IFS= read -r -s -p "[?] The same password again: " p2 || nas_no_input
        echo
        if [[ "$p1" != "$p2" ]]; then nas_say "    The passwords differ; try again."; continue; fi
        if (( ${#p1} < 8 )); then nas_say "    Use at least 8 characters; try again."; continue; fi
        NAS_PW="$p1"
        NAS_UNREAD=""
        return 0
    done
}

# ------------------------------- Key backup -----------------------------------
# The backup of the pool's key is encrypted with a passphrase (step 02 makes
# it, nas-key backup a new one, step 02 --import reads it): openssl enc,
# AES-256-CBC, the key derived from the passphrase with PBKDF2-SHA256 and
# 1,000,000 rounds, a random salt. The file has 64 bytes: "Salted__", the salt
# (8) and the encrypted 32-byte key (48 with the padding). These settings never
# change: a backup made today must still open in years. Without the scripts:
#   openssl enc -d -aes-256-cbc -pbkdf2 -iter 1000000 -md sha256 -in tank.key.enc -out tank.key
# The passphrase reaches openssl through a pipe (file descriptor 3), never on
# a command line.
NAS_KEY_CIPHER=(-aes-256-cbc -pbkdf2 -iter 1000000 -md sha256)

nas_key_is_encrypted() {   # nas_key_is_encrypted FILE -> 0 if FILE is an encrypted key backup
    # (tr: of another file's zero bytes bash would warn on the screen)
    [[ -f "$1" && "$(stat -c %s "$1" 2>/dev/null)" == "64" &&
       "$(head -c 8 "$1" 2>/dev/null | tr -d '\0')" == "Salted__" ]]
}
nas_ask_passphrase() {   # -> NAS_PASSPHRASE (typed twice, not shown, at least 12 characters)
    local p1 p2
    nas_talk
    while true; do
        IFS= read -r -s -p "[?] Passphrase for the key backup (not shown): " p1 || nas_no_input
        echo
        if (( ${#p1} < 12 )); then
            nas_say "    At least 12 characters, please: four or more random words."
            continue
        fi
        IFS= read -r -s -p "[?] The same passphrase again: " p2 || nas_no_input
        echo
        if [[ "$p1" != "$p2" ]]; then nas_say "    The two differ; try again."; continue; fi
        NAS_PASSPHRASE="$p1"
        NAS_UNREAD=""
        return 0
    done
}
nas_key_decrypt() {   # nas_key_decrypt BACKUP OUT: the key, with NAS_PASSPHRASE, as OUT (read-only); 1 = wrong passphrase or file
    rm -f "$2"
    if (umask 0377; openssl enc -d "${NAS_KEY_CIPHER[@]}" -in "$1" -out "$2" -pass fd:3 3<<<"$NAS_PASSPHRASE") 2>/dev/null &&
       [[ "$(stat -c %s "$2" 2>/dev/null)" == "32" ]]; then
        return 0
    fi
    rm -f "$2"
    return 1
}
nas_key_matches() {   # nas_key_matches BACKUP KEYFILE -> 0 if BACKUP holds exactly that key (nothing is written)
    openssl enc -d "${NAS_KEY_CIPHER[@]}" -in "$1" -pass fd:3 3<<<"$NAS_PASSPHRASE" 2>/dev/null | cmp -s - "$2"
}
nas_key_encrypt() {   # nas_key_encrypt KEYFILE OUT: encrypted with NAS_PASSPHRASE; OUT is replaced only once checked
    local tmp
    tmp="$(umask 077; mktemp "${2}.XXXXXX")" || return 1
    if openssl enc -e -salt "${NAS_KEY_CIPHER[@]}" -in "$1" -out "$tmp" -pass fd:3 3<<<"$NAS_PASSPHRASE" 2>/dev/null &&
       nas_key_is_encrypted "$tmp" && nas_key_matches "$tmp" "$1" && chmod 0400 "$tmp" && mv -f "$tmp" "$2"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}
# The encrypted backup on paper, as nas-key sheet printed it in 2026-11_03 and
# _04: the 56 bytes after "Salted__" as 4 lines of 28 hex characters, each
# followed by a check group - the first 4 hex characters of the SHA-256 of
# "<line number>:<the 28 characters>" - so a typing error, or two lines
# swapped, is found line by line. Step 02 --import still reads such a sheet.
nas_key_check_group() {   # nas_key_check_group N HEX28 -> 4 hex characters
    printf '%s:%s' "$1" "${2,,}" | sha256sum | cut -c1-4
}
nas_key_paper_lines() {   # nas_key_paper_lines BACKUP -> 4 lines "1   aaaa bbbb ... gggg   cccc"
    local hex part n
    hex="$(tail -c +9 "$1" | od -An -v -tx1 | tr -d ' \n')"
    for n in 1 2 3 4; do
        part="${hex:$(( (n - 1) * 28 )):28}"
        printf '%s   %s   %s\n' "$n" "$(sed -E 's/(....)/\1 /g; s/ +$//' <<<"$part")" "$(nas_key_check_group "$n" "$part")"
    done
}
nas_key_paper_line() {   # nas_key_paper_line N TYPED -> its 28 data characters, if TYPED passes its check group
    local h="${2//[[:space:]]/}"
    h="${h,,}"
    [[ "$h" =~ ^[0-9a-f]{32}$ && "$(nas_key_check_group "$1" "${h:0:28}")" == "${h:28:4}" ]] || return 1
    printf '%s' "${h:0:28}"
}
nas_key_from_paper() {   # nas_key_from_paper OUT HEX112: the backup file rebuilt from the sheet's 4 lines
    (umask 077; { printf 'Salted__'; printf '%b' "$(printf '%s' "$2" | sed 's/../\\x&/g')"; } > "$1")
    nas_key_is_encrypted "$1"
}
# The recovery sheet: the key as 64 hex characters, its fingerprint and the way
# back to the data - a text file, kept on the NAS only encrypted, with the
# passphrase of the key backup (/root/nas-key-sheet.txt.enc, written by step 02
# and nas-key). It opens like the backup:
#   openssl enc -d -aes-256-cbc -pbkdf2 -iter 1000000 -md sha256 -in nas-key-sheet.txt.enc -out nas-key-sheet.txt
NAS_KEY_SHEET_ENC="/root/nas-key-sheet.txt.enc"
NAS_KEY_SHEET_PLAIN="/root/nas-key-sheet.txt"   # only a copy to print, deleted again
nas_key_sheet_text() {   # nas_key_sheet_text POOL KEYFILE [HOST]: the recovery sheet as text (on stdout only); HOST in place of this system's host name (step 02 --import)
    local pool="$1" fp host ip lines
    fp="$(sha256sum "$2" | awk '{ print $1 }')"
    lines="$(od -An -v -tx1 "$2" | tr -d ' \n' | fold -w 32 | sed -E 's/(....)/\1 /g; s/ +$//; s/^/        /')"
    host="${3:-$(hostname 2>/dev/null || echo nas)}"
    ip="$(hostname -I 2>/dev/null | awk '{ print $1 }' || true)"
    cat <<SHEET_EOF
========================================================================
  ENCRYPTION KEY OF THE NAS ${NAS_NAME:+${NAS_NAME} }- RECOVERY SHEET
========================================================================
  Pool:          ${pool}
  Host name:     ${host}${ip:+ (${ip})}
  Written:       $(date '+%F %H:%M')
  Fingerprint:   SHA-256 ${fp:0:32}
  (of the key)           ${fp:32}

  THE KEY - 64 hex characters (the spaces do not matter):

${lines}

  Whoever has this key AND your data disks can read your data. On the
  NAS this sheet exists only encrypted (nas-key-sheet.txt.enc, with the
  passphrase of the key backup ${pool}.key.enc). A printed copy: keep
  it like the key to your home, away from the NAS.

  IF THE SYSTEM DISK OF THE NAS DIES (the data disks are fine):
   1. Install Debian 13 again, on the NEW system disk. Its installer
      ERASES the disk that you choose there: never choose a data disk.
      Safest: unplug the data disks, install Debian, switch the NAS
      off and connect them again.
   2. Copy the folder nas-setup (the setup scripts: keep it with this
      sheet) to the NAS, and the file ${pool}.key.enc with it, if you
      have it. How: its README.md, "Recovery when the OS disk dies".
      Then run:
        bash nas-setup/00-install-all.sh
   3. Answer IMPORT whenever it asks (never WIPE).
   4. The key: ${pool}.key.enc is offered; type its passphrase. Without
      that file: press Enter at the path and at the next question, then
      type the 64 characters above.
   5. Compare the fingerprint it shows with the one on this sheet.
   The users, shared folders and settings stored on the pool come back
   with it.
========================================================================
SHEET_EOF
}
nas_key_sheet_hex() {   # nas_key_sheet_hex < sheet text: the 64 hex characters of the key on it (or nothing)
    local h
    h="$(grep -E '^[[:space:]]+([0-9a-f]{4} ){7}[0-9a-f]{4}[[:space:]]*$' | tr -d ' \t\n' || true)"
    if (( ${#h} == 64 )); then printf '%s\n' "$h"; fi
}
nas_key_sheet_holds() {   # nas_key_sheet_holds SHEET KEYFILE -> 0 if the encrypted SHEET opens with NAS_PASSPHRASE and shows exactly that key
    local hex
    hex="$( { openssl enc -d "${NAS_KEY_CIPHER[@]}" -in "$1" -pass fd:3 3<<<"$NAS_PASSPHRASE" 2>/dev/null || true; } | nas_key_sheet_hex)"
    [[ -n "$hex" && "$hex" == "$(od -An -v -tx1 "$2" | tr -d ' \n')" ]]
}
nas_key_write_sheet() {   # nas_key_write_sheet POOL KEYFILE OUT [HOST]: the sheet (HOST as for nas_key_sheet_text), encrypted with NAS_PASSPHRASE; OUT replaced only once checked
    local tmp
    tmp="$(umask 077; mktemp "${3}.XXXXXX")" || return 1
    if nas_key_sheet_text "$1" "$2" "${4:-}" | openssl enc -e -salt "${NAS_KEY_CIPHER[@]}" -out "$tmp" -pass fd:3 3<<<"$NAS_PASSPHRASE" 2>/dev/null &&
       nas_key_sheet_holds "$tmp" "$2" && chmod 0400 "$tmp" && mv -f "$tmp" "$3"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# ------------------------------- First run (00) -------------------------------
nas_conf_defaults() {   # the settings of a new installation: nothing asked yet
    NAS_CONF_VERSION="1"; NAS_NAME=""; NAS_HOSTNAME=""
    POOL_NAME="tank"; POOL_MOUNT="/tank"; POOL_LAYOUT="mirror"; RESERVE_GB="10"
    NAS_USERS=(); NAS_DATASETS=(); DS_NAMES=()
    unset DS_TYPE DS_RS DS_ACCESS DS_SMB DS_SNAP DS_PROPS
    declare -gA DS_TYPE=() DS_RS=() DS_ACCESS=() DS_SMB=() DS_SNAP=() DS_PROPS=()
    DOCKER=""; APPS_DATASET=""; PHOTOSTRUCTURE=""; PHOTOS_DATASET=""; PS_PORT="1787"; LAN_V4=""
    NOTIFY=""; NOTIFY_TOPIC=""
    ZFS_POOL="$POOL_NAME"; ZFS_ROOT="$POOL_MOUNT"
}
# A host name made from the banner name: "My NAS" -> my-nas
# (lower case; letters, digits and -; at most 63 characters).
nas_hostname_from() {
    local h="${1,,}"
    h="${h//[ ._]/-}"         # spaces, dots and _ become -
    h="${h//[^a-z0-9-]/}"     # anything else is left out
    while [[ "$h" == *--* ]]; do
        h="${h//--/-}"
    done
    h="${h#-}"
    h="${h:0:63}"
    h="${h%-}"
    printf '%s' "$h"
}

nas_ask_name() {   # the name in the welcome banner (00, first run)
    local proposal="${HOSTNAME%%.*}" answer
    local LC_ALL=C   # a-z only, in every language: the banner draws nothing else
    proposal="${proposal^}"
    [[ "$proposal" =~ ^[A-Za-z0-9][A-Za-z0-9\ .-]{0,15}$ ]] || proposal=""
    # A saved name is the proposal, if it is valid. The answer goes into a
    # variable of its own: a refused answer never becomes the proposal.
    [[ "${NAS_NAME:-}" =~ ^[A-Za-z0-9][A-Za-z0-9\ .-]{0,15}$ ]] && proposal="$NAS_NAME"
    nas_talk
    nas_say "A name for your NAS, shown in big letters when you log in (just for fun)."
    while true; do
        nas_ask answer "Name" "$proposal"
        [[ "$answer" =~ ^[A-Za-z0-9][A-Za-z0-9\ .-]{0,15}$ ]] && break
        nas_wrap "    " <<< "Letters, digits, space, . and - (start with a letter or digit, at most 16 characters)."
    done
    NAS_NAME="$answer"
}

# ----------------------------------- Pool -------------------------------------
# What is wrong with NAME as the name of a NEW pool (nothing if it is fine).
# ZFS itself refuses every name that begins with mirror, raidz, draid or spare,
# and "log" - but only when a pool is created or imported, after step 02 has
# wiped the disks; so they are refused here first. MOUNT-FOLLOWS = 1: the pool
# appears at /NAME, which must not be a folder of the system.
nas_pool_name_problem() {   # nas_pool_name_problem NAME [MOUNT-FOLLOWS(1|0)]
    local p="$1"
    local LC_ALL=C   # tested as nas.conf is: the same in every language
    if [[ ! "$p" =~ ^[a-z][a-z0-9_-]{0,30}$ ]]; then
        echo "Lower-case letters, digits, - and _ (start with a letter, at most 31 characters)."
    elif [[ "$p" =~ ^(mirror|raidz|draid|spare) ]] || _nas_in "$p" log cache; then
        echo "Names that begin with mirror, raidz, draid or spare, and log or cache, are words of ZFS; choose another one."
    elif [[ "${2:-1}" == "1" ]] && nas_system_dir "/${p}"; then
        echo "The pool would appear at /${p}, a folder of the system; choose another name."
    fi
    return 0
}
nas_ask_pool() {   # nas_ask_pool DISKS: name and layout of a new pool (step 02); DISKS = free disks found
    local n="${1:-0}" li old="$POOL_NAME" answer prob follows=0 proposal="${POOL_NAME:-tank}"
    [[ "$POOL_MOUNT" == "/${old}" || -z "$POOL_MOUNT" ]] && follows=1
    nas_head "Name and layout of the storage"
    while true; do
        # (asked into a variable of its own: a refused name never becomes the proposal)
        nas_ask answer "Pool name" "$proposal"
        prob="$(nas_pool_name_problem "$answer" "$follows")"
        [[ -z "$prob" ]] && break
        nas_wrap "    " <<< "$prob"
    done
    POOL_NAME="$answer"
    [[ -z "$POOL_MOUNT" || "$POOL_MOUNT" == "/${old}" ]] && POOL_MOUNT="/${POOL_NAME}"
    # The proposed answer: the layout chosen before, or one that fits the disks
    # (single for one disk, raidz1 for three).
    case "$POOL_LAYOUT" in
        mirror) li=1 ;;
        raidz1) li=2 ;;
        raidz2) li=3 ;;
        raidz3) li=4 ;;
        single) li=5 ;;
        *)      li=1 ;;
    esac
    if (( n == 1 )); then
        li=5
    elif (( n == 3 && li == 1 )); then
        li=2
    fi
    nas_ask_menu li "How should the disks work together?" "$li" \
        "mirror  - pairs that hold the same data (2, 4 ...; recommended)" \
        "raidz1  - one group, any 1 disk may fail (3 or more, more space)" \
        "raidz2  - one group, any 2 disks may fail (4 or more)" \
        "raidz3  - one group, any 3 disks may fail (5 or more)" \
        "single  - one disk, NO protection: if it fails, the data is lost"
    POOL_LAYOUT="$(echo mirror raidz1 raidz2 raidz3 single | cut -d' ' -f"$li")"
}

# ----------------------------------- Users ------------------------------------
declare -gA NAS_NEW_PW=()     # user -> password of the users nas_ask_users adds (in memory only)

nas_valid_user() {   # nas_valid_user NAME -> the problem, if any (checks NAS_USERS and this machine)
    local u="$1" x pw uid sh
    local LC_ALL=C   # tested as nas.conf is: the same in every language
    if [[ ! "$u" =~ ^[a-z_][a-z0-9_-]{0,23}$ ]]; then
        echo "use lower-case letters, digits, - and _ (start with a letter, at most 24 characters)"
        return 0
    fi
    if [[ "$NAS_RESERVED_USERS" == *[[:space:]]"${u}"[[:space:]]* || "$u" == systemd-* ]]; then
        echo "'${u}' is a system or reserved name"
        return 0
    fi
    for x in "${NAS_USERS[@]}"; do
        [[ "$x" == "$u" ]] && { echo "'${u}' is already in the list"; return 0; }
    done
    # Does an account of that name exist on this machine already?
    pw="$(getent passwd "$u" 2>/dev/null || true)"
    [[ -n "$pw" ]] || return 0
    uid="$(cut -d: -f3 <<<"$pw")"   # its number (3rd field of the passwd line)
    sh="${pw##*:}"                  # its login shell (the last field)
    if [[ "$uid" =~ ^[0-9]+$ ]] && (( uid < 1000 )); then
        echo "'${u}' is a system account on this machine"
        return 0
    fi
    case "$sh" in
        */nologin|*/false) ;;
        *) echo "'${u}' is already a login account here - the one made while installing Debian? Choose another name for now. Step 05 removes that account; when the setup is finished, 'nas add' can add '${u}'." ;;
    esac
    return 0
}

nas_ask_users() {   # step 03: who uses the NAS - name and password, then "Add another user?"
    local u prob
    nas_head "Users"
    if (( ${#NAS_USERS[@]} > 0 )); then
        nas_say "Users of this NAS: $(nas_join ' ' "${NAS_USERS[@]}")"
        nas_ask_yn "Add another user?" n || return 0
    else
        nas_say "Who will use the NAS? Everyone gets a user name and a password and opens"
        nas_say "the shared folders with them (Windows, macOS, Linux, a phone). In the"
        nas_say "web page of the NAS they see only their own profile; the NAS itself is"
        nas_say "managed by 'admin'."
    fi
    nas_say "(Password: at least 8 characters. Nothing is shown while you type it.)"
    while true; do
        while true; do
            nas_ask u "User name (lower-case, e.g. anna)"
            prob="$(nas_valid_user "$u")"
            [[ -z "$prob" ]] && break
            nas_wrap "    " <<< "$prob"
        done
        if getent passwd "$u" >/dev/null 2>&1; then
            nas_say "    '${u}' already exists on this NAS and keeps its password."
        else
            nas_ask_password "$u"
            NAS_NEW_PW["$u"]="$NAS_PW"
            NAS_PW=""
        fi
        NAS_USERS+=("$u")
        nas_ask_yn "Add another user?" n || break
        # (Four lines for each: after three the page is full.)
        if [[ -n "$NAS_SCREEN" ]] && (( ${#NAS_USERS[@]} % 3 == 0 )); then
            nas_talk "Users"
            nas_say "Users of this NAS: $(nas_join ' ' "${NAS_USERS[@]}")"
            nas_say "(Password: at least 8 characters. Nothing is shown while you type it.)"
        fi
    done
}

nas_pick_user() {   # nas_pick_user VAR "question" [default-user]
    local __pv="$1" __pn __pd=1 __pi
    for __pi in "${!NAS_USERS[@]}"; do [[ "${NAS_USERS[__pi]}" == "${3:-}" ]] && __pd=$((__pi + 1)); done
    nas_ask_menu __pn "$2" "$__pd" "${NAS_USERS[@]}"
    printf -v "$__pv" '%s' "${NAS_USERS[__pn - 1]}"
}
nas_pick_users() {   # nas_pick_users VAR "question" [default "a,b"] -> "a,b"
    local LC_ALL=C   # a digit is 0-9 in every language
    local __pv="$1" __pa __pt __po __pbad __pi __px __pok IFS=$' \t\n'
    nas_talk
    nas_say "$2"
    for __pi in "${!NAS_USERS[@]}"; do
        printf '    %2d) %s\n' $((__pi + 1)) "${NAS_USERS[__pi]}"
    done
    while true; do
        nas_ask __pa "Numbers or names, separated by spaces or commas" "${3//,/ }"
        __po=""; __pbad=""
        for __pt in ${__pa//,/ }; do
            # a number from the list stands for that user
            if [[ "$__pt" =~ ^[1-9][0-9]{0,2}$ ]] && (( __pt <= ${#NAS_USERS[@]} )); then
                __pt="${NAS_USERS[__pt - 1]}"
            fi
            __pok=0
            for __px in "${NAS_USERS[@]}"; do
                [[ "$__px" == "$__pt" ]] && __pok=1
            done
            if (( __pok == 0 )); then
                __pbad+="${__pt} "
                continue
            fi
            [[ ",${__po}," == *",${__pt},"* ]] || __po+="${__po:+,}${__pt}"
        done
        if [[ -n "$__pbad" ]]; then nas_say "    Not a user: ${__pbad}"; continue; fi
        if [[ -z "$__po" ]]; then nas_say "    Choose at least one user."; continue; fi
        printf -v "$__pv" '%s' "$__po"
        return 0
    done
}

# ------------------------------ Shared folders --------------------------------
# A shared folder is one line "name|type|recordsize|access|smb|snapshots|props".
# nas_ds_field LINE N prints field N of it (0 = name, 1 = type, ...).
nas_ds_field() {
    local -a f
    IFS='|' read -r -a f <<<"$1"
    printf '%s' "${f[$2]:-}"
}
# The menu number of a type (the last one, "other", if unknown).
nas_type_index() {
    local i
    for i in "${!NAS_TYPES[@]}"; do
        [[ "${NAS_TYPES[i]%%|*}" == "$1" ]] && { echo $((i + 1)); return; }
    done
    echo "${#NAS_TYPES[@]}"
}
# The menu number of a snapshot profile (the one after the last, "your own",
# if it is not a profile).
nas_profile_index() {
    local i
    for i in "${!NAS_SNAP_PROFILES[@]}"; do
        [[ "${NAS_SNAP_PROFILES[i]%%|*}" == "$1" ]] && { echo $((i + 1)); return; }
    done
    echo $(( ${#NAS_SNAP_PROFILES[@]} + 1 ))
}

nas_entries_from_loaded() {   # NAS_DATASETS rebuilt from the loaded values (every field filled in)
    local ds
    NAS_DATASETS=()
    for ds in "${DS_NAMES[@]}"; do
        NAS_DATASETS+=("${ds}|${DS_TYPE[$ds]}|${DS_RS[$ds]}|${DS_ACCESS[$ds]}|${DS_SMB[$ds]}|${DS_SNAP[$ds]}|${DS_PROPS[$ds]}")
    done
}

nas_valid_ds_name() {   # nas_valid_ds_name NAME -> the problem, if any (checks NAS_DATASETS)
    local d="$1" x n
    local LC_ALL=C   # tested as nas.conf is: the same in every language
    if [[ ! "$d" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,25}$ ]]; then
        echo "letters, digits, - and _ only, no spaces, at most 26 characters"
        return 0
    fi
    [[ "${d,,}" != "reserved" ]] || { echo "'reserved' is used for the emergency reserve"; return 0; }
    for x in "${NAS_DATASETS[@]}"; do
        n="${x%%|*}"
        # (${x,,} is x in lower case)
        [[ "${n,,}" == "${d,,}" ]] && {
            echo "there is already a folder '${n}' (names are compared ignoring case)"
            return 0
        }
    done
    return 0
}

nas_describe_ds() {   # one line about a NAS_DATASETS entry
    local -a f=()
    local acc rs snap
    IFS='|' read -r -a f <<<"$1"
    acc="${f[3]:-none}"
    rs="${f[2]:-}"
    [[ -n "$rs" ]] || rs="$(nas_type_field "${f[1]:-other}" 1 2>/dev/null || echo 128K)"
    case "$acc" in
        private:*) acc="only ${acc#private:}" ;;
        users:*)   acc="users ${acc#users:}" ;;
        all)       acc="all users" ;;
        *)         acc="not shared" ;;
    esac
    [[ "${f[4]:-no}" == "yes" ]] || acc="not shared"
    # (With the picture without the snapshots: step 07 asks about them, and the line would break.)
    snap="${f[5]:+, snapshots ${f[5]}}"
    [[ -z "$NAS_SCREEN" ]] || snap=""
    printf '%-14s %-10s recordsize %-5s %s%s' "${f[0]}" "${f[1]:-other}" "$rs" "$acc" "$snap"
}

# The explanation of recordsize: with the picture on the page that asks for it, else
# before the folder questions.
nas_recordsize_help() {
    cat <<'EOF'
ZFS stores the files of a folder in blocks. How large they may be
("recordsize") depends on what the folder holds, and the setup proposes
the size that suits it: 1M for big files that are read in one go
(videos, photos, music, backups), 128K for documents and mixed files,
64K or 16K for virtual machines and databases, which change small pieces
in place. A change later applies to files written from then on.
Not sure? Press Enter.
EOF
}

nas_suggested_folders() {   # a starting point: a private folder per user, then folders for media
    local u e seen=" "
    for u in "${NAS_USERS[@]}"; do
        [[ "${u^}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,25}$ ]] || continue
        printf '%s|documents|128K|private:%s|yes||\n' "${u^}" "$u"
        seen+="${u,,} "
    done
    for e in "Media|video|1M|all|yes||" "Photos|photos|1M|all|yes||" \
             "Music|music|1M|all|yes||" "Downloads|downloads|128K|all|yes||"; do
        u="${e%%|*}"
        [[ "$seen" == *" ${u,,} "* ]] || printf '%s\n' "$e"   # a user's folder of that name wins
    done
}

# nas_ds_group_problem NAME ACCESS -> the problem, if a folder NAME with ACCESS
# and a folder of NAS_DATASETS would get one group with different access.
# nas_conf_load refuses such a pair (see there): asked here, the folder
# question names it at once instead of the save after every question.
nas_ds_group_problem() {
    local LC_ALL=C   # the group as nas_conf_load derives it: the same in every language
    local g og x n a hint
    # (The remedy that works: a private folder's group comes from its user,
    # the group of a folder for selected users from the folder's name.)
    case "$2" in
        private:*) g="${2#private:}-private"; hint="for '${1}' choose 'selected users' (${2#private:} alone) instead of 'one user only'" ;;
        users:*)   g="share-${1,,}"; hint="give '${1}' another name" ;;
        *)         return 0 ;;
    esac
    for x in "${NAS_DATASETS[@]}"; do
        n="${x%%|*}"; a="$(nas_ds_field "$x" 3)"
        case "$a" in private:*) og="${a#private:}-private" ;; users:*) og="share-${n,,}" ;; *) continue ;; esac
        if [[ "$og" == "$g" && "$a" != "$2" ]]; then
            echo "'${1}' and '${n}' would both get the group '${g}', which can hold the users of only one of them: ${hint}"
            return 0
        fi
    done
    return 0
}

nas_edit_folder() {   # nas_edit_folder [ENTRY] -> NAS_DS_ENTRY: name, contents (recordsize), sharing
    local old="${1:-}" name t ti rs acc ai smb snap props prob def_rs def_props u lst d
    local -a labels=() f=()
    # Three pages: name and contents, the size of the blocks, who may open it.
    nas_talk "$([[ -n "$old" ]] && echo "Change a shared folder" || echo "A new shared folder")"
    while true; do
        if [[ -n "$old" ]]; then
            nas_ask name "Name of the shared folder" "$(nas_ds_field "$old" 0)"
        else
            nas_ask name "Name of the shared folder (e.g. Media, Photos, Anna)"
        fi
        prob="$(nas_valid_ds_name "$name")"
        [[ -z "$prob" ]] && break
        nas_wrap "    " <<< "$prob"
    done
    for t in "${NAS_TYPES[@]}"; do
        IFS='|' read -r -a f <<<"$t"
        labels+=("$(printf '%-10s %-5s %s' "${f[0]}" "${f[1]}" "${f[4]}")")
    done
    nas_ask_menu ti "What will '${name}' mainly hold?"$'\n'"(in the middle: the size of the blocks, recordsize, that suits it)" \
        "$(nas_type_index "$(nas_ds_field "$old" 1)")" "${labels[@]}"
    t="${NAS_TYPES[ti - 1]%%|*}"
    def_rs="$(nas_type_field "$t" 1)"; def_props="$(nas_type_field "$t" 3)"
    if [[ -n "$old" && "$(nas_ds_field "$old" 1)" == "$t" ]]; then
        [[ -z "$(nas_ds_field "$old" 2)" ]] || def_rs="$(nas_ds_field "$old" 2)"
        def_props="$(nas_ds_field "$old" 6)"
    fi
    if [[ -n "$NAS_SCREEN" ]]; then nas_talk "The folder '${name}'"; nas_recordsize_help; echo; fi
    while true; do
        nas_ask rs "Recordsize for '${name}' (4K 8K 16K 32K 64K 128K 256K 512K 1M)" "$def_rs"
        rs="${rs^^}"
        [[ " 4K 8K 16K 32K 64K 128K 256K 512K 1M " == *" ${rs} "* ]] && break
        nas_say "    One of: 4K 8K 16K 32K 64K 128K 256K 512K 1M"
    done
    acc="$(nas_ds_field "$old" 3)"
    d="y"
    if [[ -n "$old" ]]; then
        [[ "$(nas_ds_field "$old" 4)" == "yes" ]] || d="n"
    elif [[ "$t" == "apps" || "$t" == "database" || "$t" == "vm" ]]; then
        d="n"
    fi
    nas_talk "The folder '${name}' on the network"
    if nas_ask_yn "Share '${name}' on the network (SMB: Windows, macOS, Linux)?" "$d"; then
        smb="yes"
        case "$acc" in private:*) ai=2 ;; users:*) ai=3 ;; *) ai=1 ;; esac
        nas_ask_menu ai "Who may open '${name}'?" "$ai" "all users" "one user only (a private folder)" "selected users"
        case "$ai" in
            1) acc="all" ;;
            2) u=""; [[ "$acc" == private:* ]] && u="${acc#private:}"
               for lst in "${NAS_USERS[@]}"; do [[ "${lst,,}" == "${name,,}" ]] && u="$lst"; done
               nas_pick_user u "Whose private folder is '${name}'?" "$u"; acc="private:${u}" ;;
            3) lst=""; [[ "$acc" == users:* ]] && lst="${acc#users:}"
               nas_pick_users lst "Which users may open '${name}'?" "$lst"; acc="users:${lst}" ;;
        esac
    else
        smb="no"; acc="none"
    fi
    prob="$(nas_ds_group_problem "$name" "$acc")"
    if [[ -n "$prob" ]]; then
        nas_wrap "    " <<< "${prob}."
        [[ -z "$NAS_SCREEN" ]] || nas_enter "Press Enter to choose again"   # (the next page would wipe it)
        nas_edit_folder "$@"
        return
    fi
    snap="$(nas_ds_field "$old" 5)"      # snapshots: step 07 asks
    props="$def_props"
    NAS_DS_ENTRY="${name}|${t}|${rs}|${acc}|${smb}|${snap}|${props}"
    nas_talk "Shared folders"
    nas_say "    -> $(nas_describe_ds "$NAS_DS_ENTRY")"
}

nas_ask_folders() {   # step 03: the shared folders - a suggestion to go through, or one by one
    local e a j
    local -a keep=() sugg=()
    nas_entries_from_loaded
    nas_head "Shared folders"
    if (( ${#NAS_DATASETS[@]} > 0 )); then
        nas_say "Shared folders on this NAS:"
        for e in "${NAS_DATASETS[@]}"; do nas_say "    $(nas_describe_ds "$e")"; done
        nas_ask_yn "Add another shared folder?" n || return 0
        [[ -n "$NAS_SCREEN" ]] || nas_recordsize_help
    else
        mapfile -t sugg < <(nas_suggested_folders)
        [[ -n "$NAS_SCREEN" ]] || { nas_recordsize_help; echo; }
        nas_say "A suggestion to start from (built from the users):"
        for e in "${sugg[@]}"; do nas_say "    $(nas_describe_ds "$e")"; done
        nas_say "(Enter: go through the list; there, Enter keeps each folder."
        nas_say " n: forget the list and type in your own folders.)"
        if nas_ask_yn "Go through these one by one (keep, change or remove each)?" y; then
            nas_talk "Shared folders"   # (each folder comes again with its question)
            for (( j = 0; j < ${#sugg[@]}; j++ )); do
                e="${sugg[j]}"
                nas_say "  $(nas_describe_ds "$e")"
                while true; do
                    nas_ask a "  Keep, change or remove '${e%%|*}'? (k/c/r)" "k"
                    case "$a" in
                        k|K) keep+=("$e"); break ;;
                        # (the folders kept and those still to come, so a new name cannot clash)
                        c|C)
                            NAS_DATASETS=("${keep[@]}" "${sugg[@]:j+1}")
                            nas_edit_folder "$e"
                            keep+=("$NAS_DS_ENTRY")
                            break
                            ;;
                        r|R) break ;;
                        *) nas_say "    k = keep, c = change, r = remove" ;;
                    esac
                done
            done
            NAS_DATASETS=("${keep[@]}")
            (( ${#NAS_DATASETS[@]} == 0 )) || nas_ask_yn "Add another shared folder?" n || return 0
        fi
    fi
    while true; do
        nas_edit_folder
        NAS_DATASETS+=("$NAS_DS_ENTRY")
        nas_ask_yn "Add another shared folder?" n || break
    done
}

# ------------------------------------ Apps ------------------------------------
# Ports the NAS uses itself: SSH, DNS, web UI, rpcbind, SMB/NetBIOS, NFS, ntfy
# (step 10), WS-Discovery, mDNS, LLMNR. An app's web page must not take one.
NAS_OWN_PORTS=" 22 53 80 111 137 138 139 443 445 2049 2586 3702 5353 5355 5357 "
nas_port_problem() {   # nas_port_problem PORT -> what is wrong with it for an app (nothing if fine)
    local p="$1"
    local LC_ALL=C   # tested as nas.conf is: the same in every language
    if [[ ! "$p" =~ ^[1-9][0-9]{0,4}$ ]] || (( p > 65535 )); then
        echo "A port number, 1-65535."
    elif [[ "$NAS_OWN_PORTS" == *" ${p} "* ]]; then
        echo "Port ${p} belongs to the NAS itself (SSH, web UI, SMB, ...); choose another one, e.g. 1787."
    elif command -v ss >/dev/null 2>&1 && [[ -n "$(ss -Hltn "sport = :${p}" 2>/dev/null || true)" ]]; then
        echo "Port ${p} is already in use on this NAS; choose another one."
    fi
    return 0
}
nas_ask_apps() {   # step 03: Docker (OMV's Compose plugin) and PhotoStructure
    local i d n dp e napps newname proposal answer prob
    local -a apps=() names=() types=()
    # (Nothing left to ask: no page, the work would wipe it at once.)
    if [[ -n "$NAS_SCREEN" && "$DOCKER" == "yes" && "$PHOTOSTRUCTURE" == "yes" ]]; then return 0; fi
    nas_head "Apps"
    if [[ "$DOCKER" == "yes" ]]; then
        nas_say "Docker is set up (app data in ${APPS_DATASET})."
    else
        nas_say "Do you want to run apps on the NAS, such as a photo library? They run in"
        nas_say "Docker as \"containers\", closed off from the rest, and are managed in the"
        nas_say "web page of the NAS (OMV's Compose plugin). Later is fine, too: nas add"
        if ! nas_ask_yn "Install Docker and the Compose plugin?" "$([[ -z "$DOCKER" ]] && echo y || echo n)"; then
            DOCKER="no"
            [[ "$PHOTOSTRUCTURE" == "yes" ]] || PHOTOSTRUCTURE="no"
            return 0
        fi
        DOCKER="yes"
        # The folders not shared on the network can hold the app data. Only one
        # meant for apps is taken without asking (not e.g. a "Backup" folder).
        d=0; napps=0
        for e in "${NAS_DATASETS[@]}"; do
            [[ "$(nas_ds_field "$e" 4)" == "no" ]] || continue
            apps+=("$(nas_ds_field "$e" 0)")
            if [[ "$(nas_ds_field "$e" 1)" == "apps" ]]; then
                napps=$((napps + 1))
                (( d > 0 )) || d="${#apps[@]}"
            fi
        done
        # (a new folder: Appdata - or Appdata2, Appdata3 ... if that name is taken)
        newname="Appdata"; n=2
        while [[ -n "$(nas_valid_ds_name "$newname")" ]]; do
            newname="Appdata${n}"
            n=$((n + 1))
        done
        if (( ${#apps[@]} == 1 && napps == 1 )); then
            APPS_DATASET="${apps[0]}"
            nas_say "    The apps keep their data in ${APPS_DATASET} (not shared on the network)."
        else
            i=$(( ${#apps[@]} + 1 ))                 # the new folder
            if (( ${#apps[@]} > 0 )); then
                (( d > 0 )) && i="$d"
                nas_ask_menu i "Which folder holds the app data (Compose files, container data)?" "$i" \
                    "${apps[@]}" "a new folder ${newname} (not shared; recommended unless one above is meant for apps)"
            fi
            if (( i <= ${#apps[@]} )); then
                APPS_DATASET="${apps[i - 1]}"
            else
                APPS_DATASET="$newname"
                NAS_DATASETS+=("${APPS_DATASET}|apps|128K|none|no||")
                nas_say "    The apps keep their data in a new folder that is not shared: ${APPS_DATASET}"
            fi
        fi
    fi
    if [[ "$PHOTOSTRUCTURE" == "yes" ]]; then
        nas_say "PhotoStructure is set up (photos in ${PHOTOS_DATASET}, web page on port ${PS_PORT})."
        return 0
    fi
    nas_say "PhotoStructure is a photo library app: a web page that everyone in your home"
    nas_say "network can open, without a password. It only reads the photos in a folder."
    if ! nas_ask_yn "Install PhotoStructure?" n; then PHOTOSTRUCTURE="no"; return 0; fi
    # Only folders PhotoStructure can read: open to all users, or not shared -
    # but not the app data folder (PhotoStructure's own library is in there).
    dp=0
    for e in "${NAS_DATASETS[@]}"; do
        [[ "$(nas_ds_field "$e" 0)" == "${APPS_DATASET:-}" ]] && continue
        case "$(nas_ds_field "$e" 3)" in
            all|none)
                names+=("$(nas_ds_field "$e" 0)")
                types+=("$(nas_ds_field "$e" 1)")
                ;;
        esac
    done
    if (( ${#names[@]} == 0 )); then
        nas_note "PhotoStructure was not installed: it needs a photo folder that all users may open, and there is none. To add it later, run: nas add. Add a folder for \"all users\" there, then answer y to PhotoStructure."
        PHOTOSTRUCTURE="no"
        return 0
    fi
    for i in "${!names[@]}"; do [[ "${types[i]}" == "photos" && $dp -eq 0 ]] && dp=$((i + 1)); done
    nas_ask_menu i "Which folder holds the photos? (folders open to all users, or not shared)" "$(( dp > 0 ? dp : 1 ))" "${names[@]}"
    PHOTOS_DATASET="${names[i - 1]}"
    proposal="${PS_PORT:-1787}"
    [[ -z "$(nas_port_problem "$proposal")" ]] || proposal=""
    nas_say "(The port: the number at the end of its web address. Press Enter, unless"
    nas_say "you know that something else on this NAS uses it.)"
    while true; do
        # (asked into a variable of its own: a refused port never becomes the proposal)
        nas_ask answer "Port of PhotoStructure's web page" "$proposal"
        prob="$(nas_port_problem "$answer")"
        [[ -z "$prob" ]] && break
        nas_wrap "    " <<< "$prob"
    done
    PS_PORT="$answer"
    PHOTOSTRUCTURE="yes"
}

# --------------------------------- Snapshots ----------------------------------
nas_snap_text() {   # nas_snap_text FIELD -> "hourly 24, daily 31, monthly 12" or "no snapshots"
    local spec e out=""
    spec="$(nas_snap_spec "$1" 2>/dev/null)" || { printf '?'; return 0; }
    [[ -n "$spec" ]] || { printf 'no snapshots'; return 0; }
    local IFS=','
    for e in $spec; do out+="${out:+, }${e%%=*} ${e#*=}"; done
    printf '%s' "$out"
}

# nas_snap_row FOLDER FIELD [MARK]: a line of the table: how many snapshots of each
# kind the plan FIELD keeps (at most 72 characters: names have up to 26).
nas_snap_row() {
    local spec kind keep out=""
    spec=",$(nas_snap_spec "$2" 2>/dev/null || echo "?"),"
    for kind in "hourly 6" "daily 7" "weekly 8" "monthly 9"; do
        keep="-"
        if [[ "$spec" == *",${kind% *}="* ]]; then keep="${spec#*",${kind% *}="}"; keep="${keep%%,*}"; fi
        out+="$(printf '%*s' "${kind#* }" "$keep")"
    done
    [[ "$spec" != ",," ]] || out="  no snapshots"
    printf '    %-26s  %s%s\n' "$1" "$out" "${3:-}"
}

nas_ask_snapshots() {   # step 07: the snapshot plan - a proposal per folder: used, changed or none at all
    local i si snap name e new=0 choice
    local -a f=() plan=() labels=() rows=()
    nas_entries_from_loaded
    (( ${#NAS_DATASETS[@]} > 0 )) || return 0
    for i in "${!NAS_DATASETS[@]}"; do
        IFS='|' read -r -a f <<<"${NAS_DATASETS[i]}"
        snap="${f[5]:-}"; e=""
        if [[ -z "$snap" ]]; then snap="$(nas_type_field "${f[1]}" 2)"; new=$((new + 1)); e="  *"; fi
        plan+=("$snap")
        rows+=("$(nas_snap_row "${f[0]}" "$snap" "$e")")
    done
    if (( new == ${#plan[@]} )); then
        rows=("${rows[@]%  \*}")   # (all are new: no marks)
        e="The proposal:"
    elif (( new > 0 )); then
        e="Your plan (* is new):"
    else
        e="Your plan:"
    fi
    nas_head "Snapshots: earlier versions of files"
    nas_say "Snapshots keep earlier versions of your files: what was deleted or"
    nas_say "overwritten comes back (Windows: right-click > Properties > Previous"
    nas_say "Versions). They only take space for what changes. ${e}"
    (( ${#rows[@]} > 6 )) || echo
    printf '    %-19s kept:  %6s%7s%8s%9s\n' "Folder" hourly daily weekly monthly
    for i in "${!rows[@]}"; do
        # (8 folders fit on the page with the question; more go over several pages.)
        if [[ -n "$NAS_SCREEN" ]] && (( ${#rows[@]} > 8 && i > 0 && i % 8 == 0 )); then
            echo
            nas_enter "Press Enter to see the next folders"
            nas_talk "Snapshots: earlier versions of files"
            printf '    %-19s kept:  %6s%7s%8s%9s\n' "Folder" hourly daily weekly monthly
        fi
        nas_say "${rows[i]}"
    done
    nas_say "    (hourly at :00, daily 02:00, weekly Monday 03:00, monthly 1st 04:00)"
    (( ${#rows[@]} > 6 )) || echo
    nas_ask_menu choice "$( (( new )) && echo "Use this plan?" || echo "Keep this plan?")" 1 \
        "yes" \
        "no, choose folder by folder (a folder can also have none)" \
        "no snapshots at all (then no deleted file can be brought back)"
    if (( choice == 3 )); then
        for i in "${!plan[@]}"; do plan[i]="none"; done   # (what that means: a note of step 07)
    elif (( choice == 2 )); then
        for e in "${NAS_SNAP_PROFILES[@]}"; do
            IFS='|' read -r -a f <<<"$e"
            labels+=("$(printf '%-9s %s' "${f[0]}" "${f[2]}")")
        done
        labels+=("custom    your own numbers, for example daily=7,weekly=4")
        for i in "${!NAS_DATASETS[@]}"; do
            name="${NAS_DATASETS[i]%%|*}"
            if [[ -n "$NAS_SCREEN" ]]; then nas_talk "Snapshots: folder $((i + 1)) of ${#plan[@]}"; fi
            nas_ask_menu si "Snapshots of '${name}':" "$(nas_profile_index "${plan[i]}")" "${labels[@]}"
            if (( si <= ${#NAS_SNAP_PROFILES[@]} )); then
                plan[i]="${NAS_SNAP_PROFILES[si - 1]%%|*}"
            else
                while true; do
                    nas_ask snap "Snapshots to keep" "$( [[ "${plan[i]}" == *=* ]] && echo "${plan[i]}" || echo "daily=7,weekly=4")"
                    snap="${snap// /}"
                    nas_snap_spec "$snap" >/dev/null 2>&1 && break
                    nas_say "    Write it like daily=7,weekly=4. Possible are hourly, daily, weekly"
                    nas_say "    and monthly, each once, with how many to keep (1 to 999)."
                done
                plan[i]="$snap"
            fi
        done
    fi
    nas_snap_plan_apply "${plan[@]}"
}
nas_snap_plan_apply() {   # nas_snap_plan_apply FIELD...: the snapshots field of every entry, in order
    local i
    local -a f=() p=("$@")
    for i in "${!NAS_DATASETS[@]}"; do
        IFS='|' read -r -a f <<<"${NAS_DATASETS[i]}"
        NAS_DATASETS[i]="${f[0]}|${f[1]:-}|${f[2]:-}|${f[3]:-}|${f[4]:-}|${p[i]:-}|${f[6]:-}"
    done
}
nas_snap_proposal() {   # the type's profile for every folder without a decision (no questions)
    local i
    local -a f=() p=()
    nas_entries_from_loaded
    for i in "${!NAS_DATASETS[@]}"; do
        IFS='|' read -r -a f <<<"${NAS_DATASETS[i]}"
        p+=("${f[5]:-$(nas_type_field "${f[1]}" 2)}")
    done
    nas_snap_plan_apply "${p[@]}"
}

# ---------------------------- Phone notifications -----------------------------
nas_ask_notify() {   # step 10: which phone gets the messages (android, iphone or no)
    local n=1
    nas_head "Notifications on your phone"
    cat <<'EOF'
The NAS can send a message to your phone when something needs your
attention: a failing disk, trouble with the storage, or a problem that
its daily check finds. Every Sunday it sends a short "all is well".
The messages come through the free app "ntfy". They arrive while the
phone is in your home Wi-Fi; until then the NAS keeps them, for 3 days.

  Android   nothing goes over the Internet.
  iPhone    only Apple can wake the app. For that the NAS calls the
            service ntfy.sh on the Internet, but never tells it what the
            message says.

EOF
    case "$NOTIFY" in android) n=1 ;; iphone) n=2 ;; no) n=3 ;; esac
    nas_ask_menu n "Which phone do you have?" "$n" "Android" "iPhone" "No notifications"
    case "$n" in
        1) NOTIFY="android" ;;
        2) NOTIFY="iphone" ;;
        *) NOTIFY="no" ;;
    esac
}

# ================================== Saving ====================================
nas_conf_write() {   # the current settings in nas.conf format, on stdout
    local u e
    cat <<EOF
# nas.conf - the answers given during the NAS setup (2026-12_14). Written by the setup
# on $(date '+%F %T'). The steps read it again when they run again; the copy
# on the pool brings the setup back after an OS reinstall. There is no need to
# edit it. If you do: values in double quotes, without  "  \$  \`  or a
# backslash; the next step checks the file.
NAS_CONF_VERSION="1"

# Name in the welcome banner (empty = the host name).
NAS_NAME="${NAS_NAME}"

# Host name, the NAS's name in the network: recorded by 00 (also a name changed
# in the web UI since), offered again after an OS reinstall (IMPORT).
NAS_HOSTNAME="${NAS_HOSTNAME}"

# ZFS pool (step 02). Layout: mirror | raidz1 | raidz2 | raidz3 | single.
POOL_NAME="${POOL_NAME}"
POOL_MOUNT="${POOL_MOUNT}"
POOL_LAYOUT="${POOL_LAYOUT}"
RESERVE_GB="${RESERVE_GB}"

# Users (step 03). Passwords are never stored.
NAS_USERS=(
EOF
    for u in "${NAS_USERS[@]}"; do printf '    "%s"\n' "$u"; done
    cat <<'EOF'
)

# Shared folders = ZFS datasets (step 03; snapshots: step 07), one per line:
#   name|type|recordsize|access|smb|snapshots|zfs-properties
#   access     all | private:USER | users:USER1,USER2 | none
#   snapshots  personal | photos | archive | media | apps | none, or e.g. daily=7,weekly=4
NAS_DATASETS=(
EOF
    for e in "${NAS_DATASETS[@]}"; do printf '    "%s"\n' "$e"; done
    cat <<EOF
)

# Apps (step 03): Docker with OMV's Compose plugin, PhotoStructure.
DOCKER="${DOCKER}"
APPS_DATASET="$([[ "$DOCKER" == yes ]] && printf '%s' "$APPS_DATASET")"
PHOTOSTRUCTURE="${PHOTOSTRUCTURE}"
PHOTOS_DATASET="$([[ "$PHOTOSTRUCTURE" == yes ]] && printf '%s' "$PHOTOS_DATASET")"
PS_PORT="${PS_PORT}"

# LAN subnet: the default step 04 proposes on its first run (empty: the
# network of the NAS's own address).
LAN_V4="${LAN_V4}"

# Phone notifications (step 10): android | iphone | no. The topic is the address
# the phone's app subscribes to; keep it, or the phone stops getting messages.
NOTIFY="${NOTIFY}"
NOTIFY_TOPIC="${NOTIFY_TOPIC}"
EOF
}

# _nas_conf_copy FILE DEST: DEST becomes a copy of FILE that only root can
# read. It is written next to DEST and moved into place when it is complete,
# so a full disk leaves DEST as it was. Returns 1 with a message if it cannot.
# A copy that is already the same is left alone: nothing is written, so a
# save with unchanged answers also works on a full disk.
_nas_conf_copy() {
    local tmp
    if cmp -s -- "$1" "$2" && [[ "$(stat -c %a -- "$2" 2>/dev/null)" == "600" ]]; then return 0; fi
    if install -d -m 0700 "$(dirname "$2")" && tmp="$(mktemp "${2}.XXXXXX")"; then
        if cp -- "$1" "$tmp" && cmp -s -- "$1" "$tmp" && mv -f -- "$tmp" "$2"; then
            return 0
        fi
        rm -f -- "$tmp"
    fi
    echo "nas.conf: could not write the copy ${2} (is the disk or the pool full? df -h); it stays as it was." >&2
    return 1
}

# nas_conf_save: checks the current settings, then writes them to the file in
# use (NAS_CONF_FILE, else nas.conf next to the scripts), to the copy for the
# tools (/etc/nas-setup/nas.conf) and, when the pool is mounted, to the copy
# on the pool - but not while NAS_HOLD_POOL_COPY is set (the master script and
# step 02, before the new pool exists). The previous file is kept as
# nas.conf.bak. Returns 1 (and changes nothing) if the settings do not pass
# the check or the new file cannot be written completely (a full disk).
# Returns 1 as well if a copy cannot be written: that copy stays as it was.
nas_conf_save() {
    local f="${NAS_CONF_FILE:-}" tmp sys text rc=0
    [[ -n "$f" ]] || f="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}/nas.conf"
    # Unchanged answers (comments aside): the file stays as it is. (cmp
    # compares the new text with the file, both without comments and blank lines.)
    if ! { [[ -f "$f" ]] &&
           cmp -s <(nas_conf_write | grep -vE '^[[:space:]]*(#|$)') \
                  <(grep -vE '^[[:space:]]*(#|$)' "$f"); }; then
        tmp="$(mktemp "${f}.XXXXXX")" || return 1
        # The whole text must be in the new file: on a full disk it comes out
        # short or empty, and an empty file would pass the check below (it
        # loads as "all defaults": no users, no shared folders).
        text="$(nas_conf_write)"
        if ! printf '%s\n' "$text" > "$tmp" || [[ "$(<"$tmp")" != "$text" ]]; then
            rm -f "$tmp"
            echo "nas.conf: could not write ${f} completely (is the disk full? df -h); nothing was changed." >&2
            return 1
        fi
        if ! ( nas_conf_load "$tmp" >/dev/null ); then
            mv -f "$tmp" "${f}.rejected"
            echo "nas.conf: the new answers did not pass the check (see above); nothing was changed. They are in ${f}.rejected." >&2
            return 1
        fi
        if [[ -f "$f" ]] && ! cp -p "$f" "${f}.bak"; then
            rm -f "$tmp"
            echo "nas.conf: could not keep the previous file as ${f}.bak (is the disk full? df -h); ${f} was not changed." >&2
            return 1
        fi
        chmod 0600 "$tmp"
        if ! mv -f "$tmp" "$f"; then
            rm -f "$tmp"
            return 1
        fi
    fi
    NAS_CONF_FILE="$f"
    sys="$NAS_CONF_SYSTEM"
    # The copy for the tools (unless that is the file itself) ...
    if [[ "$(readlink -f "$f")" != "$(readlink -f "$sys" 2>/dev/null || echo "$sys")" ]]; then
        _nas_conf_copy "$f" "$sys" || rc=1
    fi
    # ... and the one on the pool, if it is mounted. (Not while
    # NAS_HOLD_POOL_COPY is set: a pool of that name that is mounted before
    # step 02 creates one is the pool from before, and its copy holds the
    # previous installation's answers.)
    if [[ -z "${NAS_HOLD_POOL_COPY:-}" ]] && command -v zfs >/dev/null 2>&1 &&
       [[ "$(zfs get -H -o value mounted "$POOL_NAME" 2>/dev/null || true)" == "yes" ]]; then
        _nas_conf_copy "$f" "${POOL_MOUNT}/.nas-setup/nas.conf" || rc=1
    fi
    return "$rc"
}

# ================================= Datasets ===================================
# nas_ensure_datasets: creates every dataset of the loaded configuration that
# the pool does not have yet; for an existing one, applies a changed recordsize
# or extra property (both only affect data written from now on). Never destroys
# or renames anything. The caller defines log and warn (steps 02 and 03).
nas_ensure_datasets() {
    local pool="$POOL_NAME" mount="$POOL_MOUNT" ds d rs cur p k v
    local -a opts=() props=()
    for ds in "${DS_NAMES[@]}"; do
        d="${pool}/${ds}"; rs="${DS_RS[$ds]}"
        props=()
        if [[ -n "${DS_PROPS[$ds]}" ]]; then IFS=',' read -r -a props <<<"${DS_PROPS[$ds]}"; fi
        if ! zfs list -H -o name "$d" >/dev/null 2>&1; then
            opts=(-o "recordsize=${rs}")
            for p in "${props[@]}"; do opts+=(-o "$p"); done
            zfs create "${opts[@]}" "$d" || die "The folder '${ds}' could not be made on the pool '${pool}'; the log says why. Is the pool full? (zfs list ${pool})"
            log "Created dataset ${d} (recordsize ${rs}${DS_PROPS[$ds]:+, ${DS_PROPS[$ds]}}; ${DS_TYPE[$ds]})."
            continue
        fi
        cur="$(zfs get -H -o value recordsize "$d")"
        if [[ "$cur" != "$rs" ]]; then
            zfs set "recordsize=${rs}" "$d"
            log "${d}: recordsize ${cur} -> ${rs} (applies to data written from now on)."
        fi
        for p in "${props[@]}"; do
            k="${p%%=*}"; v="${p#*=}"
            cur="$(zfs get -H -o value "$k" "$d" 2>/dev/null || true)"
            if [[ "$cur" != "$v" ]]; then
                zfs set "$p" "$d"
                log "${d}: ${k} ${cur:-?} -> ${v}."
            fi
        done
        if [[ "$(zfs get -H -o value mountpoint "$d")" != "${mount}/${ds}" ]]; then
            warn "${d} is mounted at $(zfs get -H -o value mountpoint "$d"), not ${mount}/${ds} (step 03 expects the latter)."
        fi
    done
    # Datasets on the pool that nas.conf does not list (kept, only reported).
    while IFS= read -r d; do
        ds="${d#"${pool}"/}"
        [[ "$d" == "$pool" || "$ds" == "reserved" || "$ds" == */* ]] && continue
        if ! _nas_in "$ds" "${DS_NAMES[@]}"; then
            log "Note: ${d} exists on the pool but is not in nas.conf; it is left alone."
        fi
    done < <(zfs list -H -o name -r "$pool" 2>/dev/null)
}

# ================================== Release ===================================
# The Debian and OMV release these scripts run on: one data file per release,
# release-<id>.conf next to this file (in the setup folder; 00 installs it next
# to the copy in /usr/local/lib/nas-setup/ for the tools). It is checked with
# the grammar of nas.conf and read like it. <id> is ID and the
# major of VERSION_ID in /etc/os-release, e.g. debian13. The lines of the
# scripts that check the release carry "# @release". For tests: NAS_OS_RELEASE
# (another os-release file) and NAS_RELEASE_DIR (another folder of release files).
NAS_RELEASE_KEYS=" RELEASE_ID RELEASE_DEBIAN_MAJOR RELEASE_DEBIAN_CODENAME RELEASE_OMV_MAJOR RELEASE_OMV_CODENAME "
RELEASE_ID=""; RELEASE_DEBIAN_MAJOR=""; RELEASE_DEBIAN_CODENAME=""; RELEASE_OMV_MAJOR=""; RELEASE_OMV_CODENAME=""
NAS_RELEASE_KNOWN=""     # the releases the files describe, e.g. "Debian 13 / OMV 8"
NAS_RELEASE_PROBLEM=""   # why the last check failed, as a message

nas_release_id() {   # nas_release_id -> this system's release id (debian13); 1 if it has none
    local r
    # shellcheck disable=SC1090
    r="$( . "${NAS_OS_RELEASE:-/etc/os-release}" 2>/dev/null || exit 1; v="${VERSION_ID:-}"; printf '%s%s' "${ID:-}" "${v%%.*}" )" ||
        return 1
    [[ "$r" =~ ^[a-z]+[0-9]+$ ]] || return 1
    printf '%s' "$r"
}

# _nas_release_read FILE: checks one release file and reads it into RELEASE_*;
# 1 with NAS_RELEASE_PROBLEM.
_nas_release_read() {
    local f="$1" want problems content k
    local LC_ALL=C   # checked and read byte by byte, as nas.conf is
    want="${f##*/release-}"; want="${want%.conf}"
    RELEASE_ID=""; RELEASE_DEBIAN_MAJOR=""; RELEASE_DEBIAN_CODENAME=""; RELEASE_OMV_MAJOR=""; RELEASE_OMV_CODENAME=""
    if ! problems="$(NAS_CONF_KEYS="$NAS_RELEASE_KEYS" nas_conf_check "$f" 2>&1)"; then
        NAS_RELEASE_PROBLEM="${f##*/} is damaged (${problems//nas.conf: /}); copy the complete script set again."
        return 1
    fi
    content="$(<"$f")"
    content="${content#$'\xEF\xBB\xBF'}"
    content="${content//$'\r'/}"
    # shellcheck disable=SC1090
    . <(printf '%s\n' "$content")
    for k in RELEASE_ID RELEASE_DEBIAN_MAJOR RELEASE_DEBIAN_CODENAME RELEASE_OMV_MAJOR RELEASE_OMV_CODENAME; do
        [[ -n "${!k}" ]] || { NAS_RELEASE_PROBLEM="${f##*/}: ${k} is missing."; return 1; }
    done
    [[ "$RELEASE_ID" == "$want" ]] ||
        { NAS_RELEASE_PROBLEM="${f##*/}: RELEASE_ID is \"${RELEASE_ID}\", not \"${want}\"."; return 1; }
    [[ "$RELEASE_DEBIAN_MAJOR" =~ ^[0-9]+$ && "$RELEASE_OMV_MAJOR" =~ ^[0-9]+$ ]] ||
        { NAS_RELEASE_PROBLEM="${f##*/}: the major versions must be whole numbers."; return 1; }
    return 0
}

nas_release_load() {   # nas_release_load [ID]: RELEASE_* of this system's release (or ID); 1 with NAS_RELEASE_PROBLEM
    local dir="${NAS_RELEASE_DIR:-$(dirname "${BASH_SOURCE[0]}")}" id="${1:-}" f x pretty newest=0
    NAS_RELEASE_PROBLEM=""
    NAS_RELEASE_KNOWN=""
    for f in "$dir"/release-*.conf; do
        [[ -f "$f" ]] || continue
        x="$(_nas_release_read "$f" && printf '%s|Debian %s / OMV %s' "$RELEASE_DEBIAN_MAJOR" "$RELEASE_DEBIAN_MAJOR" "$RELEASE_OMV_MAJOR")" ||
            continue
        if (( ${x%%|*} > newest )); then newest="${x%%|*}"; fi
        NAS_RELEASE_KNOWN+="${NAS_RELEASE_KNOWN:+ or }${x#*|}"
    done
    if [[ -z "$id" ]] && ! id="$(nas_release_id)"; then
        if [[ ! -r "${NAS_OS_RELEASE:-/etc/os-release}" ]]; then
            NAS_RELEASE_PROBLEM="Cannot identify operating system."
            return 1
        fi
        id=""
    fi
    f="${dir}/release-${id}.conf"
    if [[ -z "$id" || ! -f "$f" ]]; then
        if [[ -z "$NAS_RELEASE_KNOWN" ]]; then
            NAS_RELEASE_PROBLEM="No release file (release-*.conf) next to nas-conf.sh in ${dir}: copy the complete script set."
            return 1
        fi
        # shellcheck disable=SC1090
        pretty="$( . "${NAS_OS_RELEASE:-/etc/os-release}" 2>/dev/null; printf '%s' "${PRETTY_NAME:-unknown}" )"
        NAS_RELEASE_PROBLEM="This script targets ${NAS_RELEASE_KNOWN}. Detected ${pretty}"
        if [[ "$id" =~ ^debian([0-9]+)$ ]] && (( BASH_REMATCH[1] > newest )); then
            NAS_RELEASE_PROBLEM+=": newer scripts are needed for it"
        fi
        NAS_RELEASE_PROBLEM+="."
        return 1
    fi
    _nas_release_read "$f"
}

# nas_release_require: stop, through the caller's die, unless this system's
# release has a valid release file (00, 03, 04).
nas_release_require() {
    nas_release_load && return 0
    if declare -F die >/dev/null; then die "$NAS_RELEASE_PROBLEM"; fi
    printf '%s\n' "$NAS_RELEASE_PROBLEM" >&2
    exit 1
}

nas_release_omv_ok() {   # nas_release_omv_ok VERSION: is it openmediavault of the loaded release? 1 with NAS_RELEASE_PROBLEM
    [[ -n "$RELEASE_OMV_MAJOR" && "${1%%.*}" == "$RELEASE_OMV_MAJOR" ]] && return 0
    NAS_RELEASE_PROBLEM="Expected OMV ${RELEASE_OMV_MAJOR:-?}; detected openmediavault ${1:-(not installed)}."
    return 1
}

nas_screen_begin   # (a step that 00 started with the picture: see "Work and conversation")
