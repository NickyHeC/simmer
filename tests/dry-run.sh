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
is()     { if [ "$out" = "$2" ]; then ok "$1"; else bad "$1" "$out"; fi; }
look() { out="$(bash "$G" --dry-run --job-names lwtestjob --therm "" --flag on --battery 70 --source battery \
                --transcripts 3 --idle-minutes 0 --lid open --pressure Nominal --memory normal --auto off --recent 0 \
                --sleep-disabled 0 "$@" 2>&1)"; }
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
reset; look --memory warn --battery 80 --source ac;  has "memory warn: budget light" 'budget=light'; has "  and status says memory=warn" 'memory=warn'
reset; look --memory critical --battery 80 --source ac; has "memory critical: budget none" 'budget=none'; hasnot "  and no trip" 'TRIP'
reset; look --memory unknown --battery 80 --source ac; has "memory unknown: budget full" 'budget=full'

echo "# simmer budget reads the guard's last look: one word and its exit code; --why adds the reason"
# The real command, its two root paths pointed at this dry run's scratch state.
sed -e "s#/Library/Application Support/simmer#$state#" -e "s#/Library/LaunchDaemons#$work#" simmer >"$work/simmer"
budget() { touch "$work/simmer.guard.plist" "$state/guard.sh"; chmod +x "$state/guard.sh"
           out="$(bash "$work/simmer" budget "$@")"; out="$out, exit $?"; }
reset; look --memory warn; budget;                   is "memory warn: plain budget is the one word" 'light, exit 1'
budget --why;                                        is "  --why gives the reason" 'light: memory warn, exit 1'
reset; look --pressure Heavy --memory critical; budget --why; is "Heavy and memory critical: none, the first reason" 'none: thermal Heavy, exit 2'
reset; look --pressure Moderate --memory critical --lid closed; budget --why; is "  a worse reason replaces a lighter one" 'none: memory critical, exit 2'
reset; look --battery 80 --source ac; budget --why;  is "nothing limits it: full, no reason" 'full, exit 0'

echo "# done: sleep once all work has finished"
reset; look --transcripts 0 --idle-minutes 40;       has "no transcript, no job, idle 40m: done and sleep" 'DONE: .*' ; has "  and it sleeps" 'would: pmset sleepnow'
reset; look --transcripts 1 --idle-minutes 40;       hasnot "a transcript moved: not done" 'DONE'
reset; look --transcripts 0 --idle-minutes 5;        hasnot "input 5 minutes ago: not done" 'DONE'
reset; look --transcripts 0 --idle-minutes 10;       has "default quiet is 10 minutes: done at 10" 'DONE: .*for 10m'
reset; look --transcripts 0 --idle-minutes 9;        hasnot "  not at 9" 'DONE'
reset; look --transcripts 0 --idle-minutes 40 --quiet-setting 45; hasnot "quiet set to 45: not done at 40" 'DONE'
reset; look --transcripts 0 --idle-minutes 45 --quiet-setting 45; has "  done at 45" 'DONE: .*for 45m'
reset; look --transcripts 0 --idle-minutes 900 --quiet-setting never; hasnot "quiet never: no done-sleep, however long" 'DONE'; has "  and status says never" 'quiet=never'
reset; look --transcripts 0 --idle-minutes 900 --quiet-setting never --battery 10; has "quiet never still trips on battery" 'TRIP: battery'
reset; look --transcripts 0 --idle-minutes 900 --quiet-setting never --pressure Trapping; has "  and on heat" 'TRIP: thermal'
reset; look --transcripts 0 --idle-minutes 900 --quiet-setting bogus; has "a bad setting is ignored: default 10" 'DONE: .*for 10m'

