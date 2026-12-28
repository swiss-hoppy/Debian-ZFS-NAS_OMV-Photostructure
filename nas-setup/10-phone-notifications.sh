#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Step 10: notifications on your phone - sent by the NAS itself, inside your
# home network. (2026-12_10) Run as root on Debian 13 / OMV 8; safe to repeat. Asks
# which phone you have (Android, iPhone or none) and saves the answer in
# nas.conf.
#
# The NAS runs a small ntfy server (Debian's own package "ntfy", port 2586;
# only the LAN reaches it - the firewall of step 04). The phone runs the app
# "ntfy" and subscribes to a topic with a random name, made here and kept in
# nas.conf (NOTIFY_TOPIC).
#   Android  the app keeps a connection to the NAS while the phone is in your
#            network: messages arrive at once, nothing goes over the Internet.
#   iPhone   iOS wakes apps only through Apple's servers: for each message the
#            NAS sends ntfy.sh a wake-up call (never the message itself). The
#            firewall lets only the ntfy server out for that, and only to
#            ntfy.sh's addresses (ALLOW_NTFY_OUT; looked up every 10 minutes).
# The NAS keeps the messages for 3 days: a phone that was away gets them when
# it is back home.
#
# What sends a message:
#   ZFS events   at once (the zedlet /etc/zfs/zed.d/all-nas-notify.sh): a disk
#                that fails or drops out, data errors, a finished scrub or
#                resilver
#   daily check  08:30 (nas-notify.timer): the checks of 'nas check' - a
#                message on every day with a problem, and every Sunday a short
#                note, also when all is well (if it does not come, something
#                is wrong)
#
# Installs /usr/local/sbin/nas-notify (also: nas notify), the zedlet,
# nas-notify.service/.timer, /etc/ntfy/server.yml (the one that was there is
# kept as server.yml.dist) and the drop-in ntfy.service.d/10-nas-setup.conf.
# "No notifications" switches all of it off again (the package stays).
# At the end it sends a test message. If it does not arrive, the step says what
# to check and sends another one when you press Enter (skip: go on without).
#
#   bash 10-phone-notifications.sh     set up or change (it asks)
# NTFY_PORT=NNNN uses another port, if something else already uses 2586.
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

BIN=/usr/local/sbin/nas-notify
LIB_DIR=/usr/local/lib/nas-setup
ZEDLET=/etc/zfs/zed.d/all-nas-notify.sh
NTFY_YML=/etc/ntfy/server.yml
DROPIN=/etc/systemd/system/ntfy.service.d/10-nas-setup.conf
UNIT_DIR=/etc/systemd/system
FW_CONF=/etc/nas-firewall/nas-firewall.conf
FW_BIN=/usr/local/sbin/nas-firewall
MARK="# nas-setup:"                    # first line of the server.yml written here
PORT="${NTFY_PORT:-}"

# Messages: progress, a problem that does not stop the step, stop with an error.
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for f in nas-lib.sh nas-conf.sh nas-notify.sh; do
    [[ -r "${SCRIPT_DIR}/${f}" ]] || die "${f} is missing next to this script."
done
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-lib.sh"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"   # (what is on the screen: nas_task, nas_talk, nas_note)

# A yes/no question; Enter (or no input at all) gives the default (y or n).
ask_yn() {
    local a="" hint="[y/N]"
    [[ "$2" == "y" ]] && hint="[Y/n]"
    nas_talk
    if [[ -n "$NAS_SCREEN" ]]; then nas_drop_keys 0.6; fi   # (an Enter while the test message was sent)
    IFS=$' \t\n' read -r -p "[?] $1 ${hint} " a || true
    NAS_UNREAD=""
    a="${a:-$2}"
    [[ "$a" =~ ^[Yy] ]]
}

[[ -n "$NAS_SCREEN" ]] || printf '%s\n' \
  '=================================================================' \
  ' Step 10: Notifications on your phone                            ' \
  '================================================================='

# ------------------------------- Preflight ------------------------------------
nas_task "Preparing the phone messages"
[[ "$EUID" -eq 0 ]] || die "Run this script as root."
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
for cmd in systemctl curl apt-get dpkg-query ip ss od; do
    command -v "$cmd" >/dev/null 2>&1 ||
        die "The program '${cmd}' is missing. It comes with Debian and OpenMediaVault, so step 01 is not complete. Run it again: bash ${SCRIPT_DIR}/00-install-all.sh --rerun 01"
