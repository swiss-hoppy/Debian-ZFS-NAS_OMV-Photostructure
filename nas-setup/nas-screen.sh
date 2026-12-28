#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# nas-screen.sh: the progress screen of the setup (2026-12_10). Sourced, never
# run, and only by 00-install-all.sh. The steps do not know it: they call
# nas_task, nas_talk and nas_note (nas-conf.sh, "Work and conversation").
#
#     NAS SETUP                                         Step 3 of 10
#     ██████████████████████████████░░░░░░░░░░░░░░░░░░░░░░░░░   55 %
#
#      ✔ Debian and OpenMediaVault
#      ✔ Encrypted storage
#      ▶ Users, folders and apps
#          Downloading PhotoStructure ...                 1 min 12 s
#        Firewall
#        ...
#
# In a window with room for it (29 lines) the name of the NAS stands above, in the
# letters of its banner (nas-banner.sh); so it does above every page.
#
# How it works: one process, the painter, draws the picture; it is a child of 00
# and lives as long as 00. What it draws stands in small files in /run/nas-setup:
#   task   the text of the work (empty: a conversation, nothing is drawn)
#   now    the step, the finished steps, the steps of this run, the log, the name
#   head   the lines on top (banner, title, bar), for the pages of a conversation
#   error  why a script ended (die)
#   lock   nobody draws while a script begins a conversation, and the reverse
# The technical output is in the logs, all of it. If the painter dies, only the
# picture is missing: the setup itself never waits for it.
#
#   screen_begin LOG     the progress screen, if this terminal can show it; else
#                        (or with DETAILS=1) nothing changes: all output visible
#   screen_step NN LOG   the step the picture shows, and its log
#   screen_notes         the page "Please read this", if there are notes
#   screen_failed ...    the page for an end with an error
#   screen_talking       is a conversation on the screen (and no picture)?
#   screen_end           stops the painter, gives the terminal back
#
# Copyright (C) 2026 The nas-setup contributors
# SPDX-License-Identifier: GPL-3.0-or-later
# Free software without any warranty: you may share and change it under the
# GNU General Public License, version 3 or (at your option) any later version.
# See the file LICENSE or <https://www.gnu.org/licenses/>.
# -----------------------------------------------------------------------------

# The steps: number, name, and the usual seconds of work (a test installation on a
# fast line; for the bar only the proportions count).
SCREEN_STEPS=(
    "01|Debian and OpenMediaVault|350"
    "02|Encrypted storage|40"
    "03|Users, folders and apps|240"
    "04|Firewall|15"
    "05|Installer account|5"
    "06|Power saving|5"
    "07|Snapshots|35"
    "08|Admin access|20"
    "09|Disk monitoring|10"
    "10|Phone notifications|5"
)
SCREEN_DIR=/run/nas-setup
SCREEN_PAINTER=""     # process ID of the painter
SCREEN_LOOK=""        # what the terminal can show (screen_look)
SCREEN_NOW=""         # the picture: the current step ("" = all are done) ...
SCREEN_DONE=""        # ... the finished ones (" 01 02 ") ...
SCREEN_LIST=""        # ... and those of this run (" 01 02 ... 10 ")
SCREEN_LATER=0        # 1: the setup was complete before this run (00 sets it)
SCREEN_WORKED=0       # seconds the current step has worked so far
SCREEN_NAME=""        # the name of the NAS ...
SCREEN_BANNER=()      # ... in big letters, line by line (none: no room) ...
SCREEN_BANNER_OF=""   # ... and for which window, terminal and name they are
SCREEN_ROWS=24        # the window (screen_size)
SCREEN_COLS=80

# screen_name NN: the name of a step.
screen_name() {
    local e
    for e in "${SCREEN_STEPS[@]}"; do
        if [[ "${e%%|*}" == "$1" ]]; then e="${e#*|}"; printf '%s' "${e%|*}"; return 0; fi
    done
}

# ------------------------------ Signs and colours -----------------------------

