#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Step 04: LAN-only firewall with a quick Internet on/off switch. (2026-12_14)
# Run as root on Debian 13 / OMV 8 after Steps 01-03. Safe to repeat: existing
# settings in /etc/nas-firewall/nas-firewall.conf are kept as the defaults.
#
# Policy:
#   * Inbound to the NAS (OMV web UI, SSH, SMB, PhotoStructure, ...) is only
#     accepted from the LAN subnet. Published Docker ports are covered too
#     (they bypass a normal INPUT-chain firewall).
#   * Outbound Internet for the host AND for containers is blocked by default
#     and after every reboot. `nas-internet on` opens it temporarily
#     (60 minutes by default), `nas-internet off` closes it again.
#   * Containers are NOT treated like LAN computers: by default a container can
#     reach neither the NAS itself (SSH, web UI, SMB) nor other LAN devices,
#     only DNS. LAN computers reach published container ports as before.
#     (CONTAINER_TO_HOST / CONTAINER_TO_LAN / CONTAINER_DNS in the config.)
#   * Time sync: ALLOW_NTP_OUT is "no" (use a time server in the LAN, e.g. the
#     router - this script offers to set that up), a list of server IPs, or
#     "yes" (NTP to any host).
#   * IPv6 is switched off (ALLOW_IPV6="no", the default): the firewall drops
#     it, and the kernel gives no network interface an IPv6 address
#     (/etc/sysctl.d/90-nas-disable-ipv6.conf; the loopback keeps ::1 for local
#     services). ALLOW_IPV6="yes" restores the earlier behaviour: link-local
#     IPv6 from the same network segment is accepted, nothing else.
#   * Phone notifications (step 10) to an iPhone: ALLOW_NTFY_OUT="yes" lets the
#     ntfy server - and only that program - reach ntfy.sh (HTTPS) for Apple's
#     wake-up calls: only ntfy.sh's addresses, looked up every 10 minutes, and
#     DNS only to the NAS's own DNS servers. "no" (the default; Android needs
#     nothing from outside).
#   * 'nas-internet on MINUTES' sets the timer that closes the Internet again
#     before it opens it: without that timer the Internet stays blocked.
#     'nas-internet off' does not need the settings file, and ends with an
#     error when nothing blocks the Internet (the firewall is not running).
#   * In an emergency, at the local console: 'nas-firewall stop' removes the
#     rules. It does not need the settings file either.
#
# Installs:
#   /etc/nas-firewall/nas-firewall.conf       settings
#   /usr/local/sbin/nas-firewall              start | stop | reload | status | internet ...
#   /usr/local/sbin/nas-internet              on [MINUTES] | off | status
#   /etc/systemd/system/nas-firewall.service  loads the rules early at boot
#   /etc/systemd/system/nas-firewall-ntfy.timer (+ .service)  looks up ntfy.sh
#                                             (enabled only with ALLOW_NTFY_OUT="yes")
#   /var/lib/nas-firewall/ntfy-addresses      ntfy.sh's addresses seen in the last day
#   /etc/sysctl.d/90-nas-disable-ipv6.conf    IPv6 off in the kernel (ALLOW_IPV6="no")
#
# The settings file is read as shell text. Before that, this script and
# nas-firewall test every line: empty, a # comment, or one setting such as
# LAN_V4="192.168.1.0/24" (a comment after it needs a blank before its #).
# Any other line is named and nothing is read: a slip in a hand edit must not
# run as a command.
#
# The rules live in their own nftables table (inet nasfw). Docker's and OMV's
# rules are not touched. Debian's nftables.service is deliberately NOT used:
# its default /etc/nftables.conf flushes the whole ruleset, which would also
# delete Docker's rules.
#
# The question for the LAN subnet proposes the one given (nas.conf), else the one
# in the settings file, else the network of the NAS's own address. A network
# that would lock out the NAS or this SSH session is refused, and the question
# comes again.
#
# Safety: after activation you must type KEEP within 3 minutes (after testing a
# NEW SSH session and the web UI). Otherwise the firewall removes itself again
# (exit code 3, as when DESTROY or REMOVE is not typed: the setup runs this
# step again at its next start). An empty line decides nothing: the question
# comes again, for the rest of the 3 minutes. Only KEEP enables it at boot: a
# restart before that comes up without it, also when an earlier run had enabled
# it. A local console login is never affected by the firewall.
#
# GUI switch: three OMV Scheduled Tasks (System > Scheduled Tasks) run
# 'nas-internet on|off|status' on demand with their Run button. Their schedule
# is February 31st, so cron never starts them by itself.
#   bash 04-setup-firewall.sh --gui-tasks   only (re)creates these tasks
#   bash 04-setup-firewall.sh --update-tool only renews nas-firewall from the
#                                           settings (asks nothing; step 10)
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------

set -Eeuo pipefail
IFS=$'\n\t'

# Settings given in the environment win over the existing config file, which
# wins over the built-in defaults (see "Existing settings" below).
ENV_LAN_V4="${LAN_V4:-}"
ENV_ALLOW_NTP_OUT="${ALLOW_NTP_OUT:-}"
ENV_INTERNET_DEFAULT_MINUTES="${INTERNET_DEFAULT_MINUTES:-}"
ENV_CONTAINER_TO_HOST="${CONTAINER_TO_HOST:-}"
ENV_CONTAINER_TO_LAN="${CONTAINER_TO_LAN:-}"
ENV_CONTAINER_DNS="${CONTAINER_DNS:-}"
ENV_ALLOW_IPV6="${ALLOW_IPV6:-}"
ENV_ALLOW_NTFY_OUT="${ALLOW_NTFY_OUT:-}"

ROLLBACK_SECONDS=180
OMV_NEW_UUID="fa4b1c66-ef79-11e5-87a0-0002b3a176b4"
MODE="${1:-}"

CONF_DIR=/etc/nas-firewall
CONF_FILE="${CONF_DIR}/nas-firewall.conf"
FW_BIN=/usr/local/sbin/nas-firewall
NET_BIN=/usr/local/sbin/nas-internet
UNIT_FILE=/etc/systemd/system/nas-firewall.service
NTFY_SERVICE_FILE=/etc/systemd/system/nas-firewall-ntfy.service
NTFY_TIMER_FILE=/etc/systemd/system/nas-firewall-ntfy.timer
SYSCTL_V6=/etc/sysctl.d/90-nas-disable-ipv6.conf
DHCPCD_CONF="${DHCPCD_CONF:-/etc/dhcpcd.conf}"
DHCPCD_BEGIN="# BEGIN nas-setup: no IPv6 (04-setup-firewall.sh, ALLOW_IPV6=no)"
DHCPCD_END="# END nas-setup"

# Messages: progress, a problem that does not stop the step, stop with an error.
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

[[ -n "${NAS_SCREEN:-}" ]] || printf '%s\n' \
  '=================================================================' \
  ' Step 4: LAN-only firewall & Internet switch                     ' \
  '================================================================='