echo "# auto: arm with work and the lid open, turn on when the lid closes"
A0="--flag off --auto on"
reset; look $A0 --recent 2;                          has "work running, lid open: armed" 'armed: pmset -a disablesleep 1'
reset; look --flag off --auto off --recent 2;       hasnot "auto off: never arms" 'disablesleep 1'
reset; look $A0 --recent 0;                          hasnot "no work: not armed" 'disablesleep 1'
reset; look $A0 --recent 2 --battery 10;             hasnot "battery 10%: not armed" 'disablesleep 1'
reset; look $A0 --recent 2 --pressure Heavy;         hasnot "Heavy: not armed" 'disablesleep 1'
reset; look $A0 --recent 2; look $A0 --recent 2 --lid closed --sleep-disabled 1
has "armed, lid closes with work: simmer on (auto)" 'simmer on \(auto\)'; has "  and schedules" 'would: pmset displaysleepnow'; has "  budget light" 'budget=light'
look $A0 --recent 2 --lid closed --sleep-disabled 1; has "auto stays on while closed" 'simmer=auto'
look $A0 --recent 2 --lid open --sleep-disabled 1;   has "lid opens: auto run ends" 'lid opened: simmer off'; hasnot "  and no flag to remove" 'rm -f .*simmer/on'
reset; look $A0 --recent 2; look $A0 --recent 0 --lid closed --sleep-disabled 1
has "armed, lid closes with no work: sleeps at once" 'no work running: disarming'; has "  sleepnow" 'would: pmset sleepnow'
reset; look $A0 --recent 2; look $A0 --recent 0 --lid open --sleep-disabled 1
has "armed, work goes quiet, lid open: disarms" 'off: pmset -a disablesleep 0'
reset; look $A0 --recent 2; look $A0 --recent 2 --lid closed --sleep-disabled 1
look $A0 --recent 2 --lid closed --sleep-disabled 1 --off-request
has "simmer off ends an auto run" 'simmer off asked'; has "  and sleep comes back" 'off: pmset -a disablesleep 0'
look $A0 --recent 2 --lid closed --sleep-disabled 1; hasnot "  and it does not restart while closed" 'simmer on \(auto\)'
reset; look $A0 --recent 2; look $A0 --recent 2 --lid closed --sleep-disabled 1
look $A0 --recent 0 --transcripts 0 --idle-minutes 40 --lid closed --sleep-disabled 1; has "auto run, all work done: sleeps" 'DONE'
look $A0 --recent 2 --lid closed --sleep-disabled 1 --idle-minutes 40; hasnot "  after done, no auto restart while closed" 'simmer on \(auto\)'
look $A0 --recent 2 --lid open --idle-minutes 0;     has "  lid open and someone typing: arms again" 'armed: pmset -a disablesleep 1'

echo "# lid opens: a manual run ends"
reset; look --lid closed; look --lid open;           has "on, lid closed then open: off" 'lid opened: simmer off'; has "  and the flag is removed" 'would: rm -f .*simmer/on'
reset; look --lid open; look --lid open;             hasnot "on with the lid open all along: stays on" 'lid opened'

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
reset
look --pressure Heavy; look --battery 12;            has "trip with jobs paused: resumes them first" "would: kill -CONT $C\$"; has "  then sleeps" 'pmset sleepnow'
reset; look --pressure Heavy; look --flag off;       has "simmer off with jobs paused: resumes them" "would: kill -CONT $B\$"

echo "# scheduler: memory critical, the same rule as Heavy"
reset; look --memory critical
hasnot "critical: oldest job A keeps running" "kill -STOP $A\$"
has "critical: job B paused" "would: kill -STOP $B\$"; has "critical: job C paused" "would: kill -STOP $C\$"
look --memory warn;                                  hasnot "warn: nothing resumes yet" 'resuming'
look --memory normal;                                has "normal: B resumes first" "resuming job $B"; hasnot "  and C waits" "kill -CONT $C\$"
look --memory unknown;                               has "unknown memory does not hold a resume: then C" "resuming job $C"

reset; look --pressure Heavy --lid closed; look --lid open
has "paused jobs, lid opens: resumed" "would: kill -CONT $C\$"; has "  priority restored" "would: taskpolicy -B -p $A\$"; has "  simmer off" 'lid opened'

echo "# $pass passed, $fail failed"
[ "$fail" = 0 ]
