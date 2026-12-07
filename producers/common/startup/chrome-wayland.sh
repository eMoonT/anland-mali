#!/usr/bin/env bash
#
# chrome-wayland.sh — run Chromium on the Wayland/PanVK path instead of X11.
#
# On mali-kbase there is no DRM render node, so Xwayland offers no DRI3 and
# Chromium launched against X11 prints "DRI3 not available" and composites in
# software. Chromium has a native Wayland backend, which never touches DRI3.
#
# The GL paths do not survive on this stack (verified 2026-12-06,
# Dimensity 9400+ / Mali-G925): against X11 the GPU process loses the
# PanVK device within seconds (zink DEVICE LOST); on Wayland the default
# ANGLE gl-egl backend cannot even acquire an EGL display from the fork
# EGL ("Failed to get system egl display"). What works is ANGLE's Vulkan
# backend: it creates a Vulkan device on PanVK directly and presents
# through the native Wayland WSI, bypassing EGL and Zink entirely.
#
# Usage:
#   chrome-wayland.sh [chromium options...]
#   CHROME_BIN=google-chrome-stable chrome-wayland.sh
set -euo pipefail

export WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-wayland-1}
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
sock="$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
if [[ ! -S $sock ]]; then
    printf 'chrome-wayland: no Wayland socket at %s; start the compositor first.\n' "$sock" >&2
    exit 1
fi

# Reuse the anland GPU profile so VK_DRIVER_FILES / VK_ICD_FILENAMES and
# PANVK_KBASE_DEVICE are set even when the caller's environment lacks them.
# Without the ICD variables Chromium's Dawn reports "vkCreateInstance:
# Found no drivers".
_gpu_lib=
for _cand in "${ANLAND_GPU_LIB:-}" \
    /usr/lib/anland/gpu-profile.sh \
    "$(dirname -- "$0")/gpu-profile.sh" \
    "$(dirname -- "$0")/../../common/startup/gpu-profile.sh"; do
    if [[ -n $_cand && -r $_cand ]]; then _gpu_lib=$_cand; break; fi
done
if [[ -n $_gpu_lib ]]; then
    # shellcheck source=/dev/null
    . "$_gpu_lib"
    anland_gpu_apply >/dev/null
fi
unset _gpu_lib _cand

# UI language: Chromium on Linux takes it from the GNU gettext LANGUAGE
# variable, not --lang (which it ignores here). Default to Chinese; a caller
# that wants another UI language can export LANGUAGE before running this.
export LANGUAGE=${LANGUAGE:-zh_CN}
export LANG=${LANG:-zh_CN.UTF-8}

# --ozone-platform=wayland selects the Wayland backend instead of X11.
# --use-angle=vulkan plus the Vulkan features switch ANGLE to its Vulkan
# backend on PanVK (see the header note); WaylandWindowDecorations enables
# server-side decorations and --enable-wayland-ime the Wayland
# input-method protocol. --ignore-gpu-blocklist is needed because the
# GPU-process crashes from the broken GL paths persist a "GPU blocked"
# verdict in the profile, which would keep WebGL disabled even here.
exec "${CHROME_BIN:-chromium}" \
    --ozone-platform=wayland \
    --use-gl=angle \
    --use-angle=vulkan \
    --enable-features=WaylandWindowDecorations,Vulkan,VulkanFromANGLE,DefaultANGLEVulkan \
    --enable-wayland-ime \
    --ignore-gpu-blocklist \
    "$@"
