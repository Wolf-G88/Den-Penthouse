# Den Penthouse and Den Text Editor on ZigOS

*December 28, 2026. Prepared for the ZigOS project. Nothing in the ZigOS repository has been changed.*

Wolf is thinking about offering the Den programs on ZigOS as an optional second
look beside ZigOS's original design. This document covers two of them: the file
manager and the text editor. The other Den programs come from their own projects.

**In short:** both apps start and work on ZigOS. **The fix for USB drives, Windows
(NTFS) drives and the live ZigOS stick is already included** in Den Penthouse 0.2.9,
the version covered here. What is left is on the ZigOS side: a few small desktop
changes and a switch between the looks.

## At a glance

| | Den Penthouse | Den Text Editor |
| --- | --- | --- |
| What it is | file manager, and the file picker for other programs | editor for text, code and Markdown |
| Version covered | 0.2.9 (has the ZigOS drive fix; not in the package repository yet) | 0.1.2 (current release) |
| Zig version | **0.15.2, the same as ZigOS** | **0.15.2, the same as ZigOS** |
| What draws its windows | **its own code. No GTK or Qt.** It talks X11 directly, so it needs Xwayland | the same code |
| Libraries needed | none, fully static (musl) | none, fully static (musl) |
| Processor | any 64-bit x86 | any 64-bit x86 |
| Program size | 1.3 MB | 0.7 MB |
| Memory seen on ZigOS | about 5 MB, plus about 26 MB for Xwayland, shared by all X11 apps | about 4.5 MB, same Xwayland |
| License | MIT, can ship in a GPL-3.0 system | MIT |
| Program name | `penthouse` | `den-text-editor` |

No Zig version change is needed. Both were built with Zig 0.15.2 from the source
covered here, and their tests passed.

**Who supplies the editor:** Wolf's "Den Penthouse Room" project has been
developing it since December 24. Version 0.1.2 is merged and published here, and
no newer editor source was found on GitHub. Ask that project whether it has
something newer before shipping.

## Where to get it

Everything is in one public repository, <https://github.com/Wolf-G88/Den-Penthouse>:

| What | Where |
| --- | --- |
| Source of both apps, with the drive fix | branch `claude/project-thread-j0adze` until it is merged, then `main` |
| This document | `docs/zigos-handoff.md` in the same place |

Take the source from there and not from an older package: published packages up to
Den Penthouse 0.2.8 don't have the drive fix. Clone it with git 2.42 or newer, because
the repository uses SHA-256 object names.

## Source files

Both apps are built from one source tree.

| Files | Used by |
| --- | --- |
| `build.zig` | both; holds both version numbers |
| `src/x11.zig`, `gfx.zig`, `text.zig` | both: windows and input, drawing, fonts |
| `src/fsx.zig`, `edit.zig`, `ini.zig`, `dbus.zig` | both: files and drives, text fields, settings, D-Bus |
| `src/main.zig`, `app.zig`, `ui.zig` | Den Penthouse: start, behaviour, screen |
| `src/ops.zig`, `scan.zig`, `thumbs.zig` | Den Penthouse: copy/move/archives, folder reading, previews |
| `src/assoc.zig`, `setup.zig`, `service.zig`, `chooser.zig` | Den Penthouse: "Open with", becoming the default, portal service, file picker |
| `src/config.zig` | Den Penthouse: settings |
| `src/editor.zig`, `src/editor/` | Den Text Editor |
| `vendor/` | public domain stb headers for fonts and pictures |
| `pkg/`, `pkg/editor/` | icons, menu entries and packaging scripts |

## Building

```sh
zig build --release=safe    # zig-out/bin/penthouse and zig-out/bin/den-text-editor
zig build test              # tests of both
```

`pkg/make.sh` and then `pkg/editor/make.sh` make the packages, in that order,
because the first one empties `dist/`. Both read the Zig program from `ZIG`, for
example `ZIG=/path/to/zig pkg/make.sh`.

## How they fit beside what ZigOS has

Checked against ZigOS `main` at `55f0d50` (V1.3, December 28).

| Job | ZigOS today | Den version |
| --- | --- | --- |
| Files | `zfiles` (GTK3, Wayland) | `penthouse` |
| Text | `zedit` (GtkSourceView) | `den-text-editor` |
| File picker for other programs | the GTK one | `penthouse --portal` |

They don't clash. Program names, settings folders (`~/.config/penthouse`,
`~/.config/den-text-editor`) and window names differ. `zfiles` and Den Penthouse
use the same Trash folder, `~/.local/share/Trash`.

**Keep `zfiles` installed even in the Den look.** The admin password window
`zoo-ask` is a link to it, and the desktop uses it to open and paste files.

## What was tested

A private test copy of ZigOS was made from the published universal 7 image
(`v2026.12.06`) with the main programs rebuilt from the V1.3 source. It ran in a
virtual machine as a live USB. It was not a full V1.3 build and not a real PC.

| Test | Result |
| --- | --- |
| Both apps open, with ZigOS title bars | works |
| Both appear under "Your apps" when their entries are in `/usr/local/share/applications` | works |
| Opening a text file from Den Penthouse opens Den Text Editor | works |
| The editor's Open window | works, uses Den Penthouse's picker |
| A GTK program asking for a file | works, shows Den Penthouse's picker |
| "Show in folder" from another program | works |
| `--setup`, then `--unsetup` | works, and the ZigOS defaults come back |
| Opening a USB stick plugged in while running | works |
| Opening an NTFS partition on it, and writing to it | works |
| Ejecting | works: unmounts, then says "Safe to unplug" |
| Ejecting while a file on it is open | refuses, and says a program is still using it |
| Ejecting one of two open partitions | the other one stays open |
| The live ZigOS stick and an internal disk | not offered |
| Dock icon | **shows a letter instead of the app's icon** |

