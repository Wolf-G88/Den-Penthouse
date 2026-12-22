#!/bin/bash
# Builds the single binary, the .deb and the portable archive into dist/.
set -euo pipefail
cd "$(dirname "$0")/.."
zig=${ZIG:-zig}
v=$(sed -n 's/^pub const version = "\(.*\)";/\1/p' build.zig)
"$zig" build --release=safe
rm -rf dist; mkdir -p dist
install -m 755 zig-out/bin/penthouse dist/penthouse
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
r=$d/deb; chmod 755 "$d"
install -Dm 755 dist/penthouse "$r/usr/bin/penthouse"
install -Dm 644 pkg/penthouse.desktop "$r/usr/share/applications/penthouse.desktop"
for f in pkg/icons/*.png; do s=$(basename "$f" .png); install -Dm 644 "$f" "$r/usr/share/icons/hicolor/${s}x$s/apps/penthouse.png"; done
install -Dm 644 pkg/io.github.wolf_g88.penthouse.metainfo.xml "$r/usr/share/metainfo/io.github.wolf_g88.penthouse.metainfo.xml"
grep -q "version=\"$v\"" pkg/io.github.wolf_g88.penthouse.metainfo.xml || { echo "add $v to the releases in pkg/io.github.wolf_g88.penthouse.metainfo.xml"; exit 1; }
install -Dm 644 pkg/copyright "$r/usr/share/doc/den-penthouse/copyright"
# Software centers such as Discover only show an app's own page when they know
# which package it belongs to. The metainfo file can't say that; this list can.
cat_dir=$r/usr/share/swcatalog
mkdir -p "$cat_dir/xml"
{
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<components version="0.16" origin="den-penthouse">'
    sed -e '/^<?xml/d' -e '/<metadata_license>/d' \
        -e 's|^  <launchable|  <pkgname>den-penthouse</pkgname>\n&|' \
        -e 's|^  <icon type="stock">.*|&\n  <icon type="cached" width="64" height="64">penthouse.png</icon>\n  <icon type="cached" width="128" height="128">penthouse.png</icon>|' \
        pkg/io.github.wolf_g88.penthouse.metainfo.xml
    echo '</components>'
} > "$cat_dir/xml/den-penthouse.xml"
for s in 64 128; do install -Dm 644 pkg/icons/$s.png "$cat_dir/icons/den-penthouse/${s}x$s/penthouse.png"; done
install -Dm 644 pkg/den-penthouse.portal "$r/usr/share/xdg-desktop-portal/portals/den-penthouse.portal"
install -Dm 644 pkg/picker.service "$r/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.penthouse.service"
mkdir -p "$r/DEBIAN"
install -m 755 pkg/postinst pkg/prerm "$r/DEBIAN/"
cat > "$r/DEBIAN/control" <<C
Package: den-penthouse
Version: $v
Architecture: amd64
Maintainer: Wolf Tech <Wolf-G88@users.noreply.github.com>
Homepage: https://github.com/Wolf-G88/Den-Penthouse
Section: utils
Priority: optional
Installed-Size: $(du -sk "$r/usr" | cut -f1)
Recommends: fonts-dejavu-core | fonts-noto-core, xdg-utils, udisks2, zip, unzip
Suggests: xdg-desktop-portal, ntfs-3g, gvfs-backends, gvfs-fuse, ffmpegthumbnailer | ffmpeg, poppler-utils, librsvg2-bin, 7zip
Description: small, fast file manager
 Den Penthouse is a file manager in one static program: tabs, two panes,
 previews, search, duplicate finder and undo, with no background services.
C
dpkg-deb --root-owner-group -Zxz --build "$r" "dist/den-penthouse_${v}_amd64.deb" >/dev/null
t=$d/den-penthouse-$v; mkdir -p "$t"
cp -r dist/penthouse pkg/install.sh pkg/penthouse.desktop pkg/io.github.wolf_g88.penthouse.metainfo.xml pkg/icons README.md LICENSE "$t/"; chmod 755 "$t/install.sh"
tar -C "$d" --owner=0 --group=0 -czf "dist/den-penthouse-$v-linux-x86_64.tar.gz" "den-penthouse-$v"
# Discover titles a downloaded package after its file name, so this copy has a
# proper one.
cp "dist/den-penthouse_${v}_amd64.deb" "dist/Den Penthouse.deb"
ls -l dist
