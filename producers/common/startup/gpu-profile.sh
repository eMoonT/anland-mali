# shellcheck shell=bash
#
# gpu-profile.sh — SoC GPU stack detection and Mesa/EGL environment selection
#
# Sourced by every producer launcher (KDE, GNOME, niri, mango, gamescope) so a
# single place decides how the compositor reaches the GPU. Two stacks are
# supported today:
#
#   adreno-kgsl   Qualcomm Adreno through /dev/kgsl-3d0, Mesa freedreno/Turnip
#                 (GALLIUM_DRIVER=kgsl|freedreno, FD_FORCE_KGSL=1)
#   mali-kbase    Arm Mali through the vendor mali_kbase CSF node /dev/mali0,
#                 PanVK kbase + Zink (no DRM render node exists on these SoCs)
#   mali-panthor  Arm Mali through the upstream DRM/panthor driver
#   software      llvmpipe, for bring-up and CI
#
# Usage from a launcher:
#
#   . "$(dirname "$0")/gpu-profile.sh"
#   anland_gpu_apply            # detects, exports, prints one line on stderr
#   anland_gpu_report           # full diagnostic, for --gpu-check
#
# Contract:
#   * ANLAND_GPU_PROFILE may pin the profile (adreno-kgsl|mali-kbase|
#     mali-panthor|software). It is validated, never trusted blindly.
#   * ANLAND_GPU_ROOT prefixes every probe path, so the test suite can point
#     detection at a mock tree. It never appears in exported values.
#   * ANLAND_GPU_KEEP_ENV=1 keeps a pre-existing Mesa/EGL environment instead
#     of the profile's values (escape hatch for experiments).
#   * ANLAND_GPU_HAS_GBM is exported as a capability flag (GBM tracks the
#     render node today). A build/packaging step may preset it to 0 or 1 to
#     override the probe — the slot reserved for a future DRM backend.
#     Forcing 1 never invents a device path; forcing 0 suppresses the
#     XWAYLAND_GBM_DEVICE export on render-node profiles.
#   * The function only exports variables; it never runs a binary, so it is
#     safe inside a --check path.
#
# shellcheck disable=SC2034  # exported variables are consumed by the launcher

ANLAND_GPU_PROFILE_NAMES="adreno-kgsl mali-kbase mali-panthor software"

_anland_gpu_root() {
    printf '%s' "${ANLAND_GPU_ROOT:-}"
}

_anland_gpu_path() {
    printf '%s%s' "$(_anland_gpu_root)" "$1"
}

_anland_gpu_log() {
    [[ ${ANLAND_GPU_QUIET:-0} == 1 ]] && return 0
    printf 'anland-gpu: %s\n' "$*" >&2
}

_anland_gpu_valid_profile() {
    case ${1:-} in
    adreno-kgsl | mali-kbase | mali-panthor | software) return 0 ;;
    *) return 1 ;;
    esac
}

# Read the NUL-separated device-tree compatible list, one entry per line.
_anland_gpu_compatible() {
    local f
    for f in \
        "$(_anland_gpu_path /proc/device-tree/compatible)" \
        "$(_anland_gpu_path /sys/firmware/devicetree/base/compatible)"; do
        [[ -r $f ]] || continue
        tr '\0' '\n' <"$f" 2>/dev/null | sed '/^$/d'
        return 0
    done
    return 0
}

# Print the DRM driver name behind a render node ("panthor", "msm", ...).
_anland_gpu_render_driver() {
    local uevent
    for uevent in "$(_anland_gpu_path /sys/class/drm)"/renderD*/device/uevent; do
        [[ -r $uevent ]] || continue
        sed -n 's/^DRIVER=//p' "$uevent" 2>/dev/null | head -n1
        return 0
    done
    return 0
}

# Echo the first render node path that exists, or nothing.
_anland_gpu_render_node() {
    local node
    for node in "$(_anland_gpu_path /dev/dri)"/renderD*; do
        [[ -e $node ]] || continue
        printf '/dev/dri/%s\n' "${node##*/}"
        return 0
    done
    return 0
}

