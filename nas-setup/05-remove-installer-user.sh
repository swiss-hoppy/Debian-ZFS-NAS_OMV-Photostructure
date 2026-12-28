#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Step 05: Remove the account created by the Debian installer (default 'debian').
# Run as root on Debian 13 / OMV 8 after Steps 01-04, logged in directly as
# root (console, or SSH as root) - not through 'su' from that account. (2026-12_10)
# If Debian was installed without such an account (root only), there is
# nothing to do.
#
# Safety checks before anything is removed:
#   * the account is not one of the NAS users in nas.conf;
#   * root has a usable password (otherwise you could lock yourself out);
#   * the account has no running processes (no open sessions): else the step names
#     them, waits until you have closed them and looks again;
#   * nothing in the app data and no container still uses its UID (step 03
#     moves PhotoStructure to the 'photostructure' service account; older
#     files that nas-apps moved to .nas-apps/old do not count);
#   * the setup scripts are not stored in its home directory.
# Its home directory is archived to /root (ARCHIVE_DIR=...) before deletion,
# without caches (.cache, .vscode-server, .npm ...); the step stops first,
# having changed nothing, if there is not enough room for the archive. The
# question for REMOVE says so when no login over SSH would be left afterwards.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------
set -Eeuo pipefail
IFS=$'\n\t'
case "${1:-}" in
    "") ;;
    -h|--help) awk 'NR > 2 && /^# ---/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "Unknown option '$1': this step takes none (see --help)." >&2; exit 2 ;;
esac

OLD_USER="${OLD_USER:-debian}"

# Messages: progress, a problem that does not stop the step, stop with an error.
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

[[ -n "${NAS_SCREEN:-}" ]] || printf '%s\n' \
  '=================================================================' \
  ' Step 5: Remove the Debian installer account                     ' \
  '================================================================='

[[ "$EUID" -eq 0 ]] || die "Run this script as root."
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
[[ -t 0 ]] || die "Run this script interactively (it asks for confirmation)."

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -r "${SCRIPT_DIR}/nas-conf.sh" ]] || die "nas-conf.sh is missing next to this script."
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"
nas_task "Checking the installer account"
nas_conf_require
PROTECTED_USERS=("root" "admin" "photostructure" "${NAS_USERS[@]}")
APPS_ROOT=""
[[ "$DOCKER" == "yes" ]] && APPS_ROOT="${POOL_MOUNT}/${APPS_DATASET}"

# keep_account [HINT]: the owner declined, the account stays.
keep_account() {
    echo
    printf '%s\n' "The account \"${OLD_USER}\" stays; nothing was changed." "$@"
    exit 3   # 3 = declined
}

if ! getent passwd "$OLD_USER" >/dev/null 2>&1; then
    nas_talk end
    log "There is no account \"${OLD_USER}\" any more: nothing to do."
    exit 0
fi
for p in "${PROTECTED_USERS[@]}"; do
    [[ "$OLD_USER" != "$p" ]] ||
        die "Refusing to remove protected account '${OLD_USER}' (root, admin or a NAS user in nas.conf)."
done

OLD_UID="$(id -u "$OLD_USER")"
OLD_HOME="$(getent passwd "$OLD_USER" | cut -d: -f6)"
(( OLD_UID >= 1000 )) || die "'${OLD_USER}' (uid ${OLD_UID}) is a system account, not the installer user."

# --- 1. Keep a way to administer the machine ---
root_pw="$(passwd -S root 2>/dev/null | awk '{print $2}')" || root_pw=""   # (its own exit code 3 must not pass for "declined")
[[ "$root_pw" == "P" ]] || \
    die "root has no usable password (passwd -S root says: ${root_pw:-nothing}). Without one, removing \"${OLD_USER}\" could lock you out. Nothing was changed. Set a password for root with this command, then try again: passwd root"

root_ssh="$(sshd -T 2>/dev/null | awk '$1 == "permitrootlogin" { print $2 }' || true)"
ssh_members="$(getent group _ssh 2>/dev/null | cut -d: -f4 | tr ',' ' ' || true)"
ssh_members="${ssh_members//$OLD_USER/}"
no_ssh=""   # (a warning that belongs to the question: printed there)
if [[ "$root_ssh" == "no" && -z "${ssh_members// /}" ]]; then no_ssh=yes; fi