# ------------------------------ IPv4 helpers ----------------------------------
# IPv4 arithmetic: an address as one number (192.168.1.20 -> 3232235796), and
# the netmask of a prefix length as a number (24 -> 255.255.255.0). "10#" reads
# a number as decimal even with a leading zero.
ip_to_int() {
    local IFS=. a b c d
    read -r a b c d <<<"$1"
    echo $(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
}
# prefix_mask BITS: the netmask of that prefix length, as a number.
prefix_mask() {
    local bits=$((10#$1))
    if (( bits == 0 )); then
        echo 0
    else
        echo $(( (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
    fi
}
ip_in_cidr() {   # ip_in_cidr IP CIDR
    local ip net mask
    ip="$(ip_to_int "$1")"; net="$(ip_to_int "${2%/*}")"; mask="$(prefix_mask "${2#*/}")"
    (( (ip & mask) == (net & mask) ))
}
# Is it an IPv4 address (four numbers 0-255, no leading zeros)?
valid_ip4() {
    local o='(0|[1-9][0-9]{0,2})' i
    local re="^${o}\\.${o}\\.${o}\\.${o}$"
    [[ "$1" =~ $re ]] || return 1
    for i in 1 2 3 4; do (( 10#${BASH_REMATCH[$i]} <= 255 )) || return 1; done
}
# LAN_V4 may hold several networks ("192.168.1.0/24, 10.8.0.0/24").
lan_list() { local v="${LAN_V4// /}"; printf '%s\n' "${v//,/$'\n'}"; }
ip_in_lan() {   # ip_in_lan IP -> 0 if IP is inside one of the LAN networks
    local net
    while IFS= read -r net; do
        [[ -n "$net" ]] || continue
        if ip_in_cidr "$1" "$net"; then return 0; fi
    done < <(lan_list)
    return 1
}

# The NAS's own address with its prefix length (192.168.1.20/24): the one of the
# network card that leads to the router - Docker's networks have addresses, too -
# else the first one.
own_address() {
    local card
    card="$(ip -4 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }' || true)"
    { ip -4 -o addr show scope global 2>/dev/null || true; } |
        awk -v card="$card" 'NR == 1 { first = $4 } $2 == card && !own { own = $4 } END { print (own ? own : first) }'
}
# home_network ADDRESS/PREFIX: the network this address belongs to; nothing if that
# is not a network at home (private addresses, a usual size): it is then no proposal.
home_network() {
    local ip="${1%/*}" bits="${1##*/}" home net
    if ! valid_ip4 "$ip" || [[ ! "$bits" =~ ^([89]|[12][0-9]|30)$ ]]; then return 0; fi
    for home in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
        ip_in_cidr "$ip" "$home" || continue
        net=$(( $(ip_to_int "$ip") & $(prefix_mask "$bits") ))
        echo "$(( net >> 24 )).$(( net >> 16 & 255 )).$(( net >> 8 & 255 )).$(( net & 255 ))/${bits}"
    done
}
# lan_problem NETWORKS: why the firewall must not be switched on with this answer to
# the LAN question, in words for the owner; nothing if it may. The NAS has to be in
# one of the networks, and so has the computer this SSH session comes from: the
# firewall would lock both out otherwise.
lan_problem() {
    local LAN_V4="$1" ip inside="" own="" both="" client="${SSH_CONNECTION:-}"   # (ip_in_lan reads LAN_V4)
    if [[ -n "$OWN_NET" ]]; then own="Your home network is most likely ${OWN_NET}."; fi
    if ! nas_valid_cidr_list "$LAN_V4"; then
        printf '    %s\n' "\"${LAN_V4}\" is not a network the firewall can use. Write it like" \
            "192.168.1.0/24: the first three numbers of the NAS's address, then" \
            ".0/24. (After the /: 8 to 32. Several networks: with commas.)" ${own:+"$own"}
        return 0
    fi
    for ip in "${HOST_IPS[@]}"; do if ip_in_lan "$ip"; then inside=yes; fi; done
    if [[ -z "$inside" ]]; then
        printf '    %s\n' "The NAS is not in ${LAN_V4}: its address is ${OWN_IP}." ${own:+"$own"}
        return 0
    fi
    client="${client%% *}"; client="${client#::ffff:}"
    if [[ "$client" =~ ^[0-9.]+$ ]] && ! ip_in_lan "$client"; then
        both="$(home_network "${client}/24")"
        printf '    %s\n' "Your computer (${client}) is not in ${LAN_V4}: the" \
            "firewall would lock you out. Press Ctrl+C and go on from a computer in" \
            "your home network, or type both networks with a comma between them${both:+:}" \
            ${both:+"${LAN_V4}, ${both}"}
    fi
}

# Seconds since the start of the NAS: a clock that nobody sets.
uptime_s() { cut -d. -f1 /proc/uptime; }

# ------------------------------ NTP helpers -----------------------------------
ntp_answers() {   # ntp_answers IP [PORT] -> 0 if an NTP server answers within 2 seconds
    local ip="$1" port="${2:-123}" fmt='\x1b' i
    for (( i = 0; i < 47; i++ )); do fmt+='\0'; done      # 48-byte NTP client request
    (
        exec 9<>"/dev/udp/${ip}/${port}" || exit 1
        # shellcheck disable=SC2059
        printf "$fmt" >&9 || exit 1
        LC_ALL=C IFS= read -r -t 2 -n 1 -u 9 byte && [[ -n "$byte" ]]
    ) 2>/dev/null
}

set_omv_time_server() {   # System > Date & Time: use this server; 0 if OMV accepted it
    local cur new
    command -v omv-rpc >/dev/null 2>&1 || return 1
    cur="$(nas_rpc System getTimeSettings 2>/dev/null)" || return 1
    pj has ntpenable ntptimeservers <<<"$cur" || return 1
    new="$(pj set j:ntpenable true s:ntptimeservers "$1" <<<"$cur" | pj drop date | rpc_fit rpc.system.settimesettings)" || return 1
    nas_rpc System setTimeSettings "$new" >/dev/null 2>&1 || return 1
    nas_apply_pending
}

# The time server: offer the router if it answers NTP, else ask; the choice
# goes into the firewall settings and OMV's time settings.
choose_ntp() {
    local gw ans ip bad silent
    local -a ips=()
    if [[ "$ALLOW_NTP_OUT" != "yes" ]]; then
        log "NTP exception: ALLOW_NTP_OUT=\"${ALLOW_NTP_OUT}\" (kept)."
        return 0
    fi
    nas_task "Asking your router for the time"   # (up to 2 seconds: not in the middle of a page)
    gw="$(ip -4 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit } }' || true)"
    silent="Your router${gw:+ (${gw})} does not give out the time."
    if [[ -n "$gw" ]] && ip_in_lan "$gw" && ntp_answers "$gw"; then
        silent=""
        nas_talk "Firewall: the clock"
        cat <<NTP_EOF
The NAS needs the exact time. Your router (${gw}) can give it.
Without the router, the NAS asks time servers on the Internet. One opening
for that (NTP, UDP port 123) then stays open to ANY address, even while
the Internet is blocked - an open door for anything that wants out.

Not sure? Press Enter: the router gives the time, and that door is closed.

NTP_EOF
        ans=""
        IFS=$' \t\n' read -r -p "[?] Use ${gw} as the NAS time server and close the NTP exception? [Y/n] " ans || true
        NAS_UNREAD=""
        if [[ ! "$ans" =~ ^[Nn] ]]; then
            nas_task "Taking the time from your router"
            if set_omv_time_server "$gw"; then
                ALLOW_NTP_OUT="no"
                log "OMV now syncs its clock with ${gw}; NTP to the Internet will be blocked."
            else
                warn "OpenMediaVault did not take your router as its time server. Please do it by hand:
1. In the web page of the NAS, System > Date & Time > Time servers: ${gw}
2. In the file ${CONF_FILE}: ALLOW_NTP_OUT=\"no\"
3. Then type: nas-firewall reload
Until then one opening to the Internet (NTP, UDP port 123) stays open to any address."
            fi
            return 0
        fi
    fi
    nas_talk "Firewall: the clock"
    [[ -z "$silent" ]] || echo "$silent"
    cat <<'NTP_EOF'
The NAS asks time servers on the Internet. One opening for that (NTP, UDP
port 123) stays open to ANY address, even while the Internet is blocked -
an open door for anything that wants out. At home that is usually
acceptable.

Not sure? Press Enter.

To open it only for certain time servers, type their IPv4 addresses, with
commas between them. Enter the same ones in the web page of the NAS, too:
System > Date & Time.

NTP_EOF
    while true; do
        ans=""
        IFS=$' \t\n' read -r -p "[?] NTP server addresses [any]: " ans || true
        NAS_UNREAD=""
        ans="${ans// /}"
        [[ -n "$ans" ]] || return 0
        bad=""
        IFS=',' read -r -a ips <<<"$ans"
        for ip in "${ips[@]}"; do valid_ip4 "$ip" || bad="${ip:-,}"; done
        [[ -n "$bad" ]] || break
        nas_say "    \"${bad}\" is not an IPv4 address (such as 192.168.1.1)."
    done
    ALLOW_NTP_OUT="$ans"
}

# ----------------------------------- IPv6 -------------------------------------
# ALLOW_IPV6="no": besides the firewall rules, tell the kernel not to use IPv6
# on any network interface, now and after every reboot. The loopback interface
# keeps ::1 because local services expect it; nothing of that leaves the
# machine. The kernel parameter ipv6.disable=1 is deliberately NOT used: it
# removes IPv6 sockets altogether, and services that open one (OMV's web server
# among them) can then fail to start.
# dhcpcd (the DHCP client of Debian's ifupdown) also asks for IPv6 and then
# logs "ipv6_addaddr1: Permission denied" at every boot because the kernel
# refuses the address. "ipv4only" stops it from trying. The block goes to the
# top of the file: options after an "interface" line apply only to that
# interface. Takes effect the next time dhcpcd starts (boot or ifdown/ifup).
# set_dhcpcd_ipv4only on|off - returns 0 if the file changed, 1 if not.
set_dhcpcd_ipv4only() {
    local tmp
    [[ -f "$DHCPCD_CONF" ]] || return 1
    tmp="$(mktemp)" || return 1
    # (Called in a condition, where a failed command does not stop the step:
    # each write is checked, so a half-written copy never replaces the file.)
    if ! awk -v b="$DHCPCD_BEGIN" -v e="$DHCPCD_END" \
        '$0 == b { skip = 1; next } skip && $0 == e { skip = 0; next } !skip' "$DHCPCD_CONF" > "$tmp"; then
        rm -f "$tmp"
        warn "Could not write a temporary copy of ${DHCPCD_CONF}; the file is left as it is. Is the disk full? This shows it: df -h /"
        return 1
    fi
    if [[ "$1" == "on" ]]; then
        if ! { printf '%s\n' "$DHCPCD_BEGIN" \
            "# This NAS does not use IPv6: no DHCPv6, no router solicitation, no IPv6 address." \
            "ipv4only" "$DHCPCD_END"
          cat "$tmp"; } > "${tmp}.new"; then
            rm -f "$tmp" "${tmp}.new"
            warn "Could not write a temporary copy of ${DHCPCD_CONF}; the file is left as it is. Is the disk full? This shows it: df -h /"
            return 1
        fi
        mv -f "${tmp}.new" "$tmp"
    fi
    if cmp -s "$tmp" "$DHCPCD_CONF"; then
        rm -f "$tmp"
        return 1
    fi
    # Rewritten in place: keeps owner and mode. A write that fails may have
    # cut the file off: its complete new text then stays in the temporary copy.
    if ! cat "$tmp" > "$DHCPCD_CONF"; then
        warn "Could not write ${DHCPCD_CONF} (is the disk full? df -h / shows it): it may be cut off now, and the NAS may then come up without its network. Its complete text is in ${tmp}. Free some space, then: cp ${tmp} ${DHCPCD_CONF}"
        return 1
    fi
    rm -f "$tmp"
    return 0
}

# IPv6 off (or on again): kernel setting, dhcpcd, and a check of every interface.
apply_ipv6_policy() {
    local f name left=""
    if [[ "$ALLOW_IPV6" == "yes" ]]; then
        if [[ -f "$SYSCTL_V6" ]]; then
            rm -f "$SYSCTL_V6"
            sysctl -q -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1 || true
            sysctl -q -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1 || true
            log "IPv6 is enabled in the kernel again (the firewall accepts link-local only)."
        fi
        if set_dhcpcd_ipv4only off; then
            log "dhcpcd may ask for IPv6 again (${DHCPCD_CONF}; from its next start)."
        fi
        return 0
    fi
    if set_dhcpcd_ipv4only on; then
        log "dhcpcd no longer asks for IPv6 (ipv4only in ${DHCPCD_CONF}; from its next start)."
    fi
    cat > "$SYSCTL_V6" <<'SYSCTL_EOF'
# Written by 04-setup-firewall.sh (ALLOW_IPV6="no"): this NAS does not use IPv6.
# No network interface gets an IPv6 address. The loopback interface keeps ::1
# for local services. The order of the lines matters.
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 0
SYSCTL_EOF
    chmod 0644 "$SYSCTL_V6"
    if ! sysctl -q -p "$SYSCTL_V6" >/dev/null 2>&1; then
        log "WARNING: Could not apply ${SYSCTL_V6} now; it takes effect at the next boot (the firewall drops IPv6 in any case)."
        return 0
    fi
    for f in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
        [[ -r "$f" ]] || continue
        name="${f%/disable_ipv6}"; name="${name##*/}"
        case "$name" in all|default|lo) continue ;; esac
        if [[ "$(cat "$f" 2>/dev/null || echo 1)" != "1" ]]; then left+="${left:+, }${name}"; fi
    done
    if [[ -n "$left" ]]; then
        warn "IPv6 is still on for ${left}: something switches it on again. The firewall drops it in any case. To switch it off for good, in the web page of the NAS: Network > Interfaces > (edit) > IPv6 > Method = Disabled"
    else
        log "IPv6 is switched off on all network interfaces (permanent: ${SYSCTL_V6})."
    fi
}

# ------------------------- OMV Scheduled Tasks (GUI) --------------------------
# Creates on-demand OMV scheduled tasks for nas-internet. Never fatal: the
# firewall works without them.
add_gui_tasks() {
    local minutes="$1" jobs t cmd comment payload out uuid created=0 refused=""
    local -a new_uuids=()
    if ! command -v omv-rpc >/dev/null 2>&1 || ! command -v omv-confdbadm >/dev/null 2>&1 || \
       ! command -v jq >/dev/null 2>&1; then
        warn "The buttons for the Internet switch are not in the web page: omv-rpc, omv-confdbadm or jq is missing. The switch itself works: nas internet on, nas internet off. To add the buttons later: bash ${SCRIPT_DIR}/04-setup-firewall.sh --gui-tasks"
        return 0
    fi
    jobs="$(omv-confdbadm read conf.system.cron.job 2>/dev/null || true)"
    jobs="$(jq -c 'if type == "array" then . elif type == "object" then [.] else [] end' <<<"${jobs:-[]}" 2>/dev/null || echo '[]')"

    local -a tasks=(
        "/usr/local/sbin/nas-internet on ${minutes}|NAS firewall: Internet ON for ${minutes} min, then auto-off. On demand only: select and click Run."
        "/usr/local/sbin/nas-internet off|NAS firewall: Internet OFF. On demand only: select and click Run."
        "/usr/local/sbin/nas-internet status|NAS firewall: show Internet status. On demand only: select and click Run."
    )
    for t in "${tasks[@]}"; do
        cmd="${t%%|*}"; comment="${t#*|}"
        if [[ "$(jq --arg c "$cmd" '[.[] | select(.command == $c)] | length' <<<"$jobs")" -gt 0 ]]; then
            log "OMV scheduled task already exists: ${cmd}"
            continue
        fi
        # Schedule 0:00 on February 31st: a valid cron line that never fires.
        payload="$(jq -cn --arg uuid "$OMV_NEW_UUID" --arg cmd "$cmd" --arg comment "$comment" \
            '{uuid:$uuid, enable:true, execution:"exactly",
              minute:["0"], everynminute:false, hour:["0"], everynhour:false,
              dayofmonth:["31"], everyndayofmonth:false, month:["2"], dayofweek:["*"],
              username:"root", command:$cmd, sendemail:false, comment:$comment,
              type:"userdefined"}')"
        # lint: direct-ok its output: the new task's uuid, or why OMV refused it
        if out="$(omv-rpc -u admin Cron set "$payload" 2>&1)"; then
            uuid="$(jq -r '.uuid // empty' <<<"$out" 2>/dev/null || true)"
            [[ -n "$uuid" ]] && new_uuids+=("$uuid")
            created=$((created + 1))
            log "Created OMV scheduled task: ${cmd}"
        else
            log "WARNING: OMV refused the scheduled task '${cmd}': ${out}"
            refused+="${refused:+, }${cmd}"
        fi
    done

    if (( created > 0 )); then
        omv-salt deploy run cron >/dev/null 2>&1 ||
            log "WARNING: omv-salt deploy run cron failed; the pending changes are applied next."
        for uuid in "${new_uuids[@]}"; do
            [[ -e "/var/lib/openmediavault/cron.d/userdefined-${uuid}" ]] || \
                log "WARNING: Task ${uuid} has no wrapper script yet; the pending changes are applied next."
        done
    fi
    if [[ -n "$refused" ]]; then
        warn "OpenMediaVault did not take the buttons for the Internet switch into its web page. The switch itself works: nas internet on, nas internet off.
To add them by hand: System > Scheduled Tasks > Create, user root, day 31 of February (it never comes, so they run only when you click Run).
One for each of these commands: ${refused}"
    fi
    log "GUI switch: System > Scheduled Tasks > select a 'NAS firewall' task > Run."
}

# ------------------------------ Settings file ---------------------------------
# fw_conf_check FILE: the settings file is read as shell text - here, and by
# nas-firewall, which tests it the same way (write_fw_tool below: change both).
# Before that, every line must be empty, a # comment or one setting:
# KEY="value" (without ", $, ` and \), KEY='value' or KEY=word, and a comment
# after a value needs a blank before its #. A slip in a hand edit is then named
# instead of being run as a command. Stops with the line that is not understood.
fw_conf_check() {
    local value line bad
    value='"[^"$`\\]*"|'"'[^']*'"'|[A-Za-z0-9.,/:_-]*'
    line="^[[:blank:]]*(#.*)?\$|^[[:blank:]]*[A-Za-z_][A-Za-z0-9_]*=(${value})([[:blank:]]+#.*)?[[:blank:]]*\$"
    bad="$(LC_ALL=C grep -aEvn -m 1 -- "$line" "$1")" || [[ $? -eq 1 ]] || die "Could not check ${1} (grep failed)."
    # (Named on its own: printed with the line, the carriage return would let
    # the rest of the message overwrite its beginning on the terminal.)
    [[ "$bad" != *$'\r' ]] ||
        die "Line ${bad%%:*} of ${1} ends with a Windows line ending (CR LF). Save the file with Unix line endings (for example: sed -i 's/\\r\$//' ${1}), then run this again."
    [[ -z "$bad" ]] ||
        die "Line ${bad%%:*} of ${1} is not understood: ${bad#*:} - a line holds one setting such as LAN_V4=\"192.168.1.0/24\" or a # comment (after a value: a blank before the #). Correct it, then run this again."
}

# ----------------------------- nas-firewall tool ------------------------------
# write_fw_tool FILE: writes the tool. It reads its settings from the config
# file each time it runs.
write_fw_tool() {
cat > "$1" <<'FW_EOF'
#!/usr/bin/env bash
# nas-firewall: LAN-only nftables firewall for this NAS (installed by 04-setup-firewall.sh).
#   nas-firewall start               load rules, Internet BLOCKED (used at boot)
#   nas-firewall reload              re-read the config, keep the Internet state
#   nas-firewall stop                remove the rules (NAS fully open!)
#   nas-firewall status [--brief]
#   nas-firewall internet on [MIN] | off | status   (same as nas-internet)
#   nas-firewall ntfy-refresh        look up ntfy.sh again (iPhone; nas-firewall-ntfy.timer)
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# The revision of this tool: the setup renews an older one (00-install-all.sh,
# step 10). 2026-11_01: status shows why the outbound counter is empty.
# 2026-12_04: "on 08" sets the auto-off too; a LAN_V4 entry nftables cannot
# take is left out with a message instead of stopping all the rules.
# 2026-12_07: the settings file is tested line by line before it is read.
# 2026-12_09: "internet off" does not need the settings file, and says BLOCKED
# only when the Internet is blocked. 2026-12_10: nor does "stop".
NAS_FW_REV=20261210

CONF=/etc/nas-firewall/nas-firewall.conf
RUN_DIR=/run/nas-firewall
UNTIL_FILE="${RUN_DIR}/internet-until"
TIMER_UNIT=nas-internet-autooff
# The addresses of ntfy.sh, for an iPhone's wake-up calls: "ADDRESS LAST-SEEN"
# (Unix time) per line, kept over reboots. One not seen for a day is dropped.
STATE_DIR=/var/lib/nas-firewall
NTFY_HOST=ntfy.sh
NTFY_CACHE="${STATE_DIR}/ntfy-addresses"
NTFY_KEEP=86400
# The NAS's DNS servers: systemd-resolved's list when it runs, else resolv.conf.
RESOLVED_LIST=/run/systemd/resolve/resolv.conf
RESOLV_CONF=/etc/resolv.conf

# Stop with an error message.
die() { echo "nas-firewall: $*" >&2; exit 1; }
[[ "$EUID" -eq 0 ]] || die "run as root."
# "internet off" and "stop" need no setting, so they read none (LAN_V4 only has
# to be set): a slip in the settings file must not keep the Internet open, nor
# the owner locked out. (Not the stop that systemd itself runs: in a "systemctl
# restart" the start that follows would refuse the file, with the rules gone.)
if [[ "${1:-} ${2:-}" == "internet off" ]] ||
   [[ "${1:-}" == "stop" && "${SYSTEMD_EXEC_PID:-}" != "$$" ]]; then CONF=/dev/null; LAN_V4="-"; fi
[[ -r "$CONF" ]] || die "missing $CONF"
# The settings are read as shell text. Before that, every line must be empty,
# a # comment or one setting: KEY="value" (without ", $, ` and \),
# KEY='value' or KEY=word, and a comment after a value needs a blank before
# its #. A slip in a hand edit is then named here instead of being run as a
# command. (Step 04 tests the file the same way before it reads it.)
CONF_VALUE='"[^"$`\\]*"|'"'[^']*'"'|[A-Za-z0-9.,/:_-]*'
CONF_LINE="^[[:blank:]]*(#.*)?\$|^[[:blank:]]*[A-Za-z_][A-Za-z0-9_]*=(${CONF_VALUE})([[:blank:]]+#.*)?[[:blank:]]*\$"
conf_bad="$(LC_ALL=C grep -aEvn -m 1 -- "$CONF_LINE" "$CONF")" || [[ $? -eq 1 ]] || die "could not check $CONF (grep failed)."
[[ "$conf_bad" != *$'\r' ]] ||
    die "line ${conf_bad%%:*} of $CONF ends with a Windows line ending (CR LF). Save the file with Unix line endings (for example: sed -i 's/\\r\$//' $CONF), then: nas-firewall reload"
[[ -z "$conf_bad" ]] ||
    die "line ${conf_bad%%:*} of $CONF is not understood: ${conf_bad#*:} - a line holds one setting such as LAN_V4=\"192.168.1.0/24\" or a # comment (after a value: a blank before the #). Correct it, then: nas-firewall reload"
# shellcheck disable=SC1090
. "$CONF"
: "${LAN_V4:?LAN_V4 is not set in $CONF}"
ALLOW_NTP_OUT="${ALLOW_NTP_OUT:-yes}"
INTERNET_DEFAULT_MINUTES="${INTERNET_DEFAULT_MINUTES:-60}"
CONTAINER_TO_HOST="${CONTAINER_TO_HOST:-no}"
CONTAINER_TO_LAN="${CONTAINER_TO_LAN:-no}"
CONTAINER_DNS="${CONTAINER_DNS:-yes}"
ALLOW_IPV6="${ALLOW_IPV6:-no}"
ALLOW_NTFY_OUT="${ALLOW_NTFY_OUT:-no}"

GATE_RULE='counter reject with icmpx admin-prohibited comment "Internet blocked (nas-internet on to open)"'

# The optional settings are checked here: an entry that is not understood is
# ignored with a message instead of breaking the whole ruleset (which would
# leave the NAS without its firewall at boot).
is_ip4() {
    local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    [[ "$1" =~ ^${o}\.${o}\.${o}\.${o}$ ]]
}
# An IPv4 address, or a network like 192.168.1.0/24?
is_net4() {
    if is_ip4 "$1"; then return 0; fi
    [[ "$1" == */* ]] && is_ip4 "${1%/*}" && [[ "${1#*/}" =~ ^([0-9]|[12][0-9]|3[0-2])$ ]]
}
# LAN_V4, the networks that may reach the NAS: an entry nftables cannot take
# (a typo in a hand edit) is left out with a message, so the others still
# load. need_lan puts the rest into LAN_SET and stops when none is left.
LAN_SET=""
need_lan() {
    local net
    local -a nets=()
    IFS=', ' read -r -a nets <<<"$LAN_V4"
    LAN_SET=""
    for net in "${nets[@]}"; do
        [[ -n "$net" ]] || continue
        if is_net4 "$net"; then
            LAN_SET+="${LAN_SET:+, }${net}"
        else
            echo "nas-firewall: ignoring LAN_V4 entry '${net}' (not an IPv4 network such as 192.168.1.0/24)" >&2
        fi
    done
    [[ -n "$LAN_SET" ]] ||
        die "LAN_V4 in ${CONF} holds no network the firewall can use (such as 192.168.1.0/24): fix it, then: nas-firewall reload"
}

# The nftables rule that lets time requests (NTP) out, from ALLOW_NTP_OUT.
ntp_rule() {
    local v="${ALLOW_NTP_OUT//[[:space:]]/}" ip list=""
    local -a ips=()
    case "$v" in
        yes) echo 'udp dport 123 accept comment "NTP to any server"'; return 0 ;;
        no|"") return 0 ;;
    esac
    IFS=',' read -r -a ips <<<"$v"
    for ip in "${ips[@]}"; do
        if is_ip4 "$ip"; then
            list+="${list:+, }${ip}"
        else
            echo "nas-firewall: ignoring ALLOW_NTP_OUT entry '${ip}' (not an IPv4 address)" >&2
        fi
    done
    if [[ -n "$list" ]]; then
        echo "ip daddr { ${list} } udp dport 123 accept comment \"NTP to listed servers\""
    fi
}

# ------------------------- ntfy.sh, for an iPhone -----------------------------
# ALLOW_NTFY_OUT="yes" (step 10, iPhone): the ntfy server - and only that
# program - may reach ntfy.sh over HTTPS, and nothing else. nftables knows no
# names, so the firewall keeps ntfy.sh's addresses in a list (set ntfy_up4),
# looked up again every 10 minutes (nas-firewall-ntfy.timer) and at each
# reload. To look the name up, the server and systemd-resolved (which looks
# names up for it) may ask the NAS's own DNS servers (set ntfy_dns4) - only
# those, and only DNS. Programs are told apart by the user they run as.

# The account the ntfy server runs as, "NAME UID GID": _ntfy (Debian's
# package) or ntfy (the package from ntfy.sh). Empty if there is none.
ntfy_account() {
    getent passwd _ntfy ntfy 2>/dev/null | awk -F: 'NR == 1 { print $1, $3, $4 }' || true
}

# The DNS servers the NAS itself asks (IPv4, without the local 127.0.0.53):
# systemd-resolved's list when it runs, else /etc/resolv.conf.
own_dns_servers() {
    local f="$RESOLV_CONF" ip
    if [[ -r "$RESOLVED_LIST" ]]; then f="$RESOLVED_LIST"; fi
    while IFS= read -r ip; do
        if is_ip4 "$ip" && [[ "$ip" != 127.* ]]; then printf '%s\n' "$ip"; fi
    done < <(awk '$1 == "nameserver" && !seen[$2]++ { print $2 }' "$f" 2>/dev/null || true)
}

# The known addresses of ntfy.sh (from the list kept in NTFY_CACHE).
ntfy_known() {
    local a t
    [[ -r "$NTFY_CACHE" ]] || return 0
    while read -r a t; do
        if is_ip4 "$a" && [[ "$t" =~ ^[0-9]+$ ]]; then printf '%s\n' "$a"; fi
    done < "$NTFY_CACHE"
}

# Lines -> "a, b, c" (for nftables).
comma_list() { paste -sd, - | sed 's/,/, /g'; }

# The users the rules match: NTFY_UID (the server) and NTFY_DNS_UIDS (the
# server and systemd-resolved). Both empty without ALLOW_NTFY_OUT="yes" or
# without an ntfy user.
NTFY_UID=""; NTFY_DNS_UIDS=""
ntfy_users() {
    local name="" uid="" gid="" ruid
    NTFY_UID=""; NTFY_DNS_UIDS=""
    [[ "$ALLOW_NTFY_OUT" == "yes" ]] || return 0
    read -r name uid gid <<<"$(ntfy_account)" || true
    if [[ ! "$uid" =~ ^[0-9]+$ ]]; then
        echo "nas-firewall: ALLOW_NTFY_OUT is yes, but there is no ntfy user (ntfy not installed?) - ignored" >&2
        return 0
    fi
    NTFY_UID="$uid"; NTFY_DNS_UIDS="$uid"
    ruid="$(getent passwd systemd-resolve 2>/dev/null | awk -F: 'NR == 1 { print $3 }' || true)"
    if [[ "$ruid" =~ ^[0-9]+$ && "$ruid" != "$uid" ]]; then NTFY_DNS_UIDS="{ ${uid}, ${ruid} }"; fi
}

# nas-firewall ntfy-refresh: look ntfy.sh up and put its addresses into the
# list, the NAS's DNS servers into theirs. The lookup runs as the ntfy server's
# user, so it passes the firewall the way the server's own does. A lookup that
# fails changes nothing, and an address seen within the last day stays
# allowed: a failed lookup or a changed answer does not cut off the wake-up
# calls. Quiet unless the lookup fails.
ntfy_refresh() {
    local name="" uid="" gid="" now a up dns
    local -a found=() fresh=()
    [[ "$ALLOW_NTFY_OUT" == "yes" ]] || return 0
    nft list set inet nasfw ntfy_up4 >/dev/null 2>&1 || return 0   # no rules for ntfy loaded
    read -r name uid gid <<<"$(ntfy_account)" || true
    [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]] || return 0
    if command -v setpriv >/dev/null 2>&1; then
        mapfile -t found < <(setpriv --reuid="$uid" --regid="$gid" --clear-groups -- \
            timeout 15 getent ahostsv4 "$NTFY_HOST" 2>/dev/null | awk '!seen[$1]++ { print $1 }' || true)
    else
        mapfile -t found < <(timeout 15 getent ahostsv4 "$NTFY_HOST" 2>/dev/null | awk '!seen[$1]++ { print $1 }' || true)
    fi
    for a in "${found[@]}"; do
        if is_ip4 "$a" && [[ "$a" != 127.* && "$a" != 0.* ]]; then fresh+=("$a"); fi
    done
    if (( ${#fresh[@]} > 0 )); then
        now="$(date +%s)"
        mkdir -p "$STATE_DIR"
        {
            if [[ -r "$NTFY_CACHE" ]]; then cat "$NTFY_CACHE"; fi
            for a in "${fresh[@]}"; do printf '%s %s\n' "$a" "$now"; done
        } | awk -v now="$now" -v keep="$NTFY_KEEP" '
            NF == 2 && $2 ~ /^[0-9]+$/ { if (!($1 in t) || $2 + 0 > t[$1]) t[$1] = $2 + 0 }
            END { for (a in t) if (now - t[a] <= keep) print a, t[a] }' | sort > "${NTFY_CACHE}.new"
        mv -f "${NTFY_CACHE}.new" "$NTFY_CACHE"
    else
        echo "nas-firewall: could not look up ${NTFY_HOST}; the addresses known so far stay allowed." >&2
    fi
    up="$(ntfy_known | comma_list)"
    dns="$(own_dns_servers | comma_list)"
    {
        echo "flush set inet nasfw ntfy_up4"
        if [[ -n "$up" ]]; then echo "add element inet nasfw ntfy_up4 { ${up} }"; fi
        echo "flush set inet nasfw ntfy_dns4"
        if [[ -n "$dns" ]]; then echo "add element inet nasfw ntfy_dns4 { ${dns} }"; fi
    } | nft -f -
}

render() {   # render offline|online
    local gate="" ntp ntfy="" ntfy_sets="" up dns c_in c_fwd dns_in="" dns_fwd="" nl=$'\n\t\t'
    local v6_first_in="" v6_first_fwd="" v6_first_out="" v6_in="" v6_out=""
    [[ "$1" == "offline" ]] && gate="$GATE_RULE"
    if [[ "$ALLOW_IPV6" == "yes" ]]; then
        v6_in=$'ip6 saddr fe80::/10 accept comment "IPv6 link-local (same LAN segment)"\n\t\ticmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept'
        v6_out=$'ip6 daddr { fe80::/10, ff00::/8 } accept\n\t\ticmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert } accept'
    else
        v6_first_in='meta nfproto ipv6 counter drop comment "IPv6 is not used"'
        v6_first_fwd='meta nfproto ipv6 counter drop comment "IPv6 is not used"'
        v6_first_out='meta nfproto ipv6 counter reject with icmpx admin-prohibited comment "IPv6 is not used"'
    fi
    ntp="$(ntp_rule)"
    ntfy_users
    if [[ -n "$NTFY_UID" ]]; then
        ntfy="meta skuid ${NTFY_UID} ip daddr @ntfy_up4 tcp dport 443 accept comment \"ntfy server -> ntfy.sh (iPhone)\""
        ntfy+="${nl}meta skuid ${NTFY_DNS_UIDS} ip daddr @ntfy_dns4 udp dport 53 accept comment \"DNS for the ntfy server (iPhone)\""
        ntfy+="${nl}meta skuid ${NTFY_DNS_UIDS} ip daddr @ntfy_dns4 tcp dport 53 accept comment \"DNS for the ntfy server (iPhone)\""
        ntp+="${ntp:+$nl}${ntfy}"
        up="$(ntfy_known | comma_list)"
        dns="$(own_dns_servers | comma_list)"
        ntfy_sets=$'\n\n\t# ntfy.sh (nas-firewall ntfy-refresh), and the DNS servers the NAS asks.\n\tset ntfy_up4 {\n\t\ttype ipv4_addr'
        [[ -z "$up" ]] || ntfy_sets+=$'\n\t\t'"elements = { ${up} }"
        ntfy_sets+=$'\n\t}\n\tset ntfy_dns4 {\n\t\ttype ipv4_addr'
        [[ -z "$dns" ]] || ntfy_sets+=$'\n\t\t'"elements = { ${dns} }"
        ntfy_sets+=$'\n\t}'
    fi
    if [[ "$CONTAINER_DNS" == "yes" ]]; then
        dns_in=$'udp dport 53 accept comment "container DNS"\n\t\ttcp dport 53 accept comment "container DNS"'
        dns_fwd=$'ip daddr @lan4 udp dport 53 accept comment "container DNS"\n\t\tip daddr @lan4 tcp dport 53 accept comment "container DNS"'
    fi
    if [[ "$CONTAINER_TO_HOST" == "yes" ]]; then
        c_in='accept comment "containers -> host allowed"'
    else
        c_in="${dns_in}"$'\n\t\tcounter reject with icmpx admin-prohibited comment "container -> host blocked"'
    fi
    if [[ "$CONTAINER_TO_LAN" == "yes" ]]; then
        c_fwd='ip daddr @lan4 accept comment "containers -> LAN allowed"'
    else
        c_fwd="${dns_fwd}"$'\n\t\tip daddr @lan4 counter reject with icmpx admin-prohibited comment "container -> LAN blocked"'
    fi
    cat <<EOF
table inet nasfw
delete table inet nasfw
table inet nasfw {
	set lan4 {
		type ipv4_addr
		flags interval
		elements = { ${LAN_SET} }
	}${ntfy_sets}

	# Empty = Internet open. One reject rule = Internet blocked.
	chain egress_gate {
		${gate}
	}

	# New connections from a container to the NAS itself.
	chain container_in {
		${c_in}
	}

	# New connections from a container to anything outside the NAS.
	chain from_container {
		oifname "docker0" accept
		oifname "br-*" accept
		${c_fwd}
		jump egress_gate
		accept
	}

	chain input {
		type filter hook input priority filter; policy drop;
		iifname "lo" accept
		${v6_first_in}
		ct state invalid drop
		ct state established,related accept
		iifname "docker0" jump container_in
		iifname "br-*" jump container_in
		ip saddr @lan4 accept comment "LAN: web UI, SSH, SMB, apps"
		${v6_in}
		udp sport 67 udp dport 68 accept comment "DHCP replies"
		counter comment "dropped: not from LAN"
	}

	chain forward {
		type filter hook forward priority filter; policy accept;
		${v6_first_fwd}
		ct state established,related accept
		iifname "docker0" jump from_container
		iifname "br-*" jump from_container
		ip saddr @lan4 accept comment "LAN -> published container ports"
		counter drop comment "dropped: forwarded traffic not from LAN"
	}

	chain output {
		type filter hook output priority filter; policy accept;
		oifname "lo" accept
		${v6_first_out}
		ct state established,related accept
		oifname "docker0" accept
		oifname "br-*" accept
		ip daddr @lan4 accept
		ip daddr { 224.0.0.0/4, 255.255.255.255 } accept comment "multicast/broadcast discovery"
		${v6_out}
		udp sport 68 udp dport 67 accept comment "DHCP requests"
		${ntp}
		jump egress_gate
	}
}
EOF
}

# Are the firewall rules loaded?
table_present() { nft list table inet nasfw >/dev/null 2>&1; }

internet_mode() {   # prints disabled|blocked|open
    local gate
    table_present || { echo disabled; return 0; }
    gate="$(nft list chain inet nasfw egress_gate 2>/dev/null || true)"   # no pipe: SIGPIPE-safe
    if [[ "$gate" == *reject* ]]; then echo blocked; else echo open; fi
}

# Cancel the timer that closes the Internet again.
stop_autooff() {
    systemctl stop "${TIMER_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl reset-failed "${TIMER_UNIT}.timer" "${TIMER_UNIT}.service" >/dev/null 2>&1 || true
    rm -f "$UNTIL_FILE"
}

# The reject rule into the gate: Internet blocked.
block_internet() {
    nft -f - <<EOF
flush chain inet nasfw egress_gate
add rule inet nasfw egress_gate ${GATE_RULE}
EOF
}

counter_of() {   # counter_of CHAIN COMMENT-SUBSTRING
    nft list chain inet nasfw "$1" 2>/dev/null | \
        awk -v c="$2" 'index($0, c) { for (i = 1; i <= NF; i++) if ($i == "packets") print $(i + 1) }'
}

# nas-internet on [MINUTES]: open the Internet, closing it again after MINUTES.
internet_on() {
    local minutes="${1:-$INTERNET_DEFAULT_MINUTES}"
    [[ "$minutes" =~ ^[0-9]+$ ]] || die "minutes must be a number (0 = until 'nas-internet off')."
    minutes=$((10#$minutes))   # 08 is 8: with a leading 0, bash reads a number as octal
    table_present || { echo "Firewall is not running: the Internet is not restricted."; return 0; }
    stop_autooff
    mkdir -p "$RUN_DIR"
    if (( minutes > 0 )); then
        # The timer that closes it again comes first, the opening last: if the
        # timer cannot be set, the Internet stays blocked (or is blocked again,
        # when it was open) instead of staying open for good.
        if ! systemd-run --quiet --unit="$TIMER_UNIT" --on-active="${minutes}min" \
                --timer-property=AccuracySec=1s /usr/local/sbin/nas-firewall internet off; then
            if block_internet; then
                die "could not set the timer that closes the Internet again (systemd-run failed): the Internet stays BLOCKED."
            fi
            die "could not set the timer that closes the Internet again, nor block it: run 'nas-internet off'."
        fi
        echo $(( $(date +%s) + minutes * 60 )) > "$UNTIL_FILE"
        nft flush chain inet nasfw egress_gate
        echo "Internet OPEN for ${minutes} minutes (auto-off at $(date -d "@$(cat "$UNTIL_FILE")" '+%H:%M'))."
    else
        nft flush chain inet nasfw egress_gate
        echo "Internet OPEN until you run: nas-internet off"
    fi
}

# nas-internet off: block the Internet again. It says BLOCKED and cancels the
# timer only when the rule is in the gate; otherwise it stops with an error.
internet_off() {
    table_present ||
        die "the firewall is not running, so nothing blocks the Internet. Start it: systemctl restart nas-firewall   (if step 04 was not confirmed with KEEP: run step 04 again)"
    block_internet || true   # (the next line looks at the result)
    [[ "$(internet_mode)" == "blocked" ]] ||
        die "could not block the Internet: it is still OPEN. Load the firewall's rules again: systemctl restart nas-firewall; nas-firewall status"
    # Only the timer is stopped: this may itself run from the auto-off service.
    systemctl stop "${TIMER_UNIT}.timer" >/dev/null 2>&1 || true
    rm -f "$UNTIL_FILE"
    echo "Internet BLOCKED (LAN access unchanged). Connections opened while online may continue until they close."
}

# nas-internet status: open or blocked, and until when.
status() {
    local mode until_s left blocked
    mode="$(internet_mode)"
    if [[ "$mode" == "disabled" ]]; then
        echo "Firewall:  NOT ACTIVE - the NAS is reachable from everywhere and has full Internet access."
        echo "           Start it with: systemctl restart nas-firewall   (if step 04 was not confirmed with KEEP: run step 04 again)"
        return 0
    fi
    echo "Firewall:  active (nftables table inet nasfw)"
    echo "LAN:       ${LAN_V4}   (only source allowed to reach the NAS)"
    case "$mode" in
        blocked) echo "Internet:  BLOCKED   (open temporarily: nas-internet on [MINUTES])" ;;
        open)
            if [[ -r "$UNTIL_FILE" ]]; then
                until_s="$(cat "$UNTIL_FILE")"; left=$(( (until_s - $(date +%s) + 59) / 60 ))
                echo "Internet:  OPEN - auto-off at $(date -d "@${until_s}" '+%H:%M') (in about ${left} min)"
            else
                echo "Internet:  OPEN - until 'nas-internet off'"
            fi ;;
    esac
    echo "NTP out:   ${ALLOW_NTP_OUT}   (while blocked: no = LAN time server only, yes = any host)"
    echo "Containers: to NAS=${CONTAINER_TO_HOST}  to LAN=${CONTAINER_TO_LAN}  DNS=${CONTAINER_DNS}"
    if [[ "$ALLOW_NTFY_OUT" == "yes" ]]; then
        local n last
        n="$(ntfy_known | wc -l)"
        last="$(awk 'm < $2 + 0 { m = $2 + 0 } END { print m + 0 }' "$NTFY_CACHE" 2>/dev/null || echo 0)"
        if (( n > 0 )); then
            echo "ntfy out:  yes   (only the ntfy server, only to ntfy.sh: ${n} address(es), looked up $(date -d "@${last}" '+%F %H:%M'); iPhone: step 10)"
        else
            echo "ntfy out:  yes   (only the ntfy server, only to ntfy.sh - NOT looked up yet: nas-firewall ntfy-refresh; iPhone: step 10)"
        fi
    fi
    if [[ "$ALLOW_IPV6" == "yes" ]]; then
        echo "IPv6:      link-local only (same network segment)"
    else
        echo "IPv6:      OFF (dropped by the firewall; kernel disable_ipv6=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo '?'))"
    fi
    [[ "${1:-}" == "--brief" ]] && return 0
    echo "Dropped inbound packets (not from LAN):   $(counter_of input 'not from LAN')"
    echo "Dropped forwarded packets (not from LAN): $(counter_of forward 'not from LAN')"
    blocked="$(counter_of egress_gate 'Internet blocked' || true)"
    echo "Blocked outbound attempts:                ${blocked:-- (the Internet is open; counted while it is blocked)}"
    echo "Blocked container -> NAS attempts:        $(counter_of container_in 'host blocked' || true)"
    echo "Blocked container -> LAN attempts:        $(counter_of from_container 'LAN blocked' || true)"
}

case "${1:-status}" in
    start)
        need_lan
        stop_autooff
        render offline | nft -f -
        echo "Firewall started: LAN-only access, Internet BLOCKED." ;;
    reload)
        need_lan
        mode="$(internet_mode)"
        if [[ "$mode" == "open" ]]; then render online | nft -f -; else render offline | nft -f -; fi
        ntfy_refresh || true
        echo "Firewall reloaded (Internet: $(internet_mode))." ;;
    stop)
        stop_autooff
        nft delete table inet nasfw 2>/dev/null || true
        echo "Firewall stopped: the NAS is NOT protected now." ;;
    status) status "${2:-}" ;;
    internet)
        case "${2:-status}" in
            on)     internet_on "${3:-}" ;;
            off)    internet_off ;;
            status) status --brief ;;
            *)      die "usage: nas-internet on [MINUTES] | off | status" ;;
        esac ;;
    ntfy-refresh) ntfy_refresh ;;
    render) need_lan; render "${2:-offline}" ;;   # print the ruleset (debugging)
    *) die "usage: nas-firewall start | stop | reload | status [--brief] | internet on [MIN]|off|status | ntfy-refresh" ;;
