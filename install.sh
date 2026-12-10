#!/usr/bin/env bash
#
# install.sh — one-click installer for the anland Dimensity / Mali stack.
#
# It detects the distribution, lets you pick a compositor from
# producers/<compositor>/<Distro>_v5, installs the build dependencies,
# builds and installs mesa-kbase, xwayland-kbase and the compositor,
# then does the system setup the pieces need afterwards:
#
#   * adds your user to the group that owns /dev/mali0 (PanVK cannot
#     open the GPU node without it),
#   * writes the kbase environment (PANVK_KBASE_DEVICE +
#     PAN_KMOD_RESTRICT_TO_BACKENDS and friends) to
#     /etc/profile.d/anland-kbase.sh and prints it,
#   * installs the EGL boot fix (anland-fork-egl.service), which
#     re-points the EGL/GLESv2 soname symlinks at the fork libraries
#     on every boot — ldconfig flips them back to libglvnd otherwise,
#     and clients then get a black window,
#   * optionally installs the extras: the niri systemd unit (with
#     SupplementaryGroups pre-filled from /dev/mali0) and the Chromium
#     PanVK flags snippet.
#
# Every step is announced as [n/m] with its own log file under
# ~/.cache/anland-install/logs/; build output streams to the terminal
# so compiler progress stays visible.
#
# Usage:
#   ./install.sh                     interactive (menus + confirmations)
#   ./install.sh --yes               non-interactive, accept the defaults
#   ./install.sh --compositor niri --xwayland download --extras
#   ./install.sh --skip compositor   skip a component (mesa, xwayland,
#                                    compositor, system, extras)
#   ./install.sh --dry-run           print the plan, change nothing
#
# Environment:
#   JOBS   parallel build jobs (default 4; the device is memory-tight)
#
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
LOGDIR=${ANLAND_INSTALL_LOGDIR:-$HOME/.cache/anland-install/logs}
JOBS=${JOBS:-4}
ASSUME_YES=0
DRY_RUN=0
COMPOSITOR=
XWAYLAND_MODE=download
WITH_EXTRAS=
SKIP_LIST=

log() { printf 'anland-install: %s\n' "$*"; }
die() { printf 'anland-install: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case $1 in
        --yes) ASSUME_YES=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --compositor) COMPOSITOR=${2:?--compositor needs a name}; shift ;;
        --xwayland) XWAYLAND_MODE=${2:?--xwayland needs download or build}; shift ;;
        --extras) WITH_EXTRAS=1 ;;
        --no-extras) WITH_EXTRAS=0 ;;
        --skip) SKIP_LIST=${2:?--skip needs a comma list}; shift ;;
        *) die "unknown option: $1 (see the header of this script)" ;;
    esac
    shift
done

[[ $XWAYLAND_MODE == download || $XWAYLAND_MODE == build ]] ||
    die "--xwayland must be 'download' or 'build'"
[[ $(id -u) != 0 ]] ||
    die 'run as your normal user, not root; the script uses sudo where needed'
command -v sudo >/dev/null 2>&1 || die 'sudo not found'

skipped() {
    case ,$SKIP_LIST, in
        *,"$1",*) return 0 ;;
        *) return 1 ;;
    esac
}

confirm() {
    # confirm "question" — true when --yes or the user answers y/yes/empty.
    [[ $ASSUME_YES == 1 ]] && return 0
    local reply
    printf '%s [Y/n] ' "$1"
    read -r reply || reply=
    case $reply in
        '' | y | Y | yes | YES) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------- distro

DISTRO_ID=
DISTRO_VARIANT=
PKG=

detect_distro() {
    [[ -r /etc/os-release ]] || die 'cannot read /etc/os-release'
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO_ID=${ID:-}
    case $DISTRO_ID in
        arch | archarm)
            DISTRO_VARIANT=Arch_v5
            PKG=pacman
            ;;
        debian)
            DISTRO_VARIANT="Debian${VERSION_ID%%.*}_v5"
            PKG=apt
            ;;
        ubuntu)
            DISTRO_VARIANT="Ubuntu${VERSION_ID//./}_v5"
            PKG=apt
            ;;
        fedora)
            DISTRO_VARIANT="Fedora${VERSION_ID%%.*}_v5"
            PKG=dnf
            ;;
        *) die "unsupported distribution: ${PRETTY_NAME:-$DISTRO_ID}" ;;
    esac
    log "distribution: ${PRETTY_NAME:-$DISTRO_ID} -> producers variant $DISTRO_VARIANT (package manager: $PKG)"
}

pkg_install() {
    # pkg_install pkg... — install packages with the distro manager.
    [[ $# -gt 0 ]] || return 0
    log "installing packages: $*"
    local -a cmd
    case $PKG in
        apt) cmd=(sudo apt-get install -y "$@") ;;
        pacman) cmd=(sudo pacman -S --needed --noconfirm "$@") ;;
        dnf) cmd=(sudo dnf install -y "$@") ;;
    esac
    if [[ $DRY_RUN == 1 ]]; then
        printf '+ %s\n' "${cmd[*]}"
        return 0
    fi
    "${cmd[@]}"
}

pkg_refresh() {
    [[ $DRY_RUN == 1 ]] && return 0
    case $PKG in
        apt) sudo apt-get update ;;
        pacman) sudo pacman -Sy --noconfirm || log 'warning: pacman -Sy failed; continuing with the existing sync databases' ;;
        dnf) : ;;
    esac
}

