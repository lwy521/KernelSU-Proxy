# Concord vs mihomo+tailscaled 资源占用

实测环境：OnePlus PLR110 / Android 17 / aarch64，均为 root 常驻运行。

## 进程与内存

| 方案 | 进程 | RSS |
|---|---|---|
| **旧**：tailscaled + mihomo | 2 个 | tailscaled 44116 kB + mihomo 55260 kB ≈ **97 MB** |
| **新**：concord 单进程 | 1 个 | **57076 kB ≈ 56 MB** |

组网 + 代理 + TUN 三件事合并到一个进程，**省约 41 MB（约 42%）**，进程数 3→2
（`concord` + `ts_mcp_proxy.js`）。

端口反代进程 `ts_mcp_proxy.js` 为 40444 kB，两代方案共用，未变动。

## CPU

concord 在稳态（无大流量）下 20 秒累计 2 ticks ≈ **0.1% CPU**，基本空闲。
上游 README 公布的 Android 基准（对比 FlClash 的 mihomo 核心）为 CPU −31%~−45%，
本地实测与「几乎不占 CPU」的观感一致。

## 其他

| 指标 | concord |
|---|---|
| 线程数 | 20 |
| 打开句柄 | 63 |
| 磁盘占用 | `concord/` 约 64 MB（含二进制 31MB + glibc 5MB + tsnet 16MB + 状态） |

旧方案二进制体积：mihomo 172 MB + native 94 MB（含订阅、geo 数据、备份）。
确认稳定后可删除旧目录再省约 266 MB。

## 结论

单进程架构在这个设备上的收益明确：内存降四成、进程数减少、CPU 空闲态极低。
代价是多带一份 5 MB glibc 运行时（Android 是 bionic，官方只出 glibc 构建）。
