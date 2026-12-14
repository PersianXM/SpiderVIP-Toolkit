#!/bin/sh
# audio_watch.sh - on-box auto recovery for the audio-output freeze.
#
# The freeze seen on 2026-11-02 and 2026-11-09: the AO driver lock stays
# taken, audio DMA stops, the demux audio channel fills, and the demux then
# stops reading the TS input. Only a reboot clears it. This script reboots
# the box only when all three signs agree:
#   1. the aiao (audio DMA) interrupt count has not moved for STALL_SEC
#   2. the kernel log shows "call HI_DVB_DMX_GetTSBuffer failed"
#   3. demux RAM port 128 is at least PORT_FULL_PCT percent full
# Menus, channel changes and standby stop audio DMA but never fill the
# port, so they do not trigger it.
#
# Signs 2 and 3 exist only for satellite (DVB) channels: IPTV does not go
# through the demux port, so an AO freeze during IPTV never showed them
# (2026-11-18: picture and sound froze, no reboot). A second trigger works
# for any source: audio DMA stopped for STALL_SEC and /proc/msp/avplay00
# could not be read on AV_CHECKS checks in a row (the read failed with
# "Resource temporarily unavailable" or was still blocked after 2 s). Every
# avplay00 read in the 2026-11-02 and 2026-11-09 freezes failed that way,
# while about 3900 healthy reads (PLAY, STOP and PAUSE, DVB and IPTV) never
# did. Menus and channel changes leave avplay00 readable, so they still do
# not trigger it. AW_AV_CHECKS=0 turns this trigger off.
#
# Safety: no action in the first MIN_UPTIME seconds after boot. After
# MAX_STREAK auto reboots in a row it only logs, so a box that freezes
# right after every boot cannot loop forever. "In a row" means each boot
# started from this script's own reboot: a normal power-off or reboot in
# between, or RESET_UPTIME of healthy running, starts the count again.
# touch $D/disable to turn it off. It never changes drivers, settings or
# g_service.
#
# It also sets kernel.panic to PANIC_SEC. The vendor kernel panics on a soft
# lockup or a 120 s hung task but has kernel.panic=0, so a panic leaves the
# box frozen with no picture, network or remote until the power is cut.
# With PANIC_SEC the kernel reboots by itself that many seconds after a
# panic. The value is not saved: every boot starts at 0 until this script
# runs again. AW_PANIC_SEC=0 leaves it alone.
#
# It also keeps the kernel log in $D/kmsg. dmesg holds only about 5 s on
# this box, because the USB gadget prints about 13 lines a second, so a
# kernel fault at the start of a freeze is gone before anyone looks. In
# both audio freezes one player thread was missing from the process, which
# fits a thread killed by a kernel fault while it held the AO lock; the
# saved log is there to show that fault. AW_KMSG_KEEP=0 turns it off.
#
# Kernel Oops: the freeze of 2026-11-10 began with an Oops in an AO ioctl
# (AO_Track_GetDelayMs). The thread died holding the AO lock and the three
# signs above only agreed 74 s later. An Oops sets bit 128 in
# kernel.tainted, so when that bit appears while this script runs it saves
# the evidence and reboots at once, without waiting for the three signs and
# without the MIN_UPTIME wait. The MAX_STREAK limit still applies. An Oops
# from before this script started is only logged. AW_OOPS_REBOOT=0 turns
# the reboot off; the Oops is then only logged.
#
# Unanswered Power key (evidence; reboot only as below): a healthy box
# logs "PM: suspend entry" about 8 s after the Power key and goes to
# standby. On 2026-11-18 and 2026-12-11 the player app hung (probably on
# IPTV) and ignored Power for an hour, while the kernel, audio DMA and
# this script kept running, so none of the triggers above fired and
# nothing was saved before the owner cut the power. When a Power key in
# the saved kernel log is still unanswered POWER_WAIT seconds later (no
# suspend line after it, and this script still alive), a hang_*.txt
# snapshot is saved: player threads with their state, CPU time sampled
# twice, wchan and syscall, avplay00, sound0, demux and the kernel log.
# At most one per POWER_GAP seconds; the last HANG_KEEP are kept.
# AW_POWER_KEYS="" turns it off.
#
# Reboot on that hang (owner's decision 2026-12-14): on 2026-12-14 the
# hang came on a DVB channel. One player thread, with far more CPU time
# than the idle workers, sat in sem_wait() with no timeout on a semaphore
# that was never posted; the same thread did the same on 2026-11-10. So
# after the snapshot the script looks for a player thread that waits on a
# futex, has at least HANG_MIN_TICKS of CPU time, and has not used one
# tick in HANG_CONFIRM seconds. If one is found and the Power key is still
# unanswered, it reboots, within the same MAX_STREAK limit. Without such a
# thread it only logs. AW_HANG_REBOOT=0 turns the reboot off.

