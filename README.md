# dispctl and Display Toggler

Two front ends for soft-disconnecting an external display on macOS and
connecting it again: the `dispctl` command-line tool and the Display Toggler
menu bar app. While a display is off, macOS treats it as unplugged (windows and
the main display move to the remaining screen) while the cable stays in, so a
Thunderbolt dock keeps charging the Mac and keeps its USB and Ethernet ports
working.

Both share one core (`Sources/DispCtlCore`), one state file and one lock, so a
display turned off in one can be turned back on in the other.

## Status

Built on an Apple silicon Mac with macOS 27.0.1 and Swift 6.4 (Command Line
Tools). On 2026-11-15, `dispctl` 0.2.0 was tested live there with an external
monitor on a Thunderbolt dock. `off --revert-after 15` (twice) and plain `off`
turned the display dark, and the timer or `on` brought it back with the
arrangement and main display as before. While it was off, it stayed off through
sleep and wake and through replugging the dock cable and the monitor cable,
until `on` ran; charging, the dock's Ethernet and its USB devices stayed up
throughout. The sleep, wake and replug tests have not been repeated since.

Version 0.3.0, the first with the app, has been in use on the same Mac since
then, and the app's switch turns the test monitor off and back on. On
2026-12-17, with 0.4.0, `off --revert-after 15` brought the monitor back with
its resolution, arrangement and main display as before, while charging and the
dock's USB devices stayed up. Quitting the app while it had the monitor off
turned the monitor back on and quit in under 2 s, also when a second quit
request was sent during the restore.

`forget`, new in 0.4.0, has run live from the command line: it refused the test
monitor while that was connected and off, and it dropped a test record saved
under an unused output and left the other record alone. The app's Forget…
button has run live on a test record. In 0.4.0, Return in its alert reached no
button; in 0.4.1, Return forgets, Escape cancels, and Copy Command copies the
`dispctl on` command.

In 0.4.2 the app follows `state.json` when it is written in place: on
2026-12-17 a test record written into the file that way appeared in the menu,
and writing the old contents back removed it. The fix for identical monitors
in `on` has not run live, as only one external monitor was at hand.

## Install

