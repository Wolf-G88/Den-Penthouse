# Den Penthouse: overview

*December 28, 2026. Current release: 0.2.9.*

Den Penthouse is a file manager for Linux, made by **Wolf Tech** and written in
**Zig**. It looks and works in a familiar, Windows-like way, but it is a native
Linux program. The goal is to be very light and very fast, do everything other
file managers do and more, and be able to replace them completely.

- **License:** MIT, open source, free
- **Source:** https://github.com/Wolf-G88/Den-Penthouse
- **Runs on:** 64-bit (x86-64) Linux. Packaged for Debian, Ubuntu and Kubuntu;
  a plain archive is available for other distributions
- **Status:** early releases, in daily use
- **How it was made:** designed and directed by Wolf, with the code written
  together with Claude, Anthropic's AI

## Size and speed

| What | Result |
| --- | --- |
| The whole program | one file, 1.28 MB, no libraries needed |
| Debian package | 1.13 MB to download, about 2 MB installed |
| Source | about 10,000 lines of Zig in 16 files |
| Start until the window is visible | about 25 ms |
| Memory with a folder of 1,200 files open | about 6 MB |
| Processor use while idle | none measurable |
| Listing and sorting a folder of 100,000 files | about 65 ms, plus about 100 ms for sizes and dates |

Speed and memory were measured with version 0.2.3 on a Linux test machine. Other
computers will differ.

## What it can do

**Browsing**
- Tabs, including reopening closed ones, and two panes side by side
- Details, list and icon views, with sorting and grouping by type or date
- Path bar you can click or type in, plus favorites in the sidebar
- Right-click menus on everything in the sidebar: open in a new tab, a new window or the other pane, and empty the trash
- Preview pane, and thumbnails for pictures, videos, PDF and SVG files

**Working with files**
- Copy, move, rename, trash and restore, with undo
- Rename many files at once by pattern
- "Open with" remembers the program you pick for that kind of file, or opens it just once
- Pack zip and tar.gz; unpack those and, with a helper program, 7z and rar
- Drag and drop inside the app and with other programs, including web pages

**Finding things**
- Instant filter in the open folder, and search through subfolders
- Search by name, wildcard, file type, size or the text inside files
- Duplicate finder, folder sizes and SHA-256 checksums
- No indexer: it searches live

**Drives and network**
- Mount and eject drives from the sidebar, only when you ask
- Point at a drive to see its space, file system, location and model
- NTFS (Windows) drives open through ntfs-3g
- SMB and SFTP network folders and phones over USB (MTP). A server that doesn't
  answer is given up on after 2 seconds, so the window doesn't freeze

**Part of the desktop**
- Becomes the default file manager when installed
- Provides the file picker other programs use for opening and saving
- Opens "show in folder" requests from other programs
- All of this can be switched off in Settings, which restores what was there before.
  Installing it doesn't remove other file managers

**Look and settings**
- Dark and light themes, accent colors and adjustable icon size
- Every button explains itself, with its shortcut, when you point at it
- Every command is listed by pressing F1
- Settings are one plain text file that can travel with the program

## What it leaves out on purpose

No telemetry, no accounts, no indexer, no Python and no GTK or Qt. Nothing
starts at login or stays in the background; the desktop starts the picker when
a program asks for it, and it closes by itself afterwards.

## How it is built

- Zig 0.15.2, one statically linked program
- Its own X11 client and its own software drawing, without a toolkit
- On Wayland desktops such as KDE Plasma it runs through XWayland
- Public domain `stb` code for fonts and pictures
- Helper programs do specialist jobs when installed: udisks2 for drives (zmount on Zig OS), gvfs
  for network folders, ffmpeg for video thumbnails

## What has been tested

**In everyday use**
- The file picker used by other programs
- Dragging files onto a website in Chrome
- Opening and ejecting an external NTFS drive

**On test machines**
- 28 automatic tests of the file work, search and settings
- Long runs of random clicks and keys, without a crash
- The file picker with Chrome and Electron apps
- Its page in KDE's Discover, and installing it from its repository with apt

**Not tested on real hardware yet**
- SMB and SFTP servers, and phones

**Not there yet**
- Native Wayland (it uses XWayland)
- Resizing columns by dragging
- Typing accents with dead keys, and input methods such as those for Chinese or Japanese
- 32-bit and ARM computers

## Install

On Debian, Ubuntu or Kubuntu, add the repository once. After that it installs
and updates through Discover or apt.

```sh
sudo mkdir -p /etc/apt/keyrings
sudo wget -O /etc/apt/keyrings/den-penthouse.gpg https://wolf-g88.github.io/Den-Penthouse/den-penthouse.gpg
sudo wget -O /etc/apt/sources.list.d/den-penthouse.sources https://wolf-g88.github.io/Den-Penthouse/den-penthouse.sources
sudo apt update
sudo apt install den-penthouse
```

## Versions so far

| Version | What it brought |
| --- | --- |
| 0.1.0 | First version |
| 0.1.1 | Drive details when pointing at a drive |
| 0.2.0 | Default file manager, file picker and "show in folder" |
| 0.2.1 | Dragging files onto Wayland programs and web pages |
| 0.2.2 | MIT license, app page in Discover, notice when a newer version is installed |
| 0.2.3 | Its own software repository |
| 0.2.4 | A tooltip on every button, clearer drive messages, the NTFS driver on the drive card |
| 0.2.5 | Right-click menus in the sidebar for places, favorites, drives and the trash, including new tab, new window and Empty trash |
| 0.2.6 | Folder size and file count climb live in Properties, and it says when something could not be read |
| 0.2.7 | "Open with" remembers the program for that kind of file |
| 0.2.8 | True progress and quick unmounting when copying to USB drives, much faster moves of many small files, no flicker while dragging |
| 0.2.9 | Opens and ejects USB and Windows drives on Zig OS |
