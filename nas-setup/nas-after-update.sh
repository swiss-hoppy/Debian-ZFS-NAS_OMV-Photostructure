#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# nas-after-update: run after OMV / Debian updates and upgrades. Checks the
# things an update can quietly undo or break on this NAS, and says what to do.
# It only READS the system; the one file it writes is its own record of package
# versions (/var/lib/nas-setup/after-update-versions), so the next run can show
# what changed in between - not even that with NAS_CHECK_NO_RECORD=1 (the daily
# check of nas-notify runs it so). (2027-01_01)
#
#   bash nas-after-update.sh              run the checks
#   bash nas-after-update.sh --install    install as /usr/local/sbin/nas-after-update,
#                                         add an OMV Scheduled Task with a Run button
#                                         (System > Scheduled Tasks), then run the checks
#   bash nas-after-update.sh --install-only   the same without running the checks
#
# The pool and its datasets come from /etc/nas-setup/nas.conf (installed by
# 00-install-all.sh); without it, every dataset of the pool is checked. A
# nas.conf that is there but cannot be read is a warning.
#
# Best order after updates:  install updates -> nas-after-update -> fix what it
# reports -> reboot (if it says so) -> nas-after-update again -> nas-internet off.
#
# Exit code: 0 = all OK, 1 = warnings, 2 = at least one problem (FAIL).
#
# What it checks
#   1. Versions: what changed since the last run; still a release that the
#      setup scripts know (release-<id>.conf; 00-10 refuse to run on another).
#   2. Kernel: a reboot pending; a package installation that did not finish;
#      every kernel's ZFS module; the kernel GRUB boots by default has one, and
#      its initrd; ZFS tools and module from the same release. With a Proxmox
#      kernel: the ZFS tools are Proxmox's, zfs-dkms is not installed, and the
#      rule of step 02 that keeps Debian's away is there and works.
#   3. Pool: imported, healthy, unlocked, not too full (80% warning, 90%
#      problem), all datasets mounted; the pool is imported at the next boot, and
#      the key file opens it; the key's backup on the NAS is there and encrypted (no copy of
#      the key in plain text). The system disk: enough free space (below 2 GB
#      warning, below 500 MB problem).
#   4. Services: ZFS key loader, ZED, OMV engine, SSH, Samba, Docker, CPU policy;
#      the pool guard of Samba and Docker still in effect. S.M.A.R.T. (step 09):
#      monitoring on, smartd running, every disk monitored, each disk's health,
#      wear, spare blocks, media errors and last self-test (nas-smart check).
#   5. Firewall: rules loaded, Debian's nftables.service NOT enabled (it would
#      flush them), Internet closed again, IPv6 still off; the rules would load
#      again at the next restart: nas-firewall takes its settings file and
#      builds its rules with every LAN_V4 entry, and nftables takes them (a
#      dry run; nothing is loaded).
#   6. Admin access: key-only SSH still reads root's key (lock-out check), sshd
#      config valid, web UI still answers on https.
#   7. OMV: no pending changes (yellow banner); Scheduled Tasks of the NAS tools
#      present and deployed.
#   8. Snapshots: pruning self-test done for the installed ZFS plugin version;
#      every snapshot job deployed and recently run, missed ones caught up
#      (nas-snapshot-catchup enabled); "Previous Versions" still
#      matches the plugin's snapshot names, which carry UTC times (the stand-in
#      of step 07 in place); exactly one scrub schedule, and a scrub that
#      finished in the last 40 days.
#   9. Other: CPU governor, sanoid's own timer still off, the timer of
#      nas-backup (if you have a tool of that name), PhotoStructure running (a
#      note if nas.conf wants it and it has no container); phone notifications
#      (step 10): the ntfy server answers, the NAS still has the address that the
#      phone uses, the daily check is on, ZFS events are passed on.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------
set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

STATE_DIR="${NAS_STATE_DIR:-/var/lib/nas-setup}"
VERSIONS_FILE="${STATE_DIR}/after-update-versions"
SELFTEST_OK="${STATE_DIR}/snapjob-selftest-ok"
SNAPJOBS_CREATED="${STATE_DIR}/snapjobs-created"   # DATASET|PREFIX|EPOCH, written by step 07
FW_CONF="${NAS_FW_CONF:-/etc/nas-firewall/nas-firewall.conf}"
OMV_CONFIG="${NAS_OMV_CONFIG:-/etc/openmediavault/config.xml}"
OMV_DIRTY="${NAS_OMV_DIRTY:-/var/lib/openmediavault/dirtymodules.json}"
OMV_CRON_DIR="${NAS_OMV_CRON_DIR:-/var/lib/openmediavault/cron.d}"
ZFS_RULE="${NAS_ZFS_RULE:-/etc/apt/preferences.d/00-nas-zfs.pref}"
ZFS_CACHE="/etc/zfs/zpool.cache"   # the pools that zfs-import-cache.service imports at boot
GRUB_CFG="${NAS_GRUB_CFG:-/boot/grub/grub.cfg}"
ROOT_KEYS="${NAS_ROOT_KEYS:-/root/.ssh/authorized_keys}"
NTFY_YML="${NAS_NTFY_YML:-/etc/ntfy/server.yml}"
ZEDLET="${NAS_ZEDLET:-/etc/zfs/zed.d/all-nas-notify.sh}"
OMV_NEW_UUID="fa4b1c66-ef79-11e5-87a0-0002b3a176b4"
INSTALL_PATH=/usr/local/sbin/nas-after-update
PKGS=(openmediavault openmediavault-zfs openmediavault-compose openmediavault-kernel
      openmediavault-omvextrasorg zfsutils-linux samba openssh-server docker-ce sanoid nftables
      smartmontools ntfy)
MODE="${1:-}"

# ------------------------------- Configuration --------------------------------
CONF_OK=0
CONF_WHY=""   # nas.conf is there but refused: the library's first message
for lib in "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/nas-conf.sh" /usr/local/lib/nas-setup/nas-conf.sh; do
    if [[ -r "$lib" ]]; then
        # shellcheck disable=SC1090
        . "$lib"
        NAS_CONF="${NAS_CONF:-/etc/nas-setup/nas.conf}"
        if [[ -r "$NAS_CONF" ]]; then
            if nas_conf_load "$NAS_CONF" 2>/dev/null; then
                CONF_OK=1
            else   # (read once more, for the message; a subshell, so nothing is set twice)
                CONF_WHY="$(nas_conf_load "$NAS_CONF" 2>&1 >/dev/null | head -n 1)"
                CONF_WHY="${CONF_WHY#nas.conf}"; CONF_WHY="${CONF_WHY#:}"; CONF_WHY="${CONF_WHY# }"
            fi
        fi
        break
    fi
done
if (( CONF_OK )); then
    ZFS_POOL="$POOL_NAME"; ZFS_ROOT="$POOL_MOUNT"; DATASETS=("${DS_NAMES[@]}")
else
    ZFS_POOL="${ZFS_POOL:-tank}"; ZFS_ROOT="${ZFS_ROOT:-/${ZFS_POOL}}"; DATASETS=()
fi
export ZFS_POOL ZFS_ROOT

# --------------------------------- Output -------------------------------------
N_OK=0; N_WARN=0; N_FAIL=0
if [[ -t 1 ]]; then C_OK=$'\e[32m'; C_WARN=$'\e[33m'; C_FAIL=$'\e[31m'; C_OFF=$'\e[0m'
else C_OK=""; C_WARN=""; C_FAIL=""; C_OFF=""; fi
WARN_LIST=(); FAIL_LIST=()