esac
FW_EOF
chmod 0755 "$1"
}

# install_fw_tool: writes the tool next to the installed one and moves it into
# place only after the ruleset it generates from the config file has passed
# 'nft -c'. Returns 1, leaving the installed tool as it was, if it does not.
install_fw_tool() {
    write_fw_tool "${FW_BIN}.new"
    if ! "${FW_BIN}.new" render offline | nft -c -f -; then
        rm -f "${FW_BIN}.new"
        return 1
    fi
    mv -f "${FW_BIN}.new" "$FW_BIN"
}

# install_unit FILE < content: write a unit file if its content changes;
# returns 0 if it changed.
install_unit() {
    local tmp
    tmp="$(mktemp)"
    cat > "$tmp"
    if [[ -f "$1" ]] && cmp -s "$tmp" "$1"; then
        rm -f "$tmp"
        return 1
    fi
    install -m 0644 "$tmp" "$1"
    rm -f "$tmp"
}

# The timer that looks ntfy.sh up every 10 minutes (an iPhone's wake-up calls,
# step 10): installed with the tool, running only while ALLOW_NTFY_OUT is
# "yes" in the settings. Never fatal.
install_ntfy_timer() {
    local want changed=0
    want="$(sed -n 's/^ALLOW_NTFY_OUT="\([a-z]*\)".*/\1/p' "$CONF_FILE" 2>/dev/null | tail -n 1)"
    install_unit "$NTFY_SERVICE_FILE" <<'NTFY_SERVICE_EOF' && changed=1
[Unit]
Description=NAS firewall: look up ntfy.sh for an iPhone's wake-up calls
After=nas-firewall.service network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nas-firewall ntfy-refresh
NTFY_SERVICE_EOF
    install_unit "$NTFY_TIMER_FILE" <<'NTFY_TIMER_EOF' && changed=1
[Unit]
Description=NAS firewall: look up ntfy.sh every 10 minutes (iPhone notifications)

[Timer]
OnBootSec=1min
OnUnitActiveSec=10min

[Install]
WantedBy=timers.target
NTFY_TIMER_EOF
    if (( changed )); then systemctl daemon-reload >/dev/null 2>&1 || true; fi
    if [[ "$want" == "yes" ]]; then
        if systemctl enable --now nas-firewall-ntfy.timer >/dev/null 2>&1; then
            log "ntfy.sh is looked up every 10 minutes (nas-firewall-ntfy.timer)."
        else
            warn "Could not start nas-firewall-ntfy.timer, which looks up the addresses of ntfy.sh every 10 minutes. Without it, an iPhone may one day no longer get its messages. This looks them up again: nas-firewall reload"
        fi
    else
        systemctl disable --now nas-firewall-ntfy.timer >/dev/null 2>&1 || true
    fi
    return 0
}