_anland_gpu_soc() {
    local line
    while IFS= read -r line; do
        case $line in
        qcom,*) printf '%s\n' "$line"; return 0 ;;
        mediatek,mt*) printf '%s\n' "$line"; return 0 ;;
        esac
    done < <(_anland_gpu_compatible)
    return 0
}

# anland_gpu_detect — echo one profile name. No side effects.
anland_gpu_detect() {
    local pinned
    pinned=${ANLAND_GPU_PROFILE:-}

    if [[ -n $pinned ]]; then
        if _anland_gpu_valid_profile "$pinned"; then
            printf '%s\n' "$pinned"
            return 0
        fi
        _anland_gpu_log "ignoring unknown ANLAND_GPU_PROFILE='$pinned'"
    fi

    _anland_gpu_probe
    if [[ $_ANLAND_GPU_P_KGSL == 1 ]]; then
        printf 'adreno-kgsl\n'
        return 0
    fi
    if [[ $_ANLAND_GPU_P_MALI == 1 ]]; then
        printf 'mali-kbase\n'
        return 0
    fi

    case $_ANLAND_GPU_P_DRIVER in
    panthor | panfrost)
        printf 'mali-panthor\n'
        return 0
        ;;
    msm | kgsl)
        printf 'adreno-kgsl\n'
        return 0
        ;;
    esac

    # No node at all: fall back to the SoC identity so a container that has
    # not passed the GPU through yet still gets the right driver stack (and a
    # clear warning) instead of silently landing on llvmpipe.
    case $_ANLAND_GPU_P_SOC in
    mediatek,mt*)
        printf 'mali-kbase\n'
        return 0
        ;;
    qcom,*)
        printf 'adreno-kgsl\n'
        return 0
        ;;
    esac

    printf 'software\n'
}

_anland_gpu_set() {
    # Set unless the caller asked to keep its environment.
    [[ ${ANLAND_GPU_KEEP_ENV:-0} == 1 ]] && return 0
    export "$1=$2"
}

_anland_gpu_unset() {
    [[ ${ANLAND_GPU_KEEP_ENV:-0} == 1 ]] && return 0
    unset "$1"
}

# Resolve the PanVK kbase ICD without hardcoding one distro layout.
# Where the xwayland-kbase launcher lives when that package is installed.
# Its presence is what decides whether X11 gets GPU presentation at all.
_ANLAND_X11_KBASE_BIN=${_ANLAND_X11_KBASE_BIN:-/usr/lib/anland/xwayland-kbase/bin/Xwayland}

_anland_gpu_kbase_icd() {
    local root f
    root=$(_anland_gpu_root)
    for f in \
        "$root/usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json" \
        "$root/usr/share/vulkan/icd.d/panfrost_kbase_icd.json" \
        "$root/etc/vulkan/icd.d/panfrost_kbase_icd.aarch64.json" \
        "$root/usr/share/vulkan/icd.d/panfrost_icd.aarch64.json" \
        "$root/usr/share/vulkan/icd.d/panfrost_icd.json"; do
        [[ -r $f ]] || continue
        printf '%s\n' "${f#"$root"}"
        return 0
    done
    return 0
}

# --- probe cache -------------------------------------------------------
# Detection reads /dev, /sys and the device tree; apply/report used to
# re-run those probes for every single flag. Results are cached per
# ANLAND_GPU_ROOT — the only input that can change them — so one launcher
# start probes once. The test suite points each case at a fresh mock
# root, which misses the cache and re-probes, as it should.
# _ANLAND_GPU_PROBED is a separate flag on purpose: on device the root
# is empty (unset), and an empty cache key would otherwise compare equal
# to it on the very first call and skip probing entirely.
_ANLAND_GPU_PROBED=0
_ANLAND_GPU_CACHE_ROOT=
_ANLAND_GPU_P_KGSL=0
_ANLAND_GPU_P_MALI=0
_ANLAND_GPU_P_NODE=
_ANLAND_GPU_P_GBM=0
_ANLAND_GPU_P_DRIVER=
_ANLAND_GPU_P_SOC=
_ANLAND_GPU_P_ICD=

