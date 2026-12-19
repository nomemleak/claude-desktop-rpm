#!/usr/bin/env bash
# End-to-end tests for build-rpm.sh against a fake, locally served, signed apt repo.
# Needs: dpkg-deb, gpg, python3, rpm-build, plus the build-rpm.sh prerequisites.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d -t cdr-test.XXXXXX)"
PORT="${PORT:-18765}"
EVIL_PORT=$((PORT + 1))
pids=()
cleanup() { kill "${pids[@]}" 2>/dev/null || true; rm -rf "$T"; }
trap cleanup EXIT

pass=0; fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail + 1)); }
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }
refute() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$name"; else ok "$name"; fi; }

echo "building fixture"
bash "$ROOT/tests/mkfixture.sh" "$T/fx" >/dev/null 2>&1

serve() { (cd "$1" && exec python3 -m http.server "$2" --bind 127.0.0.1) >/dev/null 2>&1 & pids+=($!); }
serve "$T/fx/repo" "$PORT"
cp -a "$T/fx/repo" "$T/evil"
printf 'X' >> "$T/evil/pool/main/c/claude-desktop/claude-desktop_1.0.10-2_amd64.deb"
serve "$T/evil" "$EVIL_PORT"
for _ in $(seq 50); do
    curl -fs "http://127.0.0.1:$PORT/key.asc" >/dev/null 2>&1 && curl -fs "http://127.0.0.1:$EVIL_PORT/key.asc" >/dev/null 2>&1 && break
    sleep 0.1
done

export no_proxy=127.0.0.1 NO_PROXY=127.0.0.1
export REPO_URL="http://127.0.0.1:$PORT" KEY_URL="http://127.0.0.1:$PORT/key.asc" KEY_FPR
KEY_FPR="$(cat "$T/fx/fpr")"
S="$ROOT/build-rpm.sh"

echo "happy path"
bash "$S" --arch x86_64 --outdir "$T/dist" >"$T/build.log" 2>&1 || { cat "$T/build.log"; exit 1; }
R="$T/dist/claude-desktop-1.0.10-2.x86_64.rpm"
check "picks highest version (1.0.10 > 1.0.9)"   test -f "$R"
check "chrome-sandbox keeps setuid"              bash -c "rpm -qplv '$R' | grep -q '^-rwsr-xr-x.*chrome-sandbox$'"
check "symlink kept"                             bash -c "rpm -qplv '$R' | grep -q '^l.*/usr/bin/claude-desktop'"
check "file name with space and % kept"          bash -c "rpm -qpl '$R' | grep -qF 'en US 100%.pak'"
refute "apt source removed"                      bash -c "rpm -qpl '$R' | grep -q '^/etc/apt'"
refute "apt keyring removed"                     bash -c "rpm -qpl '$R' | grep -q keyrings"
refute "AppArmor profile removed"                bash -c "rpm -qpl '$R' | grep -q apparmor"
refute "apt cron job removed"                    bash -c "rpm -qpl '$R' | grep -q cron.daily"
check "/etc file marked as config"               bash -c "rpm -qpc '$R' | grep -q defaults.conf"
refute "shared dirs not owned"                   bash -c "rpm -qpl '$R' | grep -qx /usr/share/icons/hicolor"
check "t64 alternative mapped (gtk3)"            bash -c "rpm -qpR '$R' | grep -qx gtk3"
check "alternatives become rich dep"            bash -c "rpm -qpR '$R' | grep -qxF '(xdg-desktop-portal-gtk or xdg-desktop-portal-gnome or xdg-desktop-portal-kde)'"
check "unmapped alternative ignored if another maps" bash -c "rpm -qpR '$R' | grep -qx glib2 && ! grep -q kde-runtime '$T/build.log'"
check "versioned dep mapped (nss)"               bash -c "rpm -qpR '$R' | grep -qx nss"
refute "unknown dep skipped"                     bash -c "rpm -qpR '$R' | grep -q foo"
check "unknown dep reported"                     grep -q 'libfoo-unknown9' "$T/build.log"
check "Cowork recommends (edk2-ovmf)"            bash -c "rpm -qp --recommends '$R' | grep -qx edk2-ovmf"
check "--check prints latest"                    bash -c "bash '$S' --arch x86_64 --check 2>/dev/null | grep -q 'latest: *1.0.10-2'"

echo "verification"
refute "wrong key fingerprint rejected"          env KEY_FPR=31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE bash "$S" --arch x86_64 --check
refute "tampered .deb rejected"                  env REPO_URL="http://127.0.0.1:$EVIL_PORT" bash "$S" --arch x86_64 --outdir "$T/evil-dist"
sed -i 's/Suite: stable/Suite: evil/' "$T/evil/dists/stable/Release"
refute "tampered Release rejected"               env REPO_URL="http://127.0.0.1:$EVIL_PORT" bash "$S" --arch x86_64 --check
# validly signed but expired metadata (replayed old release)
sed -i "s/^Valid-Until: .*/Valid-Until: $(date -u -d '-1 day' '+%a, %d %b %Y %H:%M:%S UTC')/" "$T/evil/dists/stable/Release"
GNUPGHOME="$T/fx/gpghome" gpg --batch --yes --armor --detach-sign -u "$KEY_FPR" -o "$T/evil/dists/stable/Release.gpg" "$T/evil/dists/stable/Release"
refute "expired Valid-Until rejected"            env REPO_URL="http://127.0.0.1:$EVIL_PORT" bash "$S" --arch x86_64 --check
# repository without detached signature: falls back to InRelease
mv "$T/fx/repo/dists/stable/Release.gpg" "$T/fx/Release.gpg.bak"
check "InRelease fallback works"                 bash -c "bash '$S' --arch x86_64 --check 2>/dev/null | grep -q 'latest: *1.0.10-2'"
mv "$T/fx/Release.gpg.bak" "$T/fx/repo/dists/stable/Release.gpg"
refute "unpublished arch rejected"               bash "$S" --arch aarch64 --check
refute "local .deb of wrong arch rejected"       bash "$S" --arch aarch64 --deb "$T/fx/repo/pool/main/c/claude-desktop/claude-desktop_1.0.9-1_amd64.deb" --outdir "$T/x"
check "local .deb mode builds"                   bash "$S" --arch x86_64 --deb "$T/fx/repo/pool/main/c/claude-desktop/claude-desktop_1.0.9-1_amd64.deb" --outdir "$T/local"

echo
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
