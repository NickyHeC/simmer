#!/bin/bash
# Every guard path, dry run, with assertions. Changes nothing on the Mac: the guard prints each action instead of
# running it, keeps its state in a scratch dir, and (with --job-names) sees only this test's own dummy jobs.
# Needs a C compiler (Xcode command line tools) for the dummy jobs.   bash tests/dry-run.sh
set -u -o pipefail
cd "$(dirname "$0")/.."
G="$PWD/guard.sh"
work="$(mktemp -d)"; state="${TMPDIR:-/tmp}/simmer-dry"
pass=0 fail=0 pids=""
cleanup() { for p in $pids; do kill -CONT "$p" 2>/dev/null; pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$work" "$state"; }
trap cleanup EXIT

ok()  { pass=$((pass + 1)); echo "ok    $1"; }
bad() { fail=$((fail + 1)); echo "FAIL  $1"; echo "$2" | sed 's/^/      /'; }
has()    { if echo "$out" | grep -qE "$2"; then ok "$1"; else bad "$1" "$out"; fi; }
hasnot() { if echo "$out" | grep -qE "$2"; then bad "$1" "$out"; else ok "$1"; fi; }
look() { out="$(bash "$G" --dry-run --job-names lwtestjob --therm "" --flag on --battery 70 --source battery \
                --transcripts 3 --idle-minutes 0 --lid open --pressure Nominal "$@" 2>&1)"; }
reset() { rm -rf "$state"; }

# Dummy jobs: lwtestjob sleeps; lwtestjob-with-child runs a child named lwtestkid through system().
printf '#include <unistd.h>\n#include <stdlib.h>\nint main(int c,char**v){sleep(c>1?atoi(v[1]):600);return 0;}\n' >"$work/s.c"
mkdir -p "$work/a" "$work/b"
cc -o "$work/a/lwtestjob" "$work/s.c" && cc -o "$work/lwtestkid" "$work/s.c" || { echo "no C compiler"; exit 2; }
printf '#include <stdlib.h>\nint main(){return system("%s/lwtestkid 600");}\n' "$work" >"$work/p.c"
cc -o "$work/b/lwtestjob" "$work/p.c"

echo "# trips and limits (no jobs)"
reset; look;                                         has "cool, on battery 70%: no trip" 'look done'; hasnot "  and nothing ends it" 'TRIP|DONE'
reset; look --battery 15;                            has "battery 15% on battery: trip" 'TRIP: battery 15%'; has "  and it sleeps" 'would: pmset sleepnow'; has "  after sleep is turned back on" 'would: pmset -a disablesleep 0'
reset; look --battery 10 --source ac;                hasnot "battery 10% on AC: no trip" 'TRIP'
reset; look --pressure Trapping;                     has "thermal Trapping: trip" 'TRIP: thermal pressure Trapping'
reset; look --pressure Sleeping;                     has "thermal Sleeping: trip" 'TRIP: thermal pressure Sleeping'
reset; for i in 1 2 3 4; do look --pressure Heavy; done; hasnot "Heavy 4 looks: no trip yet" 'TRIP'
look --pressure Heavy;                               has "Heavy 5th look: trip" 'TRIP: thermal pressure Heavy for 5'
reset; look --pressure Heavy; look --pressure Moderate; look --pressure Heavy; hasnot "Heavy streak resets on Moderate" 'TRIP'
reset; look --therm "Thermal warning level set to 1"; has "pmset therm warning level: trip" 'TRIP: pmset therm'
reset; look --therm "CPU_Speed_Limit = 100";        hasnot "CPU speed limit 100: no trip" 'TRIP'
reset; look --therm "CPU_Speed_Limit = 70";         has "CPU speed limit 70: trip" 'TRIP: pmset therm'
reset; look --flag expired;                          has "expired flag: removed" 'flag expired; removing it'
reset; look --flag off;                              hasnot "flag off: nothing set" 'disablesleep 1'

echo "# local budget for heavy work"
reset; look --battery 80 --source ac;                has "lid open, cool, on AC: budget full" 'budget=full'
reset; look --lid closed --battery 80;               has "lid closed: budget light" 'budget=light'
reset; look --pressure Moderate --battery 80;        has "Moderate: budget light" 'budget=light'
reset; look --battery 45;                            has "battery 45%: budget light" 'budget=light'
reset; look --battery 20;                            has "battery 20%: budget none" 'budget=none'
reset; look --pressure Heavy --battery 80;           has "Heavy: budget none" 'budget=none'
reset; look --flag off --lid closed --pressure Heavy; has "simmer off: budget full" 'budget=full'

echo "# done: sleep once all work has finished"
reset; look --transcripts 0 --idle-minutes 40;       has "no transcript, no job, idle 40m: done and sleep" 'DONE: .*' ; has "  and it sleeps" 'would: pmset sleepnow'
reset; look --transcripts 1 --idle-minutes 40;       hasnot "a transcript moved: not done" 'DONE'
reset; look --transcripts 0 --idle-minutes 5;        hasnot "input 5 minutes ago: not done" 'DONE'

"$work/a/lwtestjob" 600 & A=$!; sleep 1.2
"$work/b/lwtestjob" & B=$!; sleep 1.2
"$work/a/lwtestjob" 600 & C=$!; sleep 0.5
pids="$A $B $C"; K="$(pgrep -P "$B" | head -1)"
reset; look --transcripts 0 --idle-minutes 40;       hasnot "jobs running, otherwise quiet: not done" 'DONE'

echo "# scheduler: lid closed (jobs A oldest, B with child $K, C newest)"
reset; look --lid closed
has "lid closed: display off" 'would: pmset displaysleepnow'
for p in $A $B $K $C; do has "lid closed: pid $p at background priority" "would: taskpolicy -b -p $p\$"; done
look --lid closed;                                   hasnot "lid closed again: no repeat" 'taskpolicy -b'
look --lid open;                                     has "lid open: priority restored" "would: taskpolicy -B -p $A\$"

echo "# scheduler: hot, one job at a time, oldest first"
reset; look --pressure Heavy
hasnot "Heavy: oldest job A keeps running" "kill -STOP $A\$"
has "Heavy: job B paused" "would: kill -STOP $B\$"; has "  with its child" "would: kill -STOP $K\$"
has "Heavy: job C paused" "would: kill -STOP $C\$"
look --pressure Heavy;                               hasnot "Heavy again: nothing paused twice" 'kill -STOP'
look --pressure Moderate;                            has "Moderate: B resumes first" "resuming job $B"; hasnot "  and C waits" "kill -CONT $C\$"
look --pressure Moderate;                            has "Moderate: then C" "resuming job $C"
look --pressure Moderate;                            hasnot "Moderate: nothing left to resume" 'resuming'
look --pressure Unknown --lid closed >/dev/null
look --pressure Heavy; look --battery 12;            has "trip with jobs paused: resumes them first" "would: kill -CONT $C\$"; has "  then sleeps" 'pmset sleepnow'
reset; look --pressure Heavy; look --flag off;       has "simmer off with jobs paused: resumes them" "would: kill -CONT $B\$"

echo "# $pass passed, $fail failed"
[ "$fail" = 0 ]
