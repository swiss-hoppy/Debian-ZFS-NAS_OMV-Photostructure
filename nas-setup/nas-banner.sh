#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# nas-banner: the welcome banner of this NAS - its name in big block letters
# with a drop shadow and a colour sweep, plus (at login) a line of status.
# (2026-12_14)
#
#   nas-banner                  the banner (name: NAS_NAME from nas.conf, else
#                               the host name)
#   nas-banner --login          banner + status; used at every root login
#                               (/etc/profile.d/zz-nas-banner.sh). ~/.hushlogin
#                               switches it off.
#   nas-banner --text "Name"    the banner for any text (letters, digits, - .)
#   nas-banner --status         the status line alone (used by: nas status)
#
# Sourced by 00-install-all.sh for nas_banner, and by nas-screen.sh for its
# letters above the pages of the setup. Colours only on a terminal (and
# not with NO_COLOR): the colour sweep needs 256 colours, which every terminal
# program of today has, also when it calls itself plain "xterm" (PuTTY's
# default); the Linux console gets a 16-colour sweep. NAS_BANNER_COLORS=16 or
# 256 overrides the choice. Without a UTF-8 locale the letters are drawn with
# '#' and without the shadow. The largest variant that fits the terminal is
# used: "NAME NAS" in large letters (about 105 columns for a name of nine letters),
# the same a little narrower (80 columns), "NAME" alone in large and in narrower
# letters, then thin letters, then one plain line - it never breaks a screen.
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------

