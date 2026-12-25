# wgn1x

基于 Alpine 的极简 WireGuard 网关 appliance：**全 RAM 运行、配置落盘、CI 构建**。

## 它是什么

- 运行在 NAT 后的内网（如 PVE 虚拟机），以出站 WG 连接接入 VPS hub，不需要动主路由
- 其他 WG peer 经 VPS 中转后，由本盒子的 nft masquerade 落地访问整个内网
- nft 只做 NAT/转发，不做防火墙（内网为可信侧）
- 附带网络工具箱：iperf3/socat/nc/tcpdump/conntrack/ethtool
- 整个 OS 是一个 initramfs，root 为 RAM；配置在独立数据盘（ext4, LABEL=wgdata）

## 快速构建（本地）

```sh
sudo apt-get install -y xorriso grub-pc-bin grub-efi-amd64-bin mtools \
  kmod e2fsprogs cpio xz-utils
sudo ./build.sh
# 产物: out/wgn1x-<ver>-x86_64.iso
```

## CI

push tag `v*` 或手动触发 workflow：构建 → QEMU 冒烟测试（37 项断言）→ Release。

三大支柱全部用**真实流量**验证：

- **wg**：与 CI hub 握手 + iperf3 过隧道 + 重启后自动重握手
- **nft**：LAN 客户端经隧道+转发+masquerade 全链路可达（tcpdump 在客户端侧
  证明源 IP 已伪装、conntrack 有流、反向可达、端到端 iperf3）
- **sshd**：密码认证被拒绝、主机密钥跨重启不变、SFTP 1MiB 上传/下载回环
  sha256 一致

另有 curl 专项（https://ipwho.is 回显公网 IP；从 GitHub API 解析 mihomo
最新 release、下载 linux-amd64-v3 deb 并按 API digest 校验 sha256）和工具
矩阵（socat 中继、nc、ethtool、fsck、DNS、wireguard 模块、wg-quick strip、
crond），见 `scripts/qemu-smoketest.sh`。

CI 拓扑：appliance VM + LAN client VM 通过内核 bridge+tap 互联，WG hub 跑在
runner 上（QEMU socket netdev 存在"连接静默死亡"黑洞，已弃用）。

### 两个构建版本

| | full（engineer tool） | probed（生产） |
|---|---|---|
| 驱动 | 整棵子树白名单，任何 PVE/VMware 都能引导 | core 兜底 + manifest 命中的驱动 |
| ISO / initramfs | ~98 MB / ~76 MB | ~40 MB / ~14 MB |
| 定位 | **工程诊断工具**：探测目标硬件（自带 `wgn1x-probe`）、现场排障、给生产 ISO 打底 | 常驻生产环境：只装目标硬件需要的驱动，内存下限更低 |
| 触发 | `build.yml`（push tag `v*` → Release） | `build-probed.yml`（手动粘贴 manifest → artifact） |

- **baseline**：分支 [`baseline-v0.1.0`](../../tree/baseline-v0.1.0) 冻结了
  full 构建的第一个稳定版
- **probed 实测**（virtio VM）：模块 3776→~210。方法、探测位置选择与回退
  策略见 [docs/probe.md](docs/probe.md)
- 两个版本共用同一套 37+ 项断言的冒烟测试，`wgn1x-probe` 在每个镜像里都有

## 镜像尺寸与内存模型

ISO ≈ 98 MB，解包后 rootfs ≈ 106 MB，构成：

| 部分 | 体积 | 说明 |
|---|---|---|
| 内核模块（lib/modules） | 72.5 MB | mkinitfs 白名单按**整棵子树**收录：drivers 44.5（全部虚拟/物理网卡、SCSI、block）、fs 12.3、net 11.9、crypto 0.8——代价是体积，收益是任意 PVE/VMware 虚拟网卡和存储控制器都能引导 |
| /usr/lib | 23.6 MB | OpenSSL 5.9（curl/wg TLS）、glib 栈 ~7（qemu-guest-agent）、curl 依赖链 ~3.5（brotli/libunistring 等）、libnftables 0.8 等 |
| vmlinuz | 14.7 MB | Alpine linux-lts 内核本体（ISO 内未压缩） |
| 其余 bin/sbin/etc | ~6 MB | busybox、工具本体与配置 |
| GRUB + xorriso 开销 | ~7 MB | BIOS+EFI 双引导 |

**内存为什么"大"**：整个 rootfs 常驻 RAM（tmpfs），内存下限 ≈ **解包后的
rootfs 大小（106 MB）**，而不是压缩 ISO 的 76 MB——xz 解包是一次性全量展开，
没有按需加载。实测 512 MB VM（启动后）：used 33 MB（进程）+ shared 106 MB
（rootfs）+ 内核保留 ~50 MB，available 316 MB。因此：

- **最低 256 MB**：低于此 initramfs 解包阶段即 kernel panic
  "deadlocked on memory"（CI 实测过）
- **推荐 512 MB**：留出 tmpfs 写入（拉 24 MB 文件很平常）、页缓存与 iperf
  峰值的空间

想进一步瘦身：去掉 qemu-guest-agent（省 ~7 MB，但失去 PVE 优雅关机/IP 上报）、
把模块白名单从子树收窄到显式模块列表（rootfs 可降到 ~60 MB，但牺牲引导兼容
鲁棒性）、或自编内核（工程量大）。当前取舍：鲁棒性优先。

## 部署到 PVE

见 [docs/pve-setup.md](docs/pve-setup.md)。

## 日常运维（盒子里）

```sh
wgn1x status    # 总览
wgn1x reload    # 热应用 nft + wg 配置（不断握手）
wgn1x persist   # /etc 配置回写数据盘
wgn1x initdata /dev/vdX   # 首次格式化数据盘并播种
```

改动是否需要重新 build？只有升级工具/内核、改出厂默认值才需要；其余全部走
数据盘配置层。

## 设计文档

见 `wgn1x-design-spec.md`（仓库同级或文档目录）。

## 安全说明

- 控制台（VGA/串口）即信任边界：root 无密码 shell（appliance 惯例，物理/宿主
  访问权限即 root）
- SSH 仅密钥认证，root 密码已锁空
- WG 配置禁止 0.0.0.0/0（这盒子不是路由器）