# ------------------------------- Preflight ------------------------------------
[[ "$EUID" -eq 0 ]] || die "Run this script as root."
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -r "${SCRIPT_DIR}/nas-lib.sh" ]] || die "nas-lib.sh is missing next to this script."
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-lib.sh"

if [[ "$MODE" == "--gui-tasks" ]]; then
    [[ -x "$NET_BIN" && -r "$CONF_FILE" ]] ||
        die "The firewall is not installed yet; run this script without options first."
    fw_conf_check "$CONF_FILE"
    # shellcheck disable=SC1090
    . "$CONF_FILE"
    add_gui_tasks "${INTERNET_DEFAULT_MINUTES:-60}"
    nas_apply_pending || true
    exit 0
elif [[ "$MODE" == "--update-tool" ]]; then
    # The rules again from the settings as they are (e.g. after step 10 changed
    # ALLOW_NTFY_OUT): no questions, no KEEP - the LAN rules stay the same.
    [[ -x "$FW_BIN" && -r "$CONF_FILE" ]] ||
        die "The firewall is not installed yet; run this script without options first."
    command -v nft >/dev/null 2>&1 || die "Required command not found: nft"
    install_fw_tool || die "The new ruleset failed validation (nft -c); the firewall was left as it was."
    if systemctl is-active --quiet nas-firewall.service; then
        "$FW_BIN" reload
    fi
    install_ntfy_timer
    log "nas-firewall renewed from ${CONF_FILE}."
    exit 0
