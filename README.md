# dock-shake-bridge

Makes Droppy's shake-to-open file tray work for files and folders dragged out
of a Dock stack (the Downloads fan, grid or list).

## The problem

Droppy (17.0.0-nightly, closed source) starts watching for a shake only after
the system drag pasteboard changes while the mouse button is down. Drags that
start in a Dock stack use the Dock's own private pasteboard, so that pasteboard
never changes. Droppy's built-in "Dock folder/system drag workaround" only
switches on when the pointer reaches the notch, so the shake is ignored.
Measured on 2026-12-06 with Droppy's `DEBUG_DRAG_MONITOR` output: during a
folder drag from the Downloads stack the drag pasteboard's change count never
moved and `isDragging` stayed false for the whole shake.

Droppy also clears its drag state about two seconds into some drags
(`forceReset() - clearing stuck drag state`).

## What this does

A background agent app (no window, no Dock icon, no permissions needed) sleeps
until the left mouse button goes down (a global mouse-down monitor), then
follows the press at 60 Hz until release. Idle, it has zero wakeups and uses
about 8 MB of memory. `--poll` switches back to 20 Hz polling. When a press
lands on an open Dock stack (a Dock-owned window covering at least 90% of a
screen, so Notification Center's transparent overlay doesn't confuse it) and
turns into a drag (more than 10 pt plus 0.12 s), and the Dock hasn't touched
the drag pasteboard, it writes a file URL to the drag pasteboard. Droppy then
sees a file drag and the shake opens the tray.

The write runs in a short-lived child process (`--write PATH`) that declares
the types and writes them right away (`public.file-url`,
`NSFilenamesPboardType`, `public.url`). A lazy `writeObjects` from the agent
process itself was not readable by Droppy.

The URL is renewed at most once per drag, 2.4 s after the press, to survive
Droppy's reset. The renewal is skipped while the pointer is mid-shake
(a reversal in the last 0.4 s), once the tray is open (a Droppy window above
layer 100), or if anything else has written to the pasteboard. In testing,
renewing every second, or after the tray opened, broke later drags.

The drop itself still carries the Dock's real data: a folder dropped on the
tray arrives as that folder, whatever URL was written. Presses on the Dock's
own strip of icons (rearranging apps) are left alone. The URL written is the
Downloads folder (an AX lookup for the exact item is attempted but the Dock
doesn't expose one).

Known limit: a slow shake that straddles Droppy's ~2 s reset can need a second
shake.

## Install / remove

```
./install.sh
./install.sh uninstall
```

Installs `~/Library/Application Support/DockShakeBridge/DockShakeBridge.app`
(ad-hoc signed, `LSUIElement`) and the LaunchAgent
`local.nicholas.dock-shake-bridge`, which starts it with `open -g -j` at every
login.
Debug: run the binary inside the app with `--verbose`.

Remove it once Droppy arms the shake for Dock private-pasteboard drags itself.
