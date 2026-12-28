#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Step 08: Admin access - web UI password, HTTPS, SSH keys. (2026-12_11)
# Run as root on Debian 13 / OMV 8. Safe to repeat; needs no Internet access.
# Every part asks first, and every part that OMV refuses prints the exact place
# in the web UI where it can be done by hand instead.
#
#   1. Web UI administrator ('admin'): if its password is still OMV's default
#      (openmediavault), a new one must be set. The password is passed to
#      chpasswd on stdin; it never appears on a command line.
#   2. HTTPS: creates a self-signed certificate in OMV, enables SSL/TLS for the
#      web UI and redirects http:// to https://, so the admin password no
#      longer crosses the LAN in clear text. The web UI is tested afterwards;
#      if it does not answer on https, the previous settings are restored.
#   3. SSH: after step 05 root is the only admin account. Offers to switch SSH
#      to key-only login (passwords refused). Needs a public key for root; you
#      must confirm with KEEP from a NEW session, otherwise it is undone, also
#      when the NAS restarts first. If OMV cannot apply the change, the step
#      takes it back and says so. If OMV cannot apply the undo, the step says
#      so, and a timer tries again.
#
#   bash 08-harden-admin-access.sh
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------
set -Eeuo pipefail
IFS=$'\n\t'

ADMIN_USER="${ADMIN_USER:-admin}"
DEFAULT_ADMIN_PW="openmediavault"
ROOT_KEYS=/root/.ssh/authorized_keys

# Messages: progress, a problem that does not stop the step, stop with an error.
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for f in nas-lib.sh nas-conf.sh; do
    [[ -r "${SCRIPT_DIR}/${f}" ]] || die "${f} is missing next to this script."
done
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-lib.sh"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/nas-conf.sh"   # (what is on the screen: nas_task, nas_talk, nas_note)

[[ -n "$NAS_SCREEN" ]] || printf '%s\n' \
  '=================================================================' \
  ' Step 8: Admin access (web UI password, HTTPS, SSH keys)         ' \
  '================================================================='

nas_task "Checking the admin access"
[[ "$EUID" -eq 0 ]] || die "Run this script as root."
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
[[ -t 0 ]] || die "Run this script interactively (it asks questions)."
for cmd in omv-rpc python3 getent chpasswd curl; do
    command -v "$cmd" >/dev/null 2>&1 ||
        die "The program ${cmd} is missing. It comes with Debian and OpenMediaVault, so step 01 is not complete. Run it again:
  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 01"
done

HOST_IP="$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR == 1 { split($4, a, "/"); print a[1] }')"
HOST_IP="${HOST_IP:-<server-ip>}"
HOST_NAME="$(hostname 2>/dev/null || echo nas)"

ask_yes() {   # ask_yes "question" default(y|n) -> 0 for yes
    local ans=""
    nas_talk
    IFS=$' \t\n' read -r -p "[?] $1 " ans || true
    NAS_UNREAD=""
    ans="${ans:-$2}"
    [[ "$ans" =~ ^[Yy] ]]
}
# page TITLE: a new page (without the progress screen a heading). The first one after a
# new password confirms it: the page on which it was typed is gone by then.
PW_DONE=""
page() {
    nas_head "$1"
    if [[ -n "$NAS_SCREEN" && -n "$PW_DONE" ]]; then printf '%s\n\n' "$PW_DONE"; fi
    PW_DONE=""
}

# ============================ 1. Web UI password ==============================
PW_STATE="unchanged"
admin_pw_state() {   # prints: default | changed | unknown
    local hash
    hash="$(getent shadow "$ADMIN_USER" 2>/dev/null | cut -d: -f2 || true)"
    if [[ -z "$hash" || "$hash" == "!"* || "$hash" == "*"* ]] || ! command -v perl >/dev/null 2>&1; then
        echo unknown
        return 0
    fi
    # crypt() with the stored hash as salt re-creates the hash if the password matches.
    printf '%s\n%s\n' "$hash" "$DEFAULT_ADMIN_PW" | perl -e '
        my $h = <STDIN>; chomp $h; my $p = <STDIN>; chomp $p;
        my $c = crypt($p, $h);
        print((defined $c && $c eq $h) ? "default" : "changed");' 2>/dev/null || echo unknown
}