elif [[ -n "$MODE" ]]; then
    die "Unknown option '$MODE' (only --gui-tasks or --update-tool)."
fi

[[ -t 0 ]] || die "Run this script interactively (it asks for confirmation)."

[[ -r "${SCRIPT_DIR}/nas-conf.sh" ]] || die "nas-conf.sh is missing next to this script."
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"
nas_task "Preparing the firewall"
nas_release_require   # @release: Debian and OMV release (release-<id>.conf)

for cmd in ip systemctl systemd-run awk python3 getent; do
    command -v "$cmd" >/dev/null 2>&1 ||
        die "The program \"${cmd}\" is missing. It comes with Debian and OpenMediaVault, so step 1 is not complete. Run it again: bash ${SCRIPT_DIR}/00-install-all.sh --rerun 01"
done

if ! command -v nft >/dev/null 2>&1; then
    nas_task "Installing the firewall program"
    # nas_apt_get: waits while another program uses the package system.
    DEBIAN_FRONTEND=noninteractive nas_apt_get install -y nftables || \
        die "The firewall program (nftables) could not be installed. Most often the Internet cannot be reached: check the network cable and the router, then try again."
fi
if systemctl is-enabled nftables.service >/dev/null 2>&1; then
    warn "Debian's own firewall service (nftables.service) is switched on. Whenever it restarts, it deletes ALL firewall rules, also this firewall's and Docker's. Switch it off with this command:
