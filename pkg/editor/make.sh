#!/bin/bash
# Builds Den Text Editor's .deb and portable archive into dist/.
set -euo pipefail
cd "$(dirname "$0")/../.."
zig=${ZIG:-zig}
v=$(sed -n 's/^pub const editor_version = "\(.*\)";/\1/p' build.zig)
n=den-text-editor
meta=io.github.wolf_g88.den_text_editor.metainfo.xml
grep -q "version=\"$v\"" "pkg/editor/$meta" || { echo "add $v to the releases in pkg/editor/$meta"; exit 1; }
"$zig" build --release=safe
mkdir -p dist
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
r=$d/deb; chmod 755 "$d"
install -Dm 755 "zig-out/bin/$n" "$r/usr/bin/$n"
install -Dm 644 "pkg/editor/$n.desktop" "$r/usr/share/applications/$n.desktop"
for f in pkg/editor/icons/*.png; do s=$(basename "$f" .png); install -Dm 644 "$f" "$r/usr/share/icons/hicolor/${s}x$s/apps/$n.png"; done
install -Dm 644 "pkg/editor/$meta" "$r/usr/share/metainfo/$meta"
install -Dm 644 pkg/editor/copyright "$r/usr/share/doc/$n/copyright"
# Lets software centers connect the app's page with its package, as for Penthouse.
c=$r/usr/share/swcatalog
mkdir -p "$c/xml"
{
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo "<components version=\"0.16\" origin=\"$n\">"
    sed -e '/^<?xml/d' -e '/<metadata_license>/d' \
        -e "s|^  <launchable|  <pkgname>$n</pkgname>\n&|" \
        -e "s|^  <icon type=\"stock\">.*|&\n  <icon type=\"cached\" width=\"64\" height=\"64\">$n.png</icon>\n  <icon type=\"cached\" width=\"128\" height=\"128\">$n.png</icon>|" \
        "pkg/editor/$meta"
    echo '</components>'
} > "$c/xml/$n.xml"
for s in 64 128; do install -Dm 644 pkg/editor/icons/$s.png "$c/icons/$n/${s}x$s/$n.png"; done
mkdir -p "$r/DEBIAN"
install -m 755 pkg/editor/postinst pkg/editor/prerm "$r/DEBIAN/"
cat > "$r/DEBIAN/control" <<C
Package: $n
Version: $v
Architecture: amd64
Maintainer: Wolf Tech <Wolf-G88@users.noreply.github.com>
Homepage: https://github.com/Wolf-G88/Den-Penthouse
Section: editors
Priority: optional
Installed-Size: $(du -sk "$r/usr" | cut -f1)
Recommends: fonts-dejavu-core | fonts-noto-mono, xdg-utils
Suggests: den-penthouse
Description: small, fast editor for text, code and Markdown
 Den Text Editor opens text files in tabs and shows Markdown as a formatted
 page. One static program, with no background services.
C
dpkg-deb --root-owner-group -Zxz --build "$r" "dist/${n}_${v}_amd64.deb" >/dev/null
t=$d/$n-$v; mkdir -p "$t"
cp -r "zig-out/bin/$n" pkg/editor/install.sh "pkg/editor/$n.desktop" "pkg/editor/$meta" pkg/editor/icons LICENSE "$t/"; chmod 755 "$t/install.sh"
tar -C "$d" --owner=0 --group=0 -czf "dist/$n-$v-linux-x86_64.tar.gz" "$n-$v"
cp "dist/${n}_${v}_amd64.deb" "dist/Den Text Editor.deb"
ls -l dist
