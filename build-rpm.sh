#!/usr/bin/env bash
# Repackage the official Claude Desktop .deb as an .rpm for Fedora.
#
# The .deb is downloaded from Anthropic's apt repository and verified
# (InRelease GPG signature -> Packages SHA256 -> .deb SHA256) before
# anything is extracted. Nothing is redistributed: the rpm is built
# locally from the official package.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

REPO_URL="${REPO_URL:-https://downloads.claude.ai/claude-desktop/apt/stable}"
KEY_URL="${KEY_URL:-https://downloads.claude.ai/claude-desktop/key.asc}"
KEY_FPR="${KEY_FPR:-31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE}"
SUITE="${SUITE:-stable}"
COMPONENT="${COMPONENT:-main}"
PKG_NAME="claude-desktop"
DEPS_MAP="${DEPS_MAP:-$SCRIPT_DIR/deps.map}"

OUT_DIR="$PWD/dist"
LOCAL_DEB=""
DO_INSTALL=0
IF_NEWER=0
CHECK_ONLY=0
KEEP_WORK=0
ARCH_OVERRIDE=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Download the latest official Claude Desktop .deb, verify it and
rebuild it as an .rpm in ./dist.

Options:
  --install         Install the built rpm with 'sudo dnf install'
  --if-newer        Skip the build if the installed version is already the latest
  --check           Only print the latest and installed versions
  --deb FILE        Convert a local .deb instead of downloading (NOT verified)
  --arch ARCH       Target architecture: x86_64 or aarch64 (default: this machine)
  --outdir DIR      Where to put the rpm (default: ./dist)
  --keep-work       Keep the temporary work directory for inspection
  -h, --help        Show this help
EOF
}

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --install)   DO_INSTALL=1 ;;
        --if-newer)  IF_NEWER=1 ;;
        --check)     CHECK_ONLY=1 ;;
        --deb)       LOCAL_DEB="$(realpath "${2:?--deb needs a file}")"; shift ;;
        --arch)      ARCH_OVERRIDE="${2:?--arch needs a value}"; shift ;;
        --outdir)    OUT_DIR="$(realpath -m "${2:?--outdir needs a directory}")"; shift ;;
        --keep-work) KEEP_WORK=1 ;;
        -h|--help)   usage; exit 0 ;;
        *)           usage >&2; die "unknown option: $1" ;;
    esac
    shift
done

# --- prerequisites ---------------------------------------------------------

need=(curl gpg ar tar sha256sum awk sort find rpmbuild)
missing=()
for c in "${need[@]}"; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
if [[ ${#missing[@]} -gt 0 ]]; then
    die "missing tools: ${missing[*]}
  On Fedora: sudo dnf install rpm-build binutils gnupg2 curl tar zstd xz"
fi
[[ -f "$DEPS_MAP" ]] || die "dependency map not found: $DEPS_MAP"
[[ $EUID -eq 0 ]] && warn "running as root is not needed (only --install uses sudo)"

# --- architecture ----------------------------------------------------------

rpm_arch="${ARCH_OVERRIDE:-$(uname -m)}"
case "$rpm_arch" in
    x86_64|amd64)  rpm_arch=x86_64;  deb_arch=amd64 ;;
    aarch64|arm64) rpm_arch=aarch64; deb_arch=arm64 ;;
    *) die "unsupported architecture: $rpm_arch (Anthropic only ships amd64 and arm64)" ;;
esac