# The report: a heading, then one line per check -
#   ok "text"                  [ OK ]
#   info|warn|fail "text" "what to do" ...   [INFO]/[WARN]/[FAIL] with hints
# warn and fail are also counted, and listed again at the end with what to do: only the
# end of the report is still in a small window.
section() { printf '\n%s\n' "$1"; }
hint()    { local l; for l in "$@"; do printf '           -> %s\n' "$l"; done; }
at_end() {
    local l
    printf '%s' "${1% }"; shift
    for l in "$@"; do printf '\n      -> %s' "$l"; done
}
ok()      { printf '  %s[ OK ]%s %s\n' "$C_OK" "$C_OFF" "${1% }"; N_OK=$((N_OK + 1)); }
info()    { printf '  [INFO] %s\n' "${1% }"; shift; hint "$@"; }
warn() {
    printf '  %s[WARN]%s %s\n' "$C_WARN" "$C_OFF" "${1% }"
    WARN_LIST+=("$(at_end "$@")"); N_WARN=$((N_WARN + 1))
    shift; hint "$@"
}
fail() {
    printf '  %s[FAIL]%s %s\n' "$C_FAIL" "$C_OFF" "${1% }"
    FAIL_LIST+=("$(at_end "$@")"); N_FAIL=$((N_FAIL + 1))
    shift; hint "$@"
}
# Small questions to the system: is a command installed; is a systemd unit
# running / switched on / there at all; the installed version of a package.
have()    { command -v "$1" >/dev/null 2>&1; }
unit_active()  { [[ "$(systemctl is-active "$1" 2>/dev/null || true)" == "active" ]]; }
unit_enabled() { [[ "$(systemctl is-enabled "$1" 2>/dev/null || true)" == enabled* ]]; }
unit_exists()  { [[ -n "$(systemctl list-unit-files --no-legend "$1" 2>/dev/null || true)" ]]; }
pkg_ver()      { dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true; }
age_text() {   # age_text SECONDS
    local s="$1"
    if (( s < 7200 )); then echo "$(( s / 60 )) min"
    elif (( s < 172800 )); then echo "$(( s / 3600 )) h"
    else echo "$(( s / 86400 )) days"; fi
}
# JSON on stdin -> python expression over 'd' (rows of a list result as 'rows').
pyj() {
    python3 -I -c '
import json, sys
raw = sys.stdin.read()
try:
    d = json.loads(raw) if raw.strip() else None
except Exception:
    sys.exit(3)
rows = d.get("data", []) if isinstance(d, dict) and "data" in d else (d if isinstance(d, list) else ([d] if isinstance(d, dict) else []))
exec(sys.argv[1])
' "$1"
}

# ------------------------------ --install -------------------------------------
add_gui_task() {
    local jobs cmd="$INSTALL_PATH" comment payload
    comment="NAS: check after updates (read-only). On demand only: select and click Run."
    if ! have omv-rpc || ! have omv-confdbadm; then
        echo "omv-rpc / omv-confdbadm missing: no Scheduled Task created."
        return 0
    fi
    jobs="$(omv-confdbadm read conf.system.cron.job 2>/dev/null || true)"
    if [[ "$(printf '%s' "$jobs" | pyj "print(sum(1 for r in rows if isinstance(r, dict) and r.get('command') == '$cmd'))" 2>/dev/null || echo 0)" != "0" ]]; then
        echo "OMV Scheduled Task already exists: ${cmd}"
        return 0
    fi
    # Schedule 0:00 on February 31st: a valid cron line that never fires.
    payload="$(python3 -I -c '
import json, sys
print(json.dumps({"uuid": sys.argv[1], "enable": True, "execution": "exactly",
    "minute": ["0"], "everynminute": False, "hour": ["0"], "everynhour": False,
    "dayofmonth": ["31"], "everyndayofmonth": False, "month": ["2"], "dayofweek": ["*"],
    "username": "root", "command": sys.argv[2], "sendemail": False,
    "comment": sys.argv[3], "type": "userdefined"}))' "$OMV_NEW_UUID" "$cmd" "$comment")"
    if omv-rpc -u admin Cron set "$payload" >/dev/null 2>&1; then
        # applyChanges deploys the task and clears OMV's "pending changes"
        # banner; a plain salt deploy would leave the banner up.
        if ! omv-rpc -u admin Config applyChanges '{"modules":["cron"],"force":false}' >/dev/null 2>&1; then
            omv-salt deploy run cron >/dev/null 2>&1 || echo "omv-salt deploy run cron failed: apply the yellow banner in the web UI."
        fi
        echo "Created OMV Scheduled Task: System > Scheduled Tasks > 'NAS: check after updates' > Run"
    else
        echo "OMV refused the Scheduled Task. By hand: System > Scheduled Tasks > Create,"
        echo "user root, command ${cmd}, then use Run."
    fi
}

case "$MODE" in
    "") ;;
    --install|--install-only)
        [[ "$EUID" -eq 0 ]] || { echo "Run as root." >&2; exit 2; }
        src="$(readlink -f "${BASH_SOURCE[0]}")"
        if [[ "$src" != "$INSTALL_PATH" ]]; then
            install -m 0755 "$src" "$INSTALL_PATH"
            echo "Installed: ${INSTALL_PATH}"
        fi
        add_gui_task
        [[ "$MODE" == "--install-only" ]] && exit 0
        echo
        ;;
    -h|--help)
        sed -n '3,/^# ----/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
        exit 0 ;;
    *) echo "Unknown option '$MODE' (use --install, --install-only or --help)." >&2; exit 2 ;;
esac

[[ "$EUID" -eq 0 ]] || { echo "Run as root." >&2; exit 2; }

printf 'NAS check after updates - %s on %s\n' "$(date '+%F %T')" "$(hostname 2>/dev/null || echo nas)"
if (( CONF_OK )); then
    :
elif [[ -n "$CONF_WHY" ]]; then
    # The tools work without a nas.conf they cannot read, or with what they
    # could read of it: a file refused line by line sets nothing (nas-notify
    # then sends nothing, the daily check included); a file refused for one of
    # its values has set them, and nas-notify goes on with those. Either way
    # this is more than a note.
    warn "The tools cannot read ${NAS_CONF}: ${CONF_WHY}" \
        "Until they can, they work without it or with what they could read of it: phone notifications may have stopped, and this check looks at every dataset of pool '${ZFS_POOL}'." \
        "Run the setup's master script once: bash /root/nas-setup/00-install-all.sh" \
        "(it renews the tools and their copy of nas.conf, or names the line to correct)"
else
    info "No valid /etc/nas-setup/nas.conf: checking every dataset of pool '${ZFS_POOL}'."
fi

# =============================== 1. Versions ==================================
section "1. Versions"
OS_NAME="unknown"
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    OS_NAME="$(. /etc/os-release; echo "${PRETTY_NAME:-unknown}")"
fi
OMV_VER="$(pkg_ver openmediavault)"
info "${OS_NAME}, OMV ${OMV_VER:-not installed}, kernel $(uname -r)"
if ! declare -F nas_release_load >/dev/null; then
    warn "The release cannot be checked: the setup's library nas-conf.sh (2026-12_03 or newer) is missing." \
        "Run the setup's master script once: bash /root/nas-setup/00-install-all.sh"
elif nas_release_load && nas_release_omv_ok "$OMV_VER"; then   # @release
    ok "Debian ${RELEASE_DEBIAN_MAJOR} / OMV ${RELEASE_OMV_MAJOR}: the setup scripts (00-10) still run here."
elif [[ -z "$NAS_RELEASE_KNOWN" ]]; then
    warn "$NAS_RELEASE_PROBLEM" "Run the setup's master script once: bash /root/nas-setup/00-install-all.sh"
else
    warn "This is no longer ${NAS_RELEASE_KNOWN}." \
        "The setup scripts 00-10 refuse to run on it: they need newer scripts with a release" \
        "file for it, BEFORE you need them (recovery with 02 --import, re-running 07, ...)."
fi

CURRENT_VERSIONS="$(
    for p in "${PKGS[@]}"; do v="$(pkg_ver "$p")"; printf '%s=%s\n' "$p" "${v:--}"; done
    printf 'running-kernel=%s\n' "$(uname -r)"
)"
if [[ -r "$VERSIONS_FILE" ]]; then
    changes=""
    while IFS='=' read -r name new; do
        [[ -n "$name" ]] || continue
        old="$(awk -F= -v n="$name" '$1 == n { sub(/^[^=]*=/, ""); print; exit }' "$VERSIONS_FILE")"
        if [[ "${old:--}" != "$new" ]]; then changes+="${name}: ${old:--} -> ${new}"$'\n'; fi
    done <<<"$CURRENT_VERSIONS"
    since="$(stat -c '%y' "$VERSIONS_FILE" 2>/dev/null | cut -d. -f1)"
    if [[ -n "$changes" ]]; then
        info "Changed since the last check (${since}):"
        printf '%s' "$changes" | sed 's/^/           /'
    else
        info "No package changes since the last check (${since})."
    fi
else
    info "First run: package versions are recorded now; the next run shows what changed."
fi

# ================================ 2. Kernel ===================================
section "2. Kernel and ZFS module"
RUNNING="$(uname -r)"
if [[ -e /run/reboot-required ]]; then
    warn "A reboot is pending (/run/reboot-required)." \
        "Reboot only after the checks below are OK, especially the ZFS module of the default kernel."
fi
# A package installation that did not finish (an update that broke off) can
# leave a kernel without its initrd or without its entry in the boot menu.
if [[ -n "$(dpkg --audit 2>/dev/null || true)" ]]; then
    warn "A package installation did not finish (dpkg --audit lists the packages)." \
        "Finish it before the next reboot: nas update"
