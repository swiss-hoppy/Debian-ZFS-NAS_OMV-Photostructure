#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# nas-notify: messages from this NAS to your phone, through the small ntfy
# server that step 10 of the setup runs on the NAS (phone app: ntfy). (2026-12_11)
# Installed as /usr/local/sbin/nas-notify; the same as: nas notify ...
#
#   nas-notify [status]   set up? running? which phone, which topic
#   nas-notify test       send a test message
#   nas-notify phone      how to subscribe on a phone (a QR code for Android) -
#                         for a new phone, or to see it again
#   nas-notify send [-p PRIORITY] [-t TAGS] TITLE [TEXT]
#                         send a message of your own. PRIORITY: min, low,
#                         default, high or urgent; TAGS: e.g. warning,cd
#                         (shown as emoji)
#   nas-notify daily      the daily check (nas-notify.timer, 08:30): runs the
#                         checks of 'nas check' and sends a message when they
#                         find a problem - and once a week (Sunday) a short
#                         note, also when all is well: if that note does not
#                         come, something is wrong with the NAS or the messages
#   nas-notify zfs-event  for ZFS's event daemon (the zedlet
#                         /etc/zfs/zed.d/all-nas-notify.sh): a disk that fails
#                         or drops out, data errors, a finished scrub or resilver
#
# The phone gets the messages while it is in your home network. The NAS keeps
# them for 3 days, so a phone that was away gets them when it is back. Which
# phone, and the topic the phone's app subscribes to: nas.conf (NOTIFY,
# NOTIFY_TOPIC). The server's settings: /etc/ntfy/server.yml. Step 10 writes
# both (nas notify setup).
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------
set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

NTFY_YML="${NAS_NTFY_YML:-/etc/ntfy/server.yml}"
STATE_DIR="${NAS_STATE_DIR:-/var/lib/nas-setup}"
RUN_DIR="${NAS_NOTIFY_RUN_DIR:-/run/nas-notify}"
ZEDLET="${NAS_ZEDLET:-/etc/zfs/zed.d/all-nas-notify.sh}"
FW_CONF="${NAS_FW_CONF:-/etc/nas-firewall/nas-firewall.conf}"
WEEKLY_DAY="${NAS_NOTIFY_WEEKLY_DAY:-7}"   # the day of the weekly note: 1 = Monday ... 7 = Sunday
RATE_SECONDS=3600                          # the same disk problem at most once an hour
MAX_BYTES=3500                             # ntfy takes up to 4096 bytes of text per message

# die MESSAGE: stop with an error; have COMMAND: is it installed?
die()  { echo "nas-notify: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# ------------------------------- Configuration --------------------------------
# nas.conf as the other tools read it: the phone, the topic, the NAS's name.
NOTIFY=""; NOTIFY_TOPIC=""; NAS_NAME=""; POOL_NAME="${ZFS_POOL:-}"
for lib in "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/nas-conf.sh" /usr/local/lib/nas-setup/nas-conf.sh; do
    if [[ -r "$lib" ]]; then
        # shellcheck disable=SC1090
        . "$lib"
        NAS_CONF="${NAS_CONF:-/etc/nas-setup/nas.conf}"
        [[ -r "$NAS_CONF" ]] && nas_conf_load "$NAS_CONF" >/dev/null 2>&1
        break
    fi
done
NAME="${NAS_NAME:-$(hostname 2>/dev/null || echo NAS)}"

# yml_value KEY: a setting of the ntfy server (the line 'KEY: "value"').
yml_value() {
    awk -v k="$1" 'index($0, k ":") == 1 {
        v = substr($0, length(k) + 2); gsub(/^[[:space:]]*"?|"?[[:space:]]*$/, "", v); print v; exit }' \
        "$NTFY_YML" 2>/dev/null
}
PORT="$(yml_value listen-http)"; PORT="${PORT##*:}"
[[ "$PORT" =~ ^[0-9]+$ ]] || PORT=2586
SERVER="${NAS_NTFY_SERVER:-http://127.0.0.1:${PORT}}"   # the server, as seen from the NAS itself
PUBLIC="$(yml_value base-url)"                          # ... and as the phone reaches it

# Are notifications set up (a phone chosen and a topic made)?
enabled() {
    [[ "$NOTIFY" == "android" || "$NOTIFY" == "iphone" ]] && [[ -n "$NOTIFY_TOPIC" ]]
}
# Say how to set up the notifications, and return 1.
not_set_up() {
    echo "Phone notifications are not set up. Set them up: nas notify setup" >&2
    echo "(that is step 10 of the setup: bash 00-install-all.sh --rerun 10)" >&2
    return 1
}

