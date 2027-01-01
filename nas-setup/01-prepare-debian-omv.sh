#!/usr/bin/env bash
set -Eeuo pipefail

# -----------------------------------------------------------------------------
# Step 01: Prepare Debian 13, install OpenMediaVault 8 and the Proxmox kernel.
# Run on a fresh, minimal Debian 13 installation as root. (2027-01_01)
#
#   bash 01-prepare-debian-omv.sh                   the whole step
#   bash 01-prepare-debian-omv.sh --proxmox-kernel  only install the Proxmox
#        kernel, or finish an installation that did not complete (needs
#        Internet access to install, then a reboot)
#   bash 01-prepare-debian-omv.sh --check-kernel    only check: does the next
#        boot start the Proxmox kernel - and if not, why (changes nothing)
#
# Run again on a system that has OMV already (00-install-all.sh --rerun 01, or
# after a first run that broke off), the whole step also runs OMV's installer
# again: it is what finishes an installation of OMV that broke off. The
# installer sets some OMV settings back to its own values and leaves changes
# pending in OMV; the step names them when the installer is done.
#
# The Proxmox kernel counts as ready only when its package is installed
# completely, its initrd exists, it has a ZFS module, GRUB's menu lists it and
# GRUB starts it by default. Anything short of that is repaired: unfinished
# package installations completed (dpkg --configure -a), the initrd built,
# GRUB's menu rebuilt and the Proxmox kernel family made GRUB's default (the
# Kernel plugin's omv-kernelfamily). If /boot is too full for the initrd, it
# offers to remove Debian kernels older than the running one. With UEFI
# Secure Boot on it stops: Debian's boot loader refuses kernels signed by
# Proxmox.
#
# Settings (environment variables):
#   NAS_KERNEL=proxmox|debian  proxmox (default): install the Proxmox kernel,
#                              which ships a prebuilt ZFS module. This is what
#                              the OMV ZFS plugin documentation recommends: the
#                              Debian kernel needs a DKMS build for every kernel
#                              update, and a failed build means no pool at boot.
#                              debian: keep the Debian kernel (step 02 then
#                              uses zfs-dkms). The master script remembers this
#                              choice.
#   PVE_KERNEL=7.0             Proxmox kernel series; empty = the default of
#                              the OMV Kernel plugin.
#   NAS_SECUREBOOT_OK=1        install it although Secure Boot is on (only if
#                              Proxmox's signing key is enrolled as a MOK).
#   OMV_INSTALL_REF=master     branch, tag or commit of the OMV install script.
#   OMV_INSTALL_SHA256=...     if set, the downloaded installer must match it.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------

NAS_KERNEL="${NAS_KERNEL:-proxmox}"
PVE_KERNEL="${PVE_KERNEL:-}"
OMV_INSTALL_REF="${OMV_INSTALL_REF:-master}"
OMV_INSTALL_SHA256="${OMV_INSTALL_SHA256:-}"
MODE="${1:-}"

# Messages: progress, a problem that does not stop the step, stop with an error.
log()  { echo "[+] $*"; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

if [[ "$MODE" != "--check-kernel" && -z "${NAS_SCREEN:-}" ]]; then
    printf '%s\n' \
      '=================================================================' \
      ' Step 1: System Preparation & OpenMediaVault 8 Installation     ' \
      '================================================================='
fi

[[ "$EUID" -eq 0 ]] || die "Run this script as root."

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none

# nas_apt_get / nas_apt_wait (nas-conf.sh): apt-get that waits while another
# program uses the package system - on a fresh Debian often apt's daily timer -
# instead of stopping at its lock.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -r "${SCRIPT_DIR}/nas-conf.sh" ]] ||
    die "nas-conf.sh is missing next to this script. Copy the whole folder nas-setup to the NAS, then run the step again."
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"

# (Before anything else is printed: see "Work and conversation" in nas-conf.sh.)
case "$MODE" in
    "")               nas_task "Checking for Debian updates" ;;
    --proxmox-kernel) nas_task "Installing the system core (kernel)" ;;
    --check-kernel)   nas_task "Checking the system core (kernel)" ;;
    *)                die "Unknown option '$MODE' (only --proxmox-kernel or --check-kernel)." ;;
esac
[[ "$NAS_KERNEL" == "proxmox" || "$NAS_KERNEL" == "debian" ]] ||
    die "NAS_KERNEL must be 'proxmox' or 'debian'."

# ------------------------- Proxmox kernel: ready? -----------------------------
# The paths it looks at (variables, so that tests can move them).
K_BOOT="/boot"
K_MODULES="/lib/modules"
K_GRUB_CFG="/boot/grub/grub.cfg"
K_GRUBENV="/boot/grub/grubenv"
K_SECUREBOOT="/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"

