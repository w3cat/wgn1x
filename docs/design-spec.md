# wgn1x 设计规格书
## 基于 Alpine 的极简 WireGuard 网关 appliance（PVE 环境）

> 版本: v1.0 草案 · 2026-12
> 定位: NAT 后侧的专用 WireGuard 出口网关 + 网络工具箱，全 RAM 运行，配置落盘，CI 构建

---

## 1. 使命定义

一台运行在 PVE 8 虚拟机里的极简 Linux，硬件环境为 NAT 后的内网（无法改动主路由）。

**核心任务**（按优先级）：

1. 以**出站连接**方式接入 VPS 上的 WireGuard hub（无需主路由做端口映射）
2. 作为其他 WG peer 访问本内网（192.168.1.0/24）的落地网关
3. nft 在此**只承担 NAT（masquerade）与转发，不承担防火墙**——内网为可信侧，隧道侧限源即可
4. 附带职责：SSH 管理、网络排障工具箱（iperf3 客户端模式测速等）

**数据流**:

```
手机/笔记本 ──wg──▶ VPS (wg hub, 公网唯一入口) ──wg隧道──▶ wgn1x 盒子 ──masquerade──▶ 192.168.1.0/24
```

**关键原理**: WG 连接由盒子主动发起，主路由 NAT 表保持映射；`PersistentKeepalive = 25` 防止映射过期。回程流量经盒子的 masquerade 伪装成 LAN 地址，主路由与内网主机全程无感知。

---

## 2. 系统组成

| 组件 | 选型 | 理由 |
|---|---|---|
| 基础系统 | **Alpine minirootfs**（palen1x 路线）| 4 MB 起步、musl/busybox、apk 生态 |
| 内核 | **Alpine 预编译 linux-lts** + mkinitfs 模块白名单 | v1 不自编内核；白名单=定制驱动的最小成本实现 |
| init | busybox init + 自定义 rcS/inittab | 启动时序完全自控 |
| sshd | **dropbear**（含 scp/dbclient） | 比 openssh 小一个量级，appliance 标准 |
| 防火墙/NAT | nftables（内核 NF_TABLES） | 规则=文本文件，原子替换 |
| WG | wireguard-tools-wg / wg-quick（内核态 WG） | Linux 内核 WG 性能天花板 |

### 工具清单

**核心**（定稿）: wg, nft, iperf3, nc, socat, tcpdump, curl, dropbear

**必补**（排障价值/易漏项）:
- `iproute2`（真 `ip`/`ss`，busybox 阉割版不够用）
- `ethtool`（virtio offload 调优）
- `conntrack-tools`（NAT 排障刚需：`conntrack -L`）
- `ca-certificates`（curl https 必需，最容易漏）
- `e2fsprogs`（至少 e2fsck，数据盘断电自愈保险）

**busybox applet 开启**: ntpd（对时）、crond（定时任务）、syslogd/klogd、mount/blkid、arp/arping/traceroute、watchdog

**明确不加**: bash（用 ash）、openssh-server、systemd、DHCP/DNS 服务端（本盒子不是路由器）

---

## 3. 构建路线

### 路线 A：palen1x 式（v1，推荐起点）

```
minirootfs 解压 → chroot apk 安装 → mkinitfs 模块白名单
→ 整个 rootfs cpio|xz 打成 initramfs → grub 壳 → 可引导镜像
```

- 一个 build.sh 搞定，GitHub Actions 分钟级构建
- 参考底稿: palen1x（骨架）、headscale-os（数据盘/fail-closed/smoketest）

### 路线 B：Buildroot（v2，按需迁移）

- 自定义内核（localyesconfig 采样起步 → menuconfig 做减法 → config 进 git）
- BR2_ROOTFS_OVERLAY 承载配置，S02sysctl 原生处理 sysctl.d
- 产物 15~30 MB，适合追求极致体积时再上
- **迁移原则**: 路线 A 的配置文件与 init 脚本几乎原样可用

### 内核驱动白名单（v1 mkinitfs features.d / v2 编译选项）

```
virtio 全家（blk/net/scsi/console/rng/balloon）
e1000                        # 兜底：PVE 默认网卡模型
ext4                         # 数据盘（根 fs 驱动，绝不能漏）
netfilter + NF_TABLES 全套
WIREGUARD（内置）
AES-NI / ChaCha20 / Poly1305 # WG 数据面加速
SERIAL_8250                  # 串口控制台（调试救命通道）
```

原则：**全部 `=y` 内置**，不搞模块加载；缺失模块的坑（conntrack 依赖等）随之消失。

---

## 4. RAM 运行与配置持久化

### 启动时序（严格按序，全自动）

