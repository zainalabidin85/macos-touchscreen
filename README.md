# macos-touchscreen

Make a touchscreen monitor work on macOS when it does nothing out of the box.

<img src="docs/demo.gif" width="800" alt="touchmouse demo: pinch-zoom in Maps, flick scrolling, hold to right-click, three-finger Mission Control, and drawing on a lecture PDF with Show Touches">

macOS has no touch input pipeline for external HID touchscreens. This small menu-bar app
reads the touch controller directly and turns touches into the events a trackpad sends:
clicks, scrolls with native momentum and edge bounce, pinch to zoom, and Mission Control
swipes, so the screen feels close to a touchscreen Mac.

Developed and tested on an LG monitor with an **LGD AIT Touch Controller** (Melfas,
USB `1fd2:6103`) on an Apple Silicon Mac mini running macOS 26. There are no IDs to
configure: the tool finds any connected HID touchscreen by itself, so other monitors that
use the standard Windows touch HID layout should work too; see [Other monitors](#other-monitors).

## Gestures

| Touch | Result |
|---|---|
| Tap | Click |
| Two quick taps | Double-click |
| Drag one finger | Scroll, like a phone; a quick flick keeps coasting, and pages bounce at the edges (`--invert-scroll` reverses the direction) |
| Hold one finger still for 0.6 s, then move | Click-and-drag (select text, move windows) |
| Hold one finger still for 0.6 s, then lift | Right-click |
| Tap with two fingers | Right-click |
| Drag two fingers | Scroll; swipe sideways to go back/forward in browsers |
| Pinch two fingers | Zoom (Maps, Preview, Photos, Safari) |
| Swipe three fingers up | Mission Control |
| Swipe three fingers down | App Exposé (windows of the current app) |
| Swipe three fingers left / right | Switch desktop (Space) |

The pointer hides while you touch and comes back as soon as you move a real mouse or
trackpad (`--show-cursor` keeps it visible).

When you hold a finger still, a small glass disc with a ring of light appears under it. The ring
fills during the 0.6 s hold, pulses when lifting will right-click, and bursts outward when
the right-click fires. Quick taps never show it. On macOS 26 and later the disc is Liquid
Glass; on older versions it is a frosted blur. `--no-hold-ring` turns it off.

Three-finger swipes use the Control + arrow shortcuts, so they must be enabled in
**System Settings > Keyboard > Keyboard Shortcuts > Mission Control**.
Pinch-to-zoom and pointer hiding use undocumented macOS interfaces; if a future macOS
update breaks them, the other gestures keep working. There is no rotate gesture, and apps
never see real multi-touch: they get mouse, scroll and zoom events.


## Install

### With Homebrew

If you use [Homebrew](https://brew.sh), one command installs it:

```sh
brew install --cask zainalabidin85/tap/touchmouse
```

Later, `brew upgrade --cask touchmouse` updates it. The first launch still needs
**Open Anyway** and the two permissions: follow steps 2 to 6 below.

### From a release (no Xcode needed)

It takes about two minutes, and you only do it once. touchmouse runs on Apple Silicon and
Intel Macs with macOS 13 or later.

**1. Download and copy the app.** Download `touchmouse-v1.7.0-macos.dmg` from the
[Releases page](https://github.com/zainalabidin85/macos-touchscreen/releases) and open it.
Drag **touchmouse** onto the **Applications** folder.

<img src="docs/install/1-drag-to-applications.png" width="460" alt="The disk image window: drag touchmouse onto Applications">

**2. Open it once, and click Done.** Open **touchmouse** from your Applications folder.
The first time, macOS says it can't verify the app. That's expected: touchmouse is free
and isn't notarized, because there's no paid Apple Developer account behind it. Click
**Done** (not Move to Trash).

<img src="docs/install/2-not-opened.png" width="230" alt="macOS dialog: touchmouse Not Opened, with Move to Trash and Done buttons">

**3. Allow it in Privacy & Security.** Open **System Settings > Privacy & Security** and
scroll to the bottom. Next to *"touchmouse" was blocked to protect your Mac*, click
**Open Anyway**. macOS asks once more: click **Open Anyway** again and enter your Mac
password if it asks for it.

<img src="docs/install/3-open-anyway.png" width="460" alt="Privacy & Security, Security section: Open Anyway next to touchmouse was blocked">

**4. Give touchmouse its two permissions.** The touchmouse window opens. Click
**Open Settings…** next to **Input Monitoring**.

<img src="docs/install/4-permissions-needed.png" width="460" alt="touchmouse window: Input Monitoring and Accessibility both Needed, each with an Open Settings button">

**5. Switch touchmouse on.** In the list that opens, switch **touchmouse** on (the button
has already added it to the list). Then go back to the touchmouse window, click
**Open Settings…** next to **Accessibility**, and switch it on there too.

<img src="docs/install/5-switch-on.png" width="460" alt="System Settings: touchmouse switched on in Input Monitoring and in Accessibility">

**6. Done.** Both permissions turn green, and the window shows your touchscreen as
connected. If macOS needs a restart of the app to apply Input Monitoring, the window shows a
**Restart touchmouse** button. Touch the screen: it works.

<img src="docs/install/6-all-set.png" width="460" alt="touchmouse window: Input Monitoring On, Accessibility On, LGD AIT Touch Controller connected">

From now on touchmouse lives in the menu bar (the hand icon) and starts at every login.
The menu has **Drawing Mode**, **Show Touches**, **Pause Touch**, **Settings…** and **Quit**.
Opening the app again from Applications also shows the Settings window.

<img src="docs/install/7-menu.png" width="250" alt="The touchmouse menu: Drawing Mode, Show Touches, Pause Touch, Settings, Quit">

**Drawing Mode** is for sketching and whiteboard apps (Excalidraw, Paint-style apps): a
one-finger drag draws (holds the mouse button down) instead of scrolling. A tap is still a
click, and two-finger scroll, pinch-zoom, two-finger right-click and three-finger swipes
still work, so you can pan and zoom the canvas without leaving it. The menu-bar icon turns
into a pencil while it's on. It switches off when touchmouse restarts (`--draw` starts it on).

**Show Touches** draws a soft circle under every finger on the screen, like iPhone's Show
Touches, so screen recordings, demos and an audience can see where and with how many
fingers you touch. It is off by default; turn it on from the menu or in Settings (it stays
on across restarts; `--show-touches` turns it on for one run).

Updates keep the permissions: every release is signed with the same certificate, so macOS
recognises a new version as the same app. (Versions before 1.5.0 were signed per build;
updating from one of those needs the permissions granted once more.)

**Upgrading from 1.4.x or earlier**, which ran as a command-line LaunchAgent: the app
removes the old `com.touchmouse` LaunchAgent and its files the first time it starts, so
the two never run at once. You can delete the old Privacy & Security entries for
`touchmouse` that pointed into `~/Library/Application Support/touchmouse/`.

To uninstall: choose **Quit touchmouse** from its menu, drag the app to the Bin, and remove
its entries under Privacy & Security. Or, from a source checkout, run `./install.sh --uninstall`.

### Settings

The Settings window has:

- **Scrolling speed** (1× follows the finger) and **glide**, how long a flick keeps coasting
- **Reverse scroll direction**
- **Show a ring under a held finger**
- **Hide the pointer while touching**
- **Show a circle under each finger** (Show Touches)
- **Open touchmouse at login**

Changes apply immediately.

<img src="docs/install/settings.png" width="460" alt="The touchmouse Settings window">

### From source

Building needs only the **Xcode Command Line Tools** (`xcode-select --install`, about 1 GB),
not the full Xcode app.

```sh
./install.sh             # build touchmouse.app, copy it to /Applications and open it
./build-app.sh           # just build dist/touchmouse.app
./package.sh             # build the universal release disk image into dist/
```

`build-app.sh` signs with a code-signing certificate named **touchmouse Code Signing** if
one is in your keychain (or the identity in `TOUCHMOUSE_SIGN_IDENTITY`). A self-signed one
is enough, and keeping the same certificate is what lets permissions survive rebuilds.
Without one it signs ad hoc, and each build needs the permissions granted again.

### Command line

The app's binary also runs from Terminal. Options given there override the saved settings
for that run; quit the menu-bar app first so the two don't both handle touches.

```
T=/Applications/touchmouse.app/Contents/MacOS/touchmouse
$T --displays          list displays and their indexes
$T --display N         map touches to display N (default: main display)
$T --invert-scroll     reverse scroll direction
$T --scroll-speed X    scroll speed relative to finger movement (default 1.0)
$T --glide S           how long a flick coasts, in seconds (default 0.65; larger = longer)
$T --show-cursor       keep the pointer visible while touching
$T --no-hold-ring      don't show the ring under a held finger
$T --probe             print raw HID values while you touch (for debugging)
```

Run this way, the permissions belong to the terminal app instead.

## Permissions

touchmouse needs two permissions, both under **System Settings > Privacy & Security**:

- **Input Monitoring** to read the touch controller.
- **Accessibility** to post clicks, scrolls and zooms.

The Settings window shows whether each is on and opens the right list for you. The app's
log is `~/Library/Logs/touchmouse.log` (also visible in Console.app).

## Other monitors

Nothing needs configuring. At startup (and whenever a touchscreen is plugged in),
`touchmouse` finds every HID device that reports itself as a touch screen (Digitizer usage
page 0x0D, usage 0x04) and prints its name and `vendor:product` IDs. If the device has
the standard Device Mode feature (0x0D/0x52), it's set to 2 (multi-input), which is what
Windows does and what wakes up controllers that stay silent on macOS. Controllers without
it are used as they are.

If touches still don't work:

1. Run `touchmouse --probe` and touch the screen. No output means no touch data arrives;
   no "touch enabled" line means the screen wasn't recognised as a touchscreen.
2. Dump the report descriptor with `tools/desc.swift`. `touchmouse` expects a digitizer
   with per-finger collections containing Tip Switch (0x0D/0x42) and X/Y (0x01/0x30, 0x31).
3. `tools/mode.swift <mode>` sets the Device Mode by hand and prints raw reports.

## Files

- `touchmouse.swift` — the app and command-line tool (one file)
- `build-app.sh` — build and sign `touchmouse.app`
- `package.sh` — build the universal release disk image
- `install.sh` — build from source, install to /Applications and open it (`--uninstall` removes it)
- `AppIcon.icns` — the app icon, drawn by `tools/make-icon.swift`
- `tools/` — small diagnostics used to work this out (`desc`, `diag`, `mode`, `perm`)

## License

MIT
