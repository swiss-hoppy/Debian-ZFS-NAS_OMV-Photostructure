#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Step 03: Users, shared folders (ZFS datasets) with their SMB shares and
# access, Docker and PhotoStructure (2026-12_14). Run as root on Debian 13 / OMV 8
# after Steps 01 and 02. Safe to repeat at any time (also while containers are
# running).
#
# It asks first; the answers are saved in nas.conf (passwords never are):
#   * Users: name and password, then "Add another user?". Users of nas.conf who
#     have no account yet (Debian was installed again, or a run stopped in
#     between) need a password again. A password stays in memory only until the
#     account exists, moments later.
#   * Shared folders: a suggestion built from the users (a private folder for
#     each, Media, Photos, Music, Downloads) to keep, change or remove, or your
#     own; for each: its name, what it will hold (sets the recommended ZFS
#     recordsize, which you can change), whether it is shared on the network
#     (SMB), and who may open it (all users, one user, selected users).
#   * Apps: Docker with OMV's Compose plugin; PhotoStructure.
#   When it runs again it shows what exists and offers to add users and
#   folders; the questions never change or remove what exists.
#
# Then it:
#   * Creates the datasets that do not exist yet (with their recordsize), runs
#     OMV's ZFS discovery and verifies every dataset is registered.
#   * Creates the new users through OMV's user management (UserMgmt RPC), as
#     the web UI does: they log in to the shared folders, and in the web UI
#     they only see their own profile. Existing users are never modified (only
#     their group memberships, see below).
#   * Creates/verifies OMV Shared Folders (ShareMgmt RPC) and SMB shares (SMB RPC).
#     A folder nas.conf does not share (smb=no) has its SMB share switched off
#     (not deleted: smb=yes brings it back with its settings); Samba's own view
#     (testparm) is checked afterwards.
#   * Makes Docker and Samba wait for the pool: they do not start when the
#     datasets are not mounted (otherwise they would write to the OS disk).
#   * Access per dataset (nas.conf "access"), enforced by owner, group and mode
#     of the dataset root - never recursively (extra entries for named users
#     or groups in the root's own ACL are removed):
#       all          root:sambashare 2775   every NAS user is in sambashare
#       private:U    U:U-private     2770   only U is in U-private
#       users:A,B    root:share-<ds> 2770   only A and B are in share-<ds>
#       none         root:root       0755   (e.g. app data; not shared)
#     Members of these groups that nas.conf no longer lists are removed from them.
#     The access is tested at the end as each real user (read, write and open
#     one by one: a user without access may do none of them).
#   * Keeps numeric user/group IDs stable: they are recorded on the pool (ZFS
#     property nas-setup:ids) and re-used when users and groups have to be
#     created again after an OS reinstall, so files keep their owners.
#   * DOCKER=yes: enables the Docker repository (omv-extras), installs the
#     Compose plugin and Docker, and selects APPS_DATASET as "Compose Files".
#   * PHOTOSTRUCTURE=yes: runs PhotoStructure as the system account
#     'photostructure' (no login, no home), reading PHOTOS_DATASET read-only;
#     adds its Compose file to the OMV Compose plugin and starts it, without a
#     sign-in (PS_AUTH_MODE: its page opens at once). After an OS reinstall its
#     existing project and library on the pool are adopted. Only its own project
#     is ever started (photostructure-compose), and only when nobody but root can
#     change its files. If its image cannot be downloaded, it asks: try again, or
#     go on without it (a later run starts it).
#   * Says what is new, and who may open which folder.
#
# Every automated web UI step falls back to exact manual instructions if this
# OMV/plugin version refuses it.
# The only thing to set before running: the host timezone (System > Date & Time).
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

# --------------------------------- Helpers ------------------------------------
# Messages: progress, a problem that does not stop the step, stop with an error.
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }
# Stop if a command this step needs is not installed.
need_cmd() {
    command -v "$1" >/dev/null 2>&1 ||
        die "The program '$1' is missing. It belongs to Debian, OpenMediaVault or ZFS; steps 1 and 2 install them."
}

# What the owner reads in more than one place.
OMV_SILENT="OpenMediaVault does not answer. Restart the NAS, then start the setup again."
SAMBA_FAILED="OpenMediaVault could not set up the network shares (Samba); the log says why."

# Is the Debian package installed?
pkg_installed() {
    local st
    st="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)"
    [[ "$st" == *"install ok installed"* ]]
}

# Does USER have an account in Samba, which holds the password for the shared folders?
has_samba_account() { pdbedit -L -u "$1" 2>/dev/null | has_line "^${1}:"; }

# apply_for_now: nas_apply_pending between two parts of the work. What OMV cannot apply
# here is tried again at the end of the step: only there the owner has to know about it.
apply_for_now() { ( warn() { log "$*"; }; nas_apply_pending ) || true; }

# The password of USER could not be set. The account exists by then: the next run may
# not ask again.
password_failed() {
    die "The password of '$1' could not be set. Start the setup again, and set the password in the web page of the NAS (Users > Users, select '$1', Edit): the setup may not ask for it a second time."
}

# The address of the NAS in the home network, for the texts that name its web page.
own_address() {
    local ip
    ip="$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR == 1 { split($4, a, "/"); print a[1] }' || true)"
    printf '%s' "${ip:-<address of the NAS>}"
}

# name_list NAME...: the names on indented lines, side by side.
name_list() { nas_join ', ' "$@" | fold -s -w 64 | sed 's/^/    /'; }

# A copy of OMV's configuration database before this step changes it.
backup_omv_config() {
    local backup
    backup="/root/omv-config.xml.before-step3-$(date '+%Y%m%d-%H%M%S')"
    cp -a /etc/openmediavault/config.xml "$backup"
    chmod 0600 "$backup"
    log "Backed up OMV config.xml to $backup"
}

# ------------------------------- Preflight ------------------------------------
[[ "$EUID" -eq 0 ]] || die "Run this script as root."
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
export DEBIAN_FRONTEND=noninteractive

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for f in nas-lib.sh nas-conf.sh; do [[ -r "${SCRIPT_DIR}/${f}" ]] || die "The file ${f} is missing in ${SCRIPT_DIR}. Copy the complete package again."; done
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-lib.sh"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"
nas_task "Checking the NAS"
nas_conf_require
trap restore_internet EXIT

nas_release_require   # @release: Debian and OMV release (release-<id>.conf)

for cmd in dpkg-query jq python3 omv-rpc omv-confdbadm omv-salt zfs zpool mountpoint \
           getent id useradd usermod groupadd groupmod gpasswd chpasswd smbpasswd pdbedit \
           testparm apt-get apt-cache chown chmod find timedatectl runuser; do
    need_cmd "$cmd"
done

OMV_VERSION="$(dpkg-query -W -f='${Version}' openmediavault 2>/dev/null || true)"
[[ -n "$OMV_VERSION" ]] || die "OpenMediaVault is not installed; step 1 installs it."
nas_release_omv_ok "$OMV_VERSION" || die "$NAS_RELEASE_PROBLEM"   # @release
pkg_installed openmediavault-zfs || die "Required plugin 'openmediavault-zfs' is not installed (step 02 installs it)."
[[ -f /etc/openmediavault/config.xml ]] || die "The settings of OpenMediaVault are missing (/etc/openmediavault/config.xml): it is not installed completely. Look into the log of step 1."

zpool list -H "$POOL_NAME" >/dev/null 2>&1 || die "The pool '${POOL_NAME}' is not there. Are all its disks connected? Restart the NAS, then start the setup again."
[[ -d "$POOL_MOUNT" ]] || die "The pool '${POOL_NAME}' is not open at ${POOL_MOUNT}. Restart the NAS, then start the setup again."

# ================================ Questions ===================================
# Users (with their passwords), shared folders and apps: asked here and saved
# in nas.conf. Without a terminal nothing is asked; then nas.conf must already
# name the users and shared folders.

