#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Step 02: Native-encrypted ZFS pool and its boot units (2027-01_01).
# Creating a pool, it looks for the free disks (as long as there is none, it
# waits for the owner to connect one) and asks for the pool's name, how the
# disks work together (mirror, raidz, single) and which disks to use; the
# answers are saved in nas.conf. An answer that cannot be used is asked again.
# The shared folders (datasets) are created by step 03. Run as root on the
# fresh OMV 8 / Debian 13.
#
#   bash 02-setup-zfs-native-crypto.sh             CREATE the pool (DESTRUCTIVE)
#   bash 02-setup-zfs-native-crypto.sh --import    import an EXISTING pool after
#        an OS reinstall: installs ZFS, restores the key, imports, unlocks and
#        mounts the pool and installs the boot units. Never wipes anything.
#        Works without nas.conf (the pool is found on the disks).
#   bash 02-setup-zfs-native-crypto.sh --refresh   re-apply the boot units, the
#        scrub schedule and the emergency reserve on a running system, create
#        datasets that nas.conf lists but the pool does not have yet (step 03
#        normally does), apply changed recordsizes/properties, write the rule
#        for the ZFS packages (below), and report the ZFS kernel module.
#        Never deletes or overwrites data.
#
# CREATE mode:
# - Layout (POOL_LAYOUT): mirror = disks in pairs (enter them in pair order:
#   disk1 disk2 = first mirror, disk3 disk4 = second ...); raidz1/2/3 = one
#   group of all disks; single = one disk without redundancy.
# - Every selected disk must resolve to a persistent /dev/disk/by-id symlink
#   and must not be in use: not mounted (the OS disk is refused), no open
#   LUKS volume, LVM or RAID on it, not part of another imported ZFS pool.
# - The chosen disks, what is on them now and anything unusual (a USB disk,
#   different sizes) stand right above the question for DESTROY.
# - After DESTROY it asks for DESTROY-<POOL> as well when a pool of that name
#   is imported, or when the NAS still holds the key, a key backup or a key
#   sheet of a pool of that name that is not imported (its disks, or one of
#   them, may be unplugged): the new pool's key and backup replace those files.
# - It wipes ZFS labels/filesystem signatures from every selected disk and
#   from the partitions on it. If a pool of the same name is still on other
#   disks (not imported), it stops there: that pool's key stays.
# - Settings that can never be changed afterwards: encryption aes-256-gcm for
#   the whole pool (the pool's top dataset is the encryption root), ashift=12
#   (4 KiB blocks), normalization=formD (and with it utf8only=on), case-
#   sensitive names. The pool gets every feature of the installed OpenZFS;
#   once one is in use, only that version or a newer one can import the pool.
# - The key: /etc/zfs/keys/<pool>.key, read at every boot. Its backup is
#   encrypted with a passphrase asked before the disks are wiped:
#   /root/zfs-key-backups/<pool>.key.enc, and so is its recovery sheet (the
#   key as text and the way back): /root/nas-key-sheet.txt.enc. Copy both off
#   the NAS (they open only with the passphrase). There is no unencrypted copy.
#
# --import takes the key from the encrypted backup (and its passphrase), from
# an older unencrypted <pool>.key.bak, or typed from the recovery sheet (also
# from a sheet of 2026-11_03/_04 with the key encrypted). A backup already on
# the NAS (copied into /root, a home folder, a mounted USB stick) is offered.
# Afterwards the NAS has an encrypted backup again, and the recovery sheet when
# the passphrase was typed. A backup on the NAS whose key the pool rejects is
# kept as <pool>.key.enc.wrong, and a new one is made. Unencrypted copies of the
# key on the NAS are deleted only when this run knows that the encrypted backup
# and sheet hold the same key; otherwise they stay, with a warning.
#
# ZFS kernel module: on a Proxmox kernel (installed by step 01) the kernel's own
# prebuilt module is used, and ZFS packages that are installed already stay as
# they are (`nas update` updates them). A rule for apt keeps Debian's ZFS tools
# and zfs-dkms out there (/etc/apt/preferences.d/00-nas-zfs.pref): OMV's
# WriteCache keeps the package lists in RAM, so after a restart the list of the
# Proxmox repository can be missing, and an update in OMV's web interface would
# replace Proxmox's packages by Debian's. On a Debian kernel the module is built
# with DKMS, and there is no such rule. While `openmediavault-kernel`, `zfsutils-linux` or
# `openmediavault-zfs` (on a Debian kernel also `zfs-dkms`) is still to
# install, the step stops when a package source cannot be read.
#
# Scrub: exactly one schedule. The OMV ZFS plugin's own Scrub Job (Storage >
# zfs > Scrub Jobs, created at installation: all pools, monthly) if it is
# enabled and in the crontab; otherwise the systemd timer zfs-scrub-monthly@<pool>.
#
# Emergency reserve: <pool>/reserved holds RESERVE_GB (0 = none) of space back.
# A completely full copy-on-write pool cannot even delete files; release with:
#     zfs set refreservation=none <pool>/reserved
# --import without nas.conf makes none: --refresh does, which knows RESERVE_GB.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------
set -Eeuo pipefail
IFS=$'\n\t'

MODE="${1:-create}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Messages: progress, a problem that does not stop the step, stop with an error.
log()  { echo "[+] $*"; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

case "$MODE" in
    create)    TITLE=' Step 2: Native Encrypted OpenZFS Pool & Custom Boot Services  ' ;;
    --import)  TITLE=' Step 2: IMPORT the existing encrypted pool (nothing is wiped) ' ;;
    --refresh) TITLE=' Step 2: Refresh datasets, boot units, scrub schedule, reserve ' ;;
    -h|--help) awk 'NR > 2 && /^# ---/ { exit } NR > 1' "$0"; exit 0 ;;
    *) die "Unknown option '$MODE' (use no option, --import, --refresh or --help)." ;;
esac
[[ -n "${NAS_SCREEN:-}" ]] || printf '%s\n' \
  '=================================================================' \
  "$TITLE" \
  '================================================================='

[[ "$EUID" -eq 0 ]] || die "Run this script as root."
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
export DEBIAN_FRONTEND=noninteractive

[[ -r "${SCRIPT_DIR}/nas-conf.sh" ]] ||
    die "nas-conf.sh is missing next to this script. Copy the whole folder nas-setup to the NAS, then run the step again."
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"

# (Before anything else is printed: see "Work and conversation" in nas-conf.sh.)
case "$MODE" in
    create)    nas_task "Looking for your data disks" ;;
    --import)  nas_task "Installing the storage software" ;;
    --refresh) nas_task "Applying the storage settings" ;;
esac
HAVE_CONF=0
if [[ "$MODE" == "--import" && -z "$(nas_conf_find)" ]]; then
    log "No nas.conf yet: the pool is found on the disks; its stored configuration is used afterwards."
else
    nas_conf_require
    HAVE_CONF=1
fi
POOL="${POOL_NAME:-${ZFS_POOL:-}}"
MOUNT="${POOL_MOUNT:-}"
RESERVE_GB="${RESERVE_GB:-10}"
ZFS_KEY_DIR="/etc/zfs/keys"
KEY_BACKUP_DIR="/root/zfs-key-backups"
# Where the encryption key of pool $POOL is kept, its encrypted backup, its
# recovery sheet (encrypted with the same passphrase), and the unencrypted
# copies older versions made (removed: the encrypted files replace them).
set_key_paths() {
    ZFS_KEYFILE="${ZFS_KEY_DIR}/${POOL}.key"
    KEY_BACKUP="${KEY_BACKUP_DIR}/${POOL}.key.enc"
    KEY_BACKUP_PLAIN="${KEY_BACKUP_DIR}/${POOL}.key.bak"
}
KEY_SHEET="${NAS_KEY_SHEET_ENC:-/root/nas-key-sheet.txt.enc}"
KEY_SHEET_PLAIN="${NAS_KEY_SHEET_PLAIN:-/root/nas-key-sheet.txt}"
[[ -z "$POOL" ]] || set_key_paths

