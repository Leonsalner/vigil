# Vigil

**Your agents keep working. Your Mac stays awake.**

A small, native macOS menu bar app for T3 Code agents and Codex / Claude usage limits.
Automatic keep awake, closed-lid protection, and a command line for your agents.

[Download Vigil 1.0](https://github.com/Leonsalner/vigil/releases/tag/v1.0) · macOS 14+ · Intel + Apple silicon · [MIT](LICENSE)

![Vigil panel showing agent activity and usage limits](docs/images/panel.png)

*The real SwiftUI views, rendered offscreen with example data. No live accounts or threads.*

## At a glance

- **Know who needs you.** T3 threads and delegated agents, with working, waiting and unknown states.
- **Keep the work running.** Automatic keep awake, manual and timed holds, battery protection, and optional sleep after work finishes.
- **Close the lid.** One-time administrator-approved setup enables closed-lid protection.
- **See your limits.** Up to two Codex and two Claude accounts, reset times, pace forecasts and banked Codex resets. An experimental learned outlook appears only after it beats the simple forecasts on enough earlier windows.
- **Make it yours.** Choose menu bar readouts, account labels, notifications and a keyboard shortcut.

![Vigil menu bar readout with example usage](docs/images/menu-bar.png)

## Install

1. Download `Vigil-1.0.dmg` from [Releases](https://github.com/Leonsalner/vigil/releases/tag/v1.0) and open the disk image.
2. Drag **Vigil.app** to **Applications**, then eject the disk image.
3. Right-click the app and choose **Open**. Follow the setup assistant to select your accounts.

This curated public build passed build, test, packaging and signature checks, but has not been launch-tested.

Vigil 1.0 is ad-hoc signed and **not notarized**. If macOS still blocks it, after checking that you trust this download, remove its quarantine flag:

```sh
xattr -dr com.apple.quarantine /Applications/Vigil.app
```

The download includes native Intel and Apple silicon binaries. To build from source with Swift 6.2 or later:

```sh
./scripts/package.sh
```

This produces a universal `dist/Vigil.app` and `dist/Vigil-1.0.dmg`. No third-party Swift packages are required.

## Command line

In **Settings › General › Command-line tool**, choose **Add to PATH…**. Ensure `~/.local/bin` is on your shell's PATH.

```sh
vigil                    # list commands
vigil limits             # usage and pace forecasts
vigil limits codex       # filter by account or provider
vigil limits --full      # average and recent pace projections
vigil status             # agents and keep-awake state
vigil refresh            # request fresh usage readings
vigil hold --help        # manual and timed holds
vigil sleep --help       # optional sleep requests
vigil reset --help       # banked Codex resets
```

The app must be running for control commands. `limits` can show cached readings when it is stopped. Sleep requests require their own opt-in. A reset asks for confirmation in the app; `--force` requires a separate opt-in in Settings.

## Permissions and privacy

Vigil reads T3's local SQLite projection read-only. Usage comes from your installed Codex and Claude command-line tools, using the account folders you select. Install and sign in to those tools separately; Vigil does not install them. Their usage interfaces are experimental and may change.

Vigil itself does not read or store credentials. The provider tools it starts may perform their normal account-folder writes and credential refresh. Vigil stores settings, cached usage and optional usage history locally, and fetches provider status from `status.openai.com` and `status.claude.com`.

Closed-lid protection needs a narrow sudoers rule for `/usr/bin/pmset -a disablesleep 0` and `1`. **Set Up…** in the setup assistant or **Settings › Keep Awake › Closed Lid** explains it and requests administrator approval. This changes system-wide sleep behavior while protection is active. You can use Vigil without enabling it.

Notifications need permission. Open at login is optional. Crash reopening is on by default, armed 30 seconds after launch; Force Quit counts as a crash. Use **Quit Vigil** for an intentional exit.

![Vigil notification settings](docs/images/settings.png)

## Build and test

Requires macOS 14+ and a Swift 6.2+ toolchain (Xcode or Command Line Tools).

```sh
swift build
./scripts/test.sh
./scripts/package.sh
```

Live-account checks are opt-in. Some tests use wall-clock timing and can fail under heavy load. The minimum macOS version is the deployment target; this release was not natively verified on macOS 14.

[Release notes](docs/release-notes-1.0.md) · [Artwork and attribution](Artwork/Providers/README.md)

## Future

- Antigravity agents via T3, with usage limits once they can be read.
- More providers.
- A menu bar glyph drawn from the app icon's flame.
- Further validation of learned forecasts against simple pace forecasts on real history.
- Optional sleep when a timed hold ends.

These are directions for future work, not release promises.

Vigil is an independent project, not affiliated with or endorsed by OpenAI, Anthropic or T3 Code. Provider names and marks belong to their respective owners. See the artwork notes for third-party terms.
