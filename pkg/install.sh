#!/bin/sh
# Installs Den Penthouse for the current user only. No root needed.
# Remove it again with: ./install.sh remove
set -e
here=$(cd "$(dirname "$0")" && pwd)
bin="$HOME/.local/bin"
share="${XDG_DATA_HOME:-$HOME/.local/share}"
if [ "$1" = remove ]; then
    rm -f "$bin/penthouse" "$share/applications/penthouse.desktop"
    for s in 16 22 24 32 48 64 128 256 512; do rm -f "$share/icons/hicolor/${s}x$s/apps/penthouse.png"; done
    echo "Removed. Settings are still in ~/.config/penthouse"
    exit 0
fi
mkdir -p "$bin" "$share/applications"
install -m 755 "$here/penthouse" "$bin/penthouse"
sed "s|^Exec=penthouse|Exec=\"$bin/penthouse\"|" "$here/penthouse.desktop" > "$share/applications/penthouse.desktop"
for s in 16 22 24 32 48 64 128 256 512; do
    mkdir -p "$share/icons/hicolor/${s}x$s/apps"
    install -m 644 "$here/icons/$s.png" "$share/icons/hicolor/${s}x$s/apps/penthouse.png"
done
echo "Installed. Look for Den Penthouse in your app menu, or run $bin/penthouse"
