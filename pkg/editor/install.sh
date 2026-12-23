#!/bin/sh
# Installs Den Text Editor for the current user only. No root needed.
# Remove it again with: ./install.sh remove
# Text files open in it from then on. To install without that:
# ./install.sh plain
set -e
here=$(cd "$(dirname "$0")" && pwd)
bin="$HOME/.local/bin"
share="${XDG_DATA_HOME:-$HOME/.local/share}"
id=io.github.wolf_g88.den_text_editor.metainfo.xml
if [ "$1" = remove ]; then
    "$bin/den-text-editor" --unsetup --auto 2>/dev/null || true
    rm -f "$bin/den-text-editor" "$share/applications/den-text-editor.desktop" "$share/metainfo/$id"
    for s in 16 22 24 32 48 64 128 256 512; do rm -f "$share/icons/hicolor/${s}x$s/apps/den-text-editor.png"; done
    command -v update-desktop-database >/dev/null && update-desktop-database "$share/applications" || true
    echo "Removed. Settings are still in ~/.config/den-text-editor"
    exit 0
fi
mkdir -p "$bin" "$share/applications" "$share/metainfo"
install -m 644 "$here/$id" "$share/metainfo/"
install -m 755 "$here/den-text-editor" "$bin/den-text-editor"
sed "s|^Exec=den-text-editor|Exec=\"$bin/den-text-editor\"|" "$here/den-text-editor.desktop" > "$share/applications/den-text-editor.desktop"
for s in 16 22 24 32 48 64 128 256 512; do
    mkdir -p "$share/icons/hicolor/${s}x$s/apps"
    install -m 644 "$here/icons/$s.png" "$share/icons/hicolor/${s}x$s/apps/den-text-editor.png"
done
command -v update-desktop-database >/dev/null && update-desktop-database "$share/applications" || true
[ "$1" = plain ] || "$bin/den-text-editor" --setup || true
echo "Installed. Look for Den Text Editor in your app menu, or run $bin/den-text-editor"
