#!/usr/bin/env bash
#
# build.sh — build the xwayland-kbase Xwayland (DRI3 dma-buf passthrough
# for Mali kbase, no DRM render node) for anland, following the same
# interface as producers/mesa-kbase/build.sh.
#
# Usage:
#   ./build.sh --check       verify tools and build dependencies
#   ./build.sh --build       fetch + compile + stage (default)
#   ./build.sh --install     build, then install the staged tree (root)
#   ./build.sh --package deb build, then produce a .deb of the staged tree
#   ./build.sh --download    fetch the CI-built package (.deb, or the
#                            Arch .pkg.tar.zst when pacman is present)
#                            from the xwayland-kbase repo's Releases and
#                            install it (no local build; needs root)
#   ./build.sh --clean       remove the source and staging trees
#   ./build.sh --dry-run     print what would run, build nothing
#
# Layout installed (PREFIX default /usr):
#   lib/anland/xwayland-kbase/Xwayland.bin   the patched server
#   lib/anland/xwayland-kbase/deps/lib/      private libs the build made
#   lib/anland/xwayland-kbase/bin/Xwayland   launcher (files/Xwayland)
#
# The launcher only takes effect when its directory is prepended to
# PATH before the compositor (and therefore xwayland-satellite) starts;
# see README.md. Nothing here touches the distro /usr/bin/Xwayland.
#
# Sources: eMoonT/xwayland-kbase, pinned below. The device network
# cannot sustain full git clones (long pack streams are cut), so the
# source is fetched as a tarball with resumable curl, the same strategy
# xwayland-kbase's own build.sh uses for the xserver tree.
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SRC=${XWAYLAND_KBASE_SRC:-$HERE/../xwayland-kbase-src}
STAGE=$HERE/stage
PREFIX=${XWAYLAND_KBASE_PREFIX:-/usr}
VERSION=1.0.1
# The xwayland-kbase release the prebuilt package is fetched from by
# --download; keep in step with the package version there.
XWL_RELEASE=v1.0.1
# Pinned: xwayland-kbase v1.0.1 release
# (audit fixes + release workflow). Verify on a device before bumping.
REF=4890bd0bdf98465ec038abb679158dd7cc77ea41
TARBALL_URL=https://github.com/eMoonT/xwayland-kbase/archive/$REF.tar.gz
MODE=build
DRY_RUN=0

log() { printf 'xwayland-kbase: %s\n' "$*" >&2; }
die() { printf 'xwayland-kbase: %s\n' "$*" >&2; exit 1; }
run() { if [[ $DRY_RUN == 1 ]]; then printf '+ %s\n' "$*"; else "$@"; fi; }

while [[ $# -gt 0 ]]; do
    case $1 in
        --check) MODE=check ;;
        --build) MODE=build ;;
        --install) MODE=install ;;
        --package)
            MODE=package
            [[ ${2:-} == deb ]] || die "--package takes 'deb' (for Arch, use Arch_v5/PKGBUILD)"
            shift
            ;;
        --download) MODE=download ;;
        --clean) MODE=clean ;;
        --dry-run) DRY_RUN=1 ;;
        *) die "unknown argument: $1" ;;
    esac
    shift
done

