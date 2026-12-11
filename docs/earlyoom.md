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
-m 8,4       # 可用内存 ≤8% 发 SIGTERM，≤4% 发 SIGKILL
-s 20,8      # 剩余 swap ≤20% 才配合出手
-r 60        # 每分钟一条内存报告
```

百分比的分母是 earlyoom 每轮重算的 `user mem total`（`MemAvailable + AnonPages`，
zram 里的页算内核内存、不计入），本机在 10.8–14.5 GiB 之间浮动，所以 8% ≈ 0.9–1.2 GiB。
启动横幅打印的就是实际值：

```
mem total: 15666 MiB, user mem total: 14504 MiB, swap total: 32510 MiB
sending SIGTERM when mem avail <=  8.00% and swap free <= 20.00%,
        SIGKILL when mem avail <=  4.00% and swap free <=  8.00%
```

**swap 条件必须开着。** 上游语义是「内存**和** swap 同时低于阈值才动手」；
2026-12-11 之前这里是 `-s 100,100`（条件关闭），于是变成「MemAvailable 一低就杀」。
问题在于 `MemAvailable` **不把可换出的 anon 页算进去**：zram 还有 28 GiB 空闲时它
照样会报到 9%，而 9% 在任何一台开着 zram 的机器上都是日常波动。代价见下一节。

20/8 是按 zram 的物理成本推的：22.9 GiB 设备是**压缩后**上限，本机压缩比 3.2，
写满 80% 意味着 5–6 GiB 物理内存已经被压缩器吃掉——那才是山穷水尽；
NVMe 上的 8.8 GiB 分区（prio -1）到那一步都还没轮到。要更早动手就调高 20。

## 误杀事件：Chrome 的标签页（2026-12-07 → 12-11）

`-m 10,5 -s 100,100` + `--prefer chrome` 的组合，在这几天里造成的实测后果：

| 项 | 数量 | 证据 |
|---|---|---|
| SIGTERM / SIGKILL | 340 / 5 | `journalctl -u earlyoom` |
| 其中 `chrome` | **155**（renderer 100、gpu 30、utility 24、主进程 1） | 同上 |
| 低内存发作 | 16 次 / 4.5 天 | 同上 |
| Chrome 是第一个被杀的 | 15/16 次；其中 9 次整场只杀 Chrome | 同上 |
| 触发时的实测水位 | MemAvailable **0.86–1.15 GiB**，swap free **27–29 GiB（85–90%）** | 每次 `low memory!` 上一行 |
| 内核 OOM | **0 次**（12/03 至今） | `journalctl -k` |

**三重叠加把浏览器钉在了第一位：**

1. `-s 100,100`：只看内存，见上。
2. Chrome 自己给 renderer 设 `oom_score_adj=+300`（GPU `+200`），systemd 的 app.slice
   再加 100。
3. `--prefer` 里的 `chrome` 再加 300。

结果是 renderer 分数 **1168**，而真正吃内存的 `java`(Elasticsearch) 只有 **980**、
`compile` 998 —— 被杀的是 60–220 MiB 的标签页，留下的是 1–5 GiB 的 ES。
9 次「只杀 Chrome 就恢复」正说明杀错了对象：一堆 renderer 加起来才回收 ~1 GiB。

**SIGTERM 对 renderer 不是优雅退出**：每杀一个 renderer 就有一个标签变成
「Aw, Snap!」页（100 次）；GPU 进程被杀 30 次（加速重置）；主进程还会在 renderer
批量消失后踩到 `CHECK` 自杀（SIGTRAP，5 次 `coredumpctl` 记录，全部落在风暴开始后
1–35 秒）。Crashpad 转储频率：9/22–12/02 共 5 个，12/09–12/11 **3 天 5 个**。

修复（同一提交）：`chrome`/`chromium`/`firefox`/`msedge` 从 `--prefer` 移到
`--avoid`（−300），swap 条件恢复为 20/8。按现在的观测，那 16 次发作
**一次都不会触发**（swap 空闲始终 ≥84%）——这正是期望：桌面卡一下，比丢 20 个
标签页便宜。真到 swap 也见底时，earlyoom 仍然会按 −300 之后的分数动手（安全阀）。

教训：`--prefer` 只能放「重启代价低于内存占用代价」的东西。浏览器不是——
它的 renderer 自带 +300，`--prefer` 等于把它从「最先」变成「唯一」。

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
| 默认：桌面响应与数据都不牺牲 | `-m 8,4 -s 20,8` |
| 宁可卡也不许误杀 | `-m 5,2 -s 10,5` |
| 更早出手（机器彻底卡死前） | `-m 10,5 -s 30,15` |

判据不是「看起来还剩多少内存」，而是 `/proc/pressure/memory` 的 `full avg10`：
它长期 >20 才是真的在 thrash，否则杀掉的东西只是白白牺牲。

改 `ansible/roles/earlyoom/defaults/main.yml` 里对应的 `earlyoom_*_percent`，再
`ansible-playbook ansible/playbook.yml --tags earlyoom --ask-become-pass`。

## 验证

`tasks/verify.yml` 每次 playbook 运行都会做一次 dry-run 断言（`-m 99,99 --dryrun`
强制每轮选一个受害者但只打日志）。两条不变式，因为两个名单语义不同：

1. `--ignore` 命中项**永不被选中**（硬断言，名单就是「永不」）；
2. **只要有 `--prefer` 命中项活着，`--avoid` 命中项就不能被选中**
   （`+300` 必然压过 `-300`）。`--avoid` 单独出现时不断言：只剩被保护进程时
   `-300` 仍是最高分，earlyoom 会动手——那是安全阀，也是 Chrome 作为最后手段
   仍可能被杀的路径。

两个名单任一项改名失效，play 会当场失败，而不是等下一次 OOM。

手工核对同一件事：

```bash
systemctl status earlyoom            # 横幅打印 mem total/user mem total 与 4 个阈值
journalctl -u earlyoom -n 20         # 应有 "Will ignore process names that match regex ..."
cat /proc/$(pgrep -x earlyoom)/oom_score_adj   # -100（upstream unit 自带）
```

`/etc/default/earlyoom` 是 pacman 的 `backup=` 文件：包升级会留下 `.pacnew`，
下一次 playbook 运行会用模板覆盖回受管版本。

## 上限：杀人是最后手段

earlyoom 只决定「杀谁」，不创造内存。本机真正的问题是三个常驻大户没有 cgroup 上限
（`MemoryMax=infinity`）：Elasticsearch `java` 1 GiB 起、`dmserver` 993 MiB（root，
被 `--ignore-root-user` 保护，永远不会被杀）、`mysqld` 612 MiB。给它们设
`MemoryHigh`/`MemoryMax`，把重构建放进 `systemd-run --scope -p MemoryMax=6G`，
回收就发生在 cgroup 内部，不会升级成全局压力——那时 earlyoom 一次都不会出手。

## 排障

| 现象 | 检查 |
|---|---|
| 服务起不来 | `journalctl -u earlyoom -b`，多半是正则编译失败（`could not compile regexp`） |
| 名单没生效 | 名字是否超过 15 字节被截断；`ps -eo comm` 的才是真实匹配串 |
| 正则里的 `\.` 消失 | systemd 的 EnvironmentFile 解析会对双引号值做 C 转义，反斜杠会被吃掉；字面点号要写成 `[.]` |
| 直接被杀没收到 SIGTERM | 进程吞掉了 SIGTERM，earlyoom 会在日志里打印 `escalating to SIGKILL after Ns` |
| 记录谁被杀了 | `journalctl -u earlyoom --grep 'sending SIG' -o cat` |
