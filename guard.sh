#!/bin/bash
# simmer guard: one look. launchd runs it as root every 60 seconds and whenever the travel flag changes.
#
# While the user's flag is set and unexpired it keeps `pmset -a disablesleep 1`, so a closed lid does not sleep the
# Mac, and it schedules the heavy work so a closed MacBook in a bag stays cool:
#   lid closed  build jobs and VM processes run at background priority (`taskpolicy -b`: efficiency cores, throttled
#               I/O); back to normal when the lid opens.
#   hot         at thermal pressure Heavy or memory pressure critical every build job but the oldest is paused
#               (SIGSTOP on its process tree); once heat is Moderate or lower and memory is normal one paused job
#               resumes per look, oldest first. VMs are never paused.
#   done        no agent transcript and no build job has moved for QUIET minutes, and no keyboard or trackpad input for
#               as long: the work is finished, so simmer turns off and the Mac sleeps. QUIET is 10 by default; the user
#               sets it with `simmer quiet N|never` (a user file, read as digits or the word never), a single run with
#               `simmer on HOURS QUIET`, and root's config QUIET_MINUTES sits under both. never: no done-sleep, the
#               Mac stays awake until a trip, the lid opens, `simmer off` or the run's expiry.
#   budget      every look records the local budget for heavy work, full, light or none (`simmer budget`), so
#               agents can send a job elsewhere instead of heating the Mac: none at thermal pressure Heavy or worse, at
#               memory pressure critical, or on battery at or under 25 %; light with the lid closed, at Moderate, at
#               memory pressure warn, or on battery at or under 50 %.
#   trip        on battery at or under BATTERY_FLOOR %; thermal pressure Trapping or Sleeping, or Heavy for 5 looks in a
#               row; a `pmset -g therm` warning level or a CPU speed limit under 90. simmer turns off, the Mac sleeps.
#   lid opens   simmer turns off by itself (a closed-to-open change): paused jobs resume, priority is restored, work
#               runs as normal.
#   auto        optional (`simmer auto on`, a second user flag). A closed lid sleeps the Mac at once, before any script
#               can act, so simmer arms ahead of time: with the lid open and unfinished work (a transcript moved in the
#               last ARM_MINUTES, default 10, or a build job running) it keeps sleep disabled. If the lid then closes, the
#               Mac stays up and simmer turns on (mode auto); if the work goes quiet first, it disarms. A closed lid with
#               no work while armed sleeps at once. It does not arm on low battery or Heavy heat, nor after a done or a
#               trip until the lid opens or someone is at the keyboard.
# Modes, one per look: off, armed (auto, lid open, work running), auto (turned on by a lid close), on (`simmer on`).
# `simmer off` writes a third user flag, `off`, which ends an auto run too.
# Ending always resumes what it paused and restores what it demoted. With no flag it undoes only a disablesleep it set
# itself (a marker file), so one set by hand is left alone. It reads the user's flag as digits only and sources nothing
# the user owns; its config is root-owned.
#
# Test as any user, changing nothing (state goes to a scratch dir, every action is printed instead of run):
#   bash guard.sh --dry-run [--flag on|off] [--battery N] [--source battery|ac] [--lid open|closed]
#        [--pressure Nominal|Moderate|Heavy|Trapping|Sleeping] [--memory normal|warn|critical]
#        [--transcripts N] [--idle-minutes N] [--therm TEXT]
#        [--job-names "NAMES"]   (hermetic: only these job names, and no Lima shells or VMs, so other work is ignored)
#        [--auto on|off] [--recent N] [--sleep-disabled 0|1] [--off-request] [--quiet-setting N|never]
#   --flag expired tests the expiry path. tests/dry-run.sh runs every path with assertions.
set -u -o pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

state="/Library/Application Support/simmer"
log="/Library/Logs/simmer.log"
conf() { [ "${dry:-0}" = 1 ] && return; [ -f "$state/config" ] && sed -n "s/^$1=//p" "$state/config" | head -1; }

