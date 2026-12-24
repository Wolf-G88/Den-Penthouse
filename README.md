<img src="pkg/icons/256.png" width="128" alt="Den Penthouse logo">

# Den Penthouse

A small, fast file manager for Linux, written in Zig. One static program of
about 1 MB: no toolkit, no background service, no indexer, no telemetry.

The [overview](docs/overview.md) lists what it can do, how it is built and what
has been tested.

## Install

Debian, Ubuntu and Kubuntu: add the repository once, then install and update
in Discover or with apt.

```sh
sudo mkdir -p /etc/apt/keyrings
sudo wget -O /etc/apt/keyrings/den-penthouse.gpg https://wolf-g88.github.io/Den-Penthouse/den-penthouse.gpg
sudo wget -O /etc/apt/sources.list.d/den-penthouse.sources https://wolf-g88.github.io/Den-Penthouse/den-penthouse.sources
sudo apt update
sudo apt install den-penthouse
```

Other ways:

- A downloaded package: `sudo apt install ./den-penthouse_0.2.7_amd64.deb`
- Anywhere else: unpack the archive and run `./install.sh`, or just run `./penthouse`

Installing makes it the default for the person who installs it: folders open
in it, "show in folder" in other programs opens it, and programs that use the
desktop's file picker (Chrome, Claude and most others) show its picker. Nothing
runs in the background for this; the desktop starts it when it is needed.
Switch it off or on in Settings, or with `penthouse --unsetup` and
`penthouse --setup`. Removing the package puts back what was there before.
Other file managers stay installed.

It talks to X11 directly. On Wayland it runs through XWayland, which GNOME,
KDE and most other desktops start on their own.

## Finding your way

Press **F1** or **Ctrl+Shift+P** for every command with its shortcut.

| Keys | Action |
| --- | --- |
| Ctrl+T, Ctrl+W, Ctrl+Tab | new, close, next tab |
| F3, Tab, F7, F8 | two panes, switch, copy across, move across |
| Ctrl+F, then Enter | filter this folder, then search subfolders |
| Ctrl+L or `/` | type a path |
| Space | preview |
| F2 | rename; with several selected, rename them all by pattern |
| Delete, Shift+Delete, Ctrl+Z | trash, delete for good, undo |
| Ctrl+Shift+S | calculate folder sizes |
| Ctrl+1, 2, 3 | details, list, icons |

Search understands words, wildcards (`*.tar.*`), `ext:png`, `>10mb`, `<500kb`
and `text:` for file contents.

## Helpers it uses when installed

Opening files: xdg-utils. Mounting drives: udisks2 (NTFS through ntfs-3g).
SMB, SFTP and phones: gvfs-backends and gvfs-fuse. Video thumbnails:
ffmpegthumbnailer or ffmpeg. PDF and SVG previews: poppler-utils, librsvg2-bin.
Zip: zip and unzip. 7z and rar: 7zip.

## Settings

`~/.config/penthouse/penthouse.conf`, plain text. Put an empty
`penthouse.conf` next to the program to keep settings there instead.

## Building

Zig 0.15.2. `zig build --release=safe`, `zig build test`, and `pkg/make.sh`
for the packages. `pkg/repo.sh` updates the APT repository, which lives in the
`gh-pages` branch. `vendor/` holds the public domain stb headers.

## License

MIT, see `LICENSE`. Made by Wolf Tech.

## Den Text Editor

A second, separate program built from this source: a small text editor that
opens text, code and Markdown files. Markdown shows as a formatted page, with
a switch to edit it. It has tabs, find and replace, code colors and undo, and
brings back unsaved work after a crash.

Files that aren't text, like `.o` and `.bin`, open too: every byte as a number
with the readable text beside it, and a switch to see only the text. They are
never changed.

- Install it: add the repository above, then find it in Discover or run
  `sudo apt install den-text-editor`
- Build and package it: `ZIG=/path/to/zig pkg/editor/make.sh`
- Anywhere else: unpack the archive that makes and run `./install.sh`

Installing makes it the default for plain text and Markdown, and for other
text types and files like `.o` and `.bin` that have no default yet. `den-text-editor --unsetup` puts back
what was there before. Settings are in
`~/.config/den-text-editor/den-text-editor.conf`, plain text.
