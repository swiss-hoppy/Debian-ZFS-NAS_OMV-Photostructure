#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# nas-key: the encryption key of the pool. Is it in place, does it still open
# the pool, and its backup and recovery sheet - both encrypted - to keep away
# from the NAS. (2026-12_11)
# Installed as /usr/local/sbin/nas-key by 00-install-all.sh; also: nas key ...
#
#   nas-key [check]     where the key is, its fingerprint, whether it opens the
#                       pool and whether the NAS has its encrypted backup and
#                       recovery sheet (exit code 0 = all fine)
#   nas-key backup      a new encrypted backup of the key and a new recovery
#                       sheet, both with the passphrase it asks for:
#                       /root/zfs-key-backups/<pool>.key.enc and
#                       /root/nas-key-sheet.txt.enc. Unencrypted copies older
#                       versions made are deleted once the key opened the pool
#                       (an untested key replaces a backup only when you agree).
#   nas-key test [FILE] does FILE - the backup or the sheet, on the NAS or a
#                       copy on a USB stick - open with your passphrase, and does
#                       it hold this pool's key? If the key file on the NAS is
#                       missing or wrong, it offers to put the key back.
#   nas-key sheet       the recovery sheet again, encrypted with the backup's
#                       passphrase (it asks for it); on request also a plain
#                       copy to print, deleted once you have copied it. Not from
#                       a key that does not open the pool; unencrypted copies
#                       are deleted as by backup, once the key opened the pool.
#   nas-key show        the key as 64 hex characters on the screen (and as a QR
#                       code, if qrencode is installed), after a confirmation
#
# Without the key the data on the pool is lost forever, also for you. The key
# itself stays on the NAS (/etc/zfs/keys/<pool>.key: the pool unlocks with it
# at every boot). Its backup and its recovery sheet (the key as text, its
# fingerprint and the way back) are encrypted with your passphrase, so their
# copies can go anywhere (USB stick, cloud, password manager); keep the
# passphrase apart from them. Step 02 --import accepts the backup, an older
# unencrypted backup or the key typed from the sheet when the pool has to be
# imported again (a new system disk).
#
# Both are standard openssl files (AES-256, PBKDF2-SHA256 with 1,000,000
# rounds). Without these scripts they open with:
#   openssl enc -d -aes-256-cbc -pbkdf2 -iter 1000000 -md sha256 -in tank.key.enc -out tank.key
#   openssl enc -d -aes-256-cbc -pbkdf2 -iter 1000000 -md sha256 -in nas-key-sheet.txt.enc -out nas-key-sheet.txt
#
# "Opens the pool" is tested with a dry run (zfs load-key -n): nothing is
# loaded or changed, and it works while the pool is in use.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------
set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# Stop with an error message.
die() {
    if declare -F nas_wrap >/dev/null 2>&1; then nas_wrap <<< "nas-key: $*" >&2; else echo "nas-key: $*" >&2; fi
    exit 1
}

# ------------------------------- Configuration --------------------------------
# The pool: from nas.conf (as the other tools read it), else $ZFS_POOL, else
# the first imported pool.
POOL=""
for lib in "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/nas-conf.sh" /usr/local/lib/nas-setup/nas-conf.sh; do
    if [[ -r "$lib" ]]; then
        # shellcheck disable=SC1090
        . "$lib"
        NAS_CONF="${NAS_CONF:-/etc/nas-setup/nas.conf}"
        if [[ -r "$NAS_CONF" ]] && nas_conf_load "$NAS_CONF" 2>/dev/null; then
            POOL="$POOL_NAME"
        fi
        break
    fi
done
# What is wrong in red, what is as it should be in green (without the library: plain).
if ! declare -F nas_hl nas_ok >/dev/null 2>&1; then
    nas_hl() { printf '%s' "$*"; }
    nas_ok() { printf '%s' "$*"; }
fi
[[ -n "$POOL" ]] || POOL="${ZFS_POOL:-}"
if [[ -z "$POOL" ]] && command -v zpool >/dev/null 2>&1; then
    POOL="$(zpool list -H -o name 2>/dev/null | head -n 1 || true)"
fi