D=${AW_DIR:-/data/audio_watch}
PROC=${AW_PROC:-/proc}
INTERVAL=${AW_INTERVAL:-10}
STALL_SEC=${AW_STALL_SEC:-60}
MIN_UPTIME=${AW_MIN_UPTIME:-600}
RESET_UPTIME=${AW_RESET_UPTIME:-1800}
MAX_STREAK=${AW_MAX_STREAK:-3}
PORT_FULL_PCT=${AW_PORT_FULL_PCT:-90}
REBOOT=${AW_REBOOT:-reboot_box}
DMESG=${AW_DMESG:-dmesg}
PANIC_SEC=${AW_PANIC_SEC:-10}
KMSG=${AW_KMSG:-/dev/kmsg}
KMSG_KEEP=${AW_KMSG_KEEP:-3000}
OOPS_REBOOT=${AW_OOPS_REBOOT:-1}
OOPS_WAIT=${AW_OOPS_WAIT:-3}
AV_CHECKS=${AW_AV_CHECKS:-2}
AV_CAT=${AW_AV_CAT:-cat}
# Codes as the kernel prints them in "conversion key [0x...]", separated by |.
POWER_KEYS=${AW_POWER_KEYS-0x0af559a6}
POWER_WAIT=${AW_POWER_WAIT:-30}
POWER_GAP=${AW_POWER_GAP:-120}
HANG_KEEP=${AW_HANG_KEEP:-6}
HANG_REBOOT=${AW_HANG_REBOOT:-1}
HANG_CONFIRM=${AW_HANG_CONFIRM:-20}
HANG_MIN_TICKS=${AW_HANG_MIN_TICKS:-1000}

# Keep running after the Telnet session that started it closes.
trap '' HUP

mkdir -p "$D"
[ -e "$D/disable" ] && exit 0
# One copy per boot. The boot id keeps a stale pid from the last boot,
# now reused by another process, from looking like a running copy.
boot=$(cat "$PROC/sys/kernel/random/boot_id" 2>/dev/null)
if [ -e "$D/pid" ]; then
    set -- $(cat "$D/pid")
    if [ "$2" = "$boot" ] && kill -0 "$1" 2>/dev/null; then
        exit 0
    fi
fi
echo "$$ $boot" > "$D/pid"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') up=$(cut -d' ' -f1 "$PROC/uptime") $*" >> "$D/log"
    if [ "$(wc -c < "$D/log")" -gt 65536 ]; then
        tail -n 200 "$D/log" > "$D/log.tmp" && mv "$D/log.tmp" "$D/log"
    fi
}

reboot_box() {
    touch "$D/pending"
    sync
    /sbin/reboot -f
    sleep 60
    echo b > "$PROC/sysrq-trigger"
}

uptime_s() {
    cut -d. -f1 "$PROC/uptime"
}

# 128 once the kernel has had an Oops since boot (the D taint bit), else 0.
oops_bit() {
    t=$(cat "$PROC/sys/kernel/tainted" 2>/dev/null)
    echo $(( ${t:-0} & 128 ))
}

aiao_count() {
    awk '/aiao/ { print $2 + $3 + $4 + $5 }' "$PROC/interrupts"
}

# /proc/msp reads can block forever on a wedged player, so read in the
# background and use whatever arrived after 2 s.
port_used_pct() {
    rm -f "$D/port"
    ( grep -E '^ *128 ' "$PROC/msp/demux_port" > "$D/port" 2>/dev/null & )
    sleep 2
    sed -n 's/.*(\([0-9]*\)%).*/\1/p' "$D/port" 2>/dev/null | head -n 1
}

# Prints ok, eagain, blocked or other for one read of avplay00. A read that
# is still blocked is never started again on top of itself: while $D/avbusy
# exists the answer is blocked.
avplay_state() {
    if [ -e "$D/avbusy" ]; then
        echo blocked
        return
    fi
    rm -f "$D/av"
    : > "$D/avbusy"
    ( $AV_CAT "$PROC/msp/avplay00" > /dev/null 2> "$D/av.err"
      echo "$?" > "$D/av"
      rm -f "$D/avbusy" ) </dev/null >/dev/null 2>&1 &
    sleep 2
    if [ ! -e "$D/av" ]; then
        echo blocked
    elif [ "$(cat "$D/av")" = 0 ]; then
        echo ok
    elif grep -q 'temporarily unavailable' "$D/av.err" 2>/dev/null; then
        echo eagain
    else
        echo other
    fi
}

