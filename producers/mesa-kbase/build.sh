#!/usr/bin/env bash
#
# build.sh — build the PanVK kbase Mesa (MediaTek Dimensity / Arm Mali) for
# anland, with plain Meson and native Arch/Debian packaging.
#
# It does not call any fork-specific helper script and does not depend on
# dpkg-deb being present on an Arch system: the same Meson build feeds
# `meson install`, a `.pkg.tar.zst` (pacman) or a `.deb`.
#
# Usage:
#   ./build.sh --check                  verify tools, no build
#   ./build.sh --build                  configure + compile
#   ./build.sh --install                build, then `meson install` (root)
#   ./build.sh --package auto|arch|deb  build, then produce a native package
#   ./build.sh --clean                  remove the build tree
#   ./build.sh --dry-run                print the Meson command only
#
# Sources:
#   --repo alhkxsj | funnymdzz | <git-url>   default: alhkxsj
#   --ref REF                               default: pinned commit (below)
#   --with-llvm | --no-llvm | --llvm=auto   LLVM/CLC strategy (default: auto)
#
# Notes:
#   * Alhkxsj/mesa ships the PanVK kbase backend *with* dma-buf/WSI support,
#     which anland's zero-copy path needs. funnymdzz/mesa builds with the same
#     Meson options but its kbase backend documents dma-buf import and WSI as
#     future work, so it is only useful for bring-up.
#   * The build enables Gallium (panfrost + zink), EGL and GLES2 as well as
#     PanVK, because anland reaches GL through Zink on top of PanVK.
#   * Patches in producers/mesa-kbase/patches/*.patch are applied to the
#     pinned source after fetch (see apply_patches). They must apply
#     cleanly to $REF with `git apply`; keep them small and upstreamable.
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SRC=${MESA_KBASE_SRC:-$HERE/../mesa-kbase-src}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 4)}
PREFIX=${MESA_KBASE_PREFIX:-/usr}
# Pinned on purpose: the kbase backend moves fast and a floating branch
# makes on-device results irreproducible. This is Alhkxsj/mesa main as of
# 2026-12-29; to upgrade, verify the new commit on a device, then change
# this one line. The built package records the exact commit (see
# stamp_revision).
REF=cf5d55b6f4c7cb38a7ba1c179568f5728896c7fc
REPO_NAME=alhkxsj
MODE=build
PKG_FORMAT=auto
DRY_RUN=0
EXTRA_MESON=()
WITH_X11=1
# auto = use LLVM when LLVMSPIRVLib is present, otherwise fall back to the
# system mesa_clc. panfrost/panvk require CLC, and CLC requires LLVM.
WITH_LLVM=auto

REPO_ALHKXSJ=https://github.com/Alhkxsj/mesa
REPO_FUNNYMDZZ=https://github.com/funnymdzz/mesa

log() { printf 'mesa-kbase: %s\n' "$*" >&2; }
die() {
    printf 'mesa-kbase: %s\n' "$*" >&2
    exit 1
}

usage() {
    sed -n '2,32p' "$0"
}

while [[ $# -gt 0 ]]; do
    case $1 in
    --check) MODE=check ;;
    --build) MODE=build ;;
    --install) MODE=install ;;
    --clean) MODE=clean ;;
    --dry-run) DRY_RUN=1 ;;
    --package) PKG_FORMAT=${2:?--package needs auto|arch|deb}; MODE=package; shift ;;
    --package=*) PKG_FORMAT=${1#*=}; MODE=package ;;
    --repo) REPO_NAME=${2:?--repo needs a value}; shift ;;
    --repo=*) REPO_NAME=${1#*=} ;;
    --ref) REF=${2:?--ref needs a value}; shift ;;
    --ref=*) REF=${1#*=} ;;
    --prefix) PREFIX=${2:?--prefix needs a value}; shift ;;
    --prefix=*) PREFIX=${1#*=} ;;
    --jobs | -j) JOBS=${2:?--jobs needs a value}; shift ;;
    --meson-arg) EXTRA_MESON+=("${2:?--meson-arg needs a value}"); shift ;;
    --meson-arg=*) EXTRA_MESON+=("${1#*=}") ;;
    --no-x11) WITH_X11=0 ;;
    --with-llvm) WITH_LLVM=1 ;;
    --no-llvm) WITH_LLVM=0 ;;
    --llvm=*) WITH_LLVM=${1#*=} ;;
    --help | -h)
        usage
        exit 0
        ;;
    *)
        die "unknown argument: $1"
        ;;
    esac
    shift
done