# The NAS's IPv4 address in the network: the one it uses towards the router.
nas_ip() {
    local ip
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null |
          awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)"
    [[ -n "$ip" ]] || ip="$(hostname -I 2>/dev/null | awk '{ print $1 }' || true)"
    printf '%s' "$ip"
}
[[ -n "$PUBLIC" ]] || PUBLIC="http://$(nas_ip):${PORT}"

# A header in plain ASCII; anything else as RFC 2047 (ntfy decodes that).
header_text() {
    if LC_ALL=C grep -q '[^ -~]' <<<"$1"; then
        printf '=?UTF-8?B?%s?=' "$(printf '%s' "$1" | base64 -w0)"
    else
        printf '%s' "$1"
    fi
}

# send_msg PRIORITY TAGS TITLE [TEXT]: one message to the topic (three tries,
# in case the server is just restarting). The text goes in through stdin.
send_msg() {
    local prio="$1" tags="$2" title="${3//$'\n'/ }" text="${4:-}" try
    local -a hdr=()
    enabled || { not_set_up; return 1; }
    [[ -n "$text" ]] || text="$title"
    if (( ${#text} > MAX_BYTES )); then   # too long: cut, and drop a half character at the cut
        text="$(printf '%s' "$text" | head -c "$MAX_BYTES" | iconv -c -f UTF-8 -t UTF-8)"$'\n[...]'
    fi
    hdr=(-H "Title: $(header_text "$title")" -H "Priority: ${prio}")
    [[ -z "$tags" ]] || hdr+=(-H "Tags: ${tags}")
    # iPhone: ntfy.sh's addresses fresh in the firewall right before the server
    # sends its wake-up call - they can change (the firewall also looks them up
    # every 10 minutes and keeps those of the last day).
    if [[ "$NOTIFY" == "iphone" ]] && have nas-firewall && grep -q '^ALLOW_NTFY_OUT="yes"' "$FW_CONF" 2>/dev/null; then
        nas-firewall ntfy-refresh >/dev/null 2>&1 || true
    fi
    for try in 1 2 3; do
        if printf '%s' "$text" |
           curl -fsS -m 20 -o /dev/null "${hdr[@]}" --data-binary @- "${SERVER}/${NOTIFY_TOPIC}" 2>/dev/null; then
            return 0
        fi
        (( try < 3 )) && sleep 5
    done
    echo "nas-notify: the ntfy server did not take the message (systemctl status ntfy)." >&2
    return 1
}

# rate_ok KEY: true at most once per RATE_SECONDS for the same KEY (a disk that
# keeps failing does not send a message for every error).
rate_ok() {
    local f now last=0
    install -d -m 0700 "$RUN_DIR" 2>/dev/null || return 0
    f="${RUN_DIR}/${1//[^A-Za-z0-9_.-]/_}"
    now="$(date +%s)"
    [[ -r "$f" ]] && last="$(cat "$f" 2>/dev/null)"
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    (( now - last >= RATE_SECONDS )) || return 1
    echo "$now" > "$f"
}
# rate_undo KEY: forget rate_ok's note for KEY again - its message was not
# sent, so the next event of the same kind must be tried.
rate_undo() {
    rm -f "${RUN_DIR}/${1//[^A-Za-z0-9_.-]/_}"
}

# The pool in one or two lines: health, free space, the last scrub.
pool_summary() {
    local health free cap scan
    [[ -n "$POOL_NAME" ]] && have zpool || return 0
    read -r health free cap < <(zpool list -H -o health,free,capacity "$POOL_NAME" 2>/dev/null) || return 0
    # (zpool counts the redundancy of raidz, too; zfs says what files can use)
    free="$(zfs list -H -o available "$POOL_NAME" 2>/dev/null || echo "$free")"
    scan="$(zpool status "$POOL_NAME" 2>/dev/null |
            awk '/^[[:space:]]*scan:/ { sub(/^[[:space:]]*scan:[[:space:]]*/, ""); print; exit }')"
    printf 'Pool %s: %s, %s free (%s used)' "$POOL_NAME" "$health" "$free" "$cap"
    case "$scan" in
        "")        ;;
        resilver*) printf '\nLast resilver: %s' "$scan" ;;   # (a disk was replaced or came back)
        *)         printf '\nLast scrub: %s' "$scan" ;;
    esac
}