# Stop if a command this step needs is not installed.
need_cmd() {
    command -v "$1" >/dev/null 2>&1 ||
        die "The program $1 is missing on this NAS. Steps 1 and 2 install what is needed: start the setup again (bash ${SCRIPT_DIR}/00-install-all.sh), or run step 1 once more (the same command with --rerun 01)."
}
# zpool/zfs are checked after the install step below: they do not exist yet on a fresh system.
for cmd in lsblk find sort readlink wipefs sgdisk dd systemctl apt-get openssl; do need_cmd "$cmd"; done
[[ "$RESERVE_GB" =~ ^[0-9]+$ ]] || die "RESERVE_GB must be a whole number of GiB (0 = no reserve)."
RESERVE_GB=$((10#$RESERVE_GB))   # 08 is 8, not an octal number

# ----------------------------- ZFS prerequisites -----------------------------
ZFS_RULE="${NAS_ZFS_RULE:-/etc/apt/preferences.d/00-nas-zfs.pref}"

# On a Proxmox kernel: the rule that apt never takes these packages from Debian.
# The kernel brings its own module, and the tools come from Proxmox. On a Debian
# kernel, which needs Debian's zfs-dkms, the rule goes.
# - The name begins with 00: of two rules for a package apt takes the first, and
#   the OMV Kernel plugin has one that prefers the backports.
# - Two records: the backports call themselves "Debian Backports".
# - libzfs and libzpool are not in it: they come from Debian on purpose.
write_zfs_rule() {
    local origin pkgs="zfsutils-linux zfs-zed libnvpair3linux libuutil3linux zfs-dkms"
    if [[ "$(uname -r)" != *-pve ]]; then
        rm -f "$ZFS_RULE"
        return 0
    fi
    {
        echo "# Written by nas-setup (step 02): with the Proxmox kernel, the ZFS tools come"
        echo "# from Proxmox and never from Debian. README.md, \"After updates and upgrades\"."
        for origin in "Debian Backports" "Debian"; do
            printf '\nPackage: %s\nPin: release o=%s\nPin-Priority: -1\n' "$pkgs" "$origin"
        done
    } > "$ZFS_RULE" || die "The rule for the ZFS packages could not be written (${ZFS_RULE}); your disks are untouched. Is the disk with Debian full? ('df -h /' shows it.)"
    chmod 0644 "$ZFS_RULE"
}

# Install what ZFS needs, and load its module.
install_zfs_packages() {
    local p strict=0 no_lists no_install
    local -a pkgs=(openmediavault-kernel zfsutils-linux openmediavault-zfs)
    [[ "$(uname -r)" == *-pve ]] || pkgs+=(zfs-dkms)
    no_lists="Not every server with the software packages could be reached (Err: or E: in the log), so nothing was installed, and your disks are untouched. Often that passes by itself: check the network cable, wait a few minutes and try again. (On a NAS whose firewall blocks the Internet, first type 'nas-internet on'.)"
    no_install="The software for the encrypted storage could not be installed; your disks are untouched. Is the Internet connection stable, and is there room on the disk with Debian ('df -h /' shows it)? Then try again."
    write_zfs_rule
    # While one of these packages is still to install, every package source
    # must be read (--error-on=any, as in `nas update`): apt-get only warns
    # about a source it cannot reach, and without the Proxmox repository's
    # list it could install Debian's ZFS packages, with zfs-dkms, in place
    # of Proxmox's. Where all of them are installed the update may fail as
    # before (a finished NAS: its firewall blocks it).
    for p in "${pkgs[@]}"; do
        [[ "$(dpkg-query -W -f='${Status}' "$p" 2>/dev/null || true)" == *"ok installed" ]] || strict=1
    done
    if (( strict )); then
        nas_apt_get update --error-on=any || die "$no_lists"
    else
        nas_apt_get update || die "$no_lists"
    fi
    if [[ "$(uname -r)" == *-pve ]]; then
        log "Proxmox kernel $(uname -r): using its prebuilt ZFS module (no DKMS build)."
        # Load it first: installing the ZFS plugin starts ZFS's event daemon
        # (zed), which does not start without the module.
        modprobe zfs 2>/dev/null || true
        # --no-upgrade: a package that is installed stays as it is. OMV's
        # WriteCache keeps apt's package lists in RAM, so after a restart apt
        # knows the Proxmox repository only once `apt-get update` has reached
        # it (on a finished NAS the firewall blocks that). Until then apt would
        # take Debian's newer zfsutils-linux, and zfs-dkms with it, as an
        # upgrade of Proxmox's - or fail here on the blocked download.
        nas_apt_get install --no-upgrade -y openmediavault-kernel zfsutils-linux openmediavault-zfs || die "$no_install"
    else
        nas_task "Building the storage software"
        log "Debian kernel $(uname -r): building the ZFS module with DKMS."
        export MAKEFLAGS="-j2"
        export GRUB_DISABLE_OS_PROBER=true
        nas_apt_get install -y "linux-headers-$(uname -r)" linux-headers-amd64 dkms zfs-dkms \
            zfsutils-linux openmediavault-zfs openmediavault-kernel || die "$no_install"
    fi
    modprobe zfs ||
        die "The storage software (ZFS) does not start with the kernel that runs now, $(uname -r) (modprobe zfs failed); your disks are untouched. Restart the NAS (systemctl reboot), then start the setup again."
    # zed passes disk failures on (step 10): it must run now, not only after the reboot.
    if systemctl cat zfs-zed.service >/dev/null 2>&1; then
        systemctl start zfs-zed.service >/dev/null 2>&1 || log "ZFS's event daemon (zfs-zed) did not start now; it starts at the next boot."
    fi
    for cmd in zpool zfs; do need_cmd "$cmd"; done
}

# --------------------------- Custom boot services ----------------------------
unit_packaged() { [[ -e "/usr/lib/systemd/system/$1" || -e "/lib/systemd/system/$1" ]]; }

# ------------------------------ Scrub schedule --------------------------------
plugin_scrub_job() {   # enabled Scrub Jobs of the OMV ZFS plugin that cover the pool: UUID<TAB>cron fields
    [[ -r /etc/openmediavault/config.xml ]] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    python3 -I - "$POOL" <<'PY' 2>/dev/null || true
import sys, xml.etree.ElementTree as ET
pool = sys.argv[1]
root = ET.parse("/etc/openmediavault/config.xml").getroot()
for job in root.findall("services/zfs/scrubjobs/job"):
    if (job.findtext("enable") or "0") != "1" or (job.findtext("pool") or "") not in ("*", pool):
        continue
    print("%s\t%s %s %s %s %s" % (job.findtext("uuid") or "-", job.findtext("minute"), job.findtext("hour"),
                                  job.findtext("dayofmonth"), job.findtext("month"), job.findtext("dayofweek")))
PY
}

plugin_scrub_cron_line() {   # plugin_scrub_cron_line UUID -> the crontab line of that job, if it is deployed
    local f line
    for f in /etc/cron.d/* /var/lib/openmediavault/cron.d/*; do
        [[ -f "$f" && "${f##*/}" != "zfsutils-linux" ]] || continue
        while IFS= read -r line; do
            if [[ -z "$line" || "$line" == \#* ]]; then continue; fi
            # the line with the job's ID, or a scrub line in a file written by OMV
            if [[ "$line" == *"$1"* ]] ||
               [[ "$line" == *scrub* && ( "$f" == *openmediavault* || "${f##*/}" == omv* ) ]]; then
                printf '%s\n' "$line"
                return 0
            fi
        done < "$f"
    done
    return 1
}

debian_scrub_cron_active() {   # Debian's own monthly scrub line in /etc/cron.d/zfsutils-linux
    local line
    [[ -r /etc/cron.d/zfsutils-linux ]] || return 1
    while IFS= read -r line; do
        if [[ "$line" == \#* ]]; then continue; fi
        if [[ "$line" == *zfs-linux/scrub* ]]; then return 0; fi
    done < /etc/cron.d/zfsutils-linux
    return 1
}

# Remove the scrub timer this step installs when OMV's own Scrub Job is used.
remove_own_scrub_units() {
    local f
    systemctl disable --now "zfs-scrub-monthly@${POOL}.timer" >/dev/null 2>&1 || true
    for f in /etc/systemd/system/zfs-scrub@.service /etc/systemd/system/zfs-scrub-monthly@.timer; do
        if [[ -f "$f" ]] && grep -q 'OpenZFS scrub' "$f"; then
            rm -f "$f"
            log "Removed ${f}."
        fi
    done
    systemctl daemon-reload
}

# Exactly one monthly scrub: the ZFS plugin's Scrub Job if it is enabled,
# otherwise a systemd timer of this step.
configure_scrub() {
    local job="" uuid="" sched="" line=""
    IFS= read -r job < <(plugin_scrub_job) || true
    if [[ -n "$job" ]]; then
        uuid="${job%%$'\t'*}"; sched="${job#*$'\t'}"
        line="$(plugin_scrub_cron_line "$uuid" || true)"
        if [[ -z "$line" ]] && command -v omv-salt >/dev/null 2>&1; then
            # The plugin's own deployment failed when it was installed: for 20
            # seconds after another run, such as OMV's own at every start, Salt
            # does not see new files. The same modules once more.
            omv-salt deploy run zfs zfszed zfscron >/dev/null 2>&1 || true
            line="$(plugin_scrub_cron_line "$uuid" || true)"
        fi
    fi

    if [[ -n "$line" ]]; then
        remove_own_scrub_units
        if [[ "$line" != *zfs-linux/scrub* ]] && debian_scrub_cron_active; then
            zfs set org.debian:periodic-scrub=disable "$POOL"
            log "Debian's own cron scrub is switched off for '${POOL}' (org.debian:periodic-scrub=disable)."
        else
            zfs inherit org.debian:periodic-scrub "$POOL" 2>/dev/null || true
        fi
        log "Scrub: the OMV ZFS plugin's Scrub Job is the only schedule (cron '${sched}')."
        echo "    See and change it in Storage > zfs > Scrub Jobs."
        return 0
    fi

    if [[ -n "$job" ]]; then
        log "Scrub: the plugin's Scrub Job is not in the crontab yet; using the systemd timer."
    else
        log "Scrub: the ZFS plugin has no enabled Scrub Job for this pool; using the systemd timer."
    fi
    systemctl disable --now "zfs-scrub-monthly@${POOL}.timer" >/dev/null 2>&1 || true
    if unit_packaged zfs-scrub@.service && unit_packaged zfs-scrub-monthly@.timer; then
        remove_own_scrub_units
    else
        cat > /etc/systemd/system/zfs-scrub@.service <<'SCRUB_SERVICE_EOF'
[Unit]
Description=OpenZFS scrub for pool %i
After=zfs-import.target zfs-load-key.service
ConditionPathIsDirectory=/sys/module/zfs

[Service]
Type=oneshot
# Nothing to do if a scrub is already running.
ExecStart=/bin/sh -c 'if /usr/sbin/zpool status %i | grep -q "scrub in progress"; then exit 0; fi; exec /usr/sbin/zpool scrub %i'
SCRUB_SERVICE_EOF

        cat > /etc/systemd/system/zfs-scrub-monthly@.timer <<'SCRUB_TIMER_EOF'
[Unit]
Description=Monthly OpenZFS scrub timer for pool %i

[Timer]
OnCalendar=monthly
Persistent=true
Unit=zfs-scrub@%i.service

[Install]
WantedBy=timers.target
SCRUB_TIMER_EOF
        systemctl daemon-reload
    fi
    systemctl enable --now "zfs-scrub-monthly@${POOL}.timer"
    zfs set org.debian:periodic-scrub=disable "$POOL"
    log "Scrub: monthly by zfs-scrub-monthly@${POOL}.timer; Debian's cron scrub is switched off for '${POOL}'."
}

# The systemd units that load the key and mount the pool at every boot.
install_boot_units() {
    local unit=/etc/systemd/system/zfs-load-key.service
    local failed="The storage itself is fine, but the NAS could not be set up to open it by itself at every start. Try again before you restart the NAS (if the setup asks then: IMPORT keeps the storage)."
    log "Installing the systemd ZFS key-loading service..."
    # The ZFS packages ship zfs-load-key.service masked (a link to /dev/null in
    # /usr/lib, for their init script); the file below in /etc takes precedence.
    # A mask in /etc itself, however, would swallow the text written through it.
    if [[ -L "$unit" ]]; then
        rm -f "$unit"
        log "Removed the link ${unit} (it masked the unit)."
    fi
    # No $ may appear in the unit text except ${POOL} (systemd would expand it).
    cat > "$unit" <<KEY_SERVICE_EOF || die "$failed"
[Unit]
Description=Automated OpenZFS Native Encryption Key Loader
DefaultDependencies=no
After=zfs-import.target
# OpenZFS's mount generator creates zfs-load-key@${POOL}.service whenever
# /etc/zfs/zfs-list.cache/${POOL} exists. Let it run first so the two never race
# (ordering on a unit that does not exist is ignored by systemd).
After=zfs-load-key@${POOL}.service
Before=zfs-mount.service

[Service]
Type=oneshot
RemainAfterExit=yes
# Success = no dataset is left locked, no matter which unit loaded the key.
# 'zfs load-key -a' alone exits 1 with "Key already loaded" if another unit
# was faster.
ExecStart=/bin/sh -c '/usr/sbin/zfs load-key -a || ! /usr/sbin/zfs get -H -o value keystatus | grep -qx unavailable'

[Install]
WantedBy=zfs-mount.service zfs.target
KEY_SERVICE_EOF

    systemctl daemon-reload || die "$failed"
    systemctl enable zfs-load-key.service || die "$failed"
    configure_scrub

    zpool set cachefile=/etc/zfs/zpool.cache "$POOL" || die "$failed"
    systemctl enable zfs-import-cache.service || die "$failed"
}

# ----------------------------- Emergency reserve ------------------------------
ensure_reserve() {
    local avail need have=""
    need=$(( RESERVE_GB * 1024 * 1024 * 1024 ))
    if zfs list -H -o name "${POOL}/reserved" >/dev/null 2>&1; then
        have="$(zfs get -Hp -o value refreservation "${POOL}/reserved")"
        [[ "$have" =~ ^[0-9]+$ ]] || have=0   # ("none": it was released)
    fi
    if (( ${have:-0} == need )); then
        if (( need == 0 )); then log "RESERVE_GB=0: no emergency reserve."
        else log "Emergency reserve exists: ${POOL}/reserved (${RESERVE_GB} GiB)."; fi
        return 0
    fi
    avail="$(zfs get -Hp -o value available "$POOL")"
    if (( need > ${have:-0} && avail + ${have:-0} < need * 3 )); then
        warn "The storage has less than $(( RESERVE_GB * 3 )) GiB free, so $( (( ${have:-0} > 0 )) && echo "the emergency reserve stays as it was" || echo "no emergency reserve was made" ) (${RESERVE_GB} GiB held back, so that a storage that is completely full can still be cleaned up). That is no danger. For a smaller reserve set RESERVE_GB=\"<GiB>\" in ${NAS_CONF_FILE} (at most a third of the free space), then type:
bash ${SCRIPT_DIR}/02-setup-zfs-native-crypto.sh --refresh"
        return 0
    fi
    if [[ -n "$have" ]]; then   # (released, or RESERVE_GB was changed)
        zfs set refreservation="$need" "${POOL}/reserved"
    else
        zfs create -o canmount=off -o mountpoint=none -o refreservation="$need" "${POOL}/reserved"
    fi || { warn "The emergency reserve (${RESERVE_GB} GiB) could not be set; the log says why. That is no danger."; return 0; }
    log "Emergency reserve: ${POOL}/reserved now holds ${RESERVE_GB} GiB back (release it: zfs set refreservation=none ${POOL}/reserved)."
}

# ------------------------------- Datasets -------------------------------------
# Datasets of nas.conf that the pool does not have yet (nas-conf.sh; step 03
# creates them the same way).
ensure_datasets() {
    (( HAVE_CONF == 1 )) || return 0
    nas_ensure_datasets
}

# -------------------------------- Reporting -----------------------------------
report_kernel_module() {
    local k has
    echo
    echo "ZFS kernel module:"
    echo "  running kernel   $(uname -r)"
    echo "  module in use    $(modinfo -F filename zfs 2>/dev/null || echo unknown)"
    for k in /lib/modules/*; do
        [[ -d "$k" ]] || continue
        # Only kernels that can boot (a removed kernel may leave its folder behind).
        [[ -e "/boot/vmlinuz-${k##*/}" || "${k##*/}" == "$(uname -r)" ]] || continue
        has="NO  <- do not boot this kernel: the pool would not be imported"
        if [[ -n "$(find "$k" -name 'zfs.ko*' -print -quit 2>/dev/null)" ]]; then has="yes"; fi
        echo "  ${k##*/}: ZFS module ${has}"
    done
    if [[ "$(uname -r)" == *-pve &&
          "$(dpkg-query -W -f='${Status}' zfs-dkms 2>/dev/null || true)" == "install ok "* ]]; then   # (also half installed)
        echo "  NOTE: zfs-dkms is still installed although the Proxmox kernel has its own"
        echo "        module. Remove it with 'apt-get remove zfs-dkms' (stop if apt also"
        echo "        wants to remove openmediavault-zfs). That deletes the file that opens"
        echo "        the pool at a restart. Write it again, right afterwards:"
        echo "        zpool set cachefile=/etc/zfs/zpool.cache ${POOL}"
    fi
}

# What was done: the pool, its datasets, the key and its backup.
final_report() {
    echo
    echo "Pool status:"
    zpool status "$POOL"
    echo
    echo "Dataset properties:"
    zfs list -H -r -o name,recordsize,compression,atime,mountpoint "$POOL" | column -t 2>/dev/null || \
        zfs list -H -r -o name,recordsize,compression,atime,mountpoint "$POOL"
    report_kernel_module
}

# ================================ --refresh ===================================
if [[ "$MODE" == "--refresh" ]]; then
    for cmd in zpool zfs; do need_cmd "$cmd"; done
    zpool list -H "$POOL" >/dev/null 2>&1 ||
        die "The pool '${POOL}' is not imported: its disks are not connected, or it was exported (zpool status shows the pools). Nothing was changed."
    write_zfs_rule
    install_boot_units
    ensure_datasets
    ensure_reserve
    # A pending OMV change (e.g. the ZFS plugin switching to the Proxmox
    # kernel's module after 'bash 01-prepare-debian-omv.sh --proxmox-kernel').
    if [[ -r "${SCRIPT_DIR}/nas-lib.sh" ]] && command -v omv-rpc >/dev/null 2>&1; then
        # shellcheck disable=SC1091
        . "${SCRIPT_DIR}/nas-lib.sh"
        nas_apply_pending || true
    fi
    # (No nas_talk end: this mode also runs between two steps of nas add.)
    final_report
    echo
    echo "[OK] Step 02 --refresh completed (no data was touched)."
    exit 0
fi


# ================================= --import ===================================
# unlock_backup FILE [NAME]: the key from the encrypted backup FILE (called NAME
# in the messages) and its passphrase (3 tries), written to $ZFS_KEYFILE. What was
# wrong with the last try is left in "why", for the page of restore_key.
unlock_backup() {
    local t name="${2:-$1 (or the file is damaged)}"   # (its whole path: it is offered only once, then it has to be typed)
    nas_talk "The passphrase of the key backup"
    echo "The key is locked with the passphrase that you chose when this backup"
    echo "was made. Nothing is shown while you type: that is normal."
    echo
    for (( t = 1; t <= 3; t++ )); do
        IFS= read -r -s -p "[?] Passphrase of the key backup (not shown): " NAS_PASSPHRASE || die "No input: the passphrase is needed."
        NAS_UNREAD=""
        echo
        if nas_key_decrypt "$1" "$ZFS_KEYFILE"; then return 0; fi   # (the passphrase stays: the sheet gets it too)
        why="Try ${t} of 3: this passphrase does not open ${name}."
        if (( t < 3 )); then warn "$why"; fi
    done
    NAS_PASSPHRASE=""
    return 1
}
# typed_sheet: the encrypted key typed from a sheet of 2026-11_03/_04 (4 lines,
# each ending in its check group), rebuilt as the backup file, then unlocked.
typed_sheet() {
    local n line data hex="" tmp bare
    echo "    Type the 4 encrypted lines, each with its last group (the check):"
    for n in 1 2 3 4; do
        while true; do
            IFS= read -r -p "[?] Line ${n} of 4: " line || die "No input: the key is needed."
            NAS_UNREAD=""
            # (also typed as printed, with its line number in front: "1   a1b2 ...")
            bare="${line#"${line%%[![:space:]]*}"}"; bare="${bare#"$n"}"
            if data="$(nas_key_paper_line "$n" "$line")" || data="$(nas_key_paper_line "$n" "$bare")"; then
                hex+="$data"; break
            fi
            warn "Line ${n} does not match its last group (a typing error?): once more."
        done
    done
    why="The key typed from the sheet could not be stored (is the disk with Debian full? 'df -h /' shows it)."
    install -d -m 0700 "$KEY_BACKUP_DIR"
    tmp="$(mktemp "${KEY_BACKUP_DIR}/.from-sheet.XXXXXX")"
    if nas_key_from_paper "$tmp" "$hex" && unlock_backup "$tmp" "the key typed from the sheet"; then
        ENC_SOURCE="$tmp"
        return 0
    fi
    rm -f "$tmp"
    return 1
}
# The backup rebuilt from the sheet by an earlier try (also when the step ends
# early: it runs at the exit of --import).
drop_sheet_copy() {
    find "$KEY_BACKUP_DIR" -maxdepth 1 -name '.from-sheet.*' -type f -delete 2>/dev/null || true
    ENC_SOURCE=""
}
# find_key_backups: backups of pool $POOL's key already on this system, the
# encrypted ones first: copied into /root or a home folder (WinSCP), on a
# mounted USB stick (/media, /mnt, /srv), or the NAS's own backup.
find_key_backups() {
    local name d
    for name in "${POOL}.key.enc" "${POOL}.key.bak"; do
        for d in /root /home /home/* /media /mnt /srv; do   # (/home/*: also beside the scripts in an unpacked ZIP file)
            [[ -d "$d" ]] || continue
            find "$d" -maxdepth 3 -type f -name "$name" 2>/dev/null | LC_ALL=C sort || true
        done
    done | awk '!seen[$0]++'
}
# key_text OFFER [BACKUP...]: what is needed to open the pool. OFFER: the one backup of its
# key that was found on this NAS (the next question names it); BACKUP: several were found.
key_text() {
    if [[ -n "$1" ]]; then
        echo "Your data is encrypted. To open it, the setup needs the key. It has"
        echo "found a backup of the key on this NAS."
        echo
        echo "Is that the wrong file? Answer n: then you can type the path of another"
        echo "one, or press Enter there and type the key from the recovery sheet."
    elif (( $# > 1 )); then
        shift
        echo "Your data is encrypted. To open it, the setup needs the key. It has"
        echo "found these backups of the key on this NAS:"
        printf '    %s\n' "$@"
        echo
        echo "Type the path of the right one, or press Enter and type the key from"
        echo "the recovery sheet."
    else
        echo "Your data is encrypted. To open it, the setup needs the key: the file"
        echo "    ${POOL}.key.enc"
        echo "that you keep outside this NAS (a USB stick, another computer, the"
        echo "cloud). Copy it to the NAS now, for example with WinSCP into the folder"
        echo "/root, and type here where it is:  /root/${POOL}.key.enc"
        echo "(Or mount the USB stick it is on.) Its passphrase is asked next."
        echo "(An older, unencrypted file ${POOL}.key.bak works as well.)"
        echo
        echo "You only have the recovery sheet? Press Enter, and type the key from it."
    fi
    echo
}
# The key from a backup, written to $ZFS_KEYFILE: the encrypted backup file
# (and its passphrase), an older unencrypted 32-byte key file, or typed from
# the recovery sheet (or an older one with the key encrypted). An encrypted
# backup used here becomes the NAS's backup again (ENC_SOURCE). A wrong path
# or a typing error asks again (3 tries). WHY: the reason, when it is asked once
# more; the backup whose key the pool has refused (KEY_FROM) is not offered then.
# When it is done, the step works at connecting the pool.
restore_key() {   # restore_key [WHY]
    local answer hex line tries offer="" why="${1:-}"
    local -a found=()
    drop_sheet_copy
    NAS_PASSPHRASE=""
    if [[ -s "$ZFS_KEYFILE" ]]; then
        [[ "$(stat -c %s "$ZFS_KEYFILE")" -eq 32 ]] ||
            die "The key file ${ZFS_KEYFILE} on this NAS is damaged (it is not 32 bytes long). Remove it (rm ${ZFS_KEYFILE}), then start again: the setup then asks for the backup of the key."
        chmod 0400 "$ZFS_KEYFILE"
        nas_task "Connecting your existing storage"
        log "Using the key file ${ZFS_KEYFILE} (SHA-256 $(sha256sum "$ZFS_KEYFILE" | awk '{print $1}'))."
        return 0
    fi
    mapfile -t found < <(find_key_backups | grep -vxF -e "${KEY_FROM:--}")   # (before the page: it takes a moment)
    if (( ${#found[@]} == 1 )); then offer="${found[0]}"; found=(); fi
    install -d -m 0700 "$ZFS_KEY_DIR"
    for (( tries = 1; ; tries++ )); do
        (( tries <= 3 )) || die "${why} That was the last try: no usable key. Start again when you have the backup file or the recovery sheet at hand. Nothing on your disks was erased."
        nas_talk "The key to your data"
        if [[ -n "$NAS_SCREEN" ]] || (( tries == 1 )); then key_text "$offer" "${found[@]}"; fi
        if [[ -n "$why" ]]; then warn "$why"; why=""; fi
        answer=""
        if [[ -n "$offer" ]]; then
            if nas_ask_yn "Use the key backup ${offer}?" y; then answer="$offer"; fi
            offer=""   # offered once
        fi
        if [[ -z "$answer" ]]; then
            IFS= read -r -p "[?] Path of the key backup (Enter = type it from the sheet): " answer || die "No input: the key is needed."
            NAS_UNREAD=""
        fi
        KEY_FROM="$answer"
        if [[ -n "$answer" ]]; then
            if [[ ! -f "$answer" ]]; then why="'$answer' is not a file. Type its whole path, for example /root/${POOL}.key.enc"; continue; fi
            if nas_key_is_encrypted "$answer"; then
                unlock_backup "$answer" || continue
                ENC_SOURCE="$answer"
                break
            fi
            if [[ "$(stat -c %s "$answer")" -ne 32 ]]; then why="'$answer' is neither an encrypted key backup nor a 32-byte key."; continue; fi
            install -m 0400 "$answer" "$ZFS_KEYFILE" ||
                die "The key could not be copied to ${ZFS_KEYFILE} (is the disk with Debian full? 'df -h /' shows it)."
            break
        fi
        # The sheet shows the key as 64 hex characters; the sheets printed by
        # 2026-11_03 and _04 could show it encrypted, as 4 lines with a check group.
        nas_talk "The key from the recovery sheet"
        echo "Your recovery sheet shows the key in one of two ways:"
        echo " - as two lines of 32 characters: press Enter, or answer n."
        echo " - encrypted, as 4 numbered lines (only on older sheets): answer y."
        echo
        if nas_ask_yn "Is the key on your sheet encrypted (4 lines, each with a check group)?" n; then
            typed_sheet || continue
            break
        fi
        # The plain sheet shows the key as two lines of 32 characters; typing
        # all 64 on the first line works as well. Spaces do not matter.
        echo
        echo "Now type the key. Nothing is shown while you type: that is normal. The"
        echo "spaces do not matter."
        IFS= read -r -s -p "[?] The key, first line (not shown): " line || die "No input: the key is needed."
        NAS_UNREAD=""
        echo
        hex="${line//[[:space:]]/}"
        if (( ${#hex} == 32 )); then
            IFS= read -r -s -p "[?] The key, second line (not shown): " line || die "No input: the key is needed."
            NAS_UNREAD=""
            echo
            hex+="${line//[[:space:]]/}"
        fi
        line=""
        if [[ ! "$hex" =~ ^[0-9a-fA-F]{64}$ ]]; then
            hex=""
            why="That is not the key: it has 64 characters, only 0-9 and a-f, as on the sheet. Please try again."
            continue
        fi
        (umask 0377; printf '%b' "$(printf '%s' "$hex" | sed 's/../\\x&/g')" > "$ZFS_KEYFILE")
        hex=""
        [[ "$(stat -c %s "$ZFS_KEYFILE")" -eq 32 ]] || { rm -f "$ZFS_KEYFILE"; die "The key could not be written to ${ZFS_KEYFILE} (is the disk with Debian full? 'df -h /' shows it)."; }
        break
    done
    nas_task "Connecting your existing storage"
    chmod 0400 "$ZFS_KEYFILE"
    KEY_RESTORED=1
    log "Key installed: ${ZFS_KEYFILE} (SHA-256 $(sha256sum "$ZFS_KEYFILE" | awk '{print $1}'))."
    echo "    Compare this with the fingerprint on your key sheet or in NAS-SETUP-SUMMARY.txt."
}

# The pool to import: from nas.conf, else the only pool on the disks. One that is imported
# already counts as well (by hand, or by a run that stopped at the question for the key).
choose_import_pool() {
    local -a found=()
    local ans
    mapfile -t found < <({ zpool import -d /dev/disk/by-id 2>/dev/null || true; } | awk '$1 == "pool:" { print $2 }'
        zpool list -H -o name 2>/dev/null)
    if [[ -n "$POOL" ]] && _nas_in "$POOL" "${found[@]}"; then return 0; fi
    if (( ${#found[@]} == 1 )); then
        [[ -z "$POOL" ]] ||
            warn "The answers of this NAS (nas.conf) name the pool '${POOL}', but the disks hold only the pool '${found[0]}': the setup uses that one."
        POOL="${found[0]}"
    elif (( ${#found[@]} > 1 )); then
        nas_talk "Your existing storage"
        echo "Several pools of earlier installations were found on the disks:"
        printf '    %s\n' "${found[@]}"
        [[ -z "$POOL" ]] || echo "(The answers of this NAS, nas.conf, name another one: ${POOL}.)"
        echo
        while true; do
            IFS= read -r -p "[?] Several pools found ($(nas_join ', ' "${found[@]}")). Which one? " ans || nas_no_input
            NAS_UNREAD=""
            if _nas_in "$ans" "${found[@]}"; then break; fi
            nas_say "    '${ans}' is not one of them. Type one of these names."
        done
        nas_task "Looking for your existing storage"
        POOL="$ans"
    else
        die "No storage of an earlier installation (no importable pool) was found on the disks${POOL:+; the answers of this NAS (nas.conf) name the pool '${POOL}'}. Are all its disks connected and switched on? Your disks were not changed."
    fi
    log "Pool to import: ${POOL}"
    set_key_paths
}

# plain_copy_goes FILE: may FILE, an unencrypted copy of the key, be deleted?
# Only when the encrypted backup and sheet both open with the passphrase typed
# in this run and hold the key in use. An encrypted backup that was there
# already and was not opened may hold another key, and FILE may then be the only
# copy besides the key file: it stays, with a warning.
plain_copy_goes() {
    [[ -e "$1" ]] || return 1
    if [[ -n "${NAS_PASSPHRASE:-}" ]] && nas_key_matches "$KEY_BACKUP" "$ZFS_KEYFILE" &&
       nas_key_sheet_holds "$KEY_SHEET" "$ZFS_KEYFILE"; then
        return 0
    fi
    warn "Kept the unencrypted copy ${1}: nas key sheet deletes it once it has checked the encrypted backup."
    return 1
}

if [[ "$MODE" == "--import" ]]; then
    KEY_RESTORED=0
    ENC_SOURCE=""; KEY_FROM=""   # (the backup file that was used)
    trap drop_sheet_copy EXIT
    install_zfs_packages
    nas_task "Looking for your existing storage"
    log "Pools found on the disks:"
    zpool import -d /dev/disk/by-id 2>&1 || true
    choose_import_pool
    imported_here=0
    if zpool list -H "$POOL" >/dev/null 2>&1; then
        log "Pool '${POOL}' is already imported."
    else
        log "Importing pool '${POOL}' (by persistent disk IDs)..."
        # -f: the pool was last used by the previous OS installation. -N: its folders are
        # mounted below, once it is open (those of another system could cover this one's).
        zpool import -N -d /dev/disk/by-id -f "$POOL" || \
            die "The storage '${POOL}' could not be connected (zpool import). Are all its disks connected and switched on? Nothing on the disks was erased."
        imported_here=1
    fi
    # A pool of another system may have no key at all: that is said before one is asked for.
    if [[ "$(zfs get -H -o value encryption "$POOL" 2>/dev/null || true)" == "off" ]]; then
        if (( imported_here )); then zpool export "$POOL" || true; fi
        die "The storage '${POOL}' is not encrypted: it was not made by this setup, which cannot take it over. Nothing on it was changed. You need its files? Copy them to another disk before you let the setup erase these disks (WIPE). This command shows them in the folder /mnt/old:
zpool import -f -R /mnt/old ${POOL}"
    fi
    # Without a key the storage is disconnected again: as it was before this run.
    (( imported_here == 0 )) || trap 'drop_sheet_copy; zpool export "$POOL" >/dev/null 2>&1 || true' EXIT
    restore_key
    trap drop_sheet_copy EXIT
    # A pool with a missing disk is imported like any other: the owner must hear of it.
    health="$(zpool list -H -o health "$POOL" 2>/dev/null || true)"
    [[ "$health" == "ONLINE" ]] ||
        warn "A disk of your storage '${POOL}' is missing or broken (ZFS says: ${health:-unknown}). Your data is there, but it can be lost if one more disk fails. Often it is only a cable: answer n at \"Reboot now?\", switch the NAS off (systemctl poweroff), check the cables of all data disks and switch it on again; the setup then goes on. Which disk it is: zpool status ${POOL}"
    # The dataset the key opens (in this setup the pool's top dataset).
    ENC_ROOT="$(zfs get -H -o value encryptionroot "$POOL" 2>/dev/null || true)"
    [[ -n "$ENC_ROOT" && "$ENC_ROOT" != "-" ]] || ENC_ROOT="$POOL"
    # Unlock with exactly this key file (whatever key location the pool has
    # stored); a key given here that does not fit is asked for again. A pool
    # that is unlocked already (e.g. imported by hand) is tested with a dry run,
    # which loads nothing: the next boot needs the key file to open it.
    tries=0
    while true; do
        if [[ "$(zfs get -H -o value keystatus "$ENC_ROOT")" == "available" ]]; then
            if zfs load-key -n -L "file://${ZFS_KEYFILE}" "$ENC_ROOT" >/dev/null 2>&1; then break; fi
        else
            log "Unlocking the pool..."
            if zfs load-key -L "file://${ZFS_KEYFILE}" "$ENC_ROOT"; then break; fi
        fi
        if (( KEY_RESTORED == 0 )); then
            die "The key file ${ZFS_KEYFILE} does not open '${ENC_ROOT}'. Move it away (mv ${ZFS_KEYFILE} ${ZFS_KEYFILE}.wrong) and start again: the setup then asks for the backup file or the key sheet."
        fi
        fingerprint="$(sha256sum "$ZFS_KEYFILE" | cut -c 1-16)"
        rm -f "$ZFS_KEYFILE"
        # That key came from the NAS's own backup: it is no backup of this pool.
        # Out of the way with it (kept, as an older .wrong is), so that a new one
        # is made below.
        if [[ -n "$ENC_SOURCE" && "$ENC_SOURCE" -ef "$KEY_BACKUP" ]]; then
            mv --backup=numbered "$KEY_BACKUP" "${KEY_BACKUP}.wrong"
            warn "The NAS's key backup ${KEY_BACKUP} holds another key than this pool's: it is kept as ${KEY_BACKUP}.wrong, and a new backup is made once the pool is open."
        fi
        tries=$((tries + 1))
        (( tries < 3 )) || die "Three keys were tried, and none of them fits the storage. $( [[ "$(zfs get -H -o value keystatus "$ENC_ROOT")" == "available" ]] && echo "The storage is open now, but do NOT restart the NAS: it would stay locked." || echo "The storage is connected but locked.") Start again with the right key (compare its fingerprint with the one on the recovery sheet)."
        restore_key "This key does not open '${ENC_ROOT}' (a typing error, or the key of another storage?). Its fingerprint begins with ${fingerprint}: compare it with the one on your recovery sheet. Once more:"
    done
    nas_task "Checking the key and its backup"
    if (( KEY_RESTORED )); then   # (the sheet says: "Compare the fingerprint it shows")
        nas_note "The key fits: it has opened your storage. (Its fingerprint begins with $(sha256sum "$ZFS_KEYFILE" | cut -c 1-16); the same stands on your recovery sheet.)"
    fi
    # The key location stored in the pool must point to this system's key file.
    if [[ "$(zfs get -H -o value keylocation "$ENC_ROOT")" != "file://${ZFS_KEYFILE}" ]]; then
        zfs set keylocation="file://${ZFS_KEYFILE}" "$ENC_ROOT" ||
            die "The storage is open, but the place of its key could not be noted on it (zfs set keylocation): after a restart it could stay locked. Try again before you restart the NAS."
        log "keylocation set to file://${ZFS_KEYFILE}."
    fi
    if [[ -n "$KEY_FROM" && -z "$ENC_SOURCE" ]]; then
        warn "The key backup you used, ${KEY_FROM}, is not encrypted: whoever finds it, or a copy of it, can open your data. Replace every copy, also those outside the NAS, with the encrypted file ${KEY_BACKUP} - as soon as this command says that it holds the pool's key: nas key test"
    fi
    # The NAS's backup of the key: encrypted, never in plain text. The encrypted
    # backup used to restore the key is kept as it is (its passphrase stays);
    # otherwise a new one is made (a passphrase is asked) - unless one is there
    # already: only its passphrase can tell which key it holds.
    no_backup="The backup of the key could not be written to ${KEY_BACKUP} (is the disk with Debian full? 'df -h /' shows it). The storage is open; start again once there is room."
    install -d -m 0700 "$KEY_BACKUP_DIR"
    if [[ -n "$ENC_SOURCE" ]]; then
        if [[ "$(readlink -f "$ENC_SOURCE")" != "$(readlink -f "$KEY_BACKUP")" ]]; then
            install -m 0400 "$ENC_SOURCE" "$KEY_BACKUP" || die "$no_backup"
        fi
        drop_sheet_copy
        log "Key backup: ${KEY_BACKUP} (encrypted, with the passphrase you just typed)."
    elif ! nas_key_is_encrypted "$KEY_BACKUP"; then
        nas_talk "A passphrase for the key's backup"
        echo "The key opens the storage. The NAS now makes a backup of the key and a"
        echo "recovery sheet (the key as text), both locked with a passphrase that you"
        echo "choose here. You can keep copies of these two files anywhere (a USB"
        echo "stick, the cloud): they open only with the passphrase. $(nas_hl "Write it down"),"
        echo "and keep it apart from the copies."
        echo
        echo "At least 12 characters: four or more random words are long and easy to"
        echo "remember. Nothing is shown while you type: that is normal."
        echo
        nas_ask_passphrase
        nas_task "Saving a backup of the key"
        nas_key_encrypt "$ZFS_KEYFILE" "$KEY_BACKUP" || die "$no_backup"
        log "Key backup: ${KEY_BACKUP} (encrypted)."
    else
        warn "The encrypted backup ${KEY_BACKUP} was there already and was not opened in this run: it may hold another key than this pool's. To check it: nas key sheet (it asks for the backup's passphrase). To make a new one: nas key backup"
    fi
    zfs mount -a ||
        die "The storage is open, but not every folder of it could be mounted (the last lines of the log say which: zfs mount -a). Nothing on your disks was erased."
    MOUNT="$(zfs get -H -o value mountpoint "$POOL")"
    # The recovery sheet, encrypted with the same passphrase - when it is known:
    # typed just now for the backup used or made. The pool is mounted first: the
    # sheet names the NAS as the configuration stored on the pool does - its
    # banner name, and its host name, which the master offers again after this
    # step - and not as the newly installed Debian is called. That file is
    # loaded in a subshell, so no other setting of it is used here. Without one
    # that loads, the sheet gets this installation's names; without a host name
    # in it (a file older than 2026-12_06), this system's. (NAS_NAME= before
    # the call holds for that call only.)
    if [[ -n "${NAS_PASSPHRASE:-}" ]]; then
        sheet_name="${NAS_NAME:-}"; sheet_host=""
        if stored_names="$(nas_conf_load "${MOUNT}/.nas-setup/nas.conf" >/dev/null 2>&1 && printf '%s\t%s' "$NAS_HOSTNAME" "$NAS_NAME")"; then
            sheet_host="${stored_names%%$'\t'*}"; sheet_name="${stored_names#*$'\t'}"
        fi
        if NAS_NAME="$sheet_name" nas_key_write_sheet "$POOL" "$ZFS_KEYFILE" "$KEY_SHEET" "$sheet_host"; then
            log "Recovery sheet: ${KEY_SHEET} (encrypted, the same passphrase)."
        else
            warn "The recovery sheet of your key (the key as text, ${KEY_SHEET}) could not be written. Make it when the setup is finished: nas key sheet"
        fi
    elif [[ ! -f "$KEY_SHEET" ]]; then
        log "No encrypted recovery sheet yet: nas key sheet makes it (it asks for the backup's passphrase)."
    fi
    if plain_copy_goes "$KEY_BACKUP_PLAIN"; then
        rm -f "$KEY_BACKUP_PLAIN"
        log "Removed the unencrypted backup ${KEY_BACKUP_PLAIN} (the encrypted one replaces it)."
    fi
    if plain_copy_goes "$KEY_SHEET_PLAIN"; then
        rm -f "$KEY_SHEET_PLAIN"
        log "Removed the plain-text recovery sheet ${KEY_SHEET_PLAIN} (the NAS keeps the sheet only encrypted)."
    fi
    NAS_PASSPHRASE=""
    if (( HAVE_CONF == 1 )); then
        for ds in "${DS_NAMES[@]}"; do
            if [[ "$(zfs get -H -o value mounted "${POOL}/${ds}" 2>/dev/null || true)" != "yes" ]]; then
                # (The master script runs --refresh next, and then checks every folder.)
                log "Dataset ${POOL}/${ds} (in nas.conf) is not mounted (does it exist? 02 --refresh creates it)."
            fi
        done
    fi
    nas_task "Setting up unlocking at every start"
    install_boot_units
    # Without nas.conf, RESERVE_GB is not known yet; and a pool that stores a
    # configuration of its own can say RESERVE_GB="0" where this installation's
    # nas.conf still holds the default. A reserve made here could contradict
    # the configuration that is used in the end: 02 --refresh makes it then
    # (the master script runs it after every import).
    if (( HAVE_CONF == 1 )) && [[ ! -f "${MOUNT}/.nas-setup/nas.conf" ]]; then
        ensure_reserve
    else
        log "Emergency reserve: left to 02 --refresh (the master script runs it with the configuration that is used in the end)."
    fi
    nas_talk end
    final_report
    stored="${MOUNT}/.nas-setup/nas.conf"
    cat <<IMPORT_EOF

$(nas_ok "[OK] Step 02 --import completed:") the existing pool '${POOL}' is imported and unlocked.
$( [[ -f "$stored" ]] && echo "The configuration stored on the pool is at ${stored}; the master script uses it." )
Reboot and verify the pool imports, unlocks and mounts by itself. Then run
step 03: it recreates the users and groups with the numeric IDs recorded on
the pool (property nas-setup:ids), so the files keep their owners.
IMPORT_EOF
    exit 0
fi

# ================================== CREATE ====================================
# ------------------------- Disk selection / resolution ------------------------
# What is known about each free disk, by its name (/dev/sdb).
declare -A CAND_SIZE=() CAND_RM=() CAND_TRAN=() CAND_MODEL=() CAND_SERIAL=() CAND_CONTENT=() CAND_NOTE=()
USB_NOTE="  <- USB/removable (the Debian installation stick?)"

# disk_content DISK CONTENT (as nas_candidate_disks gives it): what is on DISK now, in
# words and with the names of its file systems: "vfat, ntfs (Backup 2019)".
disk_content() {
    local names
    if [[ -z "$2" || "$2" == "-" ]]; then printf 'nothing found'; return 0; fi
    names="$({ lsblk -nro FSTYPE,LABEL "$1" 2>/dev/null || true; } |
        awk '$1 != "zfs_member" && $2 != "" && !seen[$2]++ { printf "%s%s", (n++ ? ", " : ""), $2 }')"
    sed -E -e 's/zfs_member:([^,]*)/ZFS pool (\1)/g' -e 's/zfs_member/ZFS pool/g' -e 's/crypto_LUKS/encrypted (LUKS)/g' \
        -e 's/linux_raid_member/software RAID/g' -e 's/LVM2_member/LVM/g' -e 's/,([^ ])/, \1/g' \
        <<<"${2}${names:+ (${names//\\x20/ })}"
}

# COMMAND with all these NAMES, in lines that fit into the window and can be copied one by one.
command_lines() {
    [[ -z "${2// }" ]] || awk -v cmd="$1" '{
        line = cmd
        for (i = 1; i <= NF; i++) {
            if (line != cmd && length(line " " $i) > 70) { print line; line = cmd }
            line = line " " $i
        }
        print line }' <<<"$2"
}

# The commands that stop the old RAID, LVM or LUKS volumes on these disks: what lies on top
# first (a volume in use cannot be removed), and the RAIDs last. lsblk lists a volume on two
# others below each of them: its last mention counts. (Type "md": the container of a RAID that
# the mainboard made, after its arrays; or a RAID that did not start.)
release_commands() {
    local name type vols=" " raids=" "
    while IFS=' ' read -r name type; do
        case "$name" in
        /dev/mapper/*) name="${name#/dev/mapper/}"; vols=" ${name}${vols/" ${name} "/ }" ;;
        /dev/md*)
            case "$type" in
            part) ;;
            md) raids="${raids/" ${name} "/ }${name} " ;;
            *) raids=" ${name}${raids/" ${name} "/ }" ;;
            esac ;;
        esac
    done < <(lsblk -nrpo NAME,TYPE "$@" 2>/dev/null || true)
    command_lines "dmsetup remove" "$vols"
    command_lines "mdadm --stop" "$raids"
}

# Every whole disk without a mounted filesystem (so never the OS disk): CAND_LIST and
# CAND_..., n disks (n_fixed: without USB disks, for the suggested layout). The others:
# NOT_LISTED says why a disk is missing in the list, BUSY_LIST names all that are in use,
# HELD_LIST those with an old RAID, LVM or LUKS volume that runs, and RELEASE what stops it.
scan_disks() {
    local c_dev c_size c_model c_serial c_tran c_rm c_content c_pools d mps held why row
    local -a held_disks=()
    CAND_SIZE=(); CAND_RM=(); CAND_TRAN=(); CAND_MODEL=(); CAND_SERIAL=(); CAND_CONTENT=(); CAND_NOTE=()
    CAND_LIST=""; NOT_LISTED=""; BUSY_LIST=""; HELD_LIST=""; RELEASE=""; n=0; n_fixed=0
    while IFS=$'\t' read -r c_dev c_size c_model c_serial c_tran c_rm c_content; do
        [[ -n "$c_dev" ]] || continue
        n=$((n + 1))
        CAND_LIST+="${CAND_LIST:+ }${c_dev}"
        CAND_SIZE["$c_dev"]="$c_size"; CAND_RM["$c_dev"]="$c_rm"; CAND_TRAN["$c_dev"]="$c_tran"
        CAND_MODEL["$c_dev"]="$c_model"; CAND_SERIAL["$c_dev"]="$c_serial"
        CAND_CONTENT["$c_dev"]="$(disk_content "$c_dev" "$c_content")"
        CAND_NOTE["$c_dev"]=""
        if [[ "$c_rm" == "1" || "$c_tran" == "usb" ]]; then
            CAND_NOTE["$c_dev"]="$USB_NOTE"
        else
            n_fixed=$((n_fixed + 1))
        fi
        c_pools="$(nas_disk_pools "$c_dev" | paste -sd ',' -)"
        if [[ -n "$c_pools" ]]; then CAND_NOTE["$c_dev"]+="  <- IN USE by the imported pool ${c_pools}"; fi
    done < <(nas_candidate_disks)
    while IFS= read -r d; do
        [[ -n "$d" ]] || continue
        mps="$(lsblk -nrpo MOUNTPOINTS "$d" 2>/dev/null || true)"
        mps="${mps//\\x0a/$'\n'}"   # (several mount points of one partition)
        held="$(nas_disk_holders "$d" | awk '{ sub(/^\/dev\/(mapper\/)?/, "", $1); if (!seen[$1]++) print $1 }' | paste -sd ' ' -)"
        if [[ -n "${mps//[[:space:]]/}" ]]; then
            why="in use: $(awk 'NF' <<<"$mps" | paste -sd ' ' -)"
            if awk '$1 == "/" { found = 1 } END { exit !found }' <<<"$mps"; then why="the disk with Debian"; fi
        elif [[ -n "$held" ]]; then
            why="used by ${held}"
            if (( ${#why} > 44 )); then why="${why:0:41}..."; fi
            held_disks+=("$d")
        else
            continue
        fi
        row="$(printf '  %-13s %-10s %.44s' "$d" "$(nas_hsize "$(lsblk -dnbo SIZE "$d" 2>/dev/null | awk 'NR == 1 { print $1 + 0 }')")" "$why")"
        BUSY_LIST+="${row}"$'\n'
        if [[ "$why" == "used by "* ]]; then HELD_LIST+="${row}"$'\n'; fi
        if [[ "$why" != "the disk with Debian" ]]; then NOT_LISTED+="$(printf '  Not in the list: %-13s %.44s' "$d" "$why")"$'\n'; fi
    done < <(lsblk -dnpo NAME,TYPE 2>/dev/null | awk '$2 == "disk" { print $1 }')
    if (( ${#held_disks[@]} > 0 )); then RELEASE="$(release_commands "${held_disks[@]}")"; fi
}

# disk_table long|short|brief MARK DISK [MARK DISK...]: for each DISK, with MARK in front,
# its name, size, model and serial number, and below what is on it now. short: one line
# for each, without the model, when a page would become too long (what does not fit into
# the line ends in "..."; the log has all of it). brief: also without the notes about USB
# disks (the caller names these disks).
disk_table() {
    local form="$1" mark dev size text note indent room=$(( 27 - ${#2} ))
    shift
    if [[ "$form" != "long" ]]; then
        printf '  %*s %-12s %-10s %-17s %s\n' "${#1}" "" "Disk" "Size" "Serial number" "On it now"
    fi
    while (( $# > 1 )); do
        mark="$1"; dev="$2"; shift 2
        size="$(nas_hsize "${CAND_SIZE[$dev]:-0}")"; text="${CAND_CONTENT[$dev]:-unknown}"; note="${CAND_NOTE[$dev]:-}"
        indent="$(printf '%*s' $(( ${#mark} + 3 )) '')"
        if [[ "$form" == "long" ]]; then
            printf '  %s %-12s %-10s %-20.20s %.17s\n' "$mark" "$dev" "$size" "${CAND_MODEL[$dev]:--}" "${CAND_SERIAL[$dev]:--}"
            fold -s -w $(( 72 - ${#indent} )) <<<"on it now: ${text}${note}" | sed "s/^/${indent}/"
        else
            if [[ "$form" == "brief" ]]; then note="${note#"$USB_NOTE"}"; fi
            if (( ${#text} > room )); then text="${text:0:room - 3}..."; fi
            printf '  %s %-12s %-10s %-17.17s %s\n' "$mark" "$dev" "$size" "${CAND_SERIAL[$dev]:--}" "$text"
            if [[ -n "$note" ]]; then printf '%s%s\n' "$indent" "${note#  }"; fi
        fi
    done
}
# The free disks with their numbers, as a list for the owner. (Who tests the setup reads
# them here: the number and the name stay at the start of a line.)
show_disks() {
    local rows i usb=""
    local -a disks=() args=()
    IFS=' ' read -r -a disks <<<"$CAND_LIST"
    for i in "${!disks[@]}"; do
        args+=("$(printf '%-3s' "$((i + 1)))")" "${disks[i]}")
        if [[ "${CAND_NOTE[${disks[i]}]:-}" == "$USB_NOTE"* ]]; then usb+="${usb:+, }$((i + 1))"; fi
    done
    rows="$(disk_table long "${args[@]}")"$'\n'"$NOT_LISTED"
    # (The pages have room for 10 lines of it, with their text and a refused answer. If one
    # line for each disk is too much as well, one line names all USB disks.)
    if [[ -n "$NAS_SCREEN" ]] && (( $(grep -c '' <<<"${rows%$'\n'}") > 10 )); then
        rows="$(disk_table short "${args[@]}")"$'\n'"$NOT_LISTED"
        if [[ -n "$usb" ]] && (( $(grep -c '' <<<"${rows%$'\n'}") > 10 )); then
            rows="$(disk_table brief "${args[@]}")"$'\n'"  USB/removable: ${usb} (the Debian installation stick?)"$'\n'"$NOT_LISTED"
        fi
    fi
    echo "Free disks (the disk with Debian and others in use are not shown):"
    printf '%s' "$rows"
}

# The disks, and with them the pool's name and how the disks work together. Without a
# free disk nothing can be chosen: wait until one is connected.
HELD_SEEN=""
while true; do
    scan_disks
    # The disks of an old NAS or computer: Debian starts the RAID or the volumes on them.
    if [[ -n "$RELEASE" && "$RELEASE" != "$HELD_SEEN" ]]; then
        HELD_SEEN="$RELEASE"
        nas_talk "Disks of another NAS or computer" nas_hl
        echo "An old RAID, or old LVM or LUKS volumes, run on these disks. As long as"
        echo "they run, the disks are not offered for your data:"
        echo
        printf '%s' "$HELD_LIST" | awk '{ row[NR] = $0 }
            END { for (i = 1; i <= NR; i++) if (NR <= 3 || i < 3) print row[i]; if (NR > 3) printf "  ... and %d more disks\n", NR - 2 }'
        echo
        echo "Do you still need what is on them? Then go on without them. To use them"
        echo "here (they are erased later, once you have typed DESTROY):"
        echo " 1. Type  stop  now (and  n  if the setup asks to go on)."
        echo " 2. Type as root:"
        sed 's/^/      /' <<<"$RELEASE"
        echo " 3. Start the setup again; it goes on here."
        echo
        IFS=$' \t\n' read -r -p "[?] Press Enter to go on without these disks (or type stop): " answer || nas_no_input
        NAS_UNREAD=""
        if [[ "${answer,,}" == "stop" ]]; then echo "Stopped; nothing was changed."; exit 3; fi   # 3 = declined
        nas_task "Looking for your data disks"
    fi
    if (( n == 0 )); then
        lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS 2>/dev/null || true
        nas_talk "No disk for your data was found" nas_hl
        echo "The setup needs at least one free disk for your data. It sees only:"
        echo
        printf '%s' "${BUSY_LIST:-  (no disk at all)$'\n'}"
        echo
        echo "Is a disk missing here? Then this computer does not see it:"
        echo " 1. Type  stop  (and  n  if the setup asks to go on), then  poweroff ."
        echo " 2. When the NAS is off, check the power cable and the data cable of"
        echo "    every disk."
        echo " 3. Switch the NAS on and log in as root: the setup goes on here."
        echo "Did you connect a disk just now, while the NAS runs? Press Enter."
        echo
        IFS=$' \t\n' read -r -p "[?] Press Enter to look again (or type stop): " answer || nas_no_input
        NAS_UNREAD=""
        if [[ "${answer,,}" == "stop" ]]; then echo "Stopped; nothing was changed."; exit 3; fi   # 3 = declined
        nas_task "Looking for your data disks"
        continue
    fi
    # What was found, before it is asked how the disks work together: is one missing?
    nas_talk "Your data disks"
    show_disks
    if [[ -n "$NAS_SCREEN" ]]; then   # (nas_ask_pool begins a new page)
        echo
        echo "Is a disk missing here? Go on, type  stop  when you are asked which"
        echo "disks to use, switch the NAS off (poweroff) and check the disk's cables."
        echo
        echo "The disks for your data together form one storage. ZFS calls it a pool."
        echo "Next you give it a name, and choose how its disks work together."
        nas_enter
    fi
    nas_ask_pool "$n_fixed"
    MIN_DISKS="$(nas_layout_min_disks "$POOL_LAYOUT")"
    if (( n >= MIN_DISKS )); then break; fi
    nas_talk "Not enough disks" nas_hl
    echo "The layout ${POOL_LAYOUT} needs at least ${MIN_DISKS} disks. The setup sees only ${n}."
    if [[ -n "$NAS_SCREEN" ]]; then echo; show_disks; fi
    echo
    echo "Connect the missing disks now, or choose another layout next."
    nas_enter
    nas_task "Looking for your data disks"
done

# These answers are saved with the others in nas.conf. (Not to the copy on the pool,
# NAS_HOLD_POOL_COPY: a pool of this name that is mounted now is the one from
# before, and its copy holds the previous installation's answers - they must
# still be there when DESTROY is not typed below. The new pool gets its copy
# from the master script after this step, or with the next save.)
nas_task "Saving your answers"
NAS_HOLD_POOL_COPY=1
nas_conf_save ||
    die "Your answers could not be saved in nas.conf. Is the disk with Debian full ('df -h /' shows it)? Nothing was changed."
unset NAS_HOLD_POOL_COPY
nas_conf_require "$NAS_CONF_FILE"
POOL="$POOL_NAME"; MOUNT="$POOL_MOUNT"
set_key_paths
case "$POOL_LAYOUT" in
    mirror) LAYOUT_TEXT="mirror pairs (enter the disks in pair order: 1+2, 3+4, ...)" ;;
    raidz1) LAYOUT_TEXT="raidz1 (one group; any 1 disk may fail)" ;;
    raidz2) LAYOUT_TEXT="raidz2 (one group; any 2 disks may fail)" ;;
    raidz3) LAYOUT_TEXT="raidz3 (one group; any 3 disks may fail)" ;;
    single) LAYOUT_TEXT="single disk (NO redundancy: damaged data is detected, not repaired)" ;;
esac
log "Pool '${POOL}' at ${MOUNT}, layout: ${LAYOUT_TEXT}"

# check_disks: the answer INPUT_TOKENS, tested. The disks can be used: INPUT_DISKS and
# their persistent names in DRIVES. If not, REFUSED says why, and nothing was changed.
check_disks() {
    local tokens_out seen="|" input_disk clean_name dev_path real_path in_use held other_pool cand by_id_path shown
    local -a by_id_candidates=()
    REFUSED=""; INPUT_DISKS=(); DRIVES=()
    # The page may have waited for hours. A disk that was exchanged meanwhile, or that the
    # NAS found again, can have the name of another one now - and the page before DESTROY
    # must show the disks that are erased.
    shown="$(declare -p CAND_LIST CAND_SIZE CAND_SERIAL CAND_CONTENT)"
    scan_disks
    [[ -n "$CAND_LIST" ]] || die "The disks of the list are not free any more, and no other disk is. Nothing was changed. Check their cables, then try again."
    if [[ "$(declare -p CAND_LIST CAND_SIZE CAND_SERIAL CAND_CONTENT)" != "$shown" ]]; then
        REFUSED="The disks have changed since the list was made. This is the new list: please choose again."
        [[ -n "$NAS_SCREEN" ]] || show_disks
        return 0
    fi
    if [[ "${INPUT_TOKENS[*]}" == *[,\;+]* ]]; then
        REFUSED="Please put spaces between the numbers, for example: 1 2"
        return 0
    fi
    if ! tokens_out="$(nas_resolve_disk_tokens "$CAND_LIST" "${INPUT_TOKENS[@]}" 2>&1)"; then
        REFUSED="${tokens_out##*$'\n'}"
        return 0
    fi
    [[ -z "$tokens_out" ]] || mapfile -t INPUT_DISKS <<<"$tokens_out"

    if (( ${#INPUT_DISKS[@]} < MIN_DISKS )); then
        REFUSED="The layout ${POOL_LAYOUT} needs at least ${MIN_DISKS} disk(s); you typed ${#INPUT_DISKS[@]}."
        return 0
    fi
    if [[ "$POOL_LAYOUT" == "single" && ${#INPUT_DISKS[@]} -ne 1 ]]; then
        REFUSED="The layout 'single' takes exactly one disk (several disks without redundancy: one failure loses everything). For several disks choose mirror or raidz: type stop, and start this step again."
        return 0
    fi

    log "Resolving persistent /dev/disk/by-id paths..."
    for input_disk in "${INPUT_DISKS[@]}"; do
        clean_name="${input_disk#/dev/}"
        dev_path="/dev/${clean_name}"
        if [[ ! -b "$dev_path" ]]; then
            REFUSED="There is no disk '${input_disk}'. Type the numbers from the list with spaces between them, for example: 1 2"
            return 0
        fi

        real_path="$(readlink -f "$dev_path")"
        if [[ "$seen" == *"|${real_path}|"* ]]; then
            REFUSED="The disk '$dev_path' was named more than once."
            return 0
        fi
        seen+="${real_path}|"

        # BEGIN inuse-check
        # Refuse a disk (or any of its partitions) that is mounted or used as swap.
        # This protects the OS disk from being wiped by a mistyped name. The output
        # is captured first (no pipe) so pipefail/SIGPIPE can never hide a match.
        if ! in_use="$(lsblk -nrpo MOUNTPOINTS "$dev_path" 2>&1)"; then
            REFUSED="Cannot inspect '$dev_path' with lsblk: $in_use"
            return 0
        fi
        if [[ -n "${in_use//[[:space:]]/}" ]]; then
            REFUSED="'$dev_path' (or one of its partitions) is in use now - perhaps it is the disk Debian runs on. It is not touched. Choose a disk from the list."
            return 0
        fi
        # Nor a disk that carries an open LUKS volume, LVM or RAID, nor one of
        # another imported pool: the wipe below would destroy its partition table
        # before zpool create refused it. (A pool of the name being created is
        # destroyed further down, after a confirmation of its own.)
        held="$(nas_disk_holders "$dev_path" | paste -sd ',' -)"
        if [[ -n "$held" ]]; then
            REFUSED="'$dev_path' is in use: ${held} runs on it (an old RAID, or LVM or LUKS volumes). Choose another disk, or type stop and start this step again: it says how to stop them."
            return 0
        fi
        while IFS= read -r other_pool; do
            if [[ -n "$other_pool" && "$other_pool" != "$POOL" ]]; then
                REFUSED="'$dev_path' belongs to the imported ZFS pool '${other_pool}'. To reuse its disks, save what you need and export it first: zpool export ${other_pool}"
                return 0
            fi
        done < <(nas_disk_pools "$dev_path")
        # END inuse-check

        # Prefer model+serial names (ata-, nvme-<model>_<serial>) over wwn-/eui.
        # aliases; sorted in the C locale so the choice is deterministic. Never fall
        # back to unstable /dev/sdX names.
        mapfile -t by_id_candidates < <(find -L /dev/disk/by-id -maxdepth 1 -type b -samefile "$dev_path" \
            ! -name '*-part*' -print 2>/dev/null | LC_ALL=C sort)
        by_id_path=""
        for cand in "${by_id_candidates[@]}"; do
            case "${cand##*/}" in wwn-*|nvme-eui.*|nvme-nvme.*|scsi-3*) continue ;; esac
            by_id_path="$cand"; break
        done
        by_id_path="${by_id_path:-${by_id_candidates[0]:-}}"
        if [[ -z "$by_id_path" || ! -b "$by_id_path" ]]; then
            REFUSED="The disk '$dev_path' has no fixed name (nothing under /dev/disk/by-id), so the NAS could not find it again after a restart. It cannot be used. (In a virtual machine: give the disk a serial number.)"
            return 0
        fi
        DRIVES+=("$by_id_path")
        printf '  [OK] %s -> %s\n' "$dev_path" "$by_id_path"
    done
    if [[ "$POOL_LAYOUT" == "mirror" ]] && (( ${#DRIVES[@]} % 2 != 0 )); then
        REFUSED="You typed ${#DRIVES[@]} disks. Mirror pairs need an even number of disks."
    fi
    return 0
}

REFUSED=""
while true; do
    nas_talk "Which disks?"
    if [[ -n "$NAS_SCREEN" ]]; then show_disks; fi
    if [[ -z "$NAS_SCREEN" || -z "$REFUSED" ]]; then echo; fi   # (a refused answer needs the line)
    case "$POOL_LAYOUT" in
        mirror) echo "Type the numbers of the disks for your data, with spaces between them."
                echo "Two and two hold the same data: 1 2 = the first pair, 3 4 = the second." ;;
        single) echo "Type the number of the one disk for your data." ;;
        *)      echo "Type the numbers of the disks for your data, with spaces between them:"
                echo "at least ${MIN_DISKS} disks for ${POOL_LAYOUT}." ;;
    esac
    echo "(To stop, or to choose another layout: type  stop . Nothing is changed.)"
    if [[ -n "$REFUSED" ]]; then warn "$REFUSED"; fi
    IFS=$' \t\n' read -r -p "[?] Disks for the pool: " -a INPUT_TOKENS || nas_no_input
    NAS_UNREAD=""
    if [[ "${INPUT_TOKENS[0]:-}" == [Ss][Tt][Oo][Pp] ]]; then echo "Stopped; nothing was changed."; exit 3; fi   # 3 = declined
    nas_task "Checking the chosen disks"
    check_disks
    if [[ -z "$REFUSED" ]]; then break; fi
done

num_drives=${#DRIVES[@]}
VDEV_ARGS=()
case "$POOL_LAYOUT" in
    mirror)
        log "Planned mirror vdevs (selection order determines pairing):"
        for ((i=0; i<num_drives; i+=2)); do
            printf '  mirror: %s  <->  %s\n' "${DRIVES[i]}" "${DRIVES[i+1]}"
            VDEV_ARGS+=(mirror "${DRIVES[i]}" "${DRIVES[i+1]}")
        done ;;
    raidz1|raidz2|raidz3)
        log "Planned ${POOL_LAYOUT} vdev:"
        printf '  %s\n' "${DRIVES[@]}"
        VDEV_ARGS=("$POOL_LAYOUT" "${DRIVES[@]}") ;;
    single)
        log "Planned single-disk pool (no redundancy): ${DRIVES[0]}"
        VDEV_ARGS=("${DRIVES[0]}") ;;
esac

# What the chosen disks hold now, how much space the pool will have, and
# anything unusual: complete in the log, and on the page with the one question
# that destroys data.
chosen=(); size_args=(); sizes=(); usb_disks=(); usb_names=(); unusual=(); uneven=()
for ((i=0; i<num_drives; i++)); do
    d="/dev/${INPUT_DISKS[i]#/dev/}"; r="$(readlink -f "$d")"
    [[ -n "${CAND_SIZE[$r]:-}" ]] || scan_disks   # (connected after the list was made, and named)
    sz="${CAND_SIZE[$r]:-$(lsblk -dnbo SIZE "$r" 2>/dev/null | awk 'NR == 1')}"
    CAND_SIZE["$r"]="${sz:-0}"; CAND_NOTE["$r"]=""   # (a USB disk is named below)
    sizes+=("${sz:-0}"); size_args+=("${r}=${sz:-0}")
    if [[ "$POOL_LAYOUT" == "mirror" ]]; then chosen+=("pair $(( i / 2 + 1 )):" "$r"); else chosen+=("-" "$r"); fi
    if [[ "${CAND_RM[$r]:-0}" == "1" || "${CAND_TRAN[$r]:-}" == "usb" ]]; then
        usb_disks+=("${r} (${CAND_MODEL[$r]:--})"); usb_names+=("${r#/dev/}")
    fi
done
if [[ -n "$NAS_SCREEN" ]]; then   # (without the picture they are printed once, with the question)
    log "The chosen disks and what is on them now:"
    disk_table long "${chosen[@]}"
fi
if [[ "$POOL_LAYOUT" == "single" ]]; then
    unusual+=("Only one disk: if it breaks, everything on it is lost, and damaged data is found but not repaired. Two disks as a mirror protect against both.")
fi
if (( ${#usb_disks[@]} > 0 )); then
    w="If this is"
    (( ${#usb_disks[@]} == 1 )) || w="If one of them is"
    w+=" the stick you installed Debian from, do NOT type DESTROY. USB disks also tend to drop out under load: not recommended for your data."
    # (At most 3 lines of the page with the question: many disks without their models.)
    if (( $(nas_wrap "    " <<< "USB/removable: $(nas_join ', ' "${usb_disks[@]}"). ${w}" | grep -c '') <= 3 )); then
        unusual+=("USB/removable: $(nas_join ', ' "${usb_disks[@]}"). ${w}")
    else
        unusual+=("USB/removable: $(nas_join ', ' "${usb_names[@]}"). ${w}")
    fi
fi
# Different sizes: each pair is looked at for itself, and one text names them all (the
# page with the question must not become too long).
if [[ "$POOL_LAYOUT" == "mirror" ]]; then
    for ((i=0; i<num_drives; i+=2)); do
        w="$(nas_size_warnings "$POOL_LAYOUT" "${size_args[@]:i:2}")"
        if [[ -n "$w" ]]; then log "$w"; uneven+=("$(( i / 2 + 1 ))"); fi
    done
    if (( ${#uneven[@]} > 0 )); then
        unusual+=("The disks of pair $(nas_join ', ' "${uneven[@]}") differ in size: a pair holds only as much as its smaller disk.")
    fi
else
    w="$(nas_size_warnings "$POOL_LAYOUT" "${size_args[@]}")"
    if [[ -n "$w" ]]; then unusual+=("$w"); fi
fi
cap="$(nas_pool_capacity "$POOL_LAYOUT" "${sizes[@]}")"
log "Usable space of the new pool: about $(nas_hsize "$cap") (minus a few percent for ZFS and the ${RESERVE_GB} GiB reserve)."

# The passphrase for the key's backup, asked now so that nothing more is asked
# once the disks are wiped - and before the page with the chosen disks, so that
# they stand right above the question for DESTROY.
nas_talk "A passphrase for the key to your data"
echo "Everything on the disks is encrypted. The NAS opens it by itself at"
echo "every start, with a key that lies on the disk Debian runs on. If that"
echo "disk ever breaks, you need a copy of the key. The setup makes one now,"
echo "and locks it with a passphrase that you choose here."
echo
echo " - $(nas_hl "Write the passphrase down now"): in a password manager, or on paper."
echo " - Copies of the locked key can go anywhere (a USB stick, the cloud):"
echo "   they open only with the passphrase. Keep it apart from them."
echo " - The disk is broken, and you have no copy of the key or no longer know"
echo "   its passphrase? $(nas_hl "Then nobody can open your data again, not even you.")"
echo
echo "At least 12 characters: four or more random words are long and easy to"
echo "remember. Nothing is shown while you type: that is normal."
echo
nas_ask_passphrase

# The disks, everything that is unusual about them and the question: one page, on which
# nothing may be missing. 18 lines are left below the title in a window of 24 (tmux takes one).
space="New pool '${POOL}' (${POOL_LAYOUT}): about $(nas_hsize "$cap") for data."
(( ${#space} <= 72 )) || space="${space% for data.}."   # (one line, also with a long name)
lines=6
for w in "${unusual[@]}"; do lines=$(( lines + $(nas_wrap "    " <<< "$w" | grep -c '') )); done
table="$(disk_table long "${chosen[@]}")"
if (( lines + $(grep -c '' <<<"$table") > 18 )); then table="$(disk_table short "${chosen[@]}")"; fi
lines=$(( lines + $(grep -c '' <<<"$table") ))
if (( num_drives == 1 )); then nas_talk "This disk will be erased"; else nas_talk "These disks will be erased"; fi
printf '%s\n' "$table"
(( lines > 15 )) || echo
printf '%s\n' "$space"
for w in "${unusual[@]}"; do warn "$w"; done
(( lines > 15 )) || echo
if (( num_drives == 1 )); then
    these="THIS DISK"
    echo "Is anything on this disk that you still need? Or is it the wrong one?"
else
    these="THESE ${num_drives} DISKS"
    echo "Is anything on these disks that you still need? Or is one of them wrong?"
fi
echo "Then press Enter: nothing is changed, and you can choose again. Only the"
echo "word DESTROY, in capital letters, starts the work."
(( lines > 15 )) || echo
echo "$(nas_hl "!!! ALL DATA ON ${these} WILL BE PERMANENTLY DESTROYED !!!")"
IFS=$' \t\n' read -r -p "Type DESTROY to continue: " CONFIRM || nas_no_input
NAS_UNREAD=""
[[ "$CONFIRM" == "DESTROY" ]] || { echo "Aborted; nothing was changed."; exit 3; }   # 3 = declined

nas_task "Installing the storage software"
install_zfs_packages

# ------------------------------- Pool creation -------------------------------
# A pool of that name that is already imported may hold real data (e.g. this
# script was re-run by mistake). Require a second, explicit confirmation.
if zpool list -H "$POOL" >/dev/null 2>&1; then
    CONFIRM_WORD="DESTROY-${POOL^^}"
    nas_talk "This storage still exists"
    echo "$(nas_hl "WARNING: the pool '${POOL}' exists on this NAS and is open now.")"
    echo "If you go on, it is destroyed with everything stored on it - on all its"
    echo "disks, also on those that you did not choose."
    echo
    echo "You do not want that? Press Enter: nothing is changed."
    echo
    IFS=$' \t\n' read -r -p "Type ${CONFIRM_WORD} to confirm: " CONFIRM2 || nas_no_input
    NAS_UNREAD=""
    [[ "$CONFIRM2" == "$CONFIRM_WORD" ]] || { echo "Aborted; nothing was changed."; exit 3; }
else
    # The NAS still holds key files from before - the key or a key backup of
    # a pool of that name, or a recovery sheet (which carries no pool name) -
    # and no pool of that name is imported: the disks of the pool they belong
    # to, or one disk of a mirror, may be unplugged, switched off or kept
    # aside. What the connected disks show does not settle it: half of that
    # pool, or another pool of the same name, looks the same. The new pool's
    # key, backup and sheet replace those files, so the same second
    # confirmation is asked first.
    if [[ -e "$ZFS_KEYFILE" || -e "$KEY_BACKUP" || -e "$KEY_BACKUP_PLAIN" ||
          -e "$KEY_SHEET" || -e "$KEY_SHEET_PLAIN" ]]; then
        CONFIRM_WORD="DESTROY-${POOL^^}"
        nas_talk "Key files from before"
        echo "$(nas_hl "WARNING: this NAS holds key files of an earlier pool.")"
        echo "No pool named '${POOL}' is open now. The files are:"
        for key_file in "$ZFS_KEYFILE" "$KEY_BACKUP" "$KEY_BACKUP_PLAIN" "$KEY_SHEET" "$KEY_SHEET_PLAIN"; do
            if [[ -e "$key_file" ]]; then echo "    ${key_file}"; fi
        done
        echo "The new pool's key, backup and recovery sheet replace them. If the"
        echo "earlier pool, or one disk of it, still exists (unplugged, in a drawer),"
        echo "its data then opens only with a copy of its key backup that you keep"
        echo "outside this NAS."
        echo
        echo "To keep the files: press Enter (nothing is changed), and move them away"
        echo "first. (Another pool name keeps the key and its backups, but the"
        echo "recovery sheet is replaced for every name.)"
        echo
        IFS=$' \t\n' read -r -p "Type ${CONFIRM_WORD} to replace them: " CONFIRM2 || nas_no_input
        NAS_UNREAD=""
        [[ "$CONFIRM2" == "$CONFIRM_WORD" ]] || { echo "Aborted; nothing was changed."; exit 3; }
    fi
fi

nas_task "Erasing the chosen disks"
# (Confirmed with DESTROY-<POOL> above. If it cannot be destroyed, stop before
# its key and backups below are replaced.)
if zpool list -H "$POOL" >/dev/null 2>&1; then
    log "Destroying the imported pool '${POOL}'..."
    zpool destroy -f "$POOL" ||
        die "Could not destroy the imported pool '${POOL}' (still in use?). Nothing was changed: close what uses it, then run this step again, or choose another pool name."
fi
for drive in "${DRIVES[@]}"; do
    # The partitions first (LUKS headers, file systems, old ZFS labels), then
    # the disk's own signatures and its partition table. (wipefs before anything
    # else: with the first write to a partition, Debian starts an old RAID on it
    # again, unless nothing of that RAID is left there.)
    while IFS=' ' read -r part ptype; do
        [[ "$ptype" == "part" ]] || continue
        wipefs -a -f "$part" >/dev/null 2>&1 || true
        zpool labelclear -f "$part" 2>/dev/null || true
    done < <(lsblk -nrpo NAME,TYPE "$drive" 2>/dev/null || true)
    zpool labelclear -f "$drive" 2>/dev/null || true
    wipefs -a -f "$drive" ||
        die "The disk $(readlink -f "$drive") could not be erased: something uses it, or it is broken. The chosen disks may be erased partly, and no storage was created. Restart the NAS or choose other disks, then run this step again."
    sgdisk --zap-all "$drive" >/dev/null 2>&1 || true
done
udevadm settle ||
    die "The chosen disks are erased, but the NAS does not come to rest with them (udevadm settle), and no storage was created. Wait a minute or restart the NAS, then run this step again."

# A pool of the same name that is still on other disks (exported, or disks that
# were not chosen) would lose its key and its backups below: stop instead. Its
# key stays; only the chosen disks are wiped, as DESTROY confirmed.
SAME_NAME="$(zpool import -d /dev/disk/by-id 2>/dev/null || true)"
if awk -v p="$POOL" '$1 == "pool:" && $2 == p { found = 1 } END { exit !found }' <<<"$SAME_NAME"; then
    die "Other disks hold a pool named '${POOL}' too (it is not open now); its key ${ZFS_KEYFILE} and the key's backups are kept. The disks you chose are erased already, without a new storage. Run this step again and give the new pool another name - or, to use the existing pool, start the setup (bash ${SCRIPT_DIR}/00-install-all.sh) and type IMPORT."
fi

nas_task "Creating the key and its backup"
# What every message of a failure from here on says. (The next try finds the
# key files of this one and asks about them: DESTROY-<POOL>.)
erased="The chosen disks are erased already, and there is no storage yet: run this step again. (It then asks about key files from before: those made just now open nothing.)"
no_room="is the disk with Debian full? 'df -h /' shows it"
install -d -m 0700 "$ZFS_KEY_DIR"
rm -f "$ZFS_KEYFILE"
(umask 0377; dd if=/dev/urandom of="$ZFS_KEYFILE" bs=32 count=1 status=none) ||
    die "The new key could not be written to ${ZFS_KEYFILE} (${no_room}). ${erased}"
chmod 0400 "$ZFS_KEYFILE"
[[ "$(stat -c %s "$ZFS_KEYFILE" 2>/dev/null)" == "32" ]] ||
    die "The new key file ${ZFS_KEYFILE} is not 32 bytes long (${no_room}). ${erased}"

# The backup and the recovery sheet: encrypted with the passphrase and checked
# (decrypted again, they must give exactly the key). Those of an earlier key go.
install -d -m 0700 "$KEY_BACKUP_DIR"
rm -f "$KEY_BACKUP" "$KEY_BACKUP_PLAIN" "$KEY_SHEET" "$KEY_SHEET_PLAIN"
nas_key_encrypt "$ZFS_KEYFILE" "$KEY_BACKUP" ||
    die "The backup of the key could not be written to ${KEY_BACKUP} (${no_room}). ${erased}"
# The recovery sheet (the key as text and the way back), encrypted with the
# same passphrase.
nas_key_write_sheet "$POOL" "$ZFS_KEYFILE" "$KEY_SHEET" ||
    warn "The recovery sheet of your key (the key as text, ${KEY_SHEET}) could not be written. The backup of the key is fine. Make the sheet when the setup is finished: nas key sheet"
NAS_PASSPHRASE=""
sync   # (a power cut must not leave a storage whose key was never written to the disk)

nas_task "Creating the encrypted storage"
log "Creating natively encrypted ZFS pool '${POOL}' (${POOL_LAYOUT})..."
zpool create -f \
    -o ashift=12 \
    -o autotrim=on \
    -o autoexpand=on \
    -o cachefile=/etc/zfs/zpool.cache \
    -O encryption=aes-256-gcm \
    -O keyformat=raw \
    -O keylocation="file://${ZFS_KEYFILE}" \
    -O compression=lz4 \
    -O atime=off \
    -O xattr=sa \
    -O acltype=posixacl \
    -O dnodesize=auto \
    -O normalization=formD \
    -O mountpoint="${MOUNT}" \
    "$POOL" \
    "${VDEV_ARGS[@]}" ||
    die "The storage could not be created (zpool create). ${erased}"

# The pool must be what was asked for: encrypted with the key file (where
# the boot unit looks for it) and unlocked; the key file opens it (a dry run
# that changes nothing). The encrypted backup holds exactly this key (checked
# when it was written).
IFS=$' \t\n' read -r enc_now fmt_now loc_now key_now < <(zfs get -H -o value encryption,keyformat,keylocation,keystatus "$POOL" | paste -sd ' ' -)
[[ "$enc_now $fmt_now $loc_now $key_now" == "aes-256-gcm raw file://${ZFS_KEYFILE} available" ]] ||
    die "The new pool is not encrypted as intended (encryption ${enc_now}, keyformat ${fmt_now}, keylocation ${loc_now}, key ${key_now}). Do not store anything on it: run this step again."
zfs load-key -n -L "file://${ZFS_KEYFILE}" "$POOL" >/dev/null 2>&1 ||
    die "The key file ${ZFS_KEYFILE} does not open the new pool. Do not store anything on it: run this step again."
log "Encryption checked: aes-256-gcm with the 32-byte key; the encrypted backup holds exactly this key."

# Record sizes follow each dataset's type in nas.conf (1M is a maximum record
# size, not a fixed allocation for every file).
log "Creating datasets from nas.conf..."
ensure_datasets

nas_task "Setting up unlocking at every start"
install_boot_units
ensure_reserve

nas_talk end
echo
nas_ok "[OK] Step 02 completed."; echo
final_report

echo
echo "$(nas_hl "IMPORTANT: copy the key's backup and its recovery sheet OFF the NAS:")"
echo "    ${KEY_BACKUP}"
echo "    ${KEY_SHEET}"
echo "Both are encrypted with your passphrase: a USB stick or the cloud is fine;"
echo "keep the passphrase apart from them. Does a copy open with it? nas key test FILE"
echo "To print the sheet: nas key sheet (a plain copy, deleted once copied)."
echo "Reboot and verify the pool imports, unlocks and mounts before running Step 03."