# ask_passwords REASON USER...: pages that say why (REASON), and a password for each
# USER, into NAS_NEW_PW. (Four on a page: with more, the reason would leave it.)
ask_passwords() {
    local reason="$1" u
    shift
    while (( $# > 0 )); do
        nas_talk "Passwords"
        printf '%s\n(At least 8 characters. Nothing is shown while you type.)\n\n' "$reason"
        for u in "${@:1:4}"; do
            nas_ask_password "$u"
            NAS_NEW_PW["$u"]="$NAS_PW"
            NAS_PW=""
        done
        shift $(( $# < 4 ? $# : 4 ))
    done
}
# Passwords are never stored: users of nas.conf who have no account here, or none in
# Samba, need one again. All of them are asked for now, before the work.
ask_missing_passwords() {
    local u
    local -a gone=() no_samba=()
    for u in "${NAS_USERS[@]}"; do
        [[ -z "${NAS_NEW_PW[$u]:-}" ]] || continue
        if ! id "$u" >/dev/null 2>&1; then
            gone+=("$u")
        elif ! has_samba_account "$u"; then
            no_samba+=("$u")
        fi
    done
    ask_passwords "These users are in your answers, but not on this system yet:
$(name_list "${gone[@]}")
(Debian was installed again, or the setup stopped in between.)
Passwords are never stored, so each of them needs one again: the one
used before, or a new one." "${gone[@]}"
    ask_passwords "These users have no password for the shared folders yet:
$(name_list "${no_samba[@]}")
Choose one for each. (The password for the web page stays as it is.)" "${no_samba[@]}"
}

if [[ -t 0 ]]; then
    nas_ask_users
    nas_ask_folders
    nas_ask_apps
    # (Saved before the passwords: if the connection ends there, the answers stay.)
    nas_task "Saving your answers"
    nas_conf_save || die "Your answers could not be saved in nas.conf; the log says why."
    nas_conf_require "$NAS_CONF_FILE"
    log "Answers saved in ${NAS_CONF_FILE}."
    ask_missing_passwords
elif (( ${#NAS_USERS[@]} == 0 || ${#DS_NAMES[@]} == 0 )); then
    die "Step 03 asks which users and shared folders to create: run it in a terminal."
fi

# Datasets that do not exist yet (new shared folders), with their recordsize.
nas_task "Creating the storage for the folders"
nas_ensure_datasets

# ------------------------------- Settings -------------------------------------
SMB_USERS=("${NAS_USERS[@]}")
DATASETS=("${DS_NAMES[@]}")
mapfile -t SMB_SHARES < <(nas_smb_shares)
mapfile -t ID_GROUPS < <(nas_managed_groups)

# PhotoStructure runs as this dedicated system account (created if missing when
# left at the default). Override PS_USER with another existing account, or set
# both PS_UID and PS_GID in the environment before running this script.
PS_USER="${PS_USER:-photostructure}"
PS_UID="${PS_UID:-}"
PS_GID="${PS_GID:-}"
# Name of the Compose project. The Compose plugin keeps its files in
# <Compose Files>/<name>/, so the name must differ from the app data folder.
PS_PROJECT="${PS_PROJECT:-photostructure-compose}"
APPS_ROOT=""; PHOTO_SOURCE=""; PHOTO_DATA=""
[[ "$DOCKER" == "yes" ]] && APPS_ROOT="${ZFS_ROOT}/${APPS_DATASET}"
if [[ "$PHOTOSTRUCTURE" == "yes" ]]; then
    PHOTO_SOURCE="${PHOTO_SOURCE_OVERRIDE:-${ZFS_ROOT}/${PHOTOS_DATASET}}"
    PHOTO_DATA="${APPS_ROOT}/photostructure"
fi
IMPORT_DIR="${IMPORT_DIR:-/root/photostructure-omv-import}"

# Numeric IDs of the users and groups are recorded on the pool and re-used.
# Format: u:NAME:UID/.../g:NAME:GID. NAS_IDS=ignore forgets the recorded IDs
# and records the current ones instead.
IDS_PROP="nas-setup:ids"
NAS_IDS="${NAS_IDS:-}"

# A NAS user name that already belongs to a system account cannot be used.
for u in "${SMB_USERS[@]}"; do
    uid="$(getent passwd "$u" | cut -d: -f3 || true)"
    if [[ -n "$uid" ]] && (( uid < 1000 )); then
        die "The user name '${u}' belongs to the system (number ${uid}). Choose another one in nas.conf (NAS_USERS), then start the setup again."
    fi
done

MISSING_USERS=()
for u in "${SMB_USERS[@]}"; do
    id "$u" >/dev/null 2>&1 || MISSING_USERS+=("$u")
done
if (( ${#MISSING_USERS[@]} > 0 )) && [[ ! -t 0 ]]; then
    die "Users to create ($(nas_join ' ' "${MISSING_USERS[@]}")) need their passwords typed in: run this script interactively."
fi

for ds in "${DATASETS[@]}"; do
    dataset="${ZFS_POOL}/${ds}"
    zfs list -H -o name "$dataset" >/dev/null 2>&1 || \
        die "The folder '${ds}' is not on the pool and could not be made; the log says why."
    mp="$(zfs get -H -o value mountpoint "$dataset")"
    [[ "$mp" == "${ZFS_ROOT}/${ds}" ]] ||
        die "The folder '${ds}' is open at '${mp}' instead of ${ZFS_ROOT}/${ds} (zfs get mountpoint ${dataset}). Put that back, then start the setup again."
    mountpoint -q "$mp" ||
        die "The folder '${ds}' is not open at ${mp}. Try: zfs mount ${dataset} - if it says that the folder is not empty, look what is in ${mp}."
done

# ---------------------------- PhotoStructure account --------------------------
PS_DATA_FOREIGN=""
# Its files cannot change hands while it runs: the owner has to stop it.
ps_must_stop() {
    die "PhotoStructure's own files must get another owner (${PS_USER}, ${PS_UID}:${PS_GID}), which is not possible while it runs. Stop it in the web page of the NAS: Services > Compose > Files, select it, Down. Then start the setup again."
}
if [[ "$PHOTOSTRUCTURE" == "yes" ]]; then
    if [[ -z "$PS_UID" || -z "$PS_GID" ]]; then
        if ! getent passwd "$PS_USER" >/dev/null 2>&1; then
            [[ "$PS_USER" == "photostructure" ]] || \
                die "PhotoStructure user '$PS_USER' does not exist. Use the default (photostructure), another existing account, or export both PS_UID and PS_GID."
            # OS reinstall with an existing pool: the app data still carries the
            # numbers of the previous 'photostructure' account, and so does the
            # Compose file kept on the pool (PUID/PGID). Re-create the account
            # with those numbers if they are free system IDs.
            ps_old_uid=""; ps_old_gid=""
            if mountpoint -q "$APPS_ROOT" 2>/dev/null && [[ -d "$PHOTO_DATA" ]]; then
                ps_old_uid="$(stat -c '%u' "$PHOTO_DATA" 2>/dev/null || true)"
                ps_old_gid="$(stat -c '%g' "$PHOTO_DATA" 2>/dev/null || true)"
            fi
            if [[ "$ps_old_uid" =~ ^[0-9]+$ && "$ps_old_gid" =~ ^[0-9]+$ ]] \
               && (( ps_old_uid >= 100 && ps_old_uid < 1000 && ps_old_gid >= 100 && ps_old_gid < 1000 )) \
               && [[ -z "$(getent passwd "$ps_old_uid" || true)" && -z "$(getent group "$ps_old_gid" || true)" ]] \
               && ! getent group photostructure >/dev/null 2>&1; then
                log "Creating system account 'photostructure' with the IDs of the existing app data (${ps_old_uid}:${ps_old_gid})..."
                groupadd --system --gid "$ps_old_gid" photostructure
                useradd --system --uid "$ps_old_uid" --gid photostructure --no-create-home --home-dir /nonexistent \
                    --shell /usr/sbin/nologin --comment "PhotoStructure container" photostructure
            elif getent group photostructure >/dev/null 2>&1; then
                # (its group is there already: a run that stopped between groupadd
                # and useradd; the app data's owner is corrected below)
                log "Creating system account 'photostructure' in its existing group..."
                useradd --system --gid photostructure --no-create-home --home-dir /nonexistent \
                    --shell /usr/sbin/nologin --comment "PhotoStructure container" photostructure
            else
                log "Creating system account 'photostructure' (no login, no home) for PhotoStructure..."
                useradd --system --user-group --no-create-home --home-dir /nonexistent \
                    --shell /usr/sbin/nologin --comment "PhotoStructure container" photostructure
            fi
        fi
        PS_UID="${PS_UID:-$(id -u "$PS_USER")}"
        PS_GID="${PS_GID:-$(id -g "$PS_USER")}"
    fi
    [[ "$PS_UID" =~ ^[0-9]+$ && "$PS_GID" =~ ^[0-9]+$ ]] || die "PS_UID and PS_GID must be numeric."
    (( PS_UID > 0 && PS_GID > 0 )) || die "PhotoStructure should run as a non-root user; choose non-zero PS_UID and PS_GID."
    [[ "$PS_PROJECT" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "PS_PROJECT may only contain a-z, 0-9, '-' and '_'."
    [[ -d "$PHOTO_SOURCE" ]] || die "The photo folder ${PHOTO_SOURCE} does not exist."

    # App data owned by a different account (e.g. an installer account used by
    # older versions) is moved to PS_UID:PS_GID below - not while it runs.
    if [[ -d "$PHOTO_DATA" ]]; then
        log "Checking who owns PhotoStructure's files..."
        PS_DATA_FOREIGN="$(find "$PHOTO_DATA" -xdev \( ! -uid "$PS_UID" -o ! -gid "$PS_GID" \) -print -quit 2>/dev/null || true)"
    fi
    if [[ -n "$PS_DATA_FOREIGN" ]] && command -v docker >/dev/null 2>&1 && \
       [[ -n "$(docker ps -q --filter label=com.docker.compose.service=photostructure 2>/dev/null || true)" ]]; then
        ps_must_stop
    fi
fi

# ---------------------- Numeric IDs recorded on the pool ----------------------
# Files on the pool store numbers, not names. After an OS reinstall the same
# names can get other numbers (the system group sambashare in particular), which
# would silently break shared and private access below the dataset roots.
declare -A WANT_ID=()
# Read the user and group numbers recorded on the pool into WANT_ID.
load_recorded_ids() {
    local raw e
    local -a items=()
    if [[ "$NAS_IDS" == "ignore" ]]; then
        log "NAS_IDS=ignore: the IDs recorded on the pool are not applied; the current ones will be recorded."
        return 0
    fi
    raw="${NAS_IDS:-$(zfs get -H -o value "$IDS_PROP" "$ZFS_POOL" 2>/dev/null || true)}"
    [[ -n "$raw" && "$raw" != "-" ]] || return 0
    IFS='/' read -r -a items <<<"$raw"
    for e in "${items[@]}"; do
        [[ "$e" =~ ^([ug]):([a-z_][a-z0-9_.-]*):([0-9]+)$ ]] || \
            die "The list of user numbers stored on the pool cannot be read (entry '${e}' in ${IDS_PROP}: '${raw}'). Correct it with 'zfs set ${IDS_PROP}=... ${ZFS_POOL}', or run once with NAS_IDS=ignore: it then records today's numbers."
        WANT_ID["${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"]="${BASH_REMATCH[3]}"
    done
    log "IDs recorded on the pool will be kept: ${raw}"
}

current_ids() {   # users and groups of nas.conf, plus recorded ones that are no longer listed
    local out="" u g k
    local -A done_=()
    for u in "${SMB_USERS[@]}"; do out+="${out:+/}u:${u}:$(id -u "$u")"; done_["u:$u"]=1; done
    for g in "${ID_GROUPS[@]}"; do out+="/g:${g}:$(getent group "$g" | cut -d: -f3)"; done_["g:$g"]=1; done
    # Keep entries of users/groups removed from nas.conf: their files are still on
    # the pool. Sorted, so the record does not change from run to run.
    while IFS= read -r k; do
        [[ -n "$k" && -z "${done_[$k]:-}" ]] || continue
        out+="/${k}:${WANT_ID[$k]}"
    done < <(printf '%s\n' "${!WANT_ID[@]}" | LC_ALL=C sort)
    printf '%s' "$out"
}

# Is someone at the keyboard (questions possible)?
interactive() { [[ -t 0 ]]; }
# Is NAME one of the NAS users of nas.conf?
is_nas_user() { _nas_in "$1" "${SMB_USERS[@]}"; }
user_paths() {   # the datasets in which a user's files live, one per line
    local ds
    while IFS= read -r ds; do [[ -n "$ds" ]] && printf '%s\n' "${ZFS_ROOT}/${ds}"; done < <(nas_user_datasets "$1")
}
group_paths() {   # the datasets whose root belongs to a group, one per line
    local ds
    while IFS= read -r ds; do [[ -n "$ds" ]] && printf '%s\n' "${ZFS_ROOT}/${ds}"; done < <(nas_group_datasets "$1")
}

# The recorded number of a user/group is taken by an account outside this
# setup. Offer to keep today's number and hand the files on the pool over to it
# (the one situation in which this script changes files below a dataset root).
keep_todays_number() {   # keep_todays_number user|group NAME WANT HOLDER PATH...
    local kind="$1" name="$2" want="$3" holder="$4" word flag tool ans p cur k task="$NAS_TASK"
    shift 4
    if [[ "$kind" == "group" ]]; then
        word="REGROUP"; flag="-gid"; tool="chgrp"
        cur="$(getent group "$name" | cut -d: -f3 || true)"
    else
        word="REOWN"; flag="-uid"; tool="chown"
        cur="$(id -u "$name")"
    fi
    # b) is no way out when today's number is one another user (group) had on
    # the pool: the files would mix with theirs, for good.
    for k in "${!WANT_ID[@]}"; do
        [[ "$k" == "${kind:0:1}:"* && "$k" != "${kind:0:1}:${name}" && "${WANT_ID[$k]}" == "$cur" ]] || continue
        die "The ${kind} '${name}' had the number ${want} when the files on the pool were written (${IDS_PROP}). On this system ${want} belongs to '${holder}', and today's number of '${name}' (${cur}) is the one '${k#*:}' had: files would get mixed. Give '${holder}' another number (${kind}mod on '${holder}'), then start the setup again."
    done
    nas_talk "A number that does not fit"
    cat <<NUMBER_EOF
Files do not hold the name of their ${kind}, only its number. When the
files on your disks were written, '${name}' had the number ${want}
(${IDS_PROP} on the pool). On this system ${want} belongs to
'${holder}', and '${name}' has ${cur}. Either
  a) give '${holder}' another number yourself (${kind}mod on '${holder}')
     and start the setup again, or
  b) keep today's number for '${name}': every file with the ${kind}
     number ${want} in these folders is handed over to it. What is in the
     files does not change:
$(name_list "$@")

Not sure? b) is right when Debian was installed again.

NUMBER_EOF
    interactive || die "Run this script interactively to choose (it stopped without changing '${name}')."
    IFS= read -r -p "[?] Type ${word} to do b) now (anything else stops): " ans || true
    NAS_UNREAD=""
    [[ "$ans" == "$word" ]] || die "You did not type ${word}, so it stopped. No file was changed for
  '${name}'. Start the setup again when you have decided."
    nas_task "$task"
    for p in "$@"; do
        [[ -d "$p" ]] || continue
        log "Handing files with ${kind} number ${want} below ${p} over to '${name}'..."
        find "$p" -xdev "$flag" "$want" -exec "$tool" -h "$name" {} +
    done
    unset "WANT_ID[${kind:0:1}:${name}]"
}

group_number_failed() {   # group_number_failed NAME NUMBER
    die "The group '$1' could not get the number $2, which is recorded on the pool (${IDS_PROP}); the log says why."
}
ensure_group() {   # ensure_group NAME PATH-ON-POOL...
    local g="$1" want cur holder
    shift
    want="${WANT_ID[g:$g]:-}"
    cur="$(getent group "$g" | cut -d: -f3 || true)"
    # (The account programs end with 3 for a number that is none: "|| die", for 3 means
    # that the owner declined.)
    if [[ -z "$cur" ]]; then
        if [[ -n "$want" && -z "$(getent group "$want" || true)" ]]; then
            groupadd -g "$want" "$g" || group_number_failed "$g" "$want"
            log "Group '${g}' created with its recorded GID ${want}."
            return 0
        fi
        groupadd "$g" || die "The group '${g}' could not be made; the log says why."
        log "Group '${g}' created."
        cur="$(getent group "$g" | cut -d: -f3)"
    fi
    if [[ -z "$want" || "$cur" == "$want" ]]; then return 0; fi
    holder="$(getent group "$want" | cut -d: -f1 || true)"
    if [[ -n "$holder" ]]; then
        keep_todays_number group "$g" "$want" "$holder" "$@"
        return 0
    fi
    log "Group '${g}': GID ${cur} -> ${want} (the number recorded on the pool)."
    groupmod -g "$want" "$g" || group_number_failed "$g" "$want"
    # Samba's own files that belonged to the old number (usershares directory).
    if [[ -d /var/lib/samba ]]; then
        find /var/lib/samba -xdev -gid "$cur" -exec chgrp -h "$g" {} + 2>/dev/null || true
    fi
}

change_uid() {   # change_uid USER FROM TO
    if pgrep -u "$2" >/dev/null 2>&1; then
        die "The user '$1' needs its number from before ($3 instead of $2), but something runs as '$1' right now: an open network drive? Close it on that computer, then start the setup again."
    fi
    log "User '$1': UID $2 -> $3."
    usermod -u "$3" "$1" || die "The user '$1' could not get the number $3; the log says why."
}

# Gives every NAS user the UID recorded on the pool (only differs after a
# reinstall). Users can block each other (after a reinstall they are typically
# off by one), so this works in rounds: whoever's number is free moves; a
# circle is broken by parking one user on a temporary number.
align_all_uids() {
    local u want cur holder t x seen rounds=0 progress
    local -a blocked=() paths=()
    local -A blocker=()
    while true; do
        (( ++rounds <= 30 )) ||
            die "The users could not get back their numbers from before (${IDS_PROP}). To keep today's numbers instead, run once with NAS_IDS=ignore."
        blocked=(); blocker=(); progress=0
        for u in "${SMB_USERS[@]}"; do
            want="${WANT_ID[u:$u]:-}"
            [[ -n "$want" ]] || continue
            cur="$(id -u "$u")"
            [[ "$cur" != "$want" ]] || continue
            holder="$(getent passwd "$want" | cut -d: -f1 || true)"
            if [[ -z "$holder" ]]; then
                change_uid "$u" "$cur" "$want"
                progress=1
            else
                blocked+=("$u"); blocker["$u"]="$holder"
            fi
        done
        (( ${#blocked[@]} > 0 )) || return 0
        (( progress == 0 )) || continue
        for u in "${blocked[@]}"; do
            if ! is_nas_user "${blocker[$u]}"; then
                mapfile -t paths < <(user_paths "$u")
                keep_todays_number user "$u" "${WANT_ID[u:$u]}" "${blocker[$u]}" "${paths[@]}"
                continue 2
            fi
        done
        x="${blocked[0]}"; seen="|"
        while [[ "$seen" != *"|${x}|"* ]]; do
            seen+="${x}|"
            # (the chain ends at a NAS user who has another user's recorded
            # number and no recorded number of its own)
            [[ -n "${blocker[$x]:-}" ]] ||
                die "The NAS user '${x}' has the number $(id -u "$x"), which another user had on the pool (${IDS_PROP}), and no recorded number of its own. Give '${x}' a free number (usermod -u NUMBER ${x}), then run this script again - or run it once with NAS_IDS=ignore to keep today's numbers."
            x="${blocker[$x]}"
        done
        for (( t = 59999; t > 59000; t-- )); do getent passwd "$t" >/dev/null 2>&1 || break; done
        change_uid "$x" "$(id -u "$x")" "$t"
    done
}

# Store today's user and group numbers on the pool (for an OS reinstall).
record_ids() {
    local now old
    now="$(current_ids)"
    old="$(zfs get -H -o value "$IDS_PROP" "$ZFS_POOL" 2>/dev/null || true)"
    if [[ "$old" != "$now" ]]; then
        zfs set "${IDS_PROP}=${now}" "$ZFS_POOL"
        log "Recorded the user/group IDs on the pool (${IDS_PROP}=${now})."
    fi
}

load_recorded_ids

log "Preflight passed: OMV ${OMV_VERSION}, Debian 13, pool ${ZFS_POOL} (${#SMB_USERS[@]} users, ${#DATASETS[@]} datasets, ${#SMB_SHARES[@]} SMB shares)."
[[ "$PHOTOSTRUCTURE" == "yes" ]] && log "PhotoStructure will run as UID:GID ${PS_UID}:${PS_GID}."
backup_omv_config

# ------------------------------ SMB users -------------------------------------
# Created exactly like the OMV GUI does (UserMgmt setUser): they appear under
# Users > Users. Primary group 'users', shell nologin. Existing users are
# skipped: setUser would replace their group list. The real password never
# appears on a command line: OMV creates the account with a random throw-away
# password, then the real one is set through stdin (chpasswd, smbpasswd).
nas_task "Creating the user accounts"
for u in "${MISSING_USERS[@]}"; do
    log "Creating OMV user '${u}'..."
    NEW_PW="${NAS_NEW_PW[$u]:-}"
    unset 'NAS_NEW_PW[$u]'
    [[ -n "$NEW_PW" ]] || die "There is no password for the user '${u}'. Start the setup again: it asks for one."
    TMP_PW="$(tr -d '-' < /proc/sys/kernel/random/uuid)$(tr -d '-' < /proc/sys/kernel/random/uuid)"
    payload="$(jq -cn --arg n "$u" --arg pw "$TMP_PW" \
        '{name:$n, groups:["users"], shell:"/usr/sbin/nologin", password:$pw,
          email:"", comment:"", disallowusermod:false, sshpubkeys:[]}')"
    # After an OS reinstall: create the account directly with the UID recorded on
    # the pool (setUser accepts an optional "uid"), if that number is free.
    want_uid="${WANT_ID[u:$u]:-}"
    if [[ -n "$want_uid" && -z "$(getent passwd "$want_uid" || true)" ]]; then
        with_uid="$(pj put j:uid "$want_uid" <<<"$payload" 2>/dev/null || true)"
        if [[ -n "$with_uid" ]]; then payload="$with_uid"; fi
    fi
    if ! out="$(nas_rpc UserMgmt setUser "$payload" 2>&1)"; then
        out="${out//"$TMP_PW"/***}"
        NEW_PW=""; TMP_PW=""; payload=""
        die "OpenMediaVault refused to create the user '${u}': $(nas_omv_said "$out")"
    fi
    TMP_PW=""; payload=""
    id "$u" >/dev/null 2>&1 || die "OpenMediaVault reported no error, but the user '${u}' is not there. Start the setup again."
    # (The next run may not ask for the password again: the account exists.)
    printf '%s:%s\n' "$u" "$NEW_PW" | chpasswd || password_failed "$u"
    printf '%s\n%s\n' "$NEW_PW" "$NEW_PW" | smbpasswd -a -s "$u" >/dev/null || password_failed "$u"
    NEW_PW=""
    log "User '${u}' created (uid $(id -u "$u")); visible in Users > Users."
done

align_all_uids

# ------------------------- OMV ZFS discovery/sync -----------------------------
nas_task "Setting up the shared folders"
log "Discovering ZFS datasets through the OMV ZFS plugin..."
nas_rpc Zfs doDiscover '{"addMissing":true,"deleteStale":false}' >/dev/null || \
    die "OpenMediaVault could not read the folders of the pool. In its web page: Storage > ZFS > Discover, then start the setup again."

MOUNTPOINTS_JSON="$(omv-confdbadm read conf.system.filesystem.mountpoint)" || die "$OMV_SILENT"
for ds in "${DATASETS[@]}"; do
    mp="${ZFS_ROOT}/${ds}"
    count="$(jq --arg d "$mp" '[.[] | select(.dir == $d)] | length' <<<"$MOUNTPOINTS_JSON")"
    [[ "$count" -eq 1 ]] ||
        die "OpenMediaVault should know the folder ${mp} exactly once, but has ${count} entries for it. In its web page: Storage > ZFS > Discover, then start the setup again."
    fs_type="$(jq -r --arg d "$mp" '.[] | select(.dir == $d) | .type' <<<"$MOUNTPOINTS_JSON")"
    [[ "$fs_type" == "zfs" ]] ||
        die "OpenMediaVault knows ${mp} as '${fs_type}', not as ZFS. Look into Storage > File Systems in its web page."
done

# ------------------------ Unix/Samba group membership -------------------------
log "Preparing the access groups: $(nas_join ' ' "${ID_GROUPS[@]}")"
for g in "${ID_GROUPS[@]}"; do
    mapfile -t gp < <(group_paths "$g")
    ensure_group "$g" "${gp[@]}"
done

for g in "${ID_GROUPS[@]}"; do
    mapfile -t want_members < <(nas_group_members "$g")
    for u in "${want_members[@]}"; do
        [[ -n "$u" ]] || continue
        if ! id -nG "$u" | tr ' ' '\n' | has_line "^${g}\$"; then
            usermod -aG "$g" "$u"
            log "Added '${u}' to group '${g}'."
        fi
    done
    # Members that nas.conf no longer gives access are removed. sambashare is
    # Debian's own Samba group: there only former NAS users (recorded on the
    # pool) are removed, other members are left alone.
    current="$(getent group "$g" | cut -d: -f4)"
    IFS=',' read -r -a have_members <<<"$current"
    for u in "${have_members[@]}"; do
        [[ -n "$u" ]] || continue
        if [[ "$g" == "sambashare" && -z "${WANT_ID[u:$u]:-}" ]]; then continue; fi
        if ! _nas_in "$u" "${want_members[@]}"; then
            gpasswd -d "$u" "$g" >/dev/null ||
                die "The user '${u}' could not be taken out of the group '${g}' and may still open its folders; the log says why."
            log "Removed '${u}' from group '${g}' (nas.conf no longer gives access)."
        fi
    done
done

NEW_USERS=("${MISSING_USERS[@]}")
for u in "${SMB_USERS[@]}"; do
    if ! has_samba_account "$u"; then
        NEW_USERS+=("$u")
        log "Creating the Samba account of '${u}'..."
        NEW_PW="${NAS_NEW_PW[$u]:-}"
        unset 'NAS_NEW_PW[$u]'
        [[ -n "$NEW_PW" ]] || die "The user '${u}' has no password for the shared folders. Start the setup again in a terminal: it asks for one."
        printf '%s\n%s\n' "$NEW_PW" "$NEW_PW" | smbpasswd -a -s "$u" >/dev/null || password_failed "$u"
        NEW_PW=""
    elif ! _nas_in "$u" "${MISSING_USERS[@]}"; then
        # (Not for a user created above: its password was typed in this run.)
        log "Samba account '$u' already exists; preserving its current password."
    fi
done

# -------------------------- Shared Folder records -----------------------------
# Entries for named users or groups in a folder root's own ACL - from OMV's
# ACL dialog, or from Windows' Security tab (Samba stores those as ACL
# entries) - would let others in past owner, group and mode, which nas.conf
# decides. They are removed from the root itself; the default entries that
# new files inherit, and everything below the root, stay as they are. Prints
# the removed entries ("user anna rwx, group 1003 r-x"); never fatal.
strip_root_acl() {   # strip_root_acl DIR
    python3 -I - "$1" <<'PY' 2>/dev/null || true
import grp, os, pwd, struct, sys
path, name = sys.argv[1], "system.posix_acl_access"
try:
    data = os.getxattr(path, name, follow_symlinks=False)
except OSError:
    sys.exit(0)                      # no ACL of its own (or none possible)
named = []
for off in range(4, len(data) - 7, 8):
    tag, perm, ident = struct.unpack("<HHI", data[off:off + 8])
    rwx = "".join(c if perm & b else "-" for c, b in (("r", 4), ("w", 2), ("x", 1)))
    if tag == 0x02:                  # a named user
        try: who = pwd.getpwuid(ident).pw_name
        except KeyError: who = str(ident)
        named.append("user %s %s" % (who, rwx))
    elif tag == 0x08:                # a named group
        try: who = grp.getgrgid(ident).gr_name
        except KeyError: who = str(ident)
        named.append("group %s %s" % (who, rwx))
if named:
    os.removexattr(path, name, follow_symlinks=False)
    print(", ".join(named))
PY
}

log "Creating/verifying OMV Shared Folder entries..."
SHARED_FOLDERS_JSON="$(omv-confdbadm read conf.system.sharedfolder)" || die "$OMV_SILENT"
NEW_FOLDERS=()

for ds in "${DATASETS[@]}"; do
    mp="${ZFS_ROOT}/${ds}"
    mnt_uuid="$(jq -r --arg d "$mp" '.[] | select(.dir == $d) | .uuid' <<<"$MOUNTPOINTS_JSON")"
    [[ -n "$mnt_uuid" && "$mnt_uuid" != "null" ]] ||
        die "OpenMediaVault does not know the folder ${mp}. In its web page: Storage > ZFS > Discover, then start the setup again."

    matches="$(jq --arg n "$ds" '[.[] | select(.name == $n)] | length' <<<"$SHARED_FOLDERS_JSON")"
    (( matches <= 1 )) ||
        die "OpenMediaVault has more than one shared folder with the name '${ds}'. Remove the wrong entry in its web page (Storage > Shared Folders) without deleting its files, then start the setup again."

    existing="$(jq -c --arg n "$ds" '[.[] | select(.name == $n)][0] // empty' <<<"$SHARED_FOLDERS_JSON")"
    if [[ -n "$existing" ]]; then
        existing_mnt="$(jq -r '.mntentref // empty' <<<"$existing")"
        existing_rel="$(jq -r '.reldirpath // empty' <<<"$existing")"
        [[ "$existing_mnt" == "$mnt_uuid" && "$existing_rel" == "/" ]] || \
            die "OpenMediaVault already has a shared folder '${ds}' that leads somewhere else than ${mp}. The setup does not change it: rename or remove that entry in its web page (Storage > Shared Folders) without deleting its files, then start the setup again."
        log "Shared Folder '$ds' already exists with UUID $(jq -r '.uuid' <<<"$existing")."
    else
        payload="$(jq -cn --arg uuid "$OMV_NEW_UUID" --arg name "$ds" --arg mnt "$mnt_uuid" \
            --arg comment "ZFS dataset ${ZFS_POOL}/${ds} (${DS_TYPE[$ds]})" \
            '{uuid:$uuid,name:$name,mntentref:$mnt,reldirpath:"/",mode:"775",comment:$comment}')"
        nas_rpc_try ShareMgmt set "$payload" || die "OpenMediaVault refused to create the shared folder '${ds}': ${NAS_RPC_ERR}"
        log "Created OMV Shared Folder '$ds'."
        NEW_FOLDERS+=("$ds")
        SHARED_FOLDERS_JSON="$(omv-confdbadm read conf.system.sharedfolder)" || die "$OMV_SILENT"
        sf_uuid="$(jq -r --arg n "$ds" '[.[] | select(.name == $n) | .uuid][0] // empty' <<<"$SHARED_FOLDERS_JSON")"
        [[ -n "$sf_uuid" && "$sf_uuid" != "null" ]] || die "OpenMediaVault did not keep the shared folder '${ds}'. Start the setup again."
    fi

    # Only the dataset root directory. Never recursively chown/chmod data.
    owner="$(nas_ds_owner "$ds")"; group="$(nas_ds_group "$ds")"; mode="$(nas_ds_mode "$ds")"
    acl_gone="$(strip_root_acl "$mp")"
    if [[ -n "$acl_gone" ]]; then
        nas_note "The folder ${mp} had extra permissions (${acl_gone}). They were removed: your answers in the setup decide who may open a folder. Permissions set in Windows (Security) or in the ACL dialog of OpenMediaVault do not last."
    fi
    chown "${owner}:${group}" "$mp"
    chmod "$mode" "$mp"
done

# ----------------------------- SMB share records ------------------------------
nas_task "Sharing the folders on the network"
log "Creating/verifying OMV-managed SMB shares..."
SMB_LIST="$(nas_rpc SMB getShareList '{"start":0,"limit":1000,"sortfield":"sharedfoldername","sortdir":"ASC"}')" || die "$OMV_SILENT"

for share in "${SMB_SHARES[@]}"; do
    sf_uuid="$(jq -r --arg n "$share" '[.[] | select(.name == $n) | .uuid][0] // empty' <<<"$SHARED_FOLDERS_JSON")"
    [[ -n "$sf_uuid" && "$sf_uuid" != "null" ]] || die "OpenMediaVault did not keep the shared folder '${share}'. Start the setup again."

    existing="$(jq -c --arg s "$sf_uuid" '(.data // []) | map(select(.sharedfolderref == $s)) | .[0] // empty' <<<"$SMB_LIST")"
    if [[ -n "$existing" ]]; then
        smb_uuid="$(jq -r '.uuid' <<<"$existing")"
        log "SMB share '$share' already exists; updating managed settings."
    else
        smb_uuid="$OMV_NEW_UUID"
        log "Creating SMB share '$share'."
    fi

    payload="$(jq -cn \
        --arg uuid "$smb_uuid" \
        --arg sf "$sf_uuid" \
        --arg comment "${share} share" \
        --argjson old "${existing:-null}" \
        '{uuid:$uuid,enable:true,sharedfolderref:$sf,comment:$comment,
          guest:"no",readonly:false,browseable:true,
          recyclebin:(if $old == null then false else ($old.recyclebin // false) end),
          recyclemaxsize:(if $old == null then 0 else ($old.recyclemaxsize // 0) end),
          recyclemaxage:(if $old == null then 0 else ($old.recyclemaxage // 0) end),
          hidedotfiles:(if $old == null or $old.hidedotfiles == null then true else $old.hidedotfiles end),
          inheritacls:true,
          inheritpermissions:true,
          easupport:(if $old == null then false else ($old.easupport // false) end),
          storedosattributes:(if $old == null then false else ($old.storedosattributes // false) end),
          hostsallow:(if $old == null then "" else ($old.hostsallow // "") end),
          hostsdeny:(if $old == null then "" else ($old.hostsdeny // "") end),
          audit:(if $old == null then false else ($old.audit // false) end),
          extraoptions:(if $old == null then "" else ($old.extraoptions // "") end)}')"

    if [[ -n "$existing" ]]; then
        # Options this script does not manage (macOS compatibility, Time Machine,
        # transport encryption, symlink handling) keep the values set in the web UI.
        carried="$(pj carry "$existing" macoscompat timemachine timemachinemaxsize \
            transportencryption followsymlinks widelinks <<<"$payload" 2>/dev/null \
            | rpc_fit_any rpc.smb.setshare 2>/dev/null || true)"
        if [[ -n "$carried" ]]; then payload="$carried"; fi
    fi

    nas_rpc_try SMB setShare "$payload" || die "OpenMediaVault refused the network share '${share}': ${NAS_RPC_ERR}"
    SMB_LIST="$(nas_rpc SMB getShareList '{"start":0,"limit":1000,"sortfield":"sharedfoldername","sortdir":"ASC"}')" || die "$OMV_SILENT"
done

# A dataset that nas.conf does not share (smb=no) must not stay reachable over
# SMB: its share is switched off (OMV's "Enabled"). Nothing is deleted - with
# smb=yes again the share comes back with its settings, as above.
SMB_OFF=()
for ds in "${DATASETS[@]}"; do
    [[ "${DS_SMB[$ds]}" == "no" ]] || continue
    sf_uuid="$(jq -r --arg n "$ds" '[.[] | select(.name == $n) | .uuid][0] // empty' <<<"$SHARED_FOLDERS_JSON")"
    [[ -n "$sf_uuid" ]] || continue
    while IFS= read -r share_json; do
        [[ -n "$share_json" ]] || continue
        payload="$(jq -c '.enable = false' <<<"$share_json" | rpc_fit_any rpc.smb.setshare)" ||
            die "The network share of '${ds}' could not be switched off. Do it by hand in the web page of the NAS: Services > SMB/CIFS > Shares."
        nas_rpc SMB setShare "$payload" >/dev/null ||
            die "OpenMediaVault refused to switch off the network share of '${ds}'. Do it by hand in the web page of the NAS: Services > SMB/CIFS > Shares."
        SMB_OFF+=("$ds")
        log "SMB share of '${ds}' switched off: nas.conf says it is not shared on the network (its settings are kept)."
    done < <(jq -c --arg s "$sf_uuid" '(.data // [])[] | select(.sharedfolderref == $s and ((.enable | tostring) as $e | $e != "false" and $e != "0"))' <<<"$SMB_LIST")
done

# ------------------------- Services wait for the pool -------------------------
# If the pool is not mounted at boot, Docker would create empty app folders on
# the OS disk and Samba would share empty directories. With these drop-ins
# systemd skips both services instead. Written before Samba is deployed: a list
# from an earlier run can name a folder that is gone by now; Samba would not
# start with it, and the deployment would fail.
write_pool_guard() {   # write_pool_guard UNIT MOUNTPOINT...
    local unit="$1" d="/etc/systemd/system/${1}.service.d" m
    shift
    install -d -m 0755 "$d"
    {
        echo "# Written by 03-setup-services-docker.sh: do not start without the ZFS pool."
        echo "[Unit]"
        echo "After=zfs-mount.service zfs-load-key.service"
        for m in "$@"; do echo "ConditionPathIsMountPoint=${m}"; done
    } > "${d}/10-nas-pool.conf"
    chmod 0644 "${d}/10-nas-pool.conf"
}
log "Making Samba$( [[ "$DOCKER" == yes ]] && echo " and Docker") depend on the mounted pool..."
smb_mounts=()
for ds in "${SMB_SHARES[@]}"; do smb_mounts+=("${ZFS_ROOT}/${ds}"); done
(( ${#smb_mounts[@]} > 0 )) || smb_mounts=("${ZFS_ROOT}/${DATASETS[0]}")
write_pool_guard smbd "${smb_mounts[@]}"
[[ "$DOCKER" == "yes" ]] && write_pool_guard docker "$APPS_ROOT"
systemctl daemon-reload

if (( ${#SMB_SHARES[@]} > 0 )); then
    SMB_SETTINGS="$(nas_rpc SMB getSettings '{}')" || die "$OMV_SILENT"
    [[ "$(jq -r 'type' <<<"$SMB_SETTINGS")" == "object" ]] || die "OpenMediaVault gave no usable answer about the network shares (SMB getSettings). Restart the NAS, then start the setup again."
    SMB_SETTINGS_NEW="$(jq '.enable = true | .workgroup = (if (.workgroup // "") == "" then "WORKGROUP" else .workgroup end)' <<<"$SMB_SETTINGS")"
    nas_rpc_try SMB setSettings "$SMB_SETTINGS_NEW" || die "OpenMediaVault refused to switch on the network shares: ${NAS_RPC_ERR}"
    log "Deploying Samba through OMV Salt..."
    omv-salt deploy run samba || die "$SAMBA_FAILED"
    testparm -s >/dev/null || die "Samba finds an error in its settings; the log says which (testparm)."
elif (( ${#SMB_OFF[@]} > 0 )); then
    log "Deploying Samba through OMV Salt (shares switched off)..."
    omv-salt deploy run samba || die "$SAMBA_FAILED"
fi

# The folders Samba shares (its own view, testparm), one path per line.
smb_paths() {
    command -v testparm >/dev/null 2>&1 || return 0
    testparm -s 2>/dev/null | sed -n 's/^[[:space:]]*path = //p' | sed 's#\(.\)/*$#\1#' | grep -v '%' || true
}
# smb_reaches PATH: is PATH, a folder above it or one inside it shared over
# SMB? Prints the shared folders that reach it.
smb_reaches() {
    local p
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        if [[ "$p" == "/" || "$1" == "$p" || "$1" == "$p"/* || "$p" == "$1"/* ]]; then printf '%s\n' "$p"; fi
    done < <(smb_paths)
}
# Check: no dataset with smb=no is reachable over SMB any more.
for ds in "${DATASETS[@]}"; do
    [[ "${DS_SMB[$ds]}" == "no" ]] || continue
    reach="$(smb_reaches "${ZFS_ROOT}/${ds}" | paste -sd ',' - | sed 's/,/, /g')"
    if [[ -n "$reach" ]]; then
        warn "The folder '${ds}' is not meant to be on the network, but Samba still shares ${reach}, and through it '${ds}' can be opened. If you do not want that: in the web page of the NAS, Services > SMB/CIFS > Shares, switch that share off."
    fi
done

# BEGIN access-selftest
# Verify the access model as the real users. A fresh runuser process picks up
# the group memberships set above immediately (no re-login needed).
nas_task "Checking who can open which folder"
ACCESS_FAILURES=0
ACCESS_WRONG=()   # who and where
# access_of USER PATH: what USER may do with the folder PATH - read (list) it,
# write in it, open it (x) - as "rwx", "r-x", "---" ... Read, write and open
# are tested one by one: a user without access must have none of them (an ACL
# entry that only lets read would otherwise go unnoticed).
access_of() {
    runuser -u "$1" -- sh -c 'a=""
        if test -r "$1"; then a="r"; else a="-"; fi
        if test -w "$1"; then a="${a}w"; else a="${a}-"; fi
        if test -x "$1"; then a="${a}x"; else a="${a}-"; fi
        printf "%s" "$a"' _ "$2" 2>/dev/null || printf '???'
}
for ds in "${SMB_SHARES[@]}"; do
    for u in "${SMB_USERS[@]}"; do
        got="$(access_of "$u" "${ZFS_ROOT}/${ds}")"
        if nas_user_can "$u" "$ds"; then
            if [[ "$got" != "rwx" ]]; then
                warn "WRONG ACCESS: '${u}' should read and write in '${ds}', but has: ${got} (r=read, w=write, x=open)"
                ACCESS_FAILURES=$((ACCESS_FAILURES + 1))
                ACCESS_WRONG+=("'${u}' in '${ds}'")
            fi
        elif [[ "$got" != "---" ]]; then
            warn "WRONG ACCESS: '${u}' should not get into '${ds}', but has: ${got} (r=read, w=write, x=open)"
            ACCESS_FAILURES=$((ACCESS_FAILURES + 1))
            ACCESS_WRONG+=("'${u}' in '${ds}'")
        fi
    done
done
if (( ACCESS_FAILURES == 0 )); then
    log "Access self-test passed: every user reaches exactly the shares nas.conf gives them."
    record_ids
fi
# END access-selftest

if [[ "$DOCKER" != "yes" ]]; then
    nas_task "Applying the settings"
    nas_apply_pending || true
fi

# nas-pull (image downloads around a router's DNS trouble) is no longer part of
# the setup (2026-12_02): a copy installed by an earlier version is removed.
if grep -qs '^# nas-pull: download Docker images' /usr/local/sbin/nas-pull; then
    rm -f /usr/local/sbin/nas-pull
    log "Removed /usr/local/sbin/nas-pull (no longer part of the setup)."
fi

# ------------------- Docker, Compose plugin, Compose Files --------------------
DOCKER_NEW=0   # 1: installed in this run
if [[ "$DOCKER" == "yes" ]]; then
# shellcheck disable=SC1091
. /usr/share/openmediavault/scripts/helper-functions
APPS_SF_UUID="$(jq -r --arg n "$APPS_DATASET" '[.[] | select(.name == $n) | .uuid][0] // empty' <<<"$SHARED_FOLDERS_JSON")"

# Are Docker and its Compose plugin installed and working?
docker_ready() {
    command -v docker >/dev/null 2>&1 &&
        docker info >/dev/null 2>&1 &&
        docker compose version >/dev/null 2>&1
}
# Is docker-ce installable? (In English: on a German Debian the word is another one. No
# pipe into 'grep -q': see has_line.)
docker_repo_enabled() { LC_ALL=C apt-cache policy docker-ce 2>/dev/null | has_line 'Candidate: [0-9]'; }

# What to do by hand in the web UI if Docker could not be set up automatically.
manual_docker_steps() {
    nas_note <<MANUAL_EOF
Docker, which runs the apps, could not be set up. Usual causes: no
Internet, or another installation that still runs. Start the setup
again in a few minutes. If it stops here again, do this in the web
page of the NAS, http://$(own_address)/ (user admin; its password is
openmediavault until step 8 changes it), and then start it again:
  1. System > omv-extras: tick "Docker repo", Save
  2. System > Plugins: install openmediavault-compose
  3. Services > Compose > Settings: Compose Files = ${APPS_DATASET}, Save,
     apply the yellow banner (or click "Reinstall Docker")
(On a finished NAS run before that: nas internet on)
MANUAL_EOF
}

enable_docker_repo() {   # what "Docker repo" + Save does in System > omv-extras
    local cur key new
    if docker_repo_enabled; then return 0; fi
    cur="$(nas_rpc OmvExtras get 2>/dev/null || true)"
    key="$(pj boolkey docker <<<"$cur" 2>/dev/null || true)"
    if [[ -n "$key" && "$(pj get "$key" <<<"$cur" 2>/dev/null || true)" != "true" ]]; then
        new="$(pj set "j:${key}" true <<<"$cur" | rpc_fit_any rpc.omvextras.set rpc.omvextras.setsettings)" || return 1
        nas_rpc_try OmvExtras set "$new" || { log "omv-extras refused the Docker repo setting: ${NAS_RPC_ERR}"; return 1; }
    fi
    apply_for_now
    if ! docker_repo_enabled; then
        nas_apt_wait || true
        omv-salt deploy run omvextras >/dev/null 2>&1 || true
        nas_apt_get update >/dev/null 2>&1 || true
    fi
    docker_repo_enabled
}

set_compose_folder() {   # Services > Compose > Settings: Compose Files = APPS_DATASET
    local cur sf new
    NAS_RPC_ERR=""
    cur="$(nas_rpc Compose get 2>/dev/null)" || return 1
    pj has sharedfolderref <<<"$cur" || return 1
    sf="$(pj get sharedfolderref <<<"$cur")"
    if omv_isuuid "$sf"; then return 0; fi   # already selected (ours, or deliberately another folder)
    [[ -n "$APPS_SF_UUID" ]] || return 1
    new="$(pj set s:sharedfolderref "$APPS_SF_UUID" <<<"$cur" | rpc_fit_any rpc.compose.set rpc.compose.setsettings)" || return 1
    if ! nas_rpc_try Compose set "$new"; then
        if pj has backupsharedfolderref <<<"$new" && [[ -z "$(pj get backupsharedfolderref <<<"$new")" ]]; then
            new="$(pj set s:backupsharedfolderref "$APPS_SF_UUID" <<<"$new")" || return 1
            nas_rpc_try Compose set "$new" || return 1
        else
            return 1
        fi
    fi
    log "Compose Files set to the ${APPS_DATASET} Shared Folder."
}

command -v docker >/dev/null 2>&1 || DOCKER_NEW=1
if ! pkg_installed openmediavault-compose || ! docker_ready; then
    nas_task "Getting ready to install Docker"
    need_internet 45
    nas_apt_wait || true
    nas_apt_complete   # (OMV installs packages here, too)
fi

# 1. Docker repository.
if ! docker_ready; then
    log "Enabling the Docker repository (omv-extras)..."
    if enable_docker_repo; then
        log "Docker repository is enabled (docker-ce can be installed)."
    else
        log "Could not confirm that the Docker repository is enabled; continuing (Docker is checked again below)."
    fi
fi

# 2. Compose plugin.
if ! pkg_installed openmediavault-compose; then
    nas_task "Installing the app manager (Compose)"
    nas_apt_wait || true
    nas_apt_get update >/dev/null 2>&1 || true
    if ! nas_apt_get install -y openmediavault-compose; then
        manual_docker_steps
        die "The plugin that brings Docker could not be installed (apt-get install openmediavault-compose failed). Does the NAS reach the Internet?"
    fi
fi

# 3. Compose Files = APPS_DATASET. Applying this setting installs and configures Docker.
nas_task "Setting up Docker"
docker_ready || nas_apt_wait || true
if ! nas_rpc_wait Compose get 90; then
    log "The Compose plugin does not answer yet (OMV's engine may still be restarting)."
fi
if ! set_compose_folder; then
    # (Checked again below, where the owner reads what to do.)
    log "Could not select ${APPS_DATASET} as Compose Files${NAS_RPC_ERR:+ (OMV said: ${NAS_RPC_ERR})}."
fi
apply_for_now

# 4. Docker.
if ! docker_ready; then
    log "Docker is not running yet; deploying the Compose plugin's configuration..."
    nas_apt_wait || true
    omv-salt deploy run compose >/dev/null 2>&1 || true
fi
if ! docker_ready; then
    docker_repo_enabled || enable_docker_repo || true
    log "Installing Docker Engine from the Docker repository..."
    nas_apt_get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin || true
    systemctl enable --now docker >/dev/null 2>&1 || true
fi
if ! docker_ready; then
    manual_docker_steps
    die "Docker (with the Compose plugin) does not run. Does the NAS reach the Internet?"
fi
log "Docker is running: $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo unknown)."

# ---------------------------- Compose configuration ---------------------------
COMPOSE_ROOT=""
COMPOSE_SF_UUID="$(omv_config_get '/config/services/compose/sharedfolderref' 2>/dev/null || true)"
if ! omv_isuuid "$COMPOSE_SF_UUID"; then
    warn "The folder for the apps is not chosen in OpenMediaVault, so no app can start. In the web page of the NAS: Services > Compose > Settings, Compose Files = ${APPS_DATASET}, Save. Then run: nas add"
else
    if [[ "$COMPOSE_SF_UUID" != "$APPS_SF_UUID" ]]; then
        warn "The apps keep their files in another folder than ${APPS_DATASET}, which you chose in the setup: Services > Compose > Settings names a different one. That is fine if you chose it there on purpose."
    fi
    COMPOSE_ROOT="$( ( IFS=$' \t\n'; OPTIND=1; omv_get_sharedfolder_path "$COMPOSE_SF_UUID" ) )" || COMPOSE_ROOT=""
    COMPOSE_ROOT="${COMPOSE_ROOT%/}"
    [[ -d "$COMPOSE_ROOT" ]] ||
        die "The folder for the apps that is set in the web page of the NAS does not exist${COMPOSE_ROOT:+: ${COMPOSE_ROOT}}. Choose ${APPS_DATASET} in Services > Compose > Settings, Save, then start the setup again."
    log "OMV Compose Files currently points to: $COMPOSE_ROOT"
fi

PS_DEPLOYED=0
PS_NEW=0        # 1: started for the first time, in this run
PS_NO_IMAGE=0   # 1: its image could not be downloaded (the file: the same, for the master)
PS_NO_IMAGE_FILE=/var/lib/nas-setup/photostructure-no-image
rm -f "$PS_NO_IMAGE_FILE"
PS_NOTE=""      # why it was not started ...
PS_BY_HAND=1    # ... 0: that says already what to do about it
STALE_PROJECTS=()
TZ_NAME="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
if [[ -z "$TZ_NAME" && -r /etc/timezone ]]; then TZ_NAME="$(cat /etc/timezone)"; fi
TZ_NAME="${TZ_NAME:-Etc/UTC}"
[[ "$TZ_NAME" =~ ^[A-Za-z0-9_+./-]+$ ]] ||
    die "The time zone of the NAS cannot be read ('${TZ_NAME}'). Set it, for example: timedatectl set-timezone Europe/Berlin - then start the setup again."

if [[ "$PHOTOSTRUCTURE" == "yes" ]]; then
# ---------------------------- PhotoStructure prep ------------------------------
nas_task "Preparing PhotoStructure"
if [[ -n "$PS_DATA_FOREIGN" ]]; then
    if [[ -n "$(docker ps -q --filter label=com.docker.compose.service=photostructure 2>/dev/null || true)" ]]; then
        ps_must_stop
    fi
    log "Moving PhotoStructure app data to ${PS_UID}:${PS_GID} (found owner $(stat -c '%u:%g' "$PS_DATA_FOREIGN"))..."
    chown -R "$PS_UID:$PS_GID" "$PHOTO_DATA"
fi
mkdir -p "$PHOTO_DATA/library" "$PHOTO_DATA/config" "$PHOTO_DATA/tmp" "$PHOTO_DATA/logs"
chown "$PS_UID:$PS_GID" "$PHOTO_DATA" "$PHOTO_DATA/library" "$PHOTO_DATA/config" "$PHOTO_DATA/tmp" "$PHOTO_DATA/logs"
chmod 0750 "$PHOTO_DATA" "$PHOTO_DATA/library" "$PHOTO_DATA/config" "$PHOTO_DATA/tmp" "$PHOTO_DATA/logs"

# A read-only volume cannot receive PhotoStructure's .uuid file itself.
# The users can write in the photo folder, so whatever has that name is never
# followed (a link would make root write wherever it points): the file is only
# created where nothing of that name exists, with O_CREAT|O_EXCL|O_NOFOLLOW -
# never through a link, not even one that appears between the check and the
# write (bash's noclobber still opens an existing device or FIFO). Mode 0644.
UUID_FILE="${PHOTO_SOURCE}/.uuid"
if [[ -L "$UUID_FILE" ]] || { [[ -e "$UUID_FILE" ]] && [[ ! -f "$UUID_FILE" ]]; }; then
    warn "PhotoStructure needs a small file of its own in the photo folder (${UUID_FILE}), but something else has that name (a link?). It was left as it is. Remove it, then run: nas add"
elif [[ ! -e "$UUID_FILE" ]]; then
    log "Creating stable PhotoStructure volume identity in ${UUID_FILE}..."
    if ! (umask 022; python3 -I -c 'import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
with open("/proc/sys/kernel/random/uuid", "rb") as u:
    os.write(fd, u.read())
os.close(fd)' "$UUID_FILE") 2>/dev/null; then
        warn "The file ${UUID_FILE}, which PhotoStructure needs, could not be made. Run once more: nas add"
    fi
else
    log "Preserving existing PhotoStructure volume identity: ${UUID_FILE}"
fi

mkdir -p "$IMPORT_DIR"
chmod 0700 "$IMPORT_DIR"
COMPOSE_FILE="${IMPORT_DIR}/compose.yml"
if [[ -e "$COMPOSE_FILE" ]]; then
    cp -a "$COMPOSE_FILE" "${COMPOSE_FILE}.backup.$(date '+%Y%m%d-%H%M%S')"
fi
cat > "$COMPOSE_FILE" <<COMPOSE_EOF
services:
  photostructure:
    image: photostructure/server:stable
    restart: unless-stopped
    ports:
      - "${PS_PORT}:1787"
    environment:
      PUID: "${PS_UID}"
      PGID: "${PS_GID}"
      TZ: "${TZ_NAME}"
      PS_SCAN_PATHS: "/photos"
      # "none" in PS_AUTH_MODE: no sign-in, everyone in your network can open the library.
      # For another way delete that line, save, press Up, open the page within 10 minutes.
      PS_AUTH_MODE: "none"
    volumes:
      - "${PHOTO_DATA}/library:/ps/library"
      - "${PHOTO_DATA}/config:/ps/config"
      - "${PHOTO_DATA}/tmp:/ps/tmp"
      - "${PHOTO_DATA}/logs:/ps/logs"
      - "${PHOTO_SOURCE}:/photos:ro"
COMPOSE_EOF
chmod 0600 "$COMPOSE_FILE"
docker compose -f "$COMPOSE_FILE" config --quiet || die "Docker refuses the file that the setup wrote for PhotoStructure (${COMPOSE_FILE}); the log says why."

# ---------------------------- Deploy PhotoStructure ---------------------------
port_taken_by_other() {   # another container (not PhotoStructure itself) publishes PS_PORT
    local out line
    out="$(docker ps --format '{{.Label "com.docker.compose.service"}} {{.Ports}}' 2>/dev/null || true)"
    while IFS= read -r line; do
        if [[ "$line" == "photostructure "* ]]; then continue; fi
        if [[ "$line" == *":${PS_PORT}->"* ]]; then return 0; fi
    done <<<"$out"
    return 1
}
# The ID of the PhotoStructure container, if there is one.
ps_container() { docker ps -aq --filter label=com.docker.compose.service=photostructure 2>/dev/null || true; }
# The port that PhotoStructure has: its Compose file decides, which the owner can change in the
# web page. PS_PORT is for its first start only, so nas.conf follows (the last pages show it).
use_real_port() {
    local port id
    id="$(ps_container | awk 'NR == 1')"
    [[ -n "$id" ]] || return 0
    port="$(docker inspect -f '{{range $p, $b := .HostConfig.PortBindings}}{{if eq $p "1787/tcp"}}{{range $b}}{{println .HostPort}}{{end}}{{end}}{{end}}' "$id" 2>/dev/null | awk 'NR == 1' || true)"
    if [[ ! "$port" =~ ^[1-9][0-9]*$ || "$port" == "$PS_PORT" ]]; then return 0; fi
    nas_note "PhotoStructure uses port ${port}, as its Compose file says. PS_PORT in nas.conf (${PS_PORT}) is only for its first start; it is ${port} there now, too. To change the port: Services > Compose > Files, select ${PS_PROJECT}, Edit, then Up."
    PS_PORT="$port"
    nas_conf_save || warn "The port could not be saved in nas.conf; the log says why."
}
# Is the project PS_PROJECT in OMV (Services > Compose > Files)?
ps_project_known() {
    local known
    known="$(omv-confdbadm read conf.service.compose.file 2>/dev/null)" || return 1
    pj find name "$PS_PROJECT" <<<"$known" >/dev/null 2>&1
}

# OS reinstall with an existing pool: the Compose project is still in
# <Compose Files>/<name>/ on the pool, but this OMV installation does not know
# it. Add it the way Files > "Import one" does. PUID/PGID in the file are set to
# the account used now first. Never fatal.
adopt_compose_project() {   # adopt_compose_project YML
    local yml dir name known stamp
    yml="$(readlink -f "$1" 2>/dev/null || true)"
    [[ -n "$yml" && -f "$yml" ]] || return 0
    dir="$(dirname "$yml")"; name="$(basename "$dir")"
    [[ "$yml" == "${dir}/${name}.yml" ]] || return 0
    known="$(omv-confdbadm read conf.service.compose.file 2>/dev/null)" || return 0
    pj compact <<<"$known" >/dev/null 2>&1 || return 0
    if pj find name "$name" <<<"$known" >/dev/null 2>&1; then return 0; fi

    log "Compose project '${name}' is on the pool but unknown to this OMV installation (OS reinstall); adding it..."
    if ! grep -Eq "PUID:[[:space:]]*\"?${PS_UID}\"?[[:space:]]*$" "$yml" || \
       ! grep -Eq "PGID:[[:space:]]*\"?${PS_GID}\"?[[:space:]]*$" "$yml"; then
        stamp="$(date '+%Y%m%d-%H%M%S')"
        cp -a "$yml" "${yml}.before-${stamp}"
        sed -i -E \
            -e "s/^([[:space:]]*PUID:[[:space:]]*)\"?[0-9]+\"?[[:space:]]*\$/\\1\"${PS_UID}\"/" \
            -e "s/^([[:space:]]*PGID:[[:space:]]*)\"?[0-9]+\"?[[:space:]]*\$/\\1\"${PS_GID}\"/" "$yml"
        log "PUID/PGID in ${yml} set to ${PS_UID}/${PS_GID} (previous file: ${yml}.before-${stamp})."
    fi
    if nas_rpc_try Compose importExistingOne "$(pj obj s:path "$dir")"; then
        apply_for_now
        log "Compose project '${name}' added to OMV (Services > Compose > Files)."
    else
        warn "PhotoStructure is missing in the web page of the NAS${NAS_RPC_ERR:+ (OpenMediaVault said: ${NAS_RPC_ERR})}. It can run without being listed there. To manage it there: Services > Compose > Files > Import one, path ${dir}"
    fi
    return 0
}

# Root starts PhotoStructure's project, so nobody else may be able to change
# what Docker reads for it:
#   - Compose Files and the project folder belong to root, nobody else may
#     write in them (an ACL entry that lets others write shows in the group
#     bits), and neither is a link;
#   - each file Docker reads (the .yml, compose.override.yml, the .env files)
#     is a plain file in the project folder - or global.env in Compose Files -
#     that belongs to root and only root may change (a link may only point
#     there, like OMV's own links compose.yml and .env);
#   - Samba shares neither the project folder nor a folder above or inside it.
# OMV's defaults pass (Services > Compose > Settings: owner root, folders 700,
# files 600; the app data folder is root:root 0755). PS_TRUST: why not.
PS_TRUST=""
root_writes_only() {   # root_writes_only PATH
    local st
    if ! st="$(stat -c '%u %a' -- "$1" 2>/dev/null)"; then PS_TRUST="${1} cannot be checked"; return 1; fi
    if [[ "${st%% *}" != "0" ]]; then
        PS_TRUST="${1} belongs to $(stat -c '%U' -- "$1" 2>/dev/null || echo another user), not root"
        return 1
    fi
    if (( (8#${st#* } & 8#022) != 0 )); then PS_TRUST="others may change ${1} (mode ${st#* })"; return 1; fi
    return 0
}
compose_trusted() {   # compose_trusted PROJECT-FOLDER FILE...
    local dir="$1" rdir rroot real f reach
    shift
    PS_TRUST=""
    for f in "$COMPOSE_ROOT" "$dir"; do
        if [[ -L "$f" || ! -d "$f" ]]; then PS_TRUST="${f} is not a plain folder (a link?)"; return 1; fi
        root_writes_only "$f" || return 1
    done
    rdir="$(readlink -f -- "$dir")"; rroot="$(readlink -f -- "$COMPOSE_ROOT")"
    for f in "$@"; do
        real="$(readlink -f -- "$f" 2>/dev/null || true)"
        if [[ "$real" != "$rdir"/* && "$real" != "${rroot}/global.env" ]]; then
            PS_TRUST="${f} leads out of the project folder"
            return 1
        fi
        if [[ ! -f "$real" ]]; then PS_TRUST="${f} is not a plain file"; return 1; fi
        root_writes_only "$real" || return 1
    done
    reach="$(smb_reaches "$dir" | paste -sd ',' - | sed 's/,/, /g')"
    if [[ -n "$reach" ]]; then PS_TRUST="Samba shares ${reach}, which reaches the project's files"; return 1; fi
    return 0
}

# Docker's last line about the download: with the picture it stands only in the log,
# after this script's own line "[date] Downloading ...". (Made short enough for the page.)
docker_said() {
    [[ -n "$NAS_SCREEN" ]] || return 0
    tail -c 4000 -- "$NAS_SCREEN_LOG" 2>/dev/null | LC_ALL=C sed 's/.*\r//; s/[[:cntrl:]]//g' |
        LC_ALL=C awk '/^\[[0-9]+-/ { last = ""; next } /[^ ]/ { last = $0 } END { if (last != "") print substr(last, 1, 200) }' |
        fold -s -w 68 | sed 's/^/    /' || true
}
# PhotoStructure's image could not be downloaded: say what that means and ask.
# Returns 0 to try again, 1 to go on without it (also when nobody can answer).
ps_try_again() {
    local ans="" said
    interactive || return 1
    said="$(docker_said)"
    nas_talk "PhotoStructure could not be downloaded" nas_hl
    [[ -n "$NAS_SCREEN" ]] || printf '\n%s\n' "PhotoStructure could not be downloaded (Docker's message is above)."
    nas_ok "The rest of your NAS is not affected."; echo
    cat <<'EOF'

Usual causes: no Internet, or an ad blocker / DNS filter in your
network that blocks Docker's download address. (In the DNS server
Unbound, "Strict QNAME Minimisation" can do that, too: switch it off.)
EOF
    [[ -z "$said" ]] || printf '\nDocker says:\n%s\n' "$said"
    cat <<'EOF'

  Enter  try again (after you fixed it)
  skip   continue without it; start it later with: nas add

EOF
    IFS=$' \t\n' read -r -p "[?] Enter or skip: " ans || { echo; return 1; }
    NAS_UNREAD=""
    [[ "${ans,,}" != "skip" ]]
}

# Write PhotoStructure's Compose file, register it in OMV (Services > Compose >
# Files), download its image and start it. Only the project this step creates
# is ever started: <Compose Files>/PS_PROJECT/PS_PROJECT.yml (also when it is
# adopted after an OS reinstall). Other Compose files that name PhotoStructure
# are not: whoever can write into an app folder could otherwise get a file of
# theirs run by root.
deploy_photostructure() {
    local yml dir f known payload img
    local -a args=() images=() files=() others=()
    if [[ -n "$(ps_container)" ]]; then
        log "PhotoStructure is already deployed; its existing Compose project is left as it is."
        PS_DEPLOYED=1
        return 0
    fi
    if [[ -z "$COMPOSE_ROOT" || ! -d "$COMPOSE_ROOT" ]]; then
        PS_NOTE="the folder for the apps is not chosen in the web page of the NAS (Services > Compose > Settings, Compose Files = ${APPS_DATASET}, Save). Choose it, then run: nas add"
        PS_BY_HAND=0
        return 1
    fi
    dir="${COMPOSE_ROOT}/${PS_PROJECT}"
    yml="${dir}/${PS_PROJECT}.yml"

    if [[ ! -e "$yml" && ! -L "$yml" ]]; then
        while IFS= read -r -d '' f; do
            if [[ "$f" != "${dir}/"* ]] && grep -q 'photostructure/server' "$f" 2>/dev/null; then others+=("$f"); fi
        done < <(find "$COMPOSE_ROOT" -mindepth 2 -maxdepth 2 -type f -name '*.yml' -print0 2>/dev/null)
        if (( ${#others[@]} > 0 )); then
            PS_NOTE="there are Compose files of another PhotoStructure: $(nas_join ', ' "${others[@]}"). The setup starts only its own project (${PS_PROJECT}). Check them and start the right one in the web page of the NAS: Services > Compose > Files - or remove them and run: nas add"
            PS_BY_HAND=0
            return 1
        fi
        if port_taken_by_other; then
            PS_NOTE="another app already uses its port ${PS_PORT}. Stop that one, or set another PS_PORT in ${NAS_CONF_FILE}, then run: nas add"
            PS_BY_HAND=0
            return 1
        fi
        if [[ "${COMPOSE_ROOT}/${PS_PROJECT}" == "${PHOTO_DATA%/}" ]]; then
            PS_NOTE="the project name '${PS_PROJECT}' would put the Compose files into the app data folder ${PHOTO_DATA}; choose another PS_PROJECT"
            PS_BY_HAND=0
            return 1
        fi
        known="$(pj obj s:uuid "$OMV_NEW_UUID" s:name "$PS_PROJECT" \
            s:description "PhotoStructure (created by nas-setup step 03)" \
            s:body "$(cat "$COMPOSE_FILE")" s:env "" j:showenv false s:override "" j:showoverride false)" || return 1
        if ! payload="$(rpc_build rpc.compose.setfile <<<"$known")"; then
            PS_NOTE="this version of the Compose plugin is not known to the setup (no setFile datamodel)"
            return 1
        fi
        if ! nas_rpc_try Compose setFile "$payload"; then
            PS_NOTE="the Compose plugin refused its file (OpenMediaVault said: ${NAS_RPC_ERR})"
            return 1
        fi
        apply_for_now
        [[ -f "$yml" ]] || omv-salt deploy run compose >/dev/null 2>&1 || true
        if [[ ! -f "$yml" ]]; then
            PS_NOTE="the Compose plugin did not write ${yml}"
            return 1
        fi
        log "Compose project '${PS_PROJECT}' added: ${yml}"
    fi

    # Everything Docker reads for the project: only root may be able to change it.
    files=("$yml")
    for f in "${dir}/compose.override.yml" "${COMPOSE_ROOT}/global.env" "${yml%.yml}.env" "${dir}/.env"; do
        if [[ -e "$f" || -L "$f" ]]; then files+=("$f"); fi
    done
    if ! compose_trusted "$dir" "${files[@]}"; then
        PS_NOTE="${PS_TRUST}. The setup starts an app only when nobody but root can change its files (OpenMediaVault's defaults in Services > Compose > Settings: owner root, permissions 700 and 600). Check the project, then start it in the web page of the NAS: Services > Compose > Files"
        PS_BY_HAND=0
        return 1
    fi
    adopt_compose_project "$yml"

    args=(--file "$yml")
    if [[ -f "${dir}/compose.override.yml" ]]; then args+=(--file "${dir}/compose.override.yml"); fi
    if [[ -f "${COMPOSE_ROOT}/global.env" ]]; then args+=(--env-file "${COMPOSE_ROOT}/global.env"); fi
    if [[ -f "${yml%.yml}.env" ]]; then args+=(--env-file "${yml%.yml}.env"); fi
    if ! docker compose "${args[@]}" config --quiet; then
        PS_NOTE="Docker finds an error in ${yml}; the log says which"
        return 1
    fi
    # Download missing images before 'up' (the Internet opened for it).
    mapfile -t images < <(docker compose "${args[@]}" config --images 2>/dev/null || true)
    for img in "${images[@]}"; do
        [[ -n "$img" ]] || continue
        docker image inspect "$img" >/dev/null 2>&1 && continue
        while true; do
            nas_task "Downloading PhotoStructure"
            need_internet 30   # (at each try: it closes by itself while the question waits)
            log "Downloading ${img} (this can take a few minutes)..."
            docker pull "$img" && break
            if ! ps_try_again; then
                PS_NO_IMAGE=1
                install -D -m 0600 /dev/null "$PS_NO_IMAGE_FILE" || true
                PS_NOTE="its image could not be downloaded"
                return 1
            fi
        done
    done
    nas_task "Starting PhotoStructure"
    if ! docker compose "${args[@]}" up -d; then
        PS_NOTE="Docker could not start it (${yml}); the log says why"
        return 1
    fi
    PS_DEPLOYED=1
    PS_NEW=1
    log "PhotoStructure started (project $(basename "$dir"))."
}
deploy_photostructure || true
nas_task "Applying the settings"   # (now, also after the question: its page must not stay)
(( PS_DEPLOYED == 1 )) || log "PhotoStructure was not started: ${PS_NOTE:-unknown reason}."

# A project already deployed through the OMV GUI keeps its own copy of the YAML.
if [[ -n "$COMPOSE_ROOT" && -d "$COMPOSE_ROOT" ]]; then
    while IFS= read -r -d '' yml; do
        grep -q 'photostructure/server' "$yml" 2>/dev/null || continue
        if ! grep -Eq "PUID:[[:space:]]*\"?${PS_UID}\"?[[:space:]]*$" "$yml" || \
           ! grep -Eq "PGID:[[:space:]]*\"?${PS_GID}\"?[[:space:]]*$" "$yml"; then
            STALE_PROJECTS+=("$yml")
        fi
    done < <(find "$COMPOSE_ROOT" -mindepth 2 -maxdepth 2 -name '*.yml' -print0 2>/dev/null)
fi
fi   # PHOTOSTRUCTURE
restore_internet
nas_apply_pending || true
fi   # DOCKER

# ------------------------------- Final report ---------------------------------
log "Provisioning operations completed."
log "OMV Shared Folders: $(nas_join ' ' "${DATASETS[@]}")"
log "SMB shares: $(nas_join ' ' "${SMB_SHARES[@]}")"

log "Access is set on the folders themselves (and on PhotoStructure's own): the files in them keep their permissions, which must already allow it."
(( ACCESS_FAILURES > 0 )) || log "The numbers of the users and groups are recorded on the pool: zfs get ${IDS_PROP} ${ZFS_POOL}"
if [[ "$DOCKER" == "yes" ]]; then
    log "Docker: Compose files and app data are in ${APPS_ROOT} (Services > Compose); it starts only when that folder is there."
fi

# PhotoStructure: what the owner has to do is a note, all else a line in the text at the end.
PS_LINE=""
if [[ "$PHOTOSTRUCTURE" == "yes" ]]; then
    use_real_port
    PS_URL="http://$(own_address):${PS_PORT}/"
    if (( PS_DEPLOYED == 1 )); then
        log "PhotoStructure: app data in ${PHOTO_DATA}; runs as ${PS_USER} (${PS_UID}:${PS_GID}, no login)."
        if [[ -z "$(docker ps -q --filter label=com.docker.compose.service=photostructure 2>/dev/null || true)" ]]; then
            nas_note "PhotoStructure is installed, but it does not run. Start it in the web page of the NAS: Services > Compose > Files, select it, Up. Its own page is then ${PS_URL}"
        elif (( PS_NEW == 0 )); then
            PS_LINE="PhotoStructure: ${PS_URL}"
        else
            PS_PHOTOS="Your photos are its folder /photos (${PHOTO_SOURCE} on the NAS; it only reads them). If it offers \"scan all volumes\", switch that off."
            PS_SIGN_IN="It has no sign-in: everyone in your network can open it, see all your photos and manage the library (but not change the photo files). How to change that: README.md in the folder nas-setup, step 03."
            # (a project that was there before, such as after a recovery, may have another way)
            grep -qx 'PS_AUTH_MODE=none' <<<"$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$(ps_container | awk 'NR == 1')" 2>/dev/null || true)" ||
                PS_SIGN_IN="People sign in as chosen on its own page. If that says \"Access is paused\": README.md in the folder nas-setup, step 03."
            nas_note <<FINAL_OK_EOF
PhotoStructure is running. Its page: ${PS_URL}
$(fold -s -w 70 <<<"$PS_PHOTOS")
$(fold -s -w 70 <<<"$PS_SIGN_IN")
Videos and iPhone photos (HEIC) need tools that it offers to download.
After step 4 run before that: nas internet on
Manage it in the web page of the NAS: Services > Compose > Files.
Keep it in your home network: never open it to the Internet.
FINAL_OK_EOF
        fi
    elif (( PS_NO_IMAGE == 1 )); then
        PS_LINE="PhotoStructure could not be downloaded. Start it later with: nas add"
    elif (( PS_BY_HAND == 0 )); then
        nas_note "PhotoStructure was not started: ${PS_NOTE}"
    elif ps_project_known; then
        nas_note <<FINAL_EOF
PhotoStructure was not started: ${PS_NOTE:-unknown reason}.
You can start it in the web page of the NAS, http://$(own_address)/
(user admin; its password is openmediavault until step 8 changes it).
It is there already, do not import another one: Services > Compose >
Files, select ${PS_PROJECT}, Check, then Up.
(Up may download it: after step 4 run first: nas internet on)
FINAL_EOF
    else
        nas_note <<FINAL_EOF
PhotoStructure was not started: ${PS_NOTE:-unknown reason}.
You can start it in the web page of the NAS, http://$(own_address)/
(user admin; its password is openmediavault until step 8 changes it):
  1. Services > Compose > Settings: Compose Files = ${APPS_DATASET}, Save
  2. Services > Compose > Files > Import one, path (the folder, not
     the file): ${IMPORT_DIR}
     (or: Files > Add, any name, and paste the text of the file
     ${IMPORT_DIR}/compose.yml)
  3. Apply the yellow banner
  4. Select the new entry, Check, then Up
(Up may download it: after step 4 run first: nas internet on)
FINAL_EOF
    fi
    if (( ${#STALE_PROJECTS[@]} > 0 )); then
        nas_note <<STALE_EOF
PhotoStructure's project still names old numbers for its user:
$(printf '    %s\n' "${STALE_PROJECTS[@]}")
In the web page of the NAS: Services > Compose > Files, select the
project, Edit, set
    PUID: "${PS_UID}"
    PGID: "${PS_GID}"
Save, apply the yellow banner, then Up.
STALE_EOF
    fi
fi

# Folders that are open to the wrong users: everything else is done, but the step fails.
if (( ACCESS_FAILURES > 0 )); then
    nas_task "Checking who can open which folder"
    wrong="$(nas_join ', ' "${ACCESS_WRONG[@]:0:4}")"
    (( ACCESS_FAILURES <= 4 )) || wrong+=" and $(( ACCESS_FAILURES - 4 )) more (see the log)"
    die "The access to some folders is not as you chose: ${wrong}. Do not put private files there yet. Usual cause: a group or a permission was changed by hand in the web page (Users, or Storage > Shared Folders). Undo that and start the setup again: it sets the access and tests it once more."
fi

# The text at the end: what is new, and who may open what. (By who may open it, not by
# folder: with many folders the page would lose its first lines.)
NEW_APPS=()
(( DOCKER_NEW == 0 )) || NEW_APPS+=("Docker")
[[ "$PHOTOSTRUCTURE" != "yes" ]] || (( PS_NEW == 0 )) || NEW_APPS+=("PhotoStructure")
FOR_ALL=(); FOR_ONE=(); FOR_SOME=(); FOR_NOBODY=()
for ds in "${DATASETS[@]}"; do
    case "${DS_SMB[$ds]}:${DS_ACCESS[$ds]}" in
        yes:all)       FOR_ALL+=("$ds") ;;
        yes:private:*) FOR_ONE+=("${ds} (${DS_ACCESS[$ds]#private:})") ;;
        yes:users:*)   FOR_SOME+=("${ds} ($(nas_access_text "$ds"))") ;;
        *)             FOR_NOBODY+=("$ds") ;;
    esac
done
row() {   # row WIDTH LABEL ITEM...: the label and the items beside it (no item: nothing)
    local width="$1" label="$2" line
    shift 2
    (( $# > 0 )) || return 0
    while IFS= read -r line; do
        printf '  %-*s%s\n' "$width" "$label" "$line"
        label=""
    done < <(fold -s -w $(( 70 - width )) <<<"$(nas_join ', ' "$@")")
}
nas_talk end
if (( ${#NEW_USERS[@]} + ${#NEW_FOLDERS[@]} + ${#NEW_APPS[@]} > 0 )); then
    nas_ok "New on your NAS:"; echo
    row 9 users "${NEW_USERS[@]}"
    row 9 folders "${NEW_FOLDERS[@]}"
    for ds in "${NEW_FOLDERS[@]}"; do
        [[ "${DS_SMB[$ds]}" == "yes" ]] || continue
        printf '           %s\n' "Windows: \\\\$(own_address)\\${ds}" "macOS, Linux: smb://$(own_address)/${ds}"
        break   # (the address of one, as an example)
    done
    row 9 apps "${NEW_APPS[@]}"
else
    echo "Nothing new was added. What was there has been checked."
fi
printf '\nWho may open the folders on the network:\n'
row 21 "all users" "${FOR_ALL[@]}"
row 21 "one user only" "${FOR_ONE[@]}"
row 21 "selected users" "${FOR_SOME[@]}"
row 21 "nobody (not shared)" "${FOR_NOBODY[@]}"
cat <<FINAL_EOF

Nobody gets in without a user name and a password. Did the access of a
user change? Disconnect the network drive on that computer and connect
it again. (Files that were in a folder before keep their permissions.)
FINAL_EOF
[[ -z "$PS_LINE" ]] || printf '%s\n' "$PS_LINE"