# ------------------------------------------------------------ components

list_compositors() {
    local d name
    for d in "$ROOT"/producers/*/; do
        name=$(basename "$d")
        case $name in
            common | mesa-kbase | xwayland-kbase) continue ;;
        esac
        [[ -f $d$DISTRO_VARIANT/build.sh ]] && printf '%s\n' "$name"
    done
}

choose_compositor() {
    local -a options=()
    local c
    while IFS= read -r c; do
        options+=("$c")
    done < <(list_compositors)
    [[ ${#options[@]} -gt 0 ]] ||
        die "no compositor under producers/ ships a $DISTRO_VARIANT variant"
    if [[ -n $COMPOSITOR ]]; then
        local known=0 o
        for o in "${options[@]}"; do
            [[ $o == "$COMPOSITOR" ]] && known=1
        done
        [[ $known == 1 ]] ||
            die "compositor '$COMPOSITOR' has no $DISTRO_VARIANT variant (available: ${options[*]})"
        return 0
    fi
    if [[ $ASSUME_YES == 1 || ! -t 0 ]]; then
        COMPOSITOR=niri
        local o
        for o in "${options[@]}"; do
            [[ $o == niri ]] && return 0
        done
        COMPOSITOR=${options[0]}
        return 0
    fi
    printf 'Choose a compositor for %s:\n' "$DISTRO_VARIANT" >&2
    local i
    for i in "${!options[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${options[$i]}" >&2
    done
    local choice
    printf 'Number [1]: '
    read -r choice || choice=
    case $choice in
        '' ) choice=1 ;;
    esac
    if ! [[ $choice =~ ^[0-9]+$ ]] || ((choice < 1 || choice > ${#options[@]})); then
        die "invalid choice: $choice"
    fi
    COMPOSITOR=${options[$((choice - 1))]}
}

mesa_deps() {
    case $PKG in
        apt)
            local -a pkgs=(meson ninja-build pkg-config git python3-mako
                python3-yaml llvm-dev libclang-dev libwayland-dev
                libwayland-egl-backend-dev wayland-protocols libdrm-dev libxkbcommon-dev
                libxcb1-dev libxcb-dri3-dev libxcb-present-dev
                libxcb-xfixes0-dev libxcb-shm0-dev libxcb-sync-dev
                libx11-dev libx11-xcb-dev libxext-dev libxfixes-dev libxshmfence-dev
                libxrandr-dev libexpat1-dev zlib1g-dev libzstd-dev
                libelf-dev spirv-tools bison flex)
            # SPIRV-Tools.pc comes from the spirv-tools package; meson
            # requires it and apt-get build-dep mesa does not guarantee it.
            # The SPIR-V translator dev package is versioned on Debian
            # (libllvmspirvlib-19-dev on 13); pick the newest offered.
            local spirv
            spirv=$(apt-cache search --names-only '^libllvmspirvlib-[0-9]+-dev$' 2>/dev/null | sort -V | tail -n 1 | cut -d' ' -f1)
            if [[ -n $spirv ]]; then
                pkgs+=("$spirv")
            else
                log 'warning: no libllvmspirvlib-*-dev found; mesa --check will say if that matters'
            fi
            pkg_install "${pkgs[@]}"
            if [[ $DRY_RUN == 0 ]]; then
                sudo apt-get build-dep -y mesa ||
                    log 'warning: apt-get build-dep mesa failed (deb-src missing?); continuing with the explicit list'
            fi
            ;;
        pacman)
            pkg_install meson ninja pkgconf git python-mako python-yaml \
                llvm clang spirv-llvm-translator wayland wayland-protocols \
                libdrm libxkbcommon libxcb libx11 libxext libxfixes \
                libxshmfence libxrandr expat zlib zstd libelf bison flex
            ;;
        dnf)
            pkg_install meson ninja pkgconf git python3-mako python3-pyyaml \
                llvm-devel clang-devel wayland-devel libdrm-devel \
                libxkbcommon-devel libX11-devel bison flex
            ;;
    esac
}

xwayland_deps() {
    case $PKG in
        apt)
            # libgl-dev provides GL/gl.h for the xserver glx module;
            # the fork does not install it (it is not built as a glvnd
            # vendor). Normally already present via apt-get build-dep
            # mesa in the mesa step; listed here so the xwayland build
            # does not fail when build-dep was skipped or failed
            # (2026-12-10: "GL/gl.h: No such file or directory").
            pkg_install build-essential meson ninja-build pkg-config \
                libdrm-dev libxkbfile-dev libxfont-dev libxcvt-dev \
                libxshmfence-dev libpixman-1-dev libwayland-dev \
                x11proto-dev mesa-common-dev libgl-dev
            ;;
        pacman)
            # Do not list bare 'mesa' while the fork is installed:
            # pacman -S mesa installs the real mesa package (an
            # explicit request ignores provides) and its conflict
            # removes mesa-panvk-kbase — that is what happened on
            # 2026-12-08 (fork gone, libglvnd pulled in as a mesa
            # dependency). The fork already provides mesa's headers
            # and libraries. Only pull stock mesa when there is no
            # fork (mesa step skipped).
            local -a pkgs=(base-devel meson ninja pkgconf libdrm libxkbfile
                libxfont2 libxcvt libxshmfence pixman wayland xorgproto)
            pacman -Q mesa-panvk-kbase >/dev/null 2>&1 || pkgs+=(mesa)
            pkg_install "${pkgs[@]}"
            # GL/gl.h for the xserver glx module comes from libglvnd:
            # the fork is not built as a glvnd vendor and does not
            # install it — 2026-12-10 the xserver build failed with
            # "GL/gl.h: No such file or directory". When the fork is
            # installed, its EGL/GLES/GL files conflict with
            # libglvnd's; let libglvnd take them over with the same
            # --overwrite set as producers/xwayland-kbase/build.sh
            # pacman_install_local, and ensure_fork_egl() (run at the
            # end of main) re-points the soname symlinks at the fork
            # afterwards.
            if pacman -Q mesa-panvk-kbase >/dev/null 2>&1; then
                local -a glvnd_cmd=(sudo pacman -S --needed --noconfirm
                    --overwrite '/usr/include/EGL/*'
                    --overwrite '/usr/include/GL/*'
                    --overwrite '/usr/include/GLES2/*'
                    --overwrite '/usr/include/GLES3/*'
                    --overwrite '/usr/include/KHR/khrplatform.h'
                    --overwrite '/usr/lib/libEGL.so*'
                    --overwrite '/usr/lib/libGLESv2.so*'
                    --overwrite '/usr/lib/pkgconfig/egl.pc'
                    --overwrite '/usr/lib/pkgconfig/glesv2.pc'
                    libglvnd)
                if [[ $DRY_RUN == 1 ]]; then
                    printf '+ %s\n' "${glvnd_cmd[*]}"
                else
                    "${glvnd_cmd[@]}"
                fi
            else
                pkg_install libglvnd
            fi
            ;;
        dnf)
            pkg_install meson ninja pkgconf libdrm-devel libxkbfile-devel \
                libXfont2-devel libxcvt-devel libxshmfence-devel \
                pixman-devel wayland-devel xorg-x11-proto-devel
            ;;
    esac
}

# ---------------------------------------------------------------- steps

STEP_NO=0
STEP_TOTAL=0
STEP_T0=0

step_begin() {
    STEP_NO=$((STEP_NO + 1))
    STEP_T0=$SECONDS
    printf '\n==> [%d/%d] %s\n' "$STEP_NO" "$STEP_TOTAL" "$1"
}

step_end() {
    printf '==> [%d/%d] done in %ds\n' "$STEP_NO" "$STEP_TOTAL" "$((SECONDS - STEP_T0))"
}

run_logged() {
    # run_logged <logname> <cmd...> — stream output and keep a log file.
    local name=$1
    shift
    mkdir -p "$LOGDIR"
    local logfile=$LOGDIR/$name.log
    printf '+ %s (log: %s)\n' "$*" "$logfile"
    if [[ $DRY_RUN == 1 ]]; then
        return 0
    fi
    "$@" 2>&1 | tee -a "$logfile"
}

step_mesa() {
    step_begin 'mesa-kbase: dependencies'
    mesa_deps
    step_end
    if [[ $PKG == pacman ]]; then
        # Install through the pacman package, not meson install: the
        # package declares provides/conflicts on mesa, so pacman knows
        # the fork replaces the stock Mesa and other packages that
        # depend on 'mesa' (the compositor packages do) resolve.
        step_begin 'mesa-kbase: build + package + install (registers as the system Mesa)'
        if [[ $DRY_RUN == 1 ]]; then
            run_logged mesa env -C "$ROOT/producers/mesa-kbase" bash ./build.sh --package arch
        else
            run_logged mesa sudo env -C "$ROOT/producers/mesa-kbase" JOBS="$JOBS" bash ./build.sh --package arch
            local pkg f
            pkg=
            for f in "$ROOT"/producers/mesa-kbase/mesa-panvk-kbase-*-1-*.pkg.tar.zst; do
                if [[ -e $f && ( -z $pkg || $f -nt $pkg ) ]]; then
                    pkg=$f
                fi
            done
            [[ -n $pkg ]] || die 'mesa-kbase Arch package not found after --package'
            # A stock mesa package conflicts with ours, and pacman's
            # 'Remove mesa?' prompt defaults to No under --noconfirm,
            # which aborts the transaction. Remove it first with
            # dependency checks skipped: this package replaces it in
            # the same step, and the stock file list going away is
            # also the ICD cleanup the kbase stack wants.
            # pacman -Q would also match this package itself through
            # its provision, so test the literal package name; and a
            # cleanup step must never abort the install.
            if pacman -Qq | grep -qx mesa; then
                log 'removing the stock mesa package (replaced by mesa-panvk-kbase)'
                sudo pacman -Rdd --noconfirm mesa ||
                    log 'warning: stock mesa removal failed; continuing'
            fi
            pacman_install_local "$pkg" '/usr/*'
            # The unsigned package must actually be installed: a
            # signature failure here used to slip through and only
            # surface later as a missing ICD. Fail loudly at the step
            # that owns it instead of carrying on.
            pacman -Q mesa-panvk-kbase >/dev/null 2>&1 ||
                die 'mesa-kbase package did not install; check the pacman output above'
        fi
    else
        step_begin 'mesa-kbase: build + install (PanVK kbase Mesa into /usr)'
        run_logged mesa sudo env JOBS="$JOBS" bash "$ROOT/producers/mesa-kbase/build.sh" --install
    fi
    step_end
}

# pacman_install_local <pkg> [overwrite-glob] - install an unsigned
# local package through a throwaway config copy (LocalFileSigLevel),
# the same approach as producers/xwayland-kbase/build.sh. The optional
# overwrite glob lets the package take over files an earlier unmanaged
# (meson) install of the same software left in /usr.
pacman_install_local() {
    local pkg=$1 glob=${2:-} cfg rc=0
    cfg=$(mktemp)
    cp /etc/pacman.conf "$cfg"
    # Match the setting however it is written (commented, spaced, or
    # indented). The old pattern only matched a line starting with an
    # optional '#' directly followed by the name, so on a pacman.conf
    # that writes it as '# LocalFileSigLevel = ...' the replacement
    # silently did nothing, the appended second [options] section was
    # not honoured, and the unsigned package failed the signature
    # check while the installer carried on. If the setting is absent
    # entirely, insert it under the existing [options] header instead
    # of appending a duplicate section.
    sed -i 's/^[[:space:]#]*LocalFileSigLevel.*/LocalFileSigLevel = Optional/' "$cfg"
    grep -q '^LocalFileSigLevel = Optional' "$cfg" ||
        sed -i '/^\[options\]/a LocalFileSigLevel = Optional' "$cfg"
    local -a cmd=(sudo pacman --config "$cfg" -U --noconfirm)
    [[ -n $glob ]] && cmd+=(--overwrite "$glob")
    cmd+=("$pkg")
    "${cmd[@]}" || rc=$?
    rm -f "$cfg"
    return $rc
}

