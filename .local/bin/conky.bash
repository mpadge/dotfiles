#!/usr/bin/env bash
# Show outstanding tasks on the desktop with conky. Drawing is done by
# conky.lua, where fonts, colours and panel shapes are set.
#
# Usage: conky.bash [stop]
#
# The task files are read from $TASKS_PATH, or the current directory if that is
# unset and it holds a daily.md. conky.lua is found next to this file.
#
# Panels for today, tomorrow, this week and this month are shown, one above the
# other.
#
# Calling it again replaces the window it opened before; other conky instances
# are left alone. The display re-reads the task files every REFRESH seconds.

set -euo pipefail
export LC_ALL=C.UTF-8

WIDTH=580   # of the window, in pixels, at most
HEIGHT=1370 # of the window, at most; panels taller than the window are scaled
            # down to fit. A smaller screen reduces both.
GAP=50      # between the window and the edges of the screen
REFRESH=30  # seconds between re-reading the task files

self=$(readlink -f "${BASH_SOURCE[0]}")
dir=$(dirname "$self") # where the scripts are
data=${TASKS_PATH:-}
if [[ -z $data && -f daily.md ]]; then data=$PWD; fi
# BASE_PATH is set in .bashrc, so it is missing when started from a window
# manager session; fall back to its usual value.
if [[ -z $data ]]; then data=${BASE_PATH:-/data/mega}/obsidian/mpadge/tasks; fi
export TASKS_PATH=$data
conf="${XDG_RUNTIME_DIR:-/tmp}/conky-tasks-$UID.conf"
log="${conf%.conf}.log"

usage() {
    echo "Usage: ${0##*/} [stop]" >&2
}

# Size of the primary monitor as "WIDTH HEIGHT", or nothing if unknown.
screen_size() {
    xrandr --current 2>/dev/null | awk '
        / connected/ && match($0, /[0-9]+x[0-9]+\+[0-9]+\+[0-9]+/) {
            split(substr($0, RSTART, RLENGTH), g, /[x+]/)
            if (/ primary / || !found) { w = g[1]; h = g[2] }
            found = 1
            if (/ primary /) exit
        }
        END { if (found) print w, h }'
}

# Print one line per "## " heading (H<tab>heading) and per open or part-done
# checkbox item (I<tab>indent<tab>state<tab>text), joining wrapped lines.
parse() {
    awk '
        function flush() {
            if (text != "") printf "I\t%d\t%s\t%s\n", indent, state, text
            text = ""
        }
        /^## / { flush(); print "H\t" substr($0, 4); next }
        /^[ \t]*([-*]|[0-9]+\.) \[.\] / {
            flush()
            match($0, /^[ \t]*/); lead = RLENGTH
            match($0, /\[.\] /); state = substr($0, RSTART + 1, 1)
            if (state == " " || state == "~") {
                indent = (lead > 0)
                text = substr($0, RSTART + RLENGTH)
            }
            next
        }
        /^[ \t]+[^ \t]/ && text != "" { sub(/^[ \t]+/, ""); text = text " " $0; next }
        { flush() }
        END { flush() }
    ' "$1" | sed -E \
        -e 's/\[([^][]*)\]\([^)]*\)/\1/g' \
        -e 's/<(https?:[^>]*)>/\1/g' \
        -e 's/\*\*//g' -e 's/`//g'
}