# --- 2. No open sessions or processes ---
# (Only the owner can close them: the step waits for that and looks again. After
# the last logout Debian keeps the account's own services for 10 seconds.)
again=""
while pgrep -u "$OLD_UID" >/dev/null 2>&1; do
    nas_talk "The account \"${OLD_USER}\" is in use"
    echo "These programs of \"${OLD_USER}\" still run (at $(date '+%T')):"
    echo
    ps -o pid=,cmd= -u "$OLD_UID" 2>/dev/null |
        awk 'NR <= 5 { print "  " substr($0, 1, 68) } END { if (NR > 5) print "  ... and " NR - 5 " more" }' || true
    cat <<EOF

Close the other windows in which you are logged in as ${OLD_USER}. Wait ten
seconds, then press Enter to look again.

Type stop if you started this setup from that account (with "su"), or if
something stays in the list. Then log out everywhere (or restart the NAS:
reboot) and log in as root itself: the setup goes on from here.

EOF
    nas_ask again "Press Enter to look again (or type stop)"
    if [[ "${again,,}" == "stop" ]]; then keep_account; fi
    nas_task "Checking the installer account"
done

# --- 3. Nothing still depends on its UID ---
# (Without .nas-apps/old: older files that nas-apps, the tool for Docker apps,
# moved out of the way. They keep their numbers, often 1000, which a fresh Debian
# gives to this account; no app uses them, and only root can open that folder.)
if [[ -n "$APPS_ROOT" && -d "$APPS_ROOT" ]]; then
    owned="$(find "$APPS_ROOT" -xdev -path "${APPS_ROOT}/.nas-apps/old" -prune -o \
        -uid "$OLD_UID" -print -quit 2>/dev/null || true)"
    [[ -z "$owned" ]] || \
        die "Files in ${APPS_ROOT} are still owned by '${OLD_USER}' (e.g. ${owned}). Without that account, their app could lose access to them. Nothing was changed. Run step 3 again, it gives PhotoStructure an account of its own: bash ${SCRIPT_DIR}/00-install-all.sh --rerun 03"