# A new password for the web UI's "admin" (asked twice, hidden).
set_admin_password() {
    local p1 p2
    nas_talk
    cat <<EOF

Use at least 10 characters. Nothing shows while you type. Write it down,
on paper or in your password manager.

EOF
    while true; do
        IFS= read -r -s -p "[?] New password for the web UI user '${ADMIN_USER}': " p1 ||
            die "No password was typed, so nothing was changed."
        echo
        IFS= read -r -s -p "[?] Repeat it: " p2 || die "The password was not repeated, so nothing was changed."
        echo
        if [[ "$p1" != "$p2" ]]; then
            echo "    The passwords differ; try again."
            continue
        fi
        if (( ${#p1} < 10 )); then
            echo "    Use at least 10 characters; try again."
            continue
        fi
        if [[ "$p1" == "$DEFAULT_ADMIN_PW" ]]; then
            echo "    That is OMV's default password; choose another."
            continue
        fi
        break
    done
    NAS_UNREAD=""
    nas_task "Saving the new password"
    printf '%s:%s\n' "$ADMIN_USER" "$p1" | chpasswd ||
        die "The new password of '${ADMIN_USER}' could not be saved, so the old one stays. Is the disk full? This shows it: df -h /"
    p1=""; p2=""
    PW_STATE="changed now"
    PW_DONE="Done: '${ADMIN_USER}' has the new password."
    log "The web UI password of '${ADMIN_USER}' was changed."
}

if ! getent passwd "$ADMIN_USER" >/dev/null 2>&1; then
    nas_note <<EOF
This NAS has no account '${ADMIN_USER}', so the password of its web page was
NOT checked: it may still be the one that every new OpenMediaVault
has. Set a new one, as root, with:  omv-firstaid
(choose there the password of the web page's administrator)
EOF
    PW_STATE="not checked (no '${ADMIN_USER}' account)"
else
    case "$(admin_pw_state)" in
        default)
            page "Admin access: the password of the web page"
            cat <<EOF
The NAS has a web page for its settings; you open it in the browser of
your PC. Its user is '${ADMIN_USER}', who still has the password that every new
OpenMediaVault has: anyone in your network who knows it can take over
the NAS. Choose a new one now.
EOF
            set_admin_password ;;
        changed)
            page "Admin access: the password of the web page"
            cat <<EOF
The password of '${ADMIN_USER}', for the web page of the NAS, was changed
before: it is not the one that every new OpenMediaVault has.

EOF
            PW_STATE="not the default"
            if ask_yes "Change it anyway? [y/N]" n; then set_admin_password; fi ;;
        *)
            page "Admin access: the password of the web page"
            cat <<EOF
The web page of the NAS has the user '${ADMIN_USER}'. The setup cannot tell
whether that user still has the password that every new OpenMediaVault
has: with that one, anyone in your network who knows it could take over
the NAS.

EOF
            if ask_yes "Could not check the web UI password. Set a new one now? [Y/n]" y; then
                set_admin_password
            else
                PW_STATE="not checked"
            fi ;;
    esac
fi

# ================================= 2. HTTPS ===================================
HTTPS_STATE="unchanged"
# Keep only the settings fields OMV's web UI RPC accepts.
webgui_fit() { rpc_fit_any rpc.webgui.setsettings rpc.webgui.set; }
# The IDs of the SSL certificates OMV knows.
cert_uuids() {
    nas_rpc CertificateMgmt getList '{"start":0,"limit":null,"sortfield":null,"sortdir":null}' 2>/dev/null |
        pj uuids 2>/dev/null || true
}
https_answers() {   # https_answers PORT -> 0 if the web UI answers on https
    local code i
    for i in 1 2 3 4 5 6; do
        code="$(curl -ks -o /dev/null -m 5 -w '%{http_code}' "https://127.0.0.1:${1}/" 2>/dev/null || true)"
        [[ "$code" == "200" ]] && return 0
        sleep 2
    done
    return 1
}
# How to switch on HTTPS by hand, if the automatic way is refused.
https_manual() {   # https_manual "what happened"
    nas_note <<MANUAL_EOF
$1
By hand, in the web page:
  1. System > Certificates > SSL > Create: a self-signed certificate.
  2. System > Workbench: enable SSL/TLS, select the certificate, and
     enable "Force SSL/TLS".
  3. Save, then apply the change (the yellow banner).
MANUAL_EOF
}

# HTTPS for the web UI: a self-signed certificate, SSL on, http redirected;
# undone if the web UI does not answer on https afterwards.
enable_https() {
    local cur before after uuid="" known payload new sslport url c u
    cur="$(nas_rpc WebGui getSettings 2>/dev/null)" || return 1
    pj has enablessl sslcertificateref forcesslonly sslport <<<"$cur" || return 1
    sslport="$(pj get sslport <<<"$cur")"
    url="https://${HOST_IP}:${sslport}/"
    [[ "$sslport" != "443" ]] || url="https://${HOST_IP}/"   # (the usual port: a browser needs no number)
    if [[ "$(pj get enablessl <<<"$cur")" == "true" ]]; then
        if [[ "$(pj get forcesslonly <<<"$cur")" == "true" ]]; then
            log "HTTPS is already enabled and enforced."
            HTTPS_STATE="already enabled (${url})"
            return 0
        fi
        page "Admin access: an encrypted web page"
        cat <<EOF
The web page of the NAS opens with https:// (encrypted), but also still
with http://. What you type there with http://, also the password of
'${ADMIN_USER}', can be read by others in your network on its way.

EOF
        if ask_yes "Redirect http:// to https:// (Force SSL/TLS)? [Y/n]" y; then
            nas_task "Switching the web page to https"
            new="$(pj set j:forcesslonly true <<<"$cur" | webgui_fit)" || return 1
            nas_rpc WebGui setSettings "$new" >/dev/null 2>&1 || return 1
            nas_apply_pending || true
            HTTPS_STATE="enforced now (${url})"
        else
            HTTPS_STATE="enabled, not enforced"
        fi
        return 0
    fi

    page "Admin access: an encrypted web page"
    cat <<EOF
The web page of the NAS still opens with http://. What you type there,
also the password of '${ADMIN_USER}', can be read by others in your network on
its way. With https:// it is encrypted.

Good to know: the NAS makes the certificate for that itself, so your
browser does not know it and warns you at the first visit ("not
private", "not secure"). That is expected here: choose "Advanced", then
go on to the page.

EOF
    if ! ask_yes "Enable https with a self-signed certificate and redirect http to it? [Y/n]" y; then
        HTTPS_STATE="declined (still http)"
        return 0
    fi

    nas_task "Creating a certificate for the web page"
    before="$(cert_uuids)"
    # Some OMV versions insist on a two-letter country; try without, then with a neutral one.
    for c in "" "XX"; do
        known="$(pj obj j:size 4096 j:days 3650 s:c "$c" s:st "" s:l "" s:o "NAS" s:ou "" s:cn "$HOST_NAME" s:email "")" || return 1
        payload="$(rpc_build rpc.certificatemgmt.create <<<"$known")" || return 1
        if nas_rpc CertificateMgmt create "$payload" >/dev/null 2>&1; then break; fi
        payload=""
    done
    [[ -n "$payload" ]] || return 1
    after="$(cert_uuids)"
    for u in $after; do
        if [[ $'\n'"$before"$'\n' != *$'\n'"$u"$'\n'* ]]; then uuid="$u"; fi
    done
    [[ -n "$uuid" ]] || return 1
    log "Self-signed certificate created for '${HOST_NAME}' (valid about 10 years)."

    nas_task "Switching the web page to https"
    new="$(pj set j:enablessl true j:forcesslonly true s:sslcertificateref "$uuid" <<<"$cur" | webgui_fit)" || return 1
    nas_rpc WebGui setSettings "$new" >/dev/null 2>&1 || return 1
    nas_apply_pending || true

    if https_answers "$sslport"; then
        HTTPS_STATE="enabled now (${url})"
        log "The web UI answers on ${url} (http is redirected)."
        nas_note <<EOF
The web page of the NAS is encrypted from now on. Its address:
  ${url}
At the first visit your browser warns you ("not private", "not
secure"). That is expected, because the NAS has made its certificate
itself: choose "Advanced", then go on to the page.
EOF
        return 0
    fi
    log "The web UI does not answer on https; restoring the previous settings."
    nas_rpc WebGui setSettings "$(webgui_fit <<<"$cur")" >/dev/null 2>&1 || true
    nas_apply_pending || true
    HTTPS_STATE="FAILED and reverted (still http)"
    return 2
}

rc=0
enable_https || rc=$?
if (( rc == 1 )); then
    https_manual "OpenMediaVault did not accept the change to https://. The web page of
the NAS stays as it was: with http://, what you type there is not
encrypted."
    HTTPS_STATE="not done (manual steps printed)"
elif (( rc == 2 )); then
    https_manual "The web page of the NAS did not open with https://, so it was
switched back to http:// (not encrypted)."
fi

# ================================== 3. SSH ====================================
SSH_STATE="unchanged"
SSH_ORIG=""
SSH_PENDING=0
SSH_RESTORED=1   # 0: ssh_revert could not put the previous settings back
# Keep only the settings fields OMV's SSH RPC accepts.
ssh_fit() { rpc_fit_any rpc.ssh.set rpc.ssh.setsettings; }
# The undo does not depend on this script: before SSH changes, a systemd timer
# is armed that restores the previous settings by itself (a dropped SSH
# session, Ctrl-C or a killed script cannot leave key-only login behind). It
# fires after 10 minutes: it starts before OMV applies the change, and the
# question after that waits up to 5 minutes. KEEP, or this script's own
# restore, disarms it. A restart drops the timer; then cron runs the same
# script at the next start.
SSH_ROLLBACK_UNIT=nas-ssh-rollback
SSH_ROLLBACK_SCRIPT=/var/lib/nas-setup/ssh-rollback.sh
SSH_ROLLBACK_CRON=/etc/cron.d/nas-ssh-rollback
arm_ssh_rollback() {   # arm_ssh_rollback SECONDS SETTINGS-TO-RESTORE (as SSH set takes them)
    install -d -m 0700 "${SSH_ROLLBACK_SCRIPT%/*}"
    (umask 077; cat > "$SSH_ROLLBACK_SCRIPT" <<ROLLBACK_EOF &&
#!/bin/bash
# Written by 08-harden-admin-access.sh: restores the SSH settings from before
# key-only login, which was not confirmed with KEEP. Started by a timer, or by
# cron if the NAS restarted first.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# At its end, restored or not: no later start may undo what was set since.
remove_undo() { rm -f "\$0" ${SSH_ROLLBACK_CRON}; }
# After a restart: wait until the start is finished (OMV applies a setting of its
# own then, and refuses others beside it) and until OMV answers.
timeout 120 systemctl is-system-running --wait >/dev/null 2>&1
for _ in {1..20}; do omv-rpc -u admin SSH get >/dev/null 2>&1 && break; sleep 3; done
if ! omv-rpc -u admin SSH set $(printf '%q' "$2") >/dev/null; then
    logger -t nas-setup "SSH key-only login was not confirmed with KEEP, but OMV did not take the previous SSH settings: SSH may still refuse passwords. In the web UI: Services > SSH, switch on 'Password authentication', Save and apply."
    remove_undo
    exit 1
fi
mods="\$(tr -d ' \t\n' < /var/lib/openmediavault/dirtymodules.json 2>/dev/null)"
[[ "\$mods" == \[*\] && "\$mods" != "[]" ]] || mods='["ssh"]'
if omv-rpc -u admin Config applyChanges "{\"modules\":\${mods},\"force\":false}" >/dev/null 2>&1 ||
   omv-salt deploy run ssh >/dev/null 2>&1; then
    logger -t nas-setup "SSH key-only login was not confirmed with KEEP: the previous SSH settings are restored."
    remove_undo
else
    logger -t nas-setup "SSH key-only login was not confirmed with KEEP, but OMV could not apply the previous SSH settings: SSH may still refuse passwords. Apply the pending changes in the web UI, or run: omv-salt deploy run ssh"
    remove_undo
    exit 1
fi
ROLLBACK_EOF
    printf '@reboot root /bin/bash %s\n' "$SSH_ROLLBACK_SCRIPT" > "$SSH_ROLLBACK_CRON"
    ) && sync -f "$SSH_ROLLBACK_SCRIPT" "$SSH_ROLLBACK_CRON" || return 1   # on the disk, for a power cut
    systemctl stop "${SSH_ROLLBACK_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl reset-failed "${SSH_ROLLBACK_UNIT}.timer" "${SSH_ROLLBACK_UNIT}.service" >/dev/null 2>&1 || true
    systemd-run --quiet --unit="$SSH_ROLLBACK_UNIT" --on-active="${1}s" \
        --timer-property=AccuracySec=1s /bin/bash "$SSH_ROLLBACK_SCRIPT"
}
# After KEEP, or this script's own restore: delete the script and cron's line, on
# the disk too (a power cut must not bring them back), then stop that timer.
disarm_ssh_rollback() {
    rm -f "$SSH_ROLLBACK_SCRIPT" "$SSH_ROLLBACK_CRON"
    sync -f "${SSH_ROLLBACK_SCRIPT%/*}" "${SSH_ROLLBACK_CRON%/*}" 2>/dev/null || true
    systemctl stop "${SSH_ROLLBACK_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl reset-failed "${SSH_ROLLBACK_UNIT}.timer" "${SSH_ROLLBACK_UNIT}.service" >/dev/null 2>&1 || true
}
# apply_ssh: OMV applies the SSH settings. When it cannot, it advises to apply them in
# the web UI: into the log only, for here that could be key-only login that nobody has
# tested. What has come of it is checked after each call, and said there.
apply_ssh() { ( warn() { log "$*"; }; nas_apply_pending ); }
# Put the SSH settings back as they were (if a change is still unconfirmed).
# Also from a trap when the terminal is gone: no output may stop it (a write
# to a closed terminal fails, and set -e would end the script before the
# restore). Should the restore fail, the timer above still does it: it is
# stopped only once OMV has applied the previous settings. (If OMV saves them
# but cannot apply them, sshd goes on refusing passwords.)
ssh_revert() {   # ssh_revert [quiet]   (quiet: the caller says what is left to do)
    if (( SSH_PENDING == 1 )) && [[ -n "$SSH_ORIG" ]]; then
        # Not to be interrupted: a dropped session sends its hangup signal
        # while this already runs, and the trap's "exit" would end the script
        # halfway through the restore.
        trap '' INT TERM HUP
        SSH_PENDING=0
        { echo; log "Not confirmed with KEEP: SSH goes back to its settings from before."; } 2>/dev/null || true
        if nas_rpc SSH set "$(ssh_fit <<<"$SSH_ORIG" 2>/dev/null)" >/dev/null 2>&1 &&
           apply_ssh >/dev/null 2>&1; then
            disarm_ssh_rollback
            [[ "${1:-}" == "quiet" ]] || nas_note "The login with only a key was not confirmed, so SSH takes the password
of root again, as before. To try it once more:
  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 08" || true
        else
            SSH_RESTORED=0
            [[ "${1:-}" == "quiet" ]] || nas_note "WARNING: SSH may still refuse the password of root: OpenMediaVault
reported an error when it put the settings from before back. The NAS
tries once more in a few minutes. If a password is still refused then,
in the web page:
  1. Services > SSH: switch on \"Password authentication\", Save.
  2. Apply the change (the yellow banner).
Is it on there already? Then only 2 is missing; or type at the NAS
itself:  omv-salt deploy run ssh" || true
        fi
        trap 'ssh_revert; exit 130' INT TERM HUP
    fi
}
trap ssh_revert EXIT
trap 'ssh_revert; exit 130' INT TERM HUP

# Does root have at least one valid SSH public key?
root_has_key() { [[ -s "$ROOT_KEYS" ]] && ssh-keygen -l -f "$ROOT_KEYS" >/dev/null 2>&1; }
# The keys that let root in, short enough for the page that asks for KEEP: at most three
# lines with the name, the kind and the beginning of the fingerprint.
root_key_list() {
    ssh-keygen -l -f "$ROOT_KEYS" 2>/dev/null |
        sed -E 's/^[0-9]+ ([^ ]{15})[^ ]* (.*) \(([^()]*)\)$/\2 (\3, \1...)/' | cut -c1-66 |
        awk '{ key[NR] = $0 }
            END {
                show = (NR > 3) ? 2 : NR
                for (i = 1; i <= show; i++) print "    " key[i]
                if (NR > show) print "    and " NR - show " more"
            }'
}

# Ask for one public key line and add it to root's authorized keys.
add_root_key() {
    local line tmp
    page "Admin access: your SSH key"
    cat <<'EOF'
Paste the PUBLIC key of your PC: one line that starts with ssh-ed25519,
ssh-rsa or ecdsa-... To see it, type this on your PC:
  Windows (PowerShell)   type $env:USERPROFILE\.ssh\id_ed25519.pub
  macOS, Linux           cat ~/.ssh/id_ed25519.pub
There is none yet? Then make one there first:  ssh-keygen -t ed25519

EOF
    IFS= read -r -p "[?] Public key (Enter = cancel): " line || true
    NAS_UNREAD=""
    nas_task "Checking your key"
    [[ -n "$line" ]] || return 1
    tmp="$(mktemp)"
    printf '%s\n' "$line" > "$tmp"
    if ! ssh-keygen -l -f "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"
        warn "That was not a public key: it must be one line that starts with
ssh-ed25519, ssh-rsa or ecdsa-... So the login was not changed: SSH
still takes the password of root. To try again:
  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 08"
        return 1
    fi
    install -d -m 0700 /root/.ssh
    cat "$tmp" >> "$ROOT_KEYS"
    chmod 0600 "$ROOT_KEYS"
    rm -f "$tmp"
    log "Key added to ${ROOT_KEYS}: $(ssh-keygen -l -f "$ROOT_KEYS" | tail -n 1)"
}

# Key-only SSH for root: change the setting, then wait for KEEP from a new
# session; without it the old setting comes back.
harden_ssh() {
    local cur new answer="" keysfile live_fwd waiting=0
    cur="$(nas_rpc SSH get 2>/dev/null)" || return 1
    pj has enable passwordauthentication pubkeyauthentication permitrootlogin <<<"$cur" || return 1
    if [[ "$(pj get enable <<<"$cur")" != "true" ]]; then
        log "SSH is switched off in OMV; nothing to do."
        SSH_STATE="service disabled"
        return 0
    fi
    if [[ "$(pj get passwordauthentication <<<"$cur")" != "true" ]]; then
        log "SSH already refuses passwords (key-only)."
        SSH_STATE="already key-only"
        if [[ -e "$SSH_ROLLBACK_CRON" ]]; then
            SSH_STATE="key-only, but NOT confirmed with KEEP: undone in a few minutes, then run this step again"
            nas_note "SSH takes only your key at the moment, but nobody has confirmed that
with KEEP. In a few minutes the NAS goes back by itself to the login
with the password of root. To switch again after that:
  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 08"
        fi
        return 0
    fi
    if [[ "$(pj get permitrootlogin <<<"$cur")" != "true" ]]; then
        log "Root may not log in over SSH; key-only login is left to you (Users > Users > SSH public keys, Services > SSH)."
        SSH_STATE="passwords allowed, root login off (not changed)"
        return 0
    fi
    page "Admin access: how root logs in"
    cat <<EOF
SSH is the command line of the NAS, opened from another computer. It
takes the password of root, and root may do everything: whoever guesses
or finds that password controls the NAS. With "key-only" login passwords
are refused, and only a computer that has your key file gets in.

You have no SSH key, or do not know what that is? Press Enter: nothing
changes. Later:
  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 08

EOF
    if ! ask_yes "Switch SSH to key-only login for root? [y/N]" n; then
        SSH_STATE="declined (passwords allowed)"
        return 0
    fi
    nas_task "Checking the keys of root"
    if ! command -v ssh-keygen >/dev/null 2>&1; then
        warn "The program ssh-keygen is missing, so your key cannot be checked. The
login was not changed: SSH still takes the password of root."
        SSH_STATE="not changed: ssh-keygen is missing (passwords allowed)"
        return 0
    fi
    if root_has_key; then
        log "root already has these keys:"
        ssh-keygen -l -f "$ROOT_KEYS" | sed 's/^/    /'
    else
        add_root_key || { SSH_STATE="no key given (passwords allowed)"; return 0; }
    fi
    keysfile="$(sshd -T 2>/dev/null | awk '$1 == "authorizedkeysfile"' || true)"
    if [[ "$keysfile" != *".ssh/authorized_keys"* ]]; then
        warn "SSH on this NAS does not read the usual file for keys
(${ROOT_KEYS}), so your key would not let you in.
The login was not changed: SSH still takes the password of root."
        SSH_STATE="not changed: sshd does not read ~/.ssh/authorized_keys (passwords allowed)"
        return 0
    fi

    # OMV writes /etc/ssh/sshd_config from its own settings at every SSH change,
    # and what was edited there by hand is lost - TCP forwarding in particular,
    # which OMV has off and editors such as VS Code (Remote-SSH) need. If sshd
    # allows it now, offer to keep it: set in OMV first, it survives the change
    # below and its undo.
    live_fwd="$(sshd -T 2>/dev/null | awk '$1 == "allowtcpforwarding" { print $2 }' || true)"
    if [[ "$(pj get tcpforwarding <<<"$cur" 2>/dev/null || true)" == "false" && -n "$live_fwd" && "$live_fwd" != "no" ]]; then
        page "Admin access: keep TCP forwarding?"
        cat <<EOF
SSH on this NAS allows TCP forwarding now; VS Code's Remote-SSH, for
one, cannot connect without it. It was probably set by hand, for in the
settings of OpenMediaVault it is off: the change to the login with a key
would switch it off.

EOF
        if ask_yes "Keep TCP forwarding allowed (OMV: Services > SSH > TCP forwarding)? [Y/n]" y; then
            nas_task "Keeping TCP forwarding allowed"
            new="$(pj set j:tcpforwarding true <<<"$cur" | ssh_fit)" || return 1
            nas_rpc SSH set "$new" >/dev/null 2>&1 || return 1
            nas_apply_pending || true
            cur="$(nas_rpc SSH get 2>/dev/null)" || return 1
            log "TCP forwarding is allowed in OMV's SSH settings now."
        fi
    fi

    nas_task "Switching SSH to login with a key"
    SSH_ORIG="$cur"
    new="$(pj set j:passwordauthentication false j:pubkeyauthentication true <<<"$cur" | ssh_fit)" || return 1
    trap 'disarm_ssh_rollback; exit 130' INT TERM HUP   # (nothing has changed yet: leave no undo behind)
    if ! arm_ssh_rollback 600 "$(ssh_fit <<<"$SSH_ORIG")"; then
        warn "The NAS could not set the timer that lets you in again if the key does
not work. So the login was not changed: SSH still takes the password
of root."
        disarm_ssh_rollback
        SSH_STATE="not changed: no timer for the undo (passwords allowed)"
        return 0
    fi
    SSH_PENDING=1
    trap 'ssh_revert; exit 130' INT TERM HUP
    if ! nas_rpc SSH set "$new" >/dev/null 2>&1; then SSH_PENDING=0; disarm_ssh_rollback; return 1; fi
    apply_ssh || waiting=1   # (perhaps only settings of another kind: sshd is asked next)
    # OMV can save the change and fail to apply it: KEEP would confirm nothing.
    if ! sshd -T 2>/dev/null | has_line '^passwordauthentication no$'; then
        ssh_revert quiet
        if [[ "$(nas_rpc SSH get 2>/dev/null | pj get passwordauthentication 2>/dev/null || true)" == "true" ]] &&
           sshd -T 2>/dev/null | has_line '^passwordauthentication yes$'; then
            disarm_ssh_rollback   # (OMV and sshd are as before: nothing is left to undo)
            warn "OpenMediaVault saved the login with a key but could not apply it, so
SSH still takes the password of root, as before. This shows why:
  omv-salt deploy run ssh
Once it works, try again:
  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 08"
            SSH_STATE="not changed: OMV could not apply it (passwords allowed)"
        else
            warn "OpenMediaVault could not apply the login with a key, and the SSH
settings from before are not back either: the next change that you
apply in the web page may make SSH refuse passwords. So change nothing
there yet: the NAS tries once more in a few minutes. After that look
in the web page, at Services > SSH: if \"Password authentication\" is
off, switch it on, Save, and apply the change (the yellow banner)."
            SSH_STATE="NOT taken back yet: OMV may still refuse passwords later"
        fi
        return 0
    fi

    page "Admin access: test the login with your key now"
    cat <<CONFIRM_EOF
SSH takes only your key now, for a test. $(nas_hl "Leave this window open.")

  1. On your PC, open a NEW window and log in to the NAS:
         ssh root@${HOST_IP}
  2. It works if you get in WITHOUT the password of root. (A question
     for the passphrase of your key is fine. If the NAS asks something
     about the setup after the login, answer n.)

  These keys may log in:
$(root_key_list)

It works? Then $(nas_hl "type KEEP in capitals") and press Enter, within 5 minutes
(until $(date -d '+5 minutes' '+%H:%M')). Anything else, or no answer by then, brings the login
with the password back, also if this window closes or the NAS restarts.

CONFIRM_EOF
    IFS=$' \t\n' read -r -t 300 -p "[?] Type KEEP to keep key-only login: " answer || true
    echo
    if [[ "$answer" == "KEEP" ]]; then
        SSH_PENDING=0
        disarm_ssh_rollback
        SSH_STATE="key-only now"
        log "SSH key-only login confirmed."
        nas_note "SSH takes only your key from now on, no password. Keep a copy of your
key file: without it you can log in only at the NAS itself, with its
screen and keyboard."
        # (Not before KEEP: see apply_ssh.)
        (( waiting == 0 )) || warn "Some settings of OpenMediaVault are not active yet: open the web page of the NAS and apply the yellow banner."
    else
        nas_task "Allowing SSH passwords again"
        ssh_revert
        if (( SSH_RESTORED == 1 )); then
            SSH_STATE="reverted (passwords allowed)"
        else
            SSH_STATE="NOT reverted yet: SSH may still refuse passwords"
        fi
    fi
    return 0
}

if ! harden_ssh; then
    ssh_revert
    warn "The SSH login could not be changed through OpenMediaVault: it stays as
it was. By hand, if only a computer with your key shall get in:
  1. Put your public key into ${ROOT_KEYS}
  2. Test in a second window that you get in WITHOUT the password.
  3. Only then, in the web page: Services > SSH: switch off
     \"Password authentication\", Save, and apply (the yellow banner)."
    SSH_STATE="not done (manual steps printed)"
fi

# ================================= Report =====================================
nas_task "Finishing the admin access"
nas_talk end
cat <<EOF

$(nas_ok "[OK] Step 08 completed.")
  Password of the web page ('${ADMIN_USER}'):  ${PW_STATE}
  Web page with HTTPS:                 ${HTTPS_STATE}
  Login over SSH:                      ${SSH_STATE}
Run this step again any time:
  bash ${SCRIPT_DIR}/00-install-all.sh --rerun 08
EOF