WORK="$(mktemp -d -t claude-desktop-rpm.XXXXXX)"
cleanup() {
    if [[ $KEEP_WORK -eq 1 ]]; then log "work directory kept: $WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

fetch() { curl -fsSL --retry 3 --proto '=https,http' -o "$2" "$1"; }

sha256_of() { sha256sum "$1" | awk '{print $1}'; }

# --- download + verification -----------------------------------------------

verify_repo_and_download() {
    local gh="$WORK/gnupg"
    mkdir -m 700 "$gh"

    log "fetching Anthropic signing key"
    fetch "$KEY_URL" "$WORK/key.asc" || die "cannot download $KEY_URL"

    # The key file must contain exactly one primary key, with the expected fingerprint.
    local fprs
    fprs="$(gpg --homedir "$gh" --batch --with-colons --show-keys "$WORK/key.asc" 2>/dev/null \
            | awk -F: '$1=="pub"{want=1; next} want && $1=="fpr"{print $10; want=0}')"
    [[ "$fprs" == "$KEY_FPR" ]] || die "unexpected signing key fingerprint(s): ${fprs:-none} (expected $KEY_FPR)"
    gpg --homedir "$gh" --batch --quiet --import "$WORK/key.asc" 2>"$WORK/import.err" \
        || { sed 's/^/    /' "$WORK/import.err" >&2; die "cannot import the signing key"; }

    log "fetching and verifying repository metadata"
    local status="$WORK/gpg.status" err="$WORK/gpg.err"
    gpg_fail() { sed 's/^/    /' "$err" "$status" >&2; die "$1"; }
    # Prefer the detached signature (Release + Release.gpg). gpg does not accept the
    # clearsigned InRelease of this repository as written (apt splits it itself before
    # verifying), while the detached signature over the same content verifies fine.
    if fetch "$REPO_URL/dists/$SUITE/Release" "$WORK/Release" \
        && fetch "$REPO_URL/dists/$SUITE/Release.gpg" "$WORK/Release.gpg"; then
        gpg --homedir "$gh" --batch --trust-model always --status-fd 3 \
            --verify "$WORK/Release.gpg" "$WORK/Release" 3>"$status" 2>"$err" \
            || gpg_fail "Release signature verification failed"
    elif fetch "$REPO_URL/dists/$SUITE/InRelease" "$WORK/InRelease"; then
        gpg --homedir "$gh" --batch --trust-model always --status-fd 3 \
            --yes --output "$WORK/Release" --decrypt "$WORK/InRelease" 3>"$status" 2>"$err" \
            || gpg_fail "InRelease signature verification failed"
    else
        die "cannot download the repository metadata from $REPO_URL"
    fi
    # VALIDSIG field 12 is the primary key fingerprint.
    awk -v f="$KEY_FPR" '$2=="VALIDSIG" && $12==f {ok=1} END{exit !ok}' "$status" \
        || die "Release is not signed by $KEY_FPR"

    # Refuse expired metadata, like apt does (protects against replay of old releases).
    local valid_until
    valid_until="$(awk -F': ' '$1=="Valid-Until" {print $2; exit}' "$WORK/Release")"
    if [[ -n "$valid_until" ]]; then
        local vu_ts
        vu_ts="$(date -d "$valid_until" +%s 2>/dev/null)" || die "cannot parse Valid-Until: $valid_until"
        [[ $(date +%s) -le $vu_ts ]] || die "repository metadata expired on $valid_until"
    fi

    # Find the Packages index in the signed Release file and check its hash.
    local idx="$COMPONENT/binary-$deb_arch/Packages" variant expected="" got=0
    for variant in .xz .gz ""; do
        expected="$(awk -v f="$idx$variant" '
            /^SHA256:/ {s=1; next} /^[^ ]/ {s=0}
            s && $3==f {print $1; exit}' "$WORK/Release")"
        [[ -n "$expected" ]] || continue
        if fetch "$REPO_URL/dists/$SUITE/$idx$variant" "$WORK/Packages$variant"; then got=1; break; fi
    done
    [[ $got -eq 1 ]] || die "no downloadable Packages index for $deb_arch (architecture not published?)"
    [[ "$(sha256_of "$WORK/Packages$variant")" == "$expected" ]] || die "Packages index hash mismatch"
    case "$variant" in
        .xz) xz -dc "$WORK/Packages.xz" > "$WORK/Packages" ;;
        .gz) gzip -dc "$WORK/Packages.gz" > "$WORK/Packages" ;;
    esac

    # Pick the highest version of the package.
    local line
    line="$(awk -v p="$PKG_NAME" 'BEGIN{RS=""; FS="\n"} {
            pkg=ver=fn=sha=""
            for (i=1; i<=NF; i++) {
                if ($i ~ /^Package: /)  pkg=substr($i, 10)
                if ($i ~ /^Version: /)  ver=substr($i, 10)
                if ($i ~ /^Filename: /) fn=substr($i, 11)
                if ($i ~ /^SHA256: /)   sha=substr($i, 9)
            }
            if (pkg==p && ver!="" && fn!="" && sha!="") print ver "\t" fn "\t" sha
        }' "$WORK/Packages" | sort -t $'\t' -k1,1V | tail -n 1)"
    [[ -n "$line" ]] || die "$PKG_NAME not found in the $deb_arch Packages index"
    IFS=$'\t' read -r LATEST_VERSION deb_path deb_sha <<<"$line"
    case "$deb_path" in *..*|/*) die "suspicious Filename in Packages: $deb_path" ;; esac

    if [[ $CHECK_ONLY -eq 1 ]]; then return; fi
    if [[ $IF_NEWER -eq 1 ]] && is_up_to_date; then return; fi

    log "downloading $PKG_NAME $LATEST_VERSION ($deb_arch)"
    DEB="$WORK/$(basename "$deb_path")"
    fetch "$REPO_URL/$deb_path" "$DEB" || die "cannot download $deb_path"
    [[ "$(sha256_of "$DEB")" == "$deb_sha" ]] || die ".deb hash mismatch, refusing to continue"
    log "signature and checksums OK"
}

# --- version helpers -------------------------------------------------------

# Debian "[epoch:]upstream[-revision]" -> RPM epoch / version / release
split_version() {
    local v="$1"
    RPM_EPOCH=""; RPM_VERSION=""; RPM_RELEASE="1"
    if [[ "$v" == *:* ]]; then RPM_EPOCH="${v%%:*}"; v="${v#*:}"; fi
    if [[ "$v" == *-* ]]; then RPM_RELEASE="${v##*-}"; v="${v%-*}"; fi
    RPM_VERSION="$(printf '%s' "$v" | tr -c 'A-Za-z0-9._+~^' '_')"
    RPM_RELEASE="$(printf '%s' "$RPM_RELEASE" | tr -c 'A-Za-z0-9._+~^' '_')"
}

installed_evr() {
    command -v rpm >/dev/null 2>&1 && rpm -q --quiet "$PKG_NAME" 2>/dev/null || return 0
    rpm -q --qf '%{EPOCH}:%{VERSION}-%{RELEASE}\n' "$PKG_NAME" 2>/dev/null \
        | sed 's/^(none)://' | head -n 1 || true
}

is_up_to_date() {
    split_version "$LATEST_VERSION"
    local want="${RPM_EPOCH:+$RPM_EPOCH:}$RPM_VERSION-$RPM_RELEASE" have
    have="$(installed_evr)"
    if [[ "$have" == "$want" ]]; then
        log "$PKG_NAME $have is already installed and up to date"
        UP_TO_DATE=1
        return 0
    fi
    return 1
}

# --- deb extraction ---------------------------------------------------------

extract_deb() {
    local x="$WORK/deb"
    mkdir -p "$x/control" "$STAGE"
    (cd "$x" && ar x "$DEB") || die "not a valid .deb: $DEB"

    local data ctrl
    data="$(find "$x" -maxdepth 1 -name 'data.tar*' | head -n 1)"
    ctrl="$(find "$x" -maxdepth 1 -name 'control.tar*' | head -n 1)"
    [[ -n "$data" && -n "$ctrl" ]] || die "unexpected .deb layout"

    untar() {
        case "$1" in
            *.zst) tar --zstd "${@:2}" -f "$1" ;;
            *.xz)  tar -J "${@:2}" -f "$1" ;;
            *.gz)  tar -z "${@:2}" -f "$1" ;;
            *)     tar "${@:2}" -f "$1" ;;
        esac
    }
    untar "$ctrl" -x -C "$x/control" --no-same-owner
    untar "$data" -x -C "$STAGE" --no-same-owner
    CONTROL="$x/control/control"
    [[ -f "$CONTROL" ]] || die "control file missing from .deb"

    # setuid files (e.g. Electron's chrome-sandbox) - from the archive listing...
    untar "$data" -tv | awk '$1 ~ /^-..[sS]/ {
            n=$6; for (i=7; i<=NF; i++) n=n" "$i; sub(/^\.\//, "/", n); print n }' > "$WORK/suid.list"
    # ...and from 'chmod 4755 /abs/path' in the maintainer scripts.
    local s
    for s in postinst preinst; do
        [[ -f "$x/control/$s" ]] || continue
        grep -oE 'chmod[[:space:]]+(4755|u\+s)[[:space:]]+["'\'']?/[^[:space:]"'\'';]+' "$x/control/$s" \
            | awk '{print $NF}' | tr -d "\"'" >> "$WORK/suid.list" || true
        cp "$x/control/$s" "$WORK/debian-$s"
    done
    sort -u -o "$WORK/suid.list" "$WORK/suid.list"
}

control_field() {
    awk -v k="$1" '
        f && /^[ \t]/ { v = v " " $0; next }
        f { exit }
        index($0, k ":") == 1 { v = substr($0, length(k) + 2); f = 1 }
        END { gsub(/^[ \t]+|[ \t]+$/, "", v); print v }' "$CONTROL"
}

# Drop the parts that only make sense on Debian/Ubuntu (apt repo, keyring, AppArmor).
strip_debianisms() {
    local p removed=()
    for p in etc/apt etc/apparmor.d usr/share/keyrings; do
        if [[ -e "$STAGE/$p" ]]; then rm -rf "${STAGE:?}/$p"; removed+=("/$p"); fi
    done
    # cron jobs that re-register the apt repository
    if [[ -d "$STAGE/etc/cron.daily" ]]; then
        while IFS= read -r -d '' p; do
            if grep -qE 'apt|sources\.list|dpkg' "$p"; then rm -f "$p"; removed+=("${p#"$STAGE"}"); fi
        done < <(find "$STAGE/etc/cron.daily" -type f -print0)
    fi
    find "$STAGE" -mindepth 1 -type d -empty -delete
    [[ ${#removed[@]} -gt 0 ]] && log "removed Debian-only files: ${removed[*]}"
    return 0
}

# --- dependency mapping -----------------------------------------------------

map_dep() {
    awk -v d="$1" '!/^[[:space:]]*(#|$)/ && $1==d {print $2; found=1; exit} END{exit !found}' "$DEPS_MAP"
}

# Translate a Debian dependency field into a list of Fedora names (one per line).
# Debian alternatives "a | b | c" become an RPM rich dependency "(a or b or c)".
translate_deps() {
    local field="$1" kind="$2" group alt name mapped satisfied
    [[ -z "$field" ]] && return 0
    IFS=',' read -ra groups <<<"$field"
    for group in "${groups[@]}"; do
        satisfied=0
        local picks=()
        IFS='|' read -ra alts <<<"$group"
        for alt in "${alts[@]}"; do
            name="$(printf '%s' "$alt" | sed -E 's/\([^)]*\)//g; s/\[[^]]*\]//g; s/<[^>]*>//g; s/:[a-z0-9]+//g; s/[[:space:]]//g')"
            [[ -z "$name" ]] && continue
            mapped="$(map_dep "$name")" || continue
            if [[ "$mapped" == "-" ]]; then satisfied=1; break; fi
            [[ " ${picks[*]} " == *" $mapped "* ]] || picks+=("$mapped")
        done
        [[ $satisfied -eq 1 ]] && continue
        case ${#picks[@]} in
            0)  group="$(printf '%s' "$group" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
                echo "$kind: $group" >> "$WORK/unmapped" ;;
            1)  echo "${picks[0]}" ;;
            *)  local rich="${picks[0]}" p
                for p in "${picks[@]:1}"; do rich+=" or $p"; done
                echo "($rich)" ;;
        esac
    done | sort -u
}

# --- spec generation --------------------------------------------------------

write_filelist() {
    local p rel suid
    : > "$WORK/files.list"
    while IFS= read -r -d '' p; do
        rel="${p#"$STAGE"}"
        case "$rel" in *'"'*|*$'\n'*) die "unsupported file name: $rel" ;; esac
        rel="${rel//%/%%}"
        if [[ -d "$p" && ! -L "$p" ]]; then
            # own only the app's directories, not shared ones like /usr/share/icons/...
            [[ "${rel,,}" == *claude* ]] && printf '%%dir "%s"\n' "$rel" >> "$WORK/files.list"
            continue
        fi
        suid=0
        grep -qxF -- "${p#"$STAGE"}" "$WORK/suid.list" && suid=1
        if [[ $suid -eq 1 && -f "$p" && ! -L "$p" ]]; then
            printf '%%attr(4755,root,root) "%s"\n' "$rel" >> "$WORK/files.list"
        elif [[ "$rel" == /etc/* ]]; then
            printf '%%config(noreplace) "%s"\n' "$rel" >> "$WORK/files.list"
        else
            printf '"%s"\n' "$rel" >> "$WORK/files.list"
        fi
    done < <(find "$STAGE" -mindepth 1 -print0 | sort -z)
}

write_spec() {
    local deb_version summary homepage requires recommends
    deb_version="$(control_field Version)"
    summary="$(awk '/^Description:/ {sub(/^Description:[ \t]*/, ""); print; exit}' "$CONTROL" | head -c 200)"
    summary="${summary//%/%%}"
    homepage="$(control_field Homepage)"
    homepage="${homepage//%/%%}"
    split_version "$deb_version"

    : > "$WORK/unmapped"
    requires="$(translate_deps "$(control_field Depends)" Depends)"
    recommends="$(translate_deps "$(control_field Recommends)" Recommends)"
    if [[ -s "$WORK/unmapped" ]]; then
        warn "Debian dependencies with no Fedora mapping (skipped, add them to deps.map):"
        sed 's/^/    /' "$WORK/unmapped" >&2
    fi

    {
        echo '%global debug_package %{nil}'
        echo '%global __os_install_post %{nil}'
        echo '%global _build_id_links none'
        echo
        echo "Name:           $PKG_NAME"
        [[ -n "$RPM_EPOCH" ]] && echo "Epoch:          $RPM_EPOCH"
        echo "Version:        $RPM_VERSION"
        echo "Release:        $RPM_RELEASE"
        echo "Summary:        ${summary:-Claude desktop app}"
        echo "License:        Proprietary"
        echo "URL:            ${homepage:-https://claude.ai}"
        echo "AutoReqProv:    no"
        while IFS= read -r d; do [[ -n "$d" ]] && echo "Requires:       $d"; done <<<"$requires"
        while IFS= read -r d; do [[ -n "$d" ]] && echo "Recommends:     $d"; done <<<"$recommends"
        echo
        echo '%description'
        echo "Claude desktop app, repackaged unchanged from Anthropic's official"
        echo "Debian package $PKG_NAME $deb_version ($deb_arch)."
        echo
        echo '%install'
        echo "cp -a '$STAGE'/. %{buildroot}/"
        echo
        echo '%post'
        echo 'update-desktop-database -q %{_datadir}/applications &>/dev/null || :'
        echo 'touch --no-create %{_datadir}/icons/hicolor &>/dev/null || :'
        echo
        echo '%postun'
        echo 'update-desktop-database -q %{_datadir}/applications &>/dev/null || :'
        echo
        echo '%posttrans'
        echo 'gtk-update-icon-cache -q %{_datadir}/icons/hicolor &>/dev/null || :'
        echo
        echo '%files'
        echo '%defattr(-,root,root,-)'
        cat "$WORK/files.list"
    } > "$WORK/$PKG_NAME.spec"
}

