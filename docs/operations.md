# 配置与运维手册

wgn1x 的配置分**三层**：**出厂层**（构建时固化进 ISO，`resources/` → 镜像内 `/etc`）、**持久层**（数据盘 `LABEL=wgdata`，ext4）、**RAM 生效层**（`/etc`，开机合成）。开机时的合成规则：

```
出厂配置打底 → 数据盘逐目录/逐文件覆盖（盘里有就用盘里的）→ wgn1x persist 可随时回写覆盖
```

即：**先看盘里的，没有（或盘根本不在）就用 ISO 固化的**，且三层都保留修改能力。改配置的通用节奏：

```
改 /etc（或直接改数据盘）→ wgn1x reload（热应用）→ wgn1x persist（回写数据盘）
```

> 三条 fail-safe 铁律（rcS 实现）：数据盘丢失/损坏 → 出厂默认启动，绝不挡 boot；
> 密钥材料有问题 → 跳过该服务并大声记日志；规则语法错误 → 整个文件拒绝，绝不半套生效。

## 数据盘结构

```
/media/data/
├── etc/
│   ├── wireguard/wg0.conf          # WG 配置（出厂含 CHANGE-ME 占位）
│   ├── dropbear/                   # sshd 主机密钥（首次启动自动落盘，跨重启指纹不变）
│   ├── nftables.d/rules.nft        # nft 规则（可整体覆盖出厂版）
│   ├── sysctl.d/20-tuning.conf     # 内核参数（ip_forward 的 10-forward.conf 是出厂固定项）
│   └── wgn1x/network.conf          # 网络/NTP 配置
├── ssh/authorized_keys             # sshd 公钥清单（没有此文件时回退 ISO 固化公钥）
└── log/messages.log                # crond 定期 logsync 的系统日志（50 MB 上限）
```

开机时 rcS 按固定顺序：挂载数据盘 → 逐目录覆盖 `/etc` → 装公钥 → 配网络 → sysctl → nft → wg → dropbear → NTP/crond。

## 出厂层：CI 的 ISO 是惰性的，生产前注入

**CI 构建（Release 里的 ISO）默认是惰性的**：仓库不含任何真实凭据——
`resources/ssh/authorized_keys` 只有示例占位（实际不烧入），`wg0.conf` 保持
`CHANGE-ME` 占位。所以 Release ISO 直接引导：

- **ssh 进不去**（dropbear 只收密钥，而镜像里没有任何公钥，只剩控制台）
- **wg 起不来**（rcS 看到 CHANGE-ME 直接 fail-closed 不启动，CI 每次都验证这条）

这正是设计意图：CI 用测试密钥（经数据盘注入，不进仓库）通过全部断言，
而**任何人都不能拿公开分发的 ISO 直接接入你的网络**。把它变成生产 ISO 有两条路：

### 路 1：构建后注入（推荐，CI ISO 直接可用）

在任意 Linux（PVE 宿主机装好依赖即可）上跑注入工具，产出新的生产 ISO：

```sh
# 依赖：apt install xorriso cpio xz-utils grub-pc-bin grub-efi-amd64-bin mtools（root 运行）
mkdir prod.d
cp 我的盒子-wg0.conf  prod.d/wg0.conf          # 必需，含真实 PrivateKey/PublicKey
cat ~/.ssh/id_ed25519.pub > prod.d/authorized_keys   # 必需，一行一个公钥
# 可选：prod.d/network.conf、prod.d/rules.nft

scripts/inject-iso.sh -i wgn1x-vX.iso -o wgn1x-vX-prod.iso -c prod.d
```

工具做的事：解包 ISO → 解 initramfs → 烧入 `prod.d/`（wg0.conf/公钥/可选网络与
nft）→ 重打包 → `grub-mkrescue` 出新 ISO + sha256。注入前会校验：拒绝
CHANGE-ME、拒绝无 Address/PrivateKey/PublicKey 的 wg 配置、拒绝空公钥清单、
可选的 nft 规则过 `nft -c` 语法闸。**注入后的 ISO 含 wg 私钥，按机密保管**。

### 路 2：构建前固化（自建镜像）

构建前修改仓库 `resources/` 再自己 build（CI 的公开 Release 保持惰性不变）：

