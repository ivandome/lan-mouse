# Local fix for the xdg-desktop-portal-hyprland InputCapture EIS fd leak

With `capture_backend = input-capture-portal` on Hyprland, every InputCapture session that closes
leaks one EIS file descriptor inside `xdg-desktop-portal-hyprland` until the same event loop that
talks to the session D-Bus and to Hyprland runs out of fds. The root cause is in the portal, not in
lan-mouse, and the fix is already upstream but not in any release yet.
`xdph-eis-leak-fix.sh` builds that upstream fix locally as a pacman package and walks through
install, verification and rollback.

## Quick path

1. Inspect the current state (read-only):
   `./scripts/xdph-eis-leak-fix.sh status`
2. Build and install the fix commit as a local pacman package:
   `./scripts/xdph-eis-leak-fix.sh install`
3. Cross the screen edge to the peer a few times, then check the fd count stayed flat:
   `./scripts/xdph-eis-leak-fix.sh verify`

Undo at any time with `./scripts/xdph-eis-leak-fix.sh rollback`.

## The problem

**Symptoms.** After repeated edge crossings or peer reconnects, `$XDG_RUNTIME_DIR` accumulates
`eis-N` sockets and `eis-N.lock` files that never go away. Once the fd count is exhausted the
session collapses: `xdg-desktop-portal` logs `Failed to ConnectToEIS: System.Error.ETOOMANYREFS`,
Hyprland logs `failed to accept: Too many open files` and aborts, and Chromium-based clients die
on the protocol error.

**Root cause (`hyprwm/xdg-desktop-portal-hyprland#419`).** `CInputCapturePortal::SSession::onDestroy`
in the portal disabled the session and marked it dead, but never removed it from
`CInputCapturePortal::m_sessions`. The session object therefore stayed alive for the lifetime of
the portal process, and with it the EIS fd the portal cached from `ConnectToEIS`.