# Rows read by conky.lua: P = panel title, H = date or period and time estimate
# for the title bar, N = note and I = task. A task state of "!" means overdue.
# Rewrite the dates in a heading as DD Mon, without years.
short_dates() {
    local text=$1 iso
    while [[ $text =~ [0-9]{4}-[0-9]{2}-[0-9]{2} ]]; do
        iso=${BASH_REMATCH[0]}
        text=${text//$iso/$(date -d "$iso" '+%d %b')}
    done
    local m='(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*'
    sed -E \
        -e "s/\\b([0-9]{1,2})–([0-9]{1,2}) $m/\\1 \\3–\\2 \\3/g" \
        -e "s/\\b([0-9]{1,2}) $m/\\1 \\2/g" \
        -e "s/\\b([0-9]) $m/0\\1 \\2/g" \
        -e "s/\\b$m [0-9]{4}\\b/\\1/g" <<<"$text"
}

heading() {
    printf 'H\t%s\n' "$(short_dates "$1")"
}

note() {
    printf 'N\t%s\n' "$1"
}

# Classify a heading relative to the requested period: past, now, future or
# nothing (a section that does not belong to any period).
classify() {
    local mode=$1 h=$2 target=$3 key="" start end year

    case $mode in
    daily | tomorrow)
        [[ $h =~ [0-9]{4}-[0-9]{2}-[0-9]{2} ]] && key=${BASH_REMATCH[0]}
        ;;
    weekly)
        year=$(date -d "$target" +%G)
        if [[ $h =~ ^Week\ ([0-9]+) ]]; then
            # A high week number seen in January belongs to the year before.
            local week=$((10#${BASH_REMATCH[1]}))
            local now=$((10#$(date -d "$target" +%V)))
            ((week - now > 26)) && year=$((year - 1))
            ((now - week > 26)) && year=$((year + 1))
            key=$(printf '%d-%02d' "$year" "$week")
            target=$(date -d "$target" +%G-%V)
        elif [[ $h =~ ([0-9]{1,2}\ [A-Z][a-z]+)\ to\ ([0-9]{1,2}\ [A-Z][a-z]+) ]]; then
            # A date range such as "21 December to 5 January".
            local from=${BASH_REMATCH[1]} to=${BASH_REMATCH[2]}
            year=$(date -d "$target" +%Y)
            start=$(date -d "$from $year" +%F)
            end=$(date -d "$to $year" +%F)
            if [[ $start > $end ]]; then # spans the new year
                if ((10#${target:5:2} > 6)); then
                    end=$(date -d "$to $((year + 1))" +%F)
                else
                    start=$(date -d "$from $((year - 1))" +%F)
                fi
            fi
            if [[ $target < $start ]]; then
                echo future
            elif [[ $target > $end ]]; then
                echo past
            else
                echo now
            fi
            return
        fi
        ;;
    monthly)
        if [[ $h =~ ^([A-Z][a-z]+)\ ([0-9]{4}) ]]; then
            key=$(date -d "1 ${BASH_REMATCH[1]} ${BASH_REMATCH[2]}" +%Y-%m)
            target=${target:0:7}
        fi
        ;;
    esac

    if [[ -z $key ]]; then
        echo nothing
    elif [[ $key < $target ]]; then
        echo past
    elif [[ $key > $target ]]; then
        echo future
    else
        echo now
    fi
}

# Write the conky text for one mode to stdout.
render() {
    local mode=$1 skip=${2:-} today target file title
    today=${CONKY_TODAY:-$(date +%F)} # CONKY_TODAY is for testing
    target=$today

    case $mode in
    daily) file=daily.md title="TODAY" ;;
    tomorrow)
        file=daily.md title="TOMORROW"
        target=$(date -d "$today +1 day" +%F)
        ;;
    weekly) file=weekly.md title="THIS WEEK" ;;
    monthly) file=monthly.md title="THIS MONTH" ;;
    esac

    printf 'P\t%s\n' "$title"

    if [[ ! -r $data/$file ]]; then
        note "Cannot read $file"
        return
    fi

    local -a heads=() class=() items=()
    local type rest n=-1
    while IFS=$'\t' read -r type rest; do
        if [[ $type == H ]]; then
            n=$((n + 1))
            heads[n]=$rest
            class[n]=$(classify "$mode" "$rest" "$target")
            items[n]=""
        elif ((n >= 0)); then
            items[n]+="$rest"$'\n'
        fi
    done < <(parse "$data/$file")

    # Sections to show: the current one, or failing that the next one.
    local i current=-1 next=-1
    for ((i = 0; i <= n; i++)); do
        [[ ${class[i]} == now ]] && ((current < 0)) && current=$i
        [[ ${class[i]} == future ]] && ((next < 0)) && next=$i
    done

    local shown=0
    tasks() {
        local i=$1 overdue=${2:-} indent state text
        while IFS=$'\t' read -r indent state text; do
            if [[ -n $text ]]; then
                printf 'I\t%s\t%s\t%s\n' "$indent" "${overdue:-$state}" "$text"
                shown=1
            fi
        done <<<"${items[i]}"
    }

    local show=-1
    if ((current >= 0)); then
        show=$current
        heading "${heads[show]}"
    elif ((next >= 0)) && [[ -z $skip || ${heads[next]} != *"$skip"* ]]; then
        show=$next
        heading "Next: ${heads[show]}"
    elif [[ $mode == daily || $mode == tomorrow ]]; then
        heading "$(date -d "$target" '+%a %F')"
    fi

    # Unfinished tasks from earlier periods are still outstanding.
    if [[ $mode != tomorrow ]]; then
        for ((i = 0; i <= n; i++)); do
            if [[ ${class[i]} == past ]]; then tasks "$i" '!'; fi
        done
    fi
    if ((show >= 0)); then tasks "$show"; fi

    if ((!shown)); then
        if ((show >= 0)); then
            note "All done."
        else
            note "Nothing planned in $file for this period."
        fi
    fi
}