# Every kernel line except the gadget noise goes to $D/kmsg, written line
# by line so nothing is lost when the box reboots. The last KMSG_KEEP lines
# stay there and the ones before them in kmsg.old. /dev/kmsg gives each
# reader its own position, so klogd and dmesg lose nothing. The tap stops by
# itself once $D/tap no longer holds this copy's pid (reinstall or remove).
klog_tap() {
    echo "$$" > "$D/tap"
    (
        trap '' HUP
        while [ "$(cat "$D/tap" 2>/dev/null)" = "$$" ]; do
            cat "$KMSG" 2>/dev/null | awk -v f="$D/kmsg" -v t="$D/tap" -v me="$$" \
                -v keep="$KMSG_KEEP" -v n="$(cat "$D/kmsg" 2>/dev/null | wc -l)" '
                NR % 200 == 0 { cur = ""; getline cur < t; close(t); if (cur != me) exit }
                /service gadget|gservice_ts_thread/ { next }
                {
                    print >> f; close(f)
                    if (++n >= keep) { system("mv \"" f "\" \"" f ".old\""); n = 0 }
                }'
            sleep 5
        done
    ) </dev/null >/dev/null 2>&1 &
}

save_evidence() {
    f="$D/event_$(date +%Y%m%d_%H%M%S).txt"
    {
        echo "uptime $(cat "$PROC/uptime")"
        cat "$D/port" 2>/dev/null
        grep -E 'aiao|dmx|dwc_otg' "$PROC/interrupts"
        ( grep -E '^ +0 ' "$PROC/msp/demux_chanbuf" 2>/dev/null & ); sleep 1
        $DMESG | tail -n 40
        # A kernel fault sets the D bit (128) in tainted. A healthy player
        # has four playback threads; both freezes so far had three.
        echo "tainted $(cat "$PROC/sys/kernel/tainted" 2>/dev/null)"
        echo "avplay00 $avs (unreadable $unread checks in a row)"
        P=$(pidof bianbiang 2>/dev/null)
        if [ -n "$P" ]; then
            echo "bianbiang=$P $(grep Threads "$PROC/$P/status" 2>/dev/null)"
            for t in "$PROC/$P"/task/*; do
                echo "T ${t##*/} $(cat "$t/wchan" 2>/dev/null) $(cat "$t/syscall" 2>/dev/null)"
            done
        fi
        ( cat "$PROC/msp/*adsp" 2>/dev/null & ); sleep 1
        # sound0 uses the same SND_0 card pointer that was bad in the Oops
        # of 2026-11-10, and takes no AO lock. A normal printout means the
        # pointer in memory is good again; no printout and a second Oops in
        # the kmsg below means it stayed bad. That Oops only kills this cat.
        echo "--- sound0"
        ( ( cat "$PROC/msp/sound0"; echo "sound0 exit=$?" ) 2>&1 & ); sleep 2
        echo "--- kmsg"
        cat "$D/kmsg.old" "$D/kmsg" 2>/dev/null | tail -n 400
    } > "$f" 2>&1
    ls -t "$D"/event_*.txt 2>/dev/null | sed -n '6,$p' | while read -r old; do rm -f "$old"; done
}

# Kernel time (us since boot) of the last Power key in this boot's part of
# the saved kernel log that no "PM: suspend" line followed; empty if none.
# The tap writes each boot from time 0, so a drop in time starts a new boot.
last_power_us() {
    cat "$D/kmsg.old" "$D/kmsg" 2>/dev/null | awk -F, -v keys="$POWER_KEYS" '
        /^[0-9]+,[0-9]+,[0-9]+,/ {
            t = $3 + 0
            if (t + 1000000 < prev) p = ""
            prev = t
            if ($0 ~ /PM: suspend/) p = ""
            else if ($0 ~ /conversion key \[/ && match($0, "\\[(" keys ")\\]")) p = t
        }
        END { print p }'
}

# The process table of the player, twice 2 s apart: state and CPU ticks
# (utime stime) per thread, so a spinning or stuck thread shows.
thread_sample() {
    for t in "$PROC/$1"/task/*; do
        s=$(cat "$t/stat" 2>/dev/null)
        s=${s#*) }
        set -- $s
        echo "S ${t##*/} $1 ${12} ${13} $(cat "$t/comm" 2>/dev/null)"
    done
}