# --- main -------------------------------------------------------------------

LATEST_VERSION=""
UP_TO_DATE=0
if [[ -n "$LOCAL_DEB" ]]; then
    [[ $CHECK_ONLY -eq 1 ]] && die "--check cannot be combined with --deb"
    [[ -f "$LOCAL_DEB" ]] || die "file not found: $LOCAL_DEB"
    warn "using a local .deb: its signature is NOT verified"
    DEB="$LOCAL_DEB"
else
    verify_repo_and_download
fi

if [[ $CHECK_ONLY -eq 1 ]]; then
    split_version "$LATEST_VERSION"
    echo "latest:    ${RPM_EPOCH:+$RPM_EPOCH:}$RPM_VERSION-$RPM_RELEASE (deb $LATEST_VERSION)"
    echo "installed: $(installed_evr | grep . || echo none)"
    exit 0
fi
[[ $UP_TO_DATE -eq 1 ]] && exit 0

STAGE="$WORK/root"
extract_deb
[[ "$(control_field Package)" == "$PKG_NAME" ]] || die "this .deb is not $PKG_NAME"
ctrl_arch="$(control_field Architecture)"
[[ "$ctrl_arch" == "$deb_arch" || "$ctrl_arch" == all ]] \
    || die ".deb is for $ctrl_arch, target is $deb_arch (use --arch)"
strip_debianisms
write_filelist
write_spec

log "building rpm"
mkdir -p "$WORK/rpmbuild" "$OUT_DIR"
rpmbuild -bb --quiet --target "$rpm_arch" \
    --define "_topdir $WORK/rpmbuild" \
    "$WORK/$PKG_NAME.spec" >"$WORK/rpmbuild.log" 2>&1 \
    || { cat "$WORK/rpmbuild.log" >&2; die "rpmbuild failed"; }

RPM_FILE="$(find "$WORK/rpmbuild/RPMS" -name '*.rpm' | head -n 1)"
[[ -n "$RPM_FILE" ]] || die "rpmbuild produced no package"
cp "$RPM_FILE" "$WORK/$PKG_NAME.spec" "$OUT_DIR/"
RPM_FILE="$OUT_DIR/$(basename "$RPM_FILE")"
log "built $RPM_FILE"

if [[ $DO_INSTALL -eq 1 ]]; then
    log "installing (sudo dnf install)"
    sudo dnf install "$RPM_FILE"
else
    echo
    echo "Install with:  sudo dnf install $RPM_FILE"
fi