fi
if command -v docker >/dev/null 2>&1; then
    while IFS= read -r cid; do
        [[ -n "$cid" ]] || continue
        # ("|| true": grep -q stops reading at its match; docker, cut off, would
        # otherwise fail the whole test under pipefail, and the match would be lost.)
        if { docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cid" 2>/dev/null || true; } | \
                grep -Eq "^(PUID|PGID)=${OLD_UID}\$"; then
            die "Container $(docker inspect -f '{{.Name}}' "$cid") still runs with PUID/PGID ${OLD_UID}. Set the new values in Services > Compose > Files (Edit, Save, apply, Up) first."
        fi
    done < <(docker ps -aq 2>/dev/null || true)
fi

# --- 4. The setup scripts must not live in the home being deleted ---
if [[ -n "$OLD_HOME" && "$OLD_HOME" != "/" && "$SCRIPT_DIR/" == "$OLD_HOME/"* ]]; then
    die "These scripts are stored in ${OLD_HOME}. Move them first, e.g.: mv '${SCRIPT_DIR}' /root/nas-setup"
fi

# --- 5. Room for the archive of the home directory ---
# Caches are left out: they come back by themselves, and VS Code's server alone
# can take more than 1 GB. The home's size (uncompressed, so at most what the
# archive needs) is checked against the free space, with 1 GiB to spare -
# before anything is asked or changed.
ARCHIVE_DIR="${ARCHIVE_DIR:-/root}"
ARCHIVE_SKIP=(.cache .vscode-server .vscode-server-insiders .cursor-server .npm)
archive=""
excl=(); skipped=()
if [[ -d "$OLD_HOME" && "$OLD_HOME" == /home/* ]]; then
    [[ -d "$ARCHIVE_DIR" ]] || die "ARCHIVE_DIR '${ARCHIVE_DIR}' is not a folder."
    for x in "${ARCHIVE_SKIP[@]}"; do
        excl+=("--exclude=${x}")
        if [[ -e "${OLD_HOME}/${x}" ]]; then skipped+=("$x"); fi
    done
    need_kb="$(du -sxk "${excl[@]}" "$OLD_HOME" 2>/dev/null | awk 'NR == 1 { print $1 }')" || need_kb=""
    free_kb="$(df -Pk "$ARCHIVE_DIR" 2>/dev/null | awk 'NR == 2 { print $4 }')" || free_kb=""
    [[ "$need_kb" =~ ^[0-9]+$ && "$free_kb" =~ ^[0-9]+$ ]] ||
        die "Cannot measure ${OLD_HOME} or the free space in ${ARCHIVE_DIR}. Nothing was changed."
    if (( need_kb + 1048576 > free_kb )); then
        die "Not enough room in ${ARCHIVE_DIR} for the archive of ${OLD_HOME}: up to $(( (need_kb + 1023) / 1024 )) MiB plus 1 GiB to spare are needed, $(( free_kb / 1024 )) MiB are free. Nothing was changed. Make room, or choose a folder with room for it, for example on the pool: ARCHIVE_DIR=${POOL_MOUNT} bash ${SCRIPT_DIR}/00-install-all.sh"
    fi
    archive="${ARCHIVE_DIR%/}/${OLD_USER}-home-$(date '+%Y%m%d-%H%M%S').tar.gz"
fi

# --- Confirmation ---
nas_talk "Remove the installer account"
cat <<EOF
The account "${OLD_USER}" was only needed to install Debian. From now on you log
in as root; the users of the NAS have accounts of their own.

About to remove account '${OLD_USER}' (uid ${OLD_UID}), its group and its home
folder${OLD_HOME:+ ${OLD_HOME}}.
EOF
if [[ -n "$archive" ]]; then
    echo "The files in it are saved first, in this archive:"
    echo "  ${archive}"
    if (( ${#skipped[@]} > 0 )); then
        echo "  (without the caches: $(IFS=' '; echo "${skipped[*]}"))"
    fi
elif [[ -d "$OLD_HOME" ]]; then
    nas_hl "The files in it are NOT saved. Copy what you need from it first."
    echo
fi
if [[ -n "$no_ssh" ]]; then
    echo
    nas_hl "ATTENTION: root may not log in over SSH on this NAS, and no other
account may either (group _ssh). After this step you can work on the NAS
only at its own screen and keyboard. To allow it first: web page of the
NAS > Services > SSH > Permit root login."
    echo
fi
echo
IFS=$' \t\n' read -r -p "[?] Type REMOVE to continue: " CONFIRM || true
NAS_UNREAD=""
[[ "${CONFIRM:-}" == "REMOVE" ]] || keep_account "(Only REMOVE in capital letters removes it.)"

# --- Archive the home directory ---
if [[ -n "$archive" ]]; then
    nas_task "Saving the files of the account"
    (umask 077; tar -C / "${excl[@]}" -czf "$archive" "${OLD_HOME#/}") ||
        die "The files of \"${OLD_USER}\" could not be saved completely in ${archive} (is the disk full? df -h shows it). The account and its files are still there."
    log "Archived ${OLD_HOME} to ${archive}"
fi

# --- Remove: through OMV first (keeps its user database clean), then fallback ---
nas_task "Removing the installer account"
crontab -r -u "$OLD_USER" >/dev/null 2>&1 || true
if command -v omv-rpc >/dev/null 2>&1 && \
   omv-rpc -u admin UserMgmt deleteUser "{\"name\":\"${OLD_USER}\"}" >/dev/null 2>&1; then
    log "Removed '${OLD_USER}' through OMV user management."
fi
if getent passwd "$OLD_USER" >/dev/null 2>&1; then
    userdel "$OLD_USER" ||
        die "The account \"${OLD_USER}\" could not be removed (userdel).${archive:+ Its files are saved in ${archive}.}"
    log "Removed '${OLD_USER}' with userdel."
fi
if getent group "$OLD_USER" >/dev/null 2>&1 && [[ -z "$(getent group "$OLD_USER" | cut -d: -f4)" ]]; then
    groupdel "$OLD_USER" 2>/dev/null || log "WARNING: Could not remove group '${OLD_USER}' (an empty group does no harm)."
fi
if [[ -d "$OLD_HOME" && "$OLD_HOME" == /home/* ]]; then
    rm -rf --one-file-system "$OLD_HOME"
fi
rm -f "/var/mail/${OLD_USER}" "/var/spool/mail/${OLD_USER}"

getent passwd "$OLD_USER" >/dev/null 2>&1 &&
    die "The account \"${OLD_USER}\" is still there after its removal (getent passwd ${OLD_USER} shows it).${archive:+ Its files are saved in ${archive}.}"
nas_talk end
echo "$(nas_ok "[OK] Step 05 completed: '${OLD_USER}' removed.") Log in as root from now on"
echo "     (console, or SSH as root if allowed in Services > SSH)."
[[ -z "$archive" ]] || echo "     Its files are saved in ${archive}."
