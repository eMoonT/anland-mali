# 性能调优笔记（glmark2 / 天玑 Mali kbase）

记录在这套栈上做过的所有性能尝试和结论，避免以后重复试。

测试环境：天玑 9400+ / Mali-G925-Immortalis MC12 / XRING / niri +
xwayland-kbase（copy 路径）+ Mesa 26.3.0-devel PanVK + Zink。

## 结论先行

**分数天花板由翻译栈决定，软件调参最多挤几个百分点，突破不了结构限制。**

```
GLES2 ──► Zink（GL→Vulkan 翻译）──► PanVK kbase ──► Mali GPU
                │                        │
                └ CPU 端 shader/状态翻译   └ 比 ARM 官方驱动慢 43%（FauxVkDB 实测）
```

## 实测分数

| 场景 | 分数 | 备注 |
|---|---|---|
| 800×600 windowed | 4475 | performance governor 下 |
| 1280×720 | 3608（sugov_ext）/ 3353（performance） | **唯一可靠同口径对比** |
| 1920×1080 | 2148 | 720p→1080p 像素 +125%，分数 −40% |
| 3000×2120 全屏 | ~按比例更低 | |
| off-screen 800×600 | 563 | ⚠️ 异常低，见下 |

glmark2 波动不小，且默认窗口大小每次可能不同，**跨次比较只用同分辨率**。

## 逐项尝试与结论

### GPU 频率 —— 不可控

```sh
for d in /sys/class/devfreq/*; do
  echo "$(basename $d): cur=$(cat $d/cur_freq) max=$(cat $d/max_freq) gov=$(cat $d/governor)"
done
# 48000000.mali: cur=26000000 max=1508000000 gov=dummy
```

- `cur_freq` 恒 **26 MHz**，即使跑 glmark2 4500 FPS 也不变 → **假读数**（26MHz
  物理上跑不出 4500 FPS，720p 每帧 92 万像素 × 4500 = 41 亿像素/秒）
- `gov=dummy`，标准 devfreq 不维护 cur_freq，真实频率在 kbase 内部
- 宿主机（Android root）也**没有 `/proc/gpufreq`**，`/proc/mali`、`/sys/kernel/debug/mali0`
  都不可见
- → 这台设备的 GPU 调频不暴露给用户，靠 kbase 内核内部 DVFS，**读不到也写不了**

### CPU governor —— 无益，反而降频

```sh
# 宿主机默认 sugov_ext，改成 performance
su -c 'echo performance | tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor'
```

720p 从 3608（sugov_ext）掉到 3353（performance），**降 7%**。原因大概率是
CPU 全速 → 发热 → 功耗/温度墙。→ **CPU 不是瓶颈**，改回 `sugov_ext`：

```sh
su -c 'echo sugov_ext | tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor'
```

（容器内 `/sys` 只读，governor 只能在宿主机改。）

### flip 路径 —— 更慢

见 `doc/Flip-Test-Plan.md` §8.2：`XWL_KBASE_ALLOW_FLIP=1` 下 4021/4140，
比 copy 路径 6494 慢 38%，且 niri 从不回 `wl_buffer.release`。**保持 copy**。

### card0 / DRM —— 用不上

`/dev/dri/card0` 是 `mediatek-drm` 显示控制器的 **DRM_NODE_PRIMARY**，宿主机无
renderD。Mesa `surfaceless_probe_device()` 只接受 `DRM_NODE_RENDER`，且
anland 不用 KMS（走 Android Surface）。**对 PanVK 无用。**

### off-screen —— 异常慢（不影响实际使用）

`glmark2-es2 --off-screen` 只有 563 分（800×600），远低于窗口模式同分辨率。
说明 Zink/PanVK 的 FBO（离屏）路径有额外开销（每帧重建 FBO 或同步），
仅供基准，不影响真实窗口渲染。

## 分辨率说明

720p→1080p 分数降 40%，但像素涨 125%。纯填充率受限应降 55%（1/2.25），
实际只降 40%，说明**有相当部分是与分辨率无关的固定开销**（Zink 翻译、CPU）。
所以呈现/填充只是部分因素，不是全部。

## 呈现 copy → GPU blit：实测更慢，否决

曾判断把 copy 路径的 CPU memcpy 换成 GPU glBlitFramebuffer 能提 20-30%。
**实测否决**。`tests/blit-bench.c`（xwayland-kbase `perf/blit-bench` 分支）
用 surfaceless EGL + Zink，把两个 dma-buf 导入 EGLImage 后 `glBlitFramebuffer`，
和 CPU memcpy 对比：

| 尺寸 | CPU memcpy | GPU blit |
|---|---|---|
| 800×600 (1.83 MB) | 0.072 ms（25.0 GB/s） | 0.238 ms（7.5 GB/s） |
| 1280×720 (3.52 MB) | 0.142 ms（24.2 GB/s） | 0.322 ms（10.7 GB/s） |
| 1920×1080 (7.91 MB) | 0.442 ms（17.5 GB/s） | 0.601 ms（12.8 GB/s） |
| 2560×1440 (14.06 MB) | 0.758 ms（18.1 GB/s） | 1.168 ms（11.8 GB/s） |
| 3000×2120 (24.26 MB) | 1.441 ms（16.4 GB/s） | 1.543 ms（15.4 GB/s） |

memcpy 全面更快，小尺寸快 3 倍，大尺寸勉强追近但从不超越。原因：Zink 是
GL-on-Vulkan，`glBlitFramebuffer` 要过 GL→Vulkan→PanVK 一整条管线，加上
GPU 管线启动/同步开销，比纯 DDR memcpy（16-25 GB/s）慢。

→ **呈现优化这条路封死**。copy 路径的 memcpy 已经是这台设备上最快的搬运方式。

## 那 termux-x11 14794 vs anland 4500 的差距到底在哪

memcpy 800×600 只 0.072 ms，而 anland 同尺寸帧时间约 0.18 ms（5500 FPS），
termux 约 0.05 ms（2 万 FPS）。差距主要是**架构性的**，不是 memcpy：

- **niri 整屏合成**：termux 的 X server 直接把窗口贴 Surface，anland 要多一次
  全屏合成
- **satellite 转发 + daemon/consumer 传输**：多进程、多一次 socket 传 dmabuf
- Xwayland 本身比原生 X server 多一层

这些都是 Wayland 合成架构的固有成本，不是软件调参或局部补丁能消除的。

## 不要重复试的清单

| 想法 | 为什么不行 |
|---|---|
| 提 GPU 频率 | 无 `/proc/gpufreq`，devfreq 假读数，不可控 |
| CPU governor performance | 反而降频 |
| 开 flip 走零拷贝 | 更慢 + niri 不释放 |
| mknod card0 做 DRM | primary node，无 render，Mesa 不用 |
| `--off-screen` 比分数 | off-screen 路径本身异常，数据不可比 |
| 调 Mesa 编译选项 | 已 `-O3 + b_ndebug=true`，没空间 |
| 呈现 copy → GPU blit | 实测 blit 比 memcpy 慢（见上），已否决 |