dry=0 o_flag="" o_batt="" o_src="" o_press="" o_mem="" o_lid="" o_tr="" o_idle="" o_therm="-" o_jobs="" o_auto="" o_recent="" o_dis="" o_offreq=0 o_qset=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1 ;;
    --flag) o_flag="$2"; shift ;;
    --battery) o_batt="$2"; shift ;;
    --source) o_src="$2"; shift ;;
    --pressure) o_press="$2"; shift ;;
    --memory) o_mem="$2"; shift ;;
    --lid) o_lid="$2"; shift ;;
    --transcripts) o_tr="$2"; shift ;;
    --idle-minutes) o_idle="$2"; shift ;;
    --therm) o_therm="$2"; shift ;;
    --job-names) o_jobs="$2"; shift ;;
    --auto) o_auto="$2"; shift ;;
    --recent) o_recent="$2"; shift ;;
    --sleep-disabled) o_dis="$2"; shift ;;
    --off-request) o_offreq=1 ;;
    --quiet-setting) o_qset="$2"; shift ;;
    *) echo "unknown option: $1" >&2; exit 64 ;;
  esac
  shift
done

user="$(conf USER)"; [ "$dry" = 1 ] && user="${user:-$(id -un)}"
case "$user" in ''|*[!A-Za-z0-9._-]*) echo "simmer: no valid USER in $state/config" >&2; exit 1 ;; esac
home="$(dscl . -read "/Users/$user" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"; home="${home:-/Users/$user}"
num() { case "$1" in ''|*[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac; }
battery_floor="$(num "$(conf BATTERY_FLOOR)" 15)"
quiet="$(num "$(conf QUIET_MINUTES)" 10)"
heavy_looks=5
job_names="$(conf JOBS)"; job_names="${job_names:-cargo rustc go xcodebuild swift-build make ninja}"
case "$job_names" in *[!A-Za-z0-9._\ -]*) job_names="cargo rustc go xcodebuild" ;; esac
arm_minutes="$(num "$(conf ARM_MINUTES)" 10)"
userdir="$home/Library/Application Support/simmer"
flag="$userdir/on" auto_flag="$userdir/auto" off_flag="$userdir/off"
# The user's quiet setting: digits (minutes) or the word never; anything else is ignored.
qset="$o_qset"; [ -z "$o_qset" ] && [ "$dry" = 0 ] && qset="$(head -c 16 "$userdir/quiet" 2>/dev/null | tr -cd 'a-z0-9')"
never=0
case "$qset" in never) never=1 ;; ''|*[!0-9]*) ;; *) [ "$qset" -gt 0 ] && quiet="$qset" ;; esac

if [ "$dry" = 1 ]; then
  [ -n "$o_jobs" ] && job_names="$o_jobs"
  state="${TMPDIR:-/tmp}/simmer-dry"; mkdir -p "$state"; log="/dev/stdout"
fi
touch "$state/paused" "$state/demoted"

say() { echo "$(date '+%F %H:%M:%S %Z') $*" >>"$log"; }
act() { if [ "$dry" = 1 ]; then say "dry run, would: $*"; else "$@" >/dev/null 2>&1; fi; }

# --- what the Mac says now
if [ -n "$o_flag" ]; then want="$o_flag"; elif [ -e "$flag" ]; then want=on; else want=off; fi
if [ "$want" = on ] && [ -z "$o_flag" ]; then
  read -r expiry q <<<"$(head -c 40 "$flag" 2>/dev/null | tr -cd '0-9 \n' | head -1)"
  q="$(num "${q:-}" 0)"; [ "$q" -gt 0 ] && { quiet="$q"; never=0; }
  expiry="$(num "${expiry:-}" 0)"; [ "$expiry" -gt 0 ] && [ "$(date +%s)" -ge "$expiry" ] && want=expired
fi
batt="$(pmset -g batt)"
pct="${o_batt:-$(echo "$batt" | /usr/bin/grep -Eo '[0-9]+%' | head -1 | tr -d '%')}"
if [ -n "$o_src" ]; then src="$o_src"; elif echo "$batt" | /usr/bin/grep -q "'Battery Power'"; then src=battery; else src=ac; fi
if [ "$o_therm" != - ]; then therm="$o_therm"; else
therm="$(pmset -g therm 2>/dev/null | /usr/bin/grep -v '^Note: No ' | /usr/bin/grep -v '^ *$' | tr -s ' \n' ' ')"; fi
press=""
if [ -n "$o_press" ]; then press="$o_press"
elif [ "$(id -u)" = 0 ]; then
  press="$(powermetrics --samplers thermal -n 1 -i 200 2>/dev/null | sed -n 's/.*pressure level: *\([A-Za-z]*\).*/\1/p' | head -1)"
