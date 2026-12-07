# flip 路径真机测试流程

目标：确认 `xwayland-kbase` 的 dma-buf 呈现到底卡在哪一环——是合成器
**拒绝**了缓冲，还是接受了但**不释放**。两者在 Xwayland 眼里都是"等不到
release"，但修法完全不同。

判定靠 `xwayland-satellite` 的诊断补丁
（`satellite-dmabuf-failed.patch`）：它把以前被 `delegate_noop!(ignore ...)`
吞掉的 `zwp_linux_buffer_params_v1.failed` 事件打出来。

## 0. 前提

- niri + Anland 桌面已经能起（`producers/niri/Arch_v5/startup.sh` 或
  systemd 单元）
- `xwayland-kbase` 已安装：`command -v Xwayland` 指向
  `/usr/lib/anland/xwayland-kbase/bin/Xwayland`
- 有一个 X11 GPU 应用可用：`glmark2-es2`（GLX）或 `vkcube`（Vulkan）
- 当前默认是**拷贝路径**：launcher 会设 `XWL_KBASE_NO_FLIP=1`

先记录基线：

```sh
command -v Xwayland
x11-gpu-diagnose.sh 2>/dev/null || producers/common/tests/x11-gpu-diagnose.sh
```

期望看到 `x11 dri3:     dma-buf passthrough (xwayland-kbase)`。

## 1. 阶段 A：拷贝路径基线（不装补丁，确认现在能用）

在 niri 会话里跑：

```sh
glmark2-es2 -b :duration=10
```

它能持续出画（帧率不断更新）就说明拷贝路径是通的。这就是对照组。

**记录**：能不能跑满 10 秒不冻、帧率大概多少。

## 2. 阶段 B：装诊断补丁版 satellite

```sh
cd ~/xwayland-satellite          # 上游 clone，版本需与 anland 构建用的一致
git am /sdcard/Download/DSH-Go/satellite-dmabuf-failed.patch
cargo build --release --locked --features systemd
sudo install -Dm755 target/release/xwayland-satellite /usr/bin/xwayland-satellite
```

如果是通过 anland 的构建脚本产出 satellite 的，也可以把补丁加到
`producers/niri/<distro>/` 的 patch 槽里再重编（见 `sources.json` 的
`patches` 结构）。

## 3. 阶段 C：仍然拷贝路径，只开日志

保持 `XWL_KBASE_NO_FLIP=1`（launcher 默认），只让 satellite 打 debug：

```sh
# niri 必须带着 RUST_LOG 启动，satellite 是它 spawn 的子进程
RUST_LOG=xwayland_satellite=debug niri-anland-start > /tmp/niri-a.log 2>&1 &
```

然后跑一次 glmark2，再抓日志：

```sh
grep -E "rejected a linux-dmabuf|forwarding wl_buffer.release" /tmp/niri-a.log | head -20
```

拷贝路径下**不应该**有 `rejected`（缓冲没走 dmabuf 提交），`release` 也基本不会出现。

## 4. 阶段 D：切到 flip 路径

关掉 launcher 强制的拷贝路径。两种写法二选一：

```sh
# 方式一：launcher 看到这个就不设 NO_FLIP
export XWL_KBASE_ALLOW_FLIP=1

# 方式二：直接覆盖 launcher 的判断
export XWL_KBASE_NO_FLIP=   # 置空
```

然后同样的方式重启 niri 并采日志：

```sh
RUST_LOG=xwayland_satellite=debug niri-anland-start > /tmp/niri-b.log 2>&1 &
glmark2-es2 -b :duration=10
```

抓日志：

```sh
echo "--- 拒绝 ---"
grep -c "rejected a linux-dmabuf" /tmp/niri-b.log
grep -m3 "rejected a linux-dmabuf" /tmp/niri-b.log
echo "--- 释放 ---"
grep -c "forwarding wl_buffer.release" /tmp/niri-b.log
```

## 5. 判定

| 现象 | 结论 | 下一步 |
|---|---|---|
| A 正常，D 冻住且日志有 `rejected a linux-dmabuf buffer: Failed {..}` | niri **拒绝**了 dmabuf | 读 `Failed {..}` 里的 reason，去修 modifier / format 协商（多半是 xwayland-kbase 通告的 modifier 和 niri 接受的不一致） |
| A 正常，D 冻住，`rejected` 为 0，`forwarding release` 也很少/不出现 | 缓冲被接受但**不释放** | 真·释放问题，要改 satellite 或查 niri 的 buffer 生命周期 |
| A 正常，D 冻住，`rejected` 和 `release` 都完全没有 | 缓冲根本没提交到合成器 | 查 satellite 的 attach/commit 门控（`dispatch.rs` 的 `configured` 分支） |
| D 也能持续出画 | flip 已经在工作 | 不需要改，可把 `XWL_KBASE_ALLOW_FLIP=1` 固化 |