# ---------------------------------- status ------------------------------------
do_status() {
    local health next last host fwline
    enabled || { not_set_up; return 1; }
    echo "Phone notifications: ${NOTIFY}, topic ${NOTIFY_TOPIC}"
    health="$(curl -fsS -m 5 "${SERVER}/v1/health" 2>/dev/null || true)"
    if [[ "$health" == *'"healthy":true'* ]]; then
        echo "  ntfy server:   running; the phone uses ${PUBLIC}"
    else
        echo "  ntfy server:   NOT answering - the phone gets nothing (systemctl status ntfy)"
    fi
    # The address in server.yml must still be the NAS's: the phone uses it.
    host="${PUBLIC#*://}"; host="${host%%[:/]*}"
    if [[ "$host" =~ ^[0-9.]+$ && "$(ip -4 -o addr show 2>/dev/null)" != *" ${host}/"* ]]; then
        echo "  Address:       the NAS is no longer at ${host} (now: $(nas_ip)) - run step 10 again"
        echo "                 (nas notify setup), then subscribe the phone anew (nas notify phone)"
    fi
    if [[ -x "$ZEDLET" ]]; then
        echo "  ZFS events:    passed on at once (failing disks, scrub results)"
    else
        echo "  ZFS events:    NOT passed on - run step 10 again: nas notify setup"
    fi
    if [[ "$(systemctl is-enabled nas-notify.timer 2>/dev/null || true)" == "enabled" ]]; then
        next="$(systemctl show -p NextElapseUSecRealtime --value nas-notify.timer 2>/dev/null || true)"
        echo "  Daily check:   on (next: ${next:-?}); the weekly note comes on Sundays"
    else
        echo "  Daily check:   OFF - run step 10 again: nas notify setup"
    fi
    last="$(cat "${STATE_DIR}/notify-last-check" 2>/dev/null || true)"
    echo "  Last check:    ${last:-none yet}"
    if [[ "$NOTIFY" == "iphone" && -f "$FW_CONF" ]]; then
        if grep -q '^ALLOW_NTFY_OUT="yes"' "$FW_CONF"; then
            echo "  iPhone:        the firewall lets ntfy reach ntfy.sh (for Apple's wake-up calls)"
            fwline="$(nas-firewall status --brief 2>/dev/null | grep '^ntfy out' || true)"
            if [[ "$fwline" == *"NOT looked up"* ]]; then
                echo "                 but has not looked up its addresses yet (DNS?): nas-firewall ntfy-refresh"
            elif [[ "$fwline" =~ ntfy\.sh:\ ([0-9]+)\ address ]]; then
                echo "                 (${BASH_REMATCH[1]} address(es) known, looked up every 10 minutes)"
            fi
        else
            echo "  iPhone:        the firewall does NOT let ntfy reach ntfy.sh: the iPhone is not woken (nas notify setup)"
        fi
    fi
}

