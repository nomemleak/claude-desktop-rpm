# claude-desktop-rpm

Run the official **Claude Desktop** Linux beta on **Fedora** (and other RPM-based distros).

Anthropic only ships Claude Desktop for Linux as a `.deb` through its apt repository.
`build-rpm.sh` downloads that official package, verifies it, and rebuilds it locally as
an `.rpm` you can install with `dnf`. The application files are not modified.

> Unofficial project, not affiliated with or endorsed by Anthropic.
> Claude Desktop is proprietary software: this repo contains **only the conversion
> script**. Build the rpm on your own machine and do not publish the resulting packages.

## Quick start

```bash
sudo dnf install rpm-build binutils gnupg2 curl tar zstd xz
git clone https://github.com/nomemleak/claude-desktop-rpm.git
cd claude-desktop-rpm
./build-rpm.sh --install
```

Then launch **Claude** from your app launcher (or run `claude-desktop`) and sign in.

Supported architectures: `x86_64` and `aarch64` (the ones Anthropic publishes).

## Options

| Option | Effect |
|---|---|
| `--install` | Install the built rpm with `sudo dnf install` |
| `--if-newer` | Do nothing if the latest version is already installed |
| `--check` | Print the latest available and installed versions, build nothing |
| `--deb FILE` | Convert a `.deb` you already downloaded (**signature not verified**) |
| `--arch ARCH` | Build for `x86_64` or `aarch64` instead of the current machine |
| `--outdir DIR` | Output directory (default `./dist`) |
| `--keep-work` | Keep the temporary work directory (extracted tree, generated spec, Debian maintainer scripts) |

The generated `.spec` is copied to `dist/` next to the rpm, so you can review it.

## Updating

Claude Desktop does not update itself on Linux; on Debian, apt does it. Here, just run:

```bash
./build-rpm.sh --if-newer --install
```

## What the script does

1. **Verifies the download chain**, the same way apt does:
   - downloads Anthropic's signing key and checks it is exactly
     `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE` (the fingerprint in Anthropic's docs);
   - checks the GPG signature of the repository's `Release` file with that key, and
     refuses it once its `Valid-Until` date has passed;
   - checks the SHA256 of the `Packages` index against the signed `Release`;
   - checks the SHA256 of the `.deb` against the `Packages` index.

   Any mismatch aborts the build before anything is extracted.
2. **Extracts** the `.deb` and removes the parts that only make sense on Debian/Ubuntu:
   the apt source entry (`/etc/apt`), the apt keyring (`/usr/share/keyrings`),
   AppArmor profiles, and any daily cron job that re-registers the apt repository.
   Debian maintainer scripts are **not** run or converted.
3. **Translates dependencies** with [`deps.map`](deps.map) (for example
   `libgtk-3-0t64` → `gtk3`, `ovmf` → `edk2-ovmf`). Debian alternatives such as
   `xdg-desktop-portal-gtk | xdg-desktop-portal-kde` become RPM rich dependencies
   (`(xdg-desktop-portal-gtk or xdg-desktop-portal-kde)`), so each desktop keeps its own
   portal. Debian `Recommends` become RPM `Recommends`, which dnf installs by default,
   just like apt.
   Automatic dependency scanning is disabled because Electron apps bundle their own
   libraries.
4. **Keeps setuid bits** (Electron's `chrome-sandbox`) from the archive and from
   `chmod 4755` lines in the Debian `postinst`.
5. **Builds** the rpm with `rpmbuild`. Version and release come from the Debian version
   (`1.2.3-4` → version `1.2.3`, release `4`).

If a Debian dependency has no entry in `deps.map`, the script prints a warning and skips
it. Add a line to `deps.map` and rebuild (pull requests welcome).

## Cowork on Fedora

Cowork runs its tasks in a QEMU/KVM virtual machine. The rpm recommends
`qemu-system-x86-core` (or `qemu-system-aarch64-core`), `edk2-ovmf` (or `edk2-aarch64`)
and `virtiofsd`. You also need:

```bash
# hardware virtualization must be enabled in your firmware settings
sudo usermod -aG kvm "$USER"          # then log out and back in
sudo modprobe vhost_vsock
echo vhost_vsock | sudo tee /etc/modules-load.d/vhost_vsock.conf
```

Restart Claude Desktop after changing any of this: it checks the requirements at launch.

The app is built and tested by Anthropic for Debian/Ubuntu. If Cowork reports a missing
firmware or QEMU component even with the packages above installed, the app may be looking
for a Debian-specific file path. Please open an issue with the exact message.

## Sign-in is not remembered

Claude Desktop stores your session in the desktop keyring. On GNOME, `gnome-keyring` is
already there. On KDE Plasma, KWallet is used; do not install `gnome-keyring` alongside it.
On other desktops, install and unlock `gnome-keyring`.

## Uninstall

```bash
sudo dnf remove claude-desktop
```

## Contributing

Most fixes are one line in [`deps.map`](deps.map). Before opening a pull request:

```bash
sudo dnf install ShellCheck dpkg python3
shellcheck -S warning build-rpm.sh tests/*.sh
bash tests/run.sh      # end-to-end tests against a fake, locally signed apt repo
```

CI runs these tests in a Fedora container, and once a week also converts the real
package and test-installs it, to catch new dependencies early. Built packages are never
uploaded.

## License

The scripts in this repository are MIT-licensed (see [LICENSE](LICENSE)).
Claude Desktop itself is proprietary software owned by Anthropic.

## Known limitations

Those of the official Linux beta apply (no Computer Use; the global Quick Entry shortcut
needs X11 or the GlobalShortcuts portal on Wayland). See Anthropic's
[Claude Desktop on Linux](https://code.claude.com/docs/en/desktop-linux) page.
