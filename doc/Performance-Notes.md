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

## 唯一还有实质收益的方向：呈现 copy → GPU blit

copy 路径每帧 `mmap` + CPU 读全屏（3000×2120×4 ≈ 25 MB）交给合成器。改成
在 xwayland-kbase 里用 EGL/GL 把 dma-buf blit 到第二个 buffer、CPU 不参与，
对 1080p/全屏有 20-30% 潜力。需要改 `xwayland-dmabuf-pixmap.c` 的 present
实现（DRI3 present + EGL blit + fence），工作量中等。

**但要先确认瓶颈占比**：如果主要卡在 Zink 翻译（CPU 端），呈现优化的收益会
被稀释。可以先做个粗测——同一场景比较 copy 路径和「完全不经呈现」的渲染
耗时差，判断呈现占比。

## 不要重复试的清单

| 想法 | 为什么不行 |
|---|---|
| 提 GPU 频率 | 无 `/proc/gpufreq`，devfreq 假读数，不可控 |
| CPU governor performance | 反而降频 |
| 开 flip 走零拷贝 | 更慢 + niri 不释放 |
| mknod card0 做 DRM | primary node，无 render，Mesa 不用 |
| `--off-screen` 比分数 | off-screen 路径本身异常，数据不可比 |
| 调 Mesa 编译选项 | 已 `-O3 + b_ndebug=true`，没空间 |