# install_xwayland_wrapper — expose the kbase Xwayland on the default
# PATH so xwayland-satellite finds it. Satellite spawns Xwayland with
# a plain PATH lookup (Command::new("Xwayland")), and niri spawns
# satellite through systemd, so satellite gets systemd's default PATH,
# not the PATH the compositor launchers prepend — the prepend in
# startup.sh / niri.sh cannot reach it. /usr/local/bin precedes
# /usr/bin in the default PATH, so a file there wins over the stock
# Xwayland without touching any package-owned file.
#
# This must be a wrapper script, not a symlink: the kbase launcher
# locates its own tree from dirname "$0", and through a symlink $0
# resolves to /usr/local/bin, so it would look for Xwayland.bin under
# /usr/local and fail. The wrapper execs the real launcher by its
# absolute path, so $0 is the real path.
install_xwayland_wrapper() {
    local launcher=/usr/lib/anland/xwayland-kbase/bin/Xwayland
    local wrapper=/usr/local/bin/Xwayland
    if [[ ! -x $launcher ]]; then
        log "xwayland-kbase launcher not found at $launcher; skipping the /usr/local/bin wrapper"
        return 0
    fi
    if [[ $DRY_RUN == 1 ]]; then
        printf '+ install Xwayland wrapper to %s (execs %s)\n' "$wrapper" "$launcher"
        return 0
    fi
    # Remove any previous file or symlink first: tee follows symlinks,
    # so writing over a stale symlink would corrupt the real launcher.
    sudo rm -f "$wrapper"
    printf '#!/bin/bash\nexec %s "$@"\n' "$launcher" |
        sudo tee "$wrapper" >/dev/null
    sudo chmod +x "$wrapper"
    log "Xwayland wrapper installed to $wrapper (satellite picks the kbase backend through it)"
}

