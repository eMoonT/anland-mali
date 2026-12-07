#!/usr/bin/env bash
# Running this script IS the opt-in: never run it from build/package scripts.
set -euo pipefail
# The container's systemd runs with a near-empty PATH, so coreutils the
# script relies on (dirname, id, sed) are not found under a unit while
# they work fine in a login shell. Normalise PATH before anything else.
if [[ ":$PATH:" != *":/usr/bin:"* ]]; then
    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
fi
SOCK="${ANLAND_SOCKET:-/run/display.sock}"
[[ -S "$SOCK" ]] || { echo "Missing display socket: $SOCK" >&2; exit 1; }
for process in niri niri-anland kwin_wayland Hyprland gnome-shell plasmashell startplasma-wayland; do
    if pgrep -u "$(id -u)" -f "(^|/)${process}([[:space:]]|$)" >/dev/null; then
        echo "Existing $process session; refusing to launch another." >&2
        exit 1
    fi
done
BIN="${NIRI_ANLAND_BIN:-/usr/bin/niri-anland}"
[[ -x "$BIN" ]] || { echo "Missing compositor: $BIN" >&2; exit 1; }
command -v xwayland-satellite >/dev/null 2>&1 || {
    echo 'Missing xwayland-satellite; install the xwayland-satellite package for X11 integration.' >&2
    exit 1
}
# Prefer the xwayland-kbase launcher when it is installed: satellite
# resolves Xwayland through PATH, and neither a systemd unit nor a
# non-login shell sees the /etc/profile.d PATH prepend, so do it here
# where every launch path converges.
if [[ -x /usr/lib/anland/xwayland-kbase/bin/Xwayland ]]; then
    case \":$PATH:\" in
        *:/usr/lib/anland/xwayland-kbase/bin:*) ;;
        *) export PATH=\"/usr/lib/anland/xwayland-kbase/bin:$PATH\" ;;
    esac
fi
# Select the Anland backend explicitly; do not rely on a login-shell variable.
# An inherited DISPLAY/WAYLAND_DISPLAY makes niri treat itself as nested and
# take the winit backend, which then fails to open the X11 display.
unset DISPLAY WAYLAND_DISPLAY WAYLAND_SOCKET
export ANLAND=1
export ANLAND_PRESENT_BACKEND=legacy
export ANLAND_SOCKET="$SOCK"
# GPU stack: Adreno (kgsl) or Mali (kbase/panthor), detected at runtime.
_gpu_lib=
for _cand in "${ANLAND_GPU_LIB:-}" \
    "$(dirname -- "$0")/gpu-profile.sh" \
    "$(dirname -- "$0")/../common/startup/gpu-profile.sh" \
    "$(dirname -- "$0")/../../common/startup/gpu-profile.sh" \
    "$(dirname -- "$0")/../../../common/startup/gpu-profile.sh" \
    /usr/lib/anland/gpu-profile.sh; do
    if [[ -n $_cand && -r $_cand ]]; then _gpu_lib=$_cand; break; fi
done
if [[ -n $_gpu_lib ]]; then
    . "$_gpu_lib"
    anland_gpu_apply >/dev/null
else
    if [[ -e /dev/mali0 && ! -e /dev/kgsl-3d0 ]]; then
        echo 'anland-gpu: /dev/mali0 present but gpu-profile.sh is missing; refusing to fall back to Adreno defaults. Set ANLAND_GPU_LIB or install it to /usr/lib/anland.' >&2
        exit 1
    fi
    echo 'anland-gpu: gpu-profile.sh not found; assuming Adreno/kgsl' >&2
    export MESA_LOADER_DRIVER_OVERRIDE=kgsl GALLIUM_DRIVER=freedreno FD_FORCE_KGSL=1
fi
export MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE="${MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE:-1}"
export FD_DEV_FEATURES="${FD_DEV_FEATURES:-enable_tp_ubwc_flag_hint=1}"
export ANLAND_SKIP_IMPLICIT_SYNC_WAIT="${ANLAND_SKIP_IMPLICIT_SYNC_WAIT:-1}"
export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-wayland}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [[ ! -d "$XDG_RUNTIME_DIR" ]]; then
    # No logind in the container: /run/user/<uid> is never created. Try to make
    # it, then fall back to a private directory under HOME if /run is read-only.
    mkdir -p "$XDG_RUNTIME_DIR" 2>/dev/null && chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null
fi
if [[ ! -d "$XDG_RUNTIME_DIR" || ! -O "$XDG_RUNTIME_DIR" || ! -w "$XDG_RUNTIME_DIR" ]]; then
    _anland_runtime_fallback=$HOME/.anland/runtime
    if mkdir -p "$_anland_runtime_fallback" 2>/dev/null &&
        chmod 700 "$_anland_runtime_fallback" 2>/dev/null; then
        export XDG_RUNTIME_DIR=$_anland_runtime_fallback
    fi
    unset _anland_runtime_fallback
fi
[[ -d "$XDG_RUNTIME_DIR" && -O "$XDG_RUNTIME_DIR" && -w "$XDG_RUNTIME_DIR" ]] || {
    echo "Invalid runtime directory: $XDG_RUNTIME_DIR" >&2; exit 1; }
# No --session: do not change global D-Bus/systemd environment during opt-in tests.
exec "$BIN" "$@"