# Is the pool there (imported)? Then its key location tells where the key file
# is, and its encryption root is the dataset the key opens.
POOL_THERE=0
KEYLOCATION=""
ENC_ROOT=""
if [[ -n "$POOL" ]] && command -v zfs >/dev/null 2>&1 && zpool list -H "$POOL" >/dev/null 2>&1; then
    POOL_THERE=1
    KEYLOCATION="$(zfs get -H -o value keylocation "$POOL" 2>/dev/null || true)"
    ENC_ROOT="$(zfs get -H -o value encryptionroot "$POOL" 2>/dev/null || true)"
    [[ "$ENC_ROOT" == "-" ]] && ENC_ROOT=""
fi

KEYFILE="${ZFS_KEYFILE:-}"
[[ -z "$KEYFILE" && "$KEYLOCATION" == file://* ]] && KEYFILE="${KEYLOCATION#file://}"
KEYFILE="${KEYFILE:-/etc/zfs/keys/${POOL}.key}"
BACKUP="${KEY_BACKUP:-/root/zfs-key-backups/${POOL}.key.enc}"         # encrypted
PLAIN="${KEY_BACKUP_PLAIN:-/root/zfs-key-backups/${POOL}.key.bak}"    # older versions: not encrypted
SHEET_ENC="${KEY_SHEET:-/root/nas-key-sheet.txt.enc}"                   # encrypted
SHEET="${NAS_KEY_SHEET:-/root/nas-key-sheet.txt}"                       # plain: only a copy to print

# --------------------------------- Helpers ------------------------------------
# The SHA-256 fingerprint of a file; the key as 64 hex characters; the same in
# groups of four, 32 characters per line (spaces do not matter when typing it).
fingerprint() { sha256sum "$1" 2>/dev/null | awk '{ print $1 }'; }
key_hex()     { od -An -v -tx1 "$1" | tr -d ' \n'; }
key_lines()   { key_hex "$1" | fold -w 32 | sed -E 's/(....)/\1 /g; s/ +$//'; echo; }
my_ip()       { hostname -I 2>/dev/null | awk '{ print $1 }' || true; }

# A yes/no question; the second argument (y or n) is the answer for Enter.
ask_yn() {
    local a="" hint="[y/N]"
    [[ "$2" == "y" ]] && hint="[Y/n]"
    read -r -p "$1 ${hint} " a || { echo; a="n"; }
    a="${a:-$2}"
    [[ "$a" =~ ^[Yy] ]]
}
# Is FILE an encrypted key backup (64 bytes, beginning with "Salted__")? An
# encrypted sheet (longer, beginning with "Salted__")?
is_enc() { [[ -f "$1" && "$(stat -c %s "$1" 2>/dev/null)" == "64" && "$(head -c 8 "$1" 2>/dev/null)" == "Salted__" ]]; }
is_enc_sheet() { [[ -f "$1" && "$(stat -c %s "$1" 2>/dev/null)" -gt 64 && "$(head -c 8 "$1" 2>/dev/null)" == "Salted__" ]]; }
# The folder in memory (test) and the sheet (sheet) never stay behind, also
# when the command is interrupted.
TMPD=""
SHEET_MADE=0
cleanup() {
    if [[ "$TMPD" == /run/nas-key.* ]]; then rm -rf "$TMPD"; fi
    if (( SHEET_MADE )); then rm -f "$SHEET"; fi
}
trap cleanup EXIT
trap 'cleanup; echo; exit 130' INT TERM HUP
# The encrypted files need the setup's library (2026-11_05 or newer) and
# questions need a terminal.
need_lib() {
    declare -F nas_key_write_sheet >/dev/null 2>&1 ||
        die "the setup's library nas-conf.sh (2026-11_05 or newer) is missing: run the setup's master script once (bash /root/nas-setup/00-install-all.sh)."
}
# Stop unless the passphrase can be typed in a terminal.
need_tty() { [[ -t 0 ]] || die "this asks for the passphrase: run it in a terminal."; }

# opens FILE: does FILE open the pool? 0 = yes, 1 = no, 2 = cannot tell (pool
# not imported, not encrypted, or the file is not a 32-byte key).
opens() {
    (( POOL_THERE )) && [[ -n "$ENC_ROOT" ]] || return 2
    [[ -r "$1" && "$(stat -c %s "$1" 2>/dev/null)" == "32" ]] || return 2
    if zfs load-key -n -L "file://$1" "$ENC_ROOT" >/dev/null 2>&1; then return 0; fi
    return 1
}

# decrypt_hex FILE: the key in FILE - the encrypted backup or the encrypted
# sheet - as 64 hex characters (with NAS_PASSPHRASE); nothing if the
# passphrase does not open it. (With a wrong passphrase openssl still writes
# data before it fails: its exit code decides, through pipefail.)
decrypt_hex() {
    local h
    if is_enc "$1"; then
        h="$(openssl enc -d "${NAS_KEY_CIPHER[@]}" -in "$1" -pass fd:3 3<<<"$NAS_PASSPHRASE" 2>/dev/null | od -An -v -tx1 | tr -d ' \n')" || return 0
    else
        h="$(openssl enc -d "${NAS_KEY_CIPHER[@]}" -in "$1" -pass fd:3 3<<<"$NAS_PASSPHRASE" 2>/dev/null | nas_key_sheet_hex)" || return 0
    fi
    if (( ${#h} == 64 )); then printf '%s' "$h"; fi
}
# unlock FILE: asks for the passphrase of FILE (3 tries); its key as 64 hex
# characters in KEY_HEX, the passphrase stays in NAS_PASSPHRASE (the caller
# clears it). 1 = not opened.
KEY_HEX=""
unlock() {
    local t
    KEY_HEX=""
    for (( t = 1; t <= 3; t++ )); do
        IFS= read -r -s -p "[?] Passphrase of the key backup (not shown): " NAS_PASSPHRASE || { echo; NAS_PASSPHRASE=""; die "no input."; }
        echo
        KEY_HEX="$(decrypt_hex "$1")"
        [[ -z "$KEY_HEX" ]] || return 0
        echo "This passphrase does not open ${1##*/} (or the file is damaged)."
    done
    NAS_PASSPHRASE=""
    return 1
}

# ---------------------------------- check -------------------------------------
do_check() {
    local problems=0 fp="" key_ok=2 bak_ok=0 plain_ok=2 sheet_ok=0
    [[ -n "$POOL" ]] || die "no pool found (nas.conf names none and none is imported)."
    if (( POOL_THERE )) && [[ -z "$ENC_ROOT" ]]; then
        echo "Pool ${POOL} is not encrypted: it has no key to keep."
        return 0
    fi
    echo "Encryption key of pool ${POOL}"

    # 1. The key file on the system disk: there, and a raw 32-byte key?
    if [[ ! -e "$KEYFILE" ]]; then
        printf '  Key file:     %s   %s\n' "$KEYFILE" "$(nas_hl MISSING)"
        problems=$((problems + 1))
    else
        fp="$(fingerprint "$KEYFILE")"
        printf '  Key file:     %s  (%s)\n' "$KEYFILE" "$(stat -c '%s bytes, %A %U:%G' "$KEYFILE")"
        printf '  Fingerprint (SHA-256):\n    %s\n' "${fp:-unreadable}"
        if [[ "$(stat -c %s "$KEYFILE")" != "32" ]]; then
            echo "    $(nas_hl "NOT a 32-byte key"): this is not the file the pool was made with."
            problems=$((problems + 1))
        fi
    fi

    # 2. Its backup and its recovery sheet on the NAS (to copy off the NAS):
    #    encrypted, no copy in plain text.
    if is_enc "$BACKUP"; then
        printf '  Backup:       %s  encrypted\n' "$BACKUP"
        bak_ok=1
    elif [[ -e "$BACKUP" ]]; then
        printf '  Backup:       %s\n                %s\n' "$BACKUP" "$(nas_hl "NOT an encrypted key backup of this setup")"
        problems=$((problems + 1))
    else
        printf '  Backup:       %s   %s\n' "$BACKUP" "$(nas_hl MISSING)"
        problems=$((problems + 1))
    fi
    if is_enc_sheet "$SHEET_ENC"; then
        printf '  Sheet:        %s  encrypted\n' "$SHEET_ENC"
        sheet_ok=1
    elif [[ -e "$SHEET_ENC" ]]; then
        printf '  Sheet:        %s\n                %s\n' "$SHEET_ENC" "$(nas_hl "NOT an encrypted recovery sheet")"
        problems=$((problems + 1))
    else
        printf '  Sheet:        %s   %s\n' "$SHEET_ENC" "$(nas_hl MISSING)"
        problems=$((problems + 1))
    fi
    if (( bak_ok || sheet_ok )); then
        echo "                (they open only with your passphrase;"
        echo "                try a copy: nas key test FILE)"
    fi
    if [[ -e "$PLAIN" ]]; then
        printf '  Unencrypted:  %s\n                %s\n' "$PLAIN" "$(nas_hl "a copy of the key in plain text")"
        problems=$((problems + 1))
        opens "$PLAIN"; plain_ok=$?
    fi
    if [[ -e "$SHEET" ]]; then
        printf '  Unencrypted:  %s\n                %s\n' "$SHEET" "$(nas_hl "the recovery sheet in plain text")"
        problems=$((problems + 1))
    fi

    # 3. Does the key still open the pool, and is it the one used at boot?
    opens "$KEYFILE"; key_ok=$?
    if (( ! POOL_THERE )); then
        echo "  Opens pool:   cannot tell - pool ${POOL} is not imported"
        problems=$((problems + 1))
    elif (( key_ok == 0 )); then
        echo "  Opens pool:   $(nas_ok yes) (tested with a dry run: zfs load-key -n)"
    elif (( key_ok == 1 )); then
        echo "  Opens pool:   $(nas_hl NO) - this file does not open ${ENC_ROOT}"
        problems=$((problems + 1))
    else
        echo "  Opens pool:   $(nas_hl "no - there is no usable key file")"
    fi
    if (( POOL_THERE )); then
        if [[ "$KEYLOCATION" == "file://${KEYFILE}" ]] && (( key_ok == 0 )); then
            echo "  At boot:      the pool unlocks itself with this file"
        elif [[ "$KEYLOCATION" == "file://${KEYFILE}" ]]; then
            echo "  At boot:      the pool reads its key from this file, so it $(nas_hl "stays LOCKED")"
        else
            printf '  At boot:      the pool does %s read its key from this file, but from\n                %s\n' "$(nas_hl not)" "$KEYLOCATION"
            problems=$((problems + 1))
        fi
    fi

    echo
    if (( problems == 0 )); then
        echo "$(nas_ok "All fine.") Keep copies of the backup and the sheet OFF the NAS (USB stick,"
        echo "cloud ...) - and the passphrase apart from them."
        return 0
    fi

    # What to do, for the usual cases.
    echo "What to do:"
    if (( key_ok == 0 )) && { (( ! bak_ok )) || [[ -e "$PLAIN" ]]; }; then
        echo "  - The key file is good; make its encrypted backup and sheet (it asks for a"
        echo "    passphrase and deletes the unencrypted copies):  nas key backup"
    elif (( key_ok == 0 )) && { (( ! sheet_ok )) || [[ -e "$SHEET" ]]; }; then
        echo "  - Make the encrypted recovery sheet (it asks for the backup's passphrase and"
        echo "    deletes a plain one):  nas key sheet"
    elif (( key_ok != 0 && plain_ok == 0 )); then
        echo "  - The unencrypted copy opens the pool; put it back as the key file, then"
        echo "    make the encrypted backup (it deletes the copy):"
        echo "      install -D -m 0400 ${PLAIN} ${KEYFILE}"
        echo "      nas key backup"
    elif (( key_ok != 0 && bak_ok )); then
        echo "  - Put the key back from the encrypted backup (it asks for its passphrase):"
        echo "      nas key test"
    elif (( key_ok != 0 && POOL_THERE )) &&
         [[ "$(zfs get -H -o value keystatus "$ENC_ROOT" 2>/dev/null)" == "available" ]]; then
        echo "  - The key file does not open the pool, but the pool is unlocked right now:"
        echo "    $(nas_hl "do NOT reboot"). If you have a copy of the key off the NAS, put it back:"
        echo "    nas key test FILE. Otherwise copy the data you need to another disk while"
        echo "    the pool is open."
    elif (( key_ok != 0 && POOL_THERE )); then
        echo "  - No key on the NAS opens the pool. Put it back from your copy of the backup"
        echo "    or the sheet off the NAS (USB stick ...); it asks for the passphrase:"
        echo "      nas key test FILE"
    fi
    if (( POOL_THERE )) && [[ "$KEYLOCATION" != "file://${KEYFILE}" ]]; then
        echo "  - Let the pool read its key from the file at boot (when the file opens it):"
        echo "      zfs set keylocation=file://${KEYFILE} ${ENC_ROOT}"
    fi
    if (( ! POOL_THERE )); then
        echo "  - Import the pool first (zpool import ${POOL}), or see: nas check"
    fi
    return 1
}

# ---------------------------------- backup ------------------------------------
do_backup() {
    local ok f
    need_lib
    need_tty
    [[ -r "$KEYFILE" && "$(stat -c %s "$KEYFILE" 2>/dev/null)" == "32" ]] ||
        die "no usable key file (${KEYFILE}): nothing to back up. See: nas key"
    opens "$KEYFILE"; ok=$?
    (( ok != 1 )) || die "${KEYFILE} does not open the pool: a backup of it would be useless. See: nas key"
    if (( ok == 2 )); then
        echo "The pool ${POOL} $( (( POOL_THERE )) && echo "is not encrypted" || echo "is not imported"), so it cannot be tested now whether"
        echo "${KEYFILE} opens it."
        if is_enc "$BACKUP" || is_enc_sheet "$SHEET_ENC"; then
            echo "Replacing the backup and the sheet with an untested key could leave the right"
            echo "key only in the copies off the NAS."
            ask_yn "Replace them with this untested key all the same?" n ||
                die "nothing was changed. Import the pool first, then: nas key backup"
        fi
    fi
    echo "A new backup of the key and a new recovery sheet, both encrypted with a"
    echo "passphrase:"
    echo "    ${BACKUP}"
    echo "    ${SHEET_ENC}"
    echo "Copy them anywhere (USB stick, cloud, password manager): they open only with"
    echo "the passphrase. Keep the passphrase apart from the copies (a password manager,"
    echo "a sealed envelope). Copies made earlier keep the passphrase they were made with."
    nas_ask_passphrase
    install -d -m 0700 "$(dirname "$BACKUP")"
    if ! nas_key_encrypt "$KEYFILE" "$BACKUP"; then
        NAS_PASSPHRASE=""
        die "could not write ${BACKUP}."
    fi
    local sheet_written=0
    if nas_key_write_sheet "$POOL" "$KEYFILE" "$SHEET_ENC"; then sheet_written=1; fi
    NAS_PASSPHRASE=""
    # (In the setup on a page of its own: with old plain copies it does not fit below the question.)
    if [[ -n "${NAS_SCREEN:-}" ]]; then nas_talk "The backup of the key"; else echo; fi
    echo "$(nas_ok "Written:")  ${BACKUP}"
    echo "          encrypted, and checked: it holds exactly the key"
    echo "          SHA-256 of the file (every copy must have the same; in Windows:"
    echo "          certutil -hashfile FILE SHA256):"
    echo "          $(fingerprint "$BACKUP")"
    if (( sheet_written )); then
        echo "$(nas_ok "Written:")  ${SHEET_ENC}"
        echo "          the recovery sheet, encrypted with the same passphrase, and checked"
    else
        echo "$(nas_hl WARNING): could not write ${SHEET_ENC}; later: nas key sheet" >&2
    fi
    if (( ok == 0 )); then
        remove_plain_copies
    else
        for f in "$PLAIN" "$SHEET"; do
            [[ -e "$f" ]] || continue
            echo "Kept:     ${f} (not encrypted), until the key can be"
            echo "          tested with the pool imported; then run nas key backup again."
        done
    fi
    echo "$(nas_hl "Copy them off the NAS"), e.g. from a PC (WinSCP works the same way):"
    echo "    scp root@$(my_ip):${BACKUP} ."
    echo "    scp root@$(my_ip):${SHEET_ENC} ."
    echo "Does a copy open with your passphrase?  nas key test FILE"
    echo "To print the sheet:                     nas key sheet"
}
# The unencrypted copies older versions made (the backup .bak, the sheet in
# plain text): deleted, once the encrypted files exist.
remove_plain_copies() {
    local f
    for f in "$PLAIN" "$SHEET"; do
        [[ -e "$f" ]] || continue
        rm -f "$f"
        echo "Deleted:  ${f}"
        if [[ "$f" == "$SHEET" ]]; then
            echo "          (the recovery sheet in plain text, as an older version left it)."
        else
            echo "          (the unencrypted backup an older version made). Replace the copies"
            echo "          of it you made off the NAS with the encrypted files."
        fi
    done
}

# ----------------------------------- test -------------------------------------
# put_back FILE: when the key file is missing or does not open the pool, offers
# to put the key in FILE (it opens the pool) back as the key file.
put_back() {
    opens "$KEYFILE" >/dev/null 2>&1 && return 0
    nas_hl "The key file ${KEYFILE} is missing or does not open the pool."; echo
    ask_yn "Put this key back as ${KEYFILE}?" n || return 1
    install -d -m 0700 "$(dirname "$KEYFILE")" && install -m 0400 "$1" "$KEYFILE" ||
        die "the key is NOT back (system disk full or read-only?). Do not reboot."
    echo "$(nas_ok "Put back:") ${KEYFILE}   (check: nas key)"
    echo "SHA-256:  $(fingerprint "$KEYFILE")"
}
# do_test [FILE]: does the backup, the sheet or a plain copy hold the pool's key?
do_test() {
    local f="${1:-$BACKUP}" keyhex="" ok
    need_lib
    [[ -f "$f" ]] || die "no such file: ${f}"
    # The key file itself (also through a link) is no copy to replace and delete.
    [[ ! "$f" -ef "$KEYFILE" ]] ||
        die "${f} is the pool's own key file: pool ${POOL} unlocks with it at every boot, and it stays on the NAS. Its state: nas key"
    if ! is_enc "$f" && ! is_enc_sheet "$f"; then
        if [[ "$(stat -c %s "$f" 2>/dev/null)" == "32" ]]; then
            echo "${f}: an UNENCRYPTED key file."
        elif [[ -n "$(nas_key_sheet_hex < "$f" 2>/dev/null)" ]]; then
            echo "${f}: the recovery sheet in PLAIN TEXT."
        else
            die "${f} is neither a key backup nor a recovery sheet of this setup."
        fi
        echo "Whoever has it and your data disks can read your data."
        # Does its key open the pool? (Written to a folder in memory, /run, for
        # the dry run.) It may be the only good copy: then it can be put back.
        TMPD="$(mktemp -d /run/nas-key.XXXXXX)" || die "cannot make a folder in /run."
        if [[ "$(stat -c %s "$f" 2>/dev/null)" == "32" ]]; then
            (umask 0377; cat -- "$f" > "${TMPD}/key")
        else
            (umask 0377; printf '%b' "$(nas_key_sheet_hex < "$f" | sed 's/../\\x&/g')" > "${TMPD}/key")
        fi
        opens "${TMPD}/key"; ok=$?
        if (( ok == 0 )); then
            echo "It holds the key of pool ${POOL}: it opens ${ENC_ROOT}."
            put_back "${TMPD}/key"
        elif (( ok == 1 )); then
            echo "It holds a DIFFERENT key: it does not open ${ENC_ROOT}."
        elif [[ -r "$KEYFILE" ]] && cmp -s "${TMPD}/key" "$KEYFILE"; then
            echo "It holds the same key as ${KEYFILE}."
        fi
        if opens "$KEYFILE" >/dev/null 2>&1; then
            echo "Replace it - and its other copies - with the encrypted files ${BACKUP##*/} and"
            echo "${SHEET_ENC##*/} (nas key backup makes both), then delete it."
        else
            echo "Keep it until ${KEYFILE} opens the pool and the encrypted backup is made"
            echo "(nas key backup): it may be the only copy of the key that works."
        fi
        return 1
    fi
    need_tty
    if [[ -r "$KEYFILE" && "$(stat -c %s "$KEYFILE" 2>/dev/null)" == "32" ]]; then keyhex="$(key_hex "$KEYFILE")"; fi
    if ! unlock "$f"; then
        echo "Not opened after 3 tries."
        if opens "$KEYFILE"; then
            echo "Passphrase forgotten? Nothing is lost while this NAS works: make a new backup"
            echo "and sheet now, with a passphrase that you will remember:  nas key backup"
            echo "Then copy both off the NAS again, and delete the old copies."
        fi
        return 1
    fi
    NAS_PASSPHRASE=""
    if [[ -n "$keyhex" && "$KEY_HEX" == "$keyhex" ]]; then
        KEY_HEX=""; keyhex=""
        opens "$KEYFILE"; ok=$?
        if (( ok == 1 )); then
            echo "${f} opens with your passphrase and holds the same key as"
            echo "${KEYFILE} - $(nas_hl "but that key does NOT open ${ENC_ROOT}"). See: nas key"
            return 1
        fi
        echo "$(nas_ok "OK: ${f} opens with your passphrase and holds the key of pool ${POOL}")"
        echo "(the same as ${KEYFILE})."
        return 0
    fi
    # Not the key file's key, or there is no key file: does it open the pool?
    # (The key is written to a folder in memory, /run, for the dry run.)
    TMPD="$(mktemp -d /run/nas-key.XXXXXX)" || die "cannot make a folder in /run."
    (umask 0377; printf '%b' "$(printf '%s' "$KEY_HEX" | sed 's/../\\x&/g')" > "${TMPD}/key")
    KEY_HEX=""; keyhex=""
    opens "${TMPD}/key"; ok=$?
    if (( ok == 1 )); then
        echo "It opens with your passphrase, but $(nas_hl "holds a DIFFERENT key"): it does not open"
        echo "${ENC_ROOT} (the backup of another pool, or of an earlier key?)."
        return 1
    elif (( ok == 2 )); then
        echo "It opens with your passphrase. Whether it opens the pool cannot be tested now:"
        echo "pool ${POOL} is not imported."
        [[ ! -r "$KEYFILE" ]] || echo "It holds a different key than ${KEYFILE}."
        return 1
    fi
    echo "$(nas_ok "OK: ${f} opens with your passphrase and holds the key of pool ${POOL}.")"
    put_back "${TMPD}/key"
    return 0
}

# ----------------------------------- show -------------------------------------
do_show() {
    [[ -r "$KEYFILE" ]] || die "no key file: ${KEYFILE}"
    echo "The key will be shown on this screen. Whoever sees it (or a photo of it)"
    echo "and has your data disks can read your data."
    ask_yn "Show it now?" n || { echo "Not shown."; return 0; }
    echo
    key_lines "$KEYFILE" | sed 's/^/    /'
    echo
    echo "    Fingerprint (SHA-256):"
    echo "    $(fingerprint "$KEYFILE")"
    echo
    if command -v qrencode >/dev/null 2>&1; then
        if ask_yn "Also as a QR code (e.g. for a password manager on your phone)?" n; then
            key_hex "$KEYFILE" | qrencode -t ANSIUTF8
        fi
    else
        echo "(As a QR code: install qrencode once - nas internet on; apt install qrencode)"
    fi
    echo "Clear the screen when you are done: clear"
}

# ----------------------------------- sheet ------------------------------------
# The recovery sheet: the key as 64 hex characters, its fingerprint and the way
# back to the data. On the NAS only encrypted, with the passphrase of the key
# backup (which it asks for and checks against the backup), as $SHEET_ENC. On
# request also a plain copy to print, which exists only while you copy it.
do_sheet() {
    local ok f
    need_lib
    need_tty
    [[ -r "$KEYFILE" ]] || die "no key file: ${KEYFILE}"
    if ! is_enc "$BACKUP"; then
        echo "There is no encrypted backup of the key yet; making it and the recovery sheet"
        echo "now, with the same passphrase:"
        do_backup
    else
        # As in do_backup: no sheet of a key that does not open the pool, and the
        # unencrypted copies stay until the key file has opened it - one of them
        # may be the only copy of the right key.
        opens "$KEYFILE"; ok=$?
        (( ok != 1 )) || die "${KEYFILE} does not open the pool: a sheet of it would be useless. See: nas key"
        echo "The recovery sheet is encrypted with the passphrase of the key backup"
        echo "${BACKUP##*/}. Type it (it is checked against the backup):"
        if ! unlock "$BACKUP"; then
            echo "Not opened after 3 tries. A new backup and sheet with a passphrase you will"
            echo "remember: nas key backup"
            return 1
        fi
        if [[ "$KEY_HEX" != "$(key_hex "$KEYFILE")" ]]; then
            KEY_HEX=""; NAS_PASSPHRASE=""
            echo "${BACKUP} holds a DIFFERENT key than ${KEYFILE}. Make a new backup and"
            echo "sheet: nas key backup"
            return 1
        fi
        KEY_HEX=""
        if ! nas_key_write_sheet "$POOL" "$KEYFILE" "$SHEET_ENC"; then
            NAS_PASSPHRASE=""
            die "could not write ${SHEET_ENC}."
        fi
        NAS_PASSPHRASE=""
        echo
        echo "$(nas_ok "Written:")  ${SHEET_ENC}"
        echo "          the recovery sheet, encrypted with the passphrase of the backup, and"
        echo "          checked. $(nas_hl "Copy it off the NAS"), e.g. from a PC:"
        echo "              scp root@$(my_ip):${SHEET_ENC} ."
        if (( ok == 0 )); then
            remove_plain_copies
        else
            for f in "$PLAIN" "$SHEET"; do
                [[ -e "$f" ]] || continue
                echo "Kept:     ${f} (not encrypted), until the key can be"
                echo "          tested with the pool imported; then run nas key sheet again."
            done
        fi
    fi
    echo
    echo "To read it on another computer (Windows: in Git Bash or WSL):"
    echo "    openssl enc -d -aes-256-cbc -pbkdf2 -iter 1000000 -md sha256 \\"
    echo "        -in nas-key-sheet.txt.enc -out nas-key-sheet.txt"
    if [[ -e "$SHEET" ]]; then
        echo "No plain copy to print now: it would replace ${SHEET}, which was"
        echo "kept (see above). With the pool imported: nas key sheet"
        return 0
    fi
    ask_yn "A plain copy to print, now (deleted again once you have copied it)?" n || return 0
    SHEET_MADE=1   # (cleanup deletes it, also when interrupted)
    ( umask 077; nas_key_sheet_text "$POOL" "$KEYFILE" > "$SHEET" ) || die "could not write ${SHEET}."
    echo
    echo "Written: ${SHEET} - $(nas_hl "the key in PLAIN TEXT")"
    echo "Copy it to your PC and print it, e.g.:"
    echo "    scp root@$(my_ip):${SHEET} ."
    echo "(Windows: WinSCP, then open the file in Notepad and print it.) Delete it on the"
    echo "PC as well once it is printed."
    read -r -p "Press Enter once you have copied it - the file is then deleted from the NAS: " _ || echo
    rm -f "$SHEET"
    SHEET_MADE=0
    echo "Deleted ${SHEET}."
}

# ----------------------------------- main -------------------------------------
case "${1:-check}" in
    check|status) [[ "$EUID" -eq 0 ]] || die "run this as root."; do_check ;;
    backup)       [[ "$EUID" -eq 0 ]] || die "run this as root."; do_backup ;;
    test)         [[ "$EUID" -eq 0 ]] || die "run this as root."; do_test "${2:-}" ;;
    sheet)        [[ "$EUID" -eq 0 ]] || die "run this as root."; do_sheet ;;
    show)         [[ "$EUID" -eq 0 ]] || die "run this as root."; do_show ;;
    -h|--help|help) awk 'NR > 2 && /^# ---/ { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//' ;;
    *) echo "usage: nas-key [check | backup | test [FILE] | sheet | show]   (more: nas-key --help)" >&2; exit 2 ;;
esac
