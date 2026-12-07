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