step_xwayland() {
    if [[ $XWAYLAND_MODE == build ]]; then
        step_begin 'xwayland-kbase: dependencies'
        xwayland_deps
        step_end
        step_begin 'xwayland-kbase: build + install from source'
        run_logged xwayland sudo bash "$ROOT/producers/xwayland-kbase/build.sh" --install
    else
        step_begin 'xwayland-kbase: download the release package + install'
        run_logged xwayland sudo bash "$ROOT/producers/xwayland-kbase/build.sh" --download
    fi
    install_xwayland_wrapper
    step_end
}

step_compositor() {
    step_begin "$COMPOSITOR ($DISTRO_VARIANT): build + install (its build.sh installs its own dependencies)"
    local -a envs=(ANLAND_INSTALL=1 JOBS="$JOBS")
    # The niri Arch flow also builds its own patched Xwayland package;
    # when xwayland-kbase is being installed it is the newer backend,
    # so skip the duplicate build (the stock xorg-xwayland package
    # then satisfies the niri package's dependency and stays as a
    # PATH-shadowed fallback).
    if [[ $PKG == pacman && $COMPOSITOR == niri ]] && ! skipped xwayland; then
        envs+=(BUILD_XWAYLAND=0)
        log 'niri: BUILD_XWAYLAND=0 (xwayland-kbase provides the patched Xwayland)'
    fi
    run_logged compositor env "${envs[@]}" \
        bash "$ROOT/producers/$COMPOSITOR/$DISTRO_VARIANT/build.sh"
    step_end
}

GPU_GROUP=