systemctl disable nftables.service"
fi

# ----------------------------- Existing settings ------------------------------
LAN_V4=""; ALLOW_NTP_OUT=""; INTERNET_DEFAULT_MINUTES=""
CONTAINER_TO_HOST=""; CONTAINER_TO_LAN=""; CONTAINER_DNS=""; ALLOW_IPV6=""; ALLOW_NTFY_OUT=""
if [[ -r "$CONF_FILE" ]]; then
    fw_conf_check "$CONF_FILE"
    # shellcheck disable=SC1090
    . "$CONF_FILE"
    log "Existing settings from ${CONF_FILE} are used as defaults."
fi
LAN_V4="${ENV_LAN_V4:-$LAN_V4}"   # (still empty: proposed below)
ALLOW_NTP_OUT="${ENV_ALLOW_NTP_OUT:-${ALLOW_NTP_OUT:-yes}}"
INTERNET_DEFAULT_MINUTES="${ENV_INTERNET_DEFAULT_MINUTES:-${INTERNET_DEFAULT_MINUTES:-60}}"
CONTAINER_TO_HOST="${ENV_CONTAINER_TO_HOST:-${CONTAINER_TO_HOST:-no}}"
CONTAINER_TO_LAN="${ENV_CONTAINER_TO_LAN:-${CONTAINER_TO_LAN:-no}}"
CONTAINER_DNS="${ENV_CONTAINER_DNS:-${CONTAINER_DNS:-yes}}"
ALLOW_IPV6="${ENV_ALLOW_IPV6:-${ALLOW_IPV6:-no}}"
ALLOW_NTFY_OUT="${ENV_ALLOW_NTFY_OUT:-${ALLOW_NTFY_OUT:-no}}"

