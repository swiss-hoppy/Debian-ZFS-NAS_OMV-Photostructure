#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# 00-install-all.sh: runs Steps 01-10 in order, reboots where required and
# finishes with the setup summary (/root/NAS-SETUP-SUMMARY.txt). (2027-01_01)
#
# Before: install Debian 13 yourself (no desktop, with the SSH server, a root
# password) and copy this folder to the NAS, e.g. with scp into the home of
# the account made while installing Debian. The setup runs as root from
# /root/nas-setup: started by another account, it asks for root's password
# (su; a member of the group sudo: sudo and their own password) and starts
# again as root. Started from a folder outside /root - a home folder (step 05
# deletes the installer account's home), /tmp or /var/tmp, a shared folder, a
# USB stick - it moves its files - the scripts, the release file, README.md,
# LICENSE and nas.conf - to /root/nas-setup and goes on from there: the nas
# command later starts this script from its folder as root, so that folder
# must be one that only root can write.
#
# Usage (from this folder, as root or as the account from the installation):
#   bash 00-install-all.sh                 run / continue the setup
#   bash 00-install-all.sh --details       the same, with all technical output
#                                          on the screen (kept until the setup
#                                          is complete)
#   bash 00-install-all.sh --status        show progress only
#   bash 00-install-all.sh --rerun 03      run step 01 or 03-10 again (03: add
#                                          users and shared folders; 07: change
#                                          the snapshot plan; 10: the phone)
#
# It shows a picture of the progress and, on pages of their own, its questions
# (nas-screen.sh); the technical output is in the logs. With --details, or on a
# terminal that cannot show the picture, everything is printed as it comes.
#
# The steps ask what they need when they run: NEW or IMPORT, the name in the
# login banner and the host name (first run), the pool and its disks (02), the
# users with their passwords, the shared folders with their recordsize and
# access, and the apps (03), the firewall's LAN (04), the snapshot plan (07),
# the admin password, HTTPS and SSH keys (08), the phone for notifications
# (10); typed confirmations: DESTROY (02), KEEP (04, 08), REMOVE (05).
# The answers are kept in nas.conf next to this script, in
# /etc/nas-setup/nas.conf (for the tools nas, nas-summary, nas-after-update)
# and on the pool (<pool mount>/.nas-setup/nas.conf); after an OS reinstall
# the copy on the pool is offered, and after step 02 the host name it records.
# Passwords are never stored.
#
# After steps 01 and 02 it asks "Reboot now?"; answering y reboots at once.
# After each reboot simply log in as root again: you are asked whether to
# continue (or run this script). Progress: /var/lib/nas-setup/state.
# Logs: /var/log/nas-setup/ (one per step and, with the progress screen, one of
# this script: 00-...log).
#
# For everyday use it installs the command "nas": the NAS at a glance, checks,
# updates, earlier versions of files from the snapshots, the encryption key,
# the phone notifications (nas help lists them all).
#
# Over SSH, the login prompt starts the setup inside tmux (if installed): when
# the connection drops, log in again and you are back in the running setup.
# Only one setup runs at a time (lock: /run/lock/nas-setup.lock).
#
# On a system that was (partly) set up by hand, finished steps are detected.
# The first run asks NEW (step 02 creates a new pool) or IMPORT (Debian was
# reinstalled: step 02 imports the existing pool and asks for the key's backup
# and its passphrase); IMPORT is proposed when the disks hold a ZFS pool, and
# step 02 asks again before it starts. Step 02 is NEVER run in its destructive
# mode when a pool already exists: disks with a pool need WIPE typed.
#
# Kernel: the Proxmox kernel (prebuilt ZFS module) is the default. If it is not
# the running kernel, it is installed without asking - or an installation that
# did not complete is finished (package, initrd, GRUB's menu and default) - and
# the script requests a reboot. If a reboot still starts another kernel, it says
# why. It stops before step 01 while UEFI Secure Boot is on (Debian's boot
# loader refuses the Proxmox kernel). NAS_KERNEL=debian keeps the Debian kernel
# (DKMS); remembered.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------

# Started as "sh 00-install-all.sh"? Everything below needs bash.
if [ -z "${BASH_VERSION:-}" ]; then
    echo "Please start this script with bash:  bash $0" >&2
    exit 1
fi

set -Eeuo pipefail
IFS=$'\n\t'

# (The real folder, not a link to it: the test below - is it root's own? -
# and the folder the tools start this script from later must mean the files
# themselves.)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
STATE_DIR=/var/lib/nas-setup
STATE_FILE="${STATE_DIR}/state"
NO_RESTART="${STATE_DIR}/no-restart"   # written by step 01: the next start would fail (offer_reboot)
LOG_DIR=/var/log/nas-setup
HINT_FILE=/etc/profile.d/zz-nas-setup-resume.sh
ENV_FILE=/etc/profile.d/nas-setup-env.sh
SUMMARY_BIN=/usr/local/sbin/nas-summary
BANNER_BIN=/usr/local/sbin/nas-banner
NAS_BIN=/usr/local/sbin/nas
KEY_BIN=/usr/local/sbin/nas-key
NOTIFY_BIN=/usr/local/sbin/nas-notify
BANNER_HOOK=/etc/profile.d/zz-nas-banner.sh
MOTD_FILE=/etc/motd
MOTD_DEBIAN=/usr/share/base-files/motd
MOTD_UNAME=/etc/update-motd.d/10-uname
LIB_DIR=/usr/local/lib/nas-setup
HOSTS_FILE=/etc/hosts
SELFTEST_OK="${STATE_DIR}/snapjob-selftest-ok"
UNITS_VERSION="v6.0"   # raised only when existing systems must run steps again

NAS_KERNEL="${NAS_KERNEL:-}"          # proxmox (default) | debian; see "Kernel" above
STEPS=(01 02 03 04 05 06 07 08 09 10)
CONF_LOADED=0
SMB_USERS=(); DATASETS=()
DETAILS=0          # 1: no progress screen (--details)
NAS_SCREEN=""      # its folder, while there is one (nas-screen.sh)
WAS_COMPLETE=0     # 1: a run on a finished NAS (nas add, an update, --rerun)
LAST_LOG_FD=""     # the log of the last step, open for reading
STEP_SHOWN=""      # the step the picture shows between the steps, if not the next one
END_SAID=0         # 1: the screen says why the setup ends (see finish)

declare -A STEP_FILE=(
    [01]="01-prepare-debian-omv.sh"
    [02]="02-setup-zfs-native-crypto.sh"
    [03]="03-setup-services-docker.sh"
    [04]="04-setup-firewall.sh"
    [05]="05-remove-installer-user.sh"
    [06]="06-cpu-power.sh"
    [07]="07-zfs-snapshot-jobs.sh"
    [08]="08-harden-admin-access.sh"
    [09]="09-smart-monitoring.sh"
    [10]="10-phone-notifications.sh"
)
OLD_USER="${OLD_USER:-debian}"

# ------------------------------ Messages --------------------------------------
# log: progress; warn: a problem that does not stop the setup; die: stop with
# an error (with the progress screen: see nas_screen_begin in nas-conf.sh).
# banner: a heading between the parts of the setup; with the progress screen the
# title of a new page.
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }
# The heading of a page (or, without the picture, of a part).   banner TITLE [nas_ok|nas_hl]
banner() {
    if [[ -n "$NAS_SCREEN" ]]; then
        screen_step "${STEP_SHOWN:-$(next_step)}" "$LOG_FILE" "$SCREEN_WINDOW"
        nas_talk "$@"
        return 0
    fi
    printf '\n=================================================================\n %s\n=================================================================\n' \
        "$("${2:-nas_say}" "$1")"
}
# The big welcome banner (nas-banner.sh; optional - a missing or failing banner
# never stops the setup). Name: NAS_NAME from nas.conf, else the host name.
show_nas_banner() {
    [[ -r "${SCRIPT_DIR}/nas-banner.sh" ]] || return 0
    (
        # shellcheck disable=SC1091
        # shellcheck source=/dev/null  # a subshell: what it sets stays there
        . "${SCRIPT_DIR}/nas-banner.sh"
        if (( ! CONF_LOADED )) && [[ -n "$(nas_conf_find)" ]]; then nas_conf_load >/dev/null 2>&1; fi
        nas_banner "${NAS_NAME:-${HOSTNAME%%.*}}" "${1:-}"
    ) || true
}
# Ask a yes/no question; the second argument (y or n) is the answer for Enter. An
# end of the input (the connection is gone) is a no.
# Usage: if ask_yn "Reboot now?" y; then ...
ask_yn() {
    local a="" hint="[y/N]"
    [[ "$2" == "y" ]] && hint="[Y/n]"
    nas_talk
    if [[ -n "$NAS_SCREEN" ]]; then nas_drop_keys 0.6; fi   # (see nas_enter)
    IFS=$' \t\n' read -r -p "[?] $1 ${hint} " a || a="${a:-n}"
    NAS_UNREAD=""
    a="${a:-$2}"
    [[ "$a" =~ ^[Yy] ]]
}

# ------------------------------- State file -----------------------------------
# The progress is a list of KEY=value lines in $STATE_FILE (step01=done ...).
# A file is never edited in place: a new one is written and moved over the old
# one, so a power cut cannot leave half a file.

# Print the value of KEY (nothing if it is not set).
state_get() {
    [[ -f "$STATE_FILE" ]] || return 0
    awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$STATE_FILE"
}
# Set KEY to value.
state_set() {
    local tmp
    install -d -m 0700 "$STATE_DIR"
    tmp="$(mktemp "${STATE_DIR}/.state.XXXXXX")"
    {
        # all other keys, then the new value
        [[ -f "$STATE_FILE" ]] && grep -v "^${1}=" "$STATE_FILE" || true
        printf '%s=%s\n' "$1" "$2"
    } > "$tmp"
    mv -f "$tmp" "$STATE_FILE"
}
# Remove KEY.
state_del() {
    [[ -f "$STATE_FILE" ]] || return 0
    local tmp
    tmp="$(mktemp "${STATE_DIR}/.state.XXXXXX")"
    grep -v "^${1}=" "$STATE_FILE" > "$tmp" || true
    mv -f "$tmp" "$STATE_FILE"
}
# Is step NN finished?  Usage: if step_done 03; then ...
step_done() { [[ -n "$(state_get "step$1")" ]]; }
# Is step NN neither finished nor started by this script? (run_step notes a
# start: what a step that did not finish left behind is not a finished step.)
step_untried() { ! step_done "$1" && [[ -z "$(state_get "started$1")" ]]; }
# An ID that changes with every boot: tells whether a reboot has happened.
boot_id()   { cat /proc/sys/kernel/random/boot_id; }
# Is the Debian package installed?  Usage: if pkg_installed openmediavault; then ...
pkg_installed() {
    local st
    st="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)"
    [[ "$st" == *"install ok installed"* ]]
}

# Print which steps are done (--status, and before each part of the setup).
show_status() {
    local n s
    echo "NAS setup progress (${STATE_FILE}):"
    echo "  Configuration: $(
        (( CONF_LOADED )) &&
            echo "${NAS_CONF_FILE} (pool ${POOL_NAME}, ${#NAS_USERS[@]} users, ${#DS_NAMES[@]} shared folders)" ||
            echo "none yet")"
    for n in "${STEPS[@]}"; do
        s="$(state_get "step$n")"
        printf '  Step %s %-32s %s\n' "$n" "${STEP_FILE[$n]}" "${s:-pending}"
    done
    s="$(state_get reboot_after)"
    [[ -n "$s" ]] && echo "  Reboot required after step $s (not done yet)."
    s="$(state_get complete)"
    echo "  Setup complete: ${s:-no}"
}

# ------------------------------ Configuration ---------------------------------
# load_config [FILE]: reads nas.conf and makes it the active configuration.
load_config() {
    nas_conf_require "$@"
    CONF_LOADED=1
    SMB_USERS=("${NAS_USERS[@]}")
    DATASETS=("${DS_NAMES[@]}")
    export ZFS_POOL="$POOL_NAME" ZFS_ROOT="$POOL_MOUNT"
    install_config
}

# The scripts read nas.conf from their folder; the installed tools read
# /etc/nas-setup/nas.conf; the pool keeps a copy for the next OS reinstall
# (not written while HOLD_POOL_COPY is 1 or the state file holds "poolcopy": a
# pool just imported, whose copy is offered first - also when that run stopped
# before it was offered).
HOLD_POOL_COPY=0
POOL_COPY_SAID=0   # (1: the owner has been told in this run that it could not be written)
install_config() {
    local stored
    install -d -m 0700 /etc/nas-setup
    # (Both copies are checked here: behind "ensure_config || true" a command
    # that fails does not stop the script.)
    if [[ "$(readlink -f "$NAS_CONF_FILE")" != "$NAS_CONF_SYSTEM" ]]; then
        _nas_conf_copy "$NAS_CONF_FILE" "$NAS_CONF_SYSTEM" ||
            die "The settings could not be copied to ${NAS_CONF_SYSTEM}, and the tools on this NAS read that copy. Free some space on the disk Debian runs on, then run this script again."
    fi
    {
        echo "# Written by 00-install-all.sh: the pool of this NAS (nas.conf), for the tools."
        echo "export ZFS_POOL='${POOL_NAME}' ZFS_ROOT='${POOL_MOUNT}'"
    } > "$ENV_FILE"
    chmod 0644 "$ENV_FILE"
    if (( ! HOLD_POOL_COPY )) && [[ -z "$(state_get poolcopy)" ]] && command -v zfs >/dev/null 2>&1 &&
       [[ "$(zfs get -H -o value mounted "$POOL_NAME" 2>/dev/null || true)" == "yes" ]]; then
        stored="${POOL_MOUNT}/.nas-setup/nas.conf"
        if ! cmp -s "$NAS_CONF_FILE" "$stored" 2>/dev/null; then
            if _nas_conf_copy "$NAS_CONF_FILE" "$stored"; then
                log "Configuration copied to the pool: ${stored} (used after an OS reinstall)."
            elif (( ! POOL_COPY_SAID )); then
                POOL_COPY_SAID=1
                warn "The copy of your answers on the pool (${stored}) could not be written. It is only needed after an OS reinstall, but the steps that save answers (03, 07, 10) stop while it cannot be written. Free some space on the pool, then run this script again."
            fi
        fi
    fi
}