step_system() {
    step_begin 'system setup: GPU group, environment file'
    if [[ -e /dev/mali0 ]]; then
        GPU_GROUP=$(stat -c %G /dev/mali0)
        if [[ $GPU_GROUP != root ]]; then
            if id -nG "$USER" | grep -qw "$GPU_GROUP"; then
                log "user $USER is already in group $GPU_GROUP"
            elif [[ $DRY_RUN == 1 ]]; then
                printf '+ usermod -aG %s %s\n' "$GPU_GROUP" "$USER"
            else
                sudo usermod -aG "$GPU_GROUP" "$USER"
                log "added $USER to group $GPU_GROUP — log out/in (or restart the container) before starting the compositor; group membership only applies to new sessions"
            fi
        fi
        # No software-Vulkan fallback is installed on purpose: on Arch
        # lvp only ships inside the stock mesa package, which must not
        # be installed over the fork (it would overwrite the fork's
        # EGL/Gallium and restore the distro ICDs), and Debian's
        # mesa-vulkan-drivers has the same ICD problem. The software
        # profile stays unavailable, as the README documents.
        if [[ ! -e /usr/share/vulkan/icd.d/lvp_icd.aarch64.json ]]; then
            log 'note: no lvp ICD present; the software Vulkan fallback stays unavailable (expected with the fork Mesa)'
        fi
        write_env_file
        install_fork_egl_bootfix
    else
        log 'warning: /dev/mali0 not present; skipping GPU group and kbase environment setup'
    fi
    step_end
}

write_env_file() {
    local file=/etc/profile.d/anland-kbase.sh
    log "environment file: $file"
    if [[ $DRY_RUN == 1 ]]; then
        printf '+ write %s\n' "$file"
        printf '+ source %s from ~/.bashrc\n' "$file"
        return 0
    fi
    local xwl_path=
    # shellcheck disable=SC2016 # the $PATH is literal text for the profile file
    [[ -d /usr/lib/anland/xwayland-kbase/bin ]] &&
        xwl_path='export PATH=/usr/lib/anland/xwayland-kbase/bin:$PATH'
    sudo tee "$file" >/dev/null <<EOF
# anland kbase GPU stack — written by install.sh.
# PANVK_KBASE_DEVICE alone makes instance creation fail: the fork's
# device selection requires PAN_KMOD_RESTRICT_TO_BACKENDS=kbase next
# to it (panvk_kbase_select_device), so the two always go together.
export PANVK_KBASE_DEVICE=/dev/mali0
export PAN_KMOD_RESTRICT_TO_BACKENDS=kbase
export PANVK_KBASE_DRI3=raw
export PANVK_KBASE_WSI_NATIVE=1
$xwl_path
EOF
    # /etc/profile.d is only read by login shells, and the container's
    # terminal starts non-login interactive shells, so the variables
    # never arrived there. Source the same file from ~/.bashrc so new
    # interactive shells get them too (idempotent; the profile file
    # stays the single source of truth).
    local marker='# anland-kbase: apply the GPU environment in non-login shells too'
    if ! grep -qxF "$marker" "$HOME/.bashrc" 2>/dev/null; then
        {
            printf '\n%s\n' "$marker"
            printf '%s\n' '[[ -r /etc/profile.d/anland-kbase.sh ]] && . /etc/profile.d/anland-kbase.sh'
        } >> "$HOME/.bashrc"
        log "sourced $file from ~/.bashrc (non-login shells)"
    fi
}