# All panels, from the top. If today has no section, the next one is not
# repeated when it is tomorrow's.
render_all() {
    local today
    today=${CONKY_TODAY:-$(date +%F)}
    render daily "$(date -d "$today +1 day" +%F)"
    render tomorrow
    render weekly
    render monthly
}

start() {
    if ! command -v conky >/dev/null; then
        echo "conky is not installed (sudo pacman -S conky)" >&2
        exit 1
    fi

    # Fit the window to the screen, leaving a gap at each edge.
    local width=$WIDTH height=$HEIGHT sw sh
    read -r sw sh < <(screen_size) || true
    if [[ -n ${sw:-} && -n ${sh:-} ]]; then
        ((sw - 2 * GAP < width)) && width=$((sw - 2 * GAP))
        ((sh - 2 * GAP < height)) && height=$((sh - 2 * GAP))
    fi

    # Stop first: a running conky reloads as soon as its config changes.
    stop
    cat >"$conf" <<EOF
conky.config = {
    background = false,
    update_interval = 1,
    double_buffer = true, -- avoids flicker on each redraw
    no_buffers = true,

    alignment = 'top_right',
    gap_x = $GAP,
    gap_y = $GAP,
    minimum_width = $width,
    maximum_width = $width,
    minimum_height = $height,
    border_inner_margin = 0,
    border_outer_margin = 0,

    use_xft = true, -- avoids a warning about conky's own default font
    font = 'Inter Nerd Font Propo:size=10',

    own_window = true,
    own_window_type = 'desktop', -- stays below other windows, on every tag
    own_window_class = 'Conky', -- picom's default rules draw no shadow for this
    own_window_color = '#00000000',
    draw_borders = false,
    draw_outline = false,
    draw_shades = false,
    draw_graph_borders = false,
    border_width = 0,
    own_window_hints = 'undecorated,below,sticky,skip_taskbar,skip_pager',

    lua_load = '$dir/conky.lua',
    lua_draw_hook_post = 'tasks_draw',
}

-- Must not be empty, or a desktop window is left blank with double_buffer on.
conky.text = [[ ]]
EOF

    TASKS_SCRIPT=$self TASKS_REFRESH=$REFRESH \
        setsid -f conky -c "$conf" >"$log" 2>&1

    lower_window
}

# Put the window below all others. The window manager ignores 'override'
# windows, including their 'below' hint, so this has to be done directly. Also
# stop picom drawing a shadow, which shows as a grey line round the window.
lower_window() {
    local id=""
    for _ in {1..50}; do
        id=$(xwininfo -root -children |
            awk '/\("Conky" "Conky"\)/ { print $1; exit }')
        [[ -n $id ]] && xwininfo -id "$id" | grep -q IsViewable && break
        sleep 0.1
    done
    if [[ -z $id ]]; then
        echo "conky.bash: conky window not found; see $log" >&2
        return 1
    fi

    python3 -I - "$id" <<'PY'
import ctypes, sys

x11 = ctypes.CDLL("libX11.so.6")
x11.XOpenDisplay.restype = ctypes.c_void_p
display = ctypes.c_void_p(x11.XOpenDisplay(None))
x11.XLowerWindow(display, ctypes.c_ulong(int(sys.argv[1], 16)))
x11.XCloseDisplay(display)
PY

    if command -v xprop >/dev/null; then
        xprop -id "$id" -f _COMPTON_SHADOW 32c -set _COMPTON_SHADOW 0
    fi
}

stop() {
    local pattern="^conky -c $conf\$"
    pkill -u "$UID" -f -- "$pattern" || return 0
    # Wait for it to exit.
    for _ in {1..50}; do
        pgrep -u "$UID" -f -- "$pattern" >/dev/null || return 0
        sleep 0.1
    done
}

if (($# > 1)); then
    usage
    exit 2
fi
if [[ ${1:-} != stop && ! -f $data/daily.md ]]; then
    echo "conky.bash: no daily.md in '$data' (set TASKS_PATH)" >&2
    exit 1
fi

case ${1:-} in
"") start ;;
stop) stop ;;
--render) render_all ;; # used by conky.lua
-h | --help) usage ;;
*)
    usage
    exit 2
    ;;
esac
