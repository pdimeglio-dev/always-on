# How Always On works

For anyone changing the code, or wanting to know exactly what runs as admin.

## One script, two front ends

`always-on.sh` does everything. The app never changes a setting itself: it runs
the script and reads what the script prints. The terminal command
`~/.local/bin/always-on` is a link to the same script inside the app, so the two
can't disagree.

The script prints one line per step:

```
RESULT <step> <OK|FAIL|SKIP> <message>
```

Steps are `tool` (install bclm), `awake` (pmset), `limit` (charge limit) and
`persist` (bclm's startup file). The app reads these lines to show the result of
the last run. The script always exits 0 after running, because AppleScript's
`do shell script` throws away the output of a command that fails.

`always-on status --machine` prints `key=value` lines for the app:

```
sleep=0
display=5
bclm=1
limit=80
persisted=1
startup=ok:80        # none | stale | ok:<limit>
battery=81%; charging
```

## What runs as admin

Turn On:

1. **As you:** if bclm is missing, `brew install zackelia/formulae/bclm`.
   Homebrew refuses to run as root, so this happens before the password box.
2. **As admin**, in one password box:
   `/bin/zsh <app>/Contents/Resources/always-on.sh on --log ~/Library/Logs/AlwaysOn.log`

The app runs step 2 with
`osascript … do shell script … with administrator privileges`, which shows the
standard macOS password box. Nothing is cached or stored.

In the terminal, `always-on on` re-runs itself with `sudo`.

## The steps

### awake

```
pmset -c sleep 0 displaysleep 5      # on
pmset -c sleep 10 displaysleep 10    # off
```

`-c` limits the change to the charger settings. Other settings, such as `womp`
(wake for network) and `tcpkeepalive`, are left as they are.

### limit

```
bclm write 80     # on
bclm write 100    # off
```

On Intel Macs, bclm writes the `BCLM` key in the System Management Controller
(the chip that controls charging), and `BFCL` (when the charging light turns
green) where the Mac has one. USB-C Macs don't.

bclm 0.1.0 prints errors but exits 0, so the script then runs `bclm read` and
reports a failure if the value didn't change.

### persist

The SMC limit resets at restart. `bclm persist` writes
`/Library/LaunchDaemons/com.zackelia.bclm.plist`, which runs
`[bclm path, "write", <limit>]` once at boot, and loads it.

The script reads that file with `PlistBuddy` and sorts it into one of three
states:

| State | Meaning | Turn On does |
|---|---|---|
| `none` | no file | `bclm persist` |
| `ok:<n>` | file points to a bclm that exists, limit `n` | nothing if `n` is 80, otherwise replaces it |
| `stale` | file points to a bclm that no longer exists | replaces it |

After `persist` it reads the file again and reports a failure unless it's
`ok:80`.

Turn Off runs `bclm unpersist`. bclm skips the delete when the file exists but
isn't loaded ("Already not persisting!") and still exits 0, so the script checks
the file is gone. If not, it runs `launchctl unload` and deletes it itself.

## Time limits

macOS has no `timeout` command. `run_timed` in the script uses Perl's `alarm`:
it runs the command in its own process group and, when time is up, stops the
whole group, so nothing the command started keeps running. Limits are 30
seconds per step, 10 seconds for reads, 5 minutes for Homebrew.

The app has its own limits on top: 15 seconds for `status` and 10 minutes for
the password box and the run.

## The app

`AlwaysOn.swift` is one AppKit file: an `NSStatusItem` with an `NSMenu`.

- **State is read, not remembered.** `status --machine` runs when the menu opens,
  every 60 seconds, and after each run. All commands run off the main thread.
- **Icon:** on means `sleep 0`, a limit under 100, and a valid startup file.
  Off means none of those, and no stale file. Anything else is "partly on".
- **Log:** the app creates `~/Library/Logs/AlwaysOn.log` as you, so the admin
  run appends to your file. It never recreates an existing log, because
  `FileManager.createFile` empties a file that's already there.
- **Open at login:** `SMAppService.mainApp.register()` first. If macOS refuses
  it for an ad hoc signed app, the app writes
  `~/Library/LaunchAgents/dev.dimeglio.alwayson.plist`, which runs
  `open -a AlwaysOn.app` at login. Either one counts as on; unticking removes
  both.

## Tests

`test.sh` runs the real script against fake `pmset` and `bclm` in a temporary
folder, with three test-only settings:

| Variable | Does |
|---|---|
| `ALWAYSON_PMSET`, `ALWAYSON_BCLM` | point at the fakes (`ALWAYSON_BCLM=none` acts as missing) |
| `ALWAYSON_DAEMON` | a fake startup file path |
| `ALWAYSON_NO_SUDO` | skip the password |

The fake bclm behaves like the real 0.1.0, including exiting 0 on errors, and
can be told to fail, fail silently, leave its startup file behind, or point the
file at a missing bclm. The tests cover on and off, running each twice, bclm
missing, each step failing while the others run, a hanging command being
stopped, the three checks above, and the log labels.