把 `/tmp/niri-b.log` 里 `rejected` 那几行（含 `Failed {..}` 内容）贴出来，
就能定位到具体是哪个 format/modifier 被拒。

## 6. 回滚

```sh
# 恢复拷贝路径：删掉 flip 变量即可（launcher 会重新设 NO_FLIP）
unset XWL_KBASE_ALLOW_FLIP XWL_KBASE_NO_FLIP

# 恢复原版 satellite（如果诊断补丁有副作用）
sudo install -Dm755 /path/to/orig/xwayland-satellite /usr/bin/xwayland-satellite
```

诊断补丁只在 `failed`/`created` 事件和 release 处加日志，不改控制流，正常
使用可以一直留着。

## 7. 采日志的注意点

- `satellite` 由 niri 按需 spawn，**不带 RUST_LOG 就没有日志**。必须让
  `RUST_LOG` 出现在 niri 自己的环境里，子进程才继承。
- 用 systemd 单元启动时，把变量写进单元：
  ```ini
  Environment=RUST_LOG=xwayland_satellite=debug
  ```
  然后 `journalctl -u anland-niri@<user> -f`。
- `XWL_DMABUF_DEBUG=1` 打开 xwayland-kbase 自己的日志，能看它通告的
  modifier 和有没有 mmap 成功，和 satellite 的日志对照看最清楚。

## 8. 真机结果（2026-12-07，天玑 9400+ / Mali-G925 / niri）

### 8.1 黑屏根因：satellite 用错 Xwayland 二进制

阶段 A 之前遇到 glmark2 黑屏、`Could not initialize canvas`。根因不是后端，是
**xwayland-satellite 没有执行到 xwayland-kbase 的 launcher**：

- satellite 用 `Command::new("Xwayland")`（`src/lib.rs:87`）走 PATH 找二进制
- niri 和 satellite 进程的 PATH 里，launcher 目录确实排在最前
  （`/usr/lib/anland/xwayland-kbase/bin:...`），launcher 也可执行
- 但 `/proc/<Xwayland pd>/exe` 始终指向 `/usr/bin/Xwayland`（系统原版，无
  passthrough），`drmGetDevices2` 找不到 render node，glamor 回退 sw，X11 黑窗

把 `/usr/bin/Xwayland` 移开再触发，Xwayland 直接起不来——证实 satellite 实际
执行的就是 `/usr/bin/Xwayland`，PATH 前置对它无效。

**可靠修法**：把 wrapper 放到 `/usr/bin/Xwayland` 位置，用绝对路径调用
`Xwayland.bin`，不依赖 `$0`：

```sh
sudo mv /usr/bin/Xwayland /usr/bin/Xwayland.stock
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

修好后日志出现 `xwayland-kbase: DRI3 dma-buf passthrough enabled (device
/dev/mali0)`，`/proc/<pd>/exe -> .../Xwayland.bin`，glmark2 出画。

### 8.2 flip 测试结论：不开 flip，保持 copy

RUST_LOG=trace 全局下用诊断补丁版 satellite 实测：

| 路径 | glmark2 | 拒绝 | 释放 |
|---|---|---|---|
| copy（默认） | **6494** | 0 | 0 |
| flip（`XWL_KBASE_ALLOW_FLIP=1`） | 4021 / 4140 | 0 | **0** |

- niri **接受**了 dmabuf（拒绝 0），但**从不回 `wl_buffer.release`**（释放 0）
- flip 比 copy **慢约 38%**：省下的那次 memcpy 被 flip 的 fence 等待吃掉
- glmark2 没冻死只是因为 swapchain 缓冲够多撑住了 10 秒，长时间或缓冲少的
  应用会饿死

结论：**默认保持 `XWL_KBASE_NO_FLIP=1`（copy 路径）**。要优化就别走 flip，而是
考虑在 present copy 时用 GPU blit 代替 CPU memcpy，那需要改 xwayland-kbase 的
present 实现。

### 8.3 日志级别注意

- 补丁里 `rejected` 是 `error!`、`forwarding wl_buffer.release` 是 `trace!`
- `RUST_LOG=xwayland_satellite=trace` 这种「只指定 target」的写法实测**不生效**
  （env_logger 提示 target 未匹配，日志被整体关掉，得到假的 0）
- 用 `RUST_LOG=trace` 全局才能可靠看到，或 `RUST_LOG=warn,xwayland_satellite=trace`