install_fork_egl_bootfix() {
    # Install the boot-time EGL soname re-pointing: the helper
    # /usr/local/bin/anland-fork-egl plus the oneshot unit
    # anland-fork-egl.service, enabled so it runs on every boot.
    # ensure_fork_egl() fixes the symlinks at install time, but
    # ldconfig (on boot, or an apt/dpkg trigger) flips them back to
    # libglvnd's higher-versioned libraries — whose EGL has no driver
    # to dispatch to, so clients get a black window (Debian 13:
    # glmark2-es2 ran at 701/722 FPS but showed nothing). The unit
    # re-points them before the compositor starts. It never runs
    # ldconfig and is a no-op when the fork files are absent (e.g. a
    # future glvnd-vendor build). Re-running install.sh just rewrites
    # the same two files and re-enables the unit.
    local helper=/usr/local/bin/anland-fork-egl
    local unit=/etc/systemd/system/anland-fork-egl.service
    if [[ $DRY_RUN == 1 ]]; then
        printf '+ install %s and %s, enable anland-fork-egl.service\n' "$helper" "$unit"
        return 0
    fi
    sudo tee "$helper" >/dev/null <<'HELPER_EOF'
#!/usr/bin/env bash
# anland-fork-egl — re-point the EGL/GLESv2 soname symlinks at the
# PanVK fork libraries. Installed by install.sh (step_system) and run
# on every boot by anland-fork-egl.service (as root, so no sudo here).
#
# The fork is not built as a glvnd vendor: it installs its own
# libEGL.so.1.0.0 / libGLESv2.so.2.0.0, while libglvnd ships
# higher-versioned libEGL.so.1.1.0 / libGLESv2.so.2.1.0. ldconfig
# (boot, or an apt/dpkg trigger) re-points the soname symlinks at
# libglvnd — whose EGL has no driver to dispatch to, so clients get
# a black window. Re-point the symlinks at the fork's libraries.
# Never run ldconfig here: it would flip them straight back. If the
# fork files are absent (e.g. a future glvnd-vendor build), this is
# a no-op. Same directory list and re-pointing logic as
# ensure_fork_egl() in install.sh.
set -euo pipefail
for dir in /usr/lib /usr/lib/aarch64-linux-gnu /usr/lib/x86_64-linux-gnu; do
    [[ -d $dir ]] || continue
    link=$dir/libEGL.so.1
    if [[ -e $dir/libEGL.so.1.0.0 ]]; then
        target=$(readlink -f "$link" 2>/dev/null || true)
        if [[ $target != "$dir/libEGL.so.1.0.0" ]]; then
            ln -sf libEGL.so.1.0.0 "$link"
            printf 'anland-fork-egl: re-pointed %s at the fork libEGL.so.1.0.0 (was: %s)\n' "$link" "${target:-missing}"
        fi
    fi
    link=$dir/libGLESv2.so.2
    if [[ -e $dir/libGLESv2.so.2.0.0 ]]; then
        target=$(readlink -f "$link" 2>/dev/null || true)
        if [[ $target != "$dir/libGLESv2.so.2.0.0" ]]; then
            ln -sf libGLESv2.so.2.0.0 "$link"
            printf 'anland-fork-egl: re-pointed %s at the fork libGLESv2.so.2.0.0 (was: %s)\n' "$link" "${target:-missing}"
        fi
    fi
done
HELPER_EOF
    sudo chmod +x "$helper"
    sudo tee "$unit" >/dev/null <<'UNIT_EOF'
[Unit]
Description=Re-point EGL/GLESv2 soname symlinks at the PanVK fork libraries
Documentation=https://github.com/eMoonT/anland-mali
# The fork is not a glvnd vendor: ldconfig (boot, or an apt/dpkg
# trigger) re-points libEGL.so.1 / libGLESv2.so.2 at libglvnd's
# higher-versioned libraries, whose EGL has no driver to dispatch to,
# so clients get a black window. Re-point them at the fork's 1.0.0 /
# 2.0.0 before the compositor starts. Never runs ldconfig.
After=local-fs.target
Before=anland-niri@.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/anland-fork-egl

[Install]
WantedBy=multi-user.target
UNIT_EOF
    sudo systemctl daemon-reload || log 'warning: systemctl daemon-reload failed (systemd not PID 1 in this container?)'
    sudo systemctl enable anland-fork-egl.service || log 'warning: systemctl enable anland-fork-egl.service failed (systemd not PID 1 in this container?)'
    log 'fork EGL boot fix installed: anland-fork-egl.service re-points the EGL/GLESv2 sonames at the fork libraries on every boot'
}

step_extras() {
    step_begin 'extras: niri systemd unit, Chromium flags'
    if [[ $COMPOSITOR == niri ]]; then
        install_niri_systemd
    fi
    install_chromium_flags
    step_end
}

install_niri_systemd() {
    local variant_dir=$ROOT/producers/niri/$DISTRO_VARIANT
    local unit_src=$ROOT/producers/niri/Arch_v5/anland-niri@.service
    [[ -f $variant_dir/startup.sh && -f $unit_src ]] || {
        log 'niri systemd extra not available for this variant; skipped'
        return 0
    }
    if [[ $DRY_RUN == 1 ]]; then
        printf '+ install anland-niri-start, gpu-profile.sh and the anland-niri@ unit\n'
        return 0
    fi
    sudo install -Dm755 "$variant_dir/startup.sh" /usr/local/bin/anland-niri-start
    sudo install -Dm644 "$ROOT/producers/common/startup/gpu-profile.sh" /usr/lib/anland/gpu-profile.sh
    sudo install -Dm644 "$unit_src" /etc/systemd/system/anland-niri@.service
    # The shipped unit leaves SupplementaryGroups commented out on
    # purpose; fill it in from the GPU node so the service can actually
    # open /dev/mali0 (systemd only applies the primary group otherwise).
    if [[ -n $GPU_GROUP && $GPU_GROUP != root ]]; then
        sudo sed -i "s/^#SupplementaryGroups=.*/SupplementaryGroups=$GPU_GROUP/" \
            /etc/systemd/system/anland-niri@.service
        log "unit SupplementaryGroups set to $GPU_GROUP"
    fi
    sudo systemctl daemon-reload || log 'warning: systemctl daemon-reload failed (systemd not PID 1 in this container?)'
    log "start it with: sudo systemctl enable --now anland-niri@$USER.service"
}

install_chromium_flags() {
    local src=$ROOT/producers/common/startup/chromium-panvk-flags
    [[ -f $src ]] || return 0
    if [[ $DRY_RUN == 1 ]]; then
        printf '+ install chromium-panvk-flags to /etc/chromium.d/99-anland-panvk-flags\n'
        return 0
    fi
    sudo install -Dm644 "$src" /etc/chromium.d/99-anland-panvk-flags
    log 'Chromium PanVK flags installed to /etc/chromium.d/99-anland-panvk-flags (Wayland + ANGLE Vulkan; a plain chromium launch picks them up)'
    if [[ -f $ROOT/producers/common/startup/chrome-wayland.sh ]]; then
        sudo install -Dm755 "$ROOT/producers/common/startup/chrome-wayland.sh" /usr/local/bin/chrome-wayland
        log 'chrome-wayland launcher installed to /usr/local/bin/chrome-wayland'
    fi
}