| 想固化的内容 | 构建前修改的文件 | 说明 |
|---|---|---|
| **sshd 公钥** | `resources/ssh/authorized_keys` | 一行一个公钥；文件删除/清空 = 不固化 |
| **WG 配置** | `resources/wireguard/wg0.conf` | 保持 CHANGE-ME = 惰性默认（fail-closed）；填真实密钥 = 全固化（ISO 即通行证） |
| 网络/NTP | `resources/wgn1x/network.conf` | 同数据盘格式 |
| nft 规则 | `resources/nftables/rules.nft` | 同数据盘格式 |

### 注入/固化之后的分层不变

数据盘的覆盖关系照旧：**盘里有同名配置就用盘里的**。运行期 `wgn1x persist`
写盘可覆盖出厂版，恢复出厂只需删数据盘对应目录（或 `wgn1x initdata` 重建）。
所以注入的配置是**兜底层**，不是锁死——后续改 wg/公钥完全可以 SSH 进去改数据盘。

> 判断当前引导用的是哪层：串口/`dmesg` 里 `[wgn1x]` 日志。有数据盘时打印
> `data disk mounted` + `overlay applied: /etc/...`；无盘时打印
> `using factory defaults` + `factory ssh keys: N` / `factory wg0.conf present`。
> CI 每次构建都在验证：惰性 factory 引导（无盘、无钥、fail-closed）+ **注入端到端**
> （inject-iso.sh 产出 → 无盘引导 → 注入公钥 SSH 登录成功 → wg 尝试启动）。

## wgn1x 命令

| 命令 | 作用 |
|---|---|
| `wgn1x status` | 网络 / wg 握手 / nft 计数 / conntrack / 内存 总览 |
| `wgn1x reload` | 热应用 nft + wg 配置（**不断握手**）；先语法校验，失败不应用 |
| `wgn1x persist` | 把 `/etc` 生效层整体回写数据盘 |
| `wgn1x logsync` | RAM 日志增量追加到数据盘（crond 每 5 分钟自动跑） |
| `wgn1x initdata /dev/vdX` | 格式化数据盘 + 播种出厂配置（**会清盘**，需输入 yes） |

## SSH 公钥

sshd（dropbear）**只收密钥**，密码认证永久关闭；root 密码为空仅限控制台（VGA/串口 = 信任边界）。公钥的来源按优先级：数据盘 `ssh/authorized_keys` > 出厂层固化（构建时 `resources/ssh/authorized_keys` 或构建后 `inject-iso.sh`）> 无（只能控制台）。**Release 下载的 ISO 默认无公钥**，生产前注入（见上文）。

### 方法 1：SSH 进去后追加（最常用）

```sh
echo 'ssh-ed25519 AAAA... your@laptop' >> /media/data/ssh/authorized_keys
# 立即生效（当前 /root/.ssh 是开机时从数据盘拷出来的副本）：
cp /media/data/ssh/authorized_keys /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
```

`/media/data/ssh/authorized_keys` 是权威清单（每次开机覆盖 `/root/.ssh/authorized_keys`），改它才持久。

### 方法 2：控制台首次设置（还没装过任何公钥时）

首次开机 wg 还是 CHANGE-ME、SSH 没有你的公钥——从 PVE noVNC/串口控制台进 root shell：

```sh
wgn1x initdata /dev/vdb          # 初始化数据盘（按实际盘符）
echo 'ssh-ed25519 AAAA... your@laptop' > /media/data/ssh/authorized_keys
wgn1x persist
reboot                            # 之后即可全程 SSH
```

### 方法 3：SFTP 上传

`sftp -P 22 root@盒子` 后 `put id_ed25519.pub /media/data/ssh/authorized_keys`（整文件替换，注意别覆盖掉已有的其它公钥），再按方法 1 同步到 `/root/.ssh`。

### 换钥匙 / 吊销

直接编辑 `/media/data/ssh/authorized_keys`（一行一把），再同步到 `/root/.ssh`。建议**先加新钥匙、验证新会话能登录、再删旧钥匙**，避免把自己锁在门外。

## WireGuard 配置

配置文件 `/etc/wireguard/wg0.conf`（出厂版）：

```ini
[Interface]
Address = 10.10.0.2/24          # 本盒子在隧道内的地址
PrivateKey = <wg genkey 生成>    # 含 CHANGE-ME 占位时 wg 拒绝启动（fail-closed）
ListenPort = 51820

[Peer]                           # VPS hub
PublicKey = <hub 公钥>
Endpoint = vps.example.com:51820
AllowedIPs = 10.10.0.0/24        # 只路由隧道网段；这盒子不是路由器，禁止 0.0.0.0/0
PersistentKeepalive = 25         # NAT 保活，别删
```

