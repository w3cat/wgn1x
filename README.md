# wgn1x

**专为"藏在 NAT 后面"设计的极简 WireGuard 网关 appliance —— 全 RAM 运行 · 配置落盘 · CI 真实流量守护 · 阿里系构建链**

基于 [**Alpine minirootfs**](https://alpinelinux.org) 打造，整个 OS 就是 initramfs：`root = RAM`，所有配置在独立数据盘（`LABEL=wgdata`，ext4）。断电重启后从 ISO 全新引导、配置自动恢复，**为"盒子永远在线"而生**。

[![Latest Release](https://img.shields.io/github/v/release/w3cat/wgn1x?style=flat-square)](https://github.com/w3cat/wgn1x/releases)
[![Build](https://img.shields.io/github/actions/workflow/status/w3cat/wgn1x/build.yml?branch=main&style=flat-square&label=CI)](https://github.com/w3cat/wgn1x/actions/workflows/build.yml)
[![Smoke](https://img.shields.io/badge/smoke-38%20assertions-brightgreen?style=flat-square)](scripts/qemu-smoketest.sh)
[![License](https://img.shields.io/badge/license-internal-lightgrey?style=flat-square)](#安全声明)

[功能亮点](#-功能亮点) · [两个镜像](#-两个镜像版本) · [快速上手](#-快速上手pve) · [配置修改](#-配置修改速查) · [按需构建](#-按需构建probed)

---

## ✨ 功能亮点

### 1. NAT 后的 WireGuard 网关——不动主路由

- **出站拨号接入 VPS hub**：盒子主动连出（`PersistentKeepalive = 25` 保活穿透 NAT），主路由零改动、不开端口映射
- **全内网落地**：其它 WG peer 经 VPS 中转后，由盒子的 nft masquerade 落地访问整个内网——从外面像"在家"一样访问 `192.168.x.x`
- **拓扑自适应**：masquerade 用 `oifname != "wg0"` 匹配出口，单网卡、双网卡（专用 LAN 口）布局同一套规则
- **只做 NAT + 转发，不做防火墙**：内网是可信侧，规则不到 30 行，一眼看懂

### 2. 全 RAM 运行 + 配置落盘——断电无忧

- **RAM 即系统**：没有磁盘系统可损坏；断电 = 直接拔线，上电 5 秒全新引导
- **数据盘只存配置**：wg 密钥、公钥、nft 规则、网络参数、主机指纹（`~64 MB` 足够）
- **三重 fail-safe**（写死在 rcS 里）：数据盘丢失 → 出厂默认启动不挡 boot；密钥坏 → 跳过该服务大声报错；规则语法错 → 整文件拒绝绝不半套生效
- **sshd 主机密钥跨重启不变**：首次启动自动落盘（CI 有专门断言）

### 3. 三大支柱全部真实流量验证，不是"配置文件在就算过"

CI 里 38 项断言，wg / nft / sshd 各自有真刀真枪的证明：

| 支柱 | CI 怎么验 |
|---|---|
| **wg** | 与 runner 上的真 hub 握手 → iperf3 过隧道跑流量 → 重启后自动重握手 |
| **nft** | LAN 客户端经隧道+转发+masquerade 全链路可达；客户端侧 tcpdump 证明源 IP 已伪装；conntrack 有流；反向可达 |
| **sshd** | 密码认证被拒（key-only 强制）；主机指纹跨重启不变；SFTP 1 MiB 上传下载 sha256 三方一致 |

另有 curl 专项（[ipwho.is](https://ipwho.is) 回显公网 IP；从 GitHub API 解析 mihomo 最新版、下载 deb 并按 digest 校验 sha256）与工具矩阵（socat 中继 / nc / ethtool / fsck / DNS / wireguard 模块 / wg-quick strip / `wgn1x-probe`），全部在 [scripts/qemu-smoketest.sh](scripts/qemu-smoketest.sh) 可审计。

### 4. 自带运维 CLI 与探测工具

- **`wgn1x`**：`status` 总览 / `reload` 热应用（不断握手）/ `persist` 回写 / `logsync` 日志落盘 / `initdata` 数据盘初始化
- **`wgn1x-probe`**：零依赖硬件探测，输出 modalias manifest——full 镜像当 engineer tool 用，probed 镜像按它构建

---

## 📦 两个镜像版本

| | **full**（engineer tool） | **probed**（生产） |
|---|---|---|
| 内核驱动 | 整棵子树白名单，任何 PVE/VMware 都能引导 | core 兜底 + manifest 命中的驱动 |
| ISO / initramfs | ~98 MB / ~76 MB | **~40 MB / ~14 MB** |
| 定位 | 探测目标硬件、现场诊断、给生产 ISO 打底 | 常驻生产环境，内存下限更低 |
| 触发 | push tag `v*` → Release | 手动粘贴 manifest → artifact |
| 内存下限 | 256 MB（推荐 512 MB） | 同比例下降 |

> **baseline**：[`baseline-v0.1.0`](../../tree/baseline-v0.1.0) 冻结了 full 构建的第一个稳定版。两个版本共用同一套 38 项断言的冒烟测试。

---

## 🚀 快速上手（PVE）

1. **下载 ISO 并注入生产配置**：[Releases](https://github.com/w3cat/wgn1x/releases) 的 ISO 默认**惰性**（无 ssh 公钥、wg fail-closed——公开分发的东西不该能直接接入你的网络）。在任意 Linux 上注入后使用：

   ```sh
   apt install xorriso cpio xz-utils grub-pc-bin grub-efi-amd64-bin mtools
   mkdir prod.d
   cp 我的盒子-wg0.conf prod.d/wg0.conf                    # 真实 wg 配置
   cat ~/.ssh/id_ed25519.pub > prod.d/authorized_keys      # 你的公钥
   scripts/inject-iso.sh -i wgn1x-vX.iso -o wgn1x-prod.iso -c prod.d
   ```
2. **建 VM**：2 核（`host` 型）· 512 MB · SeaBIOS · 一块 64 MB 数据盘（裸盘即可）· 网卡桥接内网；详细参数与调优见 [docs/pve-setup.md](docs/pve-setup.md)
3. **首次开机走控制台**（PVE noVNC，root 免密即信任边界）：

   ```sh
   wgn1x initdata /dev/vdb                                              # 初始化数据盘
   echo 'ssh-ed25519 AAAA... you@laptop' > /media/data/ssh/authorized_keys
   vi /etc/wireguard/wg0.conf                                           # 未注入时在此填 VPS hub 的公钥/地址
   wgn1x reload && wgn1x persist && reboot                              # 之后全程 SSH
   ```

4. **VPS hub 侧加 peer**（`wg set wg-hub peer <盒子公钥> allowed-ips 10.10.0.2/32,192.168.100.0/24`）
5. 验证：从任意外部 peer `ping 192.168.100.1` → 通即整条隧道+NAT 打通

---

## 🔑 配置修改速查

| 想改什么 | 文件 | 生效方式 |
|---|---|---|
| SSH 公钥 | 数据盘 `ssh/authorized_keys` | 同步到 `/root/.ssh` 即时生效 |
| WG peer / 密钥 / Endpoint | `/etc/wireguard/wg0.conf` | `wgn1x reload && wgn1x persist` |
| WG 隧道地址 | 同上 `[Interface] Address` | **需重启**（syncconf 不管地址路由） |
| nft / NAT 规则 | `/etc/nftables.d/rules.nft` | `wgn1x reload && wgn1x persist` |
| IP / 网关 / DNS / NTP | `/etc/wgn1x/network.conf` | 重启（rcS 启动期读取） |
| 内核参数 | `/etc/sysctl.d/20-tuning.conf` | `sysctl -p` 即时，重启持久 |
| **烧进 ISO 的出厂配置** | `scripts/inject-iso.sh`（构建后注入，生产推荐）或仓库 `resources/`（自建时构建前修改） | CI 的 ISO 惰性：无公钥、wg fail-closed；出厂打底 → 数据盘覆盖 → `persist` 回写，三层保留修改能力 |

配置优先级：**数据盘 > ISO 出厂默认**；盘丢了就用出厂默认引导（wg 为 CHANGE-ME 时 fail-closed 不启动）。

完整字段说明、固化公钥的三种用法、换钥匙防锁死流程、灾备手册 → **[docs/operations.md](docs/operations.md)**

---

## 🧪 CI 与质量

- 两条流水线：[`build.yml`](.github/workflows/build.yml)（full，push tag 出 Release）/ [`build-probed.yml`](.github/workflows/build-probed.yml)（probed，手动 dispatch）
- QEMU 拓扑：appliance VM + LAN client VM 经**内核 bridge+tap** 互联，WG hub 跑在 runner 上——弃用 QEMU socket netdev（存在"连接静默死亡"黑洞）
- 每次构建冒烟 50 断言（含**无数据盘 factory 引导**：惰性、fail-closed；以及 **inject-iso.sh 注入端到端**：注入 → 无盘引导 → 公钥 SSH 登录 → wg 启动），失败自动上传串口日志做尸检

---

## 📚 文档

| 文档 | 内容 |
|---|---|
| [docs/pve-setup.md](docs/pve-setup.md) | PVE 部署参数、内存模型、断电演练 |
| [docs/operations.md](docs/operations.md) | 配置修改全手册：公钥 / wg / nft / 网络 / 灾备 |
| [docs/probe.md](docs/probe.md) | 按需构建：探测方法、manifest 格式、回退策略 |
| [docs/design-spec.md](docs/design-spec.md) | 设计规范（三层模型 / boot 链 / fail-safe 哲学） |

---

> **安全声明**：本盒子面向自有内网使用。控制台（VGA/串口）即信任边界——root 无密码 shell 是 appliance 惯例，拿到宿主/物理访问权即等于 root；SSH 仅密钥认证、root 密码锁空；WG 配置禁止 `0.0.0.0/0`（它不是路由器）。