ensure_fork_mesa() {
    # On pacman, a later step can pull the stock mesa package back in
    # to satisfy a 'mesa' dependency (the compositor build does this
    # through makepkg -s), and installing stock mesa conflicts with
    # and removes the fork. If the fork is gone by now, remove the
    # stock package and reinstall the fork package the mesa step
    # already built, so the fork is the final state.
    [[ $DRY_RUN == 1 ]] && return 0
    [[ $PKG == pacman ]] || return 0
    skipped mesa && return 0
    pacman -Q mesa-panvk-kbase >/dev/null 2>&1 && return 0
    local pkg f
    pkg=
    for f in "$ROOT"/producers/mesa-kbase/mesa-panvk-kbase-*-1-*.pkg.tar.zst; do
        if [[ -e $f && ( -z $pkg || $f -nt $pkg ) ]]; then
            pkg=$f
        fi
    done
    if [[ -z $pkg ]]; then
        log 'warning: mesa-panvk-kbase is not installed and no package file was found to reinstall it'
        return 0
    fi
    log 'mesa-panvk-kbase is missing after the later steps; reinstalling the fork'
    if pacman -Qq | grep -qx mesa; then
        sudo pacman -Rdd --noconfirm mesa ||
            log 'warning: stock mesa removal failed; continuing'
    fi
    pacman_install_local "$pkg" '/usr/*'
    pacman -Q mesa-panvk-kbase >/dev/null 2>&1 ||
        die 'mesa-kbase package still did not install after reinstall'
}

ensure_fork_egl() {
    # The fork is not built as a glvnd vendor: it installs its own
    # libEGL.so.1.0.0 / libGLESv2.so.2.0.0 and points the soname
    # symlinks at them, with no libEGL_mesa.so.0 and no vendor dir.
    # Installing libglvnd (a later step can pull it in as a
    # dependency) ships higher-versioned libEGL.so.1.1.0 /
    # libGLESv2.so.2.1.0, and the ldconfig hook after the pacman
    # transaction re-points the soname symlinks at libglvnd — whose
    # EGL has no driver to dispatch to, so the compositor fails with
    # "error creating EGL display (surfaceless)". Re-point the
    # symlinks at the fork's libraries. Never run ldconfig here: it
    # would flip them straight back. If the fork files are absent
    # (e.g. a future glvnd-vendor build), this is a no-op. Runs
    # whenever the fork files exist, even when the mesa step was
    # skipped: a later step (xwayland, compositor) can install
    # libglvnd and flip the symlinks, and the fork may already be
    # installed from an earlier run — gating on the mesa step is
    # what left them flipped after a --skip mesa rerun.
    [[ $DRY_RUN == 1 ]] && return 0
    local dir link target
    for dir in /usr/lib /usr/lib/aarch64-linux-gnu /usr/lib/x86_64-linux-gnu; do
        [[ -d $dir ]] || continue
        link=$dir/libEGL.so.1
        if [[ -e $dir/libEGL.so.1.0.0 ]]; then
            target=$(readlink -f "$link" 2>/dev/null || true)
            if [[ $target != "$dir/libEGL.so.1.0.0" ]]; then
                sudo ln -sf libEGL.so.1.0.0 "$link"
                log "re-pointed $link at the fork libEGL.so.1.0.0 (was: ${target:-missing})"
            fi
        fi
        link=$dir/libGLESv2.so.2
        if [[ -e $dir/libGLESv2.so.2.0.0 ]]; then
            target=$(readlink -f "$link" 2>/dev/null || true)
            if [[ $target != "$dir/libGLESv2.so.2.0.0" ]]; then
                sudo ln -sf libGLESv2.so.2.0.0 "$link"
                log "re-pointed $link at the fork libGLESv2.so.2.0.0 (was: ${target:-missing})"
            fi
        fi
    done
}

