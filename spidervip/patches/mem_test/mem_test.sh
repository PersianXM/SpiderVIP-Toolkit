#!/bin/sh
# mem_test.sh — long memtester run on the receiver (plan receiver-freeze 4.3).
#
# Started only by hand ("اجرای فوری" in the Console); never from the boot hook.
# Runs `memtester SIZE 1` again and again until HOURS have passed, the disable
# flag appears, or it is killed. Every pass is logged with time, uptime and
# boot_id, so a reboot or Oops in the middle shows as an unfinished pass.
# report.json is rewritten after every pass for the Console's report button.

D=${MT_DIR:-/data/mem_test}
PROC=${MT_PROC:-/proc}   # overridable for tests only
BIN=${MT_BIN:-$D/memtester}
LOG=$D/log
REPORT=$D/report.json
FAILS=$D/failures.txt
PIDF=$D/pid
DISABLE=$D/disable

SIZE=256M
HOURS=8
SECONDS_MAX=
[ -f $D/config ] && . $D/config

BOOT=$(cat $PROC/sys/kernel/random/boot_id)
# One copy at a time: a second "run now" while a test runs does nothing.
if [ -e $PIDF ]; then
    set -- $(cat $PIDF)
    [ "$2" = "$BOOT" ] && kill -0 "$1" 2>/dev/null && exit 0
fi
echo "$$ $BOOT" > $PIDF
rm -f $DISABLE

now() { date '+%Y-%m-%d %H:%M:%S'; }
up() { cut -d' ' -f1 $PROC/uptime; }
say() { echo "$(now) up=$(up) $*" >> $LOG; }

START_TS=$(date +%s)
START=$(now)
END_TS=$((START_TS + ${SECONDS_MAX:-$((HOURS * 3600))}))
OK=0
FAIL=0
STATE=running
CHILD=

report() {
    printf '{"kind":"mem_test","state":"%s","size":"%s","hours":%s,"started":"%s","updated":"%s","boot_id":"%s","passes_ok":%s,"passes_failed":%s,"last_failures":"%s"}\n' \
        "$STATE" "$SIZE" "$HOURS" "$START" "$(now)" "$BOOT" "$OK" "$FAIL" \
        "$(tail -n 6 $FAILS 2>/dev/null | tr -d '"\\' | tr '\n' '|')" > $REPORT.tmp && mv $REPORT.tmp $REPORT
}

stop() {
    [ -n "$CHILD" ] && kill $CHILD 2>/dev/null
    STATE=stopped
    say "stopped by hand after ok=$OK failed=$FAIL"
    report
    exit 0
}
trap stop TERM INT

say "start size=$SIZE hours=$HOURS boot=$BOOT memfree=$(grep MemFree $PROC/meminfo 2>/dev/null | tr -s ' ' | cut -d' ' -f2)kB"
report

N=0
while [ "$(date +%s)" -lt "$END_TS" ] && [ ! -e $DISABLE ]; do
    N=$((N + 1))
    say "pass $N begin"
    OUT=$D/pass.out
    nice -n 19 $BIN $SIZE 1 > $OUT 2>&1 &
    CHILD=$!
    wait $CHILD
    RC=$?
    CHILD=
    # memtester redraws progress with backspaces; keep only the readable lines.
    if [ $RC -eq 0 ]; then
        OK=$((OK + 1))
        say "pass $N ok"
    else
        FAIL=$((FAIL + 1))
        say "pass $N FAILED rc=$RC"
        tr '\b' '\n' < $OUT | grep -iE 'FAIL|error|unable|lock' | head -n 40 | sed "s/^/$(now) pass $N: /" >> $FAILS
    fi
    report
done

STATE=done
say "done ok=$OK failed=$FAIL"
report
