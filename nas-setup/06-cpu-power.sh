#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Step 06: Responsive, power-saving CPU frequency policy. (2026-12_14)
# Run as root on Debian 13 / OMV 8. Safe to repeat; needs no Internet access.
#
# The governor chosen in OMV's web page counts, at every start (System > Power
# Management > Settings > "CPU frequency scaling"). With "Disabled" there, OMV
# sets none, and the policy of this step applies:
#
# Goal: low clock and deep idle states when the NAS is idle, full speed
# (including turbo) as soon as there is load.
#
#   intel_pstate / amd-pstate-epp (active mode, modern CPUs):
#       governor 'powersave'. With these drivers that is NOT "always slow":
#       the CPU itself picks the frequency within milliseconds. The bias is set
#       with the energy-performance preference (EPP) 'balance_performance'.
#   other drivers (acpi-cpufreq, intel_cpufreq, amd-pstate passive, ...):
#       governor 'schedutil' (the scheduler sets the frequency directly from
#       the current load), else 'ondemand'.
#   In both cases the full hardware range (min..max) is allowed.
#   Idle "sleep" (C-states) is handled by the kernel automatically; this step
#   only reports which idle states the CPU offers.
#
# Installs /usr/local/sbin/nas-cpu-power (apply | status) and
# nas-cpu-power.service, which runs 'apply' at every boot, after OMV's own CPU
# service (cpupower.service) where that one runs.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------
set -Eeuo pipefail
IFS=$'\n\t'

BIN=/usr/local/sbin/nas-cpu-power
UNIT=/etc/systemd/system/nas-cpu-power.service

# Stop with an error message.
die() { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -r "${SCRIPT_DIR}/nas-conf.sh" ]] || die "nas-conf.sh is missing next to this script."
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"   # (what is on the screen: nas_task, nas_talk, nas_note)

[[ -n "$NAS_SCREEN" ]] || printf '%s\n' \
  '=================================================================' \
  ' Step 6: CPU power policy (idle low, fast under load)            ' \
  '================================================================='

nas_task "Setting up power saving"
[[ "$EUID" -eq 0 ]] || die "Run this script as root."
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

cat > "$BIN" <<'BIN_EOF' || die "${BIN} could not be written. Is the disk full? This shows it: df -h /"
#!/usr/bin/env bash
# nas-cpu-power apply | status   (installed by 06-cpu-power.sh)
# EPP_PREF may be overridden: power | balance_power | balance_performance | performance
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
set -uo pipefail
CPUFREQ="${CPUFREQ_DIR:-/sys/devices/system/cpu/cpufreq}"
EPP_PREF="${EPP_PREF:-balance_performance}"

mapfile -t POLICIES < <(compgen -G "${CPUFREQ}/policy*" | sort -V)

# Print a setting of the CPU frequency driver ("?" if it cannot be read), and
# a frequency setting (in kHz) as MHz.
rd() { cat "$1" 2>/dev/null || echo "?"; }
mhz() {
    local v
    v="$(rd "$1")"
    [[ "$v" =~ ^[0-9]+$ ]] && echo "$(( v / 1000 )) MHz" || echo "?"
}

# The governor that OMV's web page shows (System > Power Management > Settings >
# "CPU frequency scaling"); nothing for "Disabled" there.
omv_governor() {
    omv-confdbadm read conf.system.powermngmnt 2>/dev/null |
        sed -n 's/.*"cpufreqgovernor": *"\([^"]*\)".*/\1/p'
}

choose_governor() {   # prints the policy's own governor for this driver, or nothing
    local driver avail
    driver="$(rd "${POLICIES[0]}/scaling_driver")"
    avail=" $(rd "${POLICIES[0]}/scaling_available_governors") "
    case "$driver" in
        intel_pstate|amd-pstate-epp) [[ "$avail" == *" powersave "* ]] && echo powersave ;;
        *)  if   [[ "$avail" == *" schedutil "* ]]; then echo schedutil
            elif [[ "$avail" == *" ondemand "*  ]]; then echo ondemand
            fi ;;
    esac
}