# screen_look: which signs and colours this terminal shows -> SIGN_*, C_*. PuTTY's
# usual font (it calls itself plain "xterm") and the font of the NAS's own screen lack
# some signs; without UTF-8 there are none. Inside tmux the terminal behind it counts,
# which can change; to one without UTF-8 tmux sends an underscore for each sign.
screen_look() {
    local term="${TERM:-}" client="" utf8=1
    if [[ -n "${TMUX:-}" ]]; then
        client="$(tmux display-message -p '#{client_termname} #{client_utf8}' 2>/dev/null || true)"
        utf8="${client##* }"
        client="${client% *}"
        term="${client:-$term}"
    fi
    if [[ "$SCREEN_LOOK" != *utf8* || "$utf8" == 0 ]]; then utf8=0; else utf8=1; fi
    if (( ! utf8 )) || [[ "$term" == vt* ]]; then
        SIGN_OK="x"; SIGN_NOW=">"; SIGN_BAD="!"; SIGN_FULL="#"; SIGN_FREE="."
    elif [[ "$term" == xterm || "$term" == putty* || "$term" == linux ]]; then
        SIGN_OK="√"; SIGN_NOW="►"; SIGN_BAD="x"; SIGN_FULL="█"; SIGN_FREE="░"
    else
        SIGN_OK="✔"; SIGN_NOW="▶"; SIGN_BAD="✘"; SIGN_FULL="█"; SIGN_FREE="░"
    fi
    C_OFF=""; C_BOLD=""; C_DIM=""; C_OK=""; C_BAD=""; C_NOW=""
    C_BANNER=(0 0 "$utf8")   # (colours, 256 of them, UTF-8: see nas_banner_draw)
    [[ -z "${NO_COLOR:-}" ]] || return 0
    C_BANNER=(1 0 "$utf8")
    C_OFF=$'\033[0m'; C_BOLD=$'\033[1m'; C_OK=$'\033[32m'; C_BAD=$'\033[1;31m'
    if [[ "$SCREEN_LOOK" == *256* && "$term" != linux ]]; then
        C_NOW=$'\033[38;5;141m'; C_DIM=$'\033[38;5;245m'   # (the colours of the banner)
        C_BANNER=(1 1 "$utf8")
    else
        C_NOW=$'\033[1;35m'
    fi
}

# --------------------------------- The picture --------------------------------

# screen_size -> SCREEN_ROWS, SCREEN_COLS: the owner's window as it is now.
screen_size() {
    IFS=' ' read -r SCREEN_ROWS SCREEN_COLS < <(stty size <&"$NAS_SCREEN_TTY" 2>/dev/null) || true
    if (( ${SCREEN_ROWS:-0} < 5 || ${SCREEN_COLS:-0} < 40 )); then SCREEN_ROWS=24; SCREEN_COLS=80; fi   # (0 0: unknown)
}