# ----------------------------------- phone ------------------------------------
# How to subscribe on the phone; for Android with a QR code that opens the app.
do_phone() {
    local hostport link
    enabled || { not_set_up; return 1; }
    hostport="${PUBLIC#*://}"
    link="ntfy://${hostport}/${NOTIFY_TOPIC}"
    [[ "$PUBLIC" == https://* ]] || link+="?secure=false"
    if [[ "$NOTIFY" == "android" ]]; then
        cat <<EOF
The NAS must keep its address (${hostport}): give it a fixed one in the router.

On the Android phone, in your home Wi-Fi:
  1. Install the free app "ntfy" (Google Play or F-Droid).
  2. Let it run in the background, or messages come late or not at all:
     Android settings > Apps > ntfy > Battery > Unrestricted (the names
     differ a little between phones). The app then shows a permanent
     notification. You may hide that one, but do not stop the app.
EOF
        # (The code last: it takes 19 lines, and a small window has to show all of it.)
        if have qrencode; then
            echo "  3. Scan this code with the phone's camera: it opens the app and"
            echo "     subscribes. By hand: tap +, topic ${NOTIFY_TOPIC},"
            echo "     tick \"Use another server\", ${PUBLIC}, Subscribe."
            qrencode -t ANSIUTF8 -m 2 "$link"
        else
            echo "  3. In the app tap +, type this topic, tick \"Use another server\", type"
            echo "     this server, then tap Subscribe:"
            echo "         topic    ${NOTIFY_TOPIC}"
            echo "         server   ${PUBLIC}"
        fi
    else
        cat <<EOF
On the iPhone, in your home Wi-Fi:
  1. Install the free app "ntfy" (App Store).
  2. In the app: Settings > Default server:  ${PUBLIC}
     (exactly like this: with http:// and the port).
  3. Tap +, topic ${NOTIFY_TOPIC}, then Subscribe.
  4. Allow notifications when iOS asks.
iOS wakes apps only through Apple's servers: for each message the NAS tells
ntfy.sh that one is waiting (never what it says), Apple wakes the app, and the
app fetches the message from the NAS. Away from home it can only show "New
message"; the text comes when the iPhone is back in your network.
The NAS must keep its address (${hostport}): give it a fixed one in the router.
EOF
    fi
}

# ----------------------------------- test -------------------------------------
do_test() {
    enabled || { not_set_up; return 1; }
    send_msg default "white_check_mark" "${NAME}: test message" \
        "Notifications from ${NAME} work ($(date '+%F %H:%M'))." || return 1
    echo "Test message sent (\"${NAME}: test message\"). The phone shows it within a few"
    echo "seconds while it is in your home network."
}

# ----------------------------------- send -------------------------------------
do_send() {
    local prio="default" tags="" opt usage="usage: nas-notify send [-p PRIORITY] [-t TAGS] TITLE [TEXT]"
    OPTIND=1
    while getopts ':p:t:' opt; do   # (the leading ':': no messages of its own)
        case "$opt" in
            p) prio="$OPTARG" ;;
            t) tags="$OPTARG" ;;
            *) die "$usage" ;;
        esac
    done
    shift $((OPTIND - 1))
    [[ -n "${1:-}" ]] || die "$usage"
    case "$prio" in min|low|default|high|urgent) ;; *) die "PRIORITY is min, low, default, high or urgent." ;; esac
    send_msg "$prio" "$tags" "$1" "${2:-}"
}

# ----------------------------------- daily ------------------------------------
# list_after HEADING < report: the "  - item" lines after HEADING, as "- item" (without
# the "-> what to do" below them).
list_after() {
    awk -v h="$1" '$0 == h { on = 1; next } on && /^  - / { sub(/^  /, ""); print; next }
                   on && /^      -> / { next } on { exit }'
}
# count_lines TEXT: its number of lines (0 for an empty text).
count_lines() { if [[ -n "$1" ]]; then printf '%s\n' "$1" | wc -l; else echo 0; fi; }

# nas-notify daily: run the checks; a message on a problem, and a weekly note.
do_daily() {
    local out rc result problems warnings n_ok n_warn pool now last weekly=0 sent=0 msg
    enabled || return 0
    if ! have nas-after-update; then
        send_msg default "warning" "${NAME}: the daily check is missing" \
            "nas-after-update is not installed. Run the setup once more: bash 00-install-all.sh"
        return 1
    fi
    # The checks of 'nas check', at most 10 minutes. (NAS_CHECK_NO_RECORD: its
    # record of package versions stays for the check after updates.)
    out="$(NAS_CHECK_NO_RECORD=1 timeout 600 nas-after-update 2>&1)"; rc=$?
    result="$(grep -m1 '^Result:' <<<"$out" || true)"
    problems="$(list_after 'Problems:' <<<"$out")"
    warnings="$(list_after 'Warnings:' <<<"$out")"
    read -r n_ok n_warn < <(sed -nE 's/^Result: ([0-9]+) OK, ([0-9]+) warning.*/\1 \2/p' <<<"$result")
    pool="$(pool_summary)"

    # The weekly note: on Sunday, or when the last one is more than a week old
    # (the NAS was off on Sunday morning).
    now="$(date +%s)"
    last="$(cat "${STATE_DIR}/notify-last-weekly" 2>/dev/null || true)"
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    if [[ "$(date +%u)" == "$WEEKLY_DAY" ]] || (( now - last > 7 * 86400 )); then weekly=1; fi

    if (( rc > 2 )) || [[ -z "$result" ]]; then
        msg="The checks stopped with exit code ${rc}"
        (( rc == 124 )) && msg+=" (they took longer than 10 minutes)"
        msg+=". Run them on the NAS: nas check"
        send_msg high "warning" "${NAME}: the daily check did not finish" "$msg" && sent=1
    elif (( rc == 2 )); then
        msg="$problems"
        (( ${n_warn:-0} > 0 )) && msg+=$'\n\n'"Also ${n_warn} warning(s)."
        [[ -z "$pool" ]] || msg+=$'\n\n'"$pool"
        msg+=$'\n\n'"What to do: nas check (on the NAS)"
        send_msg high "rotating_light" "${NAME}: $(count_lines "$problems") problem(s) found" "$msg" && sent=1
    elif (( weekly && rc == 1 )); then
        msg="$warnings"
        [[ -z "$pool" ]] || msg+=$'\n\n'"$pool"
        msg+=$'\n\n'"Details: nas check (on the NAS)"
        send_msg default "warning" "${NAME}: weekly check - $(count_lines "$warnings") warning(s)" "$msg" && sent=1
    elif (( weekly )); then
        msg="${n_ok:-All} checks OK."
        [[ -z "$pool" ]] || msg+=$'\n'"$pool"
        send_msg low "white_check_mark" "${NAME}: weekly check - all fine" "$msg" && sent=1
    fi

    install -d -m 0700 "$STATE_DIR" 2>/dev/null || true
    if (( weekly && sent )); then echo "$now" > "${STATE_DIR}/notify-last-weekly"; fi
    printf '%s  %s\n' "$(date '+%F %H:%M')" "${result:-the check did not finish (exit code ${rc})}" \
        > "${STATE_DIR}/notify-last-check" 2>/dev/null || true
    return 0
}