_anland_gpu_probe() {
    local root
    root=$(_anland_gpu_root)
    [[ $_ANLAND_GPU_PROBED == 1 && $_ANLAND_GPU_CACHE_ROOT == "$root" ]] && return 0
    _ANLAND_GPU_PROBED=1
    _ANLAND_GPU_CACHE_ROOT=$root
    _ANLAND_GPU_P_KGSL=0
    _ANLAND_GPU_P_MALI=0
    [[ -e "$(_anland_gpu_path /dev/kgsl-3d0)" ]] && _ANLAND_GPU_P_KGSL=1
    [[ -e "$(_anland_gpu_path /dev/mali0)" ]] && _ANLAND_GPU_P_MALI=1
    _ANLAND_GPU_P_NODE=$(_anland_gpu_render_node)
    _ANLAND_GPU_P_GBM=0
    [[ -n $_ANLAND_GPU_P_NODE ]] && _ANLAND_GPU_P_GBM=1
    _ANLAND_GPU_P_DRIVER=$(_anland_gpu_render_driver)
    _ANLAND_GPU_P_SOC=$(_anland_gpu_soc)
    _ANLAND_GPU_P_ICD=$(_anland_gpu_kbase_icd)
}

_anland_gpu_apply_adreno() {
    local node
    _anland_gpu_probe
    node=$_ANLAND_GPU_P_NODE
    _anland_gpu_set MESA_LOADER_DRIVER_OVERRIDE kgsl
    _anland_gpu_set GALLIUM_DRIVER freedreno
    _anland_gpu_set TURNIP_KMD kgsl
    _anland_gpu_set FD_FORCE_KGSL 1
    if [[ -n $node ]]; then
        _anland_gpu_set ANLAND_DRM_DEVICE "${ANLAND_DRM_DEVICE:-$node}"
        [[ $(_anland_gpu_gbm) == 1 ]] && _anland_gpu_set XWAYLAND_GBM_DEVICE "${XWAYLAND_GBM_DEVICE:-$node}"
        _anland_gpu_set KWIN_RENDER_NODES "${KWIN_RENDER_NODES:-$node}"
    fi
    _anland_gpu_unset ANLAND_ALLOW_NO_DRM
}