fi

mapfile -t KERNELS < <(for f in /boot/vmlinuz-*; do [[ -e "$f" ]] && echo "${f#/boot/vmlinuz-}"; done | sort -V)
# Does kernel version $1 have a ZFS module (without it the pool stays closed)?
has_zfs_module() {
    [[ -d "/lib/modules/$1" &&
       -n "$(find "/lib/modules/$1" -name 'zfs.ko*' -print -quit 2>/dev/null)" ]]
}

# Which kernel does GRUB start by default? (The OMV Kernel plugin sets a saved entry.)
DEFAULT_KERNEL=""; DEFAULT_HOW=""
gd="$(cat /etc/default/grub /etc/default/grub.d/*.cfg 2>/dev/null | awk -F= '/^[[:space:]]*GRUB_DEFAULT=/ { v = $2; gsub(/["'\'']/, "", v) } END { print v }')"
entry="$gd"
if [[ "$gd" == "saved" ]] && have grub-editenv; then
    entry="$(grub-editenv list 2>/dev/null | sed -n 's/^saved_entry=//p')"
fi
for (( i = ${#KERNELS[@]} - 1; i >= 0; i-- )); do
    k="${KERNELS[i]}"
    if [[ "$entry" =~ (^|[^0-9A-Za-z.])"$k"([^0-9A-Za-z.]|$) ]]; then DEFAULT_KERNEL="$k"; DEFAULT_HOW="GRUB default entry"; break; fi
done
if [[ -z "$DEFAULT_KERNEL" && ( -z "$entry" || "$entry" == "0" ) && ${#KERNELS[@]} -gt 0 ]]; then
    # GRUB boots the first menu entry. That is not always the newest kernel: the
    # OMV Kernel plugin keeps its kernel family on top (GRUB_TOP_LEVEL). Read the
    # kernel of the first entry from the generated menu instead of guessing.
    first_entry="$(awk '$1 == "linux" || $1 == "linuxefi" { print $2; exit }' "$GRUB_CFG" 2>/dev/null || true)"
    first_entry="${first_entry##*/vmlinuz-}"
    if [[ -n "$first_entry" && -e "/boot/vmlinuz-${first_entry}" ]]; then
        DEFAULT_KERNEL="$first_entry"; DEFAULT_HOW="first entry of the GRUB menu"
    else
        DEFAULT_KERNEL="${KERNELS[-1]}"; DEFAULT_HOW="first GRUB entry (newest kernel), probably"
    fi
fi
if [[ -z "$DEFAULT_KERNEL" && -n "$entry" && ! "${entry##*>}" =~ ^[0-9]+$ && -r "$GRUB_CFG" && ${#KERNELS[@]} -gt 0 ]]; then
    # A menu title or id without a kernel version that is installed: GRUB starts
    # that entry - or its first entry, when the saved one no longer exists (a
    # kernel removed since). Read from the menu as step 01 does. (An entry
    # number such as 1>2 is not followed: the warning below asks to check it.)
    grub_k="$(awk -v want="${entry##*>}" -v q="'" '
        /^[[:space:]]*menuentry[[:space:]]/ {
            t = ""; i = ""
            if (match($0, q "[^" q "]*" q)) t = substr($0, RSTART + 1, RLENGTH - 2)
            r = $0
            if (match(r, /menuentry_id_option[[:space:]]+/)) {
                r = substr(r, RSTART + RLENGTH)
                if (match(r, q "[^" q "]*" q)) i = substr(r, RSTART + 1, RLENGTH - 2)
            }
            hit = (t == want || i == want)
            next
        }
        $1 == "linux" || $1 == "linuxefi" {
            if (hit) { print "entry " $2; found = 1; exit }
            if (first == "") first = $2
        }
        END { if (!found && first != "") print "first " first }' "$GRUB_CFG" 2>/dev/null || true)"
    k="${grub_k#* }"; k="${k##*/vmlinuz-}"
    if [[ -n "$grub_k" && -e "/boot/vmlinuz-${k}" ]]; then
        DEFAULT_KERNEL="$k"
        if [[ "$grub_k" == entry* ]]; then DEFAULT_HOW="GRUB default entry"
        else DEFAULT_HOW="first entry of the GRUB menu: the saved default '${entry##*>}' no longer exists"; fi
    fi
fi

if (( ${#KERNELS[@]} == 0 )); then
    info "No kernels found under /boot (container or unusual layout); kernel checks skipped."
else
    for k in "${KERNELS[@]}"; do
        tag=""; [[ "$k" == "$RUNNING" ]] && tag=" (running)"; [[ "$k" == "$DEFAULT_KERNEL" ]] && tag+=" (boots by default)"
        if has_zfs_module "$k"; then
            ok "Kernel ${k}${tag}: ZFS module present."
        elif [[ "$k" == "$DEFAULT_KERNEL" ]]; then
            fail "Kernel ${k} boots by default but has NO ZFS module: after a reboot the pool stays closed." \
                "Do not reboot yet. Choose a kernel with a module in System > Kernel (set as default)," \
                "or on a Debian kernel rebuild it: dkms autoinstall -k ${k}"
        elif [[ "$k" == *-pve ]]; then
            fail "Proxmox kernel ${k}${tag} has no ZFS module (it should ship one)." \
                "Reinstall it (apt-get install --reinstall proxmox-kernel-${k}) or remove it."
        else
            info "Kernel ${k}${tag}: no ZFS module - the Debian fallback entry. Never boot it."
        fi
    done
    # The kernel GRUB boots needs its initrd as well: without it the NAS does
    # not start at all (an update that broke off, or a full /boot).
    if [[ -n "$DEFAULT_KERNEL" && ! -s "/boot/initrd.img-${DEFAULT_KERNEL}" ]]; then
        fail "Kernel ${DEFAULT_KERNEL} boots by default but has no initrd (/boot/initrd.img-${DEFAULT_KERNEL}): the NAS does not start with it." \
            "Do not reboot. Finish its installation: nas update   (is /boot full? df -h /boot)" \
            "If the file is still missing: update-initramfs -c -k ${DEFAULT_KERNEL}"
    fi
    if [[ -z "$DEFAULT_KERNEL" ]]; then
        warn "Could not tell which kernel GRUB boots by default (GRUB_DEFAULT=${gd:-unset}${entry:+, entry '${entry}'})." \
            "Check it in System > Kernel before rebooting: the kernel it starts needs a ZFS module."
    elif [[ "$DEFAULT_KERNEL" != "$RUNNING" ]]; then
        info "Next boot uses ${DEFAULT_KERNEL} (${DEFAULT_HOW}); now running ${RUNNING}."
    fi
fi

if have zfs; then
    zv="$(zfs version 2>/dev/null || true)"
    user_v="$(awk '/^zfs-[0-9]/ { sub(/^zfs-/, ""); print; exit }' <<<"$zv")"
    kmod_v="$(awk '/^zfs-kmod-/ { sub(/^zfs-kmod-/, ""); print; exit }' <<<"$zv")"
    if [[ -n "$user_v" && -n "$kmod_v" ]]; then
        um="$(cut -d. -f1-2 <<<"$user_v")"; km="$(cut -d. -f1-2 <<<"$kmod_v")"
        if [[ "$um" == "$km" ]]; then
            ok "ZFS tools ${user_v} and kernel module ${kmod_v} are the same release (${um})."
        else
            warn "ZFS tools ${user_v} and kernel module ${kmod_v} are different releases." \
                "Usually harmless for daily use, but new pool features may not work. Check after the next kernel update."
        fi
    fi
fi

# The version of package $1 that apt would install now (empty: none).
apt_candidate() {
    LC_ALL=C apt-cache policy "$1" 2>/dev/null | awk '$1 == "Candidate:" && $2 != "(none)" { print $2 }'
}
# With a Proxmox kernel the ZFS tools come from Proxmox (their versions contain
# "pve") and the module from the kernel. An update without the list of the Proxmox
# repository would take Debian's; the rule of step 02 prevents that.
if [[ "$RUNNING" == *-pve ]]; then
    foreign=""
    for p in zfsutils-linux zfs-zed libnvpair3linux libuutil3linux zfs-dkms; do
        # ("install ok half-configured" too: zfs-dkms cannot be built for every kernel.)
        [[ "$(dpkg-query -W -f='${Status}' "$p" 2>/dev/null || true)" == "install ok "* ]] || continue
        if [[ "$p" == zfs-dkms || "$(pkg_ver "$p")" != *pve* ]]; then foreign+="${foreign:+, }${p}"; fi
    done
    tools_next="$(apt_candidate zfsutils-linux)"
    if [[ -n "$foreign" ]]; then
        warn "ZFS packages of Debian are installed, but this Proxmox kernel needs those of Proxmox: ${foreign}." \
            "Do not reboot yet. The way back: README.md in the folder nas-setup, \"After updates and upgrades\"."
    fi
    if [[ ! -s "$ZFS_RULE" ]]; then
        warn "The rule that keeps the ZFS packages of Proxmox at updates is missing (${ZFS_RULE})." \
            "Run the setup once more, it writes the rule: bash 00-install-all.sh   (in the folder nas-setup)" \
            "Until then install updates only with: nas update"
    elif [[ -n "$(apt_candidate zfs-dkms)" || ( -z "$foreign" && -n "$tools_next" && "$tools_next" != *pve* ) ]]; then
        warn "The rule that keeps the ZFS packages of Proxmox at updates does not work: apt would install Debian's (${ZFS_RULE})." \
            "Install updates only with: nas update   (and stop there if it lists zfs-dkms)" \
            "Is there a newer version of these scripts? It may have a new rule."
    elif [[ -z "$foreign" ]]; then
        ok "ZFS packages: from Proxmox, and an update keeps them."
    fi
fi

# ================================= 3. Pool ====================================
section "3. ZFS pool '${ZFS_POOL}' and system disk"
if ! have zpool; then
    fail "zpool is missing: ZFS is not installed?"
elif ! zpool list -H "$ZFS_POOL" >/dev/null 2>&1; then
    fail "Pool '${ZFS_POOL}' is NOT imported." \
        "zpool import -d /dev/disk/by-id ${ZFS_POOL}; zfs load-key -a; zfs mount -a  (then check the kernel section)"
else
    # ONLINE is not yet healthy: a pool with read, write or checksum errors, or
    # with damaged files, stays ONLINE. "zpool status -x" then prints what is
    # wrong; of a healthy pool it says "pool '<name>' is healthy".
    health="$(zpool list -H -o health "$ZFS_POOL" 2>/dev/null)"
    pool_x="$(zpool status -x "$ZFS_POOL" 2>/dev/null)"
    if [[ "$health" != "ONLINE" ]]; then
        fail "Pool health is ${health}." "zpool status -v ${ZFS_POOL}" \
            "A disk has failed? What to do: README.md in the folder nas-setup, \"When a data disk fails\""
    elif [[ "$pool_x" == *"is healthy"* ]]; then
        ok "Pool is ONLINE and healthy."
    else
        # The "status:" paragraph of that answer, as one line.
        pool_why="$(awk '/^ *status:/ { on = 1; sub(/^ *status: */, "") } /^ *(action|see|scan|config):/ { on = 0 }
                         on { gsub(/^[ \t]+|[ \t]+$/, ""); gsub(/  +/, " "); printf "%s%s", sep, $0; sep = " " }' <<<"$pool_x")"
        warn "Pool is ONLINE, but ZFS reports a problem: ${pool_why:-no details (zpool status -x printed none).}" \
            "zpool status -v ${ZFS_POOL}"
    fi
    ks="$(zfs get -H -o value keystatus "$ZFS_POOL" 2>/dev/null)"
    if [[ "$ks" == "available" ]]; then ok "Pool is unlocked (key loaded)."
    else fail "Pool is locked (keystatus ${ks})." "zfs load-key -a && zfs mount -a; check: systemctl status zfs-load-key"; fi
    # The import at the next boot (step 02 sets it up): the service is on, and its file
    # names the pool. Removing zfs-dkms deletes that file.
    if unit_enabled zfs-import-cache.service && LC_ALL=C grep -qawF -- "$ZFS_POOL" "$ZFS_CACHE" 2>/dev/null; then
        ok "The pool is imported at the next boot."
    else
        fail "The pool is not imported at the next boot: your data would be missing then (it is not lost)." \
            "Do not reboot before both commands ran:" \
            "zpool set cachefile=/etc/zfs/zpool.cache ${ZFS_POOL}" \
            "systemctl enable zfs-import-cache.service"
    fi
    # The key's backup and its recovery sheet on the NAS: encrypted (step 02,
    # nas key backup / sheet); copies in plain text, as older versions made
    # them, should not be there. A missing sheet is only a note (the backup is
    # what recovery needs).
    if [[ "$(zfs get -H -o value encryptionroot "$ZFS_POOL" 2>/dev/null)" =~ ^[^-] ]]; then
        # The key file the pool unlocks with at the next boot (the key location of
        # its encryption root): there, and it opens the pool (a dry run, which
        # also works while the key is loaded).
        er="$(zfs get -H -o value encryptionroot "$ZFS_POOL" 2>/dev/null)"
        kl="$(zfs get -H -o value keylocation "$er" 2>/dev/null)"
        kf="${kl#file://}"
        if [[ "$kl" != file://* ]]; then
            fail "The pool does not unlock from a key file at boot (keylocation ${kl:-unknown}): after a reboot it stays locked." \
                "zfs set keylocation=file:///etc/zfs/keys/${ZFS_POOL}.key ${er}   (that file must hold the key: nas key)"
        elif [[ ! -s "$kf" ]]; then
            fail "The key file ${kf} is missing: after the next reboot the pool stays locked." \
                "Do not reboot. Put it back from the backup: nas key test /root/zfs-key-backups/${ZFS_POOL}.key.enc"
        elif ! zfs load-key -n -L "$kl" "$er" >/dev/null 2>&1; then
            fail "The key file ${kf} does not open the pool: after the next reboot the pool stays locked." \
                "Do not reboot. Put the right key back from the backup: nas key test /root/zfs-key-backups/${ZFS_POOL}.key.enc"
        else
            ok "The key file ${kf} opens the pool at the next boot (checked without loading it)."
        fi
        kb="/root/zfs-key-backups/${ZFS_POOL}.key"
        ks_enc="/root/nas-key-sheet.txt.enc"
        if [[ -e "${kb}.bak" ]]; then
            warn "An unencrypted copy of the key is on the NAS (${kb}.bak)." \
                "nas key backup - it makes the encrypted backup and sheet and deletes this copy."
        elif [[ "$(stat -c %s "${kb}.enc" 2>/dev/null)" == "64" &&
                "$(head -c 8 "${kb}.enc" 2>/dev/null | tr -d '\0')" == "Salted__" ]]; then
            ok "The key's backup on the NAS is encrypted (${kb}.enc)."
        else
            warn "There is no encrypted backup of the key on the NAS." "nas key backup"
        fi
        if [[ -e /root/nas-key-sheet.txt ]]; then
            warn "The recovery sheet is on the NAS in plain text (/root/nas-key-sheet.txt)." \
                "nas key sheet - it makes the encrypted sheet and deletes this copy."
        elif [[ "$(stat -c %s "$ks_enc" 2>/dev/null || echo 0)" -gt 64 &&
                "$(head -c 8 "$ks_enc" 2>/dev/null | tr -d '\0')" == "Salted__" ]]; then
            ok "The key's recovery sheet on the NAS is encrypted (${ks_enc})."
        else
            info "There is no encrypted recovery sheet of the key on the NAS." "nas key sheet"
        fi
    fi
    cap="$(zpool list -H -o capacity "$ZFS_POOL" 2>/dev/null)"; cap="${cap%\%}"
    if [[ "$cap" =~ ^[0-9]+$ ]]; then
        if (( cap >= 90 )); then
            fail "The pool is ${cap}% full: ZFS gets slow, and soon nothing more can be written." \
                "Delete what is no longer needed - deleted files stay in the snapshots until those expire" \
                "(fewer snapshots: nas snapshots) - or add disks."
        elif (( cap >= 80 )); then
            warn "The pool is ${cap}% full (ZFS slows down from about 80%)." \
                "Make room or plan more disks; what takes the space: nas"
        else
            ok "The pool is ${cap}% full."
        fi
    fi
    if (( ${#DATASETS[@]} == 0 )); then
        # Without nas.conf: every mountable dataset directly below the pool.
        while IFS=$'\t' read -r name cm; do
            [[ "$name" == "$ZFS_POOL" || "$cm" != "on" ]] && continue
            DATASETS+=("${name#"${ZFS_POOL}"/}")
        done < <(zfs list -H -o name,canmount -d 1 "$ZFS_POOL" 2>/dev/null)
    fi
    notm=""
    for ds in "${DATASETS[@]}"; do
        [[ "$(zfs get -H -o value mounted "${ZFS_POOL}/${ds}" 2>/dev/null)" == "yes" ]] || notm+="${ds} "
    done
    if [[ -z "$notm" ]]; then ok "All ${#DATASETS[@]} datasets are mounted."
    else fail "Not mounted: ${notm}" "zfs mount -a"; fi
fi
# The system disk, in MB free. (What fills it over time: Docker keeps the old
# image when an app is updated.)
os_free="$(df -Pk / 2>/dev/null | awk 'NR == 2 && $4 ~ /^[0-9]+$/ { print int($4 / 1024) }')"
if [[ -n "$os_free" ]]; then
    os_hints=("What is used and free: df -h /" "Delete downloaded package files: apt-get clean")
    have docker && os_hints+=("Delete old images of updated apps: docker image prune")
    if (( os_free < 500 )); then
        fail "The system disk is almost full (${os_free} MB free): once it is, updates, OMV's settings and messages to the phone fail." "${os_hints[@]}"
    elif (( os_free < 2048 )); then
        warn "The system disk has only ${os_free} MB free." "${os_hints[@]}"
    else
        ok "The system disk has $((os_free / 1024)) GB free."
    fi
fi

# =============================== 4. Services ==================================
section "4. Services and disk health (S.M.A.R.T.)"
if unit_enabled zfs-load-key.service; then ok "zfs-load-key.service enabled (pool unlocks at boot)."
else fail "zfs-load-key.service is not enabled: the pool will stay locked after a reboot." \
    "systemctl enable zfs-load-key.service   (or: bash 02-setup-zfs-native-crypto.sh --refresh)"; fi
for u in zfs-zed.service openmediavault-engined.service ssh.service smbd.service docker.service nas-cpu-power.service; do
    unit_exists "$u" || continue
    if unit_active "$u"; then ok "${u} is running."
    else
        case "$u" in
            ssh.service) warn "${u} is not running (switched off in Services > SSH?)." "systemctl status ssh" ;;
            smbd.service)
                # (no folder shared over SMB: OMV may leave smbd stopped)
                if (( CONF_OK )) && [[ -z "$(nas_smb_shares)" ]]; then
                    info "${u} is not running; nas.conf shares no folder over SMB."
                else
                    fail "${u} is not running." "systemctl status ${u}"
                fi ;;
            nas-cpu-power.service)
                # (switched off by the owner: nothing to say)
                if unit_enabled "$u"; then
                    warn "The power saving does not work completely (the NAS only uses a little more power)." "The reason: journalctl -u nas-cpu-power"
                fi ;;
            *) fail "${u} is not running." "systemctl status ${u}" ;;
        esac
    fi
done
for u in docker smbd; do
    unit_exists "${u}.service" || continue
    dropins="$(systemctl show -p DropInPaths --value "${u}.service" 2>/dev/null || true)"
    if [[ "$dropins" == *10-nas-pool.conf* ]]; then ok "${u}: pool guard in effect (starts only with the mounted pool)."
    else warn "${u}: pool guard 10-nas-pool.conf is not in effect." "Run step 03 again: bash 03-setup-services-docker.sh"; fi
done
if have nas-smart; then
    smart_out="$(nas-smart check 2>/dev/null || true)"
    if [[ -z "$smart_out" ]]; then
        warn "nas-smart check gave no answer." "nas-smart status"
    fi
    while IFS=$'\t' read -r lvl msg hnt; do
        [[ -n "$lvl" && -n "$msg" ]] || continue
        set -- ; [[ -n "$hnt" ]] && set -- "$hnt"
        case "$lvl" in
            OK)   ok "$msg" ;;
            INFO) info "$msg" "$@" ;;
            WARN) warn "$msg" "$@" ;;
            FAIL) fail "$msg" "$@" ;;
        esac
    done <<<"$smart_out"
elif unit_active smartmontools.service || unit_active smartd.service; then
    info "smartd runs, but step 09 is not installed (no per-disk health check)." "bash 09-smart-monitoring.sh"
else
    warn "S.M.A.R.T. monitoring is off: worn or failing disks go unnoticed." "bash 09-smart-monitoring.sh"
fi

# =============================== 5. Firewall ==================================
section "5. Firewall"
if ! have nas-firewall; then
    info "NAS firewall not installed (step 04)."
else
    if have nft && nft list table inet nasfw >/dev/null 2>&1; then ok "Firewall rules are loaded (table inet nasfw)."
    else fail "Firewall rules are NOT loaded: the NAS is open and has full Internet access." "systemctl restart nas-firewall; nas-firewall status   (if step 04 was not confirmed with KEEP: run step 04 again)"; fi
    unit_enabled nas-firewall.service || fail "nas-firewall.service is not enabled at boot." "Run step 04 again and confirm it with KEEP: bash 04-setup-firewall.sh"
    if unit_enabled nftables.service || unit_active nftables.service; then
        fail "Debian's nftables.service is enabled: whenever it (re)starts it deletes ALL rules (yours and Docker's)." \
            "systemctl disable nftables.service   (no --now: stopping it also flushes), then: systemctl restart nas-firewall docker"
    else
        ok "Debian's nftables.service is not enabled."
    fi
    # (nas-firewall stops with an error when it cannot use its settings file,
    # for example after a slip in a hand edit: the rules loaded now stay, but
    # they would not load again at the next restart.)
    if ! st="$(nas-firewall status --brief 2>&1)"; then
        st="${st%%$'\n'*}"
        fail "nas-firewall stops with an error; at the next restart the firewall rules would not load: ${st#nas-firewall: }" \
            "When ${FW_CONF} is corrected: nas-firewall reload   (if the file is missing: run step 04 again)"
    elif [[ "$st" == *"Internet:  OPEN"* ]]; then
        warn "The Internet is still OPEN." "When the updates are done: nas-internet off"
    elif [[ "$st" == *BLOCKED* ]]; then
        ok "Internet is blocked again."
    fi
    # (LAN_V4 is tested only where the rules are built, so the tool is asked
    # for its rules as well; nothing is loaded. An entry it cannot use is left
    # out with a message; with none left the rules do not load. nftables then
    # tests the rules, again without loading them: two networks that overlap
    # pass the tool, and nftables refuses them.)
    if nas-firewall status --brief >/dev/null 2>&1; then
        if ! st="$(nas-firewall render offline 2>&1 >/dev/null)"; then
            st="${st##*$'\n'}"
            fail "nas-firewall cannot build its rules; at the next restart the firewall rules would not load: ${st#nas-firewall: }" \
                "When ${FW_CONF} is corrected: nas-firewall reload"
        elif have nft && ! nft_msg="$(nas-firewall render offline 2>/dev/null | nft -c -f - 2>&1)"; then
            nft_msg="${nft_msg%%$'\n'*}"
            fail "nftables refuses the rules nas-firewall builds (${nft_msg#*Error: }); at the next restart the firewall rules would not load." \
                "Correct ${FW_CONF} (two networks in LAN_V4 that overlap are refused), then: nas-firewall reload"
        fi
        if [[ "$st" == *"ignoring LAN_V4 entry "* ]]; then
            st="${st#*ignoring LAN_V4 entry }"
            fail "nas-firewall leaves out the LAN_V4 entry ${st%%$'\n'*}: once the rules load again, that network cannot reach the NAS." \
                "Correct LAN_V4 in ${FW_CONF}, then: nas-firewall reload"
        fi
    fi
    # The setting is read as text, never run: ALLOW_IPV6="yes", 'yes' or yes.
    allow_v6="$(sed -n "s/^[[:blank:]]*ALLOW_IPV6=[\"']\{0,1\}\([a-z]*\).*/\1/p" "$FW_CONF" 2>/dev/null | tail -n 1)"
    allow_v6="${allow_v6:-no}"
    if [[ "$allow_v6" == "no" ]]; then
        v6_ifs="$(ip -6 -o addr show 2>/dev/null | awk '$2 != "lo" { print $2 }' | sort -u | tr '\n' ' ')"
        if [[ -z "$v6_ifs" ]]; then ok "IPv6 is still off on all network interfaces."
        else warn "IPv6 is active again on: ${v6_ifs}(the firewall still drops it)." \
            "Network > Interfaces > (edit) > IPv6 > Method = Disabled, or run step 04 again."; fi
    fi
fi

# ============================= 6. Admin access ================================
section "6. Admin access"
if have sshd; then
    if ! T="$(sshd -T 2>/dev/null)"; then
        fail "'sshd -T' fails: the SSH configuration is invalid; SSH will not start again after a restart." \
            "sshd -t   shows the error. Do not log out before it is fixed."
    else
        pa="$(awk '$1 == "passwordauthentication" { print $2 }' <<<"$T")"
        prl="$(awk '$1 == "permitrootlogin" { print $2 }' <<<"$T")"
        akf="$(awk '$1 == "authorizedkeysfile" { $1 = ""; sub(/^ /, ""); print }' <<<"$T")"
        if [[ "$pa" != "no" ]]; then
            info "SSH accepts passwords (step 08 offers key-only login)."
        elif [[ "$prl" == "no" ]]; then
            info "SSH is key-only; root may not log in over SSH."
        else
            reads_root=0
            for f in $akf; do
                f="${f//%h//root}"; f="${f//%u/root}"; f="${f//%%/%}"
                [[ "$f" == /* ]] || f="/root/${f}"
                if [[ "$f" == "/root/.ssh/authorized_keys" ]]; then reads_root=1; fi
            done
            if (( reads_root == 0 )); then
                fail "SSH is key-only, but sshd no longer reads /root/.ssh/authorized_keys: root cannot log in over SSH." \
                    "Keep this session open. sshd now reads: ${akf}" \
                    "Copy the key there (%u = root, %h = /root), or allow passwords in Services > SSH for now."
            elif [[ -s "$ROOT_KEYS" ]] && ssh-keygen -l -f "$ROOT_KEYS" >/dev/null 2>&1; then
                ok "SSH is key-only and still reads root's key file."
            else
                fail "SSH is key-only, but ${ROOT_KEYS} holds no valid key." \
                    "Keep this session open and add your public key there (or run step 08 again)."
            fi
        fi
    fi
fi
if have omv-rpc; then
    wg="$(omv-rpc -u admin WebGui getSettings '{}' 2>/dev/null | pyj 'print("%s %s %s" % (str(d.get("enablessl")).lower(), str(d.get("forcesslonly")).lower(), d.get("sslport", 443)))' 2>/dev/null || true)"
    read -r ssl force port <<<"${wg:-? ? 443}"
    if [[ "$ssl" == "true" ]]; then
        code="$(curl -ks -o /dev/null -m 5 -w '%{http_code}' "https://127.0.0.1:${port}/" 2>/dev/null || true)"
        redirect=""; [[ "$force" == "true" ]] && redirect=", http redirected"
        if [[ "$code" == "200" ]]; then ok "Web UI answers on https (port ${port}${redirect})."
        else fail "Web UI does not answer on https://127.0.0.1:${port}/ (HTTP ${code:-none})." \
            "systemctl status nginx; at the console: omv-firstaid (web control panel) restores access."; fi
    elif [[ "$ssl" == "false" ]]; then
        warn "Web UI runs on plain http (step 08 enables https)."
    fi
fi

# ================================ 7. OMV ======================================
section "7. OMV configuration"
if [[ -e "$OMV_DIRTY" ]]; then
    # (A list that cannot be read - cut off or emptied by a power loss - must
    # not pass for "none pending". OMV 8.8 itself answers such a file with an
    # error instead of the yellow banner, also an empty one; the remedy below
    # was tried with it: the deploy runs through, and without the file OMV
    # counts nothing as pending.)
    if ! dirty="$(pyj 'print(" ".join(str(x) for x in d)) if isinstance(d, (list, dict)) else sys.exit(3)' < "$OMV_DIRTY" 2>/dev/null)"; then
        warn "OMV's list of pending changes cannot be read (${OMV_DIRTY} is damaged or empty); the web UI reports an error for it." \
            "omv-salt stage run deploy   (applies everything), then delete the file: rm ${OMV_DIRTY}"
    elif [[ -n "$dirty" ]]; then
        warn "Pending OMV changes (yellow banner): ${dirty}" "Apply them in the web UI, then run this check again."
    else ok "No pending OMV changes."; fi
elif [[ -d /var/lib/openmediavault ]]; then
    ok "No pending OMV changes."
fi
if have omv-confdbadm; then
    cron_json="$(omv-confdbadm read conf.system.cron.job 2>/dev/null || true)"
    wanted=()
    if have nas-firewall; then
        wanted+=("/usr/local/sbin/nas-internet on" "/usr/local/sbin/nas-internet off" "/usr/local/sbin/nas-internet status")
    fi
    if have nas-backup; then wanted+=("/usr/local/sbin/nas-backup start" "/usr/local/sbin/nas-backup status"); fi
    if [[ -x "$INSTALL_PATH" ]]; then wanted+=("$INSTALL_PATH"); fi
    missing=""; undeployed=""
    for c in "${wanted[@]}"; do
        [[ -n "$c" ]] || continue
        uuid="$(printf '%s' "$cron_json" | pyj "
c = '$c'
for r in rows:
    if isinstance(r, dict) and (r.get('command') == c or str(r.get('command', '')).startswith(c + ' ')):
        print(r.get('uuid', '')); break" 2>/dev/null || true)"
        if [[ -z "$uuid" ]]; then missing+="'${c##*/}' "
        elif [[ -d "$OMV_CRON_DIR" && ! -e "${OMV_CRON_DIR}/userdefined-${uuid}" ]]; then undeployed+="'${c##*/}' "; fi
    done
    if (( ${#wanted[@]} == 0 )); then :
    elif [[ -z "$missing$undeployed" ]]; then ok "Scheduled Tasks of the NAS tools are present (System > Scheduled Tasks)."
    else
        [[ -z "$missing" ]] || warn "Scheduled Tasks missing: ${missing}" \
            "nas-internet: bash 04-setup-firewall.sh --gui-tasks$(have nas-backup && echo '   nas-backup: bash install-nas-backup.sh')   this check: nas-after-update --install"
        [[ -z "$undeployed" ]] || warn "Scheduled Tasks not deployed (Run will not work): ${undeployed}" "omv-salt deploy run cron"
    fi
fi

# ============================== 8. Snapshots ==================================
section "8. Snapshots, Previous Versions, scrub"
ZFS_PLUGIN="$(pkg_ver openmediavault-zfs)"
if [[ -n "$ZFS_PLUGIN" ]]; then
    tested="$(sed -n 's/.*plugin=//p' "$SELFTEST_OK" 2>/dev/null | tail -n 1)"
    if [[ "$tested" == "$ZFS_PLUGIN" ]]; then
        ok "Snapshot pruning was tested with this ZFS plugin version (${ZFS_PLUGIN})."
    elif [[ -n "$tested" || -e "$SELFTEST_OK" ]]; then
        warn "The ZFS plugin is ${ZFS_PLUGIN}, the pruning self-test ran with ${tested:-no version}." \
            "Run step 07 again: bash 07-zfs-snapshot-jobs.sh  (it re-tests and re-checks Previous Versions)"
    else
        info "No pruning self-test recorded (no snapshot jobs configured?)."
    fi
fi

NOW="$(date +%s)"
if have omv-confdbadm && have zfs && zpool list -H "$ZFS_POOL" >/dev/null 2>&1; then
    jobs="$(omv-confdbadm read conf.service.zfs.snapshotjob 2>/dev/null | pyj '
for r in rows:
    if isinstance(r, dict) and str(r.get("comment", "")).startswith("nas-setup:") and "self-test" not in str(r.get("comment", "")):
        print("%s|%s|%s|%s" % (r.get("uuid", ""), str(r.get("enable")).lower(), r.get("dataset", ""), r.get("prefix", "")))' 2>/dev/null || true)"
    if [[ -z "$jobs" ]]; then
        if (( CONF_OK )) && [[ -z "$(nas_snap_jobs)" ]]; then
            info "nas.conf wants no snapshot jobs."
        else
            warn "No snapshot jobs from step 07 found (Storage > zfs > Snapshot Jobs)." "bash 07-zfs-snapshot-jobs.sh"
        fi
    else
        cron_text="$(cat /etc/cron.d/* "${OMV_CRON_DIR}"/* 2>/dev/null || true)"
        n=0; stale=""; disabled=""; notcron=""; pending=""
        while IFS='|' read -r uuid en ds pfx; do
            [[ -n "$uuid" ]] || continue
            n=$((n + 1))
            if [[ "$en" != "true" ]]; then disabled+="${ds#*/}:${pfx%_} "; continue; fi
            # One line of the crontab must hold the job, as step 07 tests it: its
            # uuid, or its dataset (as a whole name: the line of tank/photos2 is
            # not the one of tank/photos) together with its prefix.
            incron=0
            while IFS= read -r cline; do
                [[ "$cline" == \#* ]] && continue
                if [[ "$cline" == *"$uuid"* ]] ||
                   [[ "$cline" =~ (^|[^A-Za-z0-9_.:/-])"$ds"([^A-Za-z0-9_.:/-]|$) && "$cline" == *"$pfx"* ]]; then
                    incron=1
                    break
                fi
            done <<<"$cron_text"
            (( incron )) || notcron+="${ds#*/}:${pfx%_} "
            case "$pfx" in
                hourly_) max=$((2 * 3600)) ;; daily_) max=$((26 * 3600)) ;;
                weekly_) max=$((8 * 86400)) ;; monthly_) max=$((32 * 86400)) ;; *) continue ;;
            esac
            newest="$(zfs list -Hp -t snapshot -o name,creation -s creation -d 1 "$ds" 2>/dev/null | awk -v p="@${pfx}" 'index($1, p) { t = $2 } END { print t }')"
            if [[ -z "$newest" ]]; then
                # A job step 07 created less than one interval ago is not due yet
                # (weekly: next Monday, monthly: the 1st).
                created="$(awk -F'|' -v d="$ds" -v p="$pfx" '$1 == d && $2 == p { t = $3 } END { print t }' "$SNAPJOBS_CREATED" 2>/dev/null || true)"
                if [[ "$created" =~ ^[0-9]+$ ]] && (( NOW - created <= max )); then
                    pending+="${ds#*/}:${pfx%_} "
                else
                    stale+="${ds#*/}:${pfx%_}(none yet) "
                fi
            elif (( NOW - newest > max )); then stale+="${ds#*/}:${pfx%_}($(age_text $((NOW - newest))) old) "; fi
        done <<<"$jobs"
        ok "${n} snapshot jobs from step 07 are configured."
        [[ -z "$disabled" ]] || warn "Snapshot jobs disabled: ${disabled}" "Storage > zfs > Snapshot Jobs, or run step 07 again."
        [[ -z "$notcron" ]] || fail "Snapshot jobs not in the crontab (they never run): ${notcron}" "omv-salt deploy run zfscron   or: bash 07-zfs-snapshot-jobs.sh"
        if [[ -z "$stale" ]]; then ok "Every snapshot job has run on time${pending:+ (new, not due yet: ${pending% })}."
        else warn "Snapshots overdue: ${stale}" "grep -i snapshot /var/log/syslog; run a job by hand: Storage > zfs > Snapshot Jobs > Run"; fi
        # Step 07's catch-up: a job missed while the NAS was off runs afterwards.
        if ! unit_enabled nas-snapshot-catchup.service || ! unit_enabled nas-snapshot-catchup.timer; then
            warn "Snapshots missed while the NAS was off are not taken afterwards (nas-snapshot-catchup is not enabled)." "bash 07-zfs-snapshot-jobs.sh"
        elif systemctl is-failed --quiet nas-snapshot-catchup.service; then
            warn "The last catch-up of missed snapshots failed." "journalctl -u nas-snapshot-catchup"
        else
            ok "Snapshots missed while the NAS was off are taken afterwards (nas-snapshot-catchup)."
        fi
    fi
fi

# Snapshot names in UTC (step 07, Previous Versions on): the ZFS plugin's
# script is diverted to .distrib and a stand-in starts it with TZ=UTC.
SNAP_TOOL=/usr/sbin/omv-zfs-snapshot
if have dpkg-divert && [[ "$(dpkg-divert --truename "$SNAP_TOOL" 2>/dev/null)" == "${SNAP_TOOL}.distrib" ]]; then
    if grep -qsF "nas-setup: snapshot names in UTC" "$SNAP_TOOL" && [[ -x "${SNAP_TOOL}.distrib" ]]; then
        ok "Snapshot names in UTC: the ZFS plugin's script runs through the stand-in of step 07."
    else
        fail "The ZFS plugin's script is diverted, but the stand-in of step 07 is missing or changed: snapshot jobs fail or name in local time." \
            "Run step 07 again: bash 07-zfs-snapshot-jobs.sh"
    fi
fi

# Previous Versions: does shadow:format still describe the plugin's snapshot names?
verify_stamp() {   # verify_stamp EPOCH STAMP FORMAT LOCALTIME(yes|no)
    local off t
    for off in 0 -1 -2 -3 -4 -5 1 2 3 4 5 -60 60; do
        t=$(( $1 + off ))
        if [[ "$4" == "yes" ]]; then [[ "$(date -d "@${t}" +"$3")" == "$2" ]] && return 0
        else [[ "$(date -u -d "@${t}" +"$3")" == "$2" ]] && return 0; fi
    done
    return 1
}
if have testparm && have zfs && zpool list -H "$ZFS_POOL" >/dev/null 2>&1; then
    shares="$(testparm -s 2>/dev/null | awk '
        function flush() { if (s != "" && index(tolower(v), "shadow_copy2")) print s "|" p "|" f "|" l }
        /^\[/ { flush(); s = $0; gsub(/[][]/, "", s); p = v = f = l = ""; next }
        { line = $0; sub(/^[ \t]+/, "", line); i = index(line, " = "); if (!i) next
          k = tolower(substr(line, 1, i - 1)); val = substr(line, i + 3)
          if (k == "path") { p = val; if (p != "/") sub(/\/+$/, "", p) } else if (k == "vfs objects") v = val
          else if (k == "shadow:format") f = val; else if (k == "shadow:localtime") l = tolower(val) }
        END { flush() }')"
    if [[ -z "$shares" ]]; then
        info "Previous Versions is not enabled on any share (step 07, PREVIOUS_VERSIONS=yes)."
    else
        good=""; bad=""; nosnap=""; shifted=""; nods=""
        while IFS='|' read -r share path fmt lt; do
            [[ -n "$share" ]] || continue
            [[ "$lt" == "yes" || "$lt" == "true" ]] && lt=yes || lt=no
            ds="$(zfs list -H -o name,mountpoint 2>/dev/null | awk -F'\t' -v m="$path" '$2 == m { print $1; exit }')"
            if [[ -z "$ds" ]]; then nods+="${share} "; continue; fi
            # The newest snapshot of step 07's schedules (one made by hand, such
            # as @before_update, does not carry the plugin's name format).
            line="$(zfs list -Hp -t snapshot -o name,creation -s creation -d 1 "$ds" 2>/dev/null | awk -F'\t' '$1 ~ /@(hourly|daily|weekly|monthly)_/ { l = $0 } END { print l }')"
            if [[ -z "$line" ]]; then nosnap+="${share} "; continue; fi
            snap="${line%%$'\t'*}"; epoch="${line##*$'\t'}"
            short="${snap#*@}"; stamp="_${short#*_}"
            if verify_stamp "$epoch" "$stamp" "$fmt" "$lt"; then good+="${share} "
            elif [[ "$lt" == no ]] && verify_stamp "$epoch" "$stamp" "$fmt" yes; then shifted+="${share} "
            else bad+="${share}(${short} vs format '${fmt}') "; fi
        done <<<"$shares"
        [[ -z "$good" ]] || ok "Previous Versions matches the snapshot names on: ${good}"
        [[ -z "$nosnap" ]] || info "Previous Versions: no snapshot yet to compare on ${nosnap}"
        [[ -z "$nods" ]] || info "Previous Versions: not compared on ${nods}(its folder is not a ZFS dataset)"
        [[ -z "$shifted" ]] || warn "Previous Versions shows the times shifted by the time zone on: ${shifted}(snapshot names in local time)" \
            "Run step 07 again: bash 07-zfs-snapshot-jobs.sh  (it names the snapshots in UTC)"
        [[ -z "$bad" ]] || fail "Previous Versions no longer matches the snapshot names: ${bad}" \
            "The ZFS plugin names snapshots differently now; Windows shows no versions. Run: bash 07-zfs-snapshot-jobs.sh"
    fi
fi

# last_scrub STATUS: when did the last scrub finish? STATUS is what "zpool
# status" prints (LC_ALL=C). Answers with a Unix time, "running", "never" (none
# yet, or it was paused or canceled) or nothing (a line it does not understand).
# A resilver takes the scrub's place in that text and counts as one; when two
# lines are there (a rebuild has its own), the newest date counts.
last_scrub() {
    local line t newest=0
    [[ -n "$1" ]] || return 0
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*(scan|scrub):[[:space:]]+(.*)$ ]] || continue
        line="${BASH_REMATCH[2]}"
        case "$line" in
            "scrub in progress "* | "resilver"*" in progress "*) echo running; return 0 ;;
            "none requested"* | "scrub paused "* | "scrub canceled "* | "resilver"*" canceled "*) ;;
            "scrub repaired "*" on "*[0-9][0-9][0-9][0-9] | "resilvered "*" on "*[0-9][0-9][0-9][0-9])
                t="$(LC_ALL=C date -d "${line##* on }" +%s 2>/dev/null)" || return 0
                if (( t > newest )); then newest="$t"; fi ;;
            *) return 0 ;;
        esac
    done <<<"$1"
    if (( newest > 0 )); then echo "$newest"; else echo never; fi
}
# Scrub: exactly one schedule (as in nas-summary), and it runs.
if have zpool && zpool list -H "$ZFS_POOL" >/dev/null 2>&1; then
    scrubs=0
    if [[ -r "$OMV_CONFIG" ]]; then
        scrubs="$(python3 -I - "$ZFS_POOL" "$OMV_CONFIG" <<'PY' 2>/dev/null || echo 0
import sys, xml.etree.ElementTree as ET
pool = sys.argv[1]
root = ET.parse(sys.argv[2]).getroot()
print(sum(1 for j in root.findall("services/zfs/scrubjobs/job")
          if (j.findtext("enable") or "0") == "1" and (j.findtext("pool") or "") in ("*", pool)))
PY
)"
    fi
    unit_enabled "zfs-scrub-monthly@${ZFS_POOL}.timer" && scrubs=$((scrubs + 1))
    deb="$(grep -Es '^[^#].*zfs-linux/scrub' /etc/cron.d/zfsutils-linux 2>/dev/null || true)"
    if [[ -n "$deb" && "$(zfs get -H -o value org.debian:periodic-scrub "$ZFS_POOL" 2>/dev/null)" != "disable" ]]; then
        scrubs=$((scrubs + 1))
    fi
    case "$scrubs" in
        1) ok "Exactly one scrub schedule." ;;
        0) fail "No scrub schedule: the pool is never checked." "bash 02-setup-zfs-native-crypto.sh --refresh" ;;
        *) warn "${scrubs} scrub schedules (should be one)." "bash 02-setup-zfs-native-crypto.sh --refresh" ;;
    esac
    # Cron skips a job that is due while the NAS is off, and nothing makes up
    # for it. Without a finished scrub the age of the pool counts. A line that is
    # not understood, or a date in the future: nothing is said.
    scrub_at="$(last_scrub "$(LC_ALL=C zpool status "$ZFS_POOL" 2>/dev/null)")"
    scrub_ok="The last scrub (or resilver) finished"; scrub_old="$scrub_ok"
    if [[ "$scrub_at" == "never" ]]; then
        scrub_at="$(zfs get -Hp -o value creation "$ZFS_POOL" 2>/dev/null)"
        scrub_ok="No scrub is due yet: the pool was created"
        scrub_old="No finished scrub is known (none yet, or the last one was paused or canceled); the pool was created"
    fi
    if [[ "$scrub_at" == "running" ]]; then
        ok "A scrub (or resilver) is running."
    elif (( scrubs > 0 )) && [[ "$scrub_at" =~ ^[0-9]+$ ]] && (( scrub_at <= NOW )); then
        if (( NOW - scrub_at <= 40 * 86400 )); then
            ok "${scrub_ok} $(age_text $((NOW - scrub_at))) ago."
        else
            warn "${scrub_old} $(age_text $((NOW - scrub_at))) ago: damage that ZFS could still repair goes unnoticed." \
                "Start one now: zpool scrub ${ZFS_POOL}   (the NAS stays usable)" \
                "The job is skipped when the NAS is off: choose an hour when it is on, in Storage > zfs > Scrub Jobs"
        fi
    fi
fi

# ================================ 9. Other ====================================
section "9. Other"
gov="$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>/dev/null || true)"
if [[ -n "$gov" ]]; then ok "CPU governor: ${gov}."; fi   # (which one is the owner's decision)
if have sanoid; then
    if unit_enabled sanoid.timer || unit_active sanoid.timer; then
        warn "sanoid.timer is on again (a package update?). Snapshots are the OMV jobs' job here." "systemctl disable --now sanoid.timer"
    else ok "sanoid's own timer is off."; fi
fi
if have nas-backup; then
    if unit_enabled nas-backup.timer; then ok "nas-backup.timer is enabled."
    else warn "nas-backup.timer is not enabled: no nightly backup." "systemctl enable --now nas-backup.timer"; fi
fi
if have docker && unit_active docker.service; then
    ps_status="$(docker ps -a --filter label=com.docker.compose.service=photostructure --format '{{.Status}}' 2>/dev/null | head -n 1)"
    if [[ -z "$ps_status" ]]; then
        # nas.conf wants it, but it has no container: it was never started
        # ("skip" at step 03's question when it could not be downloaded, or at
        # the master's), or it was taken down. A note, not a warning: nas.conf
        # cannot say that it was left out on purpose, and a warning would
        # then never go away (exit code 1, the weekly note on the phone).
        if (( CONF_OK )) && [[ "${PHOTOSTRUCTURE:-}" == "yes" ]]; then
            info "No PhotoStructure container found, although nas.conf wants it (never started, or taken down)." \
                "Start it: nas add   (step 03 again: press Enter at its questions; it opens the Internet by itself for the download)" \
                "Or: nas internet on, then in the web UI: Services > Compose > Files > select it > Up"
        fi
    elif [[ "$ps_status" == Up* ]]; then ok "PhotoStructure is running."
    else warn "PhotoStructure is not running (${ps_status})." "Services > Compose > Files > select it > Up"; fi
fi
if (( CONF_OK )) && [[ "${NOTIFY:-}" == "android" || "${NOTIFY:-}" == "iphone" ]]; then
    ntfy_port="$(awk 'index($0, "listen-http:") == 1 { v = $2; gsub(/"/, "", v); sub(/.*:/, "", v); print v; exit }' "$NTFY_YML" 2>/dev/null)"
    [[ "$ntfy_port" =~ ^[0-9]+$ ]] || ntfy_port=2586
    if unit_active ntfy.service &&
       [[ "$(curl -fsS -m 5 "http://127.0.0.1:${ntfy_port}/v1/health" 2>/dev/null || true)" == *'"healthy":true'* ]]; then
        ok "The ntfy server of the phone notifications answers."
    else
        fail "The ntfy server does not answer: the phone gets no messages." \
            "systemctl status ntfy   (set it up again: nas notify setup)"
    fi
    # The phone asks at the address in server.yml (compared as in nas-notify).
    ntfy_host="$(awk 'index($0, "base-url:") == 1 { v = $2; gsub(/"/, "", v); print v; exit }' "$NTFY_YML" 2>/dev/null)"
    ntfy_host="${ntfy_host#*://}"; ntfy_host="${ntfy_host%%[:/]*}"
    if [[ "$ntfy_host" =~ ^[0-9.]+$ && "$(ip -4 -o addr show 2>/dev/null)" != *" ${ntfy_host}/"* ]]; then
        warn "The NAS is no longer at ${ntfy_host}, the address that the phone uses: the phone gets no messages." \
            "Give the NAS this address again in the router (a fixed one): the phone then needs nothing new." \
            "Or: nas notify setup, then subscribe the phone again (nas notify phone)"
    fi
    if unit_enabled nas-notify.timer; then ok "The daily check for the phone is on (nas-notify.timer)."
    else warn "nas-notify.timer is off: no daily check, no weekly note on the phone." "nas notify setup"; fi
    if [[ -x "$ZEDLET" ]]; then ok "ZFS events go to the phone (${ZEDLET##*/})."
    else warn "ZFS events no longer go to the phone (${ZEDLET} is missing)." "nas notify setup"; fi
elif (( CONF_OK )) && [[ -z "${NOTIFY:-}" ]]; then
    info "No phone notifications yet (step 10 of the setup)." "Set them up: nas notify setup"
fi

# ================================ Summary =====================================
if [[ "${NAS_CHECK_NO_RECORD:-0}" != "1" ]] &&
   { [[ -d "$STATE_DIR" ]] || install -d -m 0700 "$STATE_DIR" 2>/dev/null; }; then
    printf '%s\n' "$CURRENT_VERSIONS" > "$VERSIONS_FILE" 2>/dev/null || true
fi

printf '\nResult: %d OK, %d warning(s), %d problem(s).\n' "$N_OK" "$N_WARN" "$N_FAIL"
if (( N_FAIL > 0 )); then
    printf 'Problems:\n'; printf '  - %s\n' "${FAIL_LIST[@]}"
    printf 'Fix these before rebooting or logging out.\n'
    exit 2
elif (( N_WARN > 0 )); then
    printf 'Warnings:\n'; printf '  - %s\n' "${WARN_LIST[@]}"
    exit 1
fi
printf 'Everything looks as it did before the update.\n'
exit 0
