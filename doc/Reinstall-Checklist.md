# 重装 / 换机检查清单

天玑（MediaTek + Mali kbase）上重建 anland + X11 GPU 环境的完整步骤。按顺序
走，每步有验证命令。踩过的坑都标了 ⚠️。

假设：Droidspaces 容器里是 Arch Linux ARM，niri 作为合成器。

## 0. 前置

```sh
# 宿主机确认（Android root shell）
su -c 'ls -l /dev/mali0'        # Mali GPU 节点，必须存在
# Droidspaces 的 --gpu 只镜像 renderD*，mali0 需要确认在容器里可见
ls -l /dev/mali0
id                              # 需要 droidspaces-gpu 组（通常是 gid 786）
```

⚠️ **容器里没有 render node 是正常的**（`/dev/dri/renderD*` 不存在），整套方案
就是为无 render node 设计的。`/dev/mali0` 才是 GPU。

## 1. 编译依赖

```sh
sudo pacman -S --needed base-devel git meson ninja \
  python-mako python-yaml bison flex pkgconf \
  libdrm zlib zstd expat \
  libglvnd vulkan-headers vulkan-icd-loader vulkan-tools \
  wayland wayland-protocols \
  libx11 libxext libxfixes libxrandr libxcb libxshmfence xorgproto \
  llvm clang spirv-llvm-translator
```

## 2. mesa-kbase（PanVK kbase）

```sh
cd ~/anland-mali
./producers/mesa-kbase/build.sh --check          # 先验证依赖
./producers/mesa-kbase/build.sh --llvm=auto       # 编译
sudo ./producers/mesa-kbase/build.sh --install    # 安装（覆盖发行版 Mesa）
```

验证：

```sh
VK_DRIVER_FILES=/usr/share/vulkan/icd.d/panfrost_kbase_icd.aarch64.json \
  vulkaninfo --summary 2>&1 | grep -iE "deviceName|apiVersion"
# 期望 Mali-G925 / api 1.4
```

⚠️ 安装会覆盖发行版 Mesa（无 llvmpipe）。ICD 目录只保留
`panfrost_kbase_icd.aarch64.json`。

## 3. gpu-profile 环境

```sh
sudo install -Dm644 producers/common/startup/gpu-profile.sh /usr/lib/anland/gpu-profile.sh
```

启动器会 `source` 它，导出 `PANVK_KBASE_DEVICE=/dev/mali0`、
`MESA_LOADER_DRIVER_OVERRIDE=zink`、`PANVK_KBASE_DRI3=raw`、
`VK_DRIVER_FILES` + `VK_ICD_FILENAMES`（两个都设，兼容新旧 loader）、
`ANLAND_X11_DRI3=raw|off`。

验证：

```sh
producers/common/tests/gpu-profile-test.sh        # 42 项
ANLAND_GPU_PROFILE=mali-kbase bash -c '. /usr/lib/anland/gpu-profile.sh; anland_gpu_apply; anland_gpu_report'
```

## 4. xwayland-kbase（X11 GPU 呈现）

```sh
cd ~/xwayland-kbase
./build.sh
sudo ./package.sh arch        # 或 deb
```

装到 `/usr/lib/anland/xwayland-kbase/`：`Xwayland.bin`（真二进制，约 13 MB）
+ `bin/Xwayland`（launcher）+ `deps/lib/`（私有 libwayland）。

## 5. ⚠️ 把 wrapper 放到 /usr/bin/Xwayland（最关键的一步）

**这是最容易漏、也最致命的坑。** xwayland-satellite 用
`Command::new("Xwayland")`，实测**始终解析到 `/usr/bin/Xwayland`**，即使
niri 和 satellite 的 PATH 里 launcher 目录排在最前也一样。所以 PATH 前置
方案无效，必须让 `/usr/bin/Xwayland` 本身指向 passthrough 版。