# --------------------------------- ZFS events ---------------------------------
# What a disk's new state means, in one sentence.
state_text() {
    case "$1" in
        FAULTED)  echo "ZFS stopped using it after too many errors." ;;
        DEGRADED) echo "It returns errors; the pool works on with the other disk(s)." ;;
        REMOVED)  echo "It is gone (unplugged? cable or power?)." ;;
        UNAVAIL)  echo "It cannot be opened." ;;
    esac
}

# Called by the zedlet; ZFS's event daemon passes the event in ZEVENT_*.
do_zfs_event() {
    local pool="${ZEVENT_POOL:-}" sub="${ZEVENT_SUBCLASS:-}" state="${ZEVENT_VDEV_STATE_STR:-}"
    local status disk msg key todo="What to do: nas check (on the NAS)"
    [[ -n "$pool" ]] && enabled || return 0
    status="$(zpool status -x "$pool" 2>/dev/null | head -n 40)"   # "pool 'tank' is healthy", or the details
    case "$sub" in
        statechange)
            case "$state" in FAULTED|DEGRADED|REMOVED|UNAVAIL) ;; *) return 0 ;; esac
            key="${pool}-${ZEVENT_VDEV_GUID:-0}-${state}"
            rate_ok "$key" || return 0
            disk="${ZEVENT_VDEV_PATH:-disk ${ZEVENT_VDEV_GUID:-?}}"
            msg="${disk##*/} is ${state}. $(state_text "$state")"$'\n\n'"${status}"$'\n\n'"$todo"
            send_msg urgent "rotating_light" "${NAME}: a disk of pool ${pool} is ${state}" "$msg" || rate_undo "$key"
            ;;
        scrub_finish|resilver_finish)
            if [[ "$status" != *"is healthy"* ]]; then
                send_msg high "warning" "${NAME}: ${sub%_finish} of pool ${pool} finished - with PROBLEMS" \
                    "${status}"$'\n\n'"$todo"
            elif [[ "$sub" == "scrub_finish" ]]; then
                send_msg low "white_check_mark" "${NAME}: scrub of pool ${pool} finished - no errors" "$(pool_summary)"
            else
                send_msg default "white_check_mark" "${NAME}: resilver of pool ${pool} finished - healthy again" \
                    "$(pool_summary)"
            fi
            ;;
        data)
            rate_ok "${pool}-data" || return 0
            msg="${status}"$'\n\n'"The damaged files: zpool status -v ${pool} (on the NAS)"
            send_msg high "warning" "${NAME}: data errors in pool ${pool}" "$msg" || rate_undo "${pool}-data"
            ;;
    esac
    return 0
}

# ----------------------------------- main -------------------------------------
cmd="${1:-status}"
[[ $# -gt 0 ]] && shift
case "$cmd" in
    -h|--help|help) awk 'NR > 2 && /^# ---/ { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
[[ "$EUID" -eq 0 ]] || die "run this as root."
case "$cmd" in
    status)    do_status ;;
    phone)     do_phone ;;
    test)      do_test ;;
    send)      do_send "$@" ;;
    daily)     do_daily ;;
    zfs-event) do_zfs_event ;;
    *) echo "usage: nas-notify [status | test | phone | send ... | daily | zfs-event]   (nas-notify --help)" >&2; exit 2 ;;
esac
