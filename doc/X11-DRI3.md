# X11（DRI3）GPU 呈现：问题、解决方案与现状

本文记录天玑 / Mali（kbase，无 DRM render node）环境下 X11 应用 GPU 呈现
问题的分析过程，以及最终落地的解决方案。

> **现状（2026-12-07）**：这个问题**已经解决**。独立的
> [xwayland-kbase](https://github.com/eMoonT/xwayland-kbase) 项目给 Xwayland
> 加了一个与 GBM 并列的 dma-buf 直通 DRI3 后端，在天玑 9400+ / Mali-G925
> 真机上验证通过。本文第 2 节记录的"上游为什么不行"仍然成立，第 3 节记录
> 当初被否决的方案，第 4 节是实际落地的措施。

## 1. 结论先行

上游 Xwayland 的 DRI3 锚在 glamor/GBM 的 DRM 设备上，kbase 没有 render node，
所以**原版 Xwayland 走不通**——这一点没有变，第 2 节的分析依然有效。

但"没有 render node"并不等于"DRI3 不可行"。Termux:X11 的 Lorie DDX 早就证明
过：只要 X server 自己实现 `dri3_screen_info` 钩子，把客户端传来的 dma-buf
直接包成 pixmap、再原样交给呈现端，**完全不需要 GBM，也不需要改 xserver 核心**。

[xwayland-kbase](https://github.com/eMoonT/xwayland-kbase) 就是把这条思路移植到
Xwayland 的成果。真机实测（天玑 9400+ / Mali-G925 / niri + Anland 全链路）：

| 应用 | 结果 |
|---|---|
| glmark2-es2（GLX → zink） | 持续动画，首场景 5441 FPS |
| vkcube（Vulkan） | 旋转正常 |
| Godot 4.3 编辑器 + 运行时（X11 + Vulkan） | 完整出画 |
| glxinfo | 直通 zink 上下文可用 |
| Chromium（X11） | ❌ GPU 进程数秒后 PanVK 设备丢失（见 §4.4） |
| Blender（X11-only 构建） | ❌ 被 PanVK 顶点级 SSBO 上限挡住（见 §4.4） |

本仓库在这个基础上的工作：在 profile 里暴露 `ANLAND_X11_DRI3` 能力标志、
让诊断脚本按实际后端分支、并在 satellite 转发边界做一次防御性 modifier
归一化。

## 2. 上游 Xwayland 为什么走不通

链路涉及三层，任何一层缺能力都会退化到软件渲染：

```
X11 应用 ──DRI3/Present──► X server ──dmabuf──► satellite ──► niri/合成器
   │                          │
   │                     Xwayland 需要 GBM device
   │                     (DRM render node)
   │
   └─ Mesa x11 WSI: PANVK_KBASE_DRI3=raw 需要 X server 支持 raw-FD
```

### 2.1 Xwayland：DRI3 依赖 GBM + render node

Xwayland 的 glamor 只有一条 EGL 后端（`xwayland-glamor-gbm.c`）：

```c
xwl_glamor_gbm_init_main_dev(): 需要 compositor 广告的 main_dev render node
gbm_create_device(xwl_gbm->drm_fd): 必须拿到 DRM render fd
glamor_egl_get_display(EGL_PLATFORM_GBM_MESA, gbm)
```

天玑 kbase 只有 `/dev/mali0`，没有 `/dev/dri/renderD128`；`gpu-profile.sh`
也会主动 unset `XWAYLAND_GBM_DEVICE`。因此 `gbm_create_device()` 无法成功，
glamor 回退 llvmpipe，DRI3 不初始化。源码里 55 处 `gbm_bo_*` 依赖，改成
EGLImage 直传是重写级改动。

### 2.2 satellite：只转发 dmabuf，不实现 DRI3

`xwayland-satellite`（Supreeeme 上游 v0.8.x）的角色是 Wayland client +
Wayland server + X11 WM。它 spawn Xwayland 并把 linux-dmabuf / wl_drm /
syncobj 全局**透明转发**给 host compositor：

- `src/server/dispatch.rs`：`zwp_linux_buffer_params_v1` 的 add/create_immed
- `src/server/event.rs`：dmabuf feedback 的 MainDevice / FormatTable / Tranche

它自身不实现任何 X11 扩展（DRI3 / Present 都由 Xwayland 提供），因此无法在
satellite 层"补一个 DRI3"。

### 2.3 Mesa：raw 模式只适配 Termux:X11

`PANVK_KBASE_DRI3=raw` 走 `x11_use_raw_fd_modifier`：DRI3 PixmapFromBuffers
里直接传裸 dma-buf fd + 私有 modifier `1274`（`0x4fa`），且不依赖 DRI3 fence。
这是为 Termux:X11 / Winlator 这类自研 X server 设计的。

- xwayland-satellite：无 DRI3 → raw 模式没有消费者
- 真 Xwayland：DRI3 走 loader_dri3 → GBM → render node，也不消费 raw fd
- Mesa 的 `x11_surface_get_support()` 要求 `has_dri3` 为真；Xwayland 不广告
  DRI3 时直接判不支持

所以 `PANVK_KBASE_DRI3=raw` 在 anland 栈里没有生效路径。

## 3. 当初评估并否决的方案（记录，避免重复踩坑）

| 方案 | 结论 | 原因 |
|---|---|---|
| 改 `xwayland.patch` 让 Xwayland 用 kbase GBM | 不可行 | Mesa 没有 kbase GBM 后端；`gbm_create_device()` 依赖 DRM fd |
| 在 satellite 实现 DRI3 扩展 | 不可行 | satellite 无 X11 扩展框架；扩展属于 Xwayland |
| 用 vkms 提供虚拟 render node | 不解决 | glamor 需 GBM/EGL，PanVK kbase 无 GBM；Zink/kopper 回到 XCB WSI 仍需 DRI3 |
| 换 Termux:X11 式 X server | 非 drop-in | 走 Android Surface 自有显示链路，与 anland 的 Wayland socket 不共用 |
| 移植 aniri fork 的 modifier 归一化 | 对 Mali no-op | 它是 KGSL UBWC `0x4fa→QCOM_COMPRESSED`，Mali 不发该值 |

## 4. 本分支采取的措施

### 4.1 satellite 防御性 modifier 归一化

`producers/niri/satellite/satellite.patch` 在 `zwp_linux_buffer_params_v1::Add`
转发路径把私有 modifier `0x4fa`（=1274）映射回 `DRM_FORMAT_MOD_LINEAR`（0）。

- 与 anland 现有 `xwayland.patch` 的 `modifier == 1274 → LINEAR` 处理一致；
- 只匹配精确值 `0x4fa`，保留 LINEAR / ARM AFBC / QCOM 等所有真实 modifier；
- 通过 `sources.json` 的 sha256 校验，接入 Debian13 / Ubuntu2604 / Fedora43/44/45
  的 niri 构建链（`anland_prepare_latest_git_source` 的 patch 参数）。

这是**防御性**改动：在标准 kbase 栈上它不会触发（Mali 不发 `0x4fa`），但如果
接入任何走 raw-FD DRI3 的 X server，它能避免非法 modifier 导致 wl_buffer 被拒。

### 4.2 Wayland 原生后端（始终可用的备选路径）

`producers/common/startup/x11-wayland-env.sh`（可选 source）导出工具包的
Wayland 后端变量：

```sh
SDL_VIDEODRIVER=wayland   GDK_BACKEND=wayland,11
QT_QPA_PLATFORM=wayland   EGL_PLATFORM=wayland
_JAVA_AWT_WM_NONREPARENTING=1
```

真机已验证：Godot 4.3 的 Wayland 后端 + Vulkan Mobile 在 Mali-G925 上正常；
glmark2-es2-wayland 2494 分。带这些后端的程序应直接用 Wayland 运行，不走 X11。

启用方式：

```sh
. producers/common/startup/x11-wayland-env.sh   # mali-kbase 下自动生效
# 或显式：
ANLAND_X11_WAYLAND_PREFER=1 . producers/common/startup/x11-wayland-env.sh
```

### 4.3 诊断脚本

```sh
producers/common/tests/x11-gpu-diagnose.sh
```

检查 X server 进程、DRI3/Present 扩展、GLX renderer、设备节点、render node，
并按 GPU profile 给出结论。


### 4.4 xwayland-kbase：dma-buf 直通后端

真正解决 X11 GPU 呈现的是独立项目
[xwayland-kbase](https://github.com/eMoonT/xwayland-kbase)：它给上游 Xwayland
新增一个与 GBM 并列的后端，`pixmap_from_fds` 只保存客户端传来的 fd、不做 GBM
导入，窗口呈现时用 linux-dmabuf 把同一块 dma-buf 包成 `wl_buffer` 交给合成器。
Anland 本体（daemon / consumer / producer）零改动。

安装后由 launcher 设好环境，satellite 通过 `PATH` 找到它：

```sh
# launcher 自己设置，不需要手动导出
XWL_DMABUF_PASSTHROUGH=1
XWL_KBASE_DEVICE=/dev/mali0
XWL_KBASE_NO_FLIP=1
```

`producers/niri/Arch_v5/startup.sh` 会把
`/usr/lib/anland/xwayland-kbase/bin/Xwayland` 前置进 `PATH`，因为 systemd 单元和
非登录 shell 都看不到 `/etc/profile.d` 的 PATH 改动。

`gpu-profile.sh` 在 mali-kbase 分支里据此导出能力标志：

```sh
ANLAND_X11_DRI3=raw   # launcher 存在
ANLAND_X11_DRI3=off   # 未安装，X11 走软件渲染
```

诊断脚本 `producers/common/tests/x11-gpu-diagnose.sh` 会读这个标志，并额外检查
`command -v Xwayland` 是否真的解析到 launcher——satellite 是按 `PATH` 找的，
路径不对就静默退回原版二进制。

#### 两个已知限制

**Chromium（X11）**：GPU 进程数秒后 PanVK 设备丢失，反复崩溃后 Chromium 自行
禁用 GPU。定位在 mesa-kbase fork 的 X11 WSI 层（多表面 + 交换链 churn），不是
直通后端的缺陷。FauxVkDB 的实测数据可以佐证：PanVK 的 `core.wsi.present_wait`
检查结果是 **fail**（扩展宣告了但不工作），而 Chromium 的 X11 WSI 依赖 present
fence 语义。

**可用姿势**：Chromium 走 Wayland + ANGLE Vulkan，用
`producers/common/startup/chrome-wayland.sh --use-angle=vulkan`。真机
`chrome://gpu` 实测：

| 项 | 结果 |
|---|---|
| GL_RENDERER | `ANGLE (ARM, Vulkan 1.4.0 (Mali-G925-Immortalis MC12), panvk-26.2.99)` |
| Canvas | Hardware accelerated |
| Rasterization | Hardware accelerated on all pages |
| Video Decode | Hardware accelerated |
| WebGL / WebGPU | Hardware accelerated（reduced performance） |
| **Compositing** | **Software only** |

Compositing 是唯一没加速的一项，原因见 `Direct Rendering Display
Compositor: Disabled`——Chrome 的直接合成需要 DRM render node，本平台没有。
试过 `--ignore-gpu-blocklist --enable-features=SkiaGraphite` 无效，属无 render
node 的硬限制。页面渲染、WebGL、视频解码都已经是 GPU，实用上够用。

**Blender（X11-only 构建）**：能启动并渲染对话框，但完整启动被 PanVK 的
`GL_MAX_VERTEX_SHADER_STORAGE_BLOCKS = 0` 挡住（Mali 分块架构限制），属驱动层，
与本链路无关。

## 5. 常见报错：vkmark "DRI3 not available" / glXChooseFBConfig failed

```
DRI3 not available
Error: glXChooseFBConfig() failed
Error: Couldn't get GL visual config!
```

这不是 vkmark 的 bug，而是它选了 **xcb winsys**：vkmark 在 `DISPLAY` 存在时会
优先探测 X11（`src/ws/xcb_window_system_plugin.cpp`），X11 路径要求 X server 提供
DRI3 extension；kbase 上 Xwayland 没有 DRI3，于是失败。

vkmark 自带 **Wayland winsys**（`src/ws/wayland_window_system_plugin.cpp`），
直接走 PanVK 的 `VK_KHR_wayland_surface`，不经过 DRI3。用法：

```sh
# 在合成器会话里（WAYLAND_DISPLAY 已导出）
vkmark --winsys wayland --present-mode mailbox

# 或用仓库提供的包装脚本，它会清掉 DISPLAY 并校验 Wayland socket：
producers/common/startup/vkmark-wayland.sh --present-mode mailbox
```

包装脚本确认 `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY` 存在后才运行，避免选到不存在的
socket。真机上 `vkmark --winsys wayland` 与
`glmark2-es2-wayland` 走的是同一条 PanVK/Zink GPU 路径。

同理，任何报 "DRI3 not available" 的 Vulkan/GL 工具，先看它有没有 Wayland 或
headless 后端：

```sh
vkmark --winsys headless          # 无窗口，纯 Vulkan 计算/渲染管线
glmark2-es2-wayland               # GL ES via Zink + PanVK
vulkaninfo --summary              # 只查设备，不需要 WSI
```

纯 GLX 工具（glxinfo、部分只支持 X11 的基准）没有 Wayland 后端，只能软件渲染，
无法在这套栈上得到 GPU 数据。

## 6. 建议

- **X11 应用要 GPU**：装 xwayland-kbase，然后确认 `ANLAND_X11_DRI3=raw` 且
  `command -v Xwayland` 指向 launcher。
- **Chromium**：走 Wayland + `--use-angle=vulkan`，X11 下 GPU 会被禁用。
- **Blender**：用带 Wayland 后端的构建（Flatpak），X11-only 构建受 PanVK 的
  顶点 SSBO 上限限制。
- **Wayland 原生后端**（Godot、SDL2、GTK、Qt）永远是最省事的路，不依赖上述任何一层。

## 7. 相关上游

- [eMoonT/xwayland-kbase](https://github.com/eMoonT/xwayland-kbase) — 本文所述的
  dma-buf 直通后端，含设计文档与真机验证记录
- Supreeeme/xwayland-satellite — 上游 satellite
- Ac1d1x/xwayland-satellite-for-aniri — KGSL modifier 归一化的参考实现
  （其 `0x4fa→QCOM_COMPRESSED` 为高通专有，本文未直接采用映射值，只借鉴机制）
- Alhkxsj/mesa `docs/panvk-kbase/ARCHITECTURE.md` — raw DRI3 模式说明
- termux/termux-x11 的 Lorie DDX — 无 DRM 的 DRI3 的原始参考实现