save_hang() {
    f="$D/hang_$(date +%Y%m%d_%H%M%S).txt"
    {
        echo "power key at up=$1 s unanswered; now uptime $(cat "$PROC/uptime")"
        echo "loadavg $(cat "$PROC/loadavg" 2>/dev/null)"
        echo "tainted $(cat "$PROC/sys/kernel/tainted" 2>/dev/null)"
        grep -E 'aiao|dmx|vdec|dwc_otg|ir' "$PROC/interrupts"
        P=$(pidof bianbiang 2>/dev/null)
        if [ -n "$P" ]; then
            echo "bianbiang=$P $(grep -E 'Threads|State|VmRSS' "$PROC/$P/status" 2>/dev/null | tr '\n' ' ')"
            echo "--- threads (tid state utime stime name), sample 1"
            thread_sample "$P"
            sleep 2
            echo "--- sample 2"
            thread_sample "$P"
            echo "--- wchan syscall"
            for t in "$PROC/$P"/task/*; do
                echo "T ${t##*/} $(cat "$t/wchan" 2>/dev/null) $(cat "$t/syscall" 2>/dev/null)"
            done
        fi
        echo "--- processes"
        ps -ef 2>/dev/null || ps
        # /proc/msp reads can block on a wedged player: background, 2 s.
        echo "--- avplay00"
        ( ( $AV_CAT "$PROC/msp/avplay00"; echo "avplay00 exit=$?" ) 2>&1 & ); sleep 2
        echo "--- sound0"
        ( ( cat "$PROC/msp/sound0"; echo "sound0 exit=$?" ) 2>&1 & ); sleep 2
        echo "--- demux"
        ( grep -E '^ *128 ' "$PROC/msp/demux_port" 2>/dev/null & )
        ( grep -E '^ +0 ' "$PROC/msp/demux_chanbuf" 2>/dev/null & ); sleep 1
        echo "--- kmsg"
        cat "$D/kmsg.old" "$D/kmsg" 2>/dev/null | tail -n 300
    } > "$f" 2>&1
    ls -t "$D"/hang_*.txt 2>/dev/null | sed -n "$((HANG_KEEP + 1)),\$p" | while read -r old; do rm -f "$old"; done
    echo "$f"
}

# "tid ticks" for each player thread that waits on a futex and has at
# least HANG_MIN_TICKS of CPU time (utime + stime).
futex_threads() {
    fp=$1
    for t in "$PROC/$fp"/task/*; do
        [ "$(cat "$t/wchan" 2>/dev/null)" = futex_wait_queue_me ] || continue
        s=$(cat "$t/stat" 2>/dev/null)
        s=${s#*) }
        set -- $s
        n=$(( ${12:-0} + ${13:-0} ))
        [ "$n" -ge "$HANG_MIN_TICKS" ] && echo "${t##*/} $n"
    done
}

# Prints the tid of a player thread stuck on a futex: listed by
# futex_threads now and HANG_CONFIRM seconds later with the same CPU time.
stuck_thread() {
    sp=$(pidof bianbiang 2>/dev/null)
    [ -n "$sp" ] || return 0
    a=$(futex_threads "$sp")
    [ -n "$a" ] || return 0
    sleep "$HANG_CONFIRM"
    b=$(futex_threads "$sp")
    echo "$a" | B="$b" awk '
        BEGIN { n = split(ENVIRON["B"], L, "\n"); for (i = 1; i <= n; i++) s[L[i]] = 1 }
        NF == 2 && ($0 in s) { print $1; exit }'
}

# The pending mark is left only by our own reboot. Without it the last
# boot ended normally, so earlier auto reboots no longer count as in a row.
if [ -e "$D/pending" ]; then
    rm -f "$D/pending"
    streak=$(cat "$D/streak" 2>/dev/null)
    streak=${streak:-0}
else
    streak=0
    echo 0 > "$D/streak"
fi
# The clock is not set yet this early in a boot, so every boot logs the same
# date here. The boot id tells one boot from the next.
log "start streak=$streak boot=${boot%%-*}"
if [ "$PANIC_SEC" != 0 ]; then
    old=$(cat "$PROC/sys/kernel/panic" 2>/dev/null)
    echo "$PANIC_SEC" > "$PROC/sys/kernel/panic" 2>/dev/null
    log "kernel.panic $old -> $(cat "$PROC/sys/kernel/panic" 2>/dev/null)"
fi
if [ "$KMSG_KEEP" != 0 ] && [ -e "$KMSG" ]; then
    klog_tap
    log "kernel log tap on"
