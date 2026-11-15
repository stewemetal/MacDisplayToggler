# dispctl

A command-line helper that soft-disconnects an external display on macOS and
connects it again. The aim is that while the display is off, macOS treats it as
unplugged (windows and the main display move to the remaining screen) while the
cable stays in, so a Thunderbolt dock keeps charging the Mac and keeps its USB
and Ethernet ports working.

## Status

Built on an Apple silicon Mac with macOS 27.0.1 and Swift 6.4. `list`,
`status`, target matching, the safety refusals and `--dry-run` have been run
there. A live `off`/`on` has not been run yet, so whether macOS 27 honours the
private call is still open; see "How it works".

## Build

```sh
./build.sh          # writes build/dispctl
```

`build.sh` runs `swiftc` on the single source file `dispctl.swift`. No Xcode
project or package dependencies are involved.

## Commands

| Command | What it does |
| --- | --- |
| `dispctl list [--all]` | Every display macOS knows about: ID, name, UUID, vendor:model:serial, built-in or external, active, online, main, and whether dispctl disabled it. `--all` also shows the unused display outputs that SkyLight lists. |
| `dispctl status [target]` | Whether the target is on or off, with its ID, UUID and flags. |
| `dispctl off [target]` | Disables the target and prints the command that brings it back. |
| `dispctl off [target] --revert-after <s>` | Disables the target, then re-enables it `s` seconds after it went off (1 to 3600). Ctrl-C, closing the terminal or `kill` (SIGTERM) re-enables it early, right after the disable step if it comes during it; one that arrives before the disable request goes out cancels it instead. Use this for first tries on a new setup. |
| `dispctl on [target]` | Re-enables the target and puts back the arrangement and resolution saved by `off` where macOS did not. Since macOS makes the display at the arrangement's origin the main one, that includes the main display. `--no-restore` skips the restore. |
| `dispctl toggle [target]` | `off` if the target is on, `on` if it is off. |
| `dispctl set-default <target>` | Chooses the display used when a command gets no target. |

`off`, `on` and `toggle` accept `--dry-run`, which runs every check and prints
what would happen without changing a display or the saved state.

A target can be a display ID (`4` or `id:4`), a UUID (`uuid:<UUID>` or the bare
UUID), hardware numbers (`vendor:model` or `vendor:model:serial`, as `list`
prints them) or part of the name (`name:WIDE34` or `WIDE34`). With no target,
commands use the default display; if none is set, they use the one display
dispctl has disabled. The default is stored by UUID and vendor:model:serial,
never by display ID, because IDs can change across replug and restart. If the
monitor's UUID changes, dispctl refuses to guess; run `set-default` again.

Exit status: 0 done, 1 failed, 2 usage error, 3 refused for safety, 4 display
not found. Every failure prints a message to standard error.

## Safety rules

- dispctl never disables or enables the built-in display.
- It refuses to disable the last active display, for example when the lid is
  closed, and checks again immediately before the change.
- If a disable request goes out but the display is still on after 6 seconds,
  dispctl asks for it to stay on, reports the failure, and keeps its record, so
  `dispctl on` can still find the display if it goes dark later.
- It never acts on a display whose UUID differs from the saved one, and refuses
  when the saved display ID now belongs to another monitor.
- Changes are committed for the login session (`kCGConfigureForSession`). By
  Apple's documentation for that option, logging out or restarting reverts
  them; this has not been tested with the private call yet.

`--revert-after` cannot help when the process is killed with `kill -9`, when the
private call itself hangs, or when `on` is broken, since it uses the same code
as `on`. When the disable step fails, `off` exits at once and no timer runs; if
the outcome is unclear, it prints the command that brings the display back.
Keep the recovery steps below at hand for first tries.

## Recovery if the monitor stays dark

1. Run `dispctl on` (or the command `off` printed) in a Terminal window of your
   login session, typing blind if no screen is visible. Running it over SSH is
   untested and may fail, because SSH sessions often cannot reach the window
   server.
2. Unplug the monitor's cable at the dock and plug it back in.
3. Restart the Mac.

## Files

`~/Library/Application Support/dispctl/`:

- `config.json`: the default display, as UUID plus vendor:model:serial.
- `state.json`: one record per display dispctl has disabled: last display ID,
  UUID, vendor:model:serial, name, display mode, and the position and size of
  every active display at the time. `off` writes it before it changes anything.
  `on` removes it once the display is back and the arrangement is restored. If
  the restore fails, the record stays, marked pending, so a later `on` can
  retry. A record for a display that came back some other way (replug,
  restart) is cleared by the next `on` without touching the arrangement.
- `lock`: serialises dispctl commands that change displays or files.

## How it works

macOS has no public API to disconnect a display. dispctl calls the private
SkyLight function `SLSConfigureDisplayEnabled` between the public
`CGBeginDisplayConfiguration` and `CGCompleteDisplayConfiguration`. It finds the
function at run time with `dlopen`/`dlsym`, so if a macOS update removes it,
dispctl reports that instead of crashing. CoreGraphics exports the same
function as `CGSConfigureDisplayEnabled`, and dispctl falls back to that name.

The signature `CGError SLSConfigureDisplayEnabled(CGDisplayConfigRef,
CGDirectDisplayID, bool)` comes from disassembling the function on macOS
27.0.1: it null-checks the first argument as a `CGSConfigData *`, validates the
second through `get_canonical_display_id(int)` (only when disabling), and tests
bit 0 of the third. The public `CGBeginDisplayConfiguration` resolves into
SkyLight too, so the configuration object and the private call belong to the
same library.

macOS reports no UUID for an offline display (measured for the built-in display
with the lid closed); whether a disabled external display behaves the same is
still to be measured. To find a disabled display again, `on` matches its UUID,
then vendor:model:serial on displays that report no UUID, then the display ID
saved in `state.json`. `list` also reads SkyLight's private `SLSGetDisplayList`,
which includes displays the public online and active lists leave out.