**Upstream fix.** Commit
[`b38a718693933f31df3b8746f0c44dbcc7563302`](https://github.com/hyprwm/xdg-desktop-portal-hyprland/commit/b38a718693933f31df3b8746f0c44dbcc7563302)
("input-capture: drop sessions once they are closed", 2026-12-05) adds six lines to `onDestroy`:
`g_pPortalManager->addIdle(|| removeSession(handle))`. It relies on
[`85450448ea40a54ec4f10bd607e68019d8f5cc41`](https://github.com/hyprwm/xdg-desktop-portal-hyprland/commit/85450448ea40a54ec4f10bd607e68019d8f5cc41)
(#449, 2026-11-01), which made the cached EIS fd owned by the session so that erasing the session
closes it.

**Why lan-mouse triggers it.** The capture side
(`input-capture/src/libei.rs`) creates a new EIS session on every client add/remove and on every
portal zone change, and closes it when it is done; each closed session leaves one leaked fd on the
portal side. The emulation side creates a single session for its whole lifetime and does not churn.
Nothing in lan-mouse reacts to keymap changes on the EIS path.

**Not the cause.** The compositor side is already fixed: Hyprland
[`fc2367b4ff`](https://github.com/hyprwm/Hyprland/commit/fc2367b4ff) ("input-capture: implement the
session destroy request", #16204) shipped in v0.57.0. PR
[#421](https://github.com/hyprwm/xdg-desktop-portal-hyprland/pull/421) (`input-capture: destroy
sessions on close`) is still open and was **not** the merged fix.

## Current status (2026-12-23)

| Component | State |
|---|---|
| upstream xdph | fix is on `main` (`b38a7186…`); `VERSION` is still `1.5.0`, so no release contains it |
| Arch / CachyOS package | `1.5.0-3` / `1.5.0-3.1` are built from the `v1.5.0` tarball with no patches — no fix |
| Hyprland 0.57.x | compositor side already has the session destroy request |
| lan-mouse capture | still recreates the session per client/zone update; harmless once the portal drops sessions |

## Options

| Option | What it does | When to use |
|---|---|---|
| Local build (this script) | builds the upstream fix commit as package `1.5.0-99`, installed by pacman | recommended now |
| Wait for release | a future `1.5.1+` compares higher by `pkgver` and replaces the local package on upgrade | later, needs no action |
| `eis-guard` watchdog | user systemd timer restarts `xdg-desktop-portal-hyprland` when leaked `eis-*.lock` count passes a threshold | keep running until the fix is verified |
| lan-mouse session reuse | reuse the capture session across client/zone updates | optional; only lowers the leak rate, does not close the leak |
| `capture_backend = layer-shell` | avoids the portal entirely | alternative if capture quality is acceptable |

## What the script changes

| Topic | Behavior |
|---|---|
| package | `xdg-desktop-portal-hyprland 1.5.0-99`, source pinned to the fix commit over git, built with `makepkg` |
| build flags | `-DBUILD_TESTING=OFF`: upstream's `xdph_tests` target (added after v1.5.0) fails to link against the system gtest 1.18 on Arch, and the tests are not needed for the fix |
| `pkgrel=99` | keeps pacman from replacing the local build with future rebuilds of `1.5.0`; a real `1.5.1` wins by `pkgver` |
| dependencies | installs only the missing build dependencies with `sudo pacman -S --needed` |
| prompts | asks before installing dependencies, before building/installing, and before restarting the portal |
| build directory | `~/build/xdph-pkg`, override with `XDPH_BUILD_DIR`; `rm -rf` stays inside it and asks first for a non-empty directory it did not create |
| services | `systemctl --user restart xdg-desktop-portal-hyprland xdg-desktop-portal` |
| privileges | refuses to run as root; calls `sudo` only for `pacman` |
| source | uses the upstream commit as-is; no custom patch, no lan-mouse config change |

## Verify

Expected after the fix: crossing the edge repeatedly keeps at most one live `eis-N` socket and one
`eis-N.lock` in `$XDG_RUNTIME_DIR`, and the portal log shows the session being destroyed without
new sockets appearing.

```bash
./scripts/xdph-eis-leak-fix.sh status     # verdict, deps, sockets vs locks, recent log
./scripts/xdph-eis-leak-fix.sh verify     # before/after socket count across edge crossings
journalctl --user -u xdg-desktop-portal-hyprland -f | grep input-capture
```

- [ ] `status` says the installed version is at or above the local fix build (`1.5.0-99`)
- [ ] `verify` reports the socket count did not grow after real edge crossings
- [ ] `eis-guard` can be disabled once the leak is confirmed gone

## Rollback and limits

- `./scripts/xdph-eis-leak-fix.sh rollback` reinstalls the repository package
  (`sudo pacman -S xdg-desktop-portal-hyprland`) and restarts the portal. Doing those two commands
  by hand is equivalent.
- The script targets Arch-family systems with `pacman`/`makepkg` and pins the package to `x86_64`.
- The build uses the upstream tree at the fix commit, which also contains the changes between
  `v1.5.0` and that commit (for example #449); it is not a v1.5.0 tarball plus one diff.
- `status`, `install` and `verify` were verified statically (`bash -n`, dry runs of the state
  report, and `makepkg --printsrcinfo` on the generated PKGBUILD). `install`, `verify` and
  `rollback` were not executed during authoring because they change the system.

## References

- Issue with the leak and reproductions: <https://github.com/hyprwm/xdg-desktop-portal-hyprland/issues/419>
- Merged fix commit: <https://github.com/hyprwm/xdg-desktop-portal-hyprland/commit/b38a718693933f31df3b8746f0c44dbcc7563302>
- EIS fd ownership change: <https://github.com/hyprwm/xdg-desktop-portal-hyprland/pull/449>
- Unmerged destroy-on-close PR: <https://github.com/hyprwm/xdg-desktop-portal-hyprland/pull/421>
- Hyprland session destroy request: <https://github.com/hyprwm/Hyprland/pull/16204>
- lan-mouse session lifecycle: `input-capture/src/libei.rs`