# The newest Proxmox kernel in /boot (its version; nothing if there is none).
pve_newest() {
    local f
    local -a v=()
    for f in "$K_BOOT"/vmlinuz-*-pve; do
        if [[ -f "$f" ]]; then v+=("${f##*/vmlinuz-}"); fi
    done
    if (( ${#v[@]} > 0 )); then printf '%s\n' "${v[@]}" | sort -V | sed -n '$p'; fi
}
# Is UEFI Secure Boot switched on? (The last byte of its EFI variable.)
secure_boot_on() {
    [[ -r "$K_SECUREBOOT" ]] &&
        [[ "$(od -An -t u1 -j 4 -N 1 "$K_SECUREBOOT" 2>/dev/null | tr -d ' ')" == "1" ]]
}
# The kernel GRUB starts when nobody chooses in its menu (a version; nothing if
# it cannot tell). It follows the default of the generated menu: an entry
# number (0 = the first entry), the saved entry of grubenv, or an entry's title
# or id (also "submenu>entry"). An entry that does not exist means entry 0, as
# in GRUB itself.
grub_default_kernel() {
    local def k
    [[ -r "$K_GRUB_CFG" ]] || return 0
    def="$( { sed -n 's/^[[:space:]]*set default="\(.*\)"[[:space:]]*$/\1/p' "$K_GRUB_CFG" || true; } | sed -n '$p')"
    if [[ "$def" == '${saved_entry}' ]]; then
        def="$( { sed -n 's/^saved_entry=//p' "$K_GRUBENV" 2>/dev/null || true; } | sed -n '$p')"
    fi
    [[ -n "$def" && "$def" != "0" ]] || def=""
    if [[ "${def##*>}" =~ ^[0-9]+$ ]]; then return 0; fi   # entry N (or 1>2): rare, not followed
    k="$(awk -v want="${def##*>}" -v q="'" '
        /^[[:space:]]*menuentry[[:space:]]/ {
            t = ""; i = ""
            if (match($0, q "[^" q "]*" q)) t = substr($0, RSTART + 1, RLENGTH - 2)
            r = $0
            if (match(r, /menuentry_id_option[[:space:]]+/)) {
                r = substr(r, RSTART + RLENGTH)
                if (match(r, q "[^" q "]*" q)) i = substr(r, RSTART + 1, RLENGTH - 2)
            }
            hit = (want != "" && (t == want || i == want))
            next
        }
        $1 == "linux" || $1 == "linuxefi" {
            if (hit) { print $2; found = 1; exit }
            if (first == "") first = $2
        }
        END { if (!found && first != "") print first }' "$K_GRUB_CFG")"
    [[ -z "$k" ]] || printf '%s\n' "${k##*/vmlinuz-}"
}
# Why the next boot would not start the newest Proxmox kernel: one line each,
# nothing when it would.
pve_problems() {
    local v pkg st def
    v="$(pve_newest)"
    if [[ -z "$v" ]]; then echo "no Proxmox kernel is installed (${K_BOOT}/vmlinuz-*-pve)"; return 0; fi
    if secure_boot_on && [[ "${NAS_SECUREBOOT_OK:-0}" != "1" ]]; then
        echo "UEFI Secure Boot is on: Debian's boot loader refuses kernels signed by Proxmox (\"bad shim signature\")"
    fi
    pkg="$( { dpkg -S "${K_BOOT}/vmlinuz-${v}" 2>/dev/null || true; } | awk -F': ' '!/^diversion by/ && !n { print $1; n = 1 }')"
    st="ii "
    if [[ -n "$pkg" ]]; then
        st="$(dpkg-query -W -f='${db:Status-Abbrev}' "$pkg" 2>/dev/null || true)"
        [[ "$st" == "ii " ]] || echo "its package ${pkg} is not installed completely (dpkg status '${st%% }')"
    fi
    if [[ "$st" == "ii " && -n "$(dpkg --audit 2>/dev/null || true)" ]]; then
        echo "other package installations did not finish (dpkg --audit lists them)"
    fi
    [[ -s "${K_BOOT}/initrd.img-${v}" ]] || echo "${K_BOOT}/initrd.img-${v} is missing (the kernel cannot start without it)"
    if [[ -z "$(find "${K_MODULES}/${v}" -name 'zfs.ko*' -print -quit 2>/dev/null)" ]]; then
        echo "${K_MODULES}/${v} has no ZFS module"
    fi
    if [[ ! -r "$K_GRUB_CFG" ]]; then
        echo "GRUB's menu ${K_GRUB_CFG} was not found"
    elif ! grep -qF "/vmlinuz-${v} " "$K_GRUB_CFG"; then
        echo "GRUB's menu has no entry for it (update-grub did not run after its installation, or failed)"
    else
        def="$(grub_default_kernel)"
        [[ "$def" == "$v" ]] || echo "GRUB starts ${def:-another entry} by default, not ${v}"
    fi
}
# The same as one sentence, for the messages of 00.
pve_reasons() {
    local -a p=()
    mapfile -t p < <(pve_problems)
    printf '%s.' "$(nas_join '; ' "${p[@]}")"
}
# For the message when the kernel is not ready in the end: what stands in the way
# (set by the functions below), and 1 when the owner has been told already.
KERNEL_HELP=""
KERNEL_SAID=0
NO_RESTART=/var/lib/nas-setup/no-restart   # what to do before the next restart: 00 shows it on that page
# Free space on /boot, in MiB.
boot_free_mb() { { df -Pm "$K_BOOT" 2>/dev/null || true; } | awk 'NR == 2 { print $4 + 0 }'; }
# The packages of Debian kernels older than the running one (removing them
# keeps the running kernel as the fallback, and its meta package).
old_debian_kernels() {
    local f v run
    run="$(uname -r)"
    # (While a Proxmox kernel runs, every Debian kernel would count as older:
    # none is offered, they are the fallback.)
    [[ "$run" != *-pve ]] || return 0
    for f in "$K_BOOT"/vmlinuz-*; do
        [[ -f "$f" ]] || continue
        v="${f##*/vmlinuz-}"
        [[ "$v" != *-pve && "$v" != "$run" ]] || continue
        [[ "$(printf '%s\n' "$v" "$run" | sort -V | sed -n 1p)" == "$v" ]] || continue
        { dpkg -S "$f" 2>/dev/null || true; } | awk -F': ' '!/^diversion by/ && !n { print $1; n = 1 }'
    done
}
# Room on /boot for the initrd of VERSION: about twice the biggest initrd there
# (at least 300 MiB). If there is less, offer to remove older Debian kernels.
pve_make_room() {
    local v="$1" f s free need=300 biggest=0 rc=0
    local -a old=()
    [[ ! -s "${K_BOOT}/initrd.img-${v}" ]] || return 0
    for f in "$K_BOOT"/initrd.img-*; do
        [[ -f "$f" ]] || continue
        s=$(( $(stat -c %s "$f") / 1048576 ))
        if (( s > biggest )); then biggest=$s; fi
    done
    if (( biggest * 2 + 50 > need )); then need=$(( biggest * 2 + 50 )); fi
    free="$(boot_free_mb)"
    [[ "$free" =~ ^[0-9]+$ ]] || return 0
    (( free < need )) || return 0
    echo "    /boot has ${free} MiB free; the initrd of ${v} needs about ${need} MiB."
    mapfile -t old < <(old_debian_kernels)
    if (( ${#old[@]} == 0 )); then
        echo "    No older Debian kernel to remove."
        KERNEL_HELP="The partition that the NAS starts from (/boot) is almost full: ${free} MiB are free, the new kernel needs about ${need} MiB, and there is no older Debian kernel to remove. Make room there by hand (ls -lh /boot shows what it holds)."
        return 1
    fi
    if [[ ! -t 0 ]]; then
        echo "    (No terminal: nothing removed. Remove older kernels by hand: apt-get purge ${old[*]})"
        return 1
    fi
    nas_talk "Making room for the new kernel"
    echo "The partition that the NAS starts from (/boot) is almost full: ${free} MiB"
    echo "are free, the new kernel needs about ${need} MiB."
    echo
    echo "These older kernels of Debian are not needed any more:"
    printf '    %s\n' "${old[@]}"
    echo "The kernel that runs now stays, so the NAS can always start with it:"
    echo "    $(uname -r)"
    echo
    nas_ask_yn "Remove these older Debian kernels to make room on /boot?" y || rc=1
    nas_task "Installing the system core (kernel)"
    KERNEL_HELP="The partition that the NAS starts from (/boot) is almost full: ${free} MiB are free, the new kernel needs about ${need} MiB."
    if (( rc != 0 )); then KERNEL_HELP+=" The older kernels of Debian there were kept, as you chose."; return 1; fi
    nas_apt_get purge -y "${old[@]}" ||
        { echo "WARNING: Removing them failed (see above)." >&2; KERNEL_HELP+=" Removing the older kernels of Debian there failed."; return 1; }
    KERNEL_HELP=""
    echo "[OK] Removed; /boot has $(boot_free_mb) MiB free now."
}
# Can kernel VERSION start at all: its package installed completely, its
# initrd and its ZFS module there?
pve_bootable() {
    local v="$1" pkg
    pkg="$( { dpkg -S "${K_BOOT}/vmlinuz-${v}" 2>/dev/null || true; } | awk -F': ' '!/^diversion by/ && !n { print $1; n = 1 }')"
    [[ -z "$pkg" || "$(dpkg-query -W -f='${db:Status-Abbrev}' "$pkg" 2>/dev/null || true)" == "ii " ]] &&
        [[ -s "${K_BOOT}/initrd.img-${v}" ]] &&
        [[ -n "$(find "${K_MODULES}/${v}" -name 'zfs.ko*' -print -quit 2>/dev/null)" ]]
}
# Finishes what pve_problems found, as far as it can (never removes a kernel
# without asking). GRUB's default changes only to a kernel that can start: one
# without its initrd would leave the NAS unbootable.
pve_repair() {
    local v series
    v="$(pve_newest)"
    [[ -n "$v" ]] || return 1
    log "Making the Proxmox kernel ${v} ready to boot..."
    rm -f "$NO_RESTART"
    pve_make_room "$v" || true
    if [[ -n "$(dpkg --audit 2>/dev/null || true)" ]]; then
        log "Completing unfinished package installations (dpkg --configure -a)..."
        nas_apt_wait || true
        dpkg --force-confdef --force-confold --configure -a || echo "WARNING: dpkg --configure -a failed (see above)." >&2
    fi
    if [[ ! -s "${K_BOOT}/initrd.img-${v}" ]]; then
        log "Building ${K_BOOT}/initrd.img-${v}..."
        update-initramfs -c -k "$v" || echo "WARNING: update-initramfs failed for ${v} (see above)." >&2
    fi
    if ! pve_bootable "$v"; then
        echo "    ${v} cannot start yet (see below): GRUB's menu is left as it is."
        if [[ "$(grub_default_kernel)" == "$v" && "$(uname -r)" == *-pve ]]; then
            # A Proxmox kernel runs: the Debian kernels have no ZFS module (or
            # were removed), so GRUB is not switched to them.
            install -d -m 0700 "${NO_RESTART%/*}"
            cat > "$NO_RESTART" <<EOF
The next start would use the kernel ${v}, which is not
complete and cannot start. ${KERNEL_HELP:+${KERNEL_HELP} }Do one of these first:
  - in the web interface, System > Kernel, make the kernel that runs
    now the default: $(uname -r)
  - or complete the new kernel with these two commands (in a second
    window, as root):
      dpkg --configure -a
      update-initramfs -c -k ${v}
EOF
            warn "DO NOT RESTART THE NAS YET.
$(cat "$NO_RESTART")"
            KERNEL_HELP=""
            KERNEL_SAID=1
        elif [[ "$(grub_default_kernel)" == "$v" ]] && command -v omv-kernelfamily >/dev/null 2>&1; then
            log "GRUB would start it nevertheless: making the Debian kernels GRUB's default again..."
            omv-kernelfamily set debian || true
            update-grub || echo "WARNING: update-grub failed (see above)." >&2
        fi
        return 1
    fi
    if command -v omv-kernelfamily >/dev/null 2>&1; then
        series="$(sed -E 's/^([0-9]+\.[0-9]+).*/\1/' <<<"$v")"
        log "Making the Proxmox kernel family GRUB's default (omv-kernelfamily set pve-${series})..."
        omv-kernelfamily set "pve-${series}" || echo "WARNING: omv-kernelfamily failed (see above)." >&2
    fi
    log "Rebuilding GRUB's menu (update-grub)..."
    update-grub || echo "WARNING: update-grub failed (see above)." >&2
}
# The state of the Proxmox kernel, and what is wrong. 0 = the next boot starts it.
pve_report() {
    local v problems pkg
    v="$(pve_newest)"
    echo
    echo "Proxmox kernel:"
    printf '  %-16s %s\n' "Running kernel" "$(uname -r)"
    if [[ -n "$v" ]]; then
        pkg="$( { dpkg -S "${K_BOOT}/vmlinuz-${v}" 2>/dev/null || true; } | awk -F': ' '!/^diversion by/ && !n { print $1; n = 1 }')"
        printf '  %-16s %s\n' "Newest Proxmox" "${v}${pkg:+ (${pkg})}"
        printf '  %-16s %s\n' "GRUB's default" "$(grub_default_kernel || true)"
    fi
    printf '  %-16s %s MiB free\n' "/boot" "$(boot_free_mb)"
    printf '  %-16s %s\n' "Secure Boot" "$(if secure_boot_on; then echo on; elif [[ -d /sys/firmware/efi ]]; then echo off; else echo "- (BIOS boot)"; fi)"
    problems="$(pve_problems)"
    if [[ -z "$problems" ]]; then
        echo "[OK] Ready: the next boot starts ${v}."
        return 0
    fi
    echo "NOT READY:"
    sed 's/^/  - /' <<<"$problems"
    return 1
}
# The Secure Boot stop, with what to do: the text of the message.
secure_boot_stop() {
    printf '%s' "UEFI Secure Boot is switched on: this computer then starts only kernels signed by Debian. The new kernel is signed by Proxmox and would be refused at the next start (\"bad shim signature\"). Switch Secure Boot off - a PC: in its firmware setup (often the key Del or F2 right after switching it on); Hyper-V: VM > Settings > Security > \"Enable Secure Boot\" - and start the setup again."
}
# How to stay with Debian's own kernel (00 adds a sentence of its own about it).
KEEP_DEBIAN="To keep Debian's own kernel instead (ZFS is then built for it, DKMS): NAS_KERNEL=debian bash ${SCRIPT_DIR}/00-install-all.sh"

# Installs the OMV Kernel plugin and, through its own helper, a Proxmox kernel
# (adds the pve-no-subscription repository, installs kernel + headers and makes
# its family GRUB's default) - or finishes an installation that did not
# complete. Returns 0 only when the next boot starts the Proxmox kernel.
install_proxmox_kernel() {
    local rc=0
    if secure_boot_on && [[ "${NAS_SECUREBOOT_OK:-0}" != "1" ]]; then
        KERNEL_HELP="$(secure_boot_stop)"
        return 1
    fi
    if [[ -z "$(pve_newest)" ]]; then
        log "Installing the OMV Kernel plugin and the Proxmox kernel (prebuilt ZFS module)..."
        KERNEL_HELP="Its packages could not be installed. Is the Internet connection working, and is there room on the disk with Debian ('df -h /' shows it)?"
        nas_apt_get install -y openmediavault-kernel || return 1
        if [[ ! -x /usr/sbin/omv-installproxmox ]]; then
            KERNEL_HELP="/usr/sbin/omv-installproxmox was not found (is the package openmediavault-kernel too old?)."
            return 1
        fi
        nas_apt_wait || true
        if [[ -n "$PVE_KERNEL" ]]; then
            /usr/sbin/omv-installproxmox "$PVE_KERNEL" || rc=$?
        else
            # Without a version the helper prints "Invalid kernel version specified"
            # and uses its own default series; that message is expected.
            /usr/sbin/omv-installproxmox || rc=$?
        fi
        if (( rc != 0 )); then
            log "omv-installproxmox ended with exit code ${rc}; checking what is missing..."
        fi
        [[ -n "$(pve_newest)" ]] || return 1
        KERNEL_HELP=""
    else
        log "Proxmox kernel $(pve_newest) is installed; checking that it is ready to boot..."
    fi
    if [[ -n "$(pve_problems)" ]]; then pve_repair || true; fi
    pve_report
}

if [[ "$MODE" == "--check-kernel" ]]; then
    if pve_report; then
        if [[ "$(uname -r)" != *-pve ]]; then
            echo
            echo "It is ready, but this boot started $(uname -r). Watch the next boot on the"
            echo "console: an error under GRUB's menu for the Proxmox kernel tells why; if it"
            echo "starts there, someone chose another entry in the menu."
        fi
        exit 0
    fi
    [[ -z "$NAS_SCREEN" ]] || die "$(pve_reasons)"   # (for a message of 00; by hand the report has just said it)
    exit 1
fi

if [[ "$MODE" == "--proxmox-kernel" ]]; then
    command -v omv-confdbadm >/dev/null 2>&1 || die "OMV is not installed; run the whole step instead."
    if secure_boot_on && [[ "${NAS_SECUREBOOT_OK:-0}" != "1" ]]; then
        [[ -z "$NAS_SCREEN" ]] || die "$(secure_boot_stop)"
        die "$(secure_boot_stop) ${KEEP_DEBIAN}"
    fi
    if [[ -z "$(pve_newest)" ]]; then
        nas_apt_get update || die "The servers with the packages could not be reached (Err: or E: in the log). Is the Internet connection working? (On a NAS whose firewall blocks the Internet, first type 'nas-internet on'.)"
    fi
    install_proxmox_kernel || {
        # (00 puts the reason into a message of its own.)
        [[ -z "$NAS_SCREEN" ]] || die "$(pve_reasons)${KERNEL_HELP:+ ${KERNEL_HELP}} (The log: ${NAS_SCREEN_LOG})"
        die "The Proxmox kernel is not ready to boot (see above).${KERNEL_HELP:+ ${KERNEL_HELP}} ${KEEP_DEBIAN}"
    }
    # Run by the master script, which reboots and goes on by itself.
    [[ "${NAS_SETUP_RUNNING:-0}" != "1" ]] || exit 0
    cat <<'KERNEL_EOF'

NEXT STEPS
  1. Reboot. The Proxmox kernel is the default boot entry now.
  2. bash 02-setup-zfs-native-crypto.sh --refresh
     It applies OMV's pending ZFS change (the plugin switches to the kernel's
     own ZFS module) and reports which module is in use.
  3. If it reports that zfs-dkms is still installed: remove it with the two
     commands that it shows, one right after the other. Without the second
     one, the pool is not opened at the next restart.
The Debian kernel stays installed as a fallback boot entry; it has no ZFS
module once zfs-dkms is gone, so the pool is not imported when you boot it.
KERNEL_EOF
    exit 0
fi

# Keep the setup alive while this step runs. OMV's installation restarts
# systemd-logind (for its power-button setting). On Debian 13 the restarted
# logind no longer tracks a login session whose SSH connection is gone - the
# one tmux runs in - and once root's last tracked session ends it stops all of
# root's processes, this step with them. A logind started while this file
# exists never stops them (until the reboot that ends this step). Removed when
# this step ends; a logind that runs already is not changed by either.
SETUP_LOGIND_DROPIN=/etc/systemd/logind.conf.d/nas-setup-running.conf
mkdir -p /etc/systemd/logind.conf.d
cat > "$SETUP_LOGIND_DROPIN" <<'KEEP_EOF'
# Written by step 01 of the NAS setup while it runs, removed when it ends: a
# restart of systemd-logind must not stop the setup (see 01-prepare-debian-omv.sh).
[Login]
UserStopDelaySec=infinity
KEEP_EOF
trap 'rm -f "$SETUP_LOGIND_DROPIN"' EXIT

# Load the package lists, and stop unless every package source was read
# (--error-on=any, as in `nas update`): apt-get only warns about a source it
# cannot reach, and where apt holds no list of that source the upgrade below
# can replace its packages by another source's builds - on a finished NAS
# after a restart (OMV's WriteCache drops the lists), with the Proxmox
# repository out of reach, Proxmox's ZFS packages by Debian's, with zfs-dkms.
update_package_lists() {
    nas_apt_get update --error-on=any ||
        die "Not every server with Debian's packages could be reached (Err: or E: in the log), so nothing more was installed. Often that passes by itself: check the network cable, wait a few minutes and try again. (On a NAS whose firewall blocks the Internet, first type 'nas-internet on'.)"
}

# Repair package state first. Do not hide failures: a broken base installation
# must stop here rather than continue into an incomplete OMV installation.
log "Updating package indexes and repairing any pending package state..."
update_package_lists
PKG_BROKEN="An installation of Debian packages that broke off earlier could not be completed (the last lines of the log name the package). Is there room on the disk with Debian ('df -h /' shows it)? Then try again."
nas_apt_get --fix-broken install -y || die "$PKG_BROKEN"   # (nas_apt_get first completes what was cut off)

# Enable the Debian components required by common OMV hardware/plugin packages.
log "Enabling contrib, non-free, and non-free-firmware APT components..."
if [[ -f /etc/apt/sources.list.d/debian.sources ]]; then
    # (the backup outside sources.list.d: apt would note "Ignoring file" there)
    cp -a /etc/apt/sources.list.d/debian.sources \
        "/etc/apt/debian.sources.bak.$(date '+%Y%m%d-%H%M%S')"
    # Add any missing component to every "Components:" line, whatever the
    # installer already enabled (e.g. "main non-free-firmware"). zfs-dkms and
    # zfsutils-linux live in 'contrib', so Step 02 fails without it.
    for comp in contrib non-free non-free-firmware; do
        sed -i -E "/^Components:/{/(^|[[:space:]])${comp}([[:space:]]|\$)/!s/\$/ ${comp}/}" \
            /etc/apt/sources.list.d/debian.sources
    done
fi
# Many installations (e.g. netinst) use the classic one-line format instead.
# Comment lines are not touched; only active "deb"/"deb-src" lines.
if [[ -f /etc/apt/sources.list ]] && grep -Eq '^deb(-src)?[[:space:]]' /etc/apt/sources.list; then
    cp -a /etc/apt/sources.list "/etc/apt/sources.list.bak.$(date '+%Y%m%d-%H%M%S')"
    for comp in contrib non-free non-free-firmware; do
        sed -i -E "/^deb(-src)?[[:space:]]/{/[[:space:]]${comp}([[:space:]]|\$)/!s/\$/ ${comp}/}" \
            /etc/apt/sources.list
    done
fi

# Upgrade the base OS and install useful administration/storage utilities.
# tmux: the setup and 'nas update' keep running when an SSH connection drops;
# qrencode: 'nas key show' can show the encryption key as a QR code.
nas_task "Updating Debian"
update_package_lists
nas_apt_get dist-upgrade -y ||
    die "Debian's updates could not be installed. Is the Internet connection stable, and is there room on the disk with Debian ('df -h /' shows it)? Then try again: the setup goes on here."
nas_task "Installing the tools the setup needs"
nas_apt_get install -y \
    curl \
    wget \
    gnupg \
    dirmngr \
    apt-transport-https \
    ca-certificates \
    build-essential \
    nano \
    htop \
    btop \
    sysstat \
    gdisk \
    nvme-cli \
    tmux \
    qrencode ||
    die "The tools the setup needs could not be installed. Is the Internet connection stable, and is there room on the disk with Debian ('df -h /' shows it)? Then try again: the setup goes on here."

# This is a headless NAS/server: disable suspend and hibernation targets.
log "Disabling system sleep and hibernation targets..."
systemctl mask \
    systemd-suspend.service \
    systemd-hibernate.service \
    systemd-hybrid-sleep.service \
    systemd-suspend-then-hibernate.service

mkdir -p /etc/systemd/sleep.conf.d
cat > /etc/systemd/sleep.conf.d/disable-sleep.conf <<'SLEEP_EOF'
[Sleep]
AllowSuspend=no
AllowHibernation=no
AllowSuspendThenHibernate=no
AllowHybridSleep=no
SLEEP_EOF

# Use a drop-in instead of sed on /etc/systemd/logind.conf: Debian 13 may not
# ship that file at all, and sed -i on a missing file would abort this script.
# systemd-logind reads it at the reboot that ends this step (the sleep targets
# masked above keep the NAS awake until then); it is not restarted for it (see
# "Keep the setup alive" above).
mkdir -p /etc/systemd/logind.conf.d
cat > /etc/systemd/logind.conf.d/disable-sleep.conf <<'LOGIND_EOF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
IdleAction=ignore
LOGIND_EOF

log "Setting multi-user.target as the default boot target..."
systemctl set-default multi-user.target

# Install OMV using the official OMV-Plugin-Developers installer. It is run as
# root, so its SHA-256 is printed and recorded; pin it with OMV_INSTALL_REF
# (a commit) and OMV_INSTALL_SHA256 if you want a reproducible installation.
nas_task "Installing OpenMediaVault"
INSTALLER="$(mktemp /root/omv-install.XXXXXX)"
trap 'rm -f "$INSTALLER" "$SETUP_LOGIND_DROPIN"' EXIT
# (wget and the installer have exit codes of their own: a 3 would mean to 00 that
# the owner declined something.)
{ wget --tries=3 --timeout=60 -O "$INSTALLER" \
      "https://github.com/OpenMediaVault-Plugin-Developers/installScript/raw/${OMV_INSTALL_REF}/install" &&
    [[ -s "$INSTALLER" ]]; } ||
    die "The installer of OpenMediaVault could not be downloaded from github.com. Is the Internet connection working, and is there room on the disk with Debian ('df -h /' shows it)? Then try again."
INSTALLER_SHA="$(sha256sum "$INSTALLER" | awk '{print $1}')"
log "OMV installer (${OMV_INSTALL_REF}) SHA-256: ${INSTALLER_SHA}"
if [[ -n "$OMV_INSTALL_SHA256" && "$INSTALLER_SHA" != "${OMV_INSTALL_SHA256,,}" ]]; then
    die "The installer of OpenMediaVault does not match OMV_INSTALL_SHA256; OpenMediaVault was not installed."
fi
install -d -m 0700 /var/lib/nas-setup
printf '%s  ref=%s  %s\n' "$INSTALLER_SHA" "$OMV_INSTALL_REF" "$(date '+%F %T')" \
    > /var/lib/nas-setup/omv-install.sha256
chmod 0700 "$INSTALLER"
nas_apt_wait || true
# On a system that has OMV already (this step run again, or a first run that
# broke off) the installer runs all the same: it is what finishes an
# installation that broke off, and OMV's package is installed long before the
# installer comes to its end. It sets some OMV settings back to its own
# values, whatever they were, and leaves changes pending in OMV: say which,
# and what to do, once it is done. (When it ends with an error, it has not come
# to these settings yet.)
# @verify OMV's installer writes these settings at every run (read in the source of its version 3.2.3; the test VM's output showed perfstats and powermgmt, while ssh and ntp held these values there)
OMV_BEFORE=0
if command -v omv-confdbadm >/dev/null 2>&1; then OMV_BEFORE=1; fi
# A finished NAS (step 06 has run) keeps what OMV's page System > Power Management
# shows: its CPU frequency scaling counts at every start.
POWER_PAGE=""
if [[ -x /usr/local/sbin/nas-cpu-power ]]; then
    POWER_PAGE="$(omv-confdbadm read conf.system.powermngmnt 2>/dev/null || true)"
fi
trap 'exit 130' INT   # (Ctrl+C: the installer can end as if all were well, see _nas_apt)
rc=0
"$INSTALLER" -n || rc=$?
(( rc == 0 )) || die "OpenMediaVault could not be installed completely (its installer ended with code ${rc}). Try again: that completes the installation. If it stops here once more, the reason is in /root/omv_install.log."
rm -f "$INSTALLER"
if (( OMV_BEFORE )); then
    nas_note <<'AGAIN_EOF'
OpenMediaVault was on this NAS already. Its installer ran once more
(it is what completes an installation that broke off) and set these
settings back to its own values, whatever they were:
  System > Monitoring: the performance statistics are off
  Services > SSH: on, and root may log in (key-only login stays as is)
  System > Date & Time: the time servers (NTP) are used
If you had changed one of them, set it again in the web interface.
On a finished NAS also apply the pending changes there (the yellow
banner): nas check warns until that is done.
AGAIN_EOF
fi

# Keep the existing network-wait behavior from the original installation.
nas_task "Finishing OpenMediaVault"
log "Disabling systemd-networkd-wait-online..."
systemctl disable systemd-networkd-wait-online.service 2>/dev/null || true
systemctl mask systemd-networkd-wait-online.service

log "Populating the OMV configuration database..."
omv-confdbadm populate ||
    die "OpenMediaVault is installed, but its settings could not be completed (omv-confdbadm populate failed). Try again: the step then goes over them once more."
# On a new NAS the page shows what OMV has just chosen by itself. When this step
# runs again under the Proxmox kernel, that is 'powersave', which with most
# drivers is the lowest clock at all times: only these two raise it under load.
if [[ -z "$POWER_PAGE" ]] &&
   grep -qsvE '^(intel_pstate|amd-pstate-epp)$' /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver; then
    POWER_PAGE="$(omv-confdbadm read conf.system.powermngmnt 2>/dev/null | sed -n 's/"powersave"/"schedutil"/p' || true)"
fi
if [[ -n "$POWER_PAGE" ]]; then
    omv-rpc -u admin PowerMgmt set "$POWER_PAGE" >/dev/null ||
        warn "Your settings of System > Power Management were set back to OpenMediaVault's own. Please choose them again in the web interface."
fi

# The OMV installer adds the writecache plugin: /var/log (and a few other
# folders) live in RAM and reach the OS disk only at a clean shutdown, so a
# crash or power cut loses every log since the last boot. A daily flush
# (03:45, Services > WriteCache) keeps them for a few MB of writes a day. Set
# through OMV, so the web UI shows it. Never fatal.
if wc_cur="$(omv-confdbadm read conf.service.writecache 2>/dev/null)" && [[ -n "$wc_cur" ]]; then
    log "WriteCache: writing the RAM-held logs to disk daily..."
    if wc_new="$(python3 -I -c 'import json, sys; d = json.load(sys.stdin); d["flush_daily"] = True; print(json.dumps(d))' <<<"$wc_cur")" \
       && omv-rpc -u admin WriteCache setSettings "$wc_new" >/dev/null \
       && omv-rpc -u admin Config applyChanges '{"modules":["writecache"],"force":false}' >/dev/null; then
        echo "[OK] WriteCache flushes the logs to disk every day at 03:45."
    else
        warn "The NAS keeps its log files in memory. Writing them to the disk once a day could not be switched on; without it a power cut loses all logs since the last start. Please do it in the web interface: Services > WriteCache > 'Flush daily', Save, then apply the pending changes (the yellow banner)."
    fi
fi

# Proxmox kernel: must be installed (and booted) BEFORE the ZFS plugin, which
# step 02 installs after the reboot. A failure here does not undo the OMV
# installation: the master script simply installs the kernel before step 02
# (no question asked) and reboots once more.
if [[ "$NAS_KERNEL" == "proxmox" ]]; then
    nas_task "Installing the system core (kernel)"
    if ! install_proxmox_kernel && (( ! KERNEL_SAID )); then
        # (A NAS that runs a Proxmox kernel already goes on with it.)
        again="After the restart the setup tries again, before it goes on with step 2. "
        [[ "$(uname -r)" != *-pve ]] || again=""
        warn "OpenMediaVault is installed, but the new kernel (the core of the system) is not ready to start yet:
$(pve_problems | sed 's/^/  - /')
${KERNEL_HELP:+${KERNEL_HELP} }${again}To do it by hand, and then restart the NAS:
  bash ${SCRIPT_DIR}/01-prepare-debian-omv.sh --proxmox-kernel
To keep Debian's own kernel instead (ZFS is then built for it, DKMS):
  NAS_KERNEL=debian bash ${SCRIPT_DIR}/00-install-all.sh"
    fi
else
    log "NAS_KERNEL=debian: keeping the Debian kernel (step 02 will use zfs-dkms)."
fi

echo "[OK] Step 01 completed. Reboot before proceeding to Step 02."