### 改配置的流程

```sh
vi /etc/wireguard/wg0.conf
wgn1x reload      # 语法校验 → nft 重载 + wg syncconf（握手不断）
wgn1x persist     # 回写数据盘，重启后仍生效
wg show           # 验证：latest handshake / transfer 是否在涨
```

- `reload` 用 `wg syncconf` 热应用，**Endpoint / AllowedIPs / PresharedKey / Keepalive 都能在线改**
- ⚠️ **改 `[Interface] Address` 必须重启**（`wg syncconf` 不管地址和路由，那是 wg-quick 的活）
- 换 VPS（新 hub）：改 `[Peer]` 整段 → reload → 看 `wg show` 里新 handshake

### 生成新密钥对

```sh
wg genkey | tee /tmp/box.key | wg pubkey     # 私钥 / 公钥
# 私钥填进 PrivateKey，公钥交给 VPS 端加 peer；用完 rm /tmp/box.key
```

VPS 端对应改动：`wg set wg-hub peer <盒子新公钥> allowed-ips 10.10.0.2/32,192.168.100.0/24`。

## 网络与 NTP

`/etc/wgn1x/network.conf`（**改完需重启**，rcS 在启动期读取）：

| 字段 | 值 | 说明 |
|---|---|---|
| `IFACE` | `eth0` | 主网卡（WAN 侧） |
| `MODE` | `dhcp` / `static` | 静态时用下面三个字段 |
| `ADDRESS` | `192.168.1.10/24` | 静态地址 |
| `GATEWAY` | `192.168.1.1` | 默认网关 |
| `DNS` | `192.168.1.1` | 写入 resolv.conf |
| `DHCP_FALLBACK` | `yes` / `no` | static 模式下网关 ping 不通时回落 DHCP |
| `LAN_IFACE` | 空 / `eth1` | 可选第二网卡（LAN 口） |
| `LAN_ADDRESS` | 空 / `192.168.100.1/24` | LAN 口地址 |
| `NTP` | `ntp.aliyun.com` | 空格分隔可多个，空则不对时 |

## nft 规则

`/etc/nftables.d/rules.nft`——只做 **NAT + 转发**，内网是可信侧：

```sh
vi /etc/nftables.d/rules.nft      # 直接改数据盘版
cp /etc/nftables.d/rules.nft /etc/nftables.d/rules.nft   # 同步到生效层（若从数据盘改起）
wgn1x reload && wgn1x persist
```

- `table inet wg` 整表原子替换：改错了最多全体失效，不会半套规则
- masquerade 用 `oifname != "wg0"` 匹配出口，单网卡/双网卡布局通用
- 出厂规则见仓库 `resources/nftables/rules.nft`

## 内核参数（sysctl）

- `10-forward.conf`：`net.ipv4.ip_forward=1`（出厂固定）
- `20-tuning.conf`：rp_filter=0 等调优项，数据盘可覆盖

改法：编辑数据盘 `/media/data/etc/sysctl.d/20-tuning.conf` → `sysctl -p /etc/sysctl.d/20-tuning.conf` 立即生效 → 重启持久。

## 日志与排障

```sh
wgn1x status                  # 一眼看全
cat /var/log/messages         # 本次开机日志（RAM，环形）
dmesg | tail                  # 内核侧（网卡/模块）
ip -br addr; wg show; nft list ruleset | head -30
```

数据盘 `log/messages.log` 里有跨重启的历史（crond 每 5 分钟 logsync）。

## 灾备

| 场景 | 表现 | 处理 |
|---|---|---|
| 数据盘没插/坏了 | 出厂默认启动，wg 不启动、SSH 无公钥 | 控制台 `wgn1x initdata` 重新播种，或修好盘插回重启 |
| wg0.conf 留着 CHANGE-ME | 启动日志 `ERROR: wg ... NOT started` | 填好密钥 → `wgn1x reload && wgn1x persist` |
| nft 规则写错 | 启动日志 `ERROR: nft rules FAILED to load` | 修好文件重 reload；坏文件不会影响已加载规则 |
| 忘了密钥/想彻底重置 | — | `wgn1x initdata /dev/vdX`（清盘确认 yes）→ 重新走首次设置 |
| 断电 | RAM 全丢，下次上电从 ISO 全新引导 | 数据盘还在 → 所有配置自动恢复（CI 有真实断电演练路径） |