Each [release](https://github.com/stewemetal/MacDisplayToggler/releases) from
0.4.3 on has a package, `DisplayToggler-<version>.pkg`, for Macs with Apple
silicon and macOS 14 or later (the app has only run on macOS 27). It installs
Display Toggler in `/Applications` and `dispctl` in `/usr/local/bin`. The
package is unsigned and not notarized, and the app and `dispctl` in it are
signed ad hoc, so macOS blocks the package the first time you open it: in
System Settings › Privacy & Security, click Open Anyway and confirm, then open
the package again if Installer has not started. To check
the download, run `shasum -a 256 -c DisplayToggler-<version>.pkg.sha256` in
the folder that holds both files.

To update, quit Display Toggler, which turns back on the displays it turned
off (it asks first if one fails), then install the new package and open the
app. To remove it, quit Display Toggler, turn back on any display `dispctl`
turned off, and run:

```sh
sudo rm -rf /Applications/DisplayToggler.app /usr/local/bin/dispctl
sudo pkgutil --forget local.dispctl.pkg
```

Saved records and settings in `~/Library/Application Support/dispctl` stay;
delete that folder too to remove them.

## Build and test

```sh
./build.sh          # writes build/dispctl and build/DisplayToggler.app
./test.sh           # runs the unit tests
./package.sh        # runs build.sh, then writes build/DisplayToggler-<version>.pkg
```

The repo is a Swift package; `build.sh` and `test.sh` wrap `swift build` and
`swift test`. They work with the Command Line Tools alone. Two workarounds that
needs:

- `test.sh` passes the Swift Testing macro plugin's path, which SwiftPM does not
  find in the Command Line Tools by itself.
- The app spells one `@State` property without the macro (see
  `MenuButton`), because the Command Line Tools ship no SwiftUI macro plugin.

`build.sh` signs the app ad hoc, which is enough to run it on this Mac. To
install, copy `build/DisplayToggler.app` to `/Applications` and `build/dispctl`
to a directory on your `PATH`, such as `~/.local/bin`, both from the same build.

GitHub Actions runs `test.sh` and `package.sh` on every pull request
(`.github/workflows/test.yml`), on macOS 27 with the newest stable Xcode 27 on
the runner, then installs the package there and checks that it changed no
folder's mode or owner. Pushing an annotated tag (`git tag -a v0.4.4`) runs
`.github/workflows/release.yml`, which does the same and publishes a release
with the package. The tag must match the version in
`Sources/DispCtlCore/Errors.swift`. The first paragraph of the tag's message
becomes the release title; each later paragraph becomes one line of the notes,
which end with install steps. A tag that already has a release, even a draft
left by a failed run, is refused: delete that release and run the workflow
again by hand for the tag.

## Display Toggler (menu bar app)

Open `build/DisplayToggler.app`. It has no Dock icon; its menu bar icon is a
display, or a crossed-out rectangle while an external display is off. A menu
bar manager such as Hidden Bar may place it in its hidden section; Command-drag
it to where you want it.

The menu lists every connected external display, on or off, with a switch for
each. A display that dispctl or the app turned off, and that macOS now shows
only as an empty output, is listed as "Not detected; it may be unplugged". That
could be an unplugged monitor whose ID macOS keeps, or a monitor that reports
nothing about itself while off; neither has been measured (the test monitor reports
itself while off). The switch does what `dispctl off` and `dispctl on` do, with
the same safety rules. It is greyed out for the only active display. A display
listed as not detected also has a Forget… button, which asks first and then does
what `dispctl forget` does. The alert's Copy Command button copies the
`dispctl on` command to try instead, for a monitor that is still connected.

The list follows changes that `dispctl` or a hand edit makes to `state.json`,
whether the file is replaced or written in place: the app watches the file and
its folder through kqueue, without polling, and reloads 200 ms after a change.

When the app quits (Quit, or ⌘Q while its menu is open, logout, or `kill`), it
stops taking changes, waits for any change in progress, and turns back on every
display it turned off itself. Displays turned off with `dispctl` stay off, and
so do displays whose ID macOS no longer knows (unplugged); plug one in and turn
it on in the app or with `dispctl on`. A display listed as not detected is
tried anyway, which can take ten seconds per display; forget one that is gone
for good to stop that. If a display cannot be
turned back on, the app says why and asks before quitting. A crash or `kill -9`
skips all of this; use the recovery steps below.

Use the `dispctl` built alongside the app. `dispctl` 0.2.0 rewrites the state
file without the marks that tell the app which displays it turned off, and the
app then leaves those displays off when it quits.

## Commands

| Command | What it does |
| --- | --- |
| `dispctl list [--all]` | Every display macOS knows about: ID, name, UUID, vendor:model:serial, built-in or external, active, online, main, and whether dispctl disabled it. `--all` also shows the unused display outputs that SkyLight lists. |
| `dispctl status [target]` | Whether the target is on or off (and which front end turned it off), with its ID, UUID and flags. |
| `dispctl off [target]` | Disables the target and prints the command that brings it back. |
| `dispctl off [target] --revert-after <s>` | Disables the target, then re-enables it `s` seconds after it went off (1 to 3600). Ctrl-C, closing the terminal or `kill` (SIGTERM) re-enables it early, right after the disable step if it comes during it; one that arrives before the disable request goes out cancels it instead. Use this for first tries on a new setup. |
| `dispctl on [target]` | Re-enables the target and puts back the arrangement and resolution saved by `off` where macOS did not. Since macOS makes the display at the arrangement's origin the main one, that includes the main display. `--no-restore` skips the restore. |
| `dispctl toggle [target]` | `off` if the target is on, `on` if it is off. |
| `dispctl forget [target]` | Drops the saved record of a display that is gone for good, and the arrangement saved with it. `list` stops showing it, and if Display Toggler turned it off, the app's quit stops trying to turn it on. A default display set with `set-default` stays set. A display ID also finds the record `list` shows on that display's row. Refuses while a connected display that is off may be the one the record is for, and, unless the record's monitor is on, when SkyLight's display list is unavailable. Turn that display on with `on id:<ID>`, then run `forget` again if `list` still shows the record. |
| `dispctl set-default <target>` | Chooses the display used when a command gets no target. |

`off`, `on`, `toggle` and `forget` accept `--dry-run`, which runs every check and prints
what would happen without changing a display or the saved state.

A target can be a display ID (`4` or `id:4`), a UUID (`uuid:<UUID>` or the bare
UUID), hardware numbers (`vendor:model` or `vendor:model:serial`, as `list`
prints them) or part of the name (`name:WIDE34` or `WIDE34`). With no target,
commands use the default display; if none is set, they use the one display
dispctl has disabled. The default is stored by UUID and vendor:model:serial,
never by display ID, because IDs can change across replug and restart. If the
monitor's UUID changes, dispctl refuses to guess; run `set-default` again.

Exit status: 0 done, 1 failed, 2 usage error, 3 refused for safety, 4 display
or saved record not found. Every failure prints a message to standard error.

## Safety rules

These hold for both front ends.

- The built-in display is never disabled or enabled.
- The last active display is never disabled, for example when the lid is
  closed; this is checked again immediately before the change.
- If a disable request goes out but the display is still on after 6 seconds,
  dispctl asks for it to stay on, reports the failure, and keeps its record, so
  `dispctl on` can still find the display if it goes dark later.
- A display whose UUID differs from the saved one is never acted on, and a
  saved display ID that now belongs to another monitor is refused.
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
2. Log out and back in. By Apple's documentation the session-scoped change
   ends with the session; not yet tested.
3. Restart the Mac.

Replugging the monitor cable, or the dock cable, does not help: macOS saw the
monitor leave and come back and kept it off (tested on macOS 27.0.1).

## Files

`~/Library/Application Support/dispctl/`:

- `config.json`: the default display, as UUID plus vendor:model:serial.
- `state.json`: one record per display dispctl or the app has disabled: last
  display ID, UUID, vendor:model:serial, name, which front end turned it off,
  display mode, and the position and size of every active display at the time.
  A disable writes it before it changes anything. `on` removes it once the
  display is back and the arrangement is restored. If the restore fails, the
  record stays, marked pending, so a later `on` can retry. A record for a
  display that came back some other way (a restart) is cleared by the next `on`
  without touching the arrangement. `dispctl forget`, or Forget… in the app,
  drops the record of a monitor that is gone for good.
- `lock`: serialises everything that reads or changes displays or these files,
  across the CLI and the app, so neither shows the other's change half done.

## How it works

macOS has no public API to disconnect a display. The core calls the private
SkyLight function `SLSConfigureDisplayEnabled` between the public
`CGBeginDisplayConfiguration` and `CGCompleteDisplayConfiguration`. It finds the
function at run time with `dlopen`/`dlsym`, so if a macOS update removes it,
both front ends report that instead of crashing. CoreGraphics exports the same
function as `CGSConfigureDisplayEnabled`, and the core falls back to that name.

The signature `CGError SLSConfigureDisplayEnabled(CGDisplayConfigRef,
CGDirectDisplayID, bool)` comes from disassembling the function on macOS
27.0.1: it null-checks the first argument as a `CGSConfigData *`, validates the
second through `get_canonical_display_id(int)` (only when disabling), and tests
bit 0 of the third. The public `CGBeginDisplayConfiguration` resolves into
SkyLight too, so the configuration object and the private call belong to the
same library.

While the test monitor was disabled, it kept its display ID, stayed in SkyLight's
private `SLSGetDisplayList`, and still reported its vendor:model:serial, but
macOS reported no UUID for it. To find a disabled display again, `on` matches
its UUID, then vendor:model:serial on displays that report no UUID, then the
display ID saved in `state.json`.
Once it has asked for the display to come back, `on` waits for it among the
displays that were not active before, so an identical monitor that was already
on is not taken for it.

Display names come from CoreDisplay's private
`CoreDisplay_DisplayCreateInfoDictionary`, in the user's preferred language;
unlike `NSScreen`, it works off the main thread and is asked afresh on every
call. The built-in display is listed as "Built-in display" (0.2.0 used the
`NSScreen` name, "Built-in Retina Display", so `name:retina` no longer finds
it).

For a display ID that no longer exists, CoreGraphics reports vendor and model
0xFFFFFFFF, and `CGDisplayIsBuiltin` returns -1, which reads as true; such IDs
are left out of the display list, and `on` reports the display as not
connected.

## License

MIT; see `LICENSE`.
