# real-caffeinate

`caffeinate` doesn't actually keep a Mac awake. Close the lid and it sleeps anyway —
clamshell sleep is decided by the power manager, not by the assertions `caffeinate` holds.

`real-caffeinate` flips the power-manager setting too, so the machine really stays up,
then puts it back the way it was when you're done. There's a Windows version as well —
see [Windows](#windows).

```zsh
real-caffeinate           # stay awake until Ctrl-C
real-caffeinate -t 3600   # stay awake for an hour
real-caffeinate make all  # stay awake until the build finishes
real-caffeinate -p        # power-conscious: stop by itself after 5 minutes unplugged
```

## Install

```zsh
git clone https://github.com/jgoetzmann/real-caffeinate.git ~/.real-caffeinate
echo 'source ~/.real-caffeinate/real-caffeinate.zsh' >> ~/.zshrc
source ~/.zshrc
```

Or just paste the function from [`real-caffeinate.zsh`](real-caffeinate.zsh) into your `~/.zshrc`.

## What it does

| | |
|---|---|
| `sudo pmset -a disablesleep 1` | stops system sleep at the power-manager level, lid close included |
| `caffeinate -ims` | holds idle, disk, and system assertions — the display still sleeps on its normal timer |
| `always { ... }` | restores `disablesleep 0` on Ctrl-C, on error, and on normal exit |

The `sudo` is for `pmset` only, and it runs up front — so you get the password prompt
immediately rather than an hour later when the function is trying to clean up.

## Power-conscious mode (`-p`)

A laptop that never sleeps is fine on a desk. Unplug it and shut it in a bag, and it runs
warm until the battery is flat. With `-p`, real-caffeinate checks the power source every 5 s.
Once it has been on battery for 5 minutes in a row, it turns itself off and puts sleep back,
just as Ctrl-C would. Plug back in before then and the 5 minutes start over. If it starts
on battery, the 5 minutes start right away.

```zsh
real-caffeinate -p            # until Ctrl-C, or 5 minutes unplugged
real-caffeinate -p -t 3600    # an hour at most, and less if it's unplugged
real-caffeinate -p make all   # the build keeps going either way; only the keep-awake stops
```

```
☕ Sleep fully disabled (lid-close too). Power-conscious mode: stops by itself after 5 minutes unplugged. Press Ctrl-C to stop.
🔌 14:02:10 Unplugged: stopping at 14:07:10 unless it's plugged back in.
🔋 14:07:10 Unplugged for 5 minutes: stopping.
😴 Sleep re-enabled.
```

It's the same flag on Windows (`real-caffeinate -p`).

On the Mac:

- **How it checks.** Unplugged means `pmset -g batt` says the Mac is drawing from
  `'Battery Power'` or `'UPS Power'`. A background loop, started only with `-p`, checks.
  `-p` goes before the command, and a `-p` among the command's own arguments
  (`real-caffeinate -p make -p`) is left alone.
- **sudo stays unlocked for the run.** Putting sleep back needs `sudo`, and by then nobody
  is at the keyboard. So with `-p`, the loop refreshes sudo's ticket every minute until the run
  ends or the terminal closes, which means `sudo` won't ask for a password in that terminal
  until then. If the ticket is lost anyway, it prints the command you need to run yourself.
- **With a command, only the keep-awake stops.** `caffeinate <command>` hands its own process
  to the command and holds the assertions from a forked helper. `-p` ends the helper and
  leaves the command running. Without a command, `caffeinate` is started with `-w`, so it
  stops when the loop does.

## Caveats

- **zsh only, interactive.** `always` is a zsh construct, and it unwinds on Ctrl-C only
  because an interactive shell aborts the command list instead of dying. Send `SIGINT` to a
  non-interactive `zsh script.zsh` and the cleanup is skipped. In bash, use
  `trap '...' EXIT INT`.
- **`sudo` required.** `pmset -a` is system-wide. If the run outlasts your sudo timestamp
  (5 minutes by default), the cleanup `pmset` will ask for a password again — so don't walk
  away from a long run expecting it to tidy up unattended. With `-p` it keeps the timestamp
  fresh, so that run does tidy up by itself (see above).
- **If the shell dies hard** (`kill -9`, power loss, terminal force-quit), the `always` block
  never runs and sleep stays disabled. Check with `pmset -g | grep SleepDisabled` and fix it
  with `sudo pmset -a disablesleep 0`.
- **`-s` needs AC power.** On battery, macOS ignores the system-sleep assertion. The `pmset`
  change still applies, so the lid-close case works either way — but expect a flat battery,
  unless you use `-p`.

## Windows

Same problem, same fix. `SetThreadExecutionState` keeps Windows awake, but closing the lid
still sleeps, because that's the power plan's *lid close action*. `real-caffeinate.ps1` sets
that action to "Do nothing" for the run and puts it back afterwards. It also turns off the plan's
sleep and hibernate timers, makes the sleep button (Fn+F4 on a lot of laptops) just turn off the
screen, and puts them all back if something else changes them mid-run.

```powershell
real-caffeinate           # stay awake until Ctrl-C
real-caffeinate -t 3600   # stay awake for an hour
real-caffeinate -p        # power-conscious: stop by itself after 5 minutes unplugged
```

### Install

```powershell
git clone https://github.com/jgoetzmann/real-caffeinate.git $HOME\.real-caffeinate
if (-not (Test-Path $PROFILE)) { New-Item -ItemType File -Force $PROFILE }
Add-Content $PROFILE '. $HOME\.real-caffeinate\real-caffeinate.ps1'
. $PROFILE
```

If PowerShell says running scripts is disabled, allow local scripts first:
`Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`.

Or just paste the function from [`real-caffeinate.ps1`](real-caffeinate.ps1) into your `$PROFILE`.

### What it does

| | |
|---|---|
| `SetThreadExecutionState` | holds the system awake (`ES_CONTINUOUS \| ES_SYSTEM_REQUIRED`) — the display still turns off on its normal timer |
| `powercfg /setacvalueindex ... LIDACTION 0` | lid close does nothing, on AC and battery |
| `... SBUTTONACTION 4` | the sleep button turns off the display instead of sleeping |
| `... STANDBYIDLE 0`, `... HIBERNATEIDLE 0` | idle sleep and "hibernate after" set to never, in case something lets a sleep through anyway |
| re-check every 5 s | re-asserts `SetThreadExecutionState` and puts the plan settings back if they changed. It reads them from the registry, so it doesn't start a process each time |
| `-p`: power line, every 5 s | `SystemInformation.PowerStatus`; 5 minutes in a row on `Offline` ends the run as Ctrl-C would. `Unknown` counts as plugged in, so a desktop never stops |
| `try { ... } finally { ... }` | restores the original lid action on Ctrl-C, on error, and on normal exit |
| hidden watchdog process | restores it if the shell dies without running `finally` — window closed, process killed |

No admin needed: the lid action lives in your power plan, which your user can edit.

### Caveats

- **The lid setting is hidden on a lot of laptops.** `powercfg /query` silently leaves it
  out, so the script reads it with `/qh`. If it can't read the current value, it won't touch
  it — you stay awake, but lid close still sleeps.
- **Vendor power utilities fight it.** Acer Quick Access (`QAAdminAgent.exe`) re-applies the
  power plan every few minutes. It did so the second before a lid-close sleep that shouldn't have
  happened, and again at an idle sleep while `SetThreadExecutionState` was held. The 5 s re-check
  undoes the slow drift, but a utility that reacts to the lid closing is faster than that. If
  lid close still sleeps, disable the utility (`Set-Service QASvc -StartupType Disabled` as admin
  for Acer). Look for `UserModePowerService` event 12 in the System log to see who is changing
  the plan.
- **One at a time.** A second instance would read the first one's "Do nothing" as the
  original and restore that, so it refuses to start while another is running.
- **If both the shell and the watchdog die** (power loss, crash), lid close stays disabled, and
  so do the sleep button and the sleep and hibernate timers (reset them in Settings > System > Power).
  Check with `powercfg /qh SCHEME_CURRENT SUB_BUTTONS LIDACTION` and fix it with
  `powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 1; powercfg /setdcvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 1; powercfg /setactive SCHEME_CURRENT`
  (1 = Sleep).

## License

MIT
