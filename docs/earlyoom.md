# earlyoom —— 用户态低内存杀手

内核 OOM killer 是最后手段，并且**选人极差**。本机 2026-12-02 的实证（15:25:57 →
15:29:11，共 8 次 `invoked oom-killer`）：

| # | 受害者 | RSS | oom_score_adj |
|---|---|---|---|
| 1 | `systemd-coredum` | ~2 MB | 500 |
| 2 | `com.alibabainc.` | 41 MB | 300 |
| 3–7 | `dpms-auto.sh`、**`dbus-broker`**、`fusermount3`、`brightness-auto`、`fusermount3` | 共 ~9 MB | 200 |
| 8 | `java` | **5.1 GB** | 0 |

前 7 个合计只回收 ~30 MB，却把整个会话的 DBus 总线、xdg 门户、亮度/DPMS 守护打死
（fcitx5 随之消失）；真正的大户 `java` 反而最后一个才被杀。原因是会话进程被 systemd
统一设了 `oom_score_adj=+200`（用户 manager 100 + `session.slice` 100），而容器里的
java 是 0 —— 内核严格按分数选，于是"小但分数高的会话进程"先死。

`roles/earlyoom` 解决的就是**选人**和**优雅退出**（SIGTERM，而不是 SIGKILL）两件事。
它**不创造内存**：内存缺口仍要靠容器 memcg 限额（另一个项目）解决。

## 机制

匹配对象是 `/proc/PID/comm`（进程名，**截断到 15 字节**），不是 cmdline——这一点在
earlyoom 1.9 的 `kill.c` 里是硬编码的，所以 `xdg-desktop-portal` 只以
`xdg-desktop-por` 出现。加名字前先确认真实 comm：

```bash
ps -eo comm | sort -u | grep -E 'clash|mihomo'   # → clash-verge / clash-verge-ser / verge-mihomo
```

| 参数 | 语义 |
|---|---|
| `--ignore '^(...)$'` | **永不进入候选**（不是扣分，是直接跳过） |
| `--avoid '^(...)$'` | `oom_score -= 300`，极端情况下仍可被杀（留安全阀） |
| `--prefer '^(...)$'` | `oom_score += 300`，优先被杀 |
| `--ignore-root-user` | uid 0 一律跳过：dockerd/containerd/Xorg/sshd/NetworkManager/journald/systemd-* |

本机所有内存大户都是 uid 1000/999/1000/7474，所以 root 保护不影响杀大户。

## 阈值

```
-m 10,5      # 可用内存 ≤10% 发 SIGTERM，≤5% 发 SIGKILL
-s 100,100   # 关闭 swap 条件，只看内存
-r 60        # 每分钟一条内存报告
```

百分比的分母是 earlyoom 启动时的 `user mem total`（`MemAvailable + AnonPages`），
本机实测只有 10.2 GiB（zram 里的页算内核内存，不计入），所以 10% ≈ 1.0 GiB。
启动横幅打印的就是实际值：

```
mem total: 15667 MiB, user mem total: 10202 MiB, swap total: 32511 MiB
sending SIGTERM when mem avail <= 10.00% and swap free <= 100.00%,
        SIGKILL when mem avail <=  5.00% and swap free <= 100.00%
```

`-s 100,100` 是刻意的：上游默认要求**内存和 swap 同时**低于阈值才动手。两条理由否掉
swap 条件：

1. Ubuntu 22.04 曾默认 `ManagedOOMSwap=kill`，因频繁误杀 Firefox/VSCode 在
   systemd `249.11-0ubuntu3.4` 里降级为 `auto`（只看内存压力，不看 swap）。
2. 本机的 OOM 报告是 `Free swap = 40kB` / `Total swap = 33291972kB`——swap 只能
   在全局 OOM 已经发生时读到零，它没有任何预警价值。

`MemAvailable` 只统计"可立即释放的"（空闲页 + 收窄后的 file cache/slab），
**不把可换出的 anon 页和剩余 swap 算进去**。所以"内存单条件"意味着宁可杀掉大户，
也不让桌面被换页拖入长时间 thrash。想要相反的取舍就改 `earlyoom_swap_percent` /
`earlyoom_mem_percent`（见下）。

## swap 不受影响

earlyoom 只调 `kill()`。它不执行 `swapon/swapoff`，不改 `vm.swappiness`（由
`roles/kernel` 设为 150），不动 zram（prio 100）和 nvme 分区（prio -1）。装与不装，
内核换页行为完全一致；唯一的"影响"是被杀进程的匿名页被释放，swap 占用随之下降。

## 调参

先测出"桌面开始卡顿"时的可用内存，再把阈值设在它的上方：

```bash
watch -n1 'grep -E "MemAvailable|SwapFree" /proc/meminfo; cat /proc/pressure/memory'
```

| 偏好 | 参数 |
|---|---|
| 桌面响应优先（默认） | `-m 10,5 -s 100,100` |
| 宁可卡也不许误杀 | `-m 5,2 -s 100,100` |
| 让 swap 用到接近枯竭才动手 | `-m 10,5 -s 10,5`（桌面届时通常已无法操作） |

改 `ansible/roles/earlyoom/defaults/main.yml` 里对应的 `earlyoom_*_percent`，再
`ansible-playbook ansible/playbook.yml --tags earlyoom --ask-become-pass`。

## 验证

`tasks/verify.yml` 每次 playbook 运行都会做一次 dry-run 断言（`-m 99,99 --dryrun`
强制每轮选一个受害者但只打日志），只要名单里任何一项被选中就会让 play 失败——这样
应用改名后名单失效会当场暴露，而不是等下一次 OOM。

手工核对同一件事：

```bash
systemctl status earlyoom            # 横幅打印 mem total/user mem total 与 4 个阈值
journalctl -u earlyoom -n 20         # 应有 "Will ignore process names that match regex ..."
cat /proc/$(pgrep -x earlyoom)/oom_score_adj   # -100（upstream unit 自带）
```

`/etc/default/earlyoom` 是 pacman 的 `backup=` 文件：包升级会留下 `.pacnew`，
下一次 playbook 运行会用模板覆盖回受管版本。

## 排障

| 现象 | 检查 |
|---|---|
| 服务起不来 | `journalctl -u earlyoom -b`，多半是正则编译失败（`could not compile regexp`） |
| 名单没生效 | 名字是否超过 15 字节被截断；`ps -eo comm` 的才是真实匹配串 |
| 正则里的 `\.` 消失 | systemd 的 EnvironmentFile 解析会对双引号值做 C 转义，反斜杠会被吃掉；字面点号要写成 `[.]` |
| 直接被杀没收到 SIGTERM | 进程吞掉了 SIGTERM，earlyoom 会在日志里打印 `escalating to SIGKILL after Ns` |
| 记录谁被杀了 | `journalctl -u earlyoom --grep 'sending SIG' -o cat` |