# Letters: 5 rows each, '#' = block, '.' = empty; every character has its own
# width. The shadow (box-drawing lines) is computed from the shape, so any name
# gets the same look. NAS_FONT_BIG: thick strokes; NAS_FONT_SMALL: thin.
NAS_FONT_BIG_DEF='
A .#####. ##...## ####### ##...## ##...##
B ######. ##...## ######. ##...## ######.
C .###### ##..... ##..... ##..... .######
D ######. ##...## ##...## ##...## ######.
E ####### ##..... #####.. ##..... #######
F ####### ##..... #####.. ##..... ##.....
G .######. ##...... ##...### ##....## .######.
H ##...## ##...## ####### ##...## ##...##
I ## ## ## ## ##
J .....## .....## .....## ##...## .#####.
K ##...## ##..##. #####.. ##..##. ##...##
L ##..... ##..... ##..... ##..... #######
M ###....### ####..#### ##.####.## ##..##..## ##......##
N ###....## ####...## ##.##..## ##..##.## ##...####
O .######. ##....## ##....## ##....## .######.
P ######. ##...## ######. ##..... ##.....
Q .######. ##....## ##....## ##...### .#######
R ######. ##...## ######. ##..##. ##...##
S .###### ##..... .#####. .....## ######.
T ######## ...##... ...##... ...##... ...##...
U ##....## ##....## ##....## ##....## .######.
V ##....## ##....## ##....## .##..##. ..####..
W ##.....## ##.....## ##..#..## ##.###.## .###.###.
X ##....## .##..##. ..####.. .##..##. ##....##
Y ##....## .##..##. ..####.. ...##... ...##...
Z ####### ...###. ..###.. .###... #######
0 .#####. ##..### ##.#.## ###..## .#####.
1 .## ### .## .## .##
2 ######. .....## .#####. ##..... #######
3 ######. .....## .#####. .....## ######.
4 ##...## ##...## ####### .....## .....##
5 ####### ##..... ######. .....## ######.
6 .#####. ##..... ######. ##...## .#####.
7 ####### .....## ....##. ...##.. ...##..
8 .#####. ##...## .#####. ##...## .#####.
9 .#####. ##...## .###### .....## .#####.
- ..... ..... ##### ..... .....
. .. .. .. .. ##
_ ... ... ... ... ...
'
# NAS_FONT_MEDIUM: the same thick strokes, narrower (nine letters and NAS fit 80 columns).
NAS_FONT_MEDIUM_DEF='
A .###. ##.## ##### ##.## ##.##
B ####. ##.## ####. ##.## ####.
C .#### ##... ##... ##... .####
D ####. ##.## ##.## ##.## ####.
E ##### ##... ####. ##... #####
F ##### ##... ####. ##... ##...
G .#### ##... ##.## ##.## .####
H ##.## ##.## ##### ##.## ##.##
I ## ## ## ## ##
J ...## ...## ...## ##.## .###.
K ##.## ####. ###.. ####. ##.##
L ##... ##... ##... ##... #####
M ##...## ###.### ####### ##.#.## ##...##
N ##..## ###.## ###### ##.### ##..##
O .####. ##..## ##..## ##..## .####.
P ####. ##.## ####. ##... ##...
Q .####. ##..## ##..## ##.### .#####
R ####. ##.## ####. ##.#. ##.##
S .#### ##... .###. ...## ####.
T ###### ..##.. ..##.. ..##.. ..##..
U ##.## ##.## ##.## ##.## .###.
V ##.## ##.## ##.## .###. ..#..
W ##...## ##...## ##.#.## ####### .##.##.
X ##.## ##.## .###. ##.## ##.##
Y ##..## ##..## .####. ..##.. ..##..
Z ##### ...## .###. ##... #####
0 .###. ##.## ##.## ##.## .###.
1 .## ### .## .## .##
2 ####. ...## .###. ##... #####
3 ####. ...## .###. ...## ####.
4 ##.## ##.## ##### ...## ...##
5 ##### ##... ####. ...## ####.
6 .###. ##... ####. ##.## .###.
7 ##### ...## ..##. .##.. .##..
8 .###. ##.## .###. ##.## .###.
9 .###. ##.## .#### ...## .###.
- .... .... #### .... ....
. .. .. .. .. ##
_ .. .. .. .. ..
'
NAS_FONT_SMALL_DEF='
A .##. #..# #### #..# #..#
B ###. #..# ###. #..# ###.
C .### #... #... #... .###
D ###. #..# #..# #..# ###.
E #### #... ###. #... ####
F #### #... ###. #... #...
G .###. #.... #.### #...# .###.
H #..# #..# #### #..# #..#
I ### .#. .#. .#. ###
J ..## ...# ...# #..# .##.
K #..# #.#. ##.. #.#. #..#
L #... #... #... #... ####
M #...# ##.## #.#.# #...# #...#
N #...# ##..# #.#.# #..## #...#
O .##. #..# #..# #..# .##.
P ###. #..# ###. #... #...
Q .##. #..# #..# #.## .###
R ###. #..# ###. #.#. #..#
S .### #... .##. ...# ###.
T ##### ..#.. ..#.. ..#.. ..#..
U #..# #..# #..# #..# .##.
V #...# #...# #...# .#.#. ..#..
W #...# #...# #.#.# ##.## #...#
X #...# .#.#. ..#.. .#.#. #...#
Y #...# .#.#. ..#.. ..#.. ..#..
Z #### ...# .##. #... ####
0 .##. #.## ##.# #..# .##.
1 .#. ##. .#. .#. ###
2 ###. ...# .##. #... ####
3 ###. ...# .##. ...# ###.
4 #..# #..# #### ...# ...#
5 #### #... ###. ...# ###.
6 .##. #... ###. #..# .##.
7 #### ...# ..#. .#.. .#..
8 .##. #..# .##. #..# .##.
9 .##. #..# .### ...# .##.
- ... ... ### ... ...
. . . . . #
_ ... ... ... ... ...
'

declare -gA NAS_FONT_BIG=() NAS_FONT_MEDIUM=() NAS_FONT_SMALL=()
nas_font_load() {   # nas_font_load big|medium|small
    local ch r0 r1 r2 r3 r4 IFS=$' \t\n'    # callers may have another IFS (00: newline/tab)
    local -n __font="NAS_FONT_${1^^}"
    local def="NAS_FONT_${1^^}_DEF"
    (( ${#__font[@]} > 0 )) && return 0
    while read -r ch r0 r1 r2 r3 r4; do
        [[ -n "$ch" && -n "$r4" ]] || continue
        __font["${ch}0"]="$r0"; __font["${ch}1"]="$r1"; __font["${ch}2"]="$r2"
        __font["${ch}3"]="$r3"; __font["${ch}4"]="$r4"
    done <<<"${!def}"
}

nas_256() {   # 0 if the terminal shows 256 colours
    case "${NAS_BANNER_COLORS:-}" in 256) return 0 ;; 8|16) return 1 ;; esac
    [[ -n "${COLORTERM:-}" ]] && return 0
    # PuTTY, Windows Terminal, macOS and Linux terminal programs all have them,
    # but over SSH some report plain "xterm" (whose terminfo says 8 colours).
    case "${TERM:-}" in
        *256col*|*direct*|xterm|xterm-*|putty*|rxvt-unicode*|alacritty*|kitty*|wezterm*|foot*|vte*|gnome*|konsole*|iterm*|ghostty*) return 0 ;;
    esac
    (( $(tput colors 2>/dev/null || echo 8) >= 256 ))
}