fi
press="${press:-unknown}"
# Memory pressure as the kernel reports it to every user: 1 normal, 2 warn, 4 critical.
case "${o_mem:-$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null)}" in
  1|normal) mem=normal ;; 2|warn) mem=warn ;; 4|critical) mem=critical ;; *) mem=unknown ;; esac
if [ -n "$o_lid" ]; then lid="$o_lid"
else lid="$(ioreg -r -k AppleClamshellState -d 1 | sed -n 's/.*"AppleClamshellState" = \([A-Za-z]*\).*/\1/p' | head -1)"
  case "$lid" in Yes) lid=closed ;; No) lid=open ;; *) lid=unknown ;; esac
fi
disabled="${o_dis:-$(pmset -g | awk '/SleepDisabled/ {print $2}')}"; disabled="${disabled:-0}"
if [ -n "$o_auto" ]; then auto="$o_auto"; elif [ -e "$auto_flag" ]; then auto=on; else auto=off; fi
offreq="$o_offreq"; [ "$dry" = 1 ] || { [ -e "$off_flag" ] && offreq=1; }
recent="${o_recent:-$( { find "$home/.claude/projects" -name '*.jsonl' -mmin "-$arm_minutes"; find "$home/.codex/sessions" -name '*.jsonl' -mmin "-$arm_minutes"; } 2>/dev/null | wc -l | tr -d ' ')}"
transcripts="${o_tr:-$( { find "$home/.claude/projects" -name '*.jsonl' -mmin "-$quiet"; find "$home/.codex/sessions" -name '*.jsonl' -mmin "-$quiet"; } 2>/dev/null | wc -l | tr -d ' ')}"
idle_min="${o_idle:-$(( $(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}') / 60 ))}"

# Build jobs: each job-named process whose parent is not job-named is one job, oldest first. ps rounds the age, so
# jobs started a second apart can tie; the lower pid goes first.
is_job() { case " $job_names " in *" $1 "*) return 0 ;; esac; return 1; }
secs() { awk -F'[-:]' '{n=NF; s=$n+60*$(n-1); if (n>2) s+=3600*$(n-2); if (n>3) s+=86400*$(n-3); print s}'; }
jobs=""
for n in $job_names; do
  for p in $(pgrep -u "$user" -x "$n"); do
    pp="$(ps -o ppid= -p "$p" | tr -d ' ')"
    is_job "$(ps -o comm= -p "${pp:-1}" 2>/dev/null | sed 's#.*/##')" || jobs="$jobs $p"
  done
done
jobs="$(for p in $jobs; do echo "$(ps -o etime= -p "$p" | tr -d ' ' | secs) $p"; done | sort -k1,1rn -k2,2n | awk '{print $2}' | tr '\n' ' ')"
# A shell into a VM is work; a VM on its own is not (an idle VM would keep the Mac awake for ever).
shells="$(pgrep -u "$user" -f '^limactl shell|smol[^ /]* (run|machine (run|exec|shell))( |$)' | tr '\n' ' ')"
vms="$(pgrep -u "$user" -f 'com.apple.Virtualization.VirtualMachine|qemu-system|smol[^ /]* _boot-vm' | tr '\n' ' ')"
[ -n "$o_jobs" ] && shells="" vms=""
njobs=$(( $(echo $jobs | wc -w) + $(echo $shells | wc -w) ))
tree() { local p="$1"; echo "$p"; for c in $(pgrep -P "$p"); do tree "$c"; done; }

heavy=0; [ -f "$state/heavy" ] && heavy="$(tr -cd '0-9' <"$state/heavy")"; heavy="${heavy:-0}"
case "$press" in Heavy) heavy=$((heavy + 1)) ;; *) heavy=0 ;; esac
echo "$heavy" >"$state/heavy"