_anland_gpu_apply_mali_kbase() {
    local icd
    _anland_gpu_probe
    icd=$_ANLAND_GPU_P_ICD
    # No DRM render node on mali_kbase SoCs: GL is Zink on top of PanVK, and
    # every EGL display must be created surfaceless.
    _anland_gpu_set MESA_LOADER_DRIVER_OVERRIDE zink
    _anland_gpu_set GALLIUM_DRIVER zink
    _anland_gpu_set PANVK_KBASE_DEVICE /dev/mali0
    _anland_gpu_set PAN_KMOD_RESTRICT_TO_BACKENDS kbase
    _anland_gpu_set PANVK_KBASE_WSI_NATIVE 1
    _anland_gpu_set PANVK_KBASE_DRI3 raw
    # The xwayland-kbase passthrough DRI3 backend is inert without this: the
    # launcher (bin/Xwayland) is an ELF binary and does not set it itself, so
    # without it DRI3 is never registered and Vulkan/GL presentation fails.
    _anland_gpu_set XWL_DMABUF_PASSTHROUGH 1
    # FIFO deadlocks against niri/Smithay: Smithay only releases a wl_buffer
    # when a newer buffer supersedes it, while Mesa's X11 WSI in FIFO mode
    # waits for IDLE_NOTIFY (== release) before it can re-acquire an image,
    # so vkcube hangs with no rc (verified 2026-12-10 on :2; mailbox rc=0).
    # Default Vulkan presentation to mailbox as a session-wide workaround.
    # It is not a fix for the release model, and long continuous rendering
    # can still exhaust swapchain images if release never comes.
    _anland_gpu_set MESA_VK_WSI_PRESENT_MODE mailbox
    # GPUI apps (Zed, sdkm-gui) need vertex shader storage blocks: their
    # shaders use 1 vertex SSBO, but PanVK keeps
    # vertexPipelineStoresAndAtomics=false by default, so Zink reports
    # GL_MAX_VERTEX_SHADER_STORAGE_BLOCKS=0 and wgpu fails to create the
    # 'opaque_quads'/'poly_sprites' pipelines (white/black screen, verified
    # 2026-12-11). The fork has an opt-in experiment flag; v13+ (G925)
    # hardware supports it, it is off only because CTS write_after_read.vert
    # fails with it enabled. Enable it by default on mali-kbase.
    _anland_gpu_set PANVK_KBASE_EXPERIMENT vertexPipelineStoresAndAtomics
    if [[ -n $icd ]]; then
        # VK_DRIVER_FILES is the current name (Vulkan loader 1.3.207+);
        # VK_ICD_FILENAMES is the deprecated one that older loaders still read.
        # Set both so PanVK is found whichever name the loader honours, and so
        # a session started without the user's shell profile still works.
        _anland_gpu_set VK_DRIVER_FILES "$icd"
        _anland_gpu_set VK_ICD_FILENAMES "$icd"
    fi
    _anland_gpu_set ANLAND_GPU_PROFILE mali-kbase
    _anland_gpu_set ANLAND_ALLOW_NO_DRM 1
    _anland_gpu_unset ANLAND_DRM_DEVICE
    _anland_gpu_unset KWIN_RENDER_NODES
    # Xwayland has no GBM device here, so upstream glamor cannot come up. The
    # xwayland-kbase build adds a dma-buf passthrough DRI3 backend that does not
    # need one; it is activated by XWL_DMABUF_PASSTHROUGH above. Record which
    # case we are in so diagnostics and docs can branch instead of assuming the
    # software-only outcome.
    _anland_gpu_set ANLAND_X11_DRI3 \
        "$([[ -x $_ANLAND_X11_KBASE_BIN ]] && echo raw || echo off)"
    # A GBM device would only matter to the upstream backend, which is not in
    # use when the passthrough build is installed.
    _anland_gpu_unset XWAYLAND_GBM_DEVICE
    _anland_gpu_unset LIBGL_ALWAYS_SOFTWARE
    # wlroots-based producers (mango) need a DRM node for their GL renderer;
    # with none present, let them fall back to the pixman renderer instead of
    # aborting at startup.
    _anland_gpu_set WLR_RENDERER_ALLOW_SOFTWARE 1
}

_anland_gpu_apply_mali_panthor() {
    local node
    _anland_gpu_probe
    node=$_ANLAND_GPU_P_NODE
    _anland_gpu_set MESA_LOADER_DRIVER_OVERRIDE panfrost
    _anland_gpu_set GALLIUM_DRIVER panfrost
    if [[ -n $node ]]; then
        _anland_gpu_set ANLAND_DRM_DEVICE "${ANLAND_DRM_DEVICE:-$node}"
        [[ $(_anland_gpu_gbm) == 1 ]] && _anland_gpu_set XWAYLAND_GBM_DEVICE "${XWAYLAND_GBM_DEVICE:-$node}"
        _anland_gpu_set KWIN_RENDER_NODES "${KWIN_RENDER_NODES:-$node}"
    fi
    _anland_gpu_unset ANLAND_ALLOW_NO_DRM
}

# Resolved GBM capability: a preset ANLAND_GPU_HAS_GBM (0 or 1, set by a
# build/packaging step) wins; anything else falls back to the probe.
_anland_gpu_gbm() {
    _anland_gpu_probe
    case ${ANLAND_GPU_HAS_GBM:-} in
    0 | 1) printf '%s' "$ANLAND_GPU_HAS_GBM" ;;
    *) printf '%s' "$_ANLAND_GPU_P_GBM" ;;
    esac
}

_anland_gpu_apply_software() {
    _anland_gpu_set GALLIUM_DRIVER llvmpipe
    _anland_gpu_set MESA_LOADER_DRIVER_OVERRIDE llvmpipe
    _anland_gpu_set LIBGL_ALWAYS_SOFTWARE 1
    _anland_gpu_set WLR_RENDERER_ALLOW_SOFTWARE 1
    _anland_gpu_set ANLAND_ALLOW_NO_DRM 1
    _anland_gpu_unset ANLAND_DRM_DEVICE
    _anland_gpu_unset KWIN_RENDER_NODES
    _anland_gpu_unset XWAYLAND_GBM_DEVICE
}