```sh
# 备份原版（如果还在）
[ -e /usr/bin/Xwayland ] && sudo mv /usr/bin/Xwayland /usr/bin/Xwayland.stock

sudo tee /usr/bin/Xwayland >/dev/null <<'EOF'
#!/bin/bash
export LD_LIBRARY_PATH="/usr/lib/anland/xwayland-kbase/deps/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export XWL_DMABUF_PASSTHROUGH=1
export XWL_KBASE_DEVICE="${XWL_KBASE_DEVICE:-${PANVK_KBASE_DEVICE:-/dev/mali0}}"
[ -z "${XWL_KBASE_ALLOW_FLIP:-}" ] && export XWL_KBASE_NO_FLIP=1
unset DISPLAY
export NODEVICE_SELECT=1
exec -a Xwayland /usr/lib/anland/xwayland-kbase/Xwayland.bin "$@"
EOF
sudo chmod 755 /usr/bin/Xwayland
```

验证（起了 X11 应用后）：

```sh
glmark2-es2 -b :duration=5 &
sleep 3
ls -l /proc/$(pgrep -x Xwayland | head -1)/exe
# 必须是 .../Xwayland.bin，不是 /usr/bin/Xwayland
sudo journalctl -u anland-niri@<user> -b | grep -i "passthrough enabled"
# 期望：xwayland-kbase: DRI3 dma-buf passthrough enabled (device /dev/mali0)
```

wrapper 里那三行 `unset DISPLAY` / `NODEVICE_SELECT=1` / `exec -a` 是防死锁
的：合成器带 `DISPLAY=:0` 启动，Zink/Vulkan 初始化时 `device_select` 层会
`xcb_connect(":0")` 连到 Xwayland 自己的监听 socket 死锁，日志里什么都没有。

## 6. systemd 单元

```sh
sudo install -Dm755 producers/niri/Arch_v5/startup.sh /usr/local/bin/anland-niri-start
sudo install -Dm644 producers/niri/Arch_v5/anland-niri@.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now anland-niri@<user>
```

⚠️ **单元必须声明组**，否则服务开不了 `/dev/mali0`，渲染器初始化失败、黑屏，
但 `systemctl status` 显示 `active (running)`，日志里也没有明显错误：

```ini
[Service]
SupplementaryGroups=droidspaces-gpu video render input audio
```

验证：

```sh
grep Groups /proc/$(pgrep -x niri-anland)/status   # 应含 droidspaces-gpu
```

## 7. niri 配置（可选，按键相关）

**Option → Super**（`~/.config/niri/config.kdl`）：

```kdl
input {
    keyboard {
        xkb {
            layout "us"
            options "altwin:swap_lalt_lwin"
        }
    }
}
```

⚠️ option 名是 `swap_lalt_lwin`（`lalt` 两个 l 别漏），写错会导致整份 keymap
构建失败、niri 静默回退默认，表现是"配置完全没生效"。

**平板键盘 Esc 报成 Back**：App 设置里开 `Accessibility Key Interception`，
它把 evdev 158（KEY_BACK）转回 Escape。

## 8. 最终验证

```sh
producers/common/tests/x11-gpu-diagnose.sh         # 应显示 dma-buf passthrough
glmark2-es2 -b :duration=10                         # 期望 6000 分左右
vkcube                                              # 应正常旋转
```

## 9. 开关与调优（默认就好）

| 变量 | 默认 | 说明 |
|---|---|---|
| `XWL_KBASE_NO_FLIP` | 1（wrapper 设） | copy 路径。flip 实测慢 38% 且 niri 不释放 dmabuf，别开 |
| `XWL_KBASE_ALLOW_FLIP` | 未设 | 设了会走 flip，不要 |
| `XWL_DMABUF_DEBUG` | 未设 | 设 1 看 xwayland-kbase 后端日志 |
| `RUST_LOG` | 未设 | satellite 日志：用 `RUST_LOG=trace`，别用 `xwayland_satellite=trace`（后者不生效，得到假 0） |

## 10. 已知限制

- **X11 GPU 呈现**：✅ 已解决（xwayland-kbase + wrapper）
- **Chromium**：走 `chrome-wayland.sh --use-angle=vulkan`，Canvas/Raster/Video/
  WebGL 硬件加速，Compositing 软件（无 render node 硬限制）。X11 路径会崩
- **Blender（Debian X11-only 构建）**：被 PanVK `GL_MAX_VERTEX_SHADER_STORAGE_BLOCKS=0`
  挡住（Mali 分块架构），用 Flatpak Wayland 版
- **card0**：mediatek-drm primary node，无 render node，对 PanVK 无用，别折腾
- **音频**：需要 pipewire
