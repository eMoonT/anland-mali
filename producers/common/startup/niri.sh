#!/usr/bin/env bash
# Running this script IS the opt-in launch; packaging never runs it or
# restarts a session.
set -uo pipefail
die() { printf 'niri-anland: %s\n' "$*" >&2; exit 1; }
BIN=${NIRI_ANLAND_BIN:-/usr/bin/niri-anland}
case ${1:-} in
    --help) printf '%s\n' 'niri-anland-start [Niri options]' 'niri-anland-start --check|--version'; exit 0 ;;
    --version) exec "$BIN" --version ;;
esac
[[ -x $BIN ]] || die "missing compositor: $BIN"
command -v xwayland-satellite >/dev/null || die 'missing xwayland-satellite'
# Prefer the xwayland-kbase launcher when it is installed: the session
# resolves Xwayland through PATH, and a plain install leaves the stock
# /usr/bin/Xwayland first. Do it here, where the launch converges,
# instead of replacing the distro-owned binary (a package upgrade
# would silently restore the stock one).
if [[ -x /usr/lib/anland/xwayland-kbase/bin/Xwayland ]]; then
    case ":$PATH:" in
        *:/usr/lib/anland/xwayland-kbase/bin:*) ;;
        *) export PATH="/usr/lib/anland/xwayland-kbase/bin:$PATH" ;;
    esac
fi
# An inherited DISPLAY/WAYLAND_DISPLAY makes niri treat itself as nested and
# take the winit backend, which then fails to open the X11 display.
unset DISPLAY WAYLAND_DISPLAY WAYLAND_SOCKET
export ANLAND=1 ANLAND_SOCKET=${ANLAND_SOCKET:-/run/display.sock}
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
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
if [[ ! -d $XDG_RUNTIME_DIR ]]; then
    # logind normally creates /run/user/<uid>; a container without logind
    # may lack it entirely, so create it on first launch.
    mkdir -p "$XDG_RUNTIME_DIR" 2>/dev/null && chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null
fi
if [[ ! -d $XDG_RUNTIME_DIR || ! -O $XDG_RUNTIME_DIR || ! -w $XDG_RUNTIME_DIR ]]; then
    # /run may be read-only or owned by another uid in the container, in
    # which case the directory cannot be created there at all: fall back
    # to a private directory under the user's home.
    _anland_runtime_fallback=$HOME/.anland/runtime
    if mkdir -p "$_anland_runtime_fallback" 2>/dev/null &&
        chmod 700 "$_anland_runtime_fallback" 2>/dev/null; then
        export XDG_RUNTIME_DIR=$_anland_runtime_fallback
    fi
    unset _anland_runtime_fallback
fi
[[ -d $XDG_RUNTIME_DIR && -O $XDG_RUNTIME_DIR && -w $XDG_RUNTIME_DIR ]] || die 'invalid runtime directory'
[[ -S $ANLAND_SOCKET ]] || die 'missing Anland socket'
if [[ ${1:-} == --check ]]; then
    linkage=$(env -u LD_LIBRARY_PATH ldd "$BIN") || die 'ldd failed'
    printf '%s\n' "$linkage"
    [[ $linkage != *'not found'* ]] || die 'runtime library missing'
    printf 'NIRI_ANLAND_PREFLIGHT_OK (not a handshake or graphical test)\n'; exit 0
fi
exec 9>"$XDG_RUNTIME_DIR/anland-producer-session.lock" || die 'cannot open session lock'
flock -n 9 || die 'another producer owns the session'
for name in niri niri-anland kwin_wayland Hyprland gnome-shell mango gamescope weston; do
    if pgrep -u "$(id -u)" -x "$name" >/dev/null; then die "existing $name session; not taking it over"; fi
done
# Driver overrides are opt-in, unlike the old Arch launcher's hardcoded KGSL defaults.
"$BIN" "$@" 9>&- &
child=$!
trap 'kill -TERM "$child" 2>/dev/null || true' INT TERM HUP
rc=0
while :; do
    wait "$child" && { rc=0; break; }
    rc=$?
    kill -0 "$child" 2>/dev/null || break
done
exit "$rc"