case $REPO_NAME in
alhkxsj) REPO=$REPO_ALHKXSJ ;;
funnymdzz) REPO=$REPO_FUNNYMDZZ ;;
http*) REPO=$REPO_NAME ;;
*) die "unknown --repo '$REPO_NAME' (alhkxsj | funnymdzz | git URL)" ;;
esac

[[ $PKG_FORMAT == auto || $PKG_FORMAT == arch || $PKG_FORMAT == deb ]] ||
    die "--package expects auto, arch or deb"

# Arch uses /usr/lib; Debian multiarch uses /usr/lib/<triplet>.
libdir=lib
for d in /usr/lib/*-linux-gnu; do
    if [[ -d $d ]]; then
        libdir=lib/${d##*/}
        break
    fi
done

host_arch=$(uname -m)
case $host_arch in
aarch64 | arm64) pkg_arch=aarch64 deb_arch=arm64 ;;
x86_64) pkg_arch=x86_64 deb_arch=amd64 ;;
*) pkg_arch=$host_arch deb_arch=$host_arch ;;
esac

check_deps() {
    local missing=0 t
    for t in git meson ninja python3 pkg-config bison flex glslangValidator; do
        command -v "$t" >/dev/null 2>&1 || {
            printf 'missing: %s\n' "$t" >&2
            missing=1
        }
    done
    python3 -c 'import mako, yaml' 2>/dev/null || {
        printf 'missing: python modules mako and yaml (python-mako / python-yaml)\n' >&2
        missing=1
    }
    pkg-config --exists SPIRV-Tools 2>/dev/null || {
        printf 'missing: SPIRV-Tools (Debian: spirv-tools, Arch: spirv-tools)\n' >&2
        missing=1
    }
    pkg-config --exists wayland-egl-backend 2>/dev/null || {
        printf 'missing: wayland-egl-backend (Debian: libwayland-egl-backend-dev; Arch: ships in the mesa package)\n' >&2
        missing=1
    }
    pkg-config --exists x11-xcb 2>/dev/null || {
        printf 'missing: x11-xcb (Debian: libx11-xcb-dev; Arch: libx11; Fedora: libX11-devel)\n' >&2
        missing=1
    }
    [[ -e /dev/mali0 ]] || log 'warning: /dev/mali0 absent; the build itself still works'
    [[ $missing == 0 ]] || die 'install the missing build dependencies first'
    log "tools ok (libdir=$libdir, arch=$pkg_arch, jobs=$JOBS)"
}

# git_retry — run a git transfer a few times before giving up. The
# device reaches the network through the phone VPN tunnel, which cuts
# long pack streams mid-transfer; a single attempt is not reliable.
git_retry() {
    local n
    for n in 1 2 3; do
        if "$@"; then
            return 0
        fi
        log "git attempt $n/3 failed; retrying in 5s: $*"
        sleep 5
    done
    return 1
}

# clone_src — clone $REPO into $SRC, retrying through the flaky VPN
# tunnel. A failed clone leaves a partial directory behind, so each
# attempt starts from a clean $SRC.
clone_src() {
    local n
    for n in 1 2 3; do
        rm -rf -- "$SRC"
        if git clone --depth 1 "$@" "$REPO" "$SRC"; then
            return 0
        fi
        log "clone attempt $n/3 failed; retrying in 5s"
        sleep 5
    done
    return 1
}

fetch_source() {
    if [[ ! -d $SRC/.git ]]; then
        if [[ $REF =~ ^[0-9a-f]{40}$ ]]; then
            # --branch cannot name a bare commit: clone shallow, then
            # fetch and check out the pinned commit.
            log "cloning $REPO into $SRC (pinned commit $REF)"
            clone_src ||
                die 'clone failed; check --repo/--ref'
            git_retry git -C "$SRC" fetch --depth 1 origin "$REF" ||
                die 'fetch of the pinned commit failed'
            git -C "$SRC" checkout -q FETCH_HEAD ||
                die 'checkout of the pinned commit failed'
        else
            log "cloning $REPO ($REF) into $SRC"
            clone_src --branch "$REF" ||
                die 'clone failed; check --repo/--ref'
        fi
    else
        local current
        current=$(git -C "$SRC" remote get-url origin 2>/dev/null || true)
        if [[ $current != "$REPO" ]]; then
            log "switching origin: $current -> $REPO"
            git -C "$SRC" remote set-url origin "$REPO"
        fi
        log "updating $SRC to $REF"
        git_retry git -C "$SRC" fetch --depth 1 origin "$REF" || die 'fetch failed'
        restore_patched_files
        git -C "$SRC" checkout -q FETCH_HEAD || die 'checkout failed'
    fi
    [[ -f $SRC/meson.build ]] || die "not a Mesa tree: $SRC"
}