```
① initramfs 解压 → busybox init
② S01: 挂数据盘（blkid 找 LABEL=wgdata，datawait 兜底慢盘）
       └─ 失败 → 走镜像出厂默认，明确记录（fail-safe 降级，不挡开机）
③ S02: 应用配置 overlay → 网络起（静态 IP，失败回退 DHCP）
④ S03: sysctl -p → nft -f → wg-quick up wg0 → dropbear
⑤ wg 出站连接自动建立（keepalive 25s 兜底）
```

### 三层分离（改动是否需要 rebuild 的判据）

| 层 | 内容 | 改动方式 |
|---|---|---|
| 代码层（initramfs 镜像） | 内核+工具+出厂默认配置 | ✅ 重新 build（仅限升级/加工具/改默认值） |
| 配置层（数据盘） | 生产配置 | 改文件，多数热生效，**不 build** |
| 运行层（RAM） | 连接状态、临时文件 | 重启即清，无需管理 |

### 持久化路径（数据盘 ext4，LABEL=wgdata）

```
/etc/wireguard/       # wg0.conf + 私钥 —— pull 模式（真源在数据盘）
/etc/dropbear/        # host key 必须持久化，否则每次重启指纹变
/etc/network/         # 静态 IP + resolv.conf
/etc/sysctl.d/        # 10-forward.conf（可镜像内置）+ 20-tuning.conf
/etc/nftables.d/      # 规则 —— push 模式（热改 + persist 回写）
```

**双模式约定**: 密钥类（wg 私钥、host key）= pull，数据盘为真源；规则类（nft、sysctl tuning）= push（编辑 /etc 后 `persist` 回写）。

### 热更新（不重启、不 build）

```sh
wg syncconf wg0 <(wg-quick strip wg0)   # WG 热更新，不断握手
nft -f /etc/nftables.d/rules.nft        # nft 原子替换，连接状态保留
```

---

## 5. 配置内容定稿

### 5.1 wg0.conf（盒子侧）

```ini
[Interface]
Address = 10.10.0.2/24
PrivateKey = <box-priv>
PostUp = nft -f /etc/nftables.d/rules.nft

[Peer]
PublicKey = <vps-pub>
Endpoint = <vps公网IP>:51820
AllowedIPs = 10.10.0.0/24
PersistentKeepalive = 25
```

### 5.2 nft 规则（NAT 为主，非防火墙）

```nft
table inet wg {
  chain forward {
    type filter hook forward priority 0; policy accept;
    iifname "wg0" oifname "eth0" accept
    iifname "eth0" oifname "wg0" ct state established,related accept
  }
  chain postrouting {
    type nat hook postrouting priority 100; policy accept;
    iifname "wg0" oifname "eth0" masquerade
  }
}
```

注意: VPS 侧不做 SNAT，包保持隧道源 IP 到盒子，由盒子统一 masquerade，保证路径对称。

### 5.3 sysctl

```sh
# 10-forward.conf（行为定义，可镜像内置）
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 0      # 非对称路径必需，wg-quick 官方要求
net.ipv4.conf.default.rp_filter = 0

# 20-tuning.conf（可数据盘覆盖）
net.netfilter.nf_conntrack_max = 262144
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
```

加载顺序: 挂盘 → overlay → sysctl → nft → wg（sysctl 必须在 nft/wg 之前）。

### 5.4 网络（静态 IP 为主）

```
# /etc/network/interfaces（OpenRC）或 init 内手工 ip 命令（自定义 init）
iface eth0 inet static
    address 192.168.1.2/24
    gateway 192.168.1.1
```

- 静态失败自动回退 DHCP（学 headscale-os：保联不保死）
- DHCP 模式需 initramfs 内含 `/usr/share/udhcpc/default.script`
- 接口名 eth0 稳定（Alpine mdev 不改名）

### 5.5 sshd（dropbear）

- 密钥登录 only，host key 持久化到数据盘
- 监听范围：LAN 地址 + 隧道地址（可选仅隧道）

---

## 6. PVE 性能配置

| 项 | 配置 | 理由 |
|---|---|---|
| CPU 类型 | **host** | 透传 AES-NI/AVX2，WG ChaCha20 加解密的关键 |
| 网卡 | virtio-net（e1000 兜底驱动已备） | 性能主力 |
| 磁盘 | 数据盘 virtio-blk 或 virtio-scsi | 与内核白名单对应 |
| 内存 | 512 MB（RAM 系统实际 ~50 MB） | 余量给 iperf3 压测与 conntrack 表 |
| 自启 | `qm set <vmid> -onboot 1` + 启动延迟 | 断电恢复链路 |
| 固件 | SeaBIOS（默认） | 不依赖 UEFI |
| 每次启动后 | `ethtool -K eth0 gro on gso on tso on`（确认默认开启） | 吞吐基线 |