done
if [[ -n "$PORT" ]] && { [[ ! "$PORT" =~ ^[1-9][0-9]{3,4}$ ]] || (( PORT < 1025 || PORT > 65535 )); }; then
    die "NTFY_PORT must be a port number from 1025 to 65535."
fi
nas_conf_require
# (The setup is not complete without this step: whoever is stuck here can leave it out.)
WITHOUT="To go on without the messages for now, try again and answer 3 (No notifications)."

# ------------------------------- The question ---------------------------------
if [[ -t 0 ]]; then
    nas_ask_notify
elif [[ -z "$NOTIFY" ]]; then
    NOTIFY="no"
    log "No terminal to ask: no notifications for now (later: nas notify setup)."
fi
if [[ "$NOTIFY" != "no" && -z "$NOTIFY_TOPIC" ]]; then
    # The topic is the address the phone subscribes to. Random (24 hex digits),
    # so nobody in the network can guess it; kept in nas.conf from now on.
    NOTIFY_TOPIC="nas-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
fi
nas_task "Saving your answer"
nas_conf_save || die "Your answer could not be saved in nas.conf. Is the disk full (this shows it: df -h /)? Make some room, then try again."
nas_conf_require "$NAS_CONF_FILE"

# --------------------------------- Helpers ------------------------------------
# Is the server.yml in place the one written here?
our_yml() { [[ -f "$NTFY_YML" ]] && [[ "$(head -n 1 "$NTFY_YML")" == "$MARK"* ]]; }

# yml_value KEY: a setting in server.yml (the line 'KEY: "value"').
yml_value() {
    awk -v k="$1" 'index($0, k ":") == 1 {
        v = substr($0, length(k) + 2); gsub(/^[[:space:]]*"?|"?[[:space:]]*$/, "", v); print v; exit }' \
        "$NTFY_YML" 2>/dev/null || true
}

# The NAS's IPv4 address in the network: the one it uses towards the router.
nas_address() {
    local ip
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null |
          awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)"
    [[ -n "$ip" ]] || ip="$(hostname -I 2>/dev/null | awk '{ print $1 }' || true)"
    printf '%s' "$ip"
}

# install_file MODE FILE < content: write FILE only if its content changes;
# returns 0 if it changed. A write that fails stops the step here: the callers
# run this before "&&", where a failing command does not stop a script.
install_file() {
    local tmp
    tmp="$(mktemp)" ||
        die "Could not make a temporary file (is /tmp or the disk full? df -h). Free some space, then run this step again: nas notify setup"
    if ! cat > "$tmp"; then
        rm -f "$tmp"
        die "Could not write a temporary file (is /tmp or the disk full? df -h). Free some space, then run this step again: nas notify setup"
    fi
    if [[ -f "$2" ]] && cmp -s "$tmp" "$2"; then
        rm -f "$tmp"
        return 1
    fi
    if ! { install -d -m 0755 "$(dirname "$2")" && install -m "$1" "$tmp" "$2"; }; then
        rm -f "$tmp"
        die "Could not write ${2} (is the disk full? df -h). Free some space, then run this step again: nas notify setup"
    fi
    rm -f "$tmp"
}

# ZFS's event daemon reads its zedlets when it starts.
restart_zed() {
    if systemctl is-active --quiet zfs-zed.service 2>/dev/null; then
        systemctl restart zfs-zed.service ||
            warn "The part of ZFS that reports disk trouble (zfs-zed) could not be restarted. It takes over the change for the phone messages at the next restart of the NAS."
    fi
}