# restore_patched_files — discard local changes to files the anland
# patches touch, so checkout of a new pinned commit is not blocked by
# a previously applied patch. Only patch-touched paths are restored;
# any other local change still blocks checkout as usual.
restore_patched_files() {
    local patch_dir=$HERE/patches
    [[ -d $patch_dir ]] || return 0
    local p f
    for p in "$patch_dir"/*.patch; do
        [[ -f $p ]] || continue
        while IFS= read -r f; do
            git -C "$SRC" checkout -q -- "$f" 2>/dev/null || true
        done < <(sed -n 's|^+++ b/||p' "$p")
    done
}

# apply_patches — apply the anland patches in $HERE/patches/ to $SRC.
# fetch_source() restores patch-touched files and checks out the
# pinned commit, so this runs after every fetch_source.
# It is idempotent: a patch that is already applied is skipped
# (detected with `git apply --check --reverse`).
apply_patches() {
    local patch_dir=$HERE/patches
    [[ -d $patch_dir ]] || return 0
    local p
    for p in "$patch_dir"/*.patch; do
        [[ -f $p ]] || continue
        if git -C "$SRC" apply --check --reverse "$p" >/dev/null 2>&1; then
            log "patch already applied, skipping: ${p##*/}"
            continue
        fi
        log "applying patch: ${p##*/}"
        git -C "$SRC" apply "$p" || die "failed to apply patch ${p##*/}"
    done
}

