#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Step 07: Automatic ZFS snapshots as OMV ZFS-plugin "Snapshot Jobs"
#          (Storage > zfs > Snapshot Jobs). (2026-12_10)
# Run as root on Debian 13 / OMV 8 after Steps 02 and 03. Needs no Internet.
# It first shows the snapshot plan: for every shared folder its saved choice,
# or a proposal that fits what the folder holds (documents: hourly, daily and
# monthly; photos: daily, weekly, monthly; music: weekly, monthly; video: daily,
# weekly; app data: daily, weekly; downloads: none). Use it as it is, choose
# folder by folder (a profile, your own such as daily=7,weekly=4, or none), or
# have no snapshots at all; the plan is saved in nas.conf. Without a terminal,
# folders without a choice get the proposal. Safe to repeat: it asks again (the
# saved plan is the default), applies changes and removes jobs managed here
# that are no longer wanted (their snapshots stay).
#
#   1. Self-test of the plugin's pruning with a temporary job (on APPS_DATASET,
#      else the first dataset): keep=2 must leave exactly 2 test snapshots and
#      must not touch any other snapshot. Otherwise nothing is created. The test
#      is repeated whenever the ZFS plugin has been updated since the last pass.
#      What an interrupted test left (job, snapshots) is removed by the next run.
#   2. Create/update the jobs through the plugin's RPC (comment "nas-setup:").
#      A job of your own with the same dataset and prefix is left alone (the
#      plan's job is then not created; a warning says so).
#      When a job is created is noted (/var/lib/nas-setup/snapjobs-created), so
#      'nas check' does not call it overdue before its first run.
#   3. Deploy and confirm every job is in the system crontab.
#   4. "Previous Versions": make the snapshots visible to SMB clients (Windows:
#      right-click > Properties > Previous Versions) with Samba's shadow_copy2.
#      The plugin names snapshots <prefix>-YYYYMMDD-HHMMSS; the format is still
#      derived from a real snapshot and verified against its creation time.
#      shadow:localtime is always "no": with "yes" Samba opened a chosen version
#      from the snapshot taken one or two hours later. With "no" Samba reads the
#      names as UTC, but the plugin names them in local time, so Windows showed
#      the times shifted by the time zone. Since 2026-11_08 the plugin's script
#      runs with TZ=UTC: dpkg-divert moves it to /usr/sbin/omv-zfs-snapshot.distrib
#      (package updates go there) and a small stand-in in its place starts it.
#      Existing snapshots of the schedules below get their UTC names (the same
#      snapshots, only the time in the name). PREVIOUS_VERSIONS=no removes
#      Previous Versions and the stand-in again (new names in local time) -
#      until this step runs again without it (nas snapshots, --rerun 07, or
#      when the master runs it after an update): that switches both on again.
#      A share with recycle bin, audit, macOS options, Time Machine or its own
#      'vfs objects' gets no Previous Versions, and loses them if it had them.
#   5. Missed snapshots: cron skips a job whose time passes while the NAS is
#      off, asleep or a VM in a saved state. nas-snapshot-catchup runs each such
#      job once - after every start and hourly at :30 - through the plugin, like
#      Run in the web UI. Log: journalctl -u nas-snapshot-catchup
#
# Times (SCHEDULE below): hourly at :00, daily 02:00, weekly Monday 03:00,
# monthly on the 1st at 04:00. Each schedule has its own prefix, so one job
# never prunes another's snapshots. Deleted files only free space when the last
# snapshot holding them is gone.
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

PREVIOUS_VERSIONS="${PREVIOUS_VERSIONS:-yes}"

# schedule|minute|hour|day-of-month|day-of-week (1 = Monday)
SCHEDULE=(
    "hourly|0|*|*|*"
    "daily|0|2|*|*"
    "weekly|0|3|*|1"
    "monthly|0|4|1|*"
)

OMV_NEW_UUID="fa4b1c66-ef79-11e5-87a0-0002b3a176b4"
MARK="nas-setup:"                     # comment prefix of jobs managed here
TEST_PREFIX="omvtest_"
SELFTEST_OK=/var/lib/nas-setup/snapjob-selftest-ok
SNAPJOBS_CREATED=/var/lib/nas-setup/snapjobs-created   # DATASET|PREFIX|EPOCH of jobs created here
PV_BEGIN="# nas-setup: previous versions (begin)"
PV_END="# nas-setup: previous versions (end)"
SNAP_TOOL=/usr/sbin/omv-zfs-snapshot          # the ZFS plugin's script that takes the snapshots
SNAP_TOOL_REAL="${SNAP_TOOL}.distrib"         # where it is while the stand-in (UTC names) is used
UTC_MARK="nas-setup: snapshot names in UTC"   # marks that stand-in

# Messages: progress, a problem that does not stop the step, stop with an error.
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for f in nas-lib.sh nas-conf.sh; do [[ -r "${SCRIPT_DIR}/${f}" ]] || die "${f} is missing next to this script."; done
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-lib.sh"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"   # (what is on the screen: nas_task, nas_talk)

[[ -n "$NAS_SCREEN" ]] || printf '%s\n' \
  '=================================================================' \
  ' Step 7: Automatic ZFS snapshots (OMV Snapshot Jobs)             ' \
  '================================================================='

# ------------------------------- Preflight ------------------------------------
nas_task "Looking at your shared folders"
[[ "$EUID" -eq 0 ]] || die "Run this script as root."
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
for cmd in zfs zpool jq python3 omv-rpc omv-confdbadm omv-salt comm; do
    command -v "$cmd" >/dev/null 2>&1 ||
        die "The program ${cmd} is missing. It belongs to Debian, OpenMediaVault or ZFS; steps 01 and 02 install them. Begin with step 01:
  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 01"
done
[[ -x "$SNAP_TOOL" || -x "$SNAP_TOOL_REAL" ]] ||
    die "The program that takes the snapshots is missing (${SNAP_TOOL}). It belongs to OpenMediaVault's ZFS plugin, openmediavault-zfs. Is that up to date? Install the updates (nas update), then run this step again."