# set_fw_exception yes|no: may the ntfy server reach ntfy.sh (iPhone only)?
# The setting ALLOW_NTFY_OUT of the firewall of step 04. Step 04 --update-tool
# then renews the firewall's tool if it is older than this setup (FW_REV),
# loads the rules again and switches the timer that looks up ntfy.sh's
# addresses on or off.
FW_STATE="no change"
FW_WARN=""   # why the firewall keeps the NAS from waking the iPhone (fw_warn)
FW_REV=735
fw_rev() { { sed -n 's/^NAS_FW_REV=\([0-9][0-9]*\).*/\1/p' "$FW_BIN" 2>/dev/null || true; } | head -n 1; }   # empty: no tool
# fw_warn TEXT: a warning that the page with the test message shows as well: it is
# the reason why that message may not arrive.
fw_warn() { warn "$1"; FW_WARN="$1"; }
# For an iPhone: does the firewall know ntfy.sh's addresses? (Looked up when
# the rules were loaded, then every 10 minutes.)
ntfy_check() {
    local line
    # (Step 04 has warned of this as well, but with the picture only the log shows that.)
    if [[ -n "$NAS_SCREEN" ]] && ! systemctl is-active --quiet nas-firewall-ntfy.timer 2>/dev/null; then
        warn "The firewall does not look up the address of ntfy.sh every 10 minutes, as it should. When that address changes, the NAS can no longer wake the iPhone. Switch it on by hand:
    systemctl enable --now nas-firewall-ntfy.timer"
    fi
    systemctl is-active --quiet nas-firewall.service 2>/dev/null || return 0
    line="$("$FW_BIN" status --brief 2>/dev/null | grep '^ntfy out' || true)"
    if [[ "$line" == *"NOT looked up"* ]]; then
        fw_warn "The NAS cannot find ntfy.sh on the Internet right now, so it cannot wake the iPhone yet: a message shows only when you open the app. The NAS tries again every 10 minutes. This does it at once:
    nas-firewall ntfy-refresh"
        FW_STATE+=" - ntfy.sh NOT looked up yet"
    elif [[ "$line" =~ ntfy\.sh:\ ([0-9]+)\ address ]]; then
        FW_STATE+=" (${BASH_REMATCH[1]} address(es), looked up again every 10 minutes)"
    fi
    return 0
}
set_fw_exception() {
    local want="$1" cur rev
    if [[ ! -f "$FW_CONF" ]]; then
        FW_STATE="no NAS firewall (step 04) - nothing to open"
        return 0
    fi
    cur="$(sed -n 's/^ALLOW_NTFY_OUT="\([a-z]*\)".*/\1/p' "$FW_CONF" | tail -n 1)"
    if [[ "$want" == "yes" ]]; then
        FW_STATE="only the ntfy server may reach ntfy.sh (HTTPS, only ntfy.sh's addresses), for the iPhone's wake-up calls"
    else
        FW_STATE="nothing opened: everything stays in your network"
    fi
    rev="$(fw_rev)"
    if [[ "${cur:-no}" != "$want" ]]; then
        if grep -q '^ALLOW_NTFY_OUT=' "$FW_CONF"; then
            sed -i "s/^ALLOW_NTFY_OUT=.*/ALLOW_NTFY_OUT=\"${want}\"/" "$FW_CONF"
        else
            cat >> "$FW_CONF" <<EOF

# The ntfy server of step 10 may reach ntfy.sh (HTTPS) to wake an iPhone:
# "yes" only for phone notifications to an iPhone (step 10 sets this).
ALLOW_NTFY_OUT="${want}"
EOF
        fi
        log "Firewall: ALLOW_NTFY_OUT=\"${want}\"."
    elif (( ${rev:-0} >= FW_REV )) &&
         { [[ "$want" == "no" ]] || [[ "$(systemctl is-enabled nas-firewall-ntfy.timer 2>/dev/null || true)" == "enabled" ]]; }; then
        # Set as wanted, and the firewall is up to date.
        if [[ "$want" == "yes" ]]; then ntfy_check; fi
        return 0
    fi
    if ! bash "${SCRIPT_DIR}/04-setup-firewall.sh" --update-tool >/dev/null; then
        if [[ "$want" == "yes" ]]; then
            fw_warn "The firewall did not take over the change for the phone messages, so the NAS cannot wake the iPhone yet: a message shows only when you open the app. Set the firewall up once more:
    bash ${SCRIPT_DIR}/00-install-all.sh --rerun 04"
        else
            warn "The firewall did not take over the change for the phone messages. Set it up once more:
    bash ${SCRIPT_DIR}/00-install-all.sh --rerun 04"
        fi
        FW_STATE="NOT done (see above)"
        return 0
    fi
    if [[ "$want" == "yes" ]]; then ntfy_check; fi
    return 0
}

