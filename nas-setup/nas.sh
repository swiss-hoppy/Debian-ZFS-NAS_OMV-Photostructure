#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# nas: one command for the everyday jobs on this NAS. (2026-12_11)
# Installed as /usr/local/sbin/nas by 00-install-all.sh. Run as root.
#
#   nas                   the NAS at a glance: pool, Internet switch, shared
#                         folders with their size and snapshots, users
#   nas check             check everything (pool, disks, services, firewall,
#                         snapshots); says what to do about each problem
#   nas update            install the updates of Debian and OMV: opens the
#                         Internet for the time, checks the NAS afterwards and
#                         offers a reboot when one is needed
#   nas restore PATH      an earlier version of a file or folder, from the
#                         snapshots, copied next to it (nothing is overwritten)
#   nas internet [on [MINUTES] | off]    the Internet switch of the firewall
#   nas key [backup | test [FILE] | sheet | show]   the encryption key, its
#                         encrypted backup and recovery sheet (nas-key --help)
#   nas disks             the health of every disk (S.M.A.R.T.)
#   nas notify [test | phone | setup]    the phone notifications: status, a
#                         test message, a (new) phone, set up or change them
#   nas add               add users and shared folders (step 03 again)
#   nas snapshots         change the snapshot plan (step 07 again)
#   nas summary           the full overview (/root/NAS-SETUP-SUMMARY.txt)
#   nas banner            the welcome banner
#   nas help              this text
#   poweroff / reboot     switch the NAS off / restart it (without "nas")
#
# Each one is a short cut to a tool of the setup (nas-after-update,
# nas-internet, nas-key, nas-smart, nas-notify, nas-summary, nas-banner) or to
# 00-install-all.sh in the folder the setup ran from; those work on their own
# as well.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------
set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

STATE_FILE="${NAS_STATE_FILE:-/var/lib/nas-setup/state}"
LOCK_FILE="${NAS_LOCK_FILE:-/run/lock/nas-setup.lock}"
SELF="$(readlink -f "${BASH_SOURCE[0]}")"