# --- the mode for this look
prev_lid="$(cat "$state/lid" 2>/dev/null)"; echo "$lid" >"$state/lid"
if [ "$offreq" = 1 ]; then
  say "simmer off asked"
  act rm -f "$off_flag"
  rm -f "$state/auto-on"; touch "$state/tripped"   # no auto start again until the lid opens or someone types
  [ "$want" = on ] && act rm -f "$flag"
  want=off
fi
if [ "$prev_lid" = closed ] && [ "$lid" = open ]; then
  rm -f "$state/tripped"
  if [ "$want" = on ] || [ -f "$state/auto-on" ]; then
    say "lid opened: simmer off, work back to normal"
    [ "$want" = on ] && act rm -f "$flag"
    rm -f "$state/auto-on"; want=off
  fi
fi
[ "$lid" = open ] && [ "$idle_min" -lt 2 ] && [ "$offreq" = 0 ] && rm -f "$state/tripped"

work=$(( recent + njobs ))
safe=1
{ [ "$src" = battery ] && [ -n "$pct" ] && [ "$pct" -le "$battery_floor" ]; } && safe=0
case "$press" in Heavy|Trapping|Sleeping) safe=0 ;; esac
mode=off
if [ "$want" = on ]; then mode=on
elif [ -f "$state/auto-on" ]; then mode=auto
elif [ "$auto" = on ] && [ ! -f "$state/tripped" ]; then
  if [ "$lid" = closed ] && [ -f "$state/armed" ] && [ "$disabled" = 1 ]; then
    if [ "$work" -gt 0 ]; then
      touch "$state/auto-on"; mode=auto
      say "lid closed with work running: simmer on (auto)"
    else
      say "lid closed, no work running: disarming, sleeping now"
      rm -f "$state/armed" "$state/applied"
      act pmset -a disablesleep 0
      act pmset sleepnow
      exit 0
    fi
  elif [ "$lid" = open ] && [ "$work" -gt 0 ] && [ "$safe" = 1 ]; then mode=armed
  fi
fi
active=0; case "$mode" in on|auto) active=1 ;; esac

# Local budget for heavy work, for agents deciding where a job runs (`simmer budget`): full, light or none, and the
# first reason for it (`simmer budget --why`). cap only ever lowers the budget.
budget=full why=""
cap() { case "$budget:$1" in full:*|light:none) budget="$1" why="$2" ;; esac; }
if [ "$active" = 1 ]; then
  case "$press" in Heavy|Trapping|Sleeping) cap none "thermal $press" ;; Moderate) cap light "thermal Moderate" ;; esac
  case "$mem" in critical) cap none "memory critical" ;; warn) cap light "memory warn" ;; esac
  if [ "$src" = battery ] && [ -n "$pct" ]; then
    if [ "$pct" -le 25 ]; then cap none "battery ${pct}%"; elif [ "$pct" -le 50 ]; then cap light "battery ${pct}%"; fi
  fi
  [ "$lid" = closed ] && cap light "lid closed"
fi

npaused=$(awk '{print $1}' "$state/paused" | sort -u | wc -l | tr -d ' ')
now_line="simmer=$mode auto=$auto budget=$budget${why:+ budget_why=\"$why\"} sleep_disabled=$disabled battery=${pct}% on $src thermal_pressure=$press${therm:+ pmset_therm=\"$therm\"} memory=$mem lid=$lid quiet=$([ "$never" = 1 ] && echo never || echo "${quiet}m") transcripts_${quiet}m=$transcripts jobs=$njobs recent_${arm_minutes}m=$recent paused=$npaused idle=${idle_min}m"
echo "$(date '+%F %H:%M:%S %Z') $now_line" >"$state/last-check"

# State files: paused holds "ROOT PID" per stopped process, demoted one pid per line.
resume_all() {
  for p in $(awk '{print $2}' "$state/paused"); do act kill -CONT "$p"; done
  for p in $(cat "$state/demoted"); do act taskpolicy -B -p "$p"; done
  : >"$state/paused"; : >"$state/demoted"
}
end_simmer() {  # $1: why. Resume and restore, flag off, sleep back on, sleep now.
  say "$1; simmer off, sleep back on, sleeping now ($now_line)"
  resume_all
  [ "$want" = on ] && act rm -f "$flag"
  rm -f "$state/applied" "$state/auto-on" "$state/armed"; touch "$state/tripped"
  act pmset -a disablesleep 0
  act pmset sleepnow
  exit 0
}