[[ "$PREVIOUS_VERSIONS" == "yes" || "$PREVIOUS_VERSIONS" == "no" ]] || die "PREVIOUS_VERSIONS must be yes or no."
nas_conf_require
(( ${#DS_NAMES[@]} > 0 )) || die "There are no shared folders yet. Step 03 creates them:
  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 03"

# The snapshot plan: asked here (with a proposal per folder), saved in nas.conf.
if [[ -t 0 ]]; then
    nas_ask_snapshots
else
    nas_snap_proposal
fi
nas_task "Saving the snapshot plan"
nas_conf_save || die "Your snapshot plan could not be saved, so no snapshots were set up or changed. Is the disk or the storage full? This shows it: df -h"
nas_conf_require "$NAS_CONF_FILE"

POOL="$POOL_NAME"
zpool list -H "$POOL" >/dev/null 2>&1 || die "The encrypted storage (the pool '$POOL') is not there. Are all its disks connected? Restart the NAS, then start the setup again."
# dataset|schedule|keep   (one line = one Snapshot Job; prefix = "<schedule>_")
mapfile -t JOBS < <(nas_snap_jobs)
SELFTEST_DS="${APPS_DATASET:-${DS_NAMES[0]}}"

PLUGIN_VER="$(dpkg-query -W -f='${Version}' openmediavault-zfs 2>/dev/null || echo unknown)"

declare -A SCHED_OF=()
for s in "${SCHEDULE[@]}"; do SCHED_OF["${s%%|*}"]="$s"; done
for j in "${JOBS[@]}"; do
    IFS='|' read -r ds label keep <<<"$j"
    zfs list -H -o name "${POOL}/${ds}" >/dev/null 2>&1 || \
        die "The shared folder '${ds}' does not exist on the storage (dataset ${POOL}/${ds}). Step 03 creates it:
  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 03"
    [[ -n "${SCHED_OF[$label]:-}" ]] || die "No SCHEDULE entry for '${label}'."
    [[ "$keep" =~ ^[1-9][0-9]*$ ]] || die "Invalid keep '${keep}' in '${j}'."
done
if (( ${#JOBS[@]} > 0 )); then
    log "${#JOBS[@]} snapshot job(s) in the plan."
else
    log "The plan has no snapshots: no jobs are set up, those of earlier runs are removed (their snapshots stay)."
    nas_note "You chose no snapshots: files that are deleted or overwritten cannot
be brought back. Snapshots from before stay. (To delete them: web page
of the NAS, Storage > zfs > Snapshots.)
Change it any time: nas snapshots"
fi

# --------------------------------- Helpers ------------------------------------
# lint: direct-ok rpc ARGS: omv-rpc as admin (this step's short form of nas_rpc)
rpc() { omv-rpc -u admin "$@"; }

# Print OMV's snapshot jobs (all of them, as a JSON list). Stops the step when
# they cannot be read: with an empty list instead, jobs would be created twice.
# (Inside $( ) or a pipe, die ends only that part: its exit code stops the rest.)
read_jobs() {
    local j
    j="$(omv-confdbadm read conf.service.zfs.snapshotjob 2>/dev/null)" &&
        jq -ce 'if type == "array" then . elif type == "object" then [.] else error("no list") end' <<<"$j" 2>/dev/null ||
        die "Could not read OpenMediaVault's list of snapshot jobs. Run this step again. If that does not help, this shows the reason:
  omv-confdbadm read conf.service.zfs.snapshotjob"
}

job_uuid() {   # job_uuid DATASET PREFIX: the job managed here (comment "nas-setup:")
    read_jobs | jq -r --arg d "$1" --arg p "$2" --arg m "$MARK" \
        '[.[] | select(.dataset == $d and .prefix == $p and ((.comment // "") | startswith($m))) | .uuid][0] // empty'
}

own_job() {   # own_job DATASET PREFIX: is there a job of your own (no "nas-setup:" comment) with that prefix?
    local jobs
    jobs="$(read_jobs)" || exit 1   # (asked in a condition, where set -e does not stop)
    jq -e --arg d "$1" --arg p "$2" --arg m "$MARK" \
        'any(.[]; .dataset == $d and .prefix == $p and (((.comment // "") | startswith($m)) | not))' <<<"$jobs" >/dev/null
}

payload() {   # payload UUID ENABLE DATASET PREFIX KEEP MIN HOUR DOM DOW COMMENT
    jq -cn --arg uuid "$1" --argjson enable "$2" --arg ds "$3" --arg prefix "$4" \
        --argjson keep "$5" --arg min "$6" --arg hour "$7" --arg dom "$8" --arg dow "$9" \
        --arg comment "${10}" \
        '{uuid:$uuid, enable:$enable, dataset:$ds, prefix:$prefix,
          retention:$keep, retentionunit:"count", recursive:false,
          execution:"exactly", minute:[$min], hour:[$hour], dayofmonth:[$dom],
          month:["*"], dayofweek:[$dow], everynminute:false, everynhour:false,
          everyndayofmonth:false, sendemail:false, emailonerror:false,
          comment:$comment}'
}

snaps_of() {   # snaps_of DATASET -> snapshot names of that dataset only
    zfs list -H -t snapshot -o name -s name -d 1 "$1" 2>/dev/null || true
}

run_job() {   # run_job UUID (retries once if a snapshot of the same name exists)
    local out
    if out="$(rpc Zfs runSnapshotJob "{\"uuid\":\"$1\"}" 2>&1)"; then return 0; fi
    if [[ "$out" == *"exists"* ]]; then
        log "    snapshot name already taken this minute; waiting 61 s..."
        sleep 61
        rpc Zfs runSnapshotJob "{\"uuid\":\"$1\"}" >/dev/null 2>&1 && return 0
    fi
    log "runSnapshotJob failed: ${out}"   # (what it means, the callers say)
    return 1
}

destroy_prefixed() {   # destroy_prefixed DATASET PREFIX
    local s
    for s in $(snaps_of "$1"); do
        [[ "$s" == "$1@$2"* ]] && zfs destroy "$s"
    done
    return 0
}

# --------------------------- 1. Pruning self-test -----------------------------
selftest() {
    local ds="${POOL}/${SELFTEST_DS}" before after missing prefix n uuid i ok=1
    if [[ -e "$SELFTEST_OK" ]] && grep -q "plugin=${PLUGIN_VER}\$" "$SELFTEST_OK"; then
        log "Pruning self-test passed on $(cat "$SELFTEST_OK"); skipping it."
        return 0
    fi
    if [[ -e "$SELFTEST_OK" ]]; then
        log "The ZFS plugin changed since the last pruning self-test (now ${PLUGIN_VER}); testing again."
    fi
    nas_task "Testing the automatic snapshots"
    log "Self-test: does 'Keep' prune only its own prefix? (temporary job on ${ds})"
    before="$(snaps_of "$ds")"
    # A prefix that no snapshot has yet: the test job prunes, and the cleanup
    # below destroys, only what this test made.
    prefix="${TEST_PREFIX}$(date +%s)"
    [[ "$before" != *"@${prefix}"* ]] || die "A snapshot of ${ds} already begins with ${prefix}; nothing was changed. Run this step again."

    rpc Zfs setSnapshotJob "$(payload "$OMV_NEW_UUID" false "$ds" "$prefix" 2 0 0 1 '*' "${MARK} temporary self-test")" >/dev/null \
        || die "OpenMediaVault refused the test of the automatic snapshots, so none were set up; nothing was changed. The technical log says why."
    uuid="$(job_uuid "$ds" "$prefix")"
    [[ -n "$uuid" ]] || die "The automatic snapshots could not be tested (OpenMediaVault took the test job, but does not list it), so none were set up."

    for i in 1 2 3; do
        run_job "$uuid" || { ok=0; break; }
        sleep 2
    done
    n="$(snaps_of "$ds" | grep -c "@${prefix}" || true)"
    after="$(snaps_of "$ds")"
    missing="$(comm -23 <(sort <<<"$before") <(sort <<<"$after"))"

    # (The job last: if this is interrupted, the job still names the snapshots.)
    destroy_prefixed "$ds" "$prefix"
    # (If this fails, part 2 or the next run tries it again.)
    rpc Zfs deleteSnapshotJob "{\"uuid\":\"${uuid}\"}" >/dev/null 2>&1 || log "The test job ${uuid} could not be deleted yet; it is switched off."

    (( ok == 1 )) || die "The test of the automatic snapshots did not work, so none were set up. The technical log says why."
    if [[ -n "$missing" ]]; then   # (all names in the log: they can be many)
        log "The test job DELETED snapshots of other jobs: ${missing//$'\n'/ }."
        die "The test of the automatic snapshots found a fault: it DELETED $(grep -c '' <<<"$missing") snapshot(s) of other jobs; the technical log names them. To protect your data, no snapshot jobs were set up. It can be a coincidence: their own jobs ran during the test and removed them as usual. If each of them has a new snapshot with the same beginning, run this step again. This command lists them:
  zfs list -t snapshot ${ds}"
    fi
    [[ "$n" -eq 2 ]] || die "The test of the automatic snapshots found a fault: the ZFS plugin of OpenMediaVault kept ${n} snapshots where 2 were asked for. To protect your data, no snapshot jobs were set up."
    install -d -m 0700 "${SELFTEST_OK%/*}"
    printf '%s plugin=%s\n' "$(date '+%F %T')" "$PLUGIN_VER" > "$SELFTEST_OK"
    log "Self-test passed: keep=2 left 2 snapshots, no other snapshot touched."
}
if (( ${#JOBS[@]} > 0 )); then selftest; fi

# ------------------------- 2. Create/update the jobs --------------------------
# When a job was created: 'nas check' reports a job that has no snapshot yet as
# overdue only once its first run should have happened (weekly: the next
# Monday, monthly: the 1st), not right after the setup.
record_created() {   # record_created DATASET PREFIX
    local tmp
    install -d -m 0700 "${SNAPJOBS_CREATED%/*}"
    tmp="$(mktemp "${SNAPJOBS_CREATED}.XXXXXX")" || return 0
    {
        if [[ -f "$SNAPJOBS_CREATED" ]]; then
            awk -F'|' -v d="$1" -v p="$2" '!($1 == d && $2 == p)' "$SNAPJOBS_CREATED" || true
        fi
        printf '%s|%s|%s\n' "$1" "$2" "$(date +%s)"
    } > "$tmp"
    chmod 0600 "$tmp"
    mv -f "$tmp" "$SNAPJOBS_CREATED" || rm -f "$tmp"
}
nas_task "Applying the snapshot plan"
declare -A WANTED=()
for j in "${JOBS[@]}"; do
    IFS='|' read -r ds label keep <<<"$j"
    IFS='|' read -r _ min hour dom dow <<<"${SCHED_OF[$label]}"
    d="${POOL}/${ds}"; p="${label}_"
    uuid="$(job_uuid "$d" "$p")"
    # A job of your own with that prefix stays as it is: two jobs with one
    # prefix would prune each other's snapshots.
    if [[ -z "$uuid" ]] && own_job "$d" "$p"; then
        warn "A snapshot job of your own has the prefix of a job of the plan:
  ${d} ${p}
It stays as it is, and the ${label} snapshots of the plan were NOT set
up for this folder. To have both: give your job another prefix in the
web page of the NAS (Storage > zfs > Snapshot Jobs), then run:
  nas snapshots"
        continue
    fi
    WANTED["${d}|${p}"]=1
    rpc Zfs setSnapshotJob "$(payload "${uuid:-$OMV_NEW_UUID}" true "$d" "$p" "$keep" "$min" "$hour" "$dom" "$dow" "${MARK} ${label}, keep ${keep}")" >/dev/null \
        || die "OpenMediaVault refused the ${label} snapshots of the shared folder '${ds}' (${d}). The technical log says why."
    if [[ -n "$uuid" ]]; then
        log "  ${d}  ${label}  keep ${keep}  (updated)"
    else
        log "  ${d}  ${label}  keep ${keep}  (created)"
        record_created "$d" "$p"
    fi
done

# Remove managed jobs that are no longer wanted (their snapshots are kept). The
# job of an interrupted self-test goes with its snapshots.
omv_jobs="$(read_jobs)"
while IFS='|' read -r uuid d p; do
    [[ -n "$uuid" && -z "${WANTED["${d}|${p}"]:-}" ]] || continue
    why="no longer in the plan; its snapshots stay"
    # (The test job of an older version has the bare prefix omvtest_: if a job of
    # your own uses that too, the snapshots may be yours and stay.)
    if [[ "$p" == "$TEST_PREFIX"* ]] && ! own_job "$d" "$p"; then
        destroy_prefixed "$d" "${p}-"
        why="left by an interrupted self-test, with its snapshots"
    fi
    if rpc Zfs deleteSnapshotJob "{\"uuid\":\"${uuid}\"}" >/dev/null; then
        log "  removed job ${d} ${p} (${why})"
    elif [[ "$p" == "$TEST_PREFIX"* ]]; then
        warn "A test job of this step could not be deleted:
  ${d} ${p}
It is switched off and does no harm. You can delete it in the web
page of the NAS: Storage > zfs > Snapshot Jobs"
    else
        warn "This snapshot job is not in your plan any more, but it could not be
removed:
  ${d} ${p}
It goes on taking snapshots. Delete it in the web page of the NAS:
Storage > zfs > Snapshot Jobs"
    fi
done < <(jq -r --arg m "$MARK" '.[] | select((.comment // "") | startswith($m)) | "\(.uuid)|\(.dataset)|\(.prefix)"' <<<"$omv_jobs")

# --------------------------- 3. Deploy and confirm ----------------------------
STATES=()
declare -A SEEN=()
while IFS= read -r f; do
    s="${f#/srv/salt/omv/deploy/}"; s="${s%%/*}"
    [[ -n "$s" && -z "${SEEN[$s]:-}" ]] || continue
    SEEN[$s]=1; STATES+=("$s")
done < <(grep -rlis snapshotjob /srv/salt/omv/deploy 2>/dev/null || true)
(( ${#STATES[@]} > 0 )) || STATES=(zfs)
for s in "${STATES[@]}"; do
    # (If it fails: the check of the jobs or nas_apply_pending, at the end, says so.)
    omv-salt deploy run "$s" >/dev/null 2>&1 || log "omv-salt deploy run ${s} failed."
done

CRON_TEXT=""
for f in /etc/cron.d/* /var/lib/openmediavault/cron.d/*; do
    [[ -f "$f" ]] && CRON_TEXT+="$(cat "$f" 2>/dev/null || true)"$'\n'
done
unconfirmed=0
for key in "${!WANTED[@]}"; do
    d="${key%%|*}"; p="${key#*|}"; uuid="$(job_uuid "$d" "$p")"; found=0
    while IFS= read -r line; do
        [[ "$line" == \#* ]] && continue
        # (the dataset as a whole name: the line of tank/photos2 is not the one of tank/photos)
        # (OMV 8's ZFS plugin writes "omv-zfs-snapshot tank/photos daily_ 31 0":
        # the dataset as a word of its own and the prefix, without the uuid.)
        if [[ -n "$uuid" && "$line" == *"$uuid"* ]] ||
           [[ "$line" =~ (^|[^A-Za-z0-9_.:/-])"$d"([^A-Za-z0-9_.:/-]|$) && "$line" == *"$p"* ]]; then
            found=1
            break
        fi
    done <<<"$CRON_TEXT"
    (( found )) || { log "Not found in /etc/cron.d yet: ${d} ${p}"; unconfirmed=$((unconfirmed + 1)); }
done
if (( unconfirmed > 0 )); then
    die "${unconfirmed} snapshot job(s) are saved, but the NAS does not run them yet. Open the web page of the NAS and apply the yellow banner, then run this step again."
fi
if (( ${#WANTED[@]} > 0 )); then log "All ${#WANTED[@]} jobs are scheduled."; fi

# ------------------ 4. Previous Versions for SMB clients ----------------------
# Samba's shadow_copy2 shows ZFS snapshots as "Previous Versions". It needs the
# exact timestamp format of the snapshot names, which the ZFS plugin chooses.
# Snapshot names are <schedule>_<timestamp>. shadow_copy2 splits a name at the
# first "shadow:delimiter" (here "_"), matches the part before it against
# "shadow:snapprefix" and parses the rest - starting AT the delimiter - with
# "shadow:format"; that is why the format begins with "_".
derive_format() {   # derive_format STAMP -> strftime format (digits become %Y %m %d %H %M %S in order)
    local s="$1" out="" i=0 tok=0 ch part w
    local -a names=(%Y %m %d %H %M %S) widths=(4 2 2 2 2 2)
    while (( i < ${#s} )); do
        ch="${s:i:1}"
        if [[ "$ch" == [0-9] ]]; then
            (( tok < 6 )) || return 1
            w="${widths[tok]}"; part="${s:i:w}"
            [[ ${#part} -eq $w && "$part" != *[!0-9]* ]] || return 1
            out+="${names[tok]}"; i=$((i + w)); tok=$((tok + 1))
        else
            [[ "$ch" == [A-Za-z%] ]] && return 1      # letters (e.g. a time zone) are not supported
            out+="$ch"; i=$((i + 1))
        fi
    done
    (( tok >= 3 )) || return 1
    printf '%s' "$out"
}

# In which time does a name carry its time? The plugin takes the time just
# before the snapshot, so it is compared with the creation time +-5 s (+-60 s).
# Where UTC and the local time are the same, the answer is UTC.
stamp_zone() {   # stamp_zone EPOCH STAMP FORMAT -> "utc T" or "local T" (T: the time in the name)
    local off t
    for off in 0 -1 -2 -3 -4 -5 1 2 3 4 5 -60 60; do
        t=$(($1 + off))
        if [[ "$(date -u -d "@${t}" +"$3")" == "$2" ]]; then echo "utc ${t}"; return 0; fi
        if [[ "$(date -d "@${t}" +"$3")" == "$2" ]]; then echo "local ${t}"; return 0; fi
    done
    return 1
}

verify_format() {   # verify_format SNAPSHOT STAMP FORMAT -> prints yes (local time) or no (UTC)
    local epoch z
    epoch="$(zfs get -Hp -o value creation "$1" 2>/dev/null || true)"
    [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
    z="$(stamp_zone "$epoch" "$2" "$3")" || return 1
    if [[ "$z" == local* ]]; then echo yes; else echo no; fi
}

sample_snapshot() {   # prints "SNAPSHOT|LABEL" of one snapshot made by a managed job
    local j ds label keep s
    for j in "${JOBS[@]}"; do
        IFS='|' read -r ds label keep <<<"$j"
        while IFS= read -r s; do
            if [[ "$s" == "${POOL}/${ds}@${label}_"* ]]; then echo "${s}|${label}"; return 0; fi
        done < <(snaps_of "${POOL}/${ds}")
    done
    return 1
}

# Snapshot names in UTC. Samba reads the time in a name as UTC (shadow:localtime
# = no, see above), the plugin's script names snapshots with the local time.
# So that script runs through a stand-in with TZ=UTC, for cron and the web
# UI's Run alike. dpkg-divert moves the script to .distrib: package updates
# go there and leave the stand-in.
LOCAL_NAMES=""   # 1: some names stay in local time (previous_versions says what that means)
utc_names() {
    local to tmp
    to="$(dpkg-divert --truename "$SNAP_TOOL" 2>/dev/null || true)"
    if [[ "$to" != "$SNAP_TOOL" && "$to" != "$SNAP_TOOL_REAL" ]]; then
        log "${SNAP_TOOL} is diverted elsewhere (${to:-?}): snapshot names stay in local time."
        LOCAL_NAMES=1
        return 0
    fi
    if [[ "$to" == "$SNAP_TOOL" ]] &&
       ! dpkg-divert --quiet --local --rename --divert "$SNAP_TOOL_REAL" --add "$SNAP_TOOL"; then
        log "dpkg-divert did not divert ${SNAP_TOOL}: snapshot names stay in local time."
        LOCAL_NAMES=1
        return 0
    fi
    if ! grep -qsF "$UTC_MARK" "$SNAP_TOOL"; then
        tmp="$(mktemp "${SNAP_TOOL}.XXXXXX")" || { utc_undo; return 0; }
        cat > "$tmp" <<EOF && chmod 0755 "$tmp" && mv -f "$tmp" "$SNAP_TOOL" || { rm -f "$tmp"; utc_undo; return 0; }
#!/bin/sh
# ${UTC_MARK}
# Written by step 07 of the NAS setup for Windows "Previous Versions" (Samba
# reads the time in a snapshot's name as UTC). The ZFS plugin's script is
# ${SNAP_TOOL_REAL}; package updates replace that file.
TZ=UTC
export TZ
exec "${SNAP_TOOL_REAL}" "\$@"
EOF
        log "Snapshot names in UTC from now on: the ZFS plugin's script (now ${SNAP_TOOL_REAL}) runs through a stand-in with TZ=UTC."
    fi
    rename_to_utc
}

# The stand-in could not be written: the ZFS plugin's script goes back in its
# place, or cron and the web UI would find no script there. (dpkg-divert does
# not move it back over a file that is there.)
utc_undo() {
    if [[ ! -e "$SNAP_TOOL" ]] && dpkg-divert --quiet --local --rename --remove "$SNAP_TOOL"; then
        log "Could not write ${SNAP_TOOL}: the ZFS plugin's script is back in its place; snapshot names stay in local time."
        LOCAL_NAMES=1
    else
        nas_note "WARNING: perhaps NO snapshots are taken at the moment. The program
that takes them could not be put in its place:
  ${SNAP_TOOL}
(It is ${SNAP_TOOL_REAL} now.)
Is the disk full? This shows it: df -h /
Then run: nas snapshots"
    fi
}

# Snapshots of the schedules above named in local time before get their UTC
# name: the same snapshot, only the time in its name changes.
rename_to_utc() {
    local ds name creation short label stamp fmt z i n=0 progress=1
    local -a olds=() news=()
    local -A taken=()
    for ds in "${DS_NAMES[@]}"; do
        while IFS=$'\t' read -r name creation; do
            taken[$name]=1
            short="${name#*@}"; label="${short%%_*}"; stamp="${short#*_}"
            # (-n "$label": a name made by hand that begins with "_" has none,
            # and an empty array subscript is an error of bash.)
            [[ "$short" == *_* && -n "$label" && -n "${SCHED_OF[$label]:-}" ]] || continue
            fmt="$(derive_format "$stamp")" || continue
            z="$(stamp_zone "$creation" "$stamp" "$fmt")" || continue
            [[ "$z" == local* ]] || continue
            olds+=("$name"); news+=("${name%@*}@${label}_$(date -u -d "@${z#* }" +"$fmt")")
        done < <(zfs list -Hp -t snapshot -o name,creation -s creation -d 1 "${POOL}/${ds}" 2>/dev/null || true)
    done
    # Hourly names are an hour apart: a new name may still be the old name of
    # another snapshot of the list, so this goes in rounds until none moves.
    while (( progress )); do
        progress=0
        for i in "${!olds[@]}"; do
            [[ -z "${taken[${news[i]}]:-}" ]] || continue
            zfs rename "${olds[i]}" "${news[i]}" >/dev/null 2>&1 || continue
            taken[${olds[i]}]=""; taken[${news[i]}]=1
            unset 'olds[i]' 'news[i]'; n=$((n + 1)); progress=1
        done
    done
    (( n == 0 )) || log "${n} snapshot(s) got their UTC name (the same snapshots, only the time in the name changed)."
    if (( ${#olds[@]} > 0 )); then
        log "${#olds[@]} snapshot(s) keep their name in local time (zfs rename failed or the new name is taken): Windows shows them shifted."
        LOCAL_NAMES=1
    fi
}

# Previous Versions off: the plugin's own script back in its place (from now
# on names in local time; the existing snapshots keep their names).
no_utc_names() {
    [[ "$(dpkg-divert --truename "$SNAP_TOOL" 2>/dev/null)" == "$SNAP_TOOL_REAL" ]] || return 0
    if dpkg-divert --quiet --local --no-rename --remove "$SNAP_TOOL" && mv -f "$SNAP_TOOL_REAL" "$SNAP_TOOL"; then
        log "Snapshot names in local time again: the ZFS plugin's own script is back in ${SNAP_TOOL}."
    else
        warn "The names of new snapshots keep their time in UTC: the ZFS plugin's
own script could not be put back (${SNAP_TOOL}).
That does no harm: snapshots are taken all the same."
    fi
}

# Every option of the share is sent back unchanged, only the extra options
# differ. Which fields setShare accepts is read from OMV's own datamodel; the
# list below (the fields of OMV 8) is only used if that cannot be read.
SHARE_FIELDS=(uuid enable sharedfolderref comment guest readonly browseable recyclebin
              recyclemaxsize recyclemaxage hidedotfiles inheritacls inheritpermissions
              easupport storedosattributes hostsallow hostsdeny audit macoscompat
              timemachine timemachinemaxsize transportencryption followsymlinks
              widelinks extraoptions)

set_share_options() {   # set_share_options ROW NEW-EXTRAOPTIONS
    local pl
    if pj schema rpc.smb.setshare </dev/null; then
        pl="$(pj fit rpc.smb.setshare <<<"$1" | pj set s:extraoptions "$2")" || return 1
    else
        pl="$(pj pick "${SHARE_FIELDS[@]}" <<<"$1" | pj set s:extraoptions "$2")" || return 1
    fi
    rpc SMB setShare "$pl" >/dev/null 2>&1
}

PV_STATE="not configured"
# Windows "Previous Versions": add (want=yes) or remove (want=no) the Samba
# settings that show the snapshots, on every share whose folder has them.
previous_versions() {
    local want="$1" sample snap label stamp fmt lt j ds keep lbl block sf_json smb_json sf row old rest new
    local changed_names="" shares=0 with_pv=0 pv what blocked="" refused=""
    local -a changed_rows=()

    block=""
    # No snapshots at all: nothing to show, so the settings come off every share.
    if [[ "$want" == "yes" ]] && (( ${#JOBS[@]} == 0 )); then want="none"; fi
    if [[ "$want" == "yes" ]]; then
        nas_task "Showing earlier versions in Windows"
        if [[ -z "$(find /usr/lib -name 'shadow_copy2.so' -print -quit 2>/dev/null)" ]]; then
            PV_STATE="skipped: a part of Samba is not installed (the module shadow_copy2)"; return 0
        fi
        utc_names
        sample="$(sample_snapshot || true)"
        if [[ -z "$sample" ]]; then
            # No snapshot yet (fresh installation): take one now with the first job.
            IFS='|' read -r ds lbl keep <<<"${JOBS[0]}"
            log "Taking one snapshot now (${POOL}/${ds} ${lbl}) to learn the plugin's snapshot name format..."
            uuid="$(job_uuid "${POOL}/${ds}" "${lbl}_")"   # (on its own line: an unreadable job list stops the step)
            run_job "$uuid" || true
            for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
                sample="$(sample_snapshot || true)"
                [[ -z "$sample" ]] || break
                sleep 1
            done
            if [[ -z "$sample" ]]; then
                PV_STATE="skipped: there is no snapshot yet, and none could be taken now"
                return 0
            fi
        fi
        snap="${sample%|*}"; label="${sample##*|}"
        stamp="${snap#*@"${label}"_}"
        if ! fmt="$(derive_format "$stamp")"; then
            PV_STATE="skipped: the time in the snapshot names has an unknown form (${snap#*@})"; return 0
        fi
        if ! lt="$(verify_format "$snap" "$stamp" "$fmt")"; then
            PV_STATE="skipped: the time in a snapshot's name is not the time it was taken (${snap#*@}, read as ${fmt})"; return 0
        fi
        log "Snapshot names: <schedule>_${fmt} ($( [[ "$lt" == yes ]] && echo "local time" || echo UTC )), verified with ${snap}."
        # Always "shadow:localtime = no". With shadow:snapprefix, Samba (4.22
        # tested) lists the versions with the right times, but looks a chosen
        # version up with its time converted to local time once more: with
        # "yes" a version opened from the snapshot taken one or two hours later
        # (or not at all). With "no" every version opens from its own snapshot
        # and the names are read as UTC - hence the stand-in above. Names still
        # in local time (no stand-in possible) are shown shifted.
        if [[ "$lt" == "yes" || -n "$LOCAL_NAMES" ]]; then
            log "Previous Versions: Windows shows the snapshot times shifted by the time zone's offset from UTC (now $(date +%:z)); each version opens from its own snapshot."
            nas_note "Windows may show the times of earlier versions (\"Previous Versions\")
shifted by your time zone (now $(date +%:z)): the names of the snapshots
could not be adjusted. The versions themselves are right. To try it
again: nas snapshots"
        fi
        block="$(printf '%s\n' "$PV_BEGIN" \
            "vfs objects = shadow_copy2" \
            "shadow:snapdir = .zfs/snapshot" \
            "shadow:sort = desc" \
            "shadow:snapprefix = ^[a-z][a-z]*\$" \
            "shadow:delimiter = _" \
            "shadow:format = _${fmt}" \
            "shadow:localtime = no" \
            "$PV_END")"
    else
        no_utc_names
    fi

    # Every dataset of nas.conf: shares with snapshots get the block; the block is
    # removed from shares whose dataset has no snapshots (any more).
    sf_json="$(omv-confdbadm read conf.system.sharedfolder 2>/dev/null || true)"
    smb_json="$(rpc SMB getShareList '{"start":0,"limit":1000,"sortfield":"sharedfoldername","sortdir":"ASC"}' 2>/dev/null || true)"
    [[ -n "$sf_json" && -n "$smb_json" ]] || { PV_STATE="skipped: OpenMediaVault's list of shares could not be read"; return 0; }

    for ds in "${DS_NAMES[@]}"; do   # no name twice: nas_conf_load refuses such a file
        sf="$(pj find name "$ds" <<<"$sf_json" 2>/dev/null | pj get uuid 2>/dev/null || true)"
        [[ -n "$sf" ]] || continue
        row="$(pj find sharedfolderref "$sf" <<<"$smb_json" 2>/dev/null || true)"
        [[ -n "$row" ]] || continue                      # not shared over SMB
        old="$(pj get extraoptions <<<"$row" 2>/dev/null || true)"
        old="${old//$'\r'/}"
        rest="$(awk -v b="$PV_BEGIN" -v e="$PV_END" '$0 == b { skip = 1; next } $0 == e { skip = 0; next } !skip' <<<"$old")"
        has_snaps=0
        for j in "${JOBS[@]}"; do [[ "${j%%|*}" == "$ds" ]] && has_snaps=1; done
        # A share that sets 'vfs objects' some other way gets no block, and a
        # block it has from an earlier run comes off: two 'vfs objects' lines
        # in one share do not work together.
        pv=0; new="$rest"
        what="not added"; [[ "$rest" == "$old" ]] || what="removed"
        if [[ -n "$block" && $has_snaps -eq 1 ]]; then
            shares=$((shares + 1))
            if grep -qi 'vfs objects' <<<"$rest"; then
                log "Share ${ds}: its extra options already set 'vfs objects'; Previous Versions ${what} there."
                blocked+="${blocked:+, }${ds}"
            elif [[ "$(pj get recyclebin <<<"$row" 2>/dev/null || echo false)" == "true" || \
                    "$(pj get audit <<<"$row" 2>/dev/null || echo false)" == "true" || \
                    "$(pj get macoscompat <<<"$row" 2>/dev/null || echo false)" == "true" || \
                    "$(pj get timemachine <<<"$row" 2>/dev/null || echo false)" == "true" ]]; then
                log "Share ${ds}: recycle bin, audit, macOS compatibility or Time Machine is enabled (they use 'vfs objects' themselves); Previous Versions ${what} there."
                blocked+="${blocked:+, }${ds}"
            else
                pv=1; new="${rest:+${rest}$'\n'}${block}"
            fi
        fi
        if [[ "$new" == "$old" ]]; then
            with_pv=$((with_pv + pv))
            continue
        fi
        if set_share_options "$row" "$new"; then
            changed_rows+=("$row"); changed_names+="${changed_names:+, }${ds}"
            with_pv=$((with_pv + pv))
        else
            log "Share ${ds}: OMV refused the changed extra options."
            refused+="${refused:+, }${ds}"
        fi
    done
    if [[ -n "$blocked" ]]; then
        nas_note "Windows shows no earlier versions (\"Previous Versions\") for:
  ${blocked}
There, another option needs the same place in Samba: recycle bin,
audit, macOS support, Time Machine or an extra option 'vfs objects'.
The snapshots are set up all the same, and this brings a file back:
  nas restore <file or folder>"
    fi
    if [[ -n "$refused" ]]; then
        nas_note "OpenMediaVault refused to change these shared folders:
  ${refused}
So Windows shows their earlier versions (\"Previous Versions\") as
before, or not at all. Their snapshots are not affected, and this
brings a file back:
  nas restore <file or folder>
To try it again: nas snapshots"
    fi

    if (( ${#changed_rows[@]} > 0 )); then
        # (The check that follows and nas_apply_pending, at the end, see whether it worked.)
        omv-salt deploy run samba >/dev/null 2>&1 || log "omv-salt deploy run samba failed."
        if ! testparm -s >/dev/null 2>&1 || ! systemctl is-active --quiet smbd; then
            log "Samba did not accept the new share options; restoring the previous ones."
            for row in "${changed_rows[@]}"; do
                old="$(pj get extraoptions <<<"$row" 2>/dev/null || true)"
                set_share_options "$row" "$old" || true
            done
            omv-salt deploy run samba >/dev/null 2>&1 || true
            PV_STATE="FAILED and reverted: Samba did not accept the new settings"
            return 0
        fi
    fi
    if [[ -n "$block" ]]; then
        if (( shares == 0 )); then
            PV_STATE="not needed: no folder with snapshots is shared"
        else
            PV_STATE="enabled on ${with_pv} of ${shares} shares${changed_names:+ (updated now: ${changed_names})}"
        fi
    elif [[ "$want" == "none" ]]; then
        PV_STATE="not needed: the plan has no snapshots${changed_names:+ (removed from: ${changed_names})}"
    else
        PV_STATE="disabled${changed_names:+ (removed from: ${changed_names})}"
    fi
}
previous_versions "$PREVIOUS_VERSIONS"
log "Previous Versions (SMB): ${PV_STATE}"
PV_SHORT="${PV_STATE%% (*}"   # for the closing text
if [[ "$PV_STATE" == skipped:* || "$PV_STATE" == FAILED* ]]; then
    PV_SHORT="not set up: see the message about it"
    nas_note "Earlier versions of your files in Windows (right-click > Properties >
Previous Versions) could not be set up. The reason:
  ${PV_STATE#*: }
Whether the snapshots of the plan are taken, nas check shows. A file
comes back without Windows, too: nas restore <file or folder>
To try it again for Windows: nas snapshots"
fi

# ----------------- 5. Snapshots missed while the NAS was off -------------------
CATCHUP_BIN=/usr/local/sbin/nas-snapshot-catchup
CATCHUP_UNIT=/etc/systemd/system/nas-snapshot-catchup      # .service (at boot), .timer (hourly)
catchup() {
    if (( ${#JOBS[@]} == 0 )); then
        [[ -e "${CATCHUP_UNIT}.service" ]] || return 0
        systemctl disable --now nas-snapshot-catchup.timer nas-snapshot-catchup.service >/dev/null 2>&1 || true
        rm -f "${CATCHUP_UNIT}.service" "${CATCHUP_UNIT}.timer" "$CATCHUP_BIN"
        systemctl daemon-reload >/dev/null 2>&1 || true
        log "No snapshot jobs: the catch-up of missed snapshots is removed."
        return 0
    fi
    cat > "$CATCHUP_BIN" <<'EOF'
#!/bin/bash
# nas-snapshot-catchup - written by step 07 of the NAS setup.
# cron skips a snapshot job whose time passes while the NAS is off, asleep or a
# VM in a saved state. This runs each such job of the setup once - after every
# start and hourly at :30 - through the ZFS plugin, like Run in the web UI, so
# the name and the pruning are the plugin's own. A job counts as missed when
# its last scheduled time has no snapshot of its own (and the job is older).
# Log: journalctl -u nas-snapshot-catchup
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
set -uo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CREATED=/var/lib/nas-setup/snapjobs-created      # DATASET|PREFIX|EPOCH (step 07)
NOW="${NAS_NOW:-$(date +%s)}"                     # NAS_NOW: for tests only

last_due() {   # last_due MIN HOUR DOM DOW (cron: a number or *) -> the last scheduled time up to now
    python3 -I - "$NOW" "$@" <<'PY'
import sys, datetime as dt
now = dt.datetime.fromtimestamp(int(sys.argv[1]))
mi, ho, dom, dow = sys.argv[2:6]
for back in range(63):
    day = (now - dt.timedelta(days=back)).date()
    if dom != "*" and day.day != int(dom): continue
    if dow != "*" and day.isoweekday() % 7 != int(dow) % 7: continue
    for h in ([int(ho)] if ho != "*" else range(23, -1, -1)):
        t = dt.datetime(day.year, day.month, day.day, h, 0 if mi == "*" else int(mi))
        if t <= now:
            print(int(t.timestamp())); sys.exit(0)
sys.exit(1)
PY
}

jobs="$(omv-confdbadm read conf.service.zfs.snapshotjob 2>/dev/null | jq -r '
    def one: (if type == "array" then .[0] else . end) // "*" | tostring;
    (if type == "array" then . else [.] end)[]
    | select((.enable | tostring) == "true" or (.enable | tostring) == "1")
    | select((.comment // "") | startswith("nas-setup:") and (contains("self-test") | not))
    | [.uuid, .dataset, .prefix, (.minute | one), (.hour | one), (.dayofmonth | one), (.dayofweek | one)]
    | join("|")' 2>/dev/null)" || exit 0
failed=0
while IFS='|' read -r uuid ds pfx mi ho dom dow; do
    [[ -n "$uuid" ]] && zfs list -H -o name "$ds" >/dev/null 2>&1 || continue
    due="$(last_due "$mi" "$ho" "$dom" "$dow")" || continue
    (( NOW - due >= 300 )) || continue            # cron's turn right now
    newest="$(zfs list -Hp -t snapshot -o name,creation -s creation -d 1 "$ds" 2>/dev/null |
              awk -v p="@${pfx}" 'index($1, p) { t = $2 } END { print t }')"
    if [[ -n "$newest" ]]; then
        (( newest >= due )) && continue
    else                                          # none yet: only if the job is older than that time
        created="$(awk -F'|' -v d="$ds" -v p="$pfx" '$1 == d && $2 == p { t = $3 } END { print t }' "$CREATED" 2>/dev/null)"
        [[ "$created" =~ ^[0-9]+$ ]] && (( created >= due )) && continue
    fi
    if out="$(omv-rpc -u admin Zfs runSnapshotJob "{\"uuid\":\"${uuid}\"}" 2>&1)"; then
        echo "Missed snapshot taken now: ${ds} ${pfx%_} (due $(date -d "@${due}" '+%F %H:%M'))"
    else
        echo "Could not take the missed snapshot ${ds} ${pfx%_}: ${out}" >&2; failed=1
    fi
done <<<"$jobs"
exit "$failed"
EOF
    chmod 0755 "$CATCHUP_BIN"
    cat > "${CATCHUP_UNIT}.service" <<EOF
[Unit]
Description=NAS: take the snapshots missed while the NAS was off (step 07)
After=zfs-mount.service openmediavault-engined.service time-sync.target
# Before the phone's daily check, which would report them as overdue.
Before=nas-notify.service

[Service]
Type=oneshot
ExecStart=${CATCHUP_BIN}
Nice=10

[Install]
WantedBy=multi-user.target
EOF
    cat > "${CATCHUP_UNIT}.timer" <<'EOF'
[Unit]
Description=NAS: hourly check for missed snapshots (after a resume or a clock change)

[Timer]
OnCalendar=*-*-* *:30:00

[Install]
WantedBy=timers.target
EOF
    if systemctl daemon-reload >/dev/null 2>&1 &&
       systemctl enable nas-snapshot-catchup.service nas-snapshot-catchup.timer >/dev/null 2>&1 &&
       systemctl start nas-snapshot-catchup.timer >/dev/null 2>&1; then
        log "Missed snapshots (the NAS off or asleep at the time) are taken after each start and checked hourly."
    else
        warn "Snapshots that fall into a time when the NAS is off are not made up
for later: the helper for that (nas-snapshot-catchup) could not be
switched on. All other snapshots are taken.
To try it again: nas snapshots"
    fi
}
nas_task "Finishing the snapshot setup"
catchup

# Anything still waiting behind OMV's yellow banner.
nas_apply_pending || true

# --------------------------------- Report -------------------------------------
echo
if (( ${#JOBS[@]} > 0 )); then
    log "Snapshot Jobs now configured:"
    read_jobs | jq -r '.[] | "    \(.dataset)\t\(.prefix)\tkeep \(.retention)\t\(.minute) \(.hour) \(.dayofmonth) \(.month) \(.dayofweek)\t\(if .enable then "enabled" else "DISABLED" end)"' | sort
    log "All snapshots: zfs list -t snapshot. The files in one: ${POOL_MOUNT}/<Dataset>/.zfs/snapshot/<name>/"
    log "To take one now, in the web page: Storage > zfs > Snapshot Jobs > Run."
else
    log "No Snapshot Jobs from this setup: the plan has no snapshots."
fi

nas_talk end
if (( ${#JOBS[@]} == 0 )); then
    cat <<EOF

$(nas_ok "[OK] Step 07 completed:") no snapshots are taken, as you chose.
  Snapshots from before:  web page, Storage > zfs > Snapshots
  Change it any time:     nas snapshots
EOF
    exit 0
fi
# (With 8 folders and the two lines of 00 below it, the page is full.)
[[ -n "$NAS_SCREEN" ]] || echo
printf '%s %s\n\n' "$(nas_ok "[OK] Step 07 completed.")" "These snapshots are taken and kept from now on:"
w=0; n=0
for ds in "${DS_NAMES[@]}"; do (( ${#ds} <= w )) || w="${#ds}"; done
for ds in "${DS_NAMES[@]}"; do
    n=$((n + 1))
    if (( n == 8 && ${#DS_NAMES[@]} > 8 )); then   # (one page has room for 8)
        echo "  and $(( ${#DS_NAMES[@]} - 7 )) more (nas snapshots shows all)"
        break
    fi
    printf '  %-*s  %s\n' "$w" "$ds" "$(nas_snap_text "${DS_SNAP[$ds]}")"
done
NAMES_NOTE=""
if grep -qsF "$UTC_MARK" "$SNAP_TOOL"; then NAMES_NOTE=" (names in UTC time)"; fi
# In Windows: where they are, or what is not as it should be ("enabled on 5 of 6 shares").
WINDOWS="In Windows:         right-click > Properties > Previous Versions"
[[ "$PV_SHORT" =~ ^"enabled on "([0-9]+)" of "([0-9]+)" shares"$ && "${BASH_REMATCH[1]}" == "${BASH_REMATCH[2]}" ]] ||
    WINDOWS="Previous Versions:  ${PV_SHORT}"
cat <<EOF

  Bring a file back:  nas restore <file or folder>
  ${WINDOWS}
  In the web page:    Storage > zfs > Snapshots${NAMES_NOTE}
  Do they run?        nas check
  Change the plan:    nas snapshots
EOF