nas_utf8() {   # 0 if the terminal can show block and box-drawing characters
    local cm
    cm="$(locale charmap 2>/dev/null || true)"
    [[ "$cm" == "UTF-8" || "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" == *[Uu][Tt][Ff]-8* || "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" == *[Uu][Tt][Ff]8* ]]
}

# nas_banner_rows big|small TEXT -> the 5 rows of the letters ('#' and '.'),
# one empty column after every character (the shadow's place). Fails on a
# character the font does not have.
nas_banner_rows() {
    local font="$1" text="$2" row i ch line IFS=$' \t\n'
    nas_font_load "$font"
    local -n __f="NAS_FONT_${font^^}"
    for (( row = 0; row < 5; row++ )); do
        line=""
        for (( i = 0; i < ${#text}; i++ )); do
            ch="${text:i:1}"
            [[ "$ch" == " " ]] && ch="_"
            [[ -n "${__f[${ch}${row}]:-}" ]] || return 1
            line+="${__f[${ch}${row}]}."
        done
        printf '%s\n' "$line"
    done
}

# nas_banner_draw COLOR C256 UTF8 ROW0..ROW4: prints the letters and their
# shadow (6 lines). The shadow falls to the lower right: a free cell next to,
# under or diagonally under a block gets the box-drawing line that continues
# the outline (right side: ╗ ║, bottom: ╚ ═ ╝, inner corner: ╔).
nas_banner_draw() {
    local color="$1" c256="$2" utf="$3"
    shift 3
    local -a rows=("$@") ramp=(213 177 141 105 111 117 123) ramp16=("1;35" "1;35" "1;35" "1;34" "1;34" "1;36" "1;36")
    local w="${#1}" blank r c k out cur col prev row span n block="#"
    (( utf )) && block="█"
    blank="$(printf '%*s' "$w" '')"; blank="${blank// /.}"
    rows+=("$blank")
    span=$(( w + 10 )); n="${#ramp[@]}"
    for (( r = 0; r < 5 + utf; r++ )); do     # the 6th row is the shadow's (UTF-8 only)
        row="${rows[r]}"; prev="$blank"
        (( r > 0 )) && prev="${rows[r - 1]}"
        out=""; cur=""
        for (( c = 0; c < w; c++ )); do
            if [[ "${row:c:1}" == "#" ]]; then
                if (( color )); then
                    if (( c256 )); then col="0;38;5;${ramp[(c + 2 * r) * n / span]}"; else col="${ramp16[(c + 2 * r) * n / span]}"; fi
                    [[ "$cur" == "$col" ]] || { out+=$'\e['"${col}m"; cur="$col"; }
                fi
                out+="$block"
                continue
            fi
            if (( ! utf )); then out+=" "; continue; fi
            k=0
            (( c > 0 )) && [[ "${row:c-1:1}" == "#" ]] && k=$((k + 4))
            [[ "${prev:c:1}" == "#" ]] && k=$((k + 2))
            (( c > 0 )) && [[ "${prev:c-1:1}" == "#" ]] && k=$((k + 1))
            if (( k == 0 )); then out+=" "; continue; fi
            if (( color )); then
                if (( c256 )); then col="0;38;5;60"; else col="0;90"; fi
                [[ "$cur" == "$col" ]] || { out+=$'\e['"${col}m"; cur="$col"; }
            fi
            case "$k" in
                4) out+="╗" ;; 5) out+="║" ;; 6|7) out+="╔" ;; 2) out+="╚" ;; 3) out+="═" ;; *) out+="╝" ;;
            esac
        done
        out="${out%"${out##*[! ]}"}"
        if (( color )); then printf '  %s\e[0m\n' "$out"; else printf '  %s\n' "$out"; fi
    done
}