# anland_gpu_apply [profile] — export the environment for the detected (or
# given) profile. Echoes the profile name on stdout so callers can log it.
anland_gpu_apply() {
    local profile
    profile=${1:-$(anland_gpu_detect)}
    _anland_gpu_valid_profile "$profile" || profile=software

    export ANLAND_GPU_PROFILE="$profile"
    # Capability flags for launchers: a Mali kbase SoC has no DRM render node,
    # so callers must not hard-require one (they used to `die` on it).
    _anland_gpu_probe
    ANLAND_GPU_HAS_DRM_NODE=0
    ANLAND_GPU_HAS_KGSL=$_ANLAND_GPU_P_KGSL
    ANLAND_GPU_HAS_MALI=$_ANLAND_GPU_P_MALI
    [[ -n $_ANLAND_GPU_P_NODE ]] && ANLAND_GPU_HAS_DRM_NODE=1
    ANLAND_GPU_HAS_GBM=$(_anland_gpu_gbm)
    export ANLAND_GPU_HAS_DRM_NODE ANLAND_GPU_HAS_KGSL ANLAND_GPU_HAS_MALI ANLAND_GPU_HAS_GBM
    case $profile in
    adreno-kgsl) _anland_gpu_apply_adreno ;;
    mali-kbase) _anland_gpu_apply_mali_kbase ;;
    mali-panthor) _anland_gpu_apply_mali_panthor ;;
    software) _anland_gpu_apply_software ;;
    esac

    printf '%s\n' "$profile"
}

# anland_gpu_report — human readable detection summary (stdout).
anland_gpu_report() {
    local profile
    profile=$(anland_gpu_detect)
    _anland_gpu_probe

    printf 'profile:      %s\n' "$profile"
    printf 'soc:          %s\n' "${_ANLAND_GPU_P_SOC:-unknown}"
    printf 'kgsl node:    %s\n' "$([[ $_ANLAND_GPU_P_KGSL == 1 ]] && echo present || echo absent)"
    printf 'mali node:    %s\n' "$([[ $_ANLAND_GPU_P_MALI == 1 ]] && echo present || echo absent)"
    printf 'render node:  %s\n' "${_ANLAND_GPU_P_NODE:-absent}"
    printf 'drm driver:   %s\n' "${_ANLAND_GPU_P_DRIVER:-unknown}"
    printf 'gbm:          %s\n' "$([[ $(_anland_gpu_gbm) == 1 ]] && echo present || echo absent)"
    printf 'panvk icd:    %s\n' "${_ANLAND_GPU_P_ICD:-absent}"
    case $profile in
    mali-kbase)
        printf 'gl stack:     zink -> panvk (kbase, /dev/mali0)\n'
        printf 'x11 dri3:     %s\n' "$([[ -x $_ANLAND_X11_KBASE_BIN ]] \
            && echo 'dma-buf passthrough (xwayland-kbase)' || echo 'software only')"
        printf 'limitations:  no DRM render node; KWin < 6.8 cannot composite without\n'
        printf '              a DRM device\n'
        ;;
    adreno-kgsl)
        printf 'gl stack:     freedreno (kgsl)\n'
        ;;
    mali-panthor)
        printf 'gl stack:     panfrost (panthor DRM)\n'
        ;;
    software)
        printf 'gl stack:     llvmpipe\n'
        ;;
    esac
}

# anland_gpu_check — exit non-zero when the detected stack cannot work.
anland_gpu_check() {
    local profile
    profile=$(anland_gpu_detect)
    _anland_gpu_probe
    case $profile in
    adreno-kgsl)
        [[ $_ANLAND_GPU_P_KGSL == 1 ]] || {
            _anland_gpu_log 'adreno-kgsl detected but /dev/kgsl-3d0 is missing'
            return 1
        }
        ;;
    mali-kbase)
        [[ $_ANLAND_GPU_P_MALI == 1 ]] || {
            _anland_gpu_log 'mali-kbase detected but /dev/mali0 is missing'
            return 1
        }
        ;;
    esac
    return 0
}