Not tested: a real PC, an installed (not live) ZigOS, updating, real USB sticks,
SD cards, an NTFS drive Windows left unclean, network folders, phones, Firefox and App Store apps, dragging files between programs.

## Drive fix included in Den Penthouse 0.2.9

ZigOS needs to do nothing for this. When `udisksctl` is missing and `zmount` is
there, Den Penthouse now:

1. **Opens USB drives with `zmount mount`** and ejects them with `zmount unmount`
   and `zmount eject`. If another partition of the same drive is still open, it
   doesn't call `zmount eject`, because that closes all of them.
2. **Opens NTFS drives the same way**, with the kernel's `ntfs3` driver that `zmount`
   picks. It no longer asks for `ntfs-3g` there.
3. **Leaves out the stick ZigOS runs from**, using the same rule as `zmount`.
4. **Leaves out built-in disks that aren't mounted**, because `zmount` never opens them.

It relies on these parts of `zmount`, so please keep them or tell the Den Penthouse
project: the commands `mount`, `unmount` and `eject` with a `/dev/...` name, the
folder alone on standard output after `mount`, errors on standard error with a
non-zero exit code, and the live system mounted under `/run/zigos-media` or
`/run/zigos-stick`. The code is in `src/app.zig` and `src/fsx.zig`; search for
`zmount`.

Den Text Editor needed no change.

## What has to change in ZigOS

1. **Put the apps in `/usr`, not `/usr/local`.** The updater keeps a person's old
   `/usr/local` in place of the one in the new image
   (`src/zadmin/src/update.zig`), so apps shipped there would never be updated.
2. **App menu.** "Your apps" doesn't read `/usr/share/applications`
   (`scan()` in `src/zdesk/src/apps.zig`). Add the two Den entries there or to the
   main menu.
3. **Dock icon.** X11 windows always get a letter (`drawLetterIcon` for `ent.xv` in
   `src/zdesk/src/main.zig`). Using the window's class with `icons.draw`, as
   Wayland windows do, should show the right icon. The classes are `Penthouse` and
   `Den-text-editor`.
4. **The switch between the looks.** These places name the original apps
   directly and would need to read one setting:
   - `src/zdesk/src/main.zig`: Files, Text Editor, My PC and Recycle Bin in `run()`,
     and `appMatches()`, which finds an open window
   - `src/zdesk/src/desktop.zig`: opening folders and files from the desktop
   - `src/zfiles/src/main.zig`: `openExternal()` always opens text in `zedit`
5. **Remaster script.** After the "install them" step in
   `build/universal/scripts/remaster.sh`, with `DEN` set to a clone of the
   Den Penthouse repository:

   ```sh
   (cd "$DEN" && ZIG=zig pkg/make.sh && ZIG=zig pkg/editor/make.sh)
   for d in "$DEN"/dist/*_amd64.deb; do
     x=$(mktemp -d); dpkg-deb -x "$d" "$x"
     cp -a "$x/usr/." "$US/"; rm -rf "$x"
   done
   ```

   This only unpacks them. ZigOS has no `dpkg`, so the packages' own install
   scripts don't run, and neither app takes over anything by itself.
6. **Third-party list.** Add both apps (MIT, Wolf Tech) and stb (public domain)
   to `THIRD-PARTY.md`.

### Turning the Den look on and off

Run these in the desktop session, as the account the desktop runs as (root today):

```sh
penthouse --setup;   den-text-editor --setup      # Den look
penthouse --unsetup; den-text-editor --unsetup    # original look
```

They set the default apps, the file picker and "show in folder" for that account
only, and restore what was there. They don't change the places in point 4, so
the ZigOS setting should do both. Programs that are already running may need a
new session before the picker changes.

App Store apps run as the normal account with their own session, so from reading
the code they would keep the GTK picker unless it is set for that account too.

## Helper programs

ZigOS already has what the apps need to run: Xwayland, udev, D-Bus, the
desktop portal, and the Noto and DejaVu fonts. The rest is optional, and ZigOS
lacks most of it:

| Missing on ZigOS | What doesn't work without it |
| --- | --- |
| `zip` or `7z` | making zip files (tar.gz works, unpacking zip works) |
| `gio` with gvfs | network folders and phones |
| `ffmpegthumbnailer` or `ffmpeg` | video thumbnails |
| `pdftoppm`, `rsvg-convert` | PDF and SVG previews |
| `xdg-open` | files with no chosen program show the "Open with" list instead; web links in the editor don't open |

## Good to know

- The ZigOS desktop runs as root, so Den Penthouse does too, like `zfiles`. It can
  change system files.
- Neither app has native Wayland support, dead keys for accents, or input methods for
  languages such as Chinese and Japanese.
- Den Penthouse's logo is Wolf's artwork and must be used exactly as it is, only
  scaled. No cropping or recoloring.

## Suggested order

1. Wolf decides whether the Den look goes in, and whether it is off by default.
2. ZigOS adds the apps to a test image, with the menu, dock and switch changes.
3. Test on a real PC: USB stick, NTFS drive, Firefox downloads, install, update.