# ------------------------------ LAN subnet ------------------------------------
# The proposal: the network from above, else the one of the NAS's own address. A
# wrong answer is explained and the question comes again (lan_problem).
mapfile -t HOST_IPS < <(ip -4 -o addr show scope global | awk '{split($4, a, "/"); print a[1]}')
(( ${#HOST_IPS[@]} > 0 )) ||
    die "This NAS has no IPv4 address, so the firewall cannot be set up. Check the network cable and the router, then try again."
OWN_IP="$(own_address)"
OWN_NET="$(home_network "$OWN_IP")"
OWN_IP="${OWN_IP%/*}"
log "IPv4 addresses of this NAS: $(nas_join ', ' "${HOST_IPS[@]}")"

nas_talk "Firewall: your home network"
echo "The firewall lets only the computers and phones of your home network"
if [[ -n "$LAN_V4" ]]; then
    echo "reach this NAS. The NAS has the address ${OWN_IP}. The network in"
    echo "the [brackets] is the one from your settings."
elif [[ -n "$OWN_NET" ]]; then
    LAN_V4="$OWN_NET"
    echo "reach this NAS. The NAS has the address ${OWN_IP}, so your home"
    echo "network is most likely the one in the [brackets]."
else
    LAN_V4="192.168.1.0/24"
    echo "reach this NAS. The NAS has the address ${OWN_IP}. If that is not"
    echo "in the network in the [brackets], type the right one: the router shows it."
fi
echo
if [[ -z "$(lan_problem "$LAN_V4")" ]]; then printf '%s\n\n' "Not sure? Press Enter."; fi
while true; do
    nas_ask answer "LAN subnet" "$LAN_V4"
    problem="$(lan_problem "$answer")"
    [[ -n "$problem" ]] || break
    nas_say "$problem"
    # (What was refused is not proposed again.)
    if [[ "$answer" == "$LAN_V4" && -n "$OWN_NET" ]]; then LAN_V4="$OWN_NET"; fi
done
nas_task "Preparing the firewall"
# Saved in the form that was tested: the check leaves blanks out, the firewall's tool splits the list at them.
LAN_V4="${answer// /}"; LAN_V4="${LAN_V4//,/, }"
[[ "$INTERNET_DEFAULT_MINUTES" =~ ^[0-9]+$ ]] || die "INTERNET_DEFAULT_MINUTES must be a number."
INTERNET_DEFAULT_MINUTES=$((10#$INTERNET_DEFAULT_MINUTES))   # 08 is 8, not an octal number
for v in "$CONTAINER_TO_HOST" "$CONTAINER_TO_LAN" "$CONTAINER_DNS" "$ALLOW_IPV6" "$ALLOW_NTFY_OUT"; do
    [[ "$v" == "yes" || "$v" == "no" ]] ||
        die "CONTAINER_TO_HOST, CONTAINER_TO_LAN, CONTAINER_DNS, ALLOW_IPV6 and ALLOW_NTFY_OUT must be yes or no."
done

# The address of the NAS in the LAN subnet (lan_problem has seen to it that there is one).
host_in_lan=""
for hip in "${HOST_IPS[@]}"; do
    if ip_in_lan "$hip"; then host_in_lan="$hip"; fi
done
log "NAS address in LAN: ${host_in_lan}"

# If this session comes in over SSH, it must not lose its connection.
client_ip="${SSH_CONNECTION:-}"; client_ip="${client_ip%% *}"
client_ip="${client_ip#::ffff:}"
if [[ "$client_ip" == *:* && "$ALLOW_IPV6" != "yes" ]]; then
    die "This SSH session comes in over IPv6 (${client_ip}), and IPv6 is about to be switched off. Connect to the NAS by its IPv4 address (${host_in_lan}) and run this step again."
fi

choose_ntp

# Without KEEP the firewall goes off again, at once and at the next start; 1 = it could
# not be removed (the timer below then tries it once more).
fw_take_back() {
    systemctl disable --now nas-firewall.service >/dev/null 2>&1 || true
    if nft list table inet nasfw >/dev/null 2>&1 ||
       [[ "$(systemctl is-enabled nas-firewall.service 2>/dev/null || true)" == "enabled" ]]; then return 1; fi
    systemctl stop nas-firewall-rollback.timer >/dev/null 2>&1 || true
}
FW_STAYS="The firewall should be off again, but it could not be removed completely. Before you try again, log in as root at the NAS's own screen and type: nas-firewall stop; systemctl disable nas-firewall"
# Ctrl+C before KEEP. Without this the firewall would go off minutes later, by the
# timer, and nobody would hear of it. (Only for Ctrl+C: when the NAS restarts or the
# window is gone, nobody reads a note, and the timer or the restart is enough.)
fw_interrupted() {
    trap '' INT
    if fw_take_back; then
        nas_note "The test of the firewall was interrupted, so it was removed again: the NAS runs WITHOUT it now, also after a restart. To switch it on:"$'\n'"  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 04" || true
    else nas_note "$FW_STAYS" || true; fi
    exit 130
}

# ------------------------------ Configuration ---------------------------------
nas_task "Switching on the firewall"
trap fw_interrupted INT
# Not at boot from here on, until KEEP: the settings written now are untested. A
# restart drops the timer below too; the NAS then comes up without the firewall,
# as after a timeout, also when an earlier run had enabled it.
FW_AT_BOOT="$(systemctl is-enabled nas-firewall.service 2>/dev/null || true)"
if [[ "$FW_AT_BOOT" == "enabled" ]]; then systemctl disable nas-firewall.service >/dev/null; fi
install -d -m 0755 "$CONF_DIR"
CONF_BACKUP=""
if [[ -f "$CONF_FILE" ]]; then
    CONF_BACKUP="${CONF_FILE}.bak.$(date '+%Y%m%d-%H%M%S')"
    cp -a "$CONF_FILE" "$CONF_BACKUP"
fi
cat > "$CONF_FILE" <<CONF_EOF
# NAS firewall settings (written by 04-setup-firewall.sh).
# After editing run:  nas-firewall reload

# Only these IPv4 networks may reach the NAS. Several networks may be given,
# comma-separated, e.g. "192.168.1.0/24, 10.8.0.0/24" (for a VPN later).
LAN_V4="${LAN_V4}"

# Outbound NTP (UDP 123) while Internet access is blocked:
#   "no"                 none - use a time server inside the LAN (e.g. the router)
#   "192.0.2.1, 192.0.2.2"  only these servers (IPv4 addresses)
#   "yes"                any host (convenient, but an always-open door)
ALLOW_NTP_OUT="${ALLOW_NTP_OUT}"

# Default duration for 'nas-internet on' without an argument (0 = until off).
INTERNET_DEFAULT_MINUTES="${INTERNET_DEFAULT_MINUTES}"

# Containers. "no" = a container cannot open connections to the NAS itself
# (SSH, web UI, SMB ...) / to other devices in the LAN. Answers to LAN computers
# that use a published container port always work. CONTAINER_DNS="yes" still
# lets containers ask a DNS server on the NAS or in the LAN.
CONTAINER_TO_HOST="${CONTAINER_TO_HOST}"
CONTAINER_TO_LAN="${CONTAINER_TO_LAN}"
CONTAINER_DNS="${CONTAINER_DNS}"

# IPv6. "no" = not used: the firewall drops it, and step 04 also switches it off
# in the kernel (/etc/sysctl.d/90-nas-disable-ipv6.conf). "yes" = link-local
# IPv6 from the same network segment is accepted. After changing this, run
# 04-setup-firewall.sh again (not only 'nas-firewall reload'): it sets both sides.
ALLOW_IPV6="${ALLOW_IPV6}"

# Phone notifications (step 10) to an iPhone: "yes" lets the ntfy server - and
# only that program - reach ntfy.sh (HTTPS, only ntfy.sh's addresses, looked up
# every 10 minutes) for Apple's wake-up calls. Android needs nothing from
# outside: "no". Step 10 sets this.
ALLOW_NTFY_OUT="${ALLOW_NTFY_OUT}"
CONF_EOF
chmod 0644 "$CONF_FILE"

# ----------------------------- nas-firewall tool ------------------------------
# Validate the generated ruleset before installing or loading anything. On a
# failure the previous tool and settings stay exactly as they were.
if ! install_fw_tool; then
    if [[ -n "$CONF_BACKUP" ]]; then cp -a "$CONF_BACKUP" "$CONF_FILE"; else rm -f "$CONF_FILE"; fi
    if [[ "$FW_AT_BOOT" == "enabled" ]]; then systemctl enable nas-firewall.service >/dev/null || true; fi
    die "The new rules of the firewall did not pass their test (nft -c); two networks that overlap can be the reason. Nothing was changed."
fi

cat > "$NET_BIN" <<'NET_EOF'
#!/usr/bin/env bash
# nas-internet on [MINUTES] | off | status   (wrapper around nas-firewall)
exec /usr/local/sbin/nas-firewall internet "$@"
NET_EOF
chmod 0755 "$NET_BIN"

# ------------------------------ systemd unit ----------------------------------
cat > "$UNIT_FILE" <<'UNIT_EOF'
[Unit]
Description=NAS LAN-only firewall (nftables table inet nasfw)
DefaultDependencies=no
Wants=network-pre.target
Before=network-pre.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/nas-firewall start
ExecReload=/usr/local/sbin/nas-firewall reload
ExecStop=/usr/local/sbin/nas-firewall stop

[Install]
WantedBy=sysinit.target
UNIT_EOF

# --------------------------- Activate with rollback ---------------------------
systemctl daemon-reload

systemctl stop nas-firewall-rollback.timer >/dev/null 2>&1 || true
systemctl reset-failed nas-firewall-rollback.timer nas-firewall-rollback.service >/dev/null 2>&1 || true
KEEP_UNTIL=$(( $(uptime_s) + ROLLBACK_SECONDS - 10 ))   # the question ends before the timer does
systemd-run --quiet --unit=nas-firewall-rollback --on-active="${ROLLBACK_SECONDS}s" \
    --timer-property=AccuracySec=1s \
    /bin/systemctl disable --now nas-firewall.service ||
    die "The firewall was not switched on: the timer that switches it off again, should it lock you out, could not be set."

systemctl restart nas-firewall.service || {
    journalctl -u nas-firewall.service -n 5 --no-pager || true   # (the reason is only there)
    die "The firewall could not be switched on. The NAS works, but it runs WITHOUT a firewall now."
}
log "Firewall is ACTIVE. Automatic rollback in ${ROLLBACK_SECONDS} seconds unless confirmed."

keep_clock="$(date -d "@$(( $(date +%s) + KEEP_UNTIL - $(uptime_s) ))" '+%H:%M')"
nas_talk "The firewall is on: test it now"
cat <<CONFIRM_EOF
The firewall is on now, for a test: it lets in only addresses from
${LAN_V4}.
Check that you still get in, and $(nas_hl "leave this window open"):

  1. On your computer, open a new window now and log in to the NAS
     again (as root, at ${host_in_lan}). If it asks something there,
     answer n. You were let in: the first test has worked.
  2. Open http://${host_in_lan}/ (or https://) in your browser.
     You see the login page: the second test has worked. That is
     enough, you need not log in there.

If both work, $(nas_hl "type KEEP in capital letters") and press Enter. You have
$((ROLLBACK_SECONDS / 60)) minutes, until ${keep_clock}. Anything else, or no answer by then, removes
the firewall again, so that you cannot lock yourself out.

CONFIRM_EOF
# An empty line (an Enter pressed on the way here) decides nothing: the question
# comes again, for the time that is left. No answer in time: answer stays empty.
answer=""
while left=$(( KEEP_UNTIL - $(uptime_s) )); (( left > 0 )); do
    IFS=$' \t\n' read -r -t "$left" -p "[?] Type KEEP to keep the firewall: " answer || break
    [[ -z "$answer" ]] || break
    nas_say "    Nothing was typed. You have until ${keep_clock}."
done
NAS_UNREAD=""
echo
if [[ "$answer" == "KEEP" ]]; then
    trap '' INT   # (the timer must not be left behind)
    nas_task "Keeping the firewall switched on"
    # (Enabled first: if that fails, the timer still removes the firewall.)
    systemctl enable nas-firewall.service >/dev/null ||
        die "The firewall could not be set to start with the NAS, so it removes itself again within $((ROLLBACK_SECONDS / 60)) minutes. The NAS then runs WITHOUT it."
    systemctl stop nas-firewall-rollback.timer >/dev/null 2>&1 || true
    trap - INT
    log "Firewall confirmed and enabled at boot."
else
    nas_task "Removing the firewall again"
    fw_take_back || die "$FW_STAYS"
    why="There was no KEEP in time."
    [[ -z "$answer" ]] || why="Something else than KEEP was typed (capital letters count)."
    nas_talk "The firewall is off again" nas_hl
    warn "The firewall was removed again: the NAS runs WITHOUT it now."
    cat <<DECLINED_EOF

${why}
Nothing is broken, and nobody is locked out.

Could the new window not log in? Then the home network that you gave was
perhaps not the right one. To switch the firewall on, do this step again.
DECLINED_EOF
    exit 3   # 3 = declined
fi

apply_ipv6_policy
install_ntfy_timer

nas_task "Adding the Internet switch"
add_gui_tasks "$INTERNET_DEFAULT_MINUTES"
nas_apply_pending || true

echo
"$FW_BIN" status
open_for="for ${INTERNET_DEFAULT_MINUTES} minutes"
(( INTERNET_DEFAULT_MINUTES > 0 )) || open_for="until you close it"
if [[ -n "$NAS_SCREEN" && -z "$NAS_SCREEN_ALONE" ]]; then
    # (In an installation the closing text is only in the log.)
    nas_note <<NOTE_EOF
From now on the NAS and its apps cannot reach the Internet, also after every restart. That is on purpose, to protect your files.
Before you install a plugin or an app in the web page, open the Internet ${open_for}. Type:  nas internet on
Or in the web page: System > Scheduled Tasks > "NAS firewall: Internet ON ..." > Run. (nas update opens it by itself.)
Please leave the page Network > Firewall there empty: this firewall takes its place.
NOTE_EOF
fi
nas_talk end
cat <<FINAL_EOF
$(nas_ok "[OK] Step 04 completed.") The NAS lets in only addresses from
     ${LAN_V4}.
The NAS and its apps do not reach the Internet, also after every restart.

  nas internet on      open it ${open_for}: before OMV updates, plugin
                       installs, new or updated Docker images
  nas internet on 120  ... for 120 minutes; with 0 until you close it
  nas internet off     block it again
  nas internet         is it open?  (nas-firewall status: all details)
  In the web page: System > Scheduled Tasks > "NAS firewall ..." > Run

Leave OMV's own Network > Firewall page empty: this firewall replaces it.
$( [[ "$ALLOW_IPV6" == "yes" ]] && echo "IPv6: link-local only." || echo "IPv6 is switched off: reach the NAS by its IPv4 address or name." )
Apps cannot reach the NAS itself or other devices in the LAN (only DNS).
To change that (CONTAINER_TO_HOST, CONTAINER_TO_LAN) or the LAN subnet:
edit ${CONF_FILE}, then: nas-firewall reload
In an emergency, at the NAS's own screen and keyboard: nas-firewall stop
(it removes the rules; back on: systemctl restart nas-firewall)
FINAL_EOF
