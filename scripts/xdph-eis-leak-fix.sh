#!/usr/bin/env bash
#
# Guided local build of the xdg-desktop-portal-hyprland InputCapture EIS fd leak fix.
#
# Upstream issue:  hyprwm/xdg-desktop-portal-hyprland#419
# Upstream fix:    b38a718693933f31df3b8746f0c44dbcc7563302
#                  "input-capture: drop sessions once they are closed"
# It is not part of any release yet (upstream VERSION is still 1.5.0), and the
# Arch/CachyOS 1.5.0 package is built from the v1.5.0 tarball without patches,
# so it does not contain the fix.
#
# What this script does:
#   - builds the fix commit from source as a local pacman package (makepkg)
#   - installs it with pacman, keeping the system binary package-owned
#   - restarts the portal services
#
# Usage:
#   ./xdph-eis-leak-fix.sh status     read-only state report (default)
#   ./xdph-eis-leak-fix.sh install    guided local build + install
#   ./xdph-eis-leak-fix.sh verify     EIS fd count before/after edge crossings
#   ./xdph-eis-leak-fix.sh rollback   restore the repo version of the package
#
set -euo pipefail

readonly FIX_COMMIT="b38a718693933f31df3b8746f0c44dbcc7563302"
readonly FIX_PKGVER="1.5.0"
# 99 keeps pacman from replacing this local build with future rebuilds of 1.5.0;
# the next real release (1.5.1+) compares higher by pkgver and replaces it.
readonly FIX_PKGREL="99"
readonly UPSTREAM_URL="https://github.com/hyprwm/xdg-desktop-portal-hyprland"
readonly PACKAGE="xdg-desktop-portal-hyprland"
readonly BINARY="/usr/lib/xdg-desktop-portal-hyprland"
readonly BUILD_DIR="${XDPH_BUILD_DIR:-$HOME/build/xdph-pkg}"
readonly MARKER=".xdph-eis-leak-fix"
readonly RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

readonly BUILD_DEPS=(base-devel git cmake ninja hyprland-protocols sdbus-cpp
	hyprwayland-scanner hyprlang hyprutils hyprtoolkit qt6-base libinih
	pipewire libdrm wayland wayland-protocols mesa)

if [[ -t 1 ]]; then
	C_TITLE=$'\033[1m'
	C_OK=$'\033[32m'
	C_WARN=$'\033[33m'
	C_ERR=$'\033[31m'
	C_OFF=$'\033[0m'
else
	C_TITLE="" C_OK="" C_WARN="" C_ERR="" C_OFF=""
fi

title() { printf '\n%s== %s ==%s\n' "$C_TITLE" "$*" "$C_OFF"; }
info() { printf '%s\n' "$*"; }
ok() { printf '%s[ok]%s %s\n' "$C_OK" "$C_OFF" "$*"; }
warn() { printf '%s[warn]%s %s\n' "$C_WARN" "$C_OFF" "$*"; }
die() {
	printf '%s[error]%s %s\n' "$C_ERR" "$C_OFF" "$*" >&2
	exit 1
}

confirm() {
	local answer=""
	printf '%s [y/N] ' "$1"
	if ! read -r answer; then
		printf '\n'
		return 1
	fi
	[[ "$answer" == "y" || "$answer" == "Y" || "$answer" == "yes" ]]
}