# --- decide
if [ "$active" = 1 ]; then
  if [ "$src" = battery ] && [ -n "$pct" ] && [ "$pct" -le "$battery_floor" ]; then end_simmer "TRIP: battery ${pct}% (floor ${battery_floor}%)"
  elif [ "$press" = Trapping ] || [ "$press" = Sleeping ]; then end_simmer "TRIP: thermal pressure $press"
  elif [ "$heavy" -ge "$heavy_looks" ]; then end_simmer "TRIP: thermal pressure Heavy for $heavy looks"
  elif echo "$therm" | /usr/bin/grep -qiE 'warning level|CPU_Speed_Limit = ([0-9]|[1-8][0-9])( |$)'; then end_simmer "TRIP: pmset therm: $therm"
  elif [ "$never" = 0 ] && [ "$transcripts" -eq 0 ] && [ "$njobs" -eq 0 ] && [ "$idle_min" -ge "$quiet" ]; then
    end_simmer "DONE: no transcript or job moved and no input for ${quiet}m"
  fi

  if [ "$lid" = closed ]; then
    act pmset displaysleepnow   # some reports have the panel lit under the lid
    for j in $jobs $vms; do
      for p in $(tree "$j"); do
        /usr/bin/grep -qx "$p" "$state/demoted" && continue
        act taskpolicy -b -p "$p"; echo "$p" >>"$state/demoted"
      done
    done
  elif [ -s "$state/demoted" ]; then
    say "lid open: build and VM processes back to normal priority"
    for p in $(cat "$state/demoted"); do act taskpolicy -B -p "$p"; done
    : >"$state/demoted"
  fi

  # One pause rule, two causes: a paused job stops making heat and stops allocating. Memory never trips simmer off as
  # heat does: a Mac short of memory is slow, not in danger.
  case "$press:$mem" in Heavy:*) hold="hot (Heavy)" ;; *:critical) hold="memory critical" ;; *) hold="" ;; esac
  if [ -n "$hold" ]; then
    first=1
    for j in $jobs; do
      [ "$first" = 1 ] && { first=0; continue; }
      awk -v r="$j" '$1 == r {f=1} END {exit !f}' "$state/paused" && continue
      say "$hold: pausing job $j ($(ps -o comm= -p "$j" | sed 's#.*/##')) until it clears; the oldest keeps running"
      for p in $(tree "$j"); do act kill -STOP "$p"; echo "$j $p" >>"$state/paused"; done
    done
  elif [ "$press" != unknown ] && [ "$mem" != warn ] && [ -s "$state/paused" ]; then
    j="$(awk 'NR == 1 {print $1}' "$state/paused")"
    say "cleared (thermal $press, memory $mem): resuming job $j"
    for p in $(awk -v r="$j" '$1 == r {print $2}' "$state/paused") $(tree "$j"); do act kill -CONT "$p"; done
    awk -v r="$j" '$1 != r' "$state/paused" >"$state/paused.new"; mv "$state/paused.new" "$state/paused"
  fi
fi

if [ "$active" = 0 ] && { [ -s "$state/paused" ] || [ -s "$state/demoted" ]; }; then
  say "$mode: resuming paused jobs, restoring priority"; resume_all
fi
[ "$want" = expired ] && { say "flag expired; removing it"; act rm -f "$flag"; }

# Sleep: disabled in modes on, auto and armed; otherwise undone, but only if simmer disabled it.
if [ "$mode" = armed ]; then touch "$state/armed"; else rm -f "$state/armed"; fi
if [ "$mode" != off ]; then
  if [ "$disabled" != 1 ]; then
    say "$mode: pmset -a disablesleep 1 ($now_line)"
    act pmset -a disablesleep 1
  fi
  touch "$state/applied"
elif [ -f "$state/applied" ]; then
  if [ "$disabled" = 1 ]; then
    say "off: pmset -a disablesleep 0 ($now_line)"
    act pmset -a disablesleep 0
  fi
  rm -f "$state/applied"
fi
[ "$dry" = 1 ] && say "look done ($now_line)"
exit 0
