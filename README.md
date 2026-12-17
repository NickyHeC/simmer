# simmer

Keep a MacBook's coding agents and builds running with the lid closed, cool enough to sit in a bag, and asleep
again once the work is done. Also doubles as your back warmer on a cold (code) day.

```bash
simmer on             # close the lid; agents keep working
simmer status         # battery, heat, memory, lid, jobs, the guard's last look
simmer budget         # full, light or none: how much heavy work the Mac can take now
simmer off
simmer auto on        # optional: closing the lid with work running turns simmer on by itself
simmer quiet 10       # sleep once work is quiet this many minutes (the default), or `never` to stay awake
```

## Why another one

Keeping a closed MacBook awake is solved: every tool wraps `pmset -a disablesleep 1`, and several add battery and
heat cut-offs ([Illyism/awake](https://github.com/Illyism/awake)), or release the Mac once agent turns end
([agentawake](https://github.com/meshulga/agentawake), [Adrafinil](https://github.com/kageroumado/adrafinil)).
When it gets hot, all of them do the same thing: they stop the work.

simmer keeps the work at a simmer instead: it **schedules** it.

- **Lid closed:** build jobs and VM processes run at background priority (`taskpolicy -b`). On Apple Silicon that
  means the efficiency cores and throttled I/O, so a fanless MacBook Air in a bag runs cooler from the start.
- **Hot (thermal pressure Heavy) or short of memory (memory pressure critical):** the oldest build job keeps running
  and every newer one is paused (SIGSTOP on its whole process tree). Once heat is below Heavy and memory is back to
  normal, paused jobs resume one per minute, oldest first. VMs are never paused. Memory never turns simmer off: a
  paused job stops allocating, and a Mac short of memory is slow, not in danger.
- **Done:** once no agent transcript (Claude Code, Codex) and no build job has moved for 10 minutes, and nobody has
  touched the keyboard, simmer turns itself off and the Mac sleeps. The Mac travels with you, so if it sleeps
  early, open the lid. Choose your own limit with `simmer quiet N`, or `simmer quiet never` to keep it awake until a
  battery or heat limit, the lid opening, `simmer off`, or the run's end (`simmer on HOURS`, 12 by default).
  `simmer quiet default` goes back to 10.
- **Limits:** on battery at or under 15 %, thermal pressure Trapping or Sleeping (or Heavy for 5 minutes), or a
  `pmset -g therm` warning, it resumes everything it paused, turns sleep back on and sleeps the Mac. The flag also
  expires (12 hours by default).

- **Lid opens:** simmer turns itself off. Paused jobs resume, priority is restored, and work runs as normal.
- **Auto (optional, `simmer auto on`):** a closed lid sleeps the Mac at once, before any script can act, so simmer
  arms ahead of time. With the lid open and unfinished work (an agent transcript written in the last 10 minutes, or
  a build running), it keeps sleep disabled. Close the lid and the Mac stays up, and simmer turns on. If the work
  goes quiet first, it disarms, and a later lid close sleeps as usual. It never arms on low battery or in Heavy
  heat. After a done or a trip it waits until the lid opens or someone types. `simmer off` ends an automatic run
  too.
- **Budget for agents:** `simmer budget` prints how much heavy work the Mac can take right now, with exit codes 0,
  1 and 2:
  - `full`: run it here. Always the answer while simmer is off.
  - `light`: the lid is closed, thermal pressure is Moderate, memory pressure is warn, or the battery is at or
    under 50 %.
  - `none`: thermal pressure is Heavy or worse, memory pressure is critical, or the battery is at or under 25 %.

  `simmer budget --why` adds the first reason, for example `light: memory warn` or `none: thermal Heavy`.

  An agent checks the budget before a build or a test run and sends the job to a cloud machine instead, or holds
  it. Work on the road is slower, but the urgent things still get done. For example, in `CLAUDE.md` or `AGENTS.md`:

  ```text
  Before a build, a test suite or a VM run, run `simmer budget`.
  - full: run it here, in a local smolvm machine if it needs isolation.
  - light or none: if it is urgent, push the branch and run it on a smol cloud machine; otherwise wait for `full`.
  ```

  Any VM and any cloud work the same way. The example uses [smolvm](https://github.com/smol-machines/smolvm) and
  [smol cloud](https://smolmachines.com) because that is the setup I use.

`on`, `off`, `auto`, `quiet`, `status` and `budget` need no password, so an agent session steered from a phone can run them.

## Install

With Homebrew (once the tap is published):

```bash
brew install nickyhec/simmer/simmer
sudo simmer install
```

From a checkout:

```bash
git clone https://github.com/NickyHeC/simmer && cd simmer
sudo ./simmer install
```

The second step is needed either way. The guard runs as root, so `install` copies it into root-owned paths; it never
runs from the checkout or from Homebrew's prefix, both of which your user can write. It installs:

- `/usr/local/bin/simmer` (from a checkout only; Homebrew puts `simmer` on the PATH itself);
- the root-owned guard `/Library/Application Support/simmer/guard.sh`, with its config `config` beside it
  (`USER`, `BATTERY_FLOOR`, `QUIET_MINUTES`, `ARM_MINUTES`, `JOBS`);
- the LaunchDaemon `simmer.guard`, which runs the guard every 60 seconds and whenever the flag changes.

The guard logs to `/Library/Logs/simmer.log`. To remove all of it and turn sleep back on, run
`sudo simmer uninstall` (with Homebrew, before `brew uninstall simmer`). After an upgrade or an edit to `guard.sh`,
run `sudo simmer install` again: the installed copy is the one that runs. `simmer version` and `simmer status` say
when the installed guard does not match the command's.

`simmer on [hours] [quiet-minutes]` writes a flag in `~/Library/Application Support/simmer/`. The guard reads only
its digits.

## How "done" and "jobs" are measured

- **Work moving:** `*.jsonl` files under `~/.claude/projects` or `~/.codex/sessions` written within the quiet
  window, any job process, and any command into a VM running: `limactl shell`, or `run`, `machine run`, `machine
  exec` or `machine shell` from `smolvm` or `smol`.
- **VM:** an Apple Virtualization framework VM (Lima's default), QEMU, or a smolvm VM (its `_boot-vm` process,
  started by `smolvm` or `smol`). A VM is lowered to background priority with the lid closed and never paused. A
  VM on its own is not work, so an idle VM does not keep the Mac awake; a command running in it is.
- **Build job:** a process named in `JOBS` whose parent is not one; its children belong to it.
- **Thermal pressure:** `powermetrics --samplers thermal`, readable only as root, which is why the guard is a
  LaunchDaemon.
- **Memory pressure:** `sysctl kern.memorystatus_vm_pressure_level`, the level the kernel sends to apps in its
  memory pressure notifications (1 normal, 2 warn, 4 critical). Any user can read it.
- **Lid state:** `AppleClamshellState`. **Idle:** `HIDIdleTime`.

## Codex and phone remote control

simmer watches Codex as well as Claude Code. The Codex app (inside ChatGPT.app) and the Codex CLI write every
thread to `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`, and a continuing thread appends to its original file, so a
recent write means live work. Steering a session from a phone (Claude Code Remote Control, or Codex's remote access
from the ChatGPT mobile app) runs the agent on the Mac and writes the same files. That counts as work, and keeps
done-sleep and auto from sleeping a Mac you are still using. Both need the Mac awake and online, which is what
simmer is for. Agents only follow the `simmer budget` routing if their own instructions say so: `CLAUDE.md` for
Claude Code, `AGENTS.md` for Codex.

## What keeps working with the lid closed

With the lid closed the Mac stays awake, but the screen is locked and the display is off, and nobody is at the
keyboard. Checked on an M4 MacBook Air (macOS 27.2) with the lid closed, on battery, 2026-12-14; "checked" means run
then, "expected" means reasoned and not yet run.

Keeps working:

| Work | |
|---|---|
| Agent turns and shell commands in Claude Code sessions | checked |
| Network, `git push`, the GitHub API with a token from the keychain | checked |
| Compiling and builds, at background priority (slower; see the budget) | checked |
| The Claude app's built-in browser: loading pages, reading them, screenshots | checked |
| Steering sessions from a phone (Claude Code Remote Control, Codex from the ChatGPT app) | checked |
| Claude Code's own permission prompts, answered from the phone | expected: Remote Control shows them |
| VMs (Lima, smolvm) and cloud jobs | expected: VMs keep running at background priority; cloud jobs need only the network |

Does not work:

| Work | |
|---|---|
| Computer use (clicking and typing in desktop apps, screenshots of them) | the locked screen and sleeping display are checked; the agent would see only the lock screen |
| Anything that waits on a person at the Mac: `sudo` or an admin password, Touch ID, keychain "Allow" dialogs, macOS privacy prompts, a password-manager sign-in | expected: nobody can answer it until the lid opens, so the turn waits |

Not yet checked either way: Claude in Chrome (the user's own Chrome) and the iOS Simulator.

## Caveats

- A paused job's clock keeps running. A build started in the foreground by a tool with its own timeout can be
  killed by that timeout while paused.
- With the lid closed in a bag the Mac is still a closed box: the scheduler slows the heat, and the trips stop it.
- The hotspot or Wi-Fi is the Mac's own internet: if it drops, agents on the Mac lose the model API until it is back.

## Tests

```bash
bash tests/dry-run.sh
```

Every guard path (trips, done, the budget, lid-closed priority, pause and resume order for heat and memory, the
expiry) runs as a dry run against dummy jobs. Nothing on the Mac changes: actions print instead of running, and
state stays in a scratch directory.

## License

MIT, see [LICENSE](LICENSE).
