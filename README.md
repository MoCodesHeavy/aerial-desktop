# Aerial Desktop

A small macOS menu bar app that keeps Apple's **own** aerial wallpaper playing on the
desktop all the time, the way it plays on the lock screen. There's no extra video layer:
the desktop, lock screen and Mission Control Spaces previews all show the same wallpaper.

## Features

- **Live aerials on the desktop.** The native wallpaper keeps playing while you work, and
  pauses while the screen is locked or asleep (macOS plays the lock screen itself).
- **Now Playing** shows the aerial's name and category, for example "South Africa · Earth".
- **Next Aerial** switches to another aerial.
- **Category** shuffles all aerials, or one category or place (Landscape → Yosemite, and so
  on), using Apple's own catalog.
- **Download Aerials** downloads missing aerials from Apple's aerial server, by category or
  place. While downloading, the menu shows live progress bars for the current file and the
  whole queue, with speed and time left. Downloads continue after the app quits or the Mac
  restarts, picking up partway through the current file, and failed downloads are retried.
  - **Disk space:** macOS marks aerials as purgeable and deletes them when the disk runs low.
    So downloads pause (keeping the queue) whenever they would leave less than 15 GB really
    free, and resume by themselves once there's room. The free-space figure is real free
    space, not macOS's "available" number, which counts purgeable aerials as free.
  - **Removed aerials:** the menu shows how many aerials macOS has deleted since they were
    on this Mac, with a **Download Removed Again** item.
- **Repeat This Aerial** keeps the current aerial looping instead of moving on when its
  video ends. Next Aerial still switches, and the new one repeats. It needs a specific
  aerial on screen, so with macOS's own Shuffle All, press Next first.
- **Show on Lock Screen** puts the aerial in macOS's Now Playing controls (lock screen and
  Control Center): its name, Repeat On/Off, a still from the video, and ⏯ (pause/resume)
  and ⏭ (Next Aerial). While nothing else is playing, the keyboard's play key controls it too.
- **Pause / Resume**
- Follows changes you make in **System Settings → Wallpaper**.

## How it works

macOS's wallpaper engine (`WallpaperAgent`) animates aerials while it's in its "idle"
presentation mode. Apple's private `Wallpaper.framework` lets a client hold an idle
assertion (`WallpaperPresentationModeAssertion.takeIdleAssertion()`), the same mechanism
WindowManager uses around locking. While the app holds it, the real wallpaper keeps
playing. It needs no code injection, and System Integrity Protection stays on.

To switch aerials, the app writes the choice to the wallpaper store
(`~/Library/Application Support/com.apple.wallpaper/Store/Index.plist`), then restarts
`WallpaperAgent`. macOS's own settings call for this only works for System Settings.

macOS tags each aerial it downloads with two extended attributes, `SourceURL` and `LastETag`,
and downloads a video again if its `SourceURL` isn't the one in the catalog. The app sets the
same tags on everything it downloads, and doesn't switch aerials by itself while the engine
is downloading, because restarting the engine leaves the unfinished file behind.

`WallpaperShim/` contains a hand-written Swift interface and link stub for the few
private calls the app makes. `build.sh` regenerates the stub from your Mac's framework.

## Build

Requires macOS 27 on Apple silicon and the Xcode command-line tools.

```bash
./build.sh            # build and install to ~/Applications
./build.sh --login    # also start at login
```

## Keyboard shortcuts

These work in any app:

| Shortcut | Action |
|---|---|
| Control-Option-Command-N (⌃⌥⌘N) | Next Aerial |
| Control-Option-Command-P (⌃⌥⌘P) | Pause / Resume |
| Control-Option-Command-R (⌃⌥⌘R) | Repeat This Aerial on / off |

The app also listens for a distributed notification, so scripts and Shortcuts can trigger
Next:

```bash
osascript -l JavaScript -e '$.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately("local.aerialdesktop.next", $(), $(), true)'
```

`local.aerialdesktop.downloadMissing` starts downloading every missing aerial.

## Caveats

- This relies on private Apple APIs, which may change in any macOS update. If they do,
  the wallpaper falls back to normal behavior (a still frame between locks).
- Switching to a specific aerial briefly restarts the wallpaper engine, so the desktop
  may flicker.
- Playing 4K video all the time uses some GPU and battery.

## If you used a version from before December 21, 2026

Older versions didn't set those tags, so macOS kept downloading the same aerials again and
left unfinished files behind, tens of gigabytes in one case. Update the app first (it tags
the aerials you already have), then delete the leftover `CFNetworkDownload_*.tmp` files in
`~/Library/Containers/com.apple.wallpaper.extension.aerials/Data/tmp`. macOS protects that
folder, so your terminal app needs Full Disk Access while you do this. Turn it off afterwards.

## Uninstall

Quit the app from its menu, then delete `~/Applications/Aerial Desktop.app` and
`~/Library/LaunchAgents/local.aerialdesktop.plist`.

Aerial videos and names belong to Apple. This project doesn't include any of them; it
uses the ones macOS manages on your Mac.