verify_install() {
    # The installer must never report success while the core pieces
    # are missing. A first run can silently leave nothing installed
    # (the mesa source fetch through the phone VPN tunnel is flaky,
    # and the long build can be interrupted), and the missing ICD /
    # Xwayland only shows up later. Check the files the stack needs
    # and fail loudly here instead of printing a success summary.
    local -a missing=()
    # The fork may already be installed even when the mesa step is
    # skipped (rerun with --skip mesa). Check the ICD whenever the
    # mesa step ran or the fork is present, and always check the EGL
    # sonames when the fork files exist: a later step can install
    # libglvnd and flip them, and a flipped symlink must fail here
    # instead of at niri startup.
    local fork_present=0 f dir target
    for dir in /usr/lib /usr/lib/aarch64-linux-gnu /usr/lib/x86_64-linux-gnu; do
        [[ -e $dir/libvulkan_panfrost_kbase.so || -e $dir/libEGL.so.1.0.0 ]] && fork_present=1
    done
    if [[ $fork_present == 1 ]] || ! skipped mesa; then
        local icd_found=0
        for f in /usr/share/vulkan/icd.d/panfrost_kbase_icd.*.json; do
            [[ -e $f ]] && icd_found=1
        done
        [[ $icd_found == 1 ]] ||
            missing+=('mesa-kbase ICD (/usr/share/vulkan/icd.d/panfrost_kbase_icd.*.json)')
    fi
    for dir in /usr/lib /usr/lib/aarch64-linux-gnu /usr/lib/x86_64-linux-gnu; do
        [[ -d $dir ]] || continue
        if [[ -e $dir/libEGL.so.1.0.0 ]]; then
            target=$(readlink -f "$dir/libEGL.so.1" 2>/dev/null || true)
            [[ $target == "$dir/libEGL.so.1.0.0" ]] ||
                missing+=("EGL soname $dir/libEGL.so.1 does not point at the fork libEGL.so.1.0.0 (points at ${target:-nothing})")
        fi
        if [[ -e $dir/libGLESv2.so.2.0.0 ]]; then
            target=$(readlink -f "$dir/libGLESv2.so.2" 2>/dev/null || true)
            [[ $target == "$dir/libGLESv2.so.2.0.0" ]] ||
                missing+=("GLESv2 soname $dir/libGLESv2.so.2 does not point at the fork libGLESv2.so.2.0.0 (points at ${target:-nothing})")
        fi
    done
    if ! skipped xwayland; then
        [[ -x /usr/lib/anland/xwayland-kbase/bin/Xwayland ]] ||
            missing+=('xwayland-kbase launcher (/usr/lib/anland/xwayland-kbase/bin/Xwayland)')
        [[ -x /usr/local/bin/Xwayland ]] ||
            missing+=('Xwayland wrapper (/usr/local/bin/Xwayland)')
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        printf 'anland-install: ERROR: installation incomplete — missing:\n' >&2
        printf '  - %s\n' "${missing[@]}" >&2
        printf 'anland-install: check the step logs under %s and rerun install.sh\n' "$LOGDIR" >&2
        exit 1
    fi
    log 'verified: mesa-kbase ICD and xwayland-kbase launcher present'
}

print_summary() {
    printf '\n===== summary =====\n'
    printf 'distribution : %s (%s)\n' "${PRETTY_NAME:-$DISTRO_ID}" "$DISTRO_VARIANT"
    skipped mesa || printf 'mesa-kbase   : installed (ICD: /usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json)\n'
    skipped xwayland || printf 'xwayland     : installed (%s) under /usr/lib/anland/xwayland-kbase\n' "$XWAYLAND_MODE"
    skipped compositor || printf 'compositor   : %s (%s)\n' "$COMPOSITOR" "$DISTRO_VARIANT"
    printf 'logs         : %s\n' "$LOGDIR"
    if [[ -e /dev/mali0 ]]; then
        cat <<'EOF'

Environment for the GPU stack (in /etc/profile.d/anland-kbase.sh,
sourced by login shells and from ~/.bashrc for interactive shells;
in this shell, run: . /etc/profile.d/anland-kbase.sh):
  export PANVK_KBASE_DEVICE=/dev/mali0
  export PAN_KMOD_RESTRICT_TO_BACKENDS=kbase
  export PANVK_KBASE_DRI3=raw
  export PANVK_KBASE_WSI_NATIVE=1
  export PATH=/usr/lib/anland/xwayland-kbase/bin:$PATH

Verify with:
  vulkaninfo --summary | grep deviceName     # expect the Mali GPU
  xdpyinfo -display :0 | grep DRI3            # after the compositor starts
EOF
    fi
    if [[ -n $GPU_GROUP && $GPU_GROUP != root ]] &&
        ! id -nG "$USER" | grep -qw "$GPU_GROUP"; then
        printf '\nNOTE: you were added to group %s during this run; log out and back in before starting the compositor.\n' "$GPU_GROUP"
    fi
}

main() {
    detect_distro
    skipped compositor || choose_compositor

    STEP_TOTAL=0
    skipped mesa || STEP_TOTAL=$((STEP_TOTAL + 2))
    if ! skipped xwayland; then
        if [[ $XWAYLAND_MODE == build ]]; then
            STEP_TOTAL=$((STEP_TOTAL + 2))
        else
            STEP_TOTAL=$((STEP_TOTAL + 1))
        fi
    fi
    skipped compositor || STEP_TOTAL=$((STEP_TOTAL + 1))
    skipped system || STEP_TOTAL=$((STEP_TOTAL + 1))
    if [[ -z $WITH_EXTRAS ]]; then
        if [[ $ASSUME_YES == 1 || ! -t 0 ]]; then
            WITH_EXTRAS=0
        elif confirm 'Install the extras (niri systemd unit, Chromium flags)?'; then
            WITH_EXTRAS=1
        else
            WITH_EXTRAS=0
        fi
    fi
    [[ $WITH_EXTRAS == 1 ]] && ! skipped extras && STEP_TOTAL=$((STEP_TOTAL + 1))

    log "plan: distro=$DISTRO_VARIANT compositor=${COMPOSITOR:-none} xwayland=$XWAYLAND_MODE extras=$WITH_EXTRAS jobs=$JOBS"
    if [[ $DRY_RUN == 1 ]]; then
        log 'dry run: showing what would happen, changing nothing'
    elif ! confirm 'Proceed with the installation?'; then
        die 'aborted by user'
    fi

    pkg_refresh
    skipped mesa || step_mesa
    skipped xwayland || step_xwayland
    skipped compositor || step_compositor
    skipped system || step_system
    if [[ $WITH_EXTRAS == 1 ]] && ! skipped extras; then
        step_extras
    fi
    ensure_fork_mesa
    ensure_fork_egl
    verify_install
    print_summary
}

main "$@"
