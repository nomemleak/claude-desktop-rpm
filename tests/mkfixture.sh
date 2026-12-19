#!/usr/bin/env bash
# Build a fake signed apt repo containing two fake claude-desktop versions.
set -euo pipefail
T="$1"; mkdir -p "$T"; cd "$T"
export GNUPGHOME="$T/gpghome"; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-gen-key "Test Repo <test@example.invalid>" ed25519 sign never
FPR=$(gpg --with-colons --list-keys | awk -F: '$1=="fpr"{print $10; exit}')
echo "$FPR" > fpr
mkdir -p repo/pool/main/c/claude-desktop
gpg --armor --export "$FPR" > repo/key.asc

mkdeb() {
  local ver="$1" d="$T/pkg-$1"
  mkdir -p "$d/DEBIAN" "$d/usr/lib/claude-desktop/locales" "$d/usr/bin" \
    "$d/usr/share/applications" "$d/usr/share/icons/hicolor/256x256/apps" \
    "$d/etc/apt/sources.list.d" "$d/usr/share/keyrings" "$d/etc/cron.daily" "$d/etc/apparmor.d" "$d/etc/claude-desktop"
  printf '#!/bin/sh\necho claude %s\n' "$ver" > "$d/usr/lib/claude-desktop/claude-desktop"; chmod 755 "$d/usr/lib/claude-desktop/claude-desktop"
  printf 'sandbox' > "$d/usr/lib/claude-desktop/chrome-sandbox"; chmod 4755 "$d/usr/lib/claude-desktop/chrome-sandbox"
  printf 'x' > "$d/usr/lib/claude-desktop/locales/en US 100%.pak"
  ln -sfn ../lib/claude-desktop/claude-desktop "$d/usr/bin/claude-desktop"
  printf '[Desktop Entry]\nName=Claude\nExec=claude-desktop %%U\nType=Application\n' > "$d/usr/share/applications/claude-desktop.desktop"
  printf 'png' > "$d/usr/share/icons/hicolor/256x256/apps/claude-desktop.png"
  echo "deb https://example/apt stable main" > "$d/etc/apt/sources.list.d/claude-desktop.list"
  echo key > "$d/usr/share/keyrings/claude-desktop-archive-keyring.asc"
  printf '#!/bin/sh\n# re-add apt sources.list entry\n' > "$d/etc/cron.daily/claude-desktop"
  echo profile > "$d/etc/apparmor.d/claude-desktop"
  echo "flag=1" > "$d/etc/claude-desktop/defaults.conf"
  cat > "$d/DEBIAN/control" <<C
Package: claude-desktop
Version: $ver
Architecture: amd64
Maintainer: Test <test@example.invalid>
Depends: libgtk-3-0t64 | libgtk-3-0, xdg-desktop-portal-gtk | xdg-desktop-portal-gnome | xdg-desktop-portal-kde, kde-runtime | libglib2.0-bin, libnss3 (>= 3.26), libxss1, libasound2t64 | libasound2, xdg-utils (>= 1.0.2), libsecret-1-0, libc6 (>= 2.34), libfoo-unknown9
Recommends: qemu-system-x86, ovmf, virtiofsd, gnome-keyring
Homepage: https://claude.ai
Description: Claude desktop app 100% fake
 Long description line one.
 Line two.
C
  printf '#!/bin/sh\nset -e\nchmod 4755 /usr/lib/claude-desktop/chrome-sandbox\n' > "$d/DEBIAN/postinst"; chmod 755 "$d/DEBIAN/postinst"
  dpkg-deb --root-owner-group -Zxz -b "$d" "repo/pool/main/c/claude-desktop/claude-desktop_${ver}_amd64.deb" >/dev/null
}
mkdeb 1.0.9-1
mkdeb 1.0.10-2

mkdir -p repo/dists/stable/main/binary-amd64
( cd repo; for f in pool/main/c/claude-desktop/*.deb; do
   ver=$(dpkg-deb -f "$f" Version)
   printf 'Package: claude-desktop\nVersion: %s\nArchitecture: amd64\nFilename: %s\nSize: %s\nSHA256: %s\n\n' \
     "$ver" "$f" "$(stat -c%s "$f")" "$(sha256sum "$f"|cut -d' ' -f1)"
  done > dists/stable/main/binary-amd64/Packages
  xz -f dists/stable/main/binary-amd64/Packages )
P=main/binary-amd64/Packages.xz
{ printf 'Suite: stable\nCodename: stable\nValid-Until: %s\nArchitectures: amd64\nComponents: main\nSHA256:\n' "$(date -u -d '+30 days' '+%a, %d %b %Y %H:%M:%S UTC')"
  printf ' %s %s %s\n' "$(sha256sum repo/dists/stable/$P|cut -d' ' -f1)" "$(stat -c%s repo/dists/stable/$P)" "$P"; } > repo/dists/stable/Release
gpg --batch --yes --clearsign -u "$FPR" -o repo/dists/stable/InRelease repo/dists/stable/Release
gpg --batch --yes --armor --detach-sign -u "$FPR" -o repo/dists/stable/Release.gpg repo/dists/stable/Release
echo "fixture ready, fpr $FPR"