# ask_hostname: the host name, the NAS's name in your network. Asked once, at
# the first start before OMV is installed (OMV takes the name over; later it
# is changed in the web UI: Network > General) - also when the setup starts
# with a nas.conf or on the disks of an earlier installation. Proposed: the
# name given while installing Debian, or - if that is still Debian's "debian" -
# the banner name in lower case. The answer goes into nas.conf (NAS_HOSTNAME);
# after IMPORT, restore_hostname offers the name the pool's copy recorded.
ask_hostname() {   # ask_hostname [go-on]: go-on = on the page of the question before
    local cur proposal new conv tmp
    pkg_installed openmediavault && return 0
    [[ -z "$(state_get hostname)" ]] || return 0   # asked before
    cur="$(hostname 2>/dev/null || true)"
    cur="${cur%%.*}"
    proposal="$cur"
    if [[ -z "$cur" || "$cur" == "debian" || "$cur" == "localhost" ]]; then
        proposal="$(nas_hostname_from "${NAS_NAME:-}")"
        [[ -n "$proposal" ]] || proposal="${cur:-nas}"
    fi
    if [[ -n "$NAS_SCREEN" && -z "${1:-}" ]]; then banner "The host name of your NAS"; else nas_say ""; fi
    nas_say "The host name is the NAS's name in your network (now: ${cur:-none}): letters,"
    nas_say "digits and - only (a name like \"My NAS\" is turned into my-nas)."
    if [[ "$(state_get poolmode)" == "import" ]]; then
        nas_say "With IMPORT: type the name the NAS had before (it is on the recovery sheet);"
        nas_say "if the pool's configuration recorded it, it is offered again after step 02."
    fi
    while true; do
        nas_ask new "Host name" "$proposal"
        new="${new,,}"
        # (tested as nas.conf tests it: a-z only, in every language of a session)
        ( LC_ALL=C; [[ "$new" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] ) && break
        # "My NAS": proposed as my-nas, Enter takes it.
        conv="$(nas_hostname_from "$new")"
        if [[ -n "$conv" ]]; then
            proposal="$conv"
            nas_say "    As a host name: ${conv} - Enter takes it (or type another)."
        else
            nas_say "    Letters, digits and - (not at the start or the end), at most 63 characters."
        fi
    done
    NAS_HOSTNAME="$new"
    state_set hostname "$new"
    [[ "$new" != "$cur" ]] || return 0

    if ! hostnamectl set-hostname "$new" 2>/dev/null; then
        printf '%s\n' "$new" > /etc/hostname
        hostname "$new"
    fi
    # Debian names the machine on the 127.0.1.1 line of /etc/hosts
    # ("127.0.1.1  debian.lan  debian"): the same line with the new name,
    # keeping the domain if there is one.
    tmp="$(mktemp)"
    awk -v new="$new" '
        $1 == "127.0.1.1" && !done {
            d = ""
            if (index($2, ".") > 0) d = substr($2, index($2, ".") + 1)
            if (d != "") print "127.0.1.1\t" new "." d "\t" new
            else         print "127.0.1.1\t" new
            done = 1
            next
        }
        $1 == "127.0.1.1" { next }
        { print }
        END { if (!done) print "127.0.1.1\t" new }' "$HOSTS_FILE" > "$tmp"
    cat "$tmp" > "$HOSTS_FILE"   # written over the old file: keeps its owner and mode
    rm -f "$tmp"
    HOSTNAME="$new"
    log "Host name: ${new} (was ${cur:-none}; the prompt shows it from the next login)."
}

# First run: a new nas.conf with the defaults (an imported pool keeps its name).
# Only the banner name and the host name are asked here; the steps ask the rest
# when they run.
first_config() {
    local p mp shown="${HOSTNAME%%.*}"   # the name the banner showed so far
    banner "The name of your NAS"
    nas_conf_defaults
    if command -v zpool >/dev/null 2>&1; then
        p="$(zpool list -H -o name 2>/dev/null | head -n 1 || true)"
        if [[ -n "$p" ]]; then
            mp="$(zfs get -H -o value mountpoint "$p" 2>/dev/null || true)"
            POOL_NAME="$p"
            if [[ "$mp" == /* ]]; then POOL_MOUNT="$mp"; else POOL_MOUNT="/${p}"; fi
            log "Pool found: ${POOL_NAME} (mounted at ${POOL_MOUNT})."
        fi
    fi
    nas_ask_name
    ask_hostname go-on
    NAS_CONF_FILE="${SCRIPT_DIR}/nas.conf"
    # (Not to the copy on a pool while step 02 is not done: a pool that is
    # mounted then is the one from before, which the owner can still keep by
    # not typing DESTROY, and its copy holds the previous installation's
    # answers.)
    step_done 02 || NAS_HOLD_POOL_COPY=1
    nas_conf_save || die "Could not write ${NAS_CONF_FILE}."
    unset NAS_HOLD_POOL_COPY
    log "Your answers are kept in ${NAS_CONF_FILE}."
    if [[ -z "$NAS_SCREEN" && "${NAS_NAME,,}" != "${shown,,}" ]]; then show_nas_banner; fi
}

# The disks that hold a ZFS pool, for the messages ("/dev/sdb1 (tank)
# /dev/sdc1 (tank)"); empty if none is recognized. Once ZFS is installed (a
# step 02 that stopped), the pools zpool finds on the disks count as well.
zfs_disks_found() {
    local found
    found="$(nas_zfs_members | awk '{ printf "%s%s ", $1, ($2 != "" ? " (" $2 ")" : "") }')"
    if [[ -z "$found" ]] && command -v zpool >/dev/null 2>&1; then
        found="$({ zpool import 2>/dev/null || true; } | awk '$1 == "pool:" { printf "pool %s ", $2 }')"
    fi
    printf '%s' "$found"
}

# The first page of a new installation: what is going to happen.
welcome() {
    [[ -z "${NAS_WELCOME_SHOWN:-}" && -z "$(state_get poolmode)" && -z "$(nas_conf_find)" ]] || return 0
    if step_done 01 || step_done 02; then return 0; fi
    export NAS_WELCOME_SHOWN=1   # (not again when it starts itself again)
    banner "Welcome"
    cat <<'EOF'
This program makes this computer your NAS, in ten steps. That takes
between half an hour and an hour; most of the time it works alone.

 - It asks some questions. The answer in [brackets] is right for most
   people: press Enter to take it.
 - The NAS restarts twice. You log in again as root and press Enter;
   the setup goes on where it was.
 - No disk is erased before you type the word DESTROY.

Have ready: the disks for your data, connected; and a password manager,
or paper and a pen, for the passwords you are going to choose.

EOF
    if [[ -n "$SCREEN_WINDOW" && -z "${TMUX:-}${STY:-}" ]]; then
        echo "Please leave this window open until the first restart."
        echo
    fi
    echo "Copyright (C) 2026 The nas-setup contributors"
    echo "Free software without any warranty: GNU GPL, version 3 or later (see LICENSE)."
    nas_enter "Press Enter to begin"
}

# ask_new_or_import DEFAULT [TEXT]: a new NAS, or Debian reinstalled on a NAS whose
# pool is kept. The page begins with TEXT. The answer is in POOL_MODE: new or import.
ask_new_or_import() {
    local ans
    banner "A new NAS, or keep existing data?"
    if [[ -n "${2:-}" ]]; then
        fold -s -w 76 <<<"$2"
        echo
    fi
    echo "  NEW     a new NAS: step 02 creates a new, empty encrypted pool on the"
    echo "          disks you choose (nothing is wiped before you type DESTROY)."
    echo "  IMPORT  this was such a NAS before and only Debian is new: the disks"
    echo "          keep their data. Step 02 asks for the key's backup"
    echo "          (<pool>.key.enc) and its passphrase, and says how to copy the"
    echo "          file to the NAS - or for the key from the recovery sheet."
    echo
    echo "Not sure? Press Enter: nothing is wiped by this answer."
    echo
    while true; do
        IFS=$' \t\n' read -r -p "[?] NEW or IMPORT [$1]: " ans || die "No answer; run this script again."
        ans="${ans:-$1}"
        case "${ans^^}" in
            NEW)    POOL_MODE=new;    return 0 ;;
            IMPORT) POOL_MODE=import; return 0 ;;
        esac
        echo "    Type NEW or IMPORT."
    done
}
# The first question of a new installation (no nas.conf yet). IMPORT is proposed
# when the disks hold a ZFS pool. The answer is kept (state poolmode); step 02
# asks again before it starts.
ask_pool_mode() {
    local found
    found="$(zfs_disks_found)"
    if [[ -n "$found" ]]; then ask_new_or_import IMPORT "These disks hold a ZFS pool: ${found}"
    else ask_new_or_import NEW; fi
    state_set poolmode "$POOL_MODE"
}

# A configuration stored on an imported pool (OS reinstall)?
stored_config() {
    local p mp
    command -v zpool >/dev/null 2>&1 || return 1
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        mp="$(zfs get -H -o value mountpoint "$p" 2>/dev/null || true)"
        if [[ -n "$mp" && -f "${mp}/.nas-setup/nas.conf" ]]; then
            printf '%s\n' "${mp}/.nas-setup/nas.conf"
            return 0
        fi
    done < <(zpool list -H -o name 2>/dev/null)
    return 1
}

# ensure_config: makes sure a configuration is loaded. Returns 1 only when it
# has to wait for step 02: IMPORT uses the configuration stored on the pool.
ensure_config() {
    local f mode
    (( CONF_LOADED )) && return 0
    if [[ -n "$(nas_conf_find)" ]]; then load_config; return 0; fi
    if f="$(stored_config)"; then
        banner "Configuration found on the pool"
        echo "The previous installation kept a copy of its settings on the pool:"
        echo
        nas_conf_load "$f" && nas_conf_summary short | sed 's/^/  /'
        echo
        if nas_ask_yn "Use this configuration?" y; then
            install -m 0600 "$f" "${SCRIPT_DIR}/nas.conf"
            load_config "${SCRIPT_DIR}/nas.conf"
            return 0
        fi
    fi
    if ! step_done 02; then
        mode="$(state_get poolmode)"
        if [[ -z "$mode" ]]; then
            ask_pool_mode
            mode="$(state_get poolmode)"
        fi
        if [[ "$mode" == "import" ]]; then
            log "IMPORT: step 02 imports the existing pool; the configuration stored on it is used afterwards."
            return 1
        fi
    fi
    if step_done 03; then
        warn "This system was set up before (step 03 is done), but its answers (nas.conf) are missing. Starting with new ones."
        upgrade_rerun 03 "it asks for the users and shared folders again; those you name again are kept as they are."
    fi
    first_config
    load_config "${SCRIPT_DIR}/nas.conf"
}

# ------------------------------ Reboot handling -------------------------------
# The NAS's address in the home network ("<NAS address>" if there is none).
nas_address() {
    local ip
    ip="$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR == 1 { split($4, a, "/"); print a[1] }' || true)"
    [[ -n "$ip" ]] || ip="$(hostname -I 2>/dev/null | awk '{ print $1 }' || true)"
    printf '%s' "${ip:-<NAS address>}"
}
# How to go on with a setup that stops here.
say_later() {
    echo "  Nothing is lost: what is done stays done. To go on later, log in as root"
    if (( WAS_COMPLETE )); then echo "  and type:"; else echo "  and press Enter at the question - or type:"; fi
    printf '    bash %s/00-install-all.sh%s\n' "$SCRIPT_DIR" "${RERUN:+ --rerun ${RERUN}}"
}
# The page before a restart. The first argument says what is finished.
offer_reboot() {   # offer_reboot TEXT [with the reminder to copy the key: key]
    local ans="" title="The NAS must restart" look=nas_say
    if [[ -n "$NAS_SCREEN" ]]; then
        [[ -n "$(next_step)" ]] || SCREEN_NOW=""                 # (--rerun 01)
        screen_step "$SCREEN_NOW" "$LOG_FILE" "$SCREEN_WINDOW"   # (the bar with the step just done)
    fi
    screen_notes
    # Step 01 has found that the next start would fail, and wrote down what to do first.
    if [[ -s "$NO_RESTART" ]]; then title+=" - but NOT YET"; look=nas_hl; fi
    if [[ -n "$NAS_SCREEN" ]]; then nas_talk "$title" "$look"; else banner "$title" "$look"; fi
    nas_wrap <<< "$1"
    if [[ -s "$NO_RESTART" ]]; then   # (no blank line: with the longest reason the page is full)
        nas_wrap < "$NO_RESTART"
        echo
        echo "Not done yet? Then $(nas_hl "type n") now. When it is done, type:  systemctl reboot"
        echo "After the restart log in as root (ssh root@$(nas_address)), and press"
        echo "Enter at the question \"Continue it now?\"."
    else
        echo
        echo "  1. Type y and press Enter. Your connection ends: that is normal."
        if nas_os_disk_encrypted; then
            echo "  2. The disk with Debian is encrypted: type its passphrase at the NAS's"
            echo "     own screen and keyboard. Then wait about two minutes."
        else
            echo "  2. Wait about two minutes."
        fi
        echo "  3. $(nas_hl "Log in as root") with root's password, at the NAS or with:"
        echo "       ssh root@$(nas_address)"
        if ! step_done 05; then
            echo "     (The account made while installing Debian cannot log in over the"
            echo "     network any more.)"
        fi
        echo "  4. Press Enter at the question \"Continue it now?\"."
        echo "     No question? Type:  bash ${SCRIPT_DIR}/00-install-all.sh"
    fi
    if [[ "${2:-}" == "key" ]]; then
        echo
        nas_hl "IMPORTANT: copy the backup of the key OFF the NAS - now or at the end:"; echo
        echo "       ${KEY_BACKUP_DIR}/${POOL_NAME}.key.enc"
        [[ ! -s "$KEY_SHEET_ENC" ]] || echo "       ${KEY_SHEET_ENC}"
        echo "     Without the key the data is lost. The last pages show how to copy."
    fi
    echo
    while true; do
        ans=""
        IFS=$' \t\n' read -r -p "[?] Reboot now? [y/N] " ans || ans=n
        case "$ans" in
            [Yy]|[Yy][Ee][Ss])
                echo "Rebooting now. Afterwards log in as root and press Enter at the question."
                sync
                screen_end
                exec systemctl reboot ;;
            [Nn]*) break ;;
        esac
        echo "    Type y to restart the NAS now, or n to do it later."
    done
    END_SAID=1
    echo
    echo "  Not restarted. When you are ready, type:  systemctl reboot"
    echo "  Then log in as root again; the setup asks whether to go on."
    exit 0
}
# Remember that step NN needs a reboot, then offer it (the setup stops here
# and continues after the reboot).
require_reboot() {   # require_reboot NN TEXT [key]
    state_set reboot_after "$1"
    state_set reboot_boot_id "$(boot_id)"
    offer_reboot "$2" "${3:-}"
}
# After a reboot: mark the step that asked for it as done. Without a reboot
# (same boot ID): remind and stop.
check_pending_reboot() {
    local s
    s="$(state_get reboot_after)"
    [[ -n "$s" ]] || return 0
    if [[ "$(state_get reboot_boot_id)" == "$(boot_id)" ]]; then
        offer_reboot "Step ${s#0} is done, but the NAS has not restarted yet."
    fi
    state_del reboot_after
    state_del reboot_boot_id
    rm -f "$NO_RESTART"
    log "Reboot after step $s detected; continuing."
}

# --------------------------------- Run a step ---------------------------------
# The step that comes next (nothing when all are done).
next_step() {
    local n
    for n in "${STEPS[@]}"; do
        if ! step_done "$n"; then printf '%s' "$n"; return 0; fi
    done
}
# What this script does itself, between the steps: shown at the next step.
work() {   # work TEXT
    closing_read
    screen_step "${STEP_SHOWN:-$(next_step)}" "$LOG_FILE" "$SCREEN_WINDOW"
    nas_task "$1"
}
# Ctrl+C ends this script through "exit": else finish (below) does not learn why. A second
# one in that moment must not cut finish short. (Set again after restore_internet, which
# clears it. Not for a hangup: with a trap of its own bash would first wait for the end of
# the running step.)
catch_ctrl_c() { trap 'trap "" INT; exit 130' INT; }
run_script() {   # run_script LABEL FILE [ARG...]: one script with a real terminal and a log
    local label="$1" f="$2" logf rc=0 cmd a
    shift 2
    [[ -f "${SCRIPT_DIR}/${f}" ]] || die "Missing ${SCRIPT_DIR}/${f}"
    install -d -m 0700 "$LOG_DIR"
    logf="${LOG_DIR}/step-${label}-$(date '+%Y%m%d-%H%M%S').log"
    (umask 077; : > "$logf")
    cmd="bash $(printf '%q' "${SCRIPT_DIR}/${f}")"
    for a in "$@"; do cmd+=" $(printf '%q' "$a")"; done
    LAST_LOG="$logf"
    if [[ -n "$NAS_SCREEN" ]]; then
        closing_read
        nas_task "Starting step $((10#${label%%-*}))"
        # (For the failure page, not by its name later: see nas_task.)
        [[ -z "$LAST_LOG_FD" ]] || exec {LAST_LOG_FD}<&-
        exec {LAST_LOG_FD}< "$logf"
        log "Step ${label} (${f}${*:+ $*}), log: ${logf}"
        rm -f "${NAS_SCREEN}/error"
        screen_step "${label%%-*}" "$logf" "$SCREEN_WINDOW"
        # The step writes into the same log while it works: hence -a (append, else
        # both overwrite each other) and -f (else script's own part comes last).
        # Only this one command gets the picture. Questions of the package system in
        # windows would not be seen, and python keeps its output back in a file.
        NAS_SCREEN="$NAS_SCREEN" NAS_SCREEN_LOG="$logf" NAS_SCREEN_TTY="$NAS_SCREEN_TTY" NAS_SCREEN_ALONE="${RERUN:+1}" \
        DEBIAN_FRONTEND=noninteractive PYTHONUNBUFFERED=1 \
            script -q -e -f -a -E never -c "$cmd" "$logf" >&"$NAS_SCREEN_TTY" 2>&1 || rc=$?
        # Ctrl+C is often pressed more than once: not to end this script before it has
        # said what happened. (Set again below, or in step_ended.)
        trap '' INT
        stty "$NAS_STTY" -echo -ixon <&"$NAS_TTY_FD" 2>/dev/null || true   # (raw, if script was killed)
        log "Step ${label} ended with exit code ${rc}."
    else
        banner "Running step ${label}: ${f}${*:+ $(printf '%s ' "$@")}"
        log "Full log: ${logf}"
        script -q -e -c "$cmd" "$logf" || rc=$?
    fi
    chmod 0600 "$logf" 2>/dev/null || true
    if (( rc == 0 )) && [[ -n "$NAS_SCREEN" && -n "$RERUN" ]] && screen_talking; then CLOSING_SHOWN=1; fi
    # (An end with an error has a page of its own, see step_ended; 01-kernel ...: their callers go on.)
    if (( rc == 0 )) || [[ "$label" == *-* ]]; then catch_ctrl_c; fi
    return "$rc"
}
# step_notes: what the step has noted. This page can wait for hours - for whoever has
# closed the window -, so all that the step has done must be on record before it.
step_notes() {
    [[ -n "$RERUN" ]] || screen_notes   # (after "nas add" and the like all notes come at the end)
}
# After "nas add" and the like the step's closing text is on the screen. Before
# something else takes its place: wait until it has been read.
CLOSING_SHOWN=0
closing_read() {
    (( CLOSING_SHOWN )) || return 0
    CLOSING_SHOWN=0
    nas_visible
    echo
    nas_enter
}
# Why a script that has just ended stopped, for a message of this one.
last_error() {
    if [[ -n "$NAS_SCREEN" ]]; then cat "${NAS_SCREEN}/error" 2>/dev/null || true; else echo "(see above)"; fi
}
# 02 --refresh failed: the setup goes on without it.
refresh_failed() {
    warn "The settings of the storage could not be brought up to date; the setup goes on without that. $(last_error) Try it later: bash ${SCRIPT_DIR}/${STEP_FILE[02]} --refresh (Its log: ${LAST_LOG})"
}
# start_again: this script from its beginning, in place of this run.
start_again() {
    restore_internet
    screen_end
    exec bash "${SCRIPT_DIR}/00-install-all.sh" "${ARGS[@]}"
}
# The end of a step that did not finish: what happened, and whether to go on. With the
# progress screen; without it the caller has said it.
step_ended() {   # step_ended NN EXIT-CODE
    local n="$1" rc="$2" task="" again=y
    if (( WAS_COMPLETE )); then again=n; fi   # (nas add: who says no there wants to leave)
    restore_internet
    trap '' INT   # (see run_script)
    case "$rc" in
        3)  # you declined: the step's own words stay on the screen
            nas_picture_text ""
            nas_visible
            echo ;;
        129|130|143)
            IFS= read -r task < "${NAS_SCREEN}/task" || true
            screen_notes
            nas_talk "The setup was interrupted"
            echo "Ctrl+C stops the setup."
            if [[ -n "$task" ]]; then echo "It was busy with: ${task}"; fi
            echo "Going on is safe: step $((10#$n)) starts again, and what is done stays done."
            echo ;;
        *)  screen_failed "Step $((10#$n)) of ${#STEPS[@]} stopped: $(screen_name "$n")" "$LAST_LOG" "$LAST_LOG_FD"
            echo ;;
    esac
    # (Notes that no page has shown yet stay for the next one.)
    catch_ctrl_c
    if [[ "$rc" == 3 || "$rc" == 129 || "$rc" == 130 || "$rc" == 143 ]]; then
        if ask_yn "Go on with step $((10#$n)) now?" "$again"; then start_again; fi
    else
        echo "  Put right what is named above, or just try again: that is safe."
        if ask_yn "Try step $((10#$n)) again now?" y; then start_again; fi
    fi
    END_SAID=1
    echo
    say_later
    exit "$rc"
}
run_step() {   # run_step NN [ARG...]
    local n="$1" rc=0 earlier
    shift
    # Noted until the step has finished: a step that fails or is cut off (a
    # dropped session, a power cut) runs again at the next start, also when it
    # left something behind that detect_existing looks for.
    earlier="$(state_get "started${n}")"
    state_set "started${n}" "$(date '+%F %T')"
    run_script "$n" "${STEP_FILE[$n]}" "$@" || rc=$?
    # Exit code 3: you declined the step's confirmation (DESTROY, KEEP, REMOVE);
    # the step says that nothing was changed, or what it undid.
    # The note goes with it - unless an earlier start left one: that start did
    # not finish, and what it left behind must not pass for the step's result.
    if (( rc == 3 )); then
        [[ -n "$earlier" ]] || state_del "started${n}"
        log "Step ${n} stopped at your request. Run this script again to continue with step ${n}."
        [[ -z "$NAS_SCREEN" ]] || step_ended "$n" 3
        exit 3
    fi
    if (( rc != 0 )); then
        [[ -z "$NAS_SCREEN" ]] || step_ended "$n" "$rc"
        die "Step ${n} failed (exit ${rc}). Fix the cause shown above (log in ${LOG_DIR}), then run this script again; it continues with step ${n}."
    fi
    # On the disk before it counts as done: after a power cut in the next half minute
    # the files that the step has just made would be empty.
    sync
    state_set "step${n}" "done $(date '+%F %T')"
    state_del "started${n}"
    if [[ "$n" == 03 ]]; then state_set confapplied "$UNITS_VERSION"; fi
    # Steps 02, 03 and 07 save new answers: use them from now on.
    if (( CONF_LOADED )) && [[ -f "$NAS_CONF_FILE" ]]; then load_config "$NAS_CONF_FILE"; fi
    [[ "$n" == 0[12] ]] || step_notes   # (01 and 02: more is to be recorded first; see the page before the restart)
}

# ------------------------- Detect already finished steps ----------------------
installer_candidates() {   # login accounts that are not NAS users (one per line)
    local name uid shell
    while IFS=: read -r name _ uid _ _ _ shell; do
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        (( uid >= 1000 && uid < 60000 )) || continue
        _nas_in "$name" "${SMB_USERS[@]}" photostructure admin && continue
        case "$shell" in */nologin|*/false) continue ;; esac
        echo "$name"
    done < <(getent passwd)
}

# A system set up (partly) by hand or by an older version: mark the steps whose
# result is already there as done, so they are not run again. Never a step
# this script started and that did not finish (step_untried): it runs again.
detect_existing() {
    if step_untried 01 && pkg_installed openmediavault; then
        state_set step01 "detected (OMV already installed)"
    fi
    if (( CONF_LOADED )) && step_untried 02 &&
       command -v zpool >/dev/null 2>&1 && zpool list -H "$POOL_NAME" >/dev/null 2>&1; then
        state_set step02 "detected (pool ${POOL_NAME} exists)"
    fi
    # (Only when nas.conf already names shared folders: before step 03 has asked
    # for them, there is nothing to look for.)
    if (( CONF_LOADED )) && (( ${#DATASETS[@]} > 0 )) && step_untried 03 && \
       command -v omv-confdbadm >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        local sf
        sf="$(omv-confdbadm read conf.system.sharedfolder 2>/dev/null || true)"
        # (jq: is there a shared folder with the name of the first one in nas.conf?)
        if [[ -n "$sf" ]] &&
           jq -e --arg n "${DATASETS[0]}" '[.[] | select(.name == $n)] | length > 0' >/dev/null 2>&1 <<<"$sf"; then
            state_set step03 "detected (OMV shared folders exist)"
        fi
    fi
    if step_untried 04 && systemctl is-enabled nas-firewall.service >/dev/null 2>&1; then
        state_set step04 "detected (nas-firewall enabled)"
    fi
    if (( CONF_LOADED )) && step_untried 05 &&
       ! getent passwd "$OLD_USER" >/dev/null 2>&1 && [[ -z "$(installer_candidates)" ]]; then
        state_set step05 "detected (no installer account)"
    fi
    if step_untried 06 && systemctl is-enabled nas-cpu-power.service >/dev/null 2>&1; then
        state_set step06 "detected (nas-cpu-power enabled)"
    fi
    if step_untried 07 && command -v omv-confdbadm >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        local sj
        sj="$(omv-confdbadm read conf.service.zfs.snapshotjob 2>/dev/null || true)"
        if [[ -n "$sj" ]] && jq -e 'if type == "array" then . else [.] end
                | [.[] | select((.comment // "") | startswith("nas-setup:"))] | length > 0' >/dev/null 2>&1 <<<"$sj"; then
            state_set step07 "detected (snapshot jobs exist)"
        fi
    fi
    # (Step 10 asks a question: only an answer already given counts.)
    if (( CONF_LOADED )) && step_untried 10; then
        if [[ "${NOTIFY:-}" == "no" ]]; then
            state_set step10 "detected (no phone notifications in nas.conf)"
        elif [[ -n "${NOTIFY:-}" ]] && systemctl is-enabled nas-notify.timer >/dev/null 2>&1; then
            state_set step10 "detected (nas-notify.timer enabled)"
        fi
    fi
}

upgrade_rerun() {   # upgrade_rerun NN REASON [log: only into the log, the step follows at once]
    "${3:-nas_note}" "Step $1 will run again: $2"
    state_del "step$1"
    state_del complete
}
# A shared folder without a snapshot plan (added later: with nas add, by hand
# in nas.conf, or Appdata when Docker came later): step 07 runs again and asks
# for it. "none" is a plan.
plan_new_folders() {
    local ds
    local -a new=()
    step_done 07 || return 0
    for ds in "${DS_NAMES[@]}"; do
        [[ -n "${DS_SNAP[$ds]}" ]] || new+=("$ds")
    done
    (( ${#new[@]} == 0 )) ||
        upgrade_rerun 07 "there is no snapshot plan yet for $(nas_join ', ' "${new[@]}") (the plans of the other folders stay)." log
}
# 7.3.5: the firewall's tool sets the timer that closes the Internet again
# before it opens it, and for an iPhone lets the ntfy server reach only
# ntfy.sh's addresses. An older tool is renewed from its own settings - no
# questions, the same rules otherwise (step 04 --update-tool). 2026-11_01: the
# status explains an empty outbound counter. 2026-12_04: "nas-internet on 08"
# sets the auto-off too; a LAN_V4 entry nftables cannot take is left out.
# 2026-12_07: the settings file is tested line by line before it is read.
# 2026-12_09: "nas-internet off" does not need the settings file, and says
# BLOCKED only when the Internet is blocked. 2026-12_10: nor does "nas-firewall
# stop", the way out for an owner who is locked out.
# Revisions: 735 (7.3.5), then YYYYMMxx.
FW_TOOL_REV=20261210
fw_tool_rev() {
    local r
    r="$(sed -n 's/^NAS_FW_REV=\([0-9][0-9]*\).*/\1/p' /usr/local/sbin/nas-firewall 2>/dev/null | head -n 1)"
    printf '%s' "${r:-0}"
}
# Renew nas-firewall from its own settings (step 04 --update-tool); never fatal.
renew_firewall_tool() {
    local out
    nas_task "Renewing the firewall's tool"
    if out="$(bash "${SCRIPT_DIR}/${STEP_FILE[04]}" --update-tool 2>&1)"; then
        log "nas-firewall renewed; settings and rules otherwise as before."
    else
        warn "The firewall's tool nas-firewall could not be renewed; the firewall itself goes on as before. Later: bash ${SCRIPT_DIR}/${STEP_FILE[04]} --update-tool"$'\n'"$(tail -n 5 <<< "$out")"
    fi
    return 0
}
# After an update of these scripts: run again the steps whose result changed
# since the version that ran them.
detect_upgrades() {
    # v6.0: users, shares, access and snapshot jobs come from nas.conf. Checked
    # first: the checks below may clear step 03, which would hide this case.
    if [[ -n "$(state_get step03)" && "$(state_get confapplied)" != "$UNITS_VERSION" ]]; then
        upgrade_rerun 03 "users, datasets and access come from nas.conf (since 6.0)."
        step_done 07 && upgrade_rerun 07 "the snapshot schedule comes from nas.conf (since 6.0)."
        state_set confapplied "$UNITS_VERSION"
    fi
    if step_done 03 && [[ ! -e /etc/systemd/system/smbd.service.d/10-nas-pool.conf ]]; then
        upgrade_rerun 03 "the pool guard for Samba/Docker and the user/group IDs on the pool are missing."
    fi
    if step_done 04 && [[ -x /usr/local/sbin/nas-firewall ]] &&
       ! grep -q 'ALLOW_IPV6' /usr/local/sbin/nas-firewall; then
        upgrade_rerun 04 "new firewall rules (IPv6 switched off; containers isolated, NTP limited)."
    elif step_done 04 && grep -Eq '^ALLOW_SMTP_OUT="[^"]+"' /etc/nas-firewall/nas-firewall.conf 2>/dev/null; then
        # 7.2: the mail exception is gone; a firewall that still lets mail out
        # is set up again without it.
        upgrade_rerun 04 "the firewall without the mail exception (email is no longer part of the setup)."
    elif step_done 04 && [[ -x /usr/local/sbin/nas-firewall ]] && (( $(fw_tool_rev) < FW_TOOL_REV )); then
        renew_firewall_tool
    fi
    if step_done 07 && [[ -e "$SELFTEST_OK" ]] && ! grep -q 'plugin=' "$SELFTEST_OK"; then
        upgrade_rerun 07 "snapshot jobs with a self-test and Previous Versions for SMB."
    elif step_done 07 && command -v testparm >/dev/null 2>&1 &&
         { testparm -s 2>/dev/null || true; } | grep -Eiq '^[[:space:]]*shadow:localtime = yes'; then
        # 2026-11_01: with shadow:localtime = yes Samba opened a chosen
        # Previous Version from the snapshot taken one or two hours later.
        upgrade_rerun 07 "Previous Versions opened a chosen version from a later snapshot; the Samba setting is corrected (your plan stays)."
    elif step_done 07 && [[ -z "$(state_get utcnames)" ]] && ! utc_snapshot_names &&
         command -v testparm >/dev/null 2>&1 &&
         { testparm -s 2>/dev/null || true; } | grep -Eiq '^[[:space:]]*vfs objects = .*shadow_copy2'; then
        # 2026-11_08: Samba reads the time in a snapshot's name as UTC, the ZFS
        # plugin named the snapshots in local time - Windows showed the times
        # shifted. Once: if step 07 cannot change that, it says why.
        state_set utcnames "$(date '+%F %T')"
        upgrade_rerun 07 "Previous Versions showed the snapshot times shifted by the time zone; the snapshots get names in UTC (your plan stays)."
    elif step_done 07 && [[ ! -e /etc/systemd/system/nas-snapshot-catchup.service ]] &&
         [[ -n "$(nas_snap_jobs 2>/dev/null)" ]]; then
        # 2026-12_01: a snapshot job missed while the NAS was off runs afterwards.
        upgrade_rerun 07 "snapshots missed while the NAS was off are taken afterwards (your plan stays)."
    fi
    # 2026-12_03: nas-smart (step 09, asks nothing) runs its python isolated, so
    # a module planted in the current folder cannot run as root. 2026-12_07: it
    # asks the drive for its device statistics, where a SATA SSD reports its wear.
    if step_done 09 && [[ -x /usr/local/sbin/nas-smart ]] && ! grep -qs 'python3 -I' /usr/local/sbin/nas-smart; then
        upgrade_rerun 09 "the disk check nas-smart no longer loads python modules from the current folder."
    elif step_done 09 && [[ -x /usr/local/sbin/nas-smart ]] && ! grep -qs '"devstat"' /usr/local/sbin/nas-smart; then
        upgrade_rerun 09 "the disk check nas-smart reads the wear of a SATA SSD (it showed none)."
    # 2026-12_11: no empty slots of a card reader, and a SATA disk's own temperature limit.
    elif step_done 09 && [[ -x /usr/local/sbin/nas-smart ]] && ! grep -qs 'mmcblk' /usr/local/sbin/nas-smart; then
        upgrade_rerun 09 "the disk check nas-smart goes by the temperature that a disk itself allows, and no longer takes an empty card reader for a disk."
    fi
    # 2026-12_13: the governor chosen in OMV counts (step 06 asks nothing).
    # Before, the policy of step 06 came after it at every start.
    if step_done 06 && [[ -x /usr/local/sbin/nas-cpu-power ]] &&
       ! grep -qs 'omv_governor' /usr/local/sbin/nas-cpu-power; then
        upgrade_rerun 06 "the CPU frequency scaling chosen in OpenMediaVault stays in force after a restart."
    fi
    # 2026-12_15: a rule keeps Debian's ZFS packages away from the Proxmox
    # kernel. Step 02 never runs again; its safe mode (--refresh) writes it.
    if step_done 02 && [[ "$(uname -r)" == *-pve && ! -s /etc/apt/preferences.d/00-nas-zfs.pref ]]; then
        log "The storage settings are applied again (your data stays): a rule that keeps the ZFS packages of the Proxmox kernel at updates."
        state_del zfsunits
    fi
}
# Step 07's stand-in starts the ZFS plugin's snapshot script with TZ=UTC (2026-11_08).
utc_snapshot_names() {
    grep -qsF "nas-setup: snapshot names in UTC" /usr/sbin/omv-zfs-snapshot && [[ -x /usr/sbin/omv-zfs-snapshot.distrib ]]
}

# Is UEFI Secure Boot switched on? (The last byte of its EFI variable.)
secure_boot_on() {
    local v=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
    [[ -r "$v" ]] && [[ "$(od -An -t u1 -j 4 -N 1 "$v" 2>/dev/null | tr -d ' ')" == "1" ]]
}

# --------------------------------- Guards -------------------------------------
STEP02_MODE="create"
# Before step 02: a new pool or the existing one. Disks that hold a ZFS pool:
# IMPORT, or WIPE typed to create a new pool on them all the same. Otherwise
# NEW from the first start counts; IMPORT, or no answer yet, is asked again
# (step 02 then installs ZFS and searches every disk itself).
choose_step02_mode() {
    local found mode ans
    found="$(zfs_disks_found)"
    mode="$(state_get poolmode)"
    if [[ -n "$found" ]]; then
        banner "These disks hold the data of a NAS"
        fold -s -w 76 <<<"They already belong to a ZFS pool: ${found}"
        echo
        echo "  IMPORT  keep the data: import the existing pool (after an OS reinstall, or"
        echo "          when this setup was cut off while it created the pool). Step 02"
        echo "          asks for the key's backup (<pool>.key.enc) and its passphrase if"
        echo "          the key is not on this NAS, and says how to copy the file to it."
        echo "  WIPE    $(nas_hl "destroy it") and create a new, empty pool (step 02 asks again)."
        echo
        IFS=$' \t\n' read -r -p "[?] Type IMPORT or WIPE (anything else stops): " ans || true
        case "$ans" in
            IMPORT) STEP02_MODE="import" ;;
            WIPE)   STEP02_MODE="create" ;;
            *)      END_SAID=1; echo; echo "  Stopped; nothing was changed."; say_later; exit 1 ;;
        esac
    elif [[ "$mode" == "new" ]]; then
        STEP02_MODE="create"
    else
        if [[ "$mode" == "import" ]] || (( CONF_LOADED == 0 )); then
            ask_new_or_import IMPORT "No disk with the data of a NAS was recognized so far. With IMPORT, step 02 searches all disks again, more thoroughly."
        else ask_new_or_import NEW; fi
        STEP02_MODE="create"
        [[ "$POOL_MODE" != "import" ]] || STEP02_MODE="import"
    fi
    # NEW is asked again if step 02 does not finish; IMPORT stays the proposal.
    if [[ "$STEP02_MODE" == "import" ]]; then state_set poolmode import; else state_del poolmode; fi
}

# After IMPORT, when nas.conf holds the answers of this installation's first
# start (NEW was answered then: the banner name, the rest defaults): the
# configuration stored on the pool is offered in their place; without it,
# nas.conf takes the imported pool's name.
adopt_pool_config() {
    local f p mp
    step_done 03 && return 0
    if f="$(stored_config)"; then
        banner "Configuration found on the pool"
        echo "The previous installation kept a copy of its settings on the pool:"
        echo
        ( nas_conf_load "$f" && nas_conf_summary short ) | sed 's/^/  /' ||
            warn "The configuration on the pool has problems (above): answer n to keep this installation's answers, or fix ${f} and run this script again."
        echo
        if nas_ask_yn "Use this configuration?" y; then
            install -m 0600 "$f" "${SCRIPT_DIR}/nas.conf"
            load_config "${SCRIPT_DIR}/nas.conf"
            run_script "02-refresh" "${STEP_FILE[02]}" --refresh || refresh_failed
            return 0
        fi
    fi
    zpool list -H "$POOL_NAME" >/dev/null 2>&1 && return 0
    p="$(zpool list -H -o name 2>/dev/null | sed -n 1p)"
    [[ -n "$p" ]] || return 0
    mp="$(zfs get -H -o value mountpoint "$p" 2>/dev/null || true)"
    POOL_NAME="$p"
    if [[ "$mp" == /* ]]; then POOL_MOUNT="$mp"; else POOL_MOUNT="/${p}"; fi
    nas_conf_save || die "Could not write ${NAS_CONF_FILE}."
    load_config "$NAS_CONF_FILE"
    log "nas.conf now names the imported pool: ${POOL_NAME} (mounted at ${POOL_MOUNT})."
}

# After IMPORT: the host name the earlier installation recorded in nas.conf
# (NAS_HOSTNAME, from the copy on the pool) is offered when this installation
# has another one. OMV is installed by now, so the name is set through OMV
# (Network > General, as in the web UI); the reboot after step 02 makes every
# service use it. Never fatal.
restore_hostname() {
    local cur gen new
    [[ -n "${NAS_HOSTNAME:-}" ]] || return 0
    cur="$(hostname 2>/dev/null || true)"
    cur="${cur%%.*}"
    [[ "$NAS_HOSTNAME" != "${cur,,}" ]] || return 0
    banner "The host name of the earlier installation"
    echo "The configuration on the pool calls this NAS '${NAS_HOSTNAME}' in your network;"
    echo "this installation is called '${cur:-none}'. With the earlier name, mapped drives"
    echo "and bookmarks on your computers keep working."
    echo
    if ! ask_yn "Call this NAS '${NAS_HOSTNAME}' again?" y; then
        NAS_HOSTNAME="${cur,,}"
        nas_conf_save || warn "Could not record the host name in ${NAS_CONF_FILE}."
        log "Host name stays ${cur}."
        return 0
    fi
    work "Giving the NAS its earlier name"
    NAS_RPC_ERR=""
    # OMV 8's Network setGeneralSettings takes hostname and domainname (OMV's
    # source; confirmed on OMV 8.8.4 in the VM run of 2026-12_06).
    if gen="$(nas_rpc Network getGeneralSettings 2>/dev/null)" && pj has hostname <<<"$gen" &&
       new="$(pj set s:hostname "$NAS_HOSTNAME" <<<"$gen" | rpc_fit rpc.network.setgeneralsettings)" &&
       nas_rpc_try Network setGeneralSettings "$new"; then
        nas_apply_pending || true
    fi
    cur="$(hostname 2>/dev/null || true)"
    if [[ "${cur%%.*}" == "$NAS_HOSTNAME" ]]; then
        HOSTNAME="$NAS_HOSTNAME"
        state_set hostname "$NAS_HOSTNAME"
        log "Host name: ${NAS_HOSTNAME} again (the prompt shows it from the next login)."
    else
        warn "The host name is still ${cur%%.*}${NAS_RPC_ERR:+ (OMV said: ${NAS_RPC_ERR})}. Set it in the web UI: Network > General, Hostname ${NAS_HOSTNAME}, Save, then apply the yellow banner."
    fi
}

# nas.conf records the host name (NAS_HOSTNAME), so that its copy on the pool
# brings it back after an OS reinstall (restore_hostname). At the end of every
# run, so a name changed in the web UI since is recorded as well; Debian's own
# "debian" never replaces a recorded name (a restore that did not work).
record_hostname() {
    local cur
    cur="$(hostname 2>/dev/null || true)"
    cur="${cur%%.*}"
    cur="${cur,,}"
    [[ "$cur" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ && "$cur" != "${NAS_HOSTNAME:-}" ]] || return 0
    if [[ -n "${NAS_HOSTNAME:-}" && ( "$cur" == "debian" || "$cur" == "localhost" ) ]]; then return 0; fi
    NAS_HOSTNAME="$cur"
    if nas_conf_save; then
        log "Host name ${cur} recorded in ${NAS_CONF_FILE} (and in its copy on the pool)."
    else
        warn "Could not record the host name in ${NAS_CONF_FILE}."
    fi
    return 0
}

# The Proxmox kernel (with a ready-made ZFS module) must be running before step
# 02. If it is not: step 01 --proxmox-kernel installs it, or finishes an
# installation that did not complete (the package, its initrd, GRUB's menu and
# default entry), then a reboot. A kernel file in /boot alone is not enough:
# a package whose installation broke off leaves one, but no GRUB entry. If it
# was ready and the reboot still did not start it, step 01 --check-kernel says
# why, instead of another reboot.
ensure_proxmox_kernel() {
    local tried rc=0
    [[ "$NAS_KERNEL" == "proxmox" ]] || return 0
    [[ "$(uname -r)" != *-pve ]] || return 0
    tried="$(state_get pve_boot)"
    if [[ -n "$tried" && "$tried" != "$(boot_id)" ]]; then
        if run_script "01-kernel-check" "${STEP_FILE[01]}" --check-kernel; then
            die "The Proxmox kernel is ready and GRUB's default, but the system started $(uname -r) again. Watch the next boot at the NAS's own screen: an error under GRUB's menu tells why. To stay on the Debian kernel with DKMS instead: NAS_KERNEL=debian bash ${SCRIPT_DIR}/00-install-all.sh"
        fi
        log "The Proxmox kernel is not ready to boot; finishing it now. $(last_error)"
    else
        log "Running kernel $(uname -r) is not a Proxmox kernel. Installing the Proxmox kernel now, or finishing its installation (the default; NAS_KERNEL=debian keeps the Debian kernel)."
    fi
    need_internet 30
    run_script "01-kernel" "${STEP_FILE[01]}" --proxmox-kernel || rc=$?
    restore_internet
    catch_ctrl_c
    if (( rc != 0 )); then
        die "The Proxmox kernel is not ready to boot: $(last_error) Fix what is named there and run this script again. To use the Debian kernel with DKMS instead: NAS_KERNEL=debian bash ${SCRIPT_DIR}/00-install-all.sh"
    fi
    state_set pve_boot "$(boot_id)"
    require_reboot "01 (Proxmox kernel)" "The NAS has its new kernel (the one with ZFS)."
}

NEED_REFRESH=0
# After step 02: the pool must be imported, unlocked and mounted, with every
# shared folder of nas.conf. Stops with what is wrong; never changes anything.
verify_pool() {
    local problems=() ds ks mounted
    command -v zpool >/dev/null 2>&1 || die "ZFS tools are missing although step 02 is marked done."
    if ! zpool list -H "$POOL_NAME" >/dev/null 2>&1; then
        local others
        others="$(zpool list -H -o name 2>/dev/null | tr '\n' ' ')"
        die "The pool '${POOL_NAME}' with your data is not there (not imported${others:+; imported is: ${others}}). Nothing is erased. Are all data disks connected, and do they get power? Switch the NAS off, check their cables, and start it again. (If POOL_NAME in nas.conf was changed after the pool was created, change it back. To look closer: zpool import; systemctl status zfs-import-cache)"
    fi
    ks="$(zfs get -H -o value keystatus "$POOL_NAME" 2>/dev/null || true)"
    [[ "$ks" == "available" ]] || problems+=("encryption key not loaded (keystatus=${ks:-?}); check: systemctl status zfs-load-key")
    for ds in "${DATASETS[@]}"; do
        if ! zfs list -H -o name "${POOL_NAME}/${ds}" >/dev/null 2>&1; then
            log "Dataset ${POOL_NAME}/${ds} (nas.conf) does not exist yet; 02 --refresh creates it."
            NEED_REFRESH=1
            continue
        fi
        mounted="$(zfs get -H -o value mounted "${POOL_NAME}/${ds}" 2>/dev/null || true)"
        [[ "$mounted" == "yes" ]] || problems+=("dataset ${POOL_NAME}/${ds} is not mounted")
    done
    systemctl is-enabled zfs-load-key.service >/dev/null 2>&1 || problems+=("zfs-load-key.service is not enabled")
    if (( ${#problems[@]} > 0 )); then
        die "The pool did not come up cleanly; fix this first:$(printf '\n  - %s' "${problems[@]}")"
    fi
    log "Pool ${POOL_NAME}: imported, unlocked, datasets mounted."
}

# The key's backup and its recovery sheet on this NAS are encrypted with a
# passphrase (since 2026-11_03 and 2026-11_05). Older versions left an
# unencrypted backup (<pool>.key.bak), and a plain sheet if one was printed:
# offer to make the encrypted files now - nas-key asks for the passphrase and
# deletes the plain copies. The same when a file is missing, or when the
# backup's file is not an encrypted backup (the key as text, say).
KEY_BACKUP_DIR=/root/zfs-key-backups
KEY_SHEET_ENC=/root/nas-key-sheet.txt.enc
KEY_SHEET_PLAIN=/root/nas-key-sheet.txt
ensure_key_backup() {
    local plain="${KEY_BACKUP_DIR}/${POOL_NAME}.key.bak" enc="${KEY_BACKUP_DIR}/${POOL_NAME}.key.enc" er also="" cmd=backup
    [[ -f "${SCRIPT_DIR}/nas-key.sh" ]] || return 0
    er="$(zfs get -H -o value encryptionroot "$POOL_NAME" 2>/dev/null || true)"
    [[ -n "$er" && "$er" != "-" ]] || return 0   # not encrypted: no key
    if [[ -e "$plain" ]]; then
        banner "The key's backup on this NAS is not encrypted"
        echo "${plain}"
        echo "holds the pool's key in plain text. Since 2026-11_03 the backup is encrypted"
        echo "with a passphrase, so that its copies can go anywhere."
        also=" The plain copies are deleted then."
    elif ! nas_key_is_encrypted "$enc"; then
        if [[ -e "$enc" ]]; then
            banner "The key's backup on this NAS is not an encrypted backup"
            echo "${enc}"
            echo "is not a backup as this setup makes it (64 bytes, beginning with \"Salted__\")."
            echo "A new backup replaces that file."
        else
            banner "There is no backup of the pool's key on this NAS"
            echo "The key opens your encrypted disks. If the disk Debian runs on fails and"
            echo "there is no copy of the key, all data is lost."
        fi
    elif [[ ! -s "$KEY_SHEET_ENC" || -e "$KEY_SHEET_PLAIN" ]]; then
        if [[ -e "$KEY_SHEET_PLAIN" ]]; then
            banner "The key's recovery sheet is on this NAS in plain text"
        else
            banner "The key's recovery sheet is missing on this NAS"
        fi
        echo "Since 2026-11_05 the NAS keeps the recovery sheet - the key as text and the"
        echo "way back - encrypted with the passphrase of the key backup:"
        echo "${KEY_SHEET_ENC}"
        cmd=sheet
    else
        return 0
    fi
    if [[ "$cmd" == "sheet" ]]; then
        echo "It asks for the passphrase of the backup."
        echo
        if ask_yn "Make the encrypted recovery sheet now?" y; then
            nas_talk "The recovery sheet of the key"
            KEY_BACKUP="$enc" KEY_BACKUP_PLAIN="$plain" KEY_SHEET="$KEY_SHEET_ENC" NAS_KEY_SHEET="$KEY_SHEET_PLAIN" \
                bash "${SCRIPT_DIR}/nas-key.sh" sheet || warn "No recovery sheet was made. Later: nas key sheet"
            [[ -z "$NAS_SCREEN" ]] || nas_enter   # (what it wrote, and how to copy it off the NAS)
        else
            warn "No recovery sheet made. Later: nas key sheet (nas key reminds you)."
        fi
        return 0
    fi
    echo "It asks for a new passphrase.${also}"
    echo
    if ask_yn "Make the encrypted backup and recovery sheet now?" y; then
        nas_talk "The backup of the key"
        KEY_BACKUP="$enc" KEY_BACKUP_PLAIN="$plain" KEY_SHEET="$KEY_SHEET_ENC" NAS_KEY_SHEET="$KEY_SHEET_PLAIN" \
            NAS_PAGE_SHOWN=1 NAS_SCREEN="$NAS_SCREEN" NAS_SCREEN_TTY="$NAS_SCREEN_TTY" \
            bash "${SCRIPT_DIR}/nas-key.sh" backup || warn "No encrypted backup was made. Later: nas key backup"
        [[ -z "$NAS_SCREEN" ]] || nas_enter
    else
        warn "No encrypted backup made. Later: nas key backup (nas check reminds you)."
    fi
}

# Before step 03: say what it will ask and do, and check the time zone.
precheck_03() {
    local u tz new_users=()
    for u in "${SMB_USERS[@]}"; do
        id "$u" >/dev/null 2>&1 || new_users+=("$u")
    done
    tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    if [[ -z "$tz" || "$tz" == "Etc/UTC" || "$tz" == "UTC" ]]; then
        warn "The clock of this NAS runs on UTC. If that is not your time zone, set it in the web UI: System > Date & Time (or, for example: timedatectl set-timezone Europe/Berlin)."
    fi
    if (( ${#SMB_USERS[@]} == 0 )); then
        log "Step 03 asks who uses the NAS (with their passwords), which shared folders to create and which apps to install."
    elif (( ${#new_users[@]} > 0 )); then
        log "Step 03 creates the users $(nas_join ' ' "${new_users[@]}") in OMV and asks for each one's password."
    fi
    if [[ "$DOCKER" == "yes" ]] &&
       { ! pkg_installed openmediavault-compose || ! command -v docker >/dev/null 2>&1; }; then
        log "Step 03 also enables the Docker repository and installs the Compose plugin and Docker (needs Internet access)."
    fi
}

# Is the PhotoStructure container there (created by Compose)?
photostructure_running() {
    [[ -n "$(docker ps -aq --filter label=com.docker.compose.service=photostructure 2>/dev/null || true)" ]]
}
# Is PhotoStructure's Compose project in OMV (Services > Compose > Files)? Step
# 03 adds it before it downloads the image (the same check as its
# ps_project_known).
photostructure_project_known() {
    local files
    command -v omv-confdbadm >/dev/null 2>&1 || return 1
    files="$(omv-confdbadm read conf.service.compose.file 2>/dev/null)" || return 1
    pj find name "${PS_PROJECT:-photostructure-compose}" <<<"$files" >/dev/null 2>&1
}
# PhotoStructure is started in the OMV web UI by hand (Compose > Files > Up):
# explain how, and wait until it runs or the user skips. Not when step 03 could
# not download its image: Up would only fail as that download did, and step 03
# has asked about it already.
wait_for_photostructure() {
    local ip
    [[ "$PHOTOSTRUCTURE" == "yes" ]] || return 0
    photostructure_running && return 0
    if [[ -e "${STATE_DIR}/photostructure-no-image" ]]; then
        warn "Continuing without PhotoStructure: its image could not be downloaded in step 03. Start it later with: nas add"
        return 0
    fi
    ip="$(nas_address)"
    banner "PhotoStructure does not run yet"
    # (OMV 8 locks admin after 3 wrong passwords, without an end: seen on the test VM.)
    cat <<EOF
Step 3 could not start PhotoStructure, the photo app, and said why. If
it named something to put right, do that first. Then start the app by
hand, BEFORE step 4: Docker downloads it when it starts for the first
time, and the firewall of step 4 blocks the Internet.

  1. Open http://${ip}/ - user admin, password openmediavault
     (until step 8 changes it)
EOF
    if photostructure_project_known; then
        cat <<EOF
  2. Services > Compose > Files: select ${PS_PROJECT:-photostructure-compose},
     Check, then Up
EOF
    else
        cat <<EOF
  2. Services > Compose > Settings: Compose Files = ${APPS_DATASET}, Save
  3. Services > Compose > Files > Import one, path (the folder, not the
     file): /root/photostructure-omv-import
  4. Apply the yellow banner
  5. Select the new entry, Check, then Up
EOF
    fi
    cat <<EOF

Three wrong passwords lock the user admin. Then log in as root in a
second window and type: faillock --user admin --reset
Not now? Type skip, and start it later with: nas add

EOF
    local ans
    while true; do
        ans=""
        if ! IFS=$' \t\n' read -r -p "[?] Press Enter when it runs (or type skip): " ans; then
            echo; echo "No input; run this script again when PhotoStructure runs."; exit 0
        fi
        [[ "$ans" == "skip" ]] && { log "Continuing without PhotoStructure."; return 0; }
        photostructure_running && { log "PhotoStructure container found."; return 0; }
        echo "PhotoStructure does not run yet. (Up downloads it first: some minutes.)"
    done
}

# Before step 05: find the account made while installing Debian if it is not
# called "debian", and ask which one to remove.
choose_installer_account() {
    local cands ans="" c ok=0
    getent passwd "$OLD_USER" >/dev/null 2>&1 && return 0
    cands="$(installer_candidates)"
    [[ -n "$cands" ]] || return 0
    banner "Which account did the Debian installer create?"
    echo "There is no account '${OLD_USER}', but these login accounts are not NAS users:"
    # shellcheck disable=SC2086  # one account per line: split on purpose
    printf '    %s\n' $cands   # (IFS holds a line break: one account per line)
    echo "Step 05 removes the installer account (root stays the only admin)."
    echo
    while (( ! ok )); do
        ans=""
        IFS=$' \t\n' read -r -p "[?] Account to remove (Enter = keep them all): " ans || true
        if [[ -z "$ans" ]]; then
            state_set step05 "skipped (no installer account named)"
            return 1
        fi
        for c in $cands; do if [[ "$c" == "$ans" ]]; then ok=1; fi; done
        (( ok )) || echo "    '${ans}' is not one of the accounts listed."
    done
    OLD_USER="$ans"
    export OLD_USER
}

# Debian prints its own text at every login, above the banner: the kernel line
# ("Linux nas 6.17... x86_64", /etc/update-motd.d/10-uname) and the notice "The
# programs included with the Debian GNU/Linux system ..." (/etc/motd). The
# banner replaces both. Only Debian's own texts are switched off: a message of
# the day written by you stays. Quiet, never fatal; done at every start.
quiet_debian_motd() {
    # The notice: emptied, not deleted (Debian would create it again); a link
    # to Debian's text becomes an empty file (its target stays). Back:
    #   cp /usr/share/base-files/motd /etc/motd
    if [[ -s "$MOTD_FILE" ]] && cmp -s "$MOTD_FILE" "$MOTD_DEBIAN"; then
        if [[ -L "$MOTD_FILE" ]]; then rm -f "$MOTD_FILE" 2>/dev/null || true; fi
        : > "$MOTD_FILE" 2>/dev/null || true
    fi
    # The kernel line: Debian's script is moved aside for good (dpkg-divert;
    # an update of Debian's base-files then writes to the new name, which is
    # never run). Back:  dpkg-divert --rename --remove /etc/update-motd.d/10-uname
    if [[ -e "$MOTD_UNAME" ]] && command -v dpkg-divert >/dev/null 2>&1 &&
       [[ -z "$(dpkg-divert --list "$MOTD_UNAME" 2>/dev/null || true)" ]]; then
        dpkg-divert --quiet --local --rename --add "$MOTD_UNAME" >/dev/null 2>&1 || true
    fi
    return 0
}

# Step 01 of versions before 2026-12_05 kept its backups of debian.sources in
# /etc/apt/sources.list.d/, where apt notes "Ignoring file ..." at every run:
# they move to /etc/apt/, next to the backups of sources.list. Never fatal.
move_apt_backups() {
    local f
    for f in /etc/apt/sources.list.d/debian.sources.bak.*; do
        [[ -f "$f" ]] || continue
        mv -n -- "$f" /etc/apt/ 2>/dev/null || true
    done
    return 0
}

# Install the tools (nas-summary, nas-banner, the shared library and the release
# files) and the login scripts: the banner, and the question "Continue the NAS
# setup?".
install_tools_and_hint() {
    local f
    if [[ -f "${SCRIPT_DIR}/nas-summary.sh" ]]; then
        install -m 0755 "${SCRIPT_DIR}/nas-summary.sh" "$SUMMARY_BIN"
    fi
    # The everyday commands: nas (status, check, update, restore ...), nas-key
    # and nas-notify.
    # 'nas add' and 'nas snapshots' run this script again: remember its folder.
    if [[ -f "${SCRIPT_DIR}/nas.sh" ]]; then
        install -m 0755 "${SCRIPT_DIR}/nas.sh" "$NAS_BIN"
    fi
    if [[ -f "${SCRIPT_DIR}/nas-key.sh" ]]; then
        install -m 0755 "${SCRIPT_DIR}/nas-key.sh" "$KEY_BIN"
    fi
    if [[ -f "${SCRIPT_DIR}/nas-notify.sh" ]]; then
        install -m 0755 "${SCRIPT_DIR}/nas-notify.sh" "$NOTIFY_BIN"
    fi
    [[ "$(state_get scripts)" == "$SCRIPT_DIR" ]] || state_set scripts "$SCRIPT_DIR"
    # The version of the tools, for the summary (newer files that were only copied do not count).
    [[ "$(state_get version)" == "$SET_VERSION" ]] || state_set version "$SET_VERSION"
    install -d -m 0755 "$LIB_DIR"
    install -m 0644 "${SCRIPT_DIR}/nas-conf.sh" "${LIB_DIR}/nas-conf.sh"
    for f in "${SCRIPT_DIR}"/release-*.conf; do   # the release files, next to it
        if [[ -f "$f" ]]; then install -m 0644 "$f" "${LIB_DIR}/${f##*/}"; fi
    done
    # Welcome banner at every interactive root login (not inside tmux, where each
    # new window is a login too). ~/.hushlogin switches it off.
    if [[ -f "${SCRIPT_DIR}/nas-banner.sh" ]]; then
        install -m 0755 "${SCRIPT_DIR}/nas-banner.sh" "$BANNER_BIN"
        cat > "$BANNER_HOOK" <<'BANNER_EOF'
# Created by the NAS setup (00-install-all.sh): the welcome banner (nas-banner)
# at interactive root logins. Switch it off: touch ~/.hushlogin
if [ "$(id -u)" = 0 ] && [ -t 1 ] && [ -z "${TMUX:-}" ] && [ -z "${NAS_SETUP_RUNNING:-}" ] && \
   [ -x /usr/local/sbin/nas-banner ]; then
    /usr/local/sbin/nas-banner --login 2>/dev/null || true
fi
BANNER_EOF
        chmod 0644 "$BANNER_HOOK"
        quiet_debian_motd
    fi
    # At every interactive root login until the setup is complete: offer to
    # continue. Over SSH it runs inside tmux (if installed), so a dropped
    # connection does not stop it: the next login reattaches. (tmux -2: a
    # terminal that calls itself only "xterm", such as PuTTY, still gets the
    # banner's 256 colours.)
    cat > "$HINT_FILE" <<EOF
# Created by the NAS setup (00-install-all.sh); removed when the setup is complete.
if [ "\$(id -u)" = 0 ] && [ -t 0 ] && [ -z "\${NAS_SETUP_RUNNING:-}" ] && [ -z "\${TMUX:-}" ] && \\
   [ -f '${SCRIPT_DIR}/00-install-all.sh' ] && ! grep -q '^complete=' '${STATE_FILE}' 2>/dev/null; then
    echo ""
    if command -v tmux >/dev/null 2>&1 && tmux has-session -t nas-setup 2>/dev/null; then
        echo "*** The NAS setup is running in the background (tmux session 'nas-setup')."
        printf '*** Show it now? [Y/n] '
        read nas_ans || { nas_ans=n; echo; }
        case "\$nas_ans" in
            [Nn]*) echo "*** Later:  tmux -2 attach -t nas-setup" ;;
            *) tmux -2 attach -t nas-setup ;;
        esac
    else
        echo "*** The NAS setup is not finished."
        printf '*** Continue it now? [Y/n] '
        read nas_ans || { nas_ans=n; echo; }
        case "\$nas_ans" in
            [Nn]*) echo "*** Later:  bash '${SCRIPT_DIR}/00-install-all.sh'" ;;
            *) if [ -n "\${SSH_CONNECTION:-}" ] && command -v tmux >/dev/null 2>&1; then
                   tmux -2 new-session -s nas-setup "NAS_SETUP_RUNNING=1 bash '${SCRIPT_DIR}/00-install-all.sh'; echo; printf 'Press Enter to close this window. '; read x"
               else
                   NAS_SETUP_RUNNING=1 NAS_BANNER_SHOWN=1 bash '${SCRIPT_DIR}/00-install-all.sh'
               fi ;;
        esac
    fi
    unset nas_ans
fi
# Another account (e.g. the one made while installing Debian): the setup goes
# on as root only - said in bold red, so it is not missed.
if [ "\$(id -u)" != 0 ] && [ -t 1 ]; then
    nas_msg="*** The NAS setup is not finished. It continues as root: log in as root, or type  su -"
    if [ -z "\${NO_COLOR:-}" ] && [ "\${TERM:-dumb}" != dumb ]; then
        printf '\n\033[1;31m%s\033[0m\n' "\$nas_msg"
    else
        printf '\n%s\n' "\$nas_msg"
    fi
    unset nas_msg
fi
EOF
    chmod 0644 "$HINT_FILE"
    # On the disk now: a power cut within the next half minute would leave the
    # new files empty (this set too, when it has just been moved).
    sync
}

# A few checks that save a failed step later. No Internet, too little room on
# the OS disk and Secure Boot stop the setup before step 01; everything else is
# a warning. (They run after the setup's own tools and login hints are in place,
# but before the first question and before any package is installed.)
preflight() {
    local mem_kb avail_kb free_n=0 usb="" dev size model serial tran rm content rootpw
    work "Checking this computer"
    # Internet: step 01 downloads OMV, step 02 OpenZFS, step 03 Docker.
    if ! step_done 01; then
        if getent ahosts deb.debian.org >/dev/null 2>&1 && getent ahosts github.com >/dev/null 2>&1; then
            log "Internet/DNS: OK (deb.debian.org, github.com resolve)."
        else
            die "No Internet (deb.debian.org / github.com cannot be resolved), but step 1 has to download OpenMediaVault. Check the network cable and your router, then start the setup again. (For a closer look: ip -4 addr; ip route; cat /etc/resolv.conf)"
        fi
    fi
    # Space on the OS disk: OMV, the Proxmox kernel and their downloads take
    # about 2 GB (before step 01 only).
    if ! step_done 01; then
        avail_kb="$(df -Pk / 2>/dev/null | awk 'NR == 2 { print $4 }' || true)"
        if [[ "$avail_kb" =~ ^[0-9]+$ ]]; then
            if (( avail_kb < 2 * 1024 * 1024 )); then
                die "Only $(( avail_kb / 1024 )) MiB free on the OS disk. OMV and the kernels need about 2 GB: install Debian on a larger disk (16 GB or more)."
            elif (( avail_kb < 4 * 1024 * 1024 )); then
                warn "Only $(( avail_kb / 1024 )) MiB free on the OS disk. That is enough for the setup, but little for updates and logs (16 GB or more is better)."
            else
                log "Free on the OS disk: $(( avail_kb / 1024 / 1024 )) GiB."
            fi
        fi
    fi
    # The Proxmox kernel is signed by Proxmox: Debian's boot loader refuses it
    # while UEFI Secure Boot is on. Stop before any package is installed.
    if [[ "$NAS_KERNEL" == "proxmox" && "$(uname -r)" != *-pve && "${NAS_SECUREBOOT_OK:-0}" != "1" ]] && secure_boot_on; then
        die "UEFI Secure Boot is switched on: this computer would refuse to start the kernel (the core of the system) that the setup installs, because Proxmox has signed it and not Debian. Switch Secure Boot off - a PC: in its firmware setup (often the key Del or F2 right after switching it on); Hyper-V: VM > Settings > Security > 'Enable Secure Boot' - and start the setup again. (To keep Debian's own kernel instead, for which ZFS is then built with DKMS: NAS_KERNEL=debian bash ${SCRIPT_DIR}/00-install-all.sh)"
    fi
    # Room on /boot (a partition of its own with an encrypted OS disk): the
    # Proxmox kernel and its initrd need about 150-300 MB.
    if ! step_done 02 && [[ "$NAS_KERNEL" == "proxmox" && "$(uname -r)" != *-pve ]]; then
        avail_kb="$(df -Pk /boot 2>/dev/null | awk 'NR == 2 { print $4 }' || true)"
        if [[ "$avail_kb" =~ ^[0-9]+$ ]] && (( avail_kb < 400 * 1024 )); then
            log "Only $(( avail_kb / 1024 )) MiB free on /boot. The Proxmox kernel needs about 150-300 MB there; if it does not fit, the setup offers to remove older Debian kernels."
        fi
    fi
    mem_kb="$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null || echo 0)"
    if (( mem_kb > 0 && mem_kb < 3800000 )) && ! step_done 01; then
        warn "Only $(( mem_kb / 1024 )) MiB RAM. OMV with ZFS wants 4 GiB or more; with less it works, but slowly."
    else
        log "RAM: $(( mem_kb / 1024 / 1024 )) GiB."
    fi
    rootpw="$(passwd -S root 2>/dev/null | awk '{ print $2 }')"
    if [[ "$rootpw" != "P" ]]; then
        warn "root has no password. The NAS's own screen and step 05 need one: stop here with Ctrl+C, type  sudo passwd root  and start the setup again."
    fi
    if [[ -n "${SSH_CONNECTION:-}" && -z "${TMUX:-}" && -z "${STY:-}" ]]; then
        [[ -n "$NAS_SCREEN" ]] ||   # (the picture says it all the time)
            warn "Keep this window open: if the connection ends, the running step stops (starting the setup again continues it). After the first restart the setup runs in the background (tmux), and the window may be closed."
    fi
    # Disks for the pool (before step 02 only).
    if ! step_done 02; then
        while IFS=$'\t' read -r dev size model serial tran rm content; do
            [[ -n "$dev" ]] || continue
            if [[ "$rm" == "1" || "$tran" == "usb" ]]; then usb+="${dev} "; continue; fi
            free_n=$((free_n + 1))
            [[ "$content" == "-" ]] && content=""
            log "Free disk: ${dev}  $(nas_hsize "$size")  ${model}${content:+  (on it: ${content})}"
        done < <(nas_candidate_disks)
        (( free_n > 0 )) || step_done 01 ||   # (step 02 comes next then, with pages of its own for this)
            warn "No free internal disk for your data was found yet. Step 2 needs your data disks: connect them before that, while the NAS is switched off. Are they connected already? Then go on: step 2 shows which disks the setup sees, and what to do."
        [[ -z "$usb" ]] || warn "USB/removable disk(s) connected: ${usb}- remove the stick that you installed Debian from before step 2, so that it cannot be mistaken for a disk for your data."
    fi
}

# setup_complete: no question at the next login any more. With the progress screen only when
# the last page that waits for Enter has been read: whoever closes the window before that is
# asked at the next login, and sees these pages again.
setup_complete() {
    state_set complete "yes $(date '+%F %T')"
    state_set finished yes
    state_del details
    rm -f "$HINT_FILE"
}
# What the summary marks with "!!!", each point as one sentence, as a note: with the
# progress screen the summary itself is only in its file and in the log. (Not the remark
# about kernels without the ZFS module: Debian's own stay on every NAS as a fallback. Not
# the files of the key: its line "Encryption key" has named what is wrong with them.)
summary_problems() {   # summary_problems FILE
    local marked
    marked="$(awk '
        function out(   f) {
            if (block ~ /!!!/ && block !~ /A kernel marked NO|^ *(!!! )?(Backup|Sheet|Unencrypted) /) {
                gsub(/  +/, " ", block); sub(/ *!!! *$/, "", block)
                if (block ~ /!!! differs/) {   # (a line of the table: name, kind, number now, number in the files)
                    split(block, f, " ")
                    block = "The " f[2] " " f[1] " has the number " f[3] " here, but " f[4] " in the files on the disks. This sorts it out: nas add"
                }
                sub(/^ *(!!!)? */, "", block); sub(/,? *!!! */, ": ", block)
                print "- " block
            }
            block = ""
        }
        /^    [^ ]/ { out(); block = $0; next }
        block != "" && /^                  +[^ ]/ { block = block " " $0; next }
        { out() }
        END { out() }' "$1" 2>/dev/null || true)"
    [[ -z "$marked" ]] || nas_note "The summary of your NAS names something to put right:"$'\n'"$marked"
}

# A line of the last page; a long text goes on below itself.
overview_line() {   # overview_line LABEL TEXT [nas_ok|nas_hl]
    local line
    while IFS= read -r line; do
        printf '%s%s\n' "${line:0:19}" "$("${3:-nas_say}" "${line:19}")"
    done < <(nas_wrap "$(printf '%19s' '')" "$(printf '  %-16s ' "$1")" 77 <<< "$2")
}
# How the NAS is: the first lines of its summary. As it should be in green, wrong in red.
# (A long line about something wrong is cut: the page "Please read this" had all of it.)
overview_state() {   # overview_state SUMMARY-FILE
    local label text look
    while IFS='|' read -r label text; do
        case "${label}|${text}" in
            *"!!!"* | *" NOT "* | *"has findings"* | *"is not running"* | *"no snapshot jobs"* | *"no firewall"*) look=nas_hl ;;
            "Pool|"*": ONLINE,"* | *"|in place; "* | *": no findings" | "Snapshots|"*" jobs"* | *"|blocked ("* | *": notifications running"*) look=nas_ok ;;
            "Pool|"*) look=nas_hl ;;   # (DEGRADED ...)
            *) look=nas_say ;;
        esac
        overview_line "$label" "$text" "$look"
    done < <(awk '
        function out() {
            if (text ~ /^!!!/ && length(text) > 58 && match(text, /[:.] /)) text = substr(text, 1, RSTART - 1)
            sub(/see section 8/, "see: nas disks", text); sub(/\(section 2\)/, "(see: nas key)", text)
            if (label != "") print label "|" text
            label = ""
        }
        /^  At a glance/ { on = 1; next }
        on && /^ *$/ { exit }
        on && /^    [^ ]/ {
            out()
            if (/^    (Pool|Encryption key|Disks|Snapshots|Internet|Phone) /) {
                label = substr($0, 5, 16); sub(/ +$/, "", label); text = substr($0, 22)
            }
            next
        }
        on && label != "" { sub(/^ +/, ""); text = text " " $0 }
        END { out() }' "$1" 2>/dev/null || true)
}
# The last page, which stays on the screen: how to reach the NAS, and how it is.
ready_message() {   # ready_message SUMMARY-FILE
    local ip url shares=()
    ip="$(nas_address)"
    [[ -n "$NAS_SCREEN" ]] || show_nas_banner "is ready  ·  welcome home"
    banner "${NAS_NAME:-Your NAS} is ready" nas_ok
    if (( CONF_LOADED )); then mapfile -t shares < <(nas_smb_shares); fi
    if (( ${#shares[@]} > 0 )); then
        overview_line "Shared folders" "$(nas_join ', ' "${shares[@]}")"
        overview_line "  Windows" "\\\\${ip}   (in the address bar of the Explorer)"
        overview_line "  Mac, iPhone" "smb://${ip}   (Connect to Server)"
    fi
    if (( ${#SMB_USERS[@]} > 0 )); then overview_line "Users" "$(nas_join ', ' "${SMB_USERS[@]}")   (with the passwords of step 3)"; fi
    url="$(sed -n 's/^    Address .* web UI \(http.*\)$/\1/p' "$1" 2>/dev/null | head -n 1 || true)"
    overview_line "Web page" "${url:-https://${ip}/}   (user admin)"
    if (( CONF_LOADED )) && [[ "$PHOTOSTRUCTURE" == "yes" ]] && photostructure_running; then
        overview_line "PhotoStructure" "http://${ip}:${PS_PORT}/"
    fi
    overview_line "Administration" "ssh root@${ip}"
    echo
    overview_state "$1"
    echo
    overview_line "Every day" "nas (the NAS at a glance), nas check, nas update, nas help"
}
# The files to copy off the NAS, and how.
copy_message() {
    local ip
    ip="$(nas_address)"
    banner "All steps are done" nas_ok
    cat <<EOF
$(nas_hl "Copy these files OFF the NAS - today. Without the key the data is lost.")
If the disk Debian runs on fails, they are the way back to your data.

On your own computer open a new window (Windows: PowerShell, macOS: Terminal)
and paste these lines one by one. Each asks for root's password (or uses your
SSH key); the file lands in the folder that the window names. (Or: WinSCP.)

  scp root@${ip}:${KEY_BACKUP_DIR}/${POOL_NAME}.key.enc .
  scp root@${ip}:${KEY_SHEET_ENC} .
  scp root@${ip}:/root/NAS-SETUP-SUMMARY.txt .
  scp root@${ip}:${NAS_CONF_FILE} .

The first two are the backup of the key and its recovery sheet: encrypted, so
a USB stick or the cloud is fine; keep the passphrase apart from them. The
others are the overview and your answers. Keep the folder nas-setup (or its
ZIP file) with them: the way back starts with it.
EOF
}
# What is left to do by hand.
todo_message() {
    banner "Still to do, in the next days"
    cat <<EOF
  - Your router: give the NAS its address $(nas_address) for good ("always
    assign the same address"). Otherwise the addresses of these pages change.
  - Let everyone open the shared folders once, on computer and phone, with
    their name and password of step 3. The addresses are on the next page.
  - Back up your data: $(nas_hl "a NAS alone is no backup.") The simplest way: copy
    the folders to a USB disk at your computer, and keep it somewhere else.
  - Once a month, type:  nas update   (no update comes by itself)
  - The rest: the checklist, section 10 of NAS-SETUP-SUMMARY.txt.

  Do you still know the passphrase?   nas key test
  Add users or shared folders later:  nas add
  Change the snapshot plan:           nas snapshots
EOF
}

# ------------------------------ Root and its folder ---------------------------
# The setup runs as root, from /root/nas-setup. Started by another account it
# starts again as root; started from a home folder or a temporary one it moves
# its files to /root/nas-setup and starts again from there.
SETUP_HOME=/root/nas-setup

# become_root [ARG...]: this script again as root, with the same arguments and
# the same environment (e.g. NAS_KERNEL=debian). su asks for root's password;
# for a member of the group sudo, sudo asks for their own. Never returns.
become_root() {
    local self use_sudo=0 how
    self="$(readlink -f "${BASH_SOURCE[0]}")"
    [[ -t 0 ]] || die "Run this script as root: log in as root (or type su - and root's password), then: bash ${self}"
    how="su, which asks for root's password (set while installing Debian)"
    if [[ " $(id -nG 2>/dev/null || true) " == *" sudo "* ]] && command -v sudo >/dev/null 2>&1; then
        use_sudo=1
        how="sudo, which asks for the password of $(id -un 2>/dev/null || echo 'your account')"
    fi
    log "The setup runs as root: starting it again with ${how}."
    echo "    If that fails: log in as root (or type su -), then run:  bash ${self}"
    if (( use_sudo )); then
        exec sudo -E -- env HOME=/root bash "$self" "$@"
    fi
    exec su -s /bin/bash -c 'exec bash "$0" "$@"' -- root "$self" "$@"
}

# Only one setup at a time (console and SSH, or two SSH sessions): the lock is
# held (file descriptor 9) until the script ends.
take_lock() {
    exec 9> /run/lock/nas-setup.lock
    if ! flock -n 9; then
        die "The setup is already running in another session.$(command -v tmux >/dev/null 2>&1 && tmux has-session -t nas-setup 2>/dev/null && echo " Show it with: tmux -2 attach -t nas-setup")"
    fi
}

# set_version FILE: the version of a set, from the header of its 00-install-all.sh.
set_version() {
    awk 'match($0, /\(20[0-9][0-9]-[0-9][0-9]_[0-9][0-9]\)/) { print substr($0, RSTART + 1, RLENGTH - 2); exit }' "$1"
}

# Is FOLDER the home folder of an account?
is_home_dir() {
    local h
    while IFS=: read -r _ _ _ _ _ h _; do
        if [[ "$h" == "$1" ]]; then return 0; fi
    done < <(getent passwd || true)
    return 1
}

# move_scripts REASON [ARG...]: moves the set's own files - the scripts, the
# release file, README.md, LICENSE and the answers (nas.conf) - from this folder to
# /root/nas-setup, makes them root's and runs this script again from there,
# with the same arguments. Everything is copied first; the old files are
# removed only when every copy is in place, so a failure moves nothing. Newer
# scripts replace older ones; a nas.conf there is kept. Two that differ stop
# it, and so does a nas.conf of this folder that differs from the answers in
# use when the setup last ran in another folder. Other files stay where they
# are; the old folder is removed when nothing else is left in it (outside the
# home and temporary folders: only a folder named like the set's own,
# nas-setup...). Never returns.
move_scripts() {
    local why="$1" src="$SCRIPT_DIR" dest stage f d made=0 note="" files=() left=() last hint own=0 q
    shift
    # Where to: /root/nas-setup - also where a link of that name leads, but
    # not back into a home or a temporary folder.
    dest="$(readlink -f "$SETUP_HOME" 2>/dev/null || true)"
    [[ -n "$dest" ]] || die "Cannot use ${SETUP_HOME}; copy the scripts to a folder of root's by hand."
    if [[ "$dest" == "$(cd "$src" && pwd -P)" ]]; then
        die "${SETUP_HOME} is a link to ${src}${why}: delete the link (rm ${SETUP_HOME}), then run: bash ${src}/00-install-all.sh   (it moves the files there)"
    fi
    case "$dest" in
        /|/home|/home/*|/tmp|/tmp/*|/var/tmp|/var/tmp/*|/run|/run/*)
            die "The scripts are in ${src}${why}, but ${SETUP_HOME} leads to ${dest}: make ${SETUP_HOME} a folder of its own, then run this script again." ;;
    esac
    [[ ! -e "$dest" || -d "$dest" ]] || die "${dest} is not a folder: rename it, then run this script again."
    take_lock   # never under a setup that is running in another session
    log "The scripts are in ${src}${why}: moving them to ${dest}."
    for f in 00-install-all.sh "${STEP_FILE[@]}" nas-lib.sh nas-conf.sh nas-screen.sh release-debian13.conf \
             nas-summary.sh nas-after-update.sh nas-notify.sh nas.sh nas-key.sh nas-banner.sh \
             README.md LICENSE nas.conf; do
        [[ -e "${src}/${f}" || -L "${src}/${f}" ]] || continue
        if [[ -L "${src}/${f}" || ! -f "${src}/${f}" ]]; then
            die "${src}/${f} is a link or not a file; nothing was moved. Copy the scripts to ${dest} by hand: cp -L '${src}'/* ${dest}/"
        fi
        files+=("$f")
    done
    # (The nas.conf in ${dest} holds the setup's answers only if the setup last
    # ran there: see the check of "scripts=" in the main part, which runs when
    # this script has started again from ${dest}.)
    last="$(state_get scripts)"
    if [[ -n "$last" ]]; then last="$(readlink -f -- "$last" 2>/dev/null || printf '%s' "$last")"; fi
    # A nas.conf that this set brings into a ${dest} without one is read as the
    # setup's own once it is there. It is that only if the setup last ran in
    # this folder. If it last ran elsewhere, the NAS works with the tools'
    # copy, and a file that differs from it stays out: it may be an older one.
    if [[ -n "$last" && "$last" != "$src" && -f "${src}/nas.conf" && ! -f "${dest}/nas.conf" && -f "$NAS_CONF_SYSTEM" ]] &&
       ! cmp -s "${src}/nas.conf" "$NAS_CONF_SYSTEM"; then
        # (%q: the file's name as a shell reads it back, whatever the folder
        # is called - a blank or a quote in it must not change the command.)
        printf -v q '%q' "${src}/nas.conf"
        die "${src}/nas.conf differs from the answers this NAS works with (${NAS_CONF_SYSTEM}). The setup last ran in ${last}, not here, so this file may be an older one; nothing was moved. To go on with the answers in use: mv ${q} ${q}.old   To use this file instead: install -m 0600 ${q} ${NAS_CONF_SYSTEM}   Then run this script again. (To see what differs: diff ${q} ${NAS_CONF_SYSTEM})"
    fi
    if [[ "$last" == "$src" && -f "${src}/nas.conf" ]]; then own=1; fi
    if [[ "$last" == "$dest" ]]; then last=""; fi
    if [[ -f "${src}/nas.conf" && -f "${dest}/nas.conf" ]] && ! cmp -s "${src}/nas.conf" "${dest}/nas.conf"; then
        hint="${dest}/nas.conf: the setup's so far"
        if [[ -n "$last" ]]; then hint="the setup last ran in ${last}, not in ${dest}"; fi
        die "${src}/nas.conf and ${dest}/nas.conf differ; nothing was moved. Keep the one with your answers (${hint}) and delete the other, then run this script again."
    fi
    if [[ -f "${dest}/00-install-all.sh" ]]; then note+="; they replace the older scripts there"; fi
    if [[ -f "${dest}/nas.conf" && ! -f "${src}/nas.conf" ]]; then
        if [[ -n "$last" ]]; then note+="; the nas.conf there stays"; else note+="; its nas.conf (your answers) stays"; fi
    fi
    if [[ ! -d "$dest" ]]; then
        install -d -m 0700 "$dest"
        made=1
    fi
    # Copied into a folder next to the files they replace (same file system:
    # moving them into place cannot fail halfway).
    if ! stage="$(mktemp -d "${dest}/.moving.XXXXXX")"; then
        if (( made )); then rmdir -- "$dest" 2>/dev/null || true; fi
        die "Could not write to ${dest}; nothing was moved."
    fi
    for f in "${files[@]}"; do
        if ! cp --preserve=mode,timestamps -- "${src}/${f}" "${stage}/${f}" ||
           ! chown root:root -- "${stage}/${f}" || ! chmod go-w -- "${stage}/${f}"; then
            rm -rf -- "$stage"
            if (( made )); then rmdir -- "$dest" 2>/dev/null || true; fi
            die "Could not copy ${src}/${f} to ${dest} (disk full?); nothing was moved."
        fi
    done
    if [[ -f "${stage}/nas.conf" ]]; then chmod 0600 "${stage}/nas.conf"; fi
    for f in "${files[@]}"; do
        mv -f -- "${stage}/${f}" "${dest}/${f}"
    done
    # The folder the setup last ran in has moved, and its nas.conf with it: the
    # record follows, so that the check of "scripts=" in the main part takes
    # that file for the setup's own (it is, and it can hold an answer changed
    # by hand for a --rerun).
    if (( own )); then state_set scripts "$dest"; fi
    rmdir -- "$stage" 2>/dev/null || true
    for f in "${files[@]}"; do
        rm -f -- "${src}/${f}" || warn "Could not remove ${src}/${f} (it is in ${dest} as well)."
    done
    # The emptied folder goes, and a package folder around it that held only
    # it (nas-setup-2026-11_02/nas-setup) - never a home folder, /home or /tmp.
    # Outside the home and temporary folders only a folder named like the
    # set's own goes: there the files can lie loose in a folder of the system
    # (/opt, /srv, the folder a USB stick is mounted on).
    cd "$dest" || die "Cannot change to ${dest}."
    d="$src"
    while [[ -n "$d" ]]; do
        case "$d" in
            /|/home|/tmp|/var|/var/tmp) break ;;
            /home/*|/tmp/*|/var/tmp/*) ;;
            *) case "${d##*/}" in nas-setup*) ;; *) break ;; esac ;;
        esac
        if is_home_dir "$d" || ! rmdir -- "$d" 2>/dev/null; then break; fi
        d="${d%/*}"
        case "${d##*/}" in nas-setup*) ;; *) break ;; esac
    done
    # What stays behind (not listed for a home folder or /tmp itself).
    case "$src" in /tmp|/var/tmp) ;; *)
        if [[ -d "$src" ]] && ! is_home_dir "$src"; then
            mapfile -t left < <(ls -A -- "$src" 2>/dev/null || true)
            if (( ${#left[@]} > 10 )); then
                left=("${left[@]:0:10}" "... (${#left[@]} in all)")
            fi
            if (( ${#left[@]} > 0 )); then
                log "Left in ${src} (not part of the setup): $(nas_join ', ' "${left[@]}")"
            fi
        fi ;;
    esac
    log "Moved ${#files[@]} files to ${dest}${note}. Starting again from there."
    exec bash "${dest}/00-install-all.sh" "$@"
}

# ----------------------------------- Main -------------------------------------
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
export NAS_SETUP_RUNNING=1

RERUN=""
STATUS_ONLY=0
ARGS=("$@")
while (( $# > 0 )); do
    case "$1" in
        --status)  STATUS_ONLY=1 ;;
        --details) DETAILS=1 ;;
        --rerun)
            RERUN="${2:-}"
            [[ "$RERUN" =~ ^(0[13456789]|10)$ ]] || \
                die "--rerun accepts 01, 03, 04, 05, 06, 07, 08, 09 or 10. Step 02 destroys the pool; run it directly only if that is really intended (its --refresh and --import modes are safe)."
            shift ;;
        -h|--help) awk 'NR > 2 && /^# ---/ { exit } NR > 1' "$0"; exit 0 ;;
        *) die "Unknown option '$1' (see --help)." ;;
    esac
    shift
done
set -- "${ARGS[@]}"
# Not root (e.g. the account from the installation): start again as root.
[[ "$EUID" -eq 0 ]] || become_root "$@"

# A newer set that was copied into this folder instead of over it (scp -r, WinSCP) is the one
# that is meant: it starts, and moves its files up here.
SET_VERSION="$(set_version "${BASH_SOURCE[0]}")"
newer="${SCRIPT_DIR}/nas-setup/00-install-all.sh"
if [[ -f "$newer" && "$(set_version "$newer")" > "$SET_VERSION" ]]; then
    log "Newer scripts lie in ${newer%/*}: going on with them."
    exec bash "$newer" "$@"
fi
# All files of the set present? (Listed together, not one per run.)
missing=()
for f in nas-lib.sh nas-conf.sh nas-screen.sh release-debian13.conf nas-summary.sh nas-after-update.sh nas-notify.sh \
         nas.sh nas-key.sh "${STEP_FILE[@]}"; do
    [[ -f "${SCRIPT_DIR}/${f}" ]] || missing+=("$f")
done
(( ${#missing[@]} == 0 )) || \
    die "These files are missing in ${SCRIPT_DIR}: $(printf '%s ' "${missing[@]}")- copy the complete script set (every file of the package, version 2026-12_11 or newer)."
# Scripts copied through Windows may have CRLF line endings ("$'\r': command
# not found"). They are this set's own files: repair them.
for f in "${SCRIPT_DIR}"/*.sh; do
    [[ -f "$f" ]] || continue
    if grep -q $'\r' "$f"; then
        sed -i 's/\r$//' "$f"
        log "Removed Windows line endings from ${f##*/}."
    fi
done
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-lib.sh"          # need_internet / restore_internet
# However this script ends - a step that fails or is declined, Ctrl-C, a
# dropped session: the Internet it opened is closed again. With the progress screen
# the reason of an unexpected end is shown, and the terminal is given back.
finish() {
    local rc="$1"
    trap '' INT TERM HUP   # (Ctrl+C a second time must not cut this short)
    restore_internet
    if [[ -n "$NAS_SCREEN" ]] && (( rc != 0 && ! END_SAID )); then
        END_SAID=1
        trap '' INT TERM HUP   # (restore_internet clears them)
        case "$rc" in
            129|130|143) if screen_talking; then nas_visible; echo; echo; else screen_notes; nas_talk "The setup was interrupted"; fi ;;
            *)
                screen_failed "The setup cannot go on" "$LOG_FILE" "${NAS_LOG_FD:-}"
                echo
                trap - INT TERM HUP   # (from here on the terminal is as before)
                if ask_yn "Try again now?" y; then start_again; fi
                echo ;;
        esac
        say_later
    fi
    screen_end
}
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-screen.sh"       # the progress screen
trap 'finish $?' EXIT
catch_ctrl_c

if (( STATUS_ONLY )); then
    [[ -n "$(nas_conf_find)" ]] && nas_conf_load >/dev/null 2>&1 && CONF_LOADED=1
    show_status; exit 0
fi

[[ -t 0 ]] || die "Run this script interactively (the steps ask questions)."
nas_release_require   # @release: Debian and OMV release (release-<id>.conf)
command -v script >/dev/null 2>&1 || die "'script' (util-linux) is missing."
# The scripts in a home folder (e.g. copied with scp; step 05 deletes the
# installer account's home), in a temporary one or anywhere else outside /root
# (a shared folder, a USB stick): moved to /root/nas-setup, then this script
# starts again from there. Its folder is recorded (scripts= in the state file)
# and 'nas add', 'nas snapshots' and 'nas notify setup' later start it from
# there as root: in a folder that others can write, they could change it.
case "$SCRIPT_DIR" in
    /run/*)
        die "Keep the scripts in a persistent folder (e.g. /root/nas-setup), not ${SCRIPT_DIR}: the setup continues after reboots." ;;
    /tmp|/tmp/*|/var/tmp|/var/tmp/*)
        move_scripts ", a temporary folder" "$@" ;;
    /home/*)
        move_scripts ", a home folder (step 05 deletes the installer account's home)" "$@" ;;
    "${SETUP_HOME}/nas-setup")
        move_scripts ", one folder too deep" "$@" ;;
    /root|/root/*) ;;
    *)
        move_scripts ", outside root's own folder /root" "$@" ;;
esac
take_lock
install -d -m 0700 "$STATE_DIR"
[[ -f "$STATE_FILE" ]] || : > "$STATE_FILE"
chmod 0600 "$STATE_FILE"
# The nas.conf next to these scripts is read as the configuration and written
# over the tools' copy and the pool's. It holds the setup's answers while the
# setup last ran in this folder. If it last ran in another one (scripts= in
# the state file), a nas.conf lying here can be older than the answers in use
# - a set left in /root/nas-setup while later versions ran elsewhere, and now
# new files moved or copied over it: it must not replace them without a word.
LAST_DIR="$(state_get scripts)"
if [[ -n "$LAST_DIR" && -z "${NAS_CONF:-}" && -f "${SCRIPT_DIR}/nas.conf" && -f "$NAS_CONF_SYSTEM" &&
      "$(readlink -f -- "$LAST_DIR" 2>/dev/null || printf '%s' "$LAST_DIR")" != "$SCRIPT_DIR" ]] &&
   ! cmp -s "${SCRIPT_DIR}/nas.conf" "$NAS_CONF_SYSTEM"; then
    die "${SCRIPT_DIR}/nas.conf differs from the answers this NAS works with (${NAS_CONF_SYSTEM}). The setup last ran in ${LAST_DIR}, not here, so this file may be an older one; it was not used. To go on with the answers in use: cp -p ${NAS_CONF_SYSTEM} ${SCRIPT_DIR}/nas.conf   To use this file instead: cp -p ${SCRIPT_DIR}/nas.conf ${NAS_CONF_SYSTEM}   Then run: bash ${SCRIPT_DIR}/00-install-all.sh${RERUN:+ --rerun ${RERUN}}   (To see what differs: diff ${SCRIPT_DIR}/nas.conf ${NAS_CONF_SYSTEM})"
fi
# The progress screen, from here on (--details: kept until the setup is complete).
if (( DETAILS )); then state_set details yes; elif [[ -n "$(state_get details)" ]]; then DETAILS=1; fi
# (finished= stays, also while a step runs again: that is no new installation.)
if [[ -n "$(state_get complete)$(state_get finished)" ]]; then WAS_COMPLETE=1; state_set finished yes; fi
SCREEN_LATER="$WAS_COMPLETE"
install -d -m 0700 "$LOG_DIR"
LOG_FILE="${LOG_DIR}/00-$(date '+%Y%m%d-%H%M%S').log"
LAST_LOG="$LOG_FILE"
screen_begin "$LOG_FILE"
SCREEN_WINDOW=""   # what the picture says about this window
if [[ -n "${TMUX:-}${STY:-}" ]]; then
    SCREEN_WINDOW="You may close this window: the setup goes on. Log in again to see it."
elif [[ -n "${SSH_CONNECTION:-}" ]]; then
    SCREEN_WINDOW="Please leave this window open."
fi
[[ -n "${NAS_BANNER_SHOWN:-}" || -n "$NAS_SCREEN" ]] || show_nas_banner   # (the login just showed it)
export NAS_BANNER_SHOWN=1
work "Checking what is already done"
NAS_KERNEL="${NAS_KERNEL:-$(state_get kernel)}"
if [[ -z "$NAS_KERNEL" && "$(dpkg --print-architecture 2>/dev/null || echo amd64)" != "amd64" ]]; then
    NAS_KERNEL="debian"
    log "This is not an amd64 machine: there is no Proxmox kernel for it, the Debian kernel (DKMS) is used."
fi
NAS_KERNEL="${NAS_KERNEL:-proxmox}"
[[ "$NAS_KERNEL" == "proxmox" || "$NAS_KERNEL" == "debian" ]] || die "NAS_KERNEL must be 'proxmox' or 'debian'."
state_set kernel "$NAS_KERNEL"
export NAS_KERNEL
install_tools_and_hint
move_apt_backups
check_pending_reboot

# What can stop the setup comes before the first question. (detect_existing before
# it: with OMV installed by hand, step 01 needs no check any more.)
welcome
if ! step_done 02; then
    detect_existing
    preflight
    screen_notes
fi
ensure_config || true
ask_hostname   # first start only; the first run without nas.conf asked it already

work "Checking what is already done"
detect_existing
(( CONF_LOADED )) && detect_upgrades
if [[ -n "$RERUN" ]]; then
    state_del "step${RERUN}"
    state_del complete
fi
show_status
screen_notes

# Step 01: base system + OMV + Proxmox kernel  ->  reboot
if ! step_done 01; then
    need_internet 60   # (--rerun 01 on a finished NAS: its firewall blocks the downloads)
    run_step 01
    restore_internet
    catch_ctrl_c
    require_reboot 01 "Step 1 is done: Debian and OpenMediaVault."
fi

# A run that stopped after 02 --import, before the configuration stored on the
# pool was offered: finish that now (offer it, then the reboot). Until then the
# pool's copy is never overwritten (state "poolcopy"; it goes after the last
# question, so that a run cut off at one of them comes back here).
if step_done 02 && [[ -n "$(state_get poolcopy)" ]]; then
    STEP_SHOWN=02
    (( CONF_LOADED )) || { ensure_config || die "No configuration (nas.conf) found."; }
    STORED_CONF="$(stored_config || true)"
    if [[ -z "$STORED_CONF" ]] || ! cmp -s "$NAS_CONF_FILE" "$STORED_CONF"; then adopt_pool_config; fi
    restore_hostname
    state_del poolcopy
    install_config
    state_del zfsunits   # (02 --refresh after the reboot: see below, after an IMPORT)
    state_set confapplied "$UNITS_VERSION"
    require_reboot 02 "Step 2 is done: your data is back."
fi

# Step 02: encrypted pool (create, or import an existing one)  ->  reboot
if ! step_done 02; then
    ensure_proxmox_kernel
    choose_step02_mode
    if [[ "$STEP02_MODE" == "import" ]]; then
        HOLD_POOL_COPY=1   # the configuration stored on the pool is read before it is replaced
        state_set poolcopy hold   # (also over a run that stops before it is offered)
        run_step 02 --import
        screen_notes       # (cut off here, the next start offers the pool's configuration: poolcopy)
        STEP_SHOWN=02      # (what follows up to the restart belongs to it)
        if (( CONF_LOADED == 0 )); then
            ensure_config || { first_config; load_config "${SCRIPT_DIR}/nas.conf"; }
            run_script "02-refresh" "${STEP_FILE[02]}" --refresh || refresh_failed
        else
            adopt_pool_config
        fi
        restore_hostname   # the earlier installation's host name, from the pool
        HOLD_POOL_COPY=0
        state_del poolcopy
    else
        if (( CONF_LOADED == 0 )); then
            first_config
            load_config "${SCRIPT_DIR}/nas.conf"
        fi
        run_step 02
        # (Only now: until the new pool exists, a hold that an IMPORT left
        # when it did not finish goes on protecting that pool's copy - also
        # when DESTROY is declined here and IMPORT is chosen at the next
        # start. The first save (first_config) and step 02's own save leave
        # the copy on a pool alone as well.)
        state_del poolcopy
    fi
    install_config
    # After an IMPORT, 02 --refresh runs once more after the reboot, with the
    # configuration that was chosen in the end: the import leaves the emergency
    # reserve to it - also when the run stopped before the pool's stored
    # configuration was offered, or when that one was declined.
    if [[ "$STEP02_MODE" == "import" ]]; then state_del zfsunits; else state_set zfsunits "$UNITS_VERSION"; fi
    state_set confapplied "$UNITS_VERSION"
    # (A new pool has a new key: the page before the restart names its backup.)
    [[ "$STEP02_MODE" == "import" ]] || require_reboot 02 "Step 2 is done: the encrypted storage." key
    require_reboot 02 "Step 2 is done: your data is back."
fi
work "Checking the encrypted storage"
(( CONF_LOADED )) || { ensure_config || die "No configuration (nas.conf) found."; }
install_config
verify_pool
ensure_key_backup

# A pool that already runs on the Debian kernel (ZFS module built by DKMS):
# switch to the Proxmox kernel as well. The Debian kernel stays as a fallback.
if [[ "$NAS_KERNEL" == "proxmox" && "$(uname -r)" != *-pve ]]; then
    state_del zfsunits
    ensure_proxmox_kernel
fi

# Boot units, scrub schedule, reserve, and datasets added to nas.conf. Never
# touches data.
if [[ "$(state_get zfsunits)" != "$UNITS_VERSION" ]] || (( NEED_REFRESH )); then
    if run_script "02-refresh" "${STEP_FILE[02]}" --refresh; then
        state_set zfsunits "$UNITS_VERSION"
    else
        refresh_failed
    fi
    step_notes
fi

# Step 03: users, shared folders, SMB, Docker, PhotoStructure
if ! step_done 03; then
    precheck_03
    run_step 03
fi

# Step 04: firewall (after container images have been pulled)
if ! step_done 04; then
    wait_for_photostructure
    # nas.conf's LAN subnet is only the default of the very first firewall run.
    if [[ -n "${LAN_V4:-}" && ! -f /etc/nas-firewall/nas-firewall.conf ]]; then
        LAN_V4="$LAN_V4" run_step 04
    else
        LAN_V4="" run_step 04
    fi
fi

# Step 05: remove the Debian installer account (if there is one)
if ! step_done 05; then
    if choose_installer_account; then
        run_step 05
    fi
fi

# Step 06: CPU power policy
if ! step_done 06; then
    run_step 06
fi

# Step 07: automatic ZFS snapshots (OMV ZFS plugin Snapshot Jobs); again when a
# shared folder has no snapshot plan yet
plan_new_folders
if ! step_done 07; then
    run_step 07
fi

# Step 08: admin access (web UI password, HTTPS, SSH keys)
if ! step_done 08; then
    run_step 08
fi

# Step 09: S.M.A.R.T. monitoring of every disk (OS disk and pool disks)
if ! step_done 09; then
    run_step 09
fi

# Step 10: notifications on the phone (ntfy in the LAN)
if ! step_done 10; then
    run_step 10
fi

# (The closing text of a step asked for by name stays on the screen: then what
# follows works without the picture.)
if (( ! CLOSING_SHOWN )); then work "Writing the summary"; fi
# After-update check with its Run button in the web UI (installed, or replaced
# when this version differs from the installed one).
if [[ -f "${SCRIPT_DIR}/nas-after-update.sh" ]] && \
   ! cmp -s "${SCRIPT_DIR}/nas-after-update.sh" /usr/local/sbin/nas-after-update; then
    bash "${SCRIPT_DIR}/nas-after-update.sh" --install-only >/dev/null 2>&1 || \
        warn "Could not install nas-after-update (bash ${SCRIPT_DIR}/nas-after-update.sh --install)."
fi

# The host name in nas.conf and in its copy on the pool (for an OS reinstall).
record_hostname

# Summary. (On the disk first, as in install_tools_and_hint: nas-after-update
# from above, and what the last steps wrote.)
sync
if [[ -z "$NAS_SCREEN" ]]; then
    setup_complete
    banner "Setup complete - summary"
fi
if [[ -x "$SUMMARY_BIN" ]]; then
    "$SUMMARY_BIN" ||   # (with the picture: into the log)
        warn "The summary of your NAS was not written: the reason $( [[ -n "$NAS_SCREEN" ]] && echo "is in ${LOG_FILE}" || echo "stands above"). (Is the disk full? df -h shows it.) The setup itself is finished; try again with: nas summary"
    [[ -z "$NAS_SCREEN" ]] || summary_problems /root/NAS-SETUP-SUMMARY.txt
else
    warn "nas-summary.sh not found next to this script; no summary written."
fi
if [[ -n "$NAS_SCREEN" ]] && (( WAS_COMPLETE )); then
    # A run on a finished NAS: only what is new.
    screen_step "" "$LOG_FILE"
    closing="$CLOSING_SHOWN"
    if [[ -s "$NAS_NOTES" ]]; then closing_read; screen_notes; closing=0; fi
    setup_complete
    if (( closing )); then nas_visible; echo   # (below the closing text of a step, which can fill the window)
    else
        nas_talk "Done" nas_ok
        echo "  The scripts and tools of this NAS are version ${SET_VERSION}."
    fi
    echo "  The summary is up to date: /root/NAS-SETUP-SUMMARY.txt (nas summary)."
    echo "  Answers changed? Copy ${NAS_CONF_FILE} off the NAS again."
    exit 0
fi
screen_notes
copy_message
if [[ -n "$NAS_SCREEN" ]]; then echo; nas_enter "Press Enter when the copies are made, or to do it later"; fi
todo_message
if [[ -n "$NAS_SCREEN" ]]; then echo; nas_enter; setup_complete; fi
ready_message /root/NAS-SETUP-SUMMARY.txt
