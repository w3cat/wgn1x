# wgn1x 在 Proxmox VE 8 上的部署手册

## 0. 前置条件

- PVE 8.x 宿主机
- `wgn1x-<ver>-x86_64.iso`（从 GitHub Release 下载，或本地 `./build.sh` 构建）
- 一台 VPS 作为 WG hub（公网 IP）
- 网络拓扑假设：内网 192.168.1.0/24，盒子计划固定为 192.168.1.2

---

## 1. 上传 ISO

PVE Web UI → 本地存储 (`local`) → ISO Images → Upload，
选择 `wgn1x-<ver>-x86_64.iso`。

或宿主机命令行：

```sh
cd /var/lib/vz/template/iso
wget https://github.com/<you>/wgn1x/releases/download/v0.1.0/wgn1x-20261224-x86_64.iso
```

---

## 2. 创建虚拟机

Web UI 或命令行（`qm`），关键参数：

| 项 | 值 | 说明 |
|---|---|---|
| VM ID | 如 110 | |
| OS Type | Linux 6.x - 2.6 Kernel | |
| 固件 | **SeaBIOS**（默认） | v1 不支持 UEFI |
| CPU | **1~2 核, 类型 host** | host 透传 AES-NI/AVX2，WG 吞吐关键 |
| 内存 | 512 MB | 整个 rootfs（~106 MB）常驻 RAM tmpfs，实测启动后 used+shared ≈ 140 MB，available ≈ 316 MB。**最低 256 MB**——低于此 initramfs 解包阶段即 kernel panic "deadlocked on memory"。内存模型与镜像构成详见 README |
| 硬盘 0 | **不需要系统盘** | 整个 OS 在 RAM |
| 硬盘 1 | 1 GB virtio（同一存储） | 数据盘（配置/日志/密钥） |
| 网卡 | virtio, 桥接 `vmbr0`（LAN 侧） | |
| 引导顺序 | **cdrom 第一，磁盘第二** | 每次开机从 ISO 引导 RAM 系统 |

命令行版：

```sh
qm create 110 --name wgn1x --memory 512 --cores 2 --cpu host \
  --ostype l26 --bios seabios --net0 virtio,bridge=vmbr0 \
  --ide2 local:iso/wgn1x-v1.0-x86_64.iso,media=cdrom \
  --boot order='ide2;scsi0'
qm set 110 --scsihw virtio-scsi-single
qm set 110 -sata0 local-lvm:1,ssd=1      # 数据盘 1GB
qm config 110
```

> ISO 也可以挂 IDE/SCSI/SATA，按你的 PVE 存储类型调整；关键是 `boot order`。

---

## 3. 首次启动 + 初始化数据盘

1. 启动 VM，打开控制台（noVNC 或串口均可，两种都有输出）
2. 引导后看到 `[wgn1x] boot complete (data_disk=no)`——数据盘还没格式化，
   走的是出厂默认（静态 IP 192.168.1.2）
3. 控制台直接回车登录 root（控制台即信任边界，无密码）

```sh
# 确认数据盘设备名（通常是 /dev/vdb）
ls /dev/vd*
# 格式化 + 播种（会要求输入 yes 确认）
/usr/bin/wgn1x initdata /dev/vdb
# 灌入你的 SSH 公钥（从你工作站的 ~/.ssh/id_ed25519.pub 内容）
cat > /media/data/ssh/authorized_keys   # 粘贴公钥内容，Ctrl-D 结束
reboot
```

4. 重启后确认：`[wgn1x] boot complete (data_disk=yes)`，
   dropbear 已启动（key-only）。

---

## 4. 配置 WireGuard（三个密钥的来源）

在你自己的工作站上生成全部密钥：

```sh
# 盒子的私钥/公钥
wg genkey | tee box.priv | wg pubkey > box.pub
# 也可以直接在盒子上: wg genkey | tee /etc/wireguard/box.priv | wg pubkey
```

### 4.1 盒子侧 wg0.conf

SSH 到盒子（首次控制台登录后先把公钥放好，或者直接控制台操作）：

```sh
# ssh root@192.168.1.2
vi /etc/wireguard/wg0.conf
```

