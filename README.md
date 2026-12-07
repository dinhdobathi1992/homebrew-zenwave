# ZenWave

Release binaries, installer script, and Homebrew Cask tap for **ZenWave** (an Apache-2.0 fork of [Wave Terminal](https://github.com/wavetermdev/waveterm); see [LICENSE](LICENSE) and [NOTICE](NOTICE)).

**Landing Page:** https://wave.zens.vn/

## Install (macOS & Linux)

Run the installer script — works on macOS (Apple Silicon) and Linux (`x64` and `arm64`: `.deb`, `.rpm`, or `.tar.gz`):

```sh
curl -fsSL https://wave.zens.vn/install.sh | bash
```

### Homebrew (macOS Apple Silicon)

```sh
brew tap dinhdobathi1992/zenwave
brew trust dinhdobathi1992/zenwave
brew install --cask dinhdobathi1992/zenwave/zenwave
```

Because ZenWave uses a self-signed certificate (`ZenWave Local Signing`) and is not notarized, clear the quarantine attribute after the first install:

```sh
xattr -dr com.apple.quarantine /Applications/ZenWave.app
```

### Linux packages

Prebuilt packages for `x64` and `arm64` (minimum glibc 2.28) are attached to every release from `0.19.0` onward:

- **Debian / Ubuntu (`.deb`):** `sudo apt-get install ./ZenWave-linux-<arch>-<version>.deb` (uninstall: `sudo apt remove zenwave`)
- **Fedora / RHEL (`.rpm`):** `sudo dnf install ./ZenWave-linux-<arch>-<version>.rpm` (uninstall: `sudo dnf remove zenwave`)
- **openSUSE (`.rpm`):** `sudo zypper install ./ZenWave-linux-<arch>-<version>.rpm` (uninstall: `sudo zypper remove zenwave`)
- **User tarball (`.tar.gz`, no root):** pass `--user` to `install.sh` (installs under `~/.local/opt/zenwave` with launcher `~/.local/bin/zenwave`)

To update on Linux, re-run `curl -fsSL https://wave.zens.vn/install.sh | bash` (it preserves your existing install method and settings).

### Updates & macOS Keychain

- **macOS in-app updates:** Future updates are delivered in-app (**Install and restart** or **Settings -> Advanced -> Updates -> Check now**). The updater verifies SHA-256 checksums, pins the app's signing certificate hash, and clears `com.apple.quarantine` automatically.
- **Linux update notice:** ZenWave checks the same GitHub release feed and shows the copyable `install.sh` command when a newer release is available.
- **Keychain (`ZenWave Safe Storage`):** When macOS prompts for Keychain access after an install or update, enter your login password and click **Always Allow** (never **Deny**, or saved secrets cannot be decrypted).
