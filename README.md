# Aerial Desktop

A small macOS menu bar app that keeps Apple's **own** aerial wallpaper playing on the
desktop all the time, the way it plays on the lock screen. There's no extra video layer:
the desktop, lock screen and Mission Control Spaces previews all show the same wallpaper.

## Features

- **Live aerials on the desktop.** The native wallpaper keeps playing while you work, and
  pauses while the screen is locked or asleep (macOS plays the lock screen itself).
- **A picture of what's playing** at the top of the menu, with its name, category and when the
  next one comes.
- **Next Aerial** and **Previous Aerial**. Shuffling gives every aerial a turn before one
  comes back.
- **Pick an Aerial** shows every aerial on your Mac with its picture, so you can choose exactly
  the one you want.
- **Category** shuffles all aerials, your favorites, or one category or place (Landscape →
  Yosemite, and so on), using Apple's own catalog.
- **Favorite** and **Never Show This One** for the aerial on screen. Hidden ones are left out
  of shuffling and downloads, and can be brought back under Category → Hidden.
- **Match the Time of Day** (in Options) picks bright aerials by day, dark ones at night, and
  in-between ones around sunrise and sunset. It counts whenever a new aerial is picked, so
  while Repeat is on, the current one stays. It works out daylight from your time zone's main
  city, and night or day from Apple's names and thumbnails. Nothing leaves your Mac, and it
  doesn't ask for your location.
- **Change Aerial** (in Options): when the video ends, every 30 minutes, every hour, every 3
  hours or once a day.
- **Download Aerials** downloads missing aerials from Apple's aerial server, by category or
  place. While downloading, the menu shows live progress bars for the current file and the
  whole queue, with speed and time left. Downloads continue after the app quits, crashes or
  the Mac restarts, picking up partway through the current file. Failed ones are retried.
  - **Disk space:** macOS marks aerials as purgeable and deletes them when the disk runs low.
    So downloads pause (keeping the queue) whenever there would be less than 15 GB really
    free, also when something else fills the disk, and resume by themselves once there's room. The free-space figure is real free
    space, not macOS's "available" number, which counts purgeable aerials as free.
  - **Removed aerials:** the menu shows how many aerials macOS has deleted since they were
    on this Mac, with a **Download Removed Again** item.
- **Repeat This Aerial** keeps the current aerial looping instead of moving on when its
  video ends. Next Aerial still switches, and the new one repeats.
- **Show in Control Center** puts the aerial in macOS's Now Playing controls (Touch Bar and
  Control Center): its name, Repeat On/Off, a still from the video, ⏯ (pause/resume), and
  ⏮ and ⏭ (Previous and Next Aerial). While nothing else is playing, the keyboard's play key controls it too.
- **Pause / Resume**, **Pause on Battery** and **Open at Login**.
- Follows changes you make in **System Settings → Wallpaper**. If you choose a photo or a
  color, the app stands by and leaves it alone.

## When something goes wrong

- **The wallpaper freezes:** the app notices within about half a minute and starts it again.
- **A macOS update drops something the app needs:** the app still opens, and its menu says so.
- **macOS deletes the aerial that's on screen** to free space: the app moves on to another one.
- **macOS is downloading an aerial itself:** switching waits until that's done, because it
  restarts macOS's engine and would leave the unfinished file behind for good.
- To see what the app has been doing (switches, pauses, locks, removed aerials, problems):

```bash
tail -50 ~/Library/Application\ Support/Aerial\ Desktop/log.txt
```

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
same tags on everything it downloads. Unfinished files are kept in
`~/Library/Application Support/Aerial Desktop/Unfinished`, and only complete videos are moved
into macOS's folder.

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
| Control-Option-Command-B (⌃⌥⌘B) | Previous Aerial (back) |
| Control-Option-Command-P (⌃⌥⌘P) | Pause / Resume |
| Control-Option-Command-R (⌃⌥⌘R) | Repeat This Aerial on / off |

The app also listens for a distributed notification, so scripts and Shortcuts can trigger
Next:

```bash
osascript -l JavaScript -e '$.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately("local.aerialdesktop.next", $(), $(), true)'
```

`local.aerialdesktop.downloadMissing` starts downloading every missing aerial.

## Tests

```bash
tests/run.sh          # everything, in well under a minute
tests/run.sh app      # one group
```

They run the app's real code in a sandbox with a stand-in for Apple's server, and never touch
your wallpaper, settings or aerials.

## Caveats

- No controls on the lock screen: the wallpaper plays there, but the Mac's lock screen doesn't
  show media controls (checked on macOS 27.4), and there is no supported way for an app to add
  its own.
- This relies on private Apple APIs, which may change in any macOS update. If they do,
  the menu says so, and the wallpaper falls back to normal behavior (a still frame between locks).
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

Quit the app from its menu, then delete `~/Applications/Aerial Desktop.app`,
`~/Library/Application Support/Aerial Desktop` and
`~/Library/LaunchAgents/local.aerialdesktop.plist`. The wallpaper stays on the last aerial. To
get macOS's own shuffle back, choose one in System Settings → Wallpaper.

Aerial videos and names belong to Apple. This project doesn't include any of them; it
uses the ones macOS manages on your Mac.