**不用 swap**（RAM appliance 加 swap 即放弃全部收益）。

---

## 7. CI：GitHub Actions 构建 + 测试

### 构建流水线

```
push tag → build.sh（minirootfs + apk + mkinitfs + cpio/xz + grub）
→ 产物: wgn1x-<ver>-x86_64.iso / .img.gz + SHA256 → Release
```

### 测试（学 headscale-os 的 smoketest 模式）

QEMU 启动构建产物，逐项断言：

- [ ] rootfs 为 tmpfs（RAM 运行成立）
- [ ] 数据盘按卷标挂载成功；无数据盘时走出厂默认且日志说明
- [ ] dnsmasq/odhcpd 等明确不存在（攻击面断言）
- [ ] `sysctl net.ipv4.ip_forward` == 1
- [ ] `nft list ruleset` 含 masquerade 链
- [ ] `wg show` handshake 成功（QEMU 网络模拟 VPS peer）
- [ ] dropbear 可登录（密钥）
- [ ] iperf3 可执行并完成一次自测
- [ ] 配置文件加载前校验（`wg-quick strip` / `nft -c -f`），坏配置整份拒绝并写诊断路径

---

## 8. 抗断电与高可靠

### 断电恢复链路（全自动，目标 <60 秒）

1. PVE 自启 VM（onboot）→ 从本地盘/ISO 引导 initramfs（几秒）
2. 数据盘 ext4 日志自动回放（可选 `e2fsck -p` 保险）
3. 拉取配置 → 服务按序拉起 → WG 出站重连

### 可靠性设计清单

- **降级路径**: 数据盘缺失/损坏 → 出厂默认照常起服务（fail-safe，不是 fail-stop）
- **fail-closed 分级**: 密钥缺失 → 对应服务拒启并写诊断；规则语法错误 → 整份拒绝绝不部分应用
- **配置防呆**: 应用层拒绝明显危险配置（如 AllowedIPs=0.0.0.0/0）
- **日志分级落盘**: RAM 实时 + 每 15 分钟批量刷盘，警告/错误 10 秒内落盘；保留上限自限（200 MB 或盘 1/4，删最旧）——appliance 日志永不失控
- **改动必持久**: push 模式配 `persist` 命令 + crond 定时兜底
- **版本纪律**: 镜像版本（git tag）与配置版本解耦；镜像只动"代码层"
- **保底**: CI 产物旁始终保留一份未裁剪完整内核/镜像供 panic 时替换排查

### 演练验收（交付前必做）

`qm stop`（模拟断电硬停）→ `qm start` → 60 秒内外部 ping 盒子、`wg show` handshake、访问 LAN 服务全部通过。

---

## 9. 运维模型

| 操作 | 方式 |
|---|---|
| 改 wg peer / nft 规则 / sysctl | 编辑 → 热更新 → persist 回写（秒级） |
| 改静态 IP / host key | 改数据盘 → 重启生效 |
| 升级工具/内核 | 改版本号 → CI rebuild → 测试 VM 验证 → 换镜像重启 |
| 数据盘丢失 | prepare-data-disk.sh 重建 + 从 git/备份恢复密钥 |
| 整机重建 | 镜像 + 数据盘 = 全部，10 分钟级 |

---

## 10. 路线图

1. **v0（验证）**: PVE 里先用 OpenWrt x86 initramfs 或 Alpine data 模式跑通业务逻辑（VPS 中转、masquerade、peer 访问内网）——业务正确性优先
2. **v1（自制）**: palen1x 路线出第一版镜像，本地/CI 构建跑通，smoketest 全绿
3. **v2（打磨）**: 体积/内核裁剪（localyesconfig）、Buildroot 迁移评估、iperf3 压测基线（TCP 多流 + UDP 丢包双指标）
4. **v3（加固）**: 固件签名、原子更新（学 Coyote 4）——仅当多台部署时投入

---

## 附: 相关项目速查

| 项目 | 借鉴点 |
|---|---|
| palen1x | build.sh 骨架（minirootfs→initramfs→ISO）|
| headscale-os | 数据盘卷标+datawait、fail-closed 分级、smoketest 断言、日志分级落盘、拉取式配置 |
| Coyote Linux 4 | squashfs 只读固件、签名与原子回滚（v3 阶段）|
| r2s-router | 裁剪内核 defconfig + config.patch 的版本化方式 |
| wireguard-initramfs | initramfs 内拉起 WG 的时序经验 |
