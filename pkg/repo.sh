#!/bin/bash
# Adds the .deb in dist/ to the APT repository, then rebuilds its lists and
# signs them. The signing key comes from GNUPGHOME and is never written here.
#   pkg/make.sh && GNUPGHOME=/path/to/key pkg/repo.sh CHECKOUT_OF_gh-pages
# Needs apt-utils, appstream and gnupg.
set -euo pipefail
[ $# = 1 ] && [ -n "${GNUPGHOME:-}" ] || { sed -n '2,5s/^# \{0,1\}//p' "$0"; exit 1; }
out=$(cd "$1" && pwd)
cd "$(dirname "$0")/.."
site=https://wolf-g88.github.io/Den-Penthouse
v=$(sed -n 's/^pub const version = "\(.*\)";/\1/p' build.zig)
deb=dist/den-penthouse_${v}_amd64.deb
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT

mkdir -p "$out/pool"
# People may already have this version, so it must never change.
if [ -e "$out/pool/${deb##*/}" ] && ! cmp -s "$deb" "$out/pool/${deb##*/}"; then
    echo "$v is already published with other contents; raise the version"; exit 1
fi
cp "$deb" "$out/pool/"
[ ! -d "$out/dists" ] || find "$out/dists" -type f -not -path "*/by-hash/*" -delete
main=$out/dists/stable/main; mkdir -p "$main/binary-amd64" "$main/dep11"
(cd "$out" && apt-ftparchive packages pool) > "$main/binary-amd64/Packages"

# What software centers show before installing: texts, license and logo.
dpkg-deb --fsys-tarfile "$deb" | tar x -C "$d" ./usr/share/swcatalog
sed -e 's/origin="den-penthouse"/origin="den-penthouse-stable-main"/' -e '/<icon type="stock">/d' \
    -e 's#>penthouse.png<#>den-penthouse_penthouse.png<#' "$d/usr/share/swcatalog/xml/den-penthouse.xml" > "$d/c.xml"
appstreamcli convert "$d/c.xml" "$main/dep11/Components-amd64.yml"
for s in 64x64 128x128; do
    mkdir "$d/$s"; cp "$d/usr/share/swcatalog/icons/den-penthouse/$s/penthouse.png" "$d/$s/den-penthouse_penthouse.png"
    tar -C "$d/$s" --owner=0 --group=0 --mtime=@0 -cf "$main/dep11/icons-$s.tar" .
done
for f in "$main"/*/*; do [ -d "$f" ] || gzip -9nk "$f"; done

# Copies named after their contents, so a half refreshed web cache can't give
# someone lists that don't match. Older ones stay for the same reason.
for f in "$main"/*/*; do
    [ -f "$f" ] || continue
    for n in 256 512; do
        h=$(sha${n}sum "$f" | cut -d' ' -f1); b=${f%/*}/by-hash/SHA$n; mkdir -p "$b"; cp "$f" "$b/$h"
    done
done
o=APT::FTPArchive::Release
apt-ftparchive -o $o::Origin="Den Penthouse" -o $o::Label="Den Penthouse" -o $o::Suite=stable -o $o::Codename=stable \
    -o $o::Components=main -o $o::Architectures=amd64 -o $o::Acquire-By-Hash=yes \
    -o $o::Description="Den Penthouse by Wolf Tech" release "$out/dists/stable" | grep -v by-hash > "$d/Release"
mv "$d/Release" "$out/dists/stable/Release"
gpg --batch --yes --clearsign -o "$out/dists/stable/InRelease" "$out/dists/stable/Release"
gpg --batch --yes --armor --detach-sign -o "$out/dists/stable/Release.gpg" "$out/dists/stable/Release"

gpg --batch --yes --export -o "$out/den-penthouse.gpg"
cat > "$out/den-penthouse.sources" <<S
Types: deb
URIs: $site
Suites: stable
Components: main
Architectures: amd64
Signed-By: /etc/apt/keyrings/den-penthouse.gpg
S
touch "$out/.nojekyll"
echo "$v is in $out. Commit and push it to publish."