# ------------------------------- Switch off -----------------------------------
if [[ "$NOTIFY" == "no" ]]; then
    nas_task "Switching the phone messages off"
    off=""
    if [[ -e "${UNIT_DIR}/nas-notify.timer" ]]; then
        systemctl disable --now nas-notify.timer >/dev/null 2>&1 || true
        rm -f "${UNIT_DIR}/nas-notify.timer" "${UNIT_DIR}/nas-notify.service"
        systemctl daemon-reload
        off+=" the daily check,"
    fi
    if [[ -e "$ZEDLET" ]]; then
        rm -f "$ZEDLET"
        restart_zed
        off+=" ZFS events,"
    fi
    if our_yml && systemctl is-enabled --quiet ntfy.service 2>/dev/null; then
        systemctl disable --now ntfy.service >/dev/null 2>&1 || true
        off+=" the ntfy server,"
    fi
    if [[ -f "$FW_CONF" ]] && grep -q '^ALLOW_NTFY_OUT="yes"' "$FW_CONF"; then
        set_fw_exception no
        off+=" the firewall exception,"
    fi
    [[ -z "$off" ]] || log "Switched off:${off%,}."
    nas_talk end
    cat <<EOF

$(nas_ok "[OK] Step 10 completed:") no phone notifications.
  Problems still show in the login banner and in 'nas check'.
  Switch notifications on any time:  nas notify setup
EOF
    exit 0
fi

