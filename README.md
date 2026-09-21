# real-caffeinate

`caffeinate` doesn't actually keep a Mac awake. Close the lid and it sleeps anyway —
clamshell sleep is decided by the power manager, not by the assertions `caffeinate` holds.

`real-caffeinate` flips the power-manager setting too, so the machine really stays up,
then puts it back the way it was when you're done.

```zsh
real-caffeinate           # stay awake until Ctrl-C
real-caffeinate -t 3600   # stay awake for an hour
real-caffeinate make all  # stay awake until the build finishes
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
| `caffeinate -dimsu` | holds display, idle, disk, and system assertions, and marks you active |
| `always { ... }` | restores `disablesleep 0` on Ctrl-C, on error, and on normal exit |

The `sudo` is for `pmset` only, and it runs up front — so you get the password prompt
immediately rather than an hour later when the function is trying to clean up.

## Caveats

- **zsh only, interactive.** `always` is a zsh construct, and it unwinds on Ctrl-C only
  because an interactive shell aborts the command list instead of dying. Send `SIGINT` to a
  non-interactive `zsh script.zsh` and the cleanup is skipped. In bash, use
  `trap '...' EXIT INT`.
- **`sudo` required.** `pmset -a` is system-wide. If the run outlasts your sudo timestamp
  (5 minutes by default), the cleanup `pmset` will ask for a password again — so don't walk
  away from a long run expecting it to tidy up unattended.
- **If the shell dies hard** (`kill -9`, power loss, terminal force-quit), the `always` block
  never runs and sleep stays disabled. Check with `pmset -g | grep SleepDisabled` and fix it
  with `sudo pmset -a disablesleep 0`.
- **`-s` needs AC power.** On battery, macOS ignores the system-sleep assertion. The `pmset`
  change still applies, so the lid-close case works either way — but expect a flat battery.

## License

MIT