build_dir() {
    local tag=${REPO_NAME//\//-}
    printf '%s/build-%s\n' "$SRC" "$tag"
}

# LLVMSPIRVLib ships in spirv-llvm-translator, not in llvm itself.
llvm_spirv_available() {
    pkg-config --exists LLVMSPIRVLib 2>/dev/null && return 0
    local f
    for f in /usr/lib/cmake/LLVMSPIRVLib/LLVMSPIRVLibConfig.cmake \
        /usr/lib64/cmake/LLVMSPIRVLib/LLVMSPIRVLibConfig.cmake \
        /usr/lib/*/cmake/LLVMSPIRVLib/LLVMSPIRVLibConfig.cmake; do
        [[ -f $f ]] && return 0
    done
    return 1
}

# panfrost (Gallium) and panvk set with_driver_using_cl, which forces CLC, and
# CLC requires LLVM. Either provide LLVMSPIRVLib or let Mesa use a system
# mesa_clc (Arch's mesa package ships mesa_clc + vtn_bindgen2).
prepare_llvm() {
    local soft=${1:-0}
    if [[ $WITH_LLVM == auto ]]; then
        if llvm_spirv_available; then
            WITH_LLVM=1
        else
            WITH_LLVM=0
        fi
    fi
    if [[ $WITH_LLVM == 1 ]]; then
        if llvm_spirv_available; then
            log 'LLVM: enabled (LLVMSPIRVLib found)'
            return 0
        fi
        if [[ $soft == 1 ]]; then
            log 'warning: --with-llvm but LLVMSPIRVLib is missing'
            return 0
        fi
        die '--with-llvm needs LLVMSPIRVLib:
  Arch:   sudo pacman -S llvm clang spirv-llvm-translator
  Debian: sudo apt install llvm clang libllvmspirvlib-dev'
    fi
    if command -v mesa_clc >/dev/null 2>&1 && command -v vtn_bindgen2 >/dev/null 2>&1; then
        log 'LLVM: disabled, using the system mesa_clc'
        return 0
    fi
    if [[ $soft == 1 ]]; then
        log 'warning: no LLVMSPIRVLib and no system mesa_clc; a real build will stop here'
        return 0
    fi
    die 'panfrost/panvk require CLC, which needs LLVM.
  Arch:   sudo pacman -S llvm clang spirv-llvm-translator   (then rerun, or --with-llvm)
  Debian: sudo apt install llvm clang libllvmspirvlib-dev
  Alternative: install the distro mesa package for mesa_clc + vtn_bindgen2 and rerun with --no-llvm'
}

meson_args() {
    # `platforms` selects WSI platforms only (auto|x11|wayland|haiku|android|
    # windows|macos). EGL's surfaceless platform is always built and selected
    # through EGL_PLATFORM_SURFACELESS_MESA, so it must not be listed here.
    local platforms=wayland
    [[ $WITH_X11 == 1 ]] && platforms=x11,wayland
    printf '%s\n' \
        "-Dprefix=$PREFIX" \
        "-Dlibdir=$libdir" \
        "-Dplatforms=$platforms" \
        "-Dvulkan-drivers=panfrost" \
        "-Dpanfrost-kmds=kbase,panthor" \
        "-Dgallium-drivers=panfrost,zink" \
        "-Dopengl=true" \
        "-Dgles1=disabled" \
        "-Dgles2=enabled" \
        "-Degl=enabled" \
        "-Dglx=disabled" \
        "-Dbuildtype=debugoptimized" \
        "-Ddebug=false" \
        "-Doptimization=3" \
        "-Db_ndebug=true" \
        "-Dbuild-tests=false" \
        "-Dpanfrost-disassemble=true"
    if [[ $WITH_LLVM == 1 ]]; then
        printf '%s\n' "-Dllvm=enabled"
    else
        printf '%s\n' "-Dllvm=disabled" "-Dmesa-clc=system"
    fi
    if [[ ${#EXTRA_MESON[@]} -gt 0 ]]; then
        printf '%s\n' "${EXTRA_MESON[@]}"
    fi
}

do_build() {
    local bdir
    bdir=$(build_dir)
    mapfile -t args < <(meson_args)
    if [[ $DRY_RUN == 1 ]]; then
        printf 'meson setup %s \\\n' "$bdir"
        local a
        for a in "${args[@]}"; do
            printf '  %s \\\n' "$a"
        done
        printf '\nninja -C %s -j %s\n' "$bdir" "$JOBS"
        return 0
    fi
    if [[ -f $bdir/build.ninja ]]; then
        meson setup --reconfigure "$bdir" "$SRC" "${args[@]}" ||
            die 'meson reconfigure failed'
    else
        if [[ -d $bdir ]]; then
            log "removing stale build directory: $bdir"
            rm -rf -- "$bdir"
        fi
        meson setup "$bdir" "$SRC" "${args[@]}" || die 'meson setup failed'
    fi
    ninja -C "$bdir" -j "$JOBS" || die 'ninja build failed'
    log "build finished: $bdir"
}

mesa_version() {
    local v
    v=$(tr -d '[:space:]' <"$SRC/VERSION" 2>/dev/null || true)
    printf '%s' "${v:-26.3.0-devel}"
}

# Rename the PanVK driver and its ICD so a distro-installed mesa keeps its own
# libvulkan_panfrost.so / panfrost_icd.json. anland then selects ours by the
# panfrost_kbase_icd name (gpu-profile.sh looks for exactly that).
rename_kbase_artifacts() {
    local root=$1 so icd
    so=$root$PREFIX/$libdir/libvulkan_panfrost.so
    if [[ -f $so ]]; then
        mv -- "$so" "${so%/*}/libvulkan_panfrost_kbase.so"
    fi
    icd=$root$PREFIX/share/vulkan/icd.d/panfrost_icd.$pkg_arch.json
    [[ -f $icd ]] || icd=$root$PREFIX/share/vulkan/icd.d/panfrost_icd.json
    if [[ -f $icd ]]; then
        sed -i 's#libvulkan_panfrost\.so#libvulkan_panfrost_kbase.so#' "$icd"
        mv -- "$icd" "${icd%/*}/panfrost_kbase_icd.$pkg_arch.json"
        log "ICD: ${icd%/*}/panfrost_kbase_icd.$pkg_arch.json"
    else
        log 'warning: no panfrost ICD was installed'
    fi
}

mesa_revision() {
    git -C "$SRC" rev-parse HEAD 2>/dev/null || printf 'unknown'
}

# Record the exact upstream commit in the installed tree, so a bug
# report from a device can always name the driver build behind it.
stamp_revision() {
    local root=$1 dir
    dir=$root$PREFIX/share/anland
    mkdir -p "$dir"
    {
        printf 'repo = %s\n' "$REPO"
        printf 'commit = %s\n' "$(mesa_revision)"
        printf 'mesa = %s\n' "$(mesa_version)"
    } >"$dir/mesa-kbase-revision.txt"
}

stage_tree() {
    local stage=$1 bdir
    bdir=$(build_dir)
    DESTDIR=$stage meson install -C "$bdir" --no-rebuild ||
        die 'meson install into the staging tree failed'
    rename_kbase_artifacts "$stage"
    stamp_revision "$stage"
}

package_arch() {
    local stage out ver size
    stage=$(mktemp -d)
    out=$PWD
    ver=$(mesa_version)
    # Arch pkgver forbids hyphens (reserved as the pkgrel separator)
    # and Mesa's version carries one on -devel trees (26.3.0-devel).
    ver=${ver//-/_}
    stage_tree "$stage"
    size=$(du -sb --apparent-size "$stage" | cut -f1)
    # The fork is the system's OpenGL driver, so it must provide the
    # virtual opengl-driver too (Arch's stock mesa provides both mesa
    # and opengl-driver). Without it, installing a package that
    # depends on opengl-driver (e.g. anland-xwayland-kbase) makes
    # pacman offer stock mesa, which conflicts with this package.
    cat >"$stage/.PKGINFO" <<EOF
pkgname = mesa-panvk-kbase
pkgbase = mesa-panvk-kbase
pkgver = ${ver}-1
pkgdesc = Mesa PanVK kbase (MediaTek Mali) for Anland
url = $REPO
builddate = $(date +%s)
packager = anland
size = $size
arch = $pkg_arch
license = MIT
provides = mesa
provides = opengl-driver
conflict = mesa
depend = glibc
depend = libdrm
depend = zlib
depend = expat
depend = libxcb
depend = wayland
depend = vulkan-icd-loader
EOF
    local pkg=$out/mesa-panvk-kbase-${ver}-1-$pkg_arch.pkg.tar.zst
    tar --zstd -cf "$pkg" -C "$stage" .PKGINFO usr ||
        die 'tar failed (is zstd installed?)'
    rm -rf -- "$stage"
    log "package: $pkg"
    log "install with: sudo pacman -U $pkg"
}

package_deb() {
    local stage out ver
    stage=$(mktemp -d)
    out=$PWD
    ver=$(mesa_version)
    stage_tree "$stage"
    mkdir -p "$stage/DEBIAN"
    cat >"$stage/DEBIAN/control" <<EOF
Package: mesa-panvk-kbase
Version: $ver-1
Section: libs
Priority: optional
Architecture: $deb_arch
Maintainer: anland <build@localhost>
Depends: libc6, libdrm2, zlib1g, libexpat1, libxcb1, libwayland-client0
Description: Mesa PanVK kbase (MediaTek Mali) for Anland
 Mesa with the PanVK kbase backend for vendor mali_kbase (/dev/mali0),
 built for the Anland display protocol.
EOF
    local pkg=$out/mesa-panvk-kbase_${ver}-1_${deb_arch}.deb
    dpkg-deb --root-owner-group -Zxz --build "$stage" "$pkg" >/dev/null ||
        die 'dpkg-deb failed'
    rm -rf -- "$stage"
    log "package: $pkg"
    log "install with: sudo dpkg -i $pkg && sudo apt-mark hold mesa-panvk-kbase"
}

install_prefix() {
    local bdir
    bdir=$(build_dir)
    [[ $(id -u) == 0 ]] || die "--install needs root (meson install into $PREFIX)"
    meson install -C "$bdir" --no-rebuild || die 'meson install failed'
    rename_kbase_artifacts ""
    stamp_revision ""
    ldconfig 2>/dev/null || true
    log "installed into $PREFIX; ICD: $PREFIX/share/vulkan/icd.d/panfrost_kbase_icd.$pkg_arch.json"
}

case $MODE in
clean)
    bdir=$(build_dir)
    [[ -d $bdir ]] || {
        log 'nothing to clean'
        exit 0
    }
    log "removing $bdir"
    rm -rf -- "$bdir"
    exit 0
    ;;
check)
    check_deps
    if [[ -d $SRC/.git ]]; then
        log "source: $SRC ($(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo unknown))"
    else
        log "source: $SRC (not cloned; --build will clone $REPO#$REF)"
    fi
    log "packaging: arch=$(command -v tar >/dev/null && echo tar) deb=$(command -v dpkg-deb || echo absent)"
    exit 0
    ;;
esac

# --dry-run prints the exact Meson invocation without cloning a 1 GB tree and
# without requiring the build tools.
if [[ $DRY_RUN == 1 ]]; then
    prepare_llvm 1
    do_build
    exit 0
fi

check_deps
prepare_llvm 0
fetch_source
apply_patches

case $MODE in
build) do_build ;;
install)
    do_build
    install_prefix
    ;;
package)
    do_build
    if [[ $PKG_FORMAT == auto ]]; then
        if command -v pacman >/dev/null 2>&1; then
            PKG_FORMAT=arch
        elif command -v dpkg-deb >/dev/null 2>&1; then
            PKG_FORMAT=deb
        else
            die 'no pacman or dpkg-deb; use --install'
        fi
        log "auto-detected package format: $PKG_FORMAT"
    fi
    case $PKG_FORMAT in
    arch) package_arch ;;
    deb) package_deb ;;
    esac
    ;;
esac