# nas-cpu-power apply: set the governor (and the energy preference) on every CPU.
# OMV's choice counts. The policy's own governor is for "Disabled" there, and for
# a CPU that does not have the chosen one.
apply() {
    local omv gov p errors=0
    if (( ${#POLICIES[@]} == 0 )); then
        echo "No CPU frequency scaling available (virtual machine, or disabled in the BIOS). Nothing to do."
        return 0
    fi
    omv="$(omv_governor)"
    gov="$(choose_governor)"
    for p in "${POLICIES[@]}"; do
        if [[ -z "$omv" ]] || ! echo "$omv" 2>/dev/null > "$p/scaling_governor"; then
            # Allow the full hardware range: lowest clock when idle, maximum under load.
            rd "$p/cpuinfo_min_freq" 2>/dev/null > "$p/scaling_min_freq" || true
            rd "$p/cpuinfo_max_freq" 2>/dev/null > "$p/scaling_max_freq" || true
            if [[ -n "$gov" ]]; then
                echo "$gov" 2>/dev/null > "$p/scaling_governor" || errors=$((errors + 1))
            fi
        elif [[ "$omv" != "$gov" ]]; then
            continue   # (the energy preference goes with the policy's own governor)
        fi
        if [[ -w "$p/energy_performance_preference" ]] && \
           grep -qw -- "$EPP_PREF" "$p/energy_performance_available_preferences" 2>/dev/null; then
            echo "$EPP_PREF" 2>/dev/null > "$p/energy_performance_preference" || errors=$((errors + 1))
        fi
    done
    local epp="n/a"
    [[ -r "${POLICIES[0]}/energy_performance_preference" ]] &&
        epp="$(rd "${POLICIES[0]}/energy_performance_preference")"
    echo "Applied: driver $(rd "${POLICIES[0]}/scaling_driver"), governor $(rd "${POLICIES[0]}/scaling_governor") (OMV's list: ${omv:-Disabled}), EPP ${epp}."
    (( errors == 0 )) || { echo "WARNING: ${errors} setting(s) could not be written." >&2; return 1; }
}

# nas-cpu-power status: driver, governor, frequencies and energy preference.
status() {
    local p0 omv boost states
    if (( ${#POLICIES[@]} == 0 )); then
        echo "CPU frequency scaling: not available (VM or BIOS)."
        return 0
    fi
    p0="${POLICIES[0]}"
    echo "Driver:      $(rd "$p0/scaling_driver")"
    echo "Governor:    $(cat "${POLICIES[@]/%//scaling_governor}" 2>/dev/null | sort | uniq -c | awk '{printf "%s (%s policies) ", $2, $1}')"
    omv="$(omv_governor)"
    echo "OMV's list:  ${omv:-Disabled, so the policy of step 06 applies}"
    [[ -r "$p0/energy_performance_preference" ]] && echo "EPP:         $(rd "$p0/energy_performance_preference")"
    echo "Range:       $(mhz "$p0/scaling_min_freq") - $(mhz "$p0/scaling_max_freq")   (hardware $(mhz "$p0/cpuinfo_min_freq") - $(mhz "$p0/cpuinfo_max_freq"))"
    if [[ -r "${CPUFREQ}/boost" ]]; then
        boost="$([[ "$(rd "${CPUFREQ}/boost")" == 1 ]] && echo on || echo off)"
    elif [[ -r /sys/devices/system/cpu/intel_pstate/no_turbo ]]; then
        boost="$([[ "$(rd /sys/devices/system/cpu/intel_pstate/no_turbo)" == 0 ]] && echo on || echo off)"
    fi
    echo "Turbo/boost: ${boost:-unknown}"
    echo "Now:         $(cat "${POLICIES[@]/%//scaling_cur_freq}" 2>/dev/null | awk '{ printf "%d ", $1 / 1000 }')MHz"
    states="$(cat /sys/devices/system/cpu/cpu0/cpuidle/state*/name 2>/dev/null | tr '\n' ' ')"
    echo "Idle states: ${states:-none reported }(deeper = more power saved while idle)"
}

case "${1:-status}" in
    apply)  apply ;;
    status) status ;;
    *) echo "usage: nas-cpu-power apply | status" >&2; exit 2 ;;
esac
BIN_EOF
chmod 0755 "$BIN"

# After OMV's own CPU service: cpupower.service sets at every start what was
# last applied in OMV. This unit comes last and goes by what OMV's page shows.
# (Seen on a real AMD processor with the driver amd-pstate-epp: OMV chose powersave
# by itself, and it is in force after a restart. For other drivers this is read in the
# source of OMV 8 and of its installer 3.2.3; a VM has no CPU frequencies.)
cat > "$UNIT" <<'UNIT_EOF' || die "${UNIT} could not be written. Is the disk full? This shows it: df -h /"
[Unit]
Description=NAS CPU power policy (low when idle, fast under load)
After=systemd-modules-load.service cpupower.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/nas-cpu-power apply

[Install]
WantedBy=multi-user.target
UNIT_EOF

# A processor that refuses a setting is no reason to stop the setup: the NAS works
# without it, and the unit tries again at every start.
systemctl daemon-reload
systemctl enable nas-cpu-power.service >/dev/null
RESULT="The processor is set up at every start: as chosen
in the web page of the NAS (System > Power Management > Settings) or, with
\"Disabled\" there, to run slowly while there is nothing to do and at full
speed under load."
systemctl restart nas-cpu-power.service || {
    journalctl -u nas-cpu-power -n 5 -o cat --no-pager || true   # (the reason is only there)
    RESULT="The power saving does not work completely."
    nas_note "The power saving does not work completely: the processor did not accept a setting. The NAS works without it and only uses a little more power. It tries again at every start. The reason: journalctl -u nas-cpu-power"
}

nas_talk end
echo
"$BIN" status
cat <<FINAL_EOF

$(nas_ok "[OK] Step 06 completed.") ${RESULT}
This shows it:  nas-cpu-power status
FINAL_EOF
