# Always On

A small macOS menu bar app that keeps a MacBook awake on the charger, so you can
reach it from your phone or iPad, without wearing out the screen or the battery.

One click turns it on:

- **The Mac stays awake while plugged in**, so remote sessions and network
  connections don't drop.
- **The screen turns off after 5 minutes**, so it isn't lit all day.
- **The battery stops charging at 80%**, kept after a restart, so it isn't held
  at 100% for months (which wears it out faster and can make it swell).

One click turns it all back off.

It doesn't install a background service of its own. It changes ordinary macOS
settings and then leaves them alone.

## What you need

- A Mac with an **Intel** chip. Tested on a 2019 16" MacBook Pro running macOS 26.
  On Apple silicon, the sleep part works, but the battery tool only accepts 80
  or 100 and hasn't been tested with this app.
- **Xcode** or the Xcode Command Line Tools, to build it (`swiftc`).
- **Homebrew**, for the battery limit tool. The app installs that tool for you.
- An admin account. Changing power settings needs your password.

## Install

```sh
git clone https://github.com/pdimeglio-dev/always-on.git
cd always-on
./build.sh
```

`build.sh` runs the tests, builds `AlwaysOn.app`, installs it to
`~/Applications`, links the `always-on` terminal command into `~/.local/bin`,
and opens the app. A coffee cup appears in the menu bar.

The battery limit uses [bclm](https://github.com/zackelia/bclm), which comes
from a third-party Homebrew tap. Homebrew asks you to trust it once:

```sh
brew trust --formula zackelia/formulae/bclm
```

If you skip this, the app still keeps the Mac awake and reports that the battery
step failed.

## Use it

Click the coffee cup.

| Icon | Meaning |
|---|---|
| Filled cup | On: awake on the charger, battery limit 80% |
| Outline cup | Off: normal laptop behaviour |
| Filled cup with `!` | Partly on: some steps worked and some didn't. The menu says which. |
| Hourglass | Working |

The menu shows:

- what's set right now (read from the system each time the menu opens)
- the battery level
- **Turn On** or **Turn Off**
- the result of the last run, listing any step that failed
- **Open log**
- **Open at login**, to start the app each time you log in
- **Quit**

Turn On and Turn Off ask for your password once each, in the standard macOS box.
Cancelling the box changes nothing.

Quitting the app doesn't change anything. The Mac keeps whatever was last set.

### From the terminal

The app and the terminal run the same script:

```sh
always-on status        # what's set right now
always-on on            # turn it all on (asks for your password)
always-on off           # back to normal
always-on install-tool  # install bclm with Homebrew
```

### After turning it on

If the battery is already at 100%, it stays there while plugged in, because the
limit stops charging but doesn't drain the battery. Unplug once until it's near
80%, then plug back in.

Leave the lid open. Closing it puts the Mac to sleep unless a display is
attached. The screen still turns itself off.

After a restart, remote sessions only work again once you've logged in at the
Mac. The battery limit is set at startup either way.

## What it changes

| | On | Off |
|---|---|---|
| Sleep on the charger | never | after 10 min |
| Screen off on the charger | after 5 min | after 10 min |
| Battery charge limit | 80% | 100% |
| bclm startup file (`/Library/LaunchDaemons/com.zackelia.bclm.plist`) | created | removed |

Only the **charger** settings change (`pmset -c`). The on-battery settings are
never touched, so the Mac still sleeps normally in a bag.

Turn Off leaves bclm installed. To remove it: `brew uninstall bclm`.

## Why it can't break your Mac

- **It changes two things only:** the charger sleep and screen times, and the
  charge limit. bclm refuses any limit outside 50–100%.
- **It never uses** `pmset restoredefaults`, `pmset disablesleep` or hibernate
  settings, and never changes sudoers. Your password isn't stored anywhere.
- **Every step runs on its own.** If one fails, the next ones still run, and the
  menu says which failed and why.
- **Every step has a time limit** (30 seconds, 5 minutes for Homebrew). A step
  that hangs is stopped, along with anything it started, and counted as failed.
  The menu bar never freezes.
- **It checks instead of trusting.** bclm prints errors but still reports
  success, so after setting the limit the script reads it back, and after
  creating or removing the startup file it checks the file.
- **No background process.** If the app crashes or is deleted, the settings
  stay as they were, and `always-on off` still undoes them.

More detail in [docs/how-it-works.md](docs/how-it-works.md).

## Log

Every run is written to `~/Library/Logs/AlwaysOn.log` (menu → **Open log**):

```
[on] --- turning on
[on] $ /usr/bin/pmset -c sleep 0 displaysleep 5 -> exit 0
[on] awake OK
[on] $ bclm write 80 -> exit 0
[on] limit OK checked: limit reads back 80%
[on] $ /usr/local/bin/bclm persist -> exit 0
[on] bclm-persist OK
[on] persist OK checked: startup file sets 80%
```

`bclm-persist` is bclm's own command finishing; `persist` is the script's check
of the file it wrote.

## Troubleshooting

| You see | Do this |
|---|---|
| `limit FAIL battery tool (bclm) not installed` | Run `brew trust --formula zackelia/formulae/bclm`, then Turn On again |
| `bclm said done, but the limit is still 100%` | bclm couldn't write to the power chip. Check the log for its error |
| `Startup file points to a missing bclm` | bclm was uninstalled or moved. Turn On to recreate the file, or Turn Off to remove it |
| `Cancelled, nothing changed` | The password box was closed. Try again |
| Mac still sleeps | Run `always-on status`. Check the lid is open |

## Uninstall

1. Menu → **Turn Off** (puts every setting back).
2. Untick **Open at login**, then **Quit**.
3. Remove the files:
   ```sh
   rm -rf ~/Applications/AlwaysOn.app ~/.local/bin/always-on ~/Library/Logs/AlwaysOn.log
   brew uninstall bclm   # optional
   ```

## Development

| File | What |
|---|---|
| `always-on.sh` | Does all the work: `on`, `off`, `status`, `install-tool` |
| `AlwaysOn.swift` | The menu bar app. Runs the script and shows its results |
| `test.sh` | Tests the script against fake `pmset` and `bclm`. Touches no real setting |
| `build.sh` | Tests, builds, signs (ad hoc), installs and opens the app |
| `Info.plist` | App info. `LSUIElement` keeps it out of the Dock |

```sh
./test.sh                  # tests only
./build.sh --no-install    # tests and build, no install
```

## License

[MIT](LICENSE). The battery limit uses [bclm](https://github.com/zackelia/bclm),
which is also MIT licensed and installed separately with Homebrew, not included
here.