# ================================ 1. ntfy =====================================
nas_task "Installing the phone message service"
echo
echo "--- 1. The ntfy server (Debian's package ntfy) ---"
# ntfy, and qrencode for the QR code that subscribes the Android app (step 01
# installs it since v7.2; older installations may not have it).
pkgs=()
[[ "$(dpkg-query -W -f='${Status}' ntfy 2>/dev/null || true)" == *"ok installed"* ]] || pkgs+=("ntfy")
command -v qrencode >/dev/null 2>&1 || pkgs+=("qrencode")
if (( ${#pkgs[@]} > 0 )); then
    log "Installing $(printf '%s ' "${pkgs[@]}")(needs the Internet for a moment)..."
    need_internet 30
    trap restore_internet EXIT
    nas_apt_get update -qq || log "apt-get update reported problems; trying anyway."
    if ! DEBIAN_FRONTEND=noninteractive nas_apt_get install -y --no-install-recommends "${pkgs[@]}"; then
        [[ "${pkgs[0]}" == "ntfy" ]] &&
            die "The program that sends the messages (ntfy) could not be installed. Most often the Internet cannot be reached: check the network cable and the router, then try again. ${WITHOUT}"
        log "Could not install qrencode: no QR code; the phone's steps also work by hand."   # (phone_steps shows them then)
    fi
    restore_internet
fi
log "ntfy $(dpkg-query -W -f='${Version}' ntfy) is installed."

nas_task "Starting the phone message service"
# The port: NTFY_PORT, else the one this step chose before, else 2586.
if [[ -z "$PORT" ]] && our_yml; then
    PORT="$(yml_value listen-http)"; PORT="${PORT##*:}"
    [[ "$PORT" =~ ^[0-9]+$ ]] || PORT=""
fi
PORT="${PORT:-2586}"
# Is the port free (or already ntfy's)? ss names the program that listens.
in_use="$(ss -Hltnp "sport = :${PORT}" 2>/dev/null || true)"
if [[ -n "$in_use" && "$in_use" != *'"ntfy"'* ]]; then
    prog="$(sed -nE 's/.*users:\(\("([^"]+)".*/\1/p' <<<"$in_use" | head -n 1)"
    die "The phone messages need port ${PORT}, but '${prog:-another program}' uses it already. ${WITHOUT} To take another port: NTFY_PORT=2587 nas notify setup"
fi
ADDR="$(nas_address)"
[[ -n "$ADDR" ]] || die "The NAS has no address in your network right now. Is the network cable plugged in, and is the router on? Then try again. ${WITHOUT}"
BASE_URL="http://${ADDR}:${PORT}"

# server.yml: what was there before (the package's, all comments) is kept once.
if [[ -f "$NTFY_YML" ]] && ! our_yml; then
    keep="${NTFY_YML}.dist"
    [[ ! -e "$keep" ]] || keep="${NTFY_YML}.before-nas-setup-$(date '+%Y%m%d-%H%M%S')"
    cp -p "$NTFY_YML" "$keep"
    log "The previous ${NTFY_YML} is kept as ${keep}."
fi
changed=0
# (Not through a pipe: install_file must be able to stop the step.)
install_file 0644 "$NTFY_YML" < <(
    cat <<EOF
${MARK} the ntfy server for the phone notifications, written by step 10
# of the NAS setup (10-phone-notifications.sh). To change it, run that step
# again (nas notify setup). All settings: https://docs.ntfy.sh/config/

# How the phone reaches the server: the NAS in your network.
base-url: "${BASE_URL}"
listen-http: ":${PORT}"
# Messages wait here for 3 days, for a phone that was away.
cache-file: "/var/cache/ntfy/cache.db"
cache-duration: "72h"
EOF
    if [[ "$NOTIFY" == "iphone" ]]; then
        cat <<'EOF'
# iPhone: iOS wakes the app only through Apple. For each message the server
# sends ntfy.sh a wake-up call that carries a hash of the topic, never the
# message; the app then fetches the message from here.
upstream-base-url: "https://ntfy.sh"
EOF
    fi
) && changed=1
install_file 0644 "$DROPIN" <<'EOF' && changed=1
# Written by step 10 of the NAS setup (10-phone-notifications.sh).
[Service]
# The folder of the messages (cache-file in /etc/ntfy/server.yml), created by
# systemd and owned by the service's user.
CacheDirectory=ntfy
CacheDirectoryMode=0700
# Back on its own after a crash.
Restart=on-failure
RestartSec=10
EOF
systemctl daemon-reload
systemctl enable ntfy.service >/dev/null 2>&1 ||
    warn "The program that sends the phone messages (ntfy) could not be set to start together with the NAS: after the next restart the phone gets none. To repair that:
    nas notify setup"
if (( changed )) || ! systemctl is-active --quiet ntfy.service; then
    systemctl restart ntfy.service || true
fi
healthy=0
for _ in $(seq 1 20); do
    if [[ "$(curl -fsS -m 3 "http://127.0.0.1:${PORT}/v1/health" 2>/dev/null || true)" == *'"healthy":true'* ]]; then
        healthy=1
        break
    fi
    sleep 1
done
if (( healthy == 0 )); then
    journalctl -u ntfy.service -n 15 --no-pager >&2 || true
    die "The program that sends the messages (ntfy) does not answer on port ${PORT}. ${WITHOUT} This shows why it does not answer: journalctl -u ntfy"
fi
log "ntfy is running: ${BASE_URL}"

# =============================== 2. Firewall ==================================
echo
echo "--- 2. Firewall ---"
if [[ "$NOTIFY" == "iphone" ]]; then
    nas_task "Allowing the NAS to wake the iPhone"
    set_fw_exception yes
else
    set_fw_exception no
fi
log "Firewall: ${FW_STATE}."

# ===================== 3. nas-notify, ZFS events, daily check =================
nas_task "Setting up the daily check"
echo
echo "--- 3. What sends messages ---"
install -m 0755 "${SCRIPT_DIR}/nas-notify.sh" "$BIN"
# ... with the library it reads nas.conf with (00-install-all.sh installs the
# same; here too, for a step run on its own).
install -d -m 0755 "$LIB_DIR"
install -m 0644 "${SCRIPT_DIR}/nas-conf.sh" "${LIB_DIR}/nas-conf.sh"
for f in "${SCRIPT_DIR}"/release-*.conf; do   # the release files, next to it
    if [[ -f "$f" ]]; then install -m 0644 "$f" "${LIB_DIR}/${f##*/}"; fi
done
if [[ -d "${ZEDLET%/*}" ]]; then
    install_file 0755 "$ZEDLET" <<'EOF' && restart_zed
#!/bin/sh
# Written by step 10 of the NAS setup (10-phone-notifications.sh): ZFS events
# that need attention go to the phone (nas-notify zfs-event). ZFS's event
# daemon runs this file for every event ("all-"); the ones wanted are picked
# out here.
case "${ZEVENT_SUBCLASS:-}" in
    statechange|scrub_finish|resilver_finish|data)
        if [ -x /usr/local/sbin/nas-notify ]; then
            exec /usr/local/sbin/nas-notify zfs-event
        fi ;;
esac
exit 0
EOF
    ZED_STATE="a failing disk, damaged data, the result of a disk check"
    if ! systemctl is-active --quiet zfs-zed.service 2>/dev/null; then
        warn "The part of ZFS that reports disk trouble (zfs-zed) is not running. The phone then learns of a failing disk only from the daily check at 08:30, not at once. Start it:
    systemctl start zfs-zed"
        ZED_STATE="NOTHING while zfs-zed does not run: systemctl start zfs-zed"
    fi
else
    warn "ZFS cannot tell the phone about a failing disk at once (is ZFS installed? ${ZEDLET%/*} does not exist): the phone learns of it only from the daily check at 08:30. To try again:
    nas notify setup"
    ZED_STATE="NOTHING: ZFS cannot report it (no ${ZEDLET%/*})"
fi
units=0
install_file 0644 "${UNIT_DIR}/nas-notify.service" <<'EOF' && units=1
[Unit]
Description=NAS: daily check, sent to the phone (nas-notify daily)
# After a boot (Persistent= below), only when the system is up.
After=multi-user.target ntfy.service
Wants=ntfy.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nas-notify daily
Nice=10
TimeoutStartSec=20min
EOF
install_file 0644 "${UNIT_DIR}/nas-notify.timer" <<'EOF' && units=1
[Unit]
Description=NAS: daily check for the phone at 08:30 (nas-notify daily)

[Timer]
OnCalendar=*-*-* 08:30:00
# Missed because the NAS was off: run after the next boot.
Persistent=true

[Install]
WantedBy=timers.target
EOF
if (( units )); then
    systemctl daemon-reload
    systemctl restart nas-notify.timer >/dev/null 2>&1 || true   # a running timer: the new schedule
fi
TIMER_STATE="at 08:30, if the daily check finds a problem"
SUNDAY_STATE="a short note, also when all is well"
if ! systemctl enable --now nas-notify.timer >/dev/null 2>&1; then
    warn "The daily check could not be switched on: the phone gets no message about what it would find, and none on Sundays. To try again:
    nas notify setup"
    TIMER_STATE="NOTHING: the daily check is not on (nas notify setup)"
    SUNDAY_STATE="NOTHING, for the same reason"
fi
log "Installed: ${BIN}, the zedlet and nas-notify.timer."

# ================================ 4. The phone ================================
# phone_steps: how the phone subscribes; the question that follows is the caller's.
# With the picture on pages for a window of 23 lines (24, and one of them is tmux's):
# the code for an Android phone takes 19, so it has a page of its own, without the
# head, and no blank line before the question.
phone_steps() {
    local code="" address
    if [[ -z "$NAS_SCREEN" ]]; then
        "$BIN" phone || true
        echo
        return 0
    fi
    address="The phone finds the NAS by its address (${ADDR}). Tell your
router to always give the NAS this address, or messages stop one day."
    nas_talk "The app on your phone"
    if [[ "$NOTIFY" == "iphone" ]]; then
        cat <<EOF
On the iPhone, in your home Wi-Fi:

  1. Install the free app "ntfy" (App Store).
  2. In the app: Settings > Default server. Type it exactly like this,
     with http:// and the number at the end:
         ${BASE_URL}
  3. Tap +, type this topic, then tap Subscribe:
         ${NOTIFY_TOPIC}
  4. Allow notifications when the iPhone asks.

Away from home the iPhone shows only "New message"; the text comes when
it is back in your Wi-Fi.
${address}

EOF
        return 0
    fi
    # (The same code as in "nas notify phone".)
    code="$(qrencode -t ANSIUTF8 -m 2 "ntfy://${ADDR}:${PORT}/${NOTIFY_TOPIC}?secure=false" 2>/dev/null || true)"
    cat <<EOF
On the Android phone, in your home Wi-Fi:

  1. Install the free app "ntfy" (Google Play or F-Droid).
  2. Let it run in the background, or messages come late or not at all:
     Android settings > Apps > ntfy > Battery > Unrestricted (the names
     differ a little between phones). The app then shows a permanent
     notification. You may hide that one, but do not stop the app.
EOF
    if [[ -z "$code" ]]; then
        cat <<EOF
  3. In the app tap +, type this topic, tick "Use another server", type
     this server, then tap Subscribe:
         topic    ${NOTIFY_TOPIC}
         server   ${BASE_URL}

${address}

EOF
        return 0
    fi
    printf '\n%s\n\n' "$address"
    nas_enter "The app is installed? Press Enter for the code"
    sleep 0.05   # ("script" writes the end of the page before first)
    printf '\033[H\033[2J' >&"$NAS_SCREEN_TTY" || true
    cat <<EOF
  3. Scan this code with the phone's camera: it opens the app and
     subscribes. By hand: tap +, topic ${NOTIFY_TOPIC},
     tick "Use another server", ${BASE_URL}, Subscribe.
${code}
EOF
    nas_drop_keys 0.6   # (an Enter pressed twice must not turn over this page)
}

# send_test: a test message, below what may keep it from arriving.
send_test() {
    nas_talk "A test message"
    if [[ -n "$NAS_SCREEN" && -n "$FW_WARN" ]]; then
        nas_wrap "    " "  $(nas_hl "!") " <<< "$FW_WARN"
        echo
    fi
    echo "Sending a test message to the phone ..."   # (without an answer this takes a minute)
    "$BIN" test || return 1
    echo
}

# What to check when the test message does not arrive.
not_arrived_hints() {
    nas_talk "The test message did not arrive" nas_hl
    [[ -n "$NAS_SCREEN" ]] || printf '\nNot there? '
    cat <<EOF
Check:

  - Is the phone in your home Wi-Fi (not a guest Wi-Fi, not mobile data)?
  - In the app: are these two exactly the same?
        topic    ${NOTIFY_TOPIC}
        server   ${BASE_URL}   (http, not https)
EOF
    if [[ "$NOTIFY" == "android" ]]; then
        cat <<EOF
  - Does the phone let ntfy run in the background? Android settings >
    Apps > ntfy > Battery > Unrestricted
EOF
    else
        cat <<EOF
  - Does the iPhone allow notifications for ntfy? And is the server the
    "Default server" in the app's settings?
EOF
    fi
    cat <<EOF
  - Open this address in the phone's browser:
        ${BASE_URL}/v1/health
    It must show {"healthy":true}. If not, the phone does not reach the
    NAS: it is in another network, or in one that the firewall keeps out
    (nas-firewall status shows which one it lets in).

Or type skip: the NAS works without the phone. You can try again at any
time with: nas notify setup
EOF
}

echo
echo "--- 4. The phone ---"
TEST_STATE="sent"
if [[ -t 0 ]]; then
    phone_steps
    ans=""
    IFS=$' \t\n' read -r -p "[?] Press Enter when the app is subscribed (or type skip): " ans || true
    NAS_UNREAD=""
    TEST_STATE="skipped (later: nas notify test)"
    misses=0
    # Test messages until one arrives - or until you type skip.
    while [[ "${ans,,}" != "skip" ]]; do
        if [[ "${ans,,}" == "phone" ]]; then
            phone_steps
        elif ! send_test; then
            TEST_STATE="NOT sent (is everything running? nas notify)"
            echo
        elif ask_yn "Did the test message arrive on the phone?" y; then
            TEST_STATE="arrived"
            break
        else
            TEST_STATE="did NOT arrive (try again: nas notify setup)"
            misses=$((misses + 1))
            if (( misses == 1 )) || [[ -n "$NAS_SCREEN" ]]; then
                not_arrived_hints
            else
                echo "Still not there: check the points above, or type skip and try again later with: nas notify setup"
            fi
            echo
        fi
        # No more input at all (Ctrl-D) counts as skip.
        IFS=$' \t\n' read -r -p "[?] Enter = new test message, phone = the steps again, skip = continue: " ans ||
            ans="skip"
        NAS_UNREAD=""
    done
else
    "$BIN" phone || true
    "$BIN" test || TEST_STATE="NOT sent (is everything running? nas notify)"
fi

# ================================= Report =====================================
nas_task "Finishing"
# (In an installation the closing text is only in the log.)
if [[ -n "$NAS_SCREEN" && -z "$NAS_SCREEN_ALONE" && "$TEST_STATE" != "arrived" ]]; then
    nas_note "The phone has not shown a test message yet, so it may not get the messages of the NAS. The steps for the phone and a new test message, at any time:
    nas notify setup"
fi
case "$NOTIFY" in android) PHONE_TXT="Android phone" ;; *) PHONE_TXT="iPhone" ;; esac
nas_talk end
cat <<EOF

$(nas_ok "[OK] Step 10 completed:") the NAS sends messages to your ${PHONE_TXT}.
  At once         ${ZED_STATE}
  Every morning   ${TIMER_STATE}
  On Sundays      ${SUNDAY_STATE}
  Test message    ${TEST_STATE}

  nas notify         is everything running?
  nas notify test    a test message
  nas notify phone   add a (new) phone
  nas notify setup   change it, or switch it off
The NAS must keep its address ${ADDR}: the phone reaches it there.
EOF