# die MESSAGE: stop with an error; have COMMAND: is it installed?
die()  { echo "nas: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# ------------------------------- Configuration --------------------------------
# nas.conf as the other tools read it: the pool, the shared folders, the users.
CONF_OK=0
for lib in "$(dirname "$SELF")/nas-conf.sh" /usr/local/lib/nas-setup/nas-conf.sh; do
    if [[ -r "$lib" ]]; then
        # shellcheck disable=SC1090
        . "$lib"
        NAS_CONF="${NAS_CONF:-/etc/nas-setup/nas.conf}"
        [[ -r "$NAS_CONF" ]] && nas_conf_load "$NAS_CONF" 2>/dev/null && CONF_OK=1
        break
    fi
done
# (An older nas-conf.sh, or none: apt-get as it is, without waiting.)
declare -F nas_apt_get >/dev/null || nas_apt_get() { apt-get "$@"; }
declare -F nas_apt_wait >/dev/null || nas_apt_wait() { return 0; }
declare -F nas_apt_complete >/dev/null || nas_apt_complete() { dpkg --configure -a; }
declare -F nas_apt_incomplete >/dev/null || nas_apt_incomplete() { [[ -n "$(dpkg --audit 2>/dev/null || true)" ]]; }
if (( CONF_OK )); then
    POOL="$POOL_NAME"
    MOUNT="$POOL_MOUNT"
else
    POOL="${ZFS_POOL:-}"
    [[ -n "$POOL" ]] || POOL="$(zpool list -H -o name 2>/dev/null | head -n 1 || true)"
    MOUNT="${ZFS_ROOT:-/${POOL}}"
    NAS_USERS=(); DS_NAMES=()
fi

# The folder of the setup scripts, as recorded by 00-install-all.sh.
scripts_dir() {
    [[ -r "$STATE_FILE" ]] || return 0
    awk 'index($0, "scripts=") == 1 { v = substr($0, 9) } END { if (v != "") print v }' "$STATE_FILE"
}

# tool NAME STEP [ARG...]: run an installed tool of the setup in place of this
# command, or say which step of the setup installs it.
tool() {
    local name="$1" step="$2"
    shift 2
    have "$name" || die "${name} is not installed (step ${step} of the setup installs it)."
    exec "$name" "$@"
}

# rerun_step NN: one step of the setup again, through 00-install-all.sh.
rerun_step() {
    local dir
    dir="$(scripts_dir)"
    if [[ -z "$dir" || ! -f "${dir}/00-install-all.sh" ]]; then
        die "the setup scripts are no longer in ${dir:-the folder the setup ran from}. In their folder run:  bash 00-install-all.sh --rerun $1"
    fi
    exec bash "${dir}/00-install-all.sh" --rerun "$1"
}

# ---------------------------------- status ------------------------------------
show_status() {
    local -A used=() count=() newest=()
    local -a folders=()
    local ds name size snap created n when dir
    if have nas-banner; then
        # (The banner only if it does not push the status out of the window: 9 lines, and
        # about as many below it, plus one for each folder.)
        if [[ -t 1 ]] && (( $(tput lines 2>/dev/null || echo 24) >= 18 + ${#DS_NAMES[@]} )); then nas-banner; fi
        nas-banner --status
    fi
    if [[ -z "$POOL" ]] || ! have zfs || ! zpool list -H "$POOL" >/dev/null 2>&1; then
        echo "  No pool (yet): no shared folders to show."
    else
        # Used space of every shared folder; number and newest of its snapshots.
        while IFS=$'\t' read -r ds size; do
            used[$ds]="$size"
        done < <(zfs list -H -o name,used -r -d 1 "$POOL" 2>/dev/null)
        while IFS=$'\t' read -r snap created; do
            ds="${snap%%@*}"
            count[$ds]=$(( ${count[$ds]:-0} + 1 ))
            if (( created > ${newest[$ds]:-0} )); then newest[$ds]="$created"; fi
        done < <(zfs list -H -p -t snapshot -o name,creation -r -d 2 "$POOL" 2>/dev/null)
        if (( ${#DS_NAMES[@]} > 0 )); then
            folders=("${DS_NAMES[@]}")
        else
            for ds in "${!used[@]}"; do
                [[ "$ds" == "${POOL}/"* && "$ds" != "${POOL}/reserved" ]] && folders+=("${ds#"${POOL}/"}")
            done
            mapfile -t folders < <(printf '%s\n' "${folders[@]}" | sort)
        fi
        printf '  %-22s %8s  %9s  %s\n' "Shared folder" "Used" "Snapshots" "Newest snapshot"
        for name in "${folders[@]}"; do
            [[ -n "$name" ]] || continue
            ds="${POOL}/${name}"
            n="${count[$ds]:-0}"
            when="-"
            if (( n > 0 )); then printf -v when '%(%F %H:%M)T' "${newest[$ds]}"; fi
            printf '  %-22s %8s  %9s  %s\n' "$name" "${used[$ds]:-?}" "$n" "$when"
        done
    fi
    if (( ${#NAS_USERS[@]} > 0 )); then
        printf '\n  Users: %s\n' "${NAS_USERS[*]}"
    fi
    if [[ -f "$STATE_FILE" ]] && ! grep -q '^complete=' "$STATE_FILE"; then
        dir="$(scripts_dir)"
        printf '\n  The setup is not finished. Continue:  bash %s/00-install-all.sh\n' "${dir:-<setup folder>}"
    fi
    printf '\n  Problems? nas check      All commands: nas help\n'
}

# --------------------------------- restore ------------------------------------
# The absolute path of what to restore. A relative path counts from the current
# folder - unless that is not on the pool: then from the pool, where the shared
# folders are (nas restore Documents/letter.docx).
abs_path() {
    local p="$1"
    if [[ "$p" != /* ]]; then
        if [[ -e "$p" || "${PWD%/}/" == "${MOUNT%/}/"* ]]; then
            p="${PWD%/}/${p}"
        else
            p="${MOUNT%/}/${p}"
        fi
    fi
    realpath -m -- "$p"
}

# human BYTES: 2.1M, 340K ...
human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "${1} bytes"; }

# nas restore PATH: an earlier version from the snapshots, copied next to it.
do_restore() {
    local path ds="" mnt="" name mp rel shown snap created src sig last="" cur="" kind=file
    local choice i stamp base dir stem ext dest n snaps=0
    local -a v_src=() v_time=() v_text=()
    [[ -n "${1:-}" ]] || die "which file or folder?  e.g.  nas restore \"${DS_NAMES[0]:-Documents}/My letter.docx\""
    have zfs && [[ -n "$POOL" ]] || die "no ZFS pool on this machine."
    path="$(abs_path "$1")"

    # The shared folder (dataset) that holds it: the deepest mount point above it.
    while IFS=$'\t' read -r name mp; do
        [[ "$mp" == /* ]] || continue
        if [[ "$path" == "$mp" || "$path" == "${mp%/}/"* ]] && (( ${#mp} > ${#mnt} )); then
            ds="$name"; mnt="$mp"
        fi
    done < <(zfs list -H -o name,mountpoint -r "$POOL" 2>/dev/null)
    [[ -n "$ds" ]] || die "${path} is not on the pool ${POOL} (${MOUNT})."
    rel="${path#"${mnt%/}"}"
    rel="${rel#/}"
    [[ -n "$rel" ]] || die "${path} is a whole shared folder: name a file or folder in it."
    [[ "$rel" != ".zfs" && "$rel" != .zfs/* ]] || die "name the file where it is (or was) in the shared folder, not inside .zfs."
    shown="${path#"${MOUNT%/}/"}"   # as the shared folder shows it: Anna/letter.docx
    dir="$(dirname "$path")"
    [[ -d "$dir" ]] || die "the folder ${dir} does not exist any more. Restore that first:  nas restore \"${dir}\""
    if [[ -e "$path" && ! -d "$path" ]]; then cur="$(stat -c '%s %Y' -- "$path")"; fi

    # Every snapshot of that dataset that holds it, newest first. A file that
    # did not change between snapshots is listed once (same size and time).
    while IFS=$'\t' read -r snap created; do
        snaps=$((snaps + 1))
        src="${mnt%/}/.zfs/snapshot/${snap#*@}/${rel}"
        [[ -e "$src" || -L "$src" ]] || continue
        if [[ -d "$src" && ! -L "$src" ]]; then
            kind=folder
            v_src+=("$src"); v_time+=("$created")
            name="${snap#*@}"
            v_text+=("${name%%_*}")   # the schedule: hourly, daily ... (or the whole name)
        else
            sig="$(stat -c '%s %Y' -- "$src")"
            [[ "$sig" != "$last" ]] || continue
            last="$sig"
            v_src+=("$src"); v_time+=("${sig#* }")
            v_text+=("$(human "${sig%% *}")$([[ "$sig" == "$cur" ]] && echo "   (the same as now)")")
        fi
    done < <(zfs list -H -p -t snapshot -o name,creation -S creation -d 1 "$ds" 2>/dev/null)
    (( snaps > 0 )) || die "${ds} has no snapshots (the snapshot plan: nas snapshots)."
    (( ${#v_src[@]} > 0 )) || die "none of the ${snaps} snapshots of ${ds} holds ${shown}."

    echo
    if [[ "$kind" == folder ]]; then
        echo "Snapshots that hold the folder ${shown} (newest first):"
    else
        echo "Versions of ${shown} in the snapshots"
        echo "(newest first; the date is when that version was saved):"
    fi
    for i in "${!v_src[@]}"; do
        printf '  %3d   %(%F %H:%M)T   %s\n' "$((i + 1))" "${v_time[i]}" "${v_text[i]}"
    done
    echo
    read -r -p "Which one should be copied back? (number, Enter = none) " choice || choice=""
    [[ -n "$choice" ]] || { echo "Nothing copied."; return 0; }
    [[ "$choice" =~ ^[1-9][0-9]*$ ]] && (( choice <= ${#v_src[@]} )) || die "'${choice}' is not one of the numbers."
    i=$((choice - 1))

    # Where to: its own name if it is gone, else a new name next to it:
    # "letter (version 2026-11-20 14-03).docx". Nothing is ever overwritten.
    dest="$path"
    if [[ -e "$path" || -L "$path" ]]; then
        printf -v stamp '%(%Y-%m-%d %H-%M)T' "${v_time[i]}"
        base="$(basename "$path")"
        if [[ "$kind" == file && "$base" == ?*.* ]]; then
            stem="${base%.*}"; ext=".${base##*.}"
            if [[ "$stem" == ?*.tar ]]; then stem="${stem%.tar}"; ext=".tar${ext}"; fi
        else
            stem="$base"; ext=""
        fi
        dest="${dir}/${stem} (version ${stamp})${ext}"
        n=2
        while [[ -e "$dest" || -L "$dest" ]]; do
            dest="${dir}/${stem} (version ${stamp}, ${n})${ext}"
            n=$((n + 1))
        done
    fi
    [[ "$kind" == file ]] || echo "Copying the folder (a large folder takes a while)..."
    cp -a -- "${v_src[i]}" "$dest" || die "copying failed (is the pool full?). Nothing was overwritten."
    echo "Copied back: ${dest}"
}

# ---------------------------------- update ------------------------------------
# Packages whose update takes effect only after a reboot: the kernels, ZFS, the
# C library and systemd.
reboot_packages() {
    dpkg-query -W -f='${Package} ${Version}\n' 2>/dev/null |
        awk '$1 ~ /^(linux-image-|proxmox-kernel-|pve-kernel-)/ || $1 ~ /^(zfs-dkms|zfsutils-linux|libc6|systemd)$/'
}

# nas update: the updates of Debian and OMV, a check, and a reboot if needed.
do_update() {
    local ans="" before after rc=0 chk=0 sim opened=0
    local -a pkgs=()
    # Over SSH, run inside tmux: a dropped connection must not stop the package
    # manager halfway. Logging in again and typing "nas update" gets back to it.
    if [[ -n "${SSH_CONNECTION:-}" && -z "${TMUX:-}" ]]; then
        if have tmux; then
            exec tmux new-session -A -s nas-update \
                "bash $(printf '%q' "$SELF") update; echo; read -r -p 'Press Enter to close this window. ' x"
        fi
        echo "Note: over SSH without tmux a dropped connection stops the update halfway."
        echo "      Safer: at the console, or install tmux first (apt install tmux)."
    fi
    exec 9> "$LOCK_FILE"
    flock -n 9 || die "the setup or another update is running right now; try again when it has finished."

    # The NAS firewall blocks the Internet: open it for the update, close it
    # again at the end (also after an error, Ctrl+C or a dropped session; such
    # a session sends its hangup signal more than once, and the next one must
    # not end nas-firewall before the Internet is closed).
    if have nas-firewall && [[ "$(nas-firewall status --brief 2>/dev/null || true)" == *BLOCKED* ]]; then
        nas-firewall internet on 120 >/dev/null 2>&1 || die "could not open the Internet (nas internet on)."
        trap 'trap "" INT TERM HUP; nas-firewall internet off >/dev/null 2>&1 && echo "Internet blocked again."' EXIT
        opened=1
        echo "Internet opened for the update."
    fi

    echo "Looking for updates..."
    # (--error-on=any: without it apt-get only warns about a package source it
    # cannot read and ends with 0 - "Everything is up to date" would follow.
    # Measured on Debian 13 with apt 3.0.4: the option is known, and a source
    # that cannot be reached ends apt-get with an error.)
    nas_apt_get update -qq --error-on=any ||
        die "could not read every package source (apt's lines above say which; the connection: nas internet status). Nothing was installed. Try again later: nas update"
    # An update that did not finish (packages unpacked, not configured), or a
    # problem apt reports, must not pass for "up to date". (A package that cannot be
    # completed does not keep the waiting updates out: its next version may be one of them.)
    nas_apt_wait || true
    DEBIAN_FRONTEND=noninteractive nas_apt_complete
    if ! sim="$(apt-get -s dist-upgrade 2>&1)"; then
        printf '%s\n' "$sim" | grep -E '^(E|W):' >&2 || true
        die "apt reports a problem (above). Is there room on the disk with Debian ('df -h / /boot' shows it)? If so, try again later: nas update"
    fi
    mapfile -t pkgs < <(awk '$1 == "Inst" { print $2 }' <<<"$sim")
    if (( ${#pkgs[@]} == 0 )); then
        ! nas_apt_incomplete ||
            die "an earlier update did not finish and could not be completed (the lines above say why). Is there room on the disk with Debian ('df -h / /boot' shows it)? Then try again: nas update"
        echo "Everything is up to date."
        # (left over from before, or from an update that was cut off and is complete now)
        if [[ -e /run/reboot-required ]]; then
            echo "An update still needs a reboot. First: nas check"
            echo "When it is fine: systemctl reboot"
        fi
        return 0
    fi
    printf '%d update(s):\n' "${#pkgs[@]}"
    printf '%s\n' "${pkgs[*]}" | fold -s -w 76 | sed 's/^/  /'
    read -r -p "Install them now? [Y/n] " ans || ans="n"
    if [[ "$ans" =~ ^[Nn] ]]; then
        echo "Nothing installed."
        return 0
    fi

    before="$(reboot_packages)"
    if have omv-upgrade; then
        nas_apt_wait || true
        omv-upgrade; rc=$?
    else
        DEBIAN_FRONTEND=noninteractive nas_apt_get -y -o Dpkg::Options::=--force-confdef \
            -o Dpkg::Options::=--force-confold dist-upgrade; rc=$?
    fi
    after="$(reboot_packages)"
    if (( rc != 0 )); then
        echo "The update ended with an error (exit code ${rc}); see the messages above."
        echo "Try again: nas update   (it first completes what was not finished)"
    fi

    # The update's Internet window closes before the check, which reports an
    # open Internet as a warning. (If it cannot be closed, the trap tries again.)
    if (( opened )) && nas-firewall internet off >/dev/null 2>&1; then
        trap - EXIT
        echo "Internet blocked again."
    fi

    echo
    echo "Checking the NAS after the update (nas check)..."
    if have nas-after-update; then nas-after-update; chk=$?; fi

    echo
    if [[ -e /run/reboot-required || "$before" != "$after" ]]; then
        if (( rc != 0 || chk >= 2 )); then
            echo "The update needs a reboot, but there are problems (see above). Fix them"
            echo "first, then: nas check - and reboot when it is fine: systemctl reboot"
        else
            if nas_os_disk_encrypted; then
                echo "The disk with Debian is encrypted: after a reboot the NAS waits until its"
                echo "passphrase is typed at the NAS's own screen and keyboard. Nobody can reach it"
                echo "before that. If nobody is there now, answer n."
            fi
            read -r -p "The update needs a reboot (new kernel, ZFS or system library). Reboot now? [y/N] " ans || ans=""
            if [[ "$ans" =~ ^[Yy] ]]; then
                echo "Rebooting. Afterwards log in again and run: nas check"
                systemctl reboot
                return 0
            fi
            echo "Reboot later with: systemctl reboot   (then: nas check)"
        fi
    else
        echo "No reboot needed."
    fi
    (( rc == 0 )) || return 2
    return "$chk"
}

# ----------------------------------- main -------------------------------------
cmd="${1:-status}"
[[ $# -gt 0 ]] && shift
case "$cmd" in
    help) awk '/^# Each one/ { exit } NR > 5' "$SELF" | sed 's/^# \{0,1\}//'; exit 0 ;;   # (one window: only the commands)
    -h|--help) awk 'NR > 2 && /^# ---/ { exit } NR > 1' "$SELF" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
[[ "$EUID" -eq 0 ]] || die "run this as root."
case "$cmd" in
    status)    show_status ;;
    check)     tool nas-after-update 00 "$@" ;;
    update)    do_update ;;
    restore)   do_restore "$*" ;;   # (one name; its blanks may stand there without quotes)
    internet)  tool nas-internet 04 "${@:-status}" ;;
    key)       tool nas-key 00 "$@" ;;
    disks)     tool nas-smart 09 status ;;
    notify)    [[ "${1:-}" == "setup" ]] && rerun_step 10
               tool nas-notify 00 "$@" ;;
    add)       rerun_step 03 ;;
    snapshots) rerun_step 07 ;;
    summary)   tool nas-summary 00 ;;
    banner)    tool nas-banner 00 ;;
    *)
        echo "nas: unknown command '${cmd}'." >&2
        echo "Commands: status check update restore internet key disks notify add snapshots summary banner help" >&2
        exit 2 ;;
esac