# screen_banner -> SCREEN_BANNER: the name of the NAS in big letters, if the window has
# room for them (6 lines) above the longest page (23 lines); with more room a blank
# line above and below. Drawn again only when something has changed.
screen_banner() {
    local of="${SCREEN_ROWS} ${SCREEN_COLS} ${C_BANNER[*]} ${SCREEN_NAME}" full="" accent="" rows=()
    [[ "$of" != "$SCREEN_BANNER_OF" ]] || return 0
    SCREEN_BANNER_OF="$of"
    SCREEN_BANNER=()
    (( SCREEN_ROWS >= 29 )) || return 0
    mapfile -t SCREEN_BANNER < <(
        set +eu
        # shellcheck source=/dev/null  # a subshell: what it sets stays there
        . "${SCRIPT_DIR}/nas-banner.sh" 2>/dev/null || exit 0
        nas_banner_fit "$SCREEN_NAME" "$SCREEN_COLS"
        (( ${#rows[@]} == 0 )) || nas_banner_draw "${C_BANNER[@]}" "${rows[@]}")
    if (( SCREEN_ROWS >= 31 && ${#SCREEN_BANNER[@]} > 0 )); then SCREEN_BANNER=("" "${SCREEN_BANNER[@]}" ""); fi
}

# screen_keep_head: the lines on top, for the pages of a conversation (nas_talk).
screen_keep_head() {
    printf '%s\n' "${SCREEN_BANNER[@]}" "$SCREEN_HEAD" > "${SCREEN_DIR}/head"
}

# screen_time SECONDS -> "12 s", "1 min 12 s", "1 h 02 min"
screen_time() {
    if (( $1 < 60 )); then
        printf '%d s' "$1"
    elif (( $1 < 3600 )); then
        printf '%d min %02d s' $(( $1 / 60 )) $(( $1 % 60 ))
    else
        printf '%d h %02d min' $(( $1 / 3600 )) $(( $1 % 3600 / 60 ))
    fi
}

# screen_percent: how much of this run is done -> SCREEN_PERCENT. A step has the
# share of its usual time. Within it the bar covers 80 % of the share in that time,
# then it goes on ever slower: it never stands still at its end, and never goes back.
screen_percent() {
    local e n usual all=0 sum=0 w="$SCREEN_WORKED"
    for e in "${SCREEN_STEPS[@]}"; do
        n="${e%%|*}"; usual="${e##*|}"
        [[ "$SCREEN_LIST" == *" $n "* ]] || continue
        all=$(( all + usual ))
        if [[ "$SCREEN_DONE" == *" $n "* ]]; then
            sum=$(( sum + usual * 1000 ))
        elif [[ "$n" != "$SCREEN_NOW" ]]; then
            continue
        elif (( w <= usual )); then
            sum=$(( sum + 800 * w ))
        else
            sum=$(( sum + usual * (1000 - 200 * usual / w) ))
        fi
    done
    # (Full only when all is done: a step can take hundreds of times as long as usual.)
    SCREEN_PERCENT=100
    if [[ -n "$SCREEN_NOW" ]] && (( all > 0 )); then SCREEN_PERCENT=$(( sum / (all * 10) )); fi
    if [[ -n "$SCREEN_NOW" ]] && (( SCREEN_PERCENT > 99 )); then SCREEN_PERCENT=99; fi
}

# screen_head COLUMNS -> SCREEN_HEAD (two lines): the title with "Step 3 of 10" (of
# the steps of this run), and the bar.
screen_head() {
    local IFS=' ' width=$(( $1 - 2 )) right="" n count=0 place=0 full free
    if (( width > 64 )); then width=64; fi
    # shellcheck disable=SC2086  # the numbers of the steps, separated by blanks
    for n in $SCREEN_LIST; do
        count=$(( count + 1 ))
        if [[ "$n" == "$SCREEN_NOW" ]]; then place=$count; fi
    done
    if (( place > 0 && count > 1 )); then right="Step ${place} of ${count}"; fi
    if [[ -z "$SCREEN_NOW" ]]; then right="Finished"; fi
    screen_percent
    count=$(( width - 9 ))
    n=$(( count * SCREEN_PERCENT / 100 ))
    printf -v full '%*s' "$n" ''
    printf -v free '%*s' $(( count - n )) ''
    printf -v SCREEN_HEAD '  %sNAS SETUP%s%*s\n  %s%s%s%s%s  %3d %%' \
        "$C_BOLD" "$C_OFF" $(( width - 11 )) "$right" \
        "$C_NOW" "${full// /$SIGN_FULL}" "$C_OFF$C_DIM" "${free// /$SIGN_FREE}" "$C_OFF" "$SCREEN_PERCENT"
}

# screen_picture TASK SECONDS [HINT ...] -> SCREEN_LINES: the banner, the head, the steps
# of this run and the hints below them. A low window has no banner; it loses the hints
# next, then the steps far away from the current one.
screen_picture() {
    local task="$1" secs="$2" IFS=' ' width e n name time room first=0 at=0 lines=()
    shift 2
    screen_banner
    screen_head "$SCREEN_COLS"
    width=$(( SCREEN_COLS - 2 ))
    if (( width > 64 )); then width=64; fi
    for e in "${SCREEN_STEPS[@]}"; do
        n="${e%%|*}"; name="${e#*|}"; name="${name%|*}"
        [[ "$SCREEN_LIST" == *" $n "* ]] || continue
        if [[ "$n" == "$SCREEN_NOW" ]]; then
            at=${#lines[@]}
            lines+=("   ${C_NOW}${SIGN_NOW}${C_OFF} ${C_BOLD}${name}${C_OFF}")
            time="$(screen_time "$secs")"
            task="${task:0:$(( width - 13 - ${#time} ))}"
            printf -v e '       %s ...%*s%s%s%s' "$task" $(( width - 11 - ${#task} - ${#time} )) '' "$C_DIM" "$time" "$C_OFF"
            lines+=("$e")
        elif [[ "$SCREEN_DONE" == *" $n "* ]]; then
            lines+=("   ${C_OK}${SIGN_OK}${C_OFF} ${name}")
        else
            lines+=("     ${C_DIM}${name}${C_OFF}")
        fi
    done
    if [[ -z "$SCREEN_NOW" ]]; then
        at=${#lines[@]}
        lines+=("   ${C_NOW}${SIGN_NOW}${C_OFF} ${C_BOLD}${task}${C_OFF} ...")
    fi
    # (the banner, the head, a blank line, and the last line stays free)
    room=$(( SCREEN_ROWS - 4 - ${#SCREEN_BANNER[@]} ))
    if (( ${#lines[@]} + 1 + $# <= room )); then
        lines+=("")
        for e in "$@"; do lines+=("  ${C_DIM}${e:0:$(( SCREEN_COLS - 3 ))}${C_OFF}"); done
    elif (( ${#lines[@]} > room )); then
        first=$(( room > 1 ? at - 1 : at ))
        if (( first + room > ${#lines[@]} )); then first=$(( ${#lines[@]} - room )); fi
        if (( first < 0 )); then first=0; fi
        lines=("${lines[@]:first:room}")
    fi
    SCREEN_LINES=("${SCREEN_BANNER[@]}" "${SCREEN_HEAD%%$'\n'*}" "${SCREEN_HEAD#*$'\n'}" "" "${lines[@]}")
}

# screen_draw: SCREEN_LINES onto the terminal, in one go. No line breaks (the
# terminal is raw while a step runs, and bash would write line by line): every line
# is addressed and cleared to its end, so nothing flickers and nothing stays behind.
screen_draw() {
    local out=$'\033[?25l\033[?7l' i
    for (( i = 0; i < ${#SCREEN_LINES[@]}; i++ )); do
        out+=$'\033['"$(( i + 1 ));1H${SCREEN_LINES[i]}"$'\033[K'
    done
    out+=$'\033['"$(( i + 1 ));1H"$'\033[J\033[?7h'
    printf '%s' "$out" >&"$NAS_SCREEN_TTY"
}

# --------------------------------- The painter --------------------------------

# screen_read_now: what 00 wrote about the step (screen_step) -> SCREEN_NOW ...
screen_read_now() {
    { read -r SCREEN_NOW; IFS= read -r SCREEN_DONE; IFS= read -r SCREEN_LIST; IFS= read -r SCREEN_LOG
      IFS= read -r SCREEN_HINT; IFS= read -r SCREEN_NAME; } < "${SCREEN_DIR}/now"
}

# screen_painter: looks five times a second whether the text changed, and draws then,
# at least once a second. Ends when 00 is gone, or its terminal.
screen_painter() {
    local task="" text up last=0 since=0 tick=0 now="" new nap log="" size="" seen=0 quiet=0 asks="" line=""
    local IFS=$' \t\n' lock hints=()
    set +eu +o pipefail
    trap - EXIT
    exec {nap}<> <(:)   # nothing ever comes from here: a pause without a process
    while kill -0 "$$" 2>/dev/null; do
        read -r -t 0.2 -u "$nap" _
        IFS= read -r text < "${SCREEN_DIR}/task"
        read -r up _ < /proc/uptime
        up="${up%.*}"
        if [[ -z "$text" ]]; then task=""; last="$up"; continue; fi
        if [[ "$text" != "$task" ]]; then
            if [[ -z "$task" ]]; then last="$up"; fi   # (a conversation is no work)
            task="$text"; since="$up"
        elif (( up == tick )); then
            continue
        fi
        tick="$up"
        new="$(< "${SCREEN_DIR}/now")"
        if [[ "$new" != "$now" ]]; then
            if [[ "${new%%$'\n'*}" != "${now%%$'\n'*}" ]]; then SCREEN_WORKED=0; fi
            now="$new"
            screen_read_now
            screen_look
            # The log by its name only once, while it is new (see nas_task).
            if [[ -n "$log" ]]; then exec {log}<&-; log=""; fi
            if [[ -n "$SCREEN_LOG" ]]; then { exec {log}< "$SCREEN_LOG"; } 2>/dev/null || log=""; fi
            seen="$up"; size=""
        fi
        SCREEN_WORKED=$(( SCREEN_WORKED + up - last )); last="$up"
        # A program that asks something stands still behind an unfinished line that
        # ends like a question. After two silent minutes the last line is shown anyway.
        if [[ -n "$log" ]]; then
            new="$(stat -L -c %s "/dev/fd/${log}" 2>/dev/null)"
            if [[ "$new" != "$size" ]]; then
                size="$new"; seen="$up"; quiet=0; asks=""; line=""
            elif (( quiet == 1 && up - seen >= 120 )); then
                quiet=2
                line="$(tail -c 1000 "/dev/fd/${log}" 2>/dev/null | screen_clean | tail -n 1)"
            elif (( ! quiet && up - seen >= 15 )); then
                quiet=1
                asks="$(tail -c 1000 "/dev/fd/${log}" 2>/dev/null | screen_clean | tail -n 1)"
                if [[ -z "$(tail -c 1 "/dev/fd/${log}" 2>/dev/null)" || ! "$asks" =~ (\?|:|\]|\)|>|[Ee][Nn][Tt][Ee][Rr].*|[Kk]ey.*)[[:space:]]*$ ]]; then asks=""; fi
            fi
        fi
        if [[ -n "$asks" ]]; then
            hints=("A program seems to wait for an answer. Its last line:" "  ${asks}" "Type the answer (it is not shown), or just press Enter.")
        elif [[ -n "$line" ]]; then
            hints=("Nothing new for $(screen_time $(( up - seen ))). That can be normal; the last line was:" "  ${line}")
        else
            hints=("Nothing to do for you now. The setup asks when it needs you.")
            [[ -z "$SCREEN_HINT" ]] || hints+=("$SCREEN_HINT")
        fi
        [[ -z "$SCREEN_LOG" ]] || hints+=("Technical details: ${SCREEN_LOG}")
        screen_size
        screen_picture "$task" $(( up - since )) "${hints[@]}"
        exec {lock}>> "${SCREEN_DIR}/lock" || return
        flock -w 5 "$lock"
        # (A conversation can have begun in the meantime, or the next step.)
        IFS= read -r text < "${SCREEN_DIR}/task"
        if [[ "$(< "${SCREEN_DIR}/now")" != "$now" ]]; then
            tick=0
        elif [[ -n "$text" ]]; then
            screen_keep_head
            screen_draw 2>/dev/null || return
        fi
        exec {lock}>&-
    done
}

# screen_clean: a log on stdin, as plain text: of a line that was written over again
# and again (a percentage) its last state, no control characters, no empty lines, not
# the lines of "script" itself.
screen_clean() {
    LC_ALL=C sed -E 's/\r+$//; s/.*\r//; s/\x1b\][^\x07]*\x07//g; s/\x1b\[[0-9;?]*[ -/]*[@-~]//g; s/\x1b[()].//g; s/\t/    /g; s/[[:cntrl:]]//g' |
        grep -avE '^[[:space:]]*$|^Script (started|done) on ' || true
}

# ---------------------------------- For 00 ------------------------------------

# screen_begin: the progress screen, unless DETAILS=1 or the terminal cannot show it.
# After the lock of the setup is taken, and with 00's own log in LOG.   screen_begin LOG
screen_begin() {
    local size
    [[ "${DETAILS:-0}" == "0" && -t 0 && -t 1 && -t 2 ]] || return 0
    case "${TERM:-dumb}" in dumb|unknown) return 0 ;; esac
    size="$(stty size 2>/dev/null || true)"
    if [[ -n "$size" && "$size" != "0 0" ]] && (( ${size% *} < 14 || ${size#* } < 60 )); then
        log "This window is too small for the progress screen (${size#* } columns, ${size% *} lines); everything is shown as it comes."
        return 0
    fi
    # (The output of a step goes straight into its log: on a full disk the first line
    # that does not fit would end the step.)
    size="$(df -Pk "${1%/*}" 2>/dev/null | awk 'NR == 2 { print $4 }' || true)"
    if [[ "$size" =~ ^[0-9]+$ ]] && (( size < 51200 )); then
        warn "Only $(( size / 1024 )) MiB free for the logs (${1%/*}): make room first. Without a progress screen everything is shown as it comes."
        return 0
    fi
    rm -rf -- "$SCREEN_DIR"
    install -d -m 0700 "$SCREEN_DIR" && : > "${SCREEN_DIR}/task" && : > "${SCREEN_DIR}/head" && : > "${SCREEN_DIR}/now" || return 0
    (umask 077; : >> "$1") || return 0
    exec {NAS_SCREEN_TTY}>&1
    NAS_SCREEN="$SCREEN_DIR"
    NAS_SCREEN_LOG="$1"
    nas_screen_begin
    [[ -n "$NAS_SCREEN" ]] || return 0
    SCREEN_LOOK="$(
        # shellcheck source=/dev/null  # a subshell: what it sets stays there
        . "${SCRIPT_DIR}/nas-banner.sh" 2>/dev/null || exit 0
        if nas_utf8; then printf 'utf8 '; fi
        if nas_256; then printf '256'; fi)"
    screen_look
    # (9: the lock of the setup. A painter that outlives a killed 00 for a moment
    # must not hold it.)
    screen_painter < /dev/null > /dev/null 2>&1 9>&- &
    SCREEN_PAINTER=$!
}

# screen_step NN LOG [HINT]: the step that the picture shows from now on ("": all are
# done), and the log with its output. The steps of this run: those that are not done
# yet, and those done in it (after a complete setup), else all.
screen_step() {
    local n list=" "
    [[ -n "$NAS_SCREEN" ]] || return 0
    SCREEN_NOW="$1"; SCREEN_DONE=" "
    for n in "${STEPS[@]}"; do
        if step_done "$n"; then SCREEN_DONE+="$n "; fi
        if (( ! SCREEN_LATER )) || [[ "$SCREEN_LIST" == *" $n "* ]] || ! step_done "$n"; then list+="$n "; fi
    done
    SCREEN_LIST="$list"
    SCREEN_NAME="${NAS_NAME:-${HOSTNAME%%.*}}"
    { printf '%s\n' "$SCREEN_NOW" "$SCREEN_DONE" "$SCREEN_LIST" "$2" "${3:-}" "$SCREEN_NAME"; } > "${SCREEN_DIR}/now.new"
    SCREEN_WORKED=0
    screen_size
    screen_banner
    screen_head "$SCREEN_COLS"
    # (Under a lock: the painter must not put the bar of an older picture over this one.)
    ( flock -w 5 9 || true; mv -f "${SCREEN_DIR}/now.new" "${SCREEN_DIR}/now"; screen_keep_head ) 9>>"${SCREEN_DIR}/lock"
}

# screen_notes: the page "Please read this": warnings and things to do by hand that
# came up while the setup worked. A long list goes over several pages. They stay on
# the disk until they have been shown, also over a restart.
screen_notes() {
    local note used=0 n notes=()
    [[ -s "$NAS_NOTES" ]] || return 0
    if [[ -z "$NAS_SCREEN" ]]; then   # (a run with the picture was cut off at that page)
        echo
        nas_wrap < "$NAS_NOTES"
        rm -f -- "$NAS_NOTES"
        return 0
    fi
    # (a note ends with an empty line; the same one twice is shown once)
    mapfile -t -d $'\001' notes < <(awk 'BEGIN { RS = ""; ORS = "\001" } !seen[$0]++' "$NAS_NOTES")
    nas_talk "Please read this"
    for note in "${notes[@]}"; do
        note="$(nas_wrap "    " "  ${C_BAD}!${C_OFF} " <<< "$note")"
        n="$(grep -c '' <<< "$note")"
        if (( used > 0 && used + n > 16 )); then
            nas_enter
            nas_talk "Please read this"
            used=0
        fi
        printf '%s\n\n' "$note"
        used=$(( used + n + 1 ))
    done
    nas_enter
    rm -f -- "$NAS_NOTES"
}

# screen_talking: does the screen show a conversation, and not the picture?
screen_talking() {
    [[ -n "$NAS_SCREEN" && -z "$(cat "${NAS_SCREEN}/task" 2>/dev/null)" ]]
}

# screen_failed TITLE LOG [DESCRIPTOR]: why it ended - what the script said last (die),
# at what it worked, the last lines of its log (through its descriptor: see nas_task).
# After work this is a page of its own, and what was to be read before it comes first;
# an end in a conversation belongs to what stands there: then it goes below it.
screen_failed() {
    local title="$1" logf="$2" from="${3:+/dev/fd/$3}" task="" msg free text="" lines said=0
    msg="$(cat "${NAS_SCREEN}/error" 2>/dev/null || true)"
    title="${C_BAD}${SIGN_BAD} ${title}${C_OFF}"
    if screen_talking; then
        nas_visible
        printf '\n  %s\n\n' "$title"
    else
        IFS= read -r task < "${NAS_SCREEN}/task" || true
        screen_notes
        nas_talk "$title"
    fi
    if [[ -n "$task" ]]; then text="  It was busy with: ${task}"$'\n\n'; fi
    if [[ -n "$msg" ]]; then text+="$(nas_wrap "  " <<< "$msg")"$'\n\n'; fi
    free="$(df -Pk / 2>/dev/null | awk 'NR == 2 { print $4 }' || true)"
    if [[ "$free" =~ ^[0-9]+$ ]] && (( free < 200000 )); then
        text+="  The disk Debian runs on is full ($(( free / 1024 )) MiB free): make room first."$'\n\n'
    fi
    printf '%s' "$text"
    # (What 00 says itself needs no technical lines.)
    if [[ -n "$task" && ( -z "$msg" || "$logf" != "$LOG_FILE" ) ]]; then
        # The message stands above already, with all its lines: not once more. Without one
        # the log can hold the reason. As many lines as fit (3 to 8): the head, the title
        # and what 00 adds below need 11.
        if [[ -n "$msg" ]]; then said="$(grep -c '[^[:space:]]' <<< "$msg" || true)"; else echo "  It ended without naming a reason."; fi
        lines=$(( SCREEN_ROWS - ${#SCREEN_BANNER[@]} - 11 - $(grep -c '' <<< "${text%$'\n'}") ))
        lines=$(( lines > 8 ? 8 : lines < 3 ? 3 : lines ))
        echo "  The last lines of the technical log:"
        tail -c 5000 -- "${from:-$logf}" 2>/dev/null | screen_clean |
            awk -v said="$said" 'said > 0 && /\] ERROR: / { skip = said } skip > 0 { skip--; next } 1' |
            tail -n "$lines" | fold -s -w 68 | tail -n "$lines" | sed -e 's/^/    /'
        echo
    fi
    echo "  Everything it did: ${logf}"
}

# screen_end: the painter is gone, the terminal as before, all output visible. For
# the end of 00, however it comes, and before it starts another program in its place.
screen_end() {
    [[ -n "$NAS_SCREEN" ]] || return 0
    if [[ -n "$SCREEN_PAINTER" ]]; then
        kill -KILL "$SCREEN_PAINTER" 2>/dev/null || true
        wait "$SCREEN_PAINTER" 2>/dev/null || true
        SCREEN_PAINTER=""
    fi
    if (( NAS_WORKING )); then
        exec >&"$NAS_OUT_FD" 2>&"$NAS_ERR_FD" {NAS_OUT_FD}>&- {NAS_ERR_FD}>&-
        NAS_WORKING=0
    fi
    stty "$NAS_STTY" <&"$NAS_TTY_FD" 2>/dev/null || true
    printf '\033[0m\033[?7h\033[?25h' 2>/dev/null || true
    NAS_SCREEN=""
    rm -rf -- "$SCREEN_DIR"
}
