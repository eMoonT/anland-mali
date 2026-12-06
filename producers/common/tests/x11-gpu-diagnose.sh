#!/usr/bin/env bash
# shellcheck disable=SC2009
#
# x11-gpu-diagnose.sh — report why X11 applications cannot use the GPU on
# this device, and which of the known workarounds apply.
#
# Run inside the same chroot/container as the compositor:
#   producers/common/tests/x11-gpu-diagnose.sh
#
# It only reads files and queries X/Wayland state; nothing is installed or
# modified. See doc/X11-DRI3.md for the full analysis.
set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

say() { printf '\n== %s ==\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

say 'environment'
for v in ANLAND_GPU_PROFILE DISPLAY WAYLAND_DISPLAY XDG_SESSION_TYPE \
    MESA_LOADER_DRIVER_OVERRIDE GALLIUM_DRIVER LIBGL_ALWAYS_SOFTWARE \
    VK_DRIVER_FILES PANVK_KBASE_DRI3 PANVK_KBASE_DEVICE ANLAND_X11_DRI3 \
    XWAYLAND_GBM_DEVICE WLR_RENDERER_ALLOW_SOFTWARE; do
    printf '%-32s %s\n' "$v" "${!v:-<unset>}"
done

say 'X11 server processes'
ps -eo pid,comm,args 2>/dev/null | grep -E 'Xwayland|xwayland-satellite|Xorg|Xvfb' | grep -v grep || echo 'none'

say 'DRI3 extension (needs a running DISPLAY)'
if [[ -n ${DISPLAY:-} ]] && have xdpyinfo; then
    xdpyinfo -display "$DISPLAY" 2>/dev/null | grep -iE 'DRI3|Present|GLX|number of extensions' || echo 'query failed'
else
    echo 'DISPLAY unset or xdpyinfo missing; start an X11 session and rerun'
fi

say 'GLX renderer (needs a running DISPLAY)'
if [[ -n ${DISPLAY:-} ]] && have glxinfo; then
    glxinfo -B 2>/dev/null | grep -iE 'renderer|direct rendering|OpenGL version' || echo 'query failed'
else
    echo 'DISPLAY unset or glxinfo missing'
fi

say 'GPU device nodes'
for n in /dev/mali0 /dev/kgsl-3d0 /dev/dri/renderD128 /dev/dma_heap/system; do
    [[ -e $n ]] && ls -l "$n" || printf '%s missing\n' "$n"
done

say 'DRM render nodes present'
found=0
for n in /dev/dri/renderD*; do
    [[ -e $n ]] || continue
    ls -l "$n"
    found=1
done
[[ $found == 1 ]] || echo 'no /dev/dri/renderD* — Xwayland GBM/glamor cannot initialise'

say 'X11 DRI3 backend'
_kbase_bin=${ANLAND_X11_KBASE_BIN:-/usr/lib/anland/xwayland-kbase/bin/Xwayland}
if [[ -x $_kbase_bin ]]; then
    printf 'xwayland-kbase launcher: %s\n' "$_kbase_bin"
    # satellite resolves Xwayland through PATH; a systemd unit or a non-login
    # shell never sees /etc/profile.d, so check what satellite will actually run.
    resolved=$(command -v Xwayland 2>/dev/null || true)
    if [[ -n $resolved && $resolved != "$_kbase_bin" ]]; then
        printf 'PATH resolves Xwayland to: %s  (launcher NOT selected)\n' "$resolved"
    elif [[ -n $resolved ]]; then
        printf 'PATH resolves Xwayland to: %s  (launcher selected)\n' "$resolved"
    else
        printf 'Xwayland not in PATH; satellite will not find it\n'
    fi
else
    printf 'xwayland-kbase launcher: absent (%s)\n' "$_kbase_bin"
fi

say 'Wayland apps — the GPU path that never depends on X11'

cat <<'EOF'
  SDL2          SDL_VIDEODRIVER=wayland
  GTK3/4        GDK_BACKEND=wayland
  Qt5           QT_QPA_PLATFORM=wayland
  Qt6           QT_QPA_PLATFORM=wayland
  EGL apps      EGL_PLATFORM=wayland
  Godot         --display-driver wayland / --rendering-driver vulkan
  Blender       use a Wayland-enabled build (Flatpak), not the Debian X11 build
EOF
if [[ -r $HERE/../startup/x11-wayland-env.sh ]]; then
    echo
    echo 'Helper available: source producers/common/startup/x11-wayland-env.sh'
    echo 'to export the above for GUI applications launched from this shell.'
fi

say 'verdict'
_kbase_bin=${ANLAND_X11_KBASE_BIN:-/usr/lib/anland/xwayland-kbase/bin/Xwayland}
if [[ ${ANLAND_GPU_PROFILE:-} == mali-kbase ]]; then
    echo '  mali-kbase profile: no DRM render node, so upstream Xwayland glamor'
    echo '  cannot come up (no kbase GBM backend).'
    if [[ -x $_kbase_bin ]]; then
        echo
        echo '  The xwayland-kbase passthrough build is installed: it registers a'
        echo '  DRI3 backend that wraps the client dma-buf directly, so X11 GL and'
        echo '  Vulkan apps render on the GPU without a DRM node.'
        echo '  Check "X11 DRI3 backend" above that satellite runs the launcher.'
    else
        echo
        echo '  Install the xwayland-kbase package to get GPU presentation for X11'
        echo '  apps; without it they fall back to software rendering. Native'
        echo '  Wayland backends work either way.'
    fi
elif [[ ${ANLAND_GPU_PROFILE:-} == adreno-kgsl ]]; then
    cat <<'EOF'
  adreno-kgsl profile: a render node should exist; Xwayland DRI3 can work.
  If DRI3 is still missing, check /dev/dri/renderD128 and
  XWAYLAND_GBM_DEVICE.
EOF
else
    echo '  GPU profile not applied; source gpu-profile.sh and anland_gpu_apply first.'
fi