```ini
[Interface]
Address = 10.10.0.2/24
PrivateKey = <box.priv 的内容>
ListenPort = 51820

[Peer]
PublicKey = <vps hub 的公钥>
Endpoint = <VPS公网IP>:51820
AllowedIPs = 10.10.0.0/24
PersistentKeepalive = 25
```

应用并落盘：

```sh
wgn1x reload     # nft + wg 热应用；含 CHANGE-ME 时会被拒绝
wgn1x persist    # 回写数据盘
```

### 4.2 VPS hub 侧 `/etc/wireguard/wg0.conf`

```ini
[Interface]
Address = 10.10.0.1/24
ListenPort = 51820
PrivateKey = <hub.priv>

# wgn1x 盒子
[Peer]
PublicKey = <box.pub>
AllowedIPs = 10.10.0.2/32, 192.168.1.0/24   # 声明盒子身后藏着内网段

# 你的手机/笔记本
[Peer]
PublicKey = <phone.pub>
AllowedIPs = 10.10.0.3/32
```

VPS 上开启转发：`sysctl -w net.ipv4.ip_forward=1`（写入
`/etc/sysctl.d/`），**不要在 VPS 上对 192.168.1.0/24 做 SNAT**——回程由
盒子统一 masquerade。

### 4.3 手机/笔记本客户端

```ini
[Interface]
Address = 10.10.0.3/24
PrivateKey = <phone.priv>

[Peer]
PublicKey = <hub.pub>
Endpoint = <VPS公网IP>:51820
AllowedIPs = 10.10.0.0/24, 192.168.1.0/24
```

---

## 5. 验证清单

按序排查（哪一步断，问题在哪一段）：

```sh
# 盒子上
ping 10.10.0.1            # 隧道通
wg show                   # latest handshake 存在
nft list ruleset          # masquerade 规则就位
sysctl net.ipv4.ip_forward   # = 1

# 手机（关 WiFi 用流量）连 WG 后
ping 10.10.0.1            # 到 hub
ping 10.10.0.2            # 穿隧道到盒子
curl http://192.168.1.x:端口   # 访问内网服务
```

iperf3 压测（盒子作客户端）：

```sh
# VPS: iperf3 -s
iperf3 -c 10.10.0.1 -P 4 -t 10    # TCP 多流
iperf3 -c 10.10.0.1 -u -b 0 -t 10 # UDP 看丢包（区分加密瓶颈 vs 链路丢包）
```

---

## 6. 抗断电演练（交付前必做）

```sh
qm stop 110            # 相当于硬断电
qm start 110
# 60 秒内：控制台出现 boot complete (data_disk=yes)
# 外部 ping 192.168.1.2 通，wg show handshake 恢复，内网服务可达
```

同时确认 PVE 侧 `qm set 110 --onboot 1`（宿主机断电重启后 VM 自启）。

---

## 7. 日常运维

| 操作 | 命令 |
|---|---|
| 改 nft 规则 / wg peer | 编辑 `/etc/...` → `wgn1x reload` → `wgn1x persist` |
| 改静态 IP | 编辑 `/etc/wgn1x/network.conf` → `wgn1x persist` → 重启 |
| 查状态 | `wgn1x status` |
| 看历史日志 | `/media/data/log/messages.log`（保留上限 50 MB 自转） |
| 升级镜像 | CI 出新 ISO → 替换 ISO 文件 → 重启（配置在数据盘，无感） |
| 数据盘损坏重建 | `wgn1x initdata /dev/vdb` + 恢复密钥（备份保存在别处） |

> 兜底保障：Release 的 ISO 默认**惰性**（无 ssh 公钥、wg fail-closed），生产使用前
> 用 `scripts/inject-iso.sh` 把你的 wg0.conf + 公钥注入成生产 ISO（见
> `docs/operations.md`「出厂层」）。注入后即使数据盘彻底丢失，ISO 单独引导
> 仍可用固化的公钥 SSH 进去重建数据盘。

> 重要习惯：凡在 `/etc` 下改过东西，随手 `wgn1x persist`；crond 每 15 分钟
> 会同步日志，但配置文件没有定时回写（防止半成品配置被固化）。
