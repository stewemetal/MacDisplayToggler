# dispctl

A command-line helper that soft-disconnects an external display on macOS and
connects it again. While the display is off, macOS treats it as unplugged:
windows move to the remaining screen and the main display moves with them. The
cable stays in, so a Thunderbolt dock keeps charging the Mac and keeps its USB
and Ethernet ports working.

Built and checked on an Apple silicon Mac running macOS 27.0.1 with Swift 6.4.

## Build

```sh
./build.sh          # writes build/dispctl
```

`build.sh` runs `swiftc` on the single source file `dispctl.swift`. No Xcode
project or package dependencies are involved.

## Commands

| Command | What it does |
| --- | --- |
| `dispctl list [--all]` | Every display macOS knows about: ID, name, UUID, vendor/model/serial, built-in or external, active, online, main, and whether dispctl disabled it. `--all` also shows the unused display outputs that SkyLight lists. |
| `dispctl status [target]` | Whether the target is on or off, with its ID, UUID and flags. |
| `dispctl off [target]` | Disables the target. |
| `dispctl off [target] --revert-after <s>` | Disables the target, then re-enables it after `s` seconds. Ctrl-C, closing the terminal or `kill` re-enables it early. Use this for first tries on a new setup. |
| `dispctl on [target]` | Re-enables the target and restores the arrangement, main display and resolution saved by `off` if macOS did not restore them itself. `--no-restore` skips that step. |
| `dispctl toggle [target]` | `off` if the target is on, `on` if it is off. |
| `dispctl set-default <target>` | Chooses the display used when a command gets no target. |

`off`, `on` and `toggle` accept `--dry-run`, which runs every check and prints
what would happen without changing anything.

A target can be a display ID (`4` or `id:4`), a UUID (`uuid:<UUID>` or the bare
UUID), hardware numbers (`vendor:model` or `vendor:model:serial`, as `list`
prints them) or part of the name (`name:WIDE34` or `WIDE34`). The default target is
stored by UUID and vendor/model/serial, never by display ID, because IDs can
change across replug and restart.

Exit status: 0 done, 1 failed, 2 usage error, 3 refused for safety, 4 display
not found. Every failure prints a message to standard error.

## Safety rules

- dispctl never disables the built-in display.
- It refuses to disable the last active display, for example when the lid is
  closed, because no screen would remain.
- Changes are scoped to the login session (`kCGConfigureForSession`), so logging
  out or restarting always brings the display back.

## Recovery if the monitor stays dark

1. Run `dispctl on`. If you cannot see a screen, open Terminal blind or over SSH
   and run it there.
2. Unplug the monitor's cable at the dock and plug it back in.
3. Restart the Mac. dispctl's changes last only for the login session.

## Files

`~/Library/Application Support/dispctl/`:

- `config.json`: the default display, as UUID plus vendor/model/serial.
- `state.json`: one record per display dispctl has disabled: last display ID,
  UUID, vendor/model/serial, name, display mode, and the origin of every active
  display at the time. `off` writes it before it changes anything, and `on`
  removes it.
- `lock`: serialises commands that change displays.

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

After a display is disabled, macOS stops reporting a UUID for it, as it does for
any offline display. To find it again, `on` matches vendor/model/serial and
prefers the display ID saved in `state.json`. `list` also reads SkyLight's
private `SLSGetDisplayList`, which includes displays the public online and
active lists leave out.