# nas_banner_fit NAME COLUMNS: the largest letters that fit. Sets three variables of
# the function that calls it: full ("NAME NAS"), rows (none: nothing fits) and accent
# (not empty: the letters say NAME alone).
nas_banner_fit() {
    local name="${1^^}" v font text
    local -a try=()
    name="${name//[^A-Z0-9 .-]/}"
    full="${name:+${name} }NAS"
    [[ "$name" == *NAS ]] && full="$name"
    try=("big|${full}" "medium|${full}" "small|${full}")
    if [[ -n "$name" && "$full" != "$name" ]]; then
        try=("big|${full}" "medium|${full}" "big|${name}|accent" "medium|${name}|accent" "small|${full}" "small|${name}|accent")
    fi
    for v in "${try[@]}"; do
        IFS='|' read -r font text accent <<<"$v"
        mapfile -t rows < <(nas_banner_rows "$font" "$text" || true)
        if (( ${#rows[@]} == 5 && ${#rows[0]} + 2 <= $2 )); then return 0; fi
        rows=(); accent=""
    done
}

# nas_banner [NAME] [SUBTITLE]: "NAME NAS" in big letters (NAME default:
# NAS_NAME from nas.conf), then a subtitle.
nas_banner() {
    local sub="${2:-}" full="" cols dot="·" color=0 c256=0 utf=1 accent="" line ca
    local -a rows=()
    cols="${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}"
    [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
    nas_utf8 || { utf=0; dot="-"; }
    sub="${sub//·/${dot}}"
    if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
        color=1
        nas_256 && c256=1
    fi
    nas_banner_fit "${1:-${NAS_NAME:-}}" "$cols"
    if [[ -z "$sub" ]]; then
        sub="network attached storage  ${dot}  OpenMediaVault 8  ${dot}  OpenZFS  ${dot}  Debian 13"
        (( ${#sub} + 4 > cols )) && sub="OpenMediaVault 8  ${dot}  OpenZFS  ${dot}  Debian 13"
    fi
    if (( ${#rows[@]} != 5 )); then
        printf '\n  === %s ===\n  %s\n\n' "$full" "$sub"
        return 0
    fi
    printf '\n'
    nas_banner_draw "$color" "$c256" "$utf" "${rows[@]}"
    if [[ -n "$accent" ]]; then
        line="N  ${dot}  A  ${dot}  S"
        line="$(printf '%*s%s' $(( (${#rows[0]} - ${#line}) / 2 )) '' "$line")"
        if (( c256 )); then ca=$'\e[1;38;5;141m'; else ca=$'\e[1;35m'; fi
        if (( color )); then printf '  %s%s\e[0m\n' "$ca" "$line"; else printf '  %s\n' "$line"; fi
    fi
    if (( color )); then printf '  \e[2m%s\e[0m\n\n' "$sub"; else printf '  %s\n\n' "$sub"; fi
}

# The status under the login banner: host and address, pool, Internet switch,
# phone notifications (only when they are broken), setup progress. Every part
# is optional and quick; a green, yellow or red dot shows what needs attention
# (on a colour terminal). Parts that do not fit on one line go on lines of
# their own.
nas_status_line() {
    local pool h cap free st p ip host cols rc width=0 dotc="●" sep="    "
    local good=$'\e[32m' warn=$'\e[33m' bad=$'\e[1;31m' txt=$'\e[0m' dim=$'\e[2m' off=$'\e[0m'
    local -a parts=() plain=()
    if [[ ! -t 1 || -n "${NO_COLOR:-}" || "${TERM:-dumb}" == "dumb" ]]; then good=""; warn=""; bad=""; txt=""; dim=""; off=""; fi
    nas_utf8 || dotc="*"
    # add LEVEL TEXT: LEVEL good|warn|bad|info
    _nas_part() {
        local c="$dim"
        case "$1" in good) c="$good" ;; warn) c="$warn" ;; bad) c="$bad" ;; esac
        parts+=("${c}${dotc}${off} ${txt}${2}${off}")
        plain+=("${dotc} ${2}")
    }
    host="${HOSTNAME%%.*}"
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)"
    _nas_part info "${host}${ip:+  ${ip}}"
    pool="${POOL_NAME:-${ZFS_POOL:-}}"
    if [[ -n "$pool" ]] && command -v zpool >/dev/null 2>&1; then
        # (read -t: a zpool hung in the kernel ignores even timeout's signals)
        rc=0; read -t 4 -r h cap free < <(timeout 3 zpool list -H -o health,capacity,free "$pool" 2>/dev/null) || rc=$?
        if (( rc == 0 )); then
            # (zpool counts the redundancy of raidz, too; zfs says what files can use)
            if read -t 4 -r p < <(timeout 3 zfs list -H -o available "$pool" 2>/dev/null); then free="$p"; fi
            if [[ "$h" == "ONLINE" ]]; then _nas_part good "pool ${pool} ${h}, ${free} free (${cap} used)"
            else _nas_part bad "pool ${pool} ${h} (zpool status -x), ${free} free"; fi
        elif (( rc > 128 )); then
            _nas_part bad "pool ${pool}: zpool does not answer (a disk hangs? zpool status)"
        else
            _nas_part bad "pool ${pool} NOT IMPORTED"
        fi
    fi
    if command -v nas-firewall >/dev/null 2>&1; then
        st="$(timeout 3 nas-firewall status --brief 2>/dev/null || true)"
        case "$st" in
            *"Internet:  OPEN"*) _nas_part warn "Internet OPEN (nas-internet off)" ;;
            *BLOCKED*)           _nas_part good "Internet blocked" ;;
            *"NOT ACTIVE"*)      _nas_part bad "FIREWALL NOT ACTIVE" ;;
        esac
    fi
    # Phone notifications chosen (step 10), but their server is not running.
    if [[ "${NOTIFY:-}" == "android" || "${NOTIFY:-}" == "iphone" ]] &&
       ! systemctl is-active --quiet ntfy.service 2>/dev/null; then
        _nas_part warn "phone notifications NOT running (nas notify)"
    fi
    if [[ -f /var/lib/nas-setup/state ]] && ! grep -q '^complete=' /var/lib/nas-setup/state 2>/dev/null; then
        _nas_part warn "setup not finished"
    fi
    unset -f _nas_part
    cols="${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}"
    [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
    # as many parts on a line as fit
    local out="" i
    for i in "${!parts[@]}"; do
        if (( width > 0 && width + ${#sep} + ${#plain[i]} + 2 > cols )); then
            printf '  %s\n' "$out"; out=""; width=0
        fi
        if (( width > 0 )); then out+="$sep"; width=$(( width + ${#sep} )); fi
        out+="${parts[i]}"; width=$(( width + ${#plain[i]} ))
    done
    [[ -n "$out" ]] && printf '  %s\n' "$out"
    printf '\n'
}

# Run as a command (nas-banner, nas-banner --login, --text "..."): load the
# settings, then draw.
nas_banner_main() {
    local lib
    for lib in "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/nas-conf.sh" /usr/local/lib/nas-setup/nas-conf.sh; do
        if [[ -r "$lib" ]]; then
            # shellcheck disable=SC1090
            . "$lib"
            # $NAS_CONF, nas.conf next to the scripts, or /etc/nas-setup/nas.conf
            SCRIPT_DIR="$(dirname "$(readlink -f "$lib")")"
            NAS_CONF_FILE="$(nas_conf_find)"
            [[ -n "$NAS_CONF_FILE" ]] && { nas_conf_load "$NAS_CONF_FILE" >/dev/null 2>&1 || true; }
            break
        fi
    done
    [[ -n "${NAS_NAME:-}" ]] || NAS_NAME="${HOSTNAME%%.*}"
    case "${1:-}" in
        --login)
            [[ -e "${HOME:-/root}/.hushlogin" ]] && return 0
            nas_banner
            nas_status_line ;;
        --text) nas_banner "${2:-}" ;;
        --status) nas_status_line ;;
        ""|--show) nas_banner ;;
        -h|--help) awk 'NR >= 3 && /^# ---/ { exit } NR >= 3' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
        *) echo "usage: nas-banner [--login | --status | --text NAME]" >&2; return 2 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -uo pipefail
    nas_banner_main "$@"
fi