fi
oops=$(oops_bit)
[ "$oops" = 0 ] || log "kernel Oops already in tainted at start, not acting on it"
rm -f "$D/avbusy"
prev=""
stalled=0
held=0
unread=0
avs=-
healthy_logged=0
# A Power key from before this copy started (a reinstall mid-boot) is not
# news: mark it handled.
power_done=$(last_power_us)
power_last=""
while :; do
    sleep "$INTERVAL"
    up=$(uptime_s)
    if [ "$healthy_logged" = 0 ] && [ "$up" -ge "$RESET_UPTIME" ] && [ "$streak" != 0 ]; then
        streak=0
        echo 0 > "$D/streak"
        healthy_logged=1
        log "healthy run, streak reset"
    fi
    if [ "$oops" = 0 ] && [ "$(oops_bit)" != 0 ]; then
        oops=128
        tainted=$(cat "$PROC/sys/kernel/tainted" 2>/dev/null)
        if [ "$OOPS_REBOOT" = 0 ]; then
            log "kernel Oops (tainted=$tainted), reboot on Oops is off"
        elif [ "$streak" -ge "$MAX_STREAK" ]; then
            log "kernel Oops (tainted=$tainted) but $streak auto reboots in a row, not rebooting"
        else
            streak=$((streak + 1))
            echo "$streak" > "$D/streak"
            # Give the tap time to store the whole Oops text.
            sleep "$OOPS_WAIT"
            save_evidence
            log "kernel Oops (tainted=$tainted), rebooting, streak=$streak"
            $REBOOT
            exit 0
        fi
    fi
    if [ -n "$POWER_KEYS" ]; then
        pk=$(last_power_us)
        if [ -n "$pk" ] && [ "$pk" != "$power_done" ]; then
            pk_s=$((pk / 1000000))
            if [ $((up - pk_s)) -ge "$POWER_WAIT" ]; then
                power_done=$pk
                if [ -z "$power_last" ] || [ $((up - power_last)) -ge "$POWER_GAP" ]; then
                    power_last=$up
                    hf=$(save_hang "$pk_s")
                    log "power key at up=$pk_s unanswered, saved ${hf##*/}"
                    if [ "$HANG_REBOOT" != 0 ]; then
                        st=$(stuck_thread)
                        if [ -z "$st" ]; then
                            log "power hang: no stuck player thread, not rebooting"
                        elif [ -z "$(last_power_us)" ]; then
                            log "power hang: suspend came after all, not rebooting"
                        elif [ "$streak" -ge "$MAX_STREAK" ]; then
                            log "power hang (thread $st stuck) but $streak auto reboots in a row, not rebooting"
                        else
                            streak=$((streak + 1))
                            echo "$streak" > "$D/streak"
                            log "power hang confirmed (thread $st stuck ${HANG_CONFIRM}s), rebooting, streak=$streak"
                            $REBOOT
                            exit 0
                        fi
                    fi
                fi
            fi
        fi
    fi
    ai=$(aiao_count)
    if [ -n "$ai" ] && [ "$ai" = "$prev" ]; then
        stalled=$((stalled + INTERVAL))
    else
        stalled=0
        held=0
        unread=0
    fi
    prev=$ai
    [ "$stalled" -ge "$STALL_SEC" ] || continue
    [ "$held" = 0 ] || continue
    [ "$up" -ge "$MIN_UPTIME" ] || continue
    why=""
    if $DMESG | grep -q 'GetTSBuffer failed'; then
        pct=$(port_used_pct)
        [ "${pct:-0}" -ge "$PORT_FULL_PCT" ] && why="port=$pct%"
    fi
    if [ "$AV_CHECKS" != 0 ]; then
        avs=$(avplay_state)
        case "$avs" in
            eagain|blocked) unread=$((unread + 1)) ;;
            *) unread=0 ;;
        esac
        [ -z "$why" ] && [ "$unread" -ge "$AV_CHECKS" ] && why="avplay00=$avs x$unread"
    fi
    [ -n "$why" ] || continue
    if [ "$streak" -ge "$MAX_STREAK" ]; then
        log "freeze confirmed (aiao=$ai $why) but $streak auto reboots in a row, not rebooting"
        held=1
        continue
    fi
    streak=$((streak + 1))
    echo "$streak" > "$D/streak"
    save_evidence
    log "freeze confirmed (aiao=$ai stalled=${stalled}s $why), rebooting, streak=$streak"
    $REBOOT
    exit 0
done
