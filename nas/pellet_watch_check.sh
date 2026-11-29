#!/bin/bash
# pellet_watch_check.sh - keep "pellet_watch.py --serve" running on a Synology NAS.
#
# Run every 5 minutes from DSM Task Scheduler (as root):
#     bash /volume1/scripts/pellet_watch/pellet_watch_check.sh
# Start or restart it (the Boot-up task and manual restarts use this too, so
# there is only one way of starting it):
#     bash /volume1/scripts/pellet_watch/pellet_watch_check.sh --start
#
# Each check: is the --serve process running, and does its page answer
# (http://127.0.0.1:PORT/health, which also reports a stalled minute logger)?
# If not, it restarts it, logs why to pellet_watch_restarts.log, and emails at
# most once an hour through pellet_watch's own email settings.
# It only watches and restarts; it never touches heating, ecobee or boiler settings.

DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$DIR/pellet_watch.py"
LOG="$DIR/pellet_watch_restarts.log"          # human-readable, trimmed
TIMES="$DIR/pellet_watch_check.times"         # one epoch per restart, trimmed
MAILED="$DIR/pellet_watch_check.mailed"       # mtime = last email
LOCK="$DIR/pellet_watch_check.lock"
# The --serve process, whatever the Python binary is called (python3,
# /usr/bin/python3.8, ...); a shell whose command line merely mentions it
# doesn't start with a python binary, so it never matches.
PATTERN='^[^ ]*python[0-9.]* [^ ]*pellet_watch[.]py --serve'

GRACE=${PW_CHECK_GRACE:-120}        # leave a copy started this recently alone
BOOT_GRACE=${PW_CHECK_BOOT_GRACE:-180}  # skip checks this soon after boot
RECHECK=${PW_CHECK_RECHECK:-15}     # wait before calling it down
MAIL_EVERY=3600                     # at most one email an hour
KEEP_LINES=200
export PATH="$PATH:/usr/bin:/bin:/usr/sbin:/sbin"   # same python3 as the tasks

now() { date +%s; }
stamp() { date '+%Y-%m-%d %H:%M:%S'; }

# --- lock: one check or start at a time ------------------------------------
get_lock() {                        # $1 = seconds to wait
    local waited=0
    while ! mkdir "$LOCK" 2>/dev/null; do
        local age=$(( $(now) - $(stat -c %Y "$LOCK" 2>/dev/null || now) ))
        if [ "$age" -gt 600 ]; then  # left behind by a killed run
            rm -rf "$LOCK"; continue
        fi
        [ "$waited" -ge "$1" ] && return 1
        sleep 1; waited=$((waited + 1))
    done
    trap 'rm -rf "$LOCK"' EXIT
    return 0
}

pids() {                            # PIDs of --serve copies, read from /proc
    local d c                       # (DSM has pkill but no pgrep)
    for d in /proc/[0-9]*; do
        [ -r "$d/cmdline" ] || continue
        c=$(tr '\0' ' ' < "$d/cmdline" 2>/dev/null) || continue
        [[ $c =~ $PATTERN ]] && echo "${d#/proc/}"
    done
}

start_serve() {                     # the Boot-up task's three lines, plus a
    pkill -f "$PATTERN"             # forced stop for a copy that ignores the
    sleep 2                         # normal one (a frozen process would keep
    if [ -n "$(pids)" ]; then       # the port and block the new copy)
        pkill -9 -f "$PATTERN"
        sleep 1
    fi
    setsid nohup python3 "$SCRIPT" --serve >/dev/null 2>&1 &
}

if [ "$1" = "--start" ]; then
    get_lock 30 || echo "pellet_watch_check: another check is running; starting anyway"
    start_serve
    echo "pellet_watch --serve started"
    exit 0
fi

get_lock 0 || exit 0                 # a check is already running

uptime_s() { cut -d. -f1 /proc/uptime; }
[ "$(uptime_s)" -lt "$BOOT_GRACE" ] && exit 0   # let the Boot-up task start it

age_of() {                          # seconds since process $1 started
    local start clk
    start=$(awk '{print $22}' "/proc/$1/stat" 2>/dev/null) || return 1
    [ -n "$start" ] || return 1
    clk=$(getconf CLK_TCK 2>/dev/null || echo 100)
    echo $(( $(uptime_s) - start / clk ))
}
port() {
    local p
    p=$(python3 "$SCRIPT" --serve-port 2>/dev/null | tail -n 1)
    case "$p" in ''|*[!0-9]*) echo 8765 ;; *) echo "$p" ;; esac
}
health() {                          # prints the HTTP code; 000 = no answer
    curl -s -o /dev/null -m 10 -w '%{http_code}' "http://127.0.0.1:$1/health"
}

reason=""
list=$(pids)
count=$(printf '%s\n' "$list" | grep -c .)
if [ "$count" -eq 0 ]; then
    sleep "$RECHECK"                # maybe the Boot-up task is mid-restart
    [ -z "$(pids)" ] && reason="not running"
elif [ "$count" -gt 1 ]; then
    reason="$count copies running"
else
    age=$(age_of "$list") || age=0
    [ "$age" -lt "$GRACE" ] && exit 0
    P=$(port)
    code=$(health "$P")
    if [ "$code" = "000" ] || [ "$code" = "503" ]; then
        sleep "$RECHECK"
        code=$(health "$P")
    fi
    case "$code" in
        000) reason="not answering (no reply on port $P within 10 s)" ;;
        503) reason="minute logger stalled" ;;
    esac
fi
[ -z "$reason" ] && exit 0           # healthy

# --- restart, log, email -----------------------------------------------------
start_serve
P=${P:-$(port)}
result="STILL DOWN (no answer within 30 s)"
for i in 1 2 3 4 5 6 7 8 9 10; do   # back up = the page answers again
    sleep 3
    code=$(health "$P")
    if [ "$code" = "200" ] || [ "$code" = "404" ]; then result="back up"; break; fi
done
line="$(stamp)  restarted: $reason - $result"
echo "$line"
echo "$line" >> "$LOG"
tail -n "$KEEP_LINES" "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
now >> "$TIMES"
tail -n 50 "$TIMES" > "$TIMES.tmp" && mv "$TIMES.tmp" "$TIMES"

cutoff=$(( $(now) - 3600 ))
recent=$(awk -v c="$cutoff" '$1 >= c' "$TIMES" | wc -l)
last_mail=$(stat -c %Y "$MAILED" 2>/dev/null || echo 0)
if [ $(( $(now) - last_mail )) -ge "$MAIL_EVERY" ]; then
    subject="Pellet watch restarted ($reason)"
    {
        echo "pellet_watch --serve was restarted at $(stamp): $reason. Result: $result."
        echo
        if [ "$recent" -gt 3 ]; then
            echo "WARNING: it has restarted $recent times in the last hour, so it may be"
            echo "crashing repeatedly. Check the script and its settings file."
            echo
        fi
        echo "Recent restarts (from $LOG):"
        tail -n 10 "$LOG"
        echo
        echo "This check emails at most once an hour."
    } | python3 "$SCRIPT" --send-mail "$subject" >/dev/null 2>&1 && touch "$MAILED"
fi
exit 0