need_cmd() {
	command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

require_arch() {
	need_cmd pacman
	need_cmd makepkg
	need_cmd vercmp
	need_cmd sudo
}

require_user() {
	[[ "$EUID" -ne 0 ]] || die "run as your normal user, not root (the script calls sudo itself)"
}

installed_version() {
	pacman -Q "$PACKAGE" 2>/dev/null | awk '{print $2}' || true
}

missing_deps() {
	local dep
	for dep in "${BUILD_DEPS[@]}"; do
		if ! pacman -Q "$dep" >/dev/null 2>&1; then
			printf '%s\n' "$dep"
		fi
	done
}

eis_sessions() {
	find "$RUNTIME_DIR" -maxdepth 1 -name 'eis-[0-9]*' ! -name '*.lock' 2>/dev/null | sort || true
}

eis_locks() {
	find "$RUNTIME_DIR" -maxdepth 1 -name 'eis-*.lock' 2>/dev/null | sort || true
}

service_state() {
	systemctl --user is-active xdg-desktop-portal-hyprland 2>/dev/null || true
}

print_eis_state() {
	local sessions locks
	sessions="$(eis_sessions)"
	locks="$(eis_locks)"
	info "EIS sockets in $RUNTIME_DIR: $(printf '%s' "$sessions" | grep -c . || true)"
	if [[ -n "$sessions" ]]; then
		printf '%s\n' "$sessions" | sed 's/^/    /'
	fi
	info "EIS lock files in $RUNTIME_DIR: $(printf '%s' "$locks" | grep -c . || true)"
}

print_version_verdict() {
	local cur
	cur="$(installed_version)"
	if [[ -z "$cur" ]]; then
		warn "$PACKAGE is not installed"
		return
	fi
	if [[ "$(vercmp "$cur" "1.5.1")" -ge 0 ]]; then
		ok "installed version $cur is a release newer than 1.5.0, which should contain the fix"
		info "  run: $0 verify"
	elif [[ "$(vercmp "$cur" "$FIX_PKGVER-$FIX_PKGREL")" -ge 0 ]]; then
		ok "installed version $cur is at or above the local fix build ($FIX_PKGVER-$FIX_PKGREL)"
		info "  the fix should already be active; run: $0 verify"
	else
		warn "installed version $cur is the 1.5.0 release build, which does NOT contain the fix"
		info "  the fix is upstream commit $FIX_COMMIT, not in any release yet"
		info "  run: $0 install"
	fi
}

cmd_status() {
	title "Portal package"
	if pacman -Q "$PACKAGE" >/dev/null 2>&1; then
		pacman -Q "$PACKAGE"
		info "binary: $BINARY"
		info "service: $(service_state)"
	else
		warn "$PACKAGE is not installed"
	fi
	pacman -Q hyprland 2>/dev/null | sed 's/^/hyprland: /' || true

	title "Fix build state"
	print_version_verdict

	title "Build dependencies"
	local missing
	missing="$(missing_deps)" || true
	if [[ -z "$missing" ]]; then
		ok "all build dependencies are installed"
	else
		info "missing: $(printf '%s' "$missing" | tr '\n' ' ')"
		info "install runs: sudo pacman -S --needed (only for the missing ones)"
	fi
	info "build directory: $BUILD_DIR"

	title "EIS runtime state"
	print_eis_state

	title "Recent input-capture log"
	journalctl --user -u xdg-desktop-portal-hyprland -n 200 --no-pager 2>/dev/null |
		grep -i 'input-capture' | tail -n 8 || true
}

write_pkgbuild() {
	cat >"$BUILD_DIR/PKGBUILD" <<EOF
pkgname=$PACKAGE
pkgver=$FIX_PKGVER
_commit=$FIX_COMMIT
pkgrel=$FIX_PKGREL
pkgdesc='xdg-desktop-portal backend for hyprland (local build with the InputCapture EIS fd leak fix)'
arch=(x86_64)
url="$UPSTREAM_URL"
license=(MIT)
provides=(xdg-desktop-portal-impl)
depends=(libgcc libstdc++ glibc hyprlang libhyprlang.so=2-64
         hyprutils libhyprutils.so=13-64 hyprtoolkit libinih pipewire
         qt6-base sdbus-cpp libsdbus-c++.so=2-64 util-linux-libs
         libuuid.so xdg-desktop-portal)
makedepends=(git cmake ninja hyprland-protocols hyprwayland-scanner wayland wayland-protocols)
source=("\$pkgname::git+$UPSTREAM_URL#commit=\$_commit")
sha256sums=('SKIP')

build() {
  cd "\$srcdir/\$pkgname"
  # BUILD_TESTING=OFF: upstream's xdph_tests target fails to link against the
  # system gtest (1.18) and the tests are not needed for the fix
  cmake -B build -DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_INSTALL_LIBEXECDIR=/usr/lib -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF
  cmake --build build -j"\$(nproc)"
}

package() {
  cd "\$srcdir/\$pkgname"
  DESTDIR="\$pkgdir" cmake --install build
  install -Dm0644 -t "\$pkgdir/usr/share/licenses/\$pkgname/" LICENSE
}
EOF
}

prepare_build_dir() {
	if [[ -d "$BUILD_DIR" && -n "$(ls -A "$BUILD_DIR" 2>/dev/null)" && ! -f "$BUILD_DIR/$MARKER" ]]; then
		warn "$BUILD_DIR exists and was not created by this script"
		ls -A "$BUILD_DIR" | sed 's/^/    /'
		confirm "Remove leftover build artifacts in it and continue?" || die "aborted; set XDPH_BUILD_DIR to use another directory"
	fi
	mkdir -p "$BUILD_DIR"
	rm -rf -- "$BUILD_DIR/src" "$BUILD_DIR/pkg" "$BUILD_DIR/$PACKAGE" \
		"$BUILD_DIR"/*.pkg.tar.* "$BUILD_DIR/PKGBUILD"
	: >"$BUILD_DIR/$MARKER"
	write_pkgbuild
}

restart_portal() {
	info "restarting xdg-desktop-portal-hyprland and xdg-desktop-portal"
	systemctl --user restart xdg-desktop-portal-hyprland xdg-desktop-portal
	ok "portal restarted (state: $(service_state))"
}

cmd_install() {
	require_user
	require_arch

	title "Plan"
	info "build directory : $BUILD_DIR"
	info "upstream commit : $FIX_COMMIT"
	info "package version : $FIX_PKGVER-$FIX_PKGREL (local build, pacman-owned)"
	info "The script will:"
	info "  1. install missing build dependencies with sudo pacman"
	info "  2. write a PKGBUILD that builds the fix commit from source"
	info "  3. run makepkg -si (asks for sudo to install the package)"
	info "  4. restart the portal services"
	info "Rollback at any time: $0 rollback"
	confirm "Continue?" || die "aborted"

	local missing
	missing="$(missing_deps)" || true
	if [[ -n "$missing" ]]; then
		title "Installing build dependencies"
		info "missing: $(printf '%s' "$missing" | tr '\n' ' ')"
		confirm "Install them now with sudo pacman -S --needed?" || die "aborted"
		local -a want=()
		local dep
		while IFS= read -r dep; do
			if [[ -n "$dep" ]]; then
				want+=("$dep")
			fi
		done <<<"$missing"
		sudo pacman -S --needed -- "${want[@]}"
	else
		ok "all build dependencies are installed"
	fi

	title "Building and installing the local package"
	info "This clones $UPSTREAM_URL, builds commit $FIX_COMMIT and installs"
	info "the resulting package $FIX_PKGVER-$FIX_PKGREL with pacman (asks for sudo)."
	confirm "Build and install the local package now?" || die "aborted"
	prepare_build_dir
	(cd "$BUILD_DIR" && makepkg -si)

	title "Restarting the portal"
	if confirm "Restart xdg-desktop-portal-hyprland and xdg-desktop-portal now?"; then
		restart_portal
	else
		warn "portal not restarted; the fix only takes effect after: systemctl --user restart xdg-desktop-portal-hyprland xdg-desktop-portal"
	fi

	title "Done"
	ok "local package installed: $(installed_version)"
	info "next: cross the screen edge with lan-mouse a few times, then run:"
	info "  $0 verify"
}

cmd_verify() {
	title "EIS fd leak verification"
	info "A leaking portal keeps one eis-N socket per InputCapture session in"
	info "$RUNTIME_DIR, even after lan-mouse closes the session."
	info "With the fix the count must stay at the live session only."
	print_version_verdict
	info ""

	if confirm "Restart the portal first to start from a clean state?"; then
		restart_portal
	fi

	local before after
	before="$(eis_sessions | grep -c . || true)"
	title "Before"
	print_eis_state

	info ""
	info "Now use lan-mouse: cross the screen edge to the peer and back 5-10 times."
	printf 'Press Enter when done... '
	read -r _

	title "After"
	after="$(eis_sessions | grep -c . || true)"
	print_eis_state
	info ""
	info "session sockets before: $before, after: $after"

	if [[ "$after" -eq 0 ]]; then
		warn "no input-capture session was observed: start lan-mouse and cross the edge, then run verify again"
	elif [[ "$after" -le "$before" ]]; then
		ok "count did not grow: the fix looks active"
	else
		warn "count grew by $((after - before)): sessions are still leaking"
		info "  check that the local build is installed: $0 status"
		info "  and that the portal was restarted after installing it"
	fi

	info ""
	info "last input-capture log lines:"
	journalctl --user -u xdg-desktop-portal-hyprland -n 200 --no-pager 2>/dev/null |
		grep -i 'input-capture' | tail -n 12 || true
}

cmd_rollback() {
	require_user
	require_arch
	title "Rollback"
	info "This reinstalls the repository version of $PACKAGE, replacing the local build."
	confirm "Continue?" || die "aborted"
	sudo pacman -S "$PACKAGE"
	restart_portal
	ok "rolled back to $(installed_version)"
}

usage() {
	cat <<'EOF'
Guided local build of the xdg-desktop-portal-hyprland InputCapture EIS fd leak fix.

Upstream issue: hyprwm/xdg-desktop-portal-hyprland#419
Upstream fix:   b38a718693933f31df3b8746f0c44dbcc7563302
                "input-capture: drop sessions once they are closed"
Not part of any release yet (upstream VERSION is still 1.5.0), and the
Arch/CachyOS 1.5.0 package is built from the v1.5.0 tarball without patches.

Usage:
  ./xdph-eis-leak-fix.sh status     read-only state report (default)
  ./xdph-eis-leak-fix.sh install    guided local build + install
  ./xdph-eis-leak-fix.sh verify     EIS fd count before/after edge crossings
  ./xdph-eis-leak-fix.sh rollback   restore the repo version of the package

Environment:
  XDPH_BUILD_DIR   build directory (default: $HOME/build/xdph-pkg)
EOF
}

main() {
	local command="${1:-status}"
	case "$command" in
	status) cmd_status ;;
	install) cmd_install ;;
	verify) cmd_verify ;;
	rollback) cmd_rollback ;;
	-h | --help | help) usage ;;
	*)
		usage
		die "unknown command: $command"
		;;
	esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main "$@"
fi