check_tools() {
    local missing=()
    for tool in curl tar meson ninja pkg-config patch cc; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    # Build dependencies of the xserver (Debian names in the README);
    # pkg-config probes catch the common gaps cheaply.
    for pc in xproto xkbfile xfont2 xcvt xshmfence pixman-1 libdrm wayland-client; do
        pkg-config --exists "$pc" 2>/dev/null || missing+=("pkg-config:$pc")
    done
    # dri.pc gates the GLX provider at configure time (Blender needs it).
    pkg-config --exists dri 2>/dev/null || \
        log "warning: dri.pc not found (install mesa-common-dev); the build will have no GLX"
    if [[ ${#missing[@]} -gt 0 ]]; then
        printf 'xwayland-kbase: missing: %s\n' "${missing[*]}" >&2
        return 1
    fi
    log "tools and build dependencies look present"
}

fetch_source() {
    if [[ -f $SRC/.anland-ref && $(cat "$SRC/.anland-ref") == "$REF" ]]; then
        log "source already at $REF"
        return
    fi
    run rm -rf "$SRC"
    run mkdir -p "$SRC"
    log "fetching xwayland-kbase $REF (tarball)"
    if [[ $DRY_RUN == 0 ]]; then
        local tmp=$SRC.tar.gz
        for attempt in 1 2 3 4 5; do
            curl -fSL --retry 3 -C - -o "$tmp" "$TARBALL_URL" && break
            log "download attempt $attempt failed; resuming"
            sleep 2
        done
        tar tzf "$tmp" >/dev/null
        tar xzf "$tmp" -C "$SRC" --strip-components=1
        rm -f "$tmp"
        echo "$REF" >"$SRC/.anland-ref"
    fi
}

do_build() {
    fetch_source
    # The upstream build.sh assembles deps + xserver and compiles the
    # patched Xwayland into work/. It is idempotent.
    run bash "$SRC/build.sh"
    local bin=$SRC/work/xserver/build/hw/xwayland/Xwayland
    [[ $DRY_RUN == 1 || -x $bin ]] || die "build did not produce $bin"
    # Stage the install tree.
    run rm -rf "$STAGE"
    run mkdir -p "$STAGE/lib/anland/xwayland-kbase/bin" \
                 "$STAGE/lib/anland/xwayland-kbase/deps/lib"
    run cp "$bin" "$STAGE/lib/anland/xwayland-kbase/Xwayland.bin"
    if [[ -d $SRC/work/deps/lib ]]; then
        run cp -a "$SRC"/work/deps/lib/*.so* \
            "$STAGE/lib/anland/xwayland-kbase/deps/lib/" 2>/dev/null || true
    fi
    run cp "$HERE/files/Xwayland" "$STAGE/lib/anland/xwayland-kbase/bin/Xwayland"
    run chmod +x "$STAGE/lib/anland/xwayland-kbase/bin/Xwayland" \
                 "$STAGE/lib/anland/xwayland-kbase/Xwayland.bin"
    log "staged into $STAGE (PREFIX layout: lib/anland/xwayland-kbase)"
}

do_install() {
    do_build
    [[ $DRY_RUN == 1 ]] && { log "would install $STAGE/ into $PREFIX"; return; }
    cp -a "$STAGE"/. "$PREFIX"/
    log "installed under $PREFIX/lib/anland/xwayland-kbase"
    log "prepend $PREFIX/lib/anland/xwayland-kbase/bin to PATH before starting the compositor"
}

do_package_deb() {
    do_build
    command -v dpkg-deb >/dev/null 2>&1 || \
        die "dpkg-deb not found; on Arch use Arch_v5/PKGBUILD instead"
    local arch
    arch=$(dpkg --print-architecture 2>/dev/null || echo arm64)
    local pkgroot=$HERE/pkg-deb
    run rm -rf "$pkgroot"
    run mkdir -p "$pkgroot/DEBIAN"
    run cp -a "$STAGE"/. "$pkgroot"/
    if [[ $DRY_RUN == 0 ]]; then
        cat >"$pkgroot/DEBIAN/control" <<EOF
Package: anland-xwayland-kbase
Version: $VERSION+git${REF:0:7}
Architecture: $arch
Maintainer: eMoonT
Section: x11
Priority: optional
Depends: libc6, libxkbfile1, libxfont2, libxcvt0, libxshmfence1, libxau6, libxdmcp6, libfontenc1, libpixman-1-0, libdrm2
Description: Xwayland with DRI3 dma-buf passthrough for Mali kbase (anland)
 Xwayland patched with a DRI3 provider that wraps client dma-bufs
 directly (no DRM render node), for the Anland stack on Dimensity /
 Mali-G925. Installed under /usr/lib/anland/xwayland-kbase; the
 launcher there must be on PATH ahead of /usr/bin for
 xwayland-satellite to pick it up. See the project README.
EOF
        dpkg-deb --build "$pkgroot" "$HERE/anland-xwayland-kbase_${VERSION}+git${REF:0:7}_${arch}.deb"
        log "package: $HERE/anland-xwayland-kbase_${VERSION}+git${REF:0:7}_${arch}.deb"
    fi
}

# Install a local Arch package file. The release packages are unsigned
# and a stock pacman.conf requires signatures for local files, so go
# through a throwaway config copy with LocalFileSigLevel = Optional;
# the system /etc/pacman.conf is never touched (same approach as
# producers/niri/Arch_v5/build.sh).
pacman_install_local() {
    local pkg=$1 cfg rc=0
    cfg=$(mktemp)
    cp /etc/pacman.conf "$cfg"
    sed -i 's/^#\?LocalFileSigLevel.*/LocalFileSigLevel = Optional/' "$cfg"
    grep -q '^LocalFileSigLevel' "$cfg" || \
        printf '\n[options]\nLocalFileSigLevel = Optional\n' >>"$cfg"
    # The fork mesa-panvk-kbase is the system's OpenGL driver, but
    # it is not built as a glvnd vendor: it installs its own
    # libEGL/libGLESv2 files, headers and .pc files, which libglvnd
    # also ships, and older fork packages do not declare
    # provides=opengl-driver. When the fork is installed, tell
    # pacman the virtual dep is met instead of letting it pull
    # stock mesa (which conflicts with the fork), and let libglvnd
    # take over the conflicting EGL/GLES files; ensure_fork_egl()
    # in install.sh re-points the soname symlinks at the fork's
    # versioned libraries afterwards.
    local -a assume=() overwrite=()
    if pacman -Q mesa-panvk-kbase >/dev/null 2>&1; then
        assume=(--assume-installed "opengl-driver=$(pacman -Q mesa-panvk-kbase | awk '{print $2}')")
        overwrite=(
            --overwrite '/usr/include/EGL/*'
            --overwrite '/usr/include/GL/*'
            --overwrite '/usr/include/GLES2/*'
            --overwrite '/usr/include/GLES3/*'
            --overwrite '/usr/include/KHR/khrplatform.h'
            --overwrite '/usr/lib/libEGL.so*'
            --overwrite '/usr/lib/libGLESv2.so*'
            --overwrite '/usr/lib/pkgconfig/egl.pc'
            --overwrite '/usr/lib/pkgconfig/glesv2.pc'
        )
    fi
    pacman --config "$cfg" -U --noconfirm "${assume[@]}" "${overwrite[@]}" "$pkg" || rc=$?
    rm -f "$cfg"
    return $rc
}

do_download() {
    local base=https://github.com/eMoonT/xwayland-kbase/releases/download/$XWL_RELEASE
    if command -v pacman >/dev/null 2>&1 && ! command -v dpkg >/dev/null 2>&1; then
        local pkg=anland-xwayland-kbase-${VERSION}-1-aarch64.pkg.tar.zst
        log "fetching $base/$pkg"
        [[ $DRY_RUN == 1 ]] && return
        curl -fSL --retry 3 -C - -o "$HERE/$pkg" "$base/$pkg"
        pacman_install_local "$HERE/$pkg"
    else
        local deb=anland-xwayland-kbase_${VERSION}_arm64.deb
        log "fetching $base/$deb"
        [[ $DRY_RUN == 1 ]] && return
        curl -fSL --retry 3 -C - -o "$HERE/$deb" "$base/$deb"
        if command -v dpkg >/dev/null 2>&1; then
            # dpkg alone does not resolve dependencies: the package is
            # left unconfigured when its runtime libraries
            # (libxkbfile1, libxfont2, libxcvt0, libfontenc1,
            # libpixman-1-0) are missing. Installing the local .deb
            # through apt-get pulls those in and configures it in
            # one step; keep plain dpkg only where apt-get is absent.
            if command -v apt-get >/dev/null 2>&1; then
                apt-get install -y "$HERE/$deb"
            else
                dpkg -i "$HERE/$deb"
            fi
        else
            # No package manager route: unpack the tree into PREFIX.
            local tmp
            tmp=$(mktemp -d)
            (cd "$tmp" && ar x "$HERE/$deb" && tar xzf data.tar.gz)
            cp -a "$tmp"/. "$PREFIX"/
            rm -rf "$tmp"
        fi
    fi
    log "installed the $XWL_RELEASE package"
}

case $MODE in
    check) check_tools ;;
    build) do_build ;;
    install) do_install ;;
    package) do_package_deb ;;
    download) do_download ;;
    clean) run rm -rf "$SRC" "$STAGE" "$HERE/pkg-deb" ;;
esac
