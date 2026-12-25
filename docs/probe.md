# 按需构建（probed build）：探测硬件 → 只装需要的驱动

两个构建版本的分工：**full 是 engineer tool**——全量驱动、任何虚拟机都能
引导，用于探测目标环境、现场诊断、为生产 ISO 打底；**probed 是生产镜像**——
按探测清单只装命中的驱动。`wgn1x-probe` 在两种镜像里都自带。

## 为什么要做

baseline（`baseline-v0.1.0`）的 ISO ≈ 98 MB，其中**内核模块占 65%**（rootfs
解包 106 MB 里模块 72.5 MB）。mkinitfs 白名单按整棵子树收录（所有网卡驱动、
所有文件系统、所有 netfilter），换来"丢到任何虚拟机里都能引导"的鲁棒性。

但这台盒子的用途非常明确：它只跑在**你自己的 PVE/VMware 里，接 virtio 或
一两块固定型号的网卡**。其余 95% 的模块永远用不上。probed 模式把"先探测、
再构建"变成流水线的一环：

```
wgn1x-probe (目标环境)          build-probed workflow            产物
──────────────────────         ──────────────────────           ──────
/sys/bus/*/modalias     ──►    modalias × Alpine                精简 ISO
  纯硬件事实，与            modules.alias 匹配             （core + 命中
  发行版/内核无关            ↓ modules.dep 闭包               的驱动）
                          core 兜底 + 命中模块
```

## 关键原则：在"与 appliance 相同硬件视图"的环境里探测

modalias 是设备自己上报的标识，**在哪儿能看见它，就在哪儿探测**：

| appliance 的硬件形态 | 探测位置 | 说明 |
|---|---|---|
| PVE 默认 virtio VM | 一台同配置的临时 VM（推荐用 baseline ISO 引导） | 所有 PVE 虚拟机的默认视图就是 virtio，core 兜底集已完整覆盖，**其实可以不探测直接用 core 模式** |
| VM + 直通物理网卡（PCI passthrough） | PVE 宿主机上跑 `wgn1x-probe`，或只挑直通设备的 modalias | 宿主机能看到全部物理 PCI 设备；直通后 guest 看到的 modalias 与宿主机一致 |
| VMware Workstation/ESXi VM | 一台同配置的临时 VM | VMware 默认是 e1000/vmxnet3 虚拟网卡 |
| 裸机盒子 | 盒子本身或同型号机器 | USB 网卡要**插上**再探测 |

> 不要在宿主机上探测一台普通（非直通）VM 要用的硬件——宿主机看到的是物理
> 设备，VM 里看到的是 virtio，两边视图不同。

## probe 工具

`scripts/probe.sh`（镜像内命令名为 `wgn1x-probe`，baseline-v0.1.0 之后的
ISO 自带）。POSIX sh、零依赖，读 sysfs 输出 manifest：

```console
$ wgn1x-probe            # 机器可读 manifest
# wgn1x hardware manifest v1
# host=pve01 kernel=6.8.12-4-pve date=2026-12-25T01:23:45Z
pci:v00001AF4d00001041sv00001AF4sd00001041bc02sc00i00    # virtio net
pci:v00001AF4d00001042sv00001AF4sd00001042bc01sc80i00    # virtio blk
pci:v00008086d00001533sv00001849sd00000000bc02sc00i00    # 例：直通的 i210 网卡
# total: 3 modalias lines

$ wgn1x-probe -v         # 额外打印每块 PCI 设备当前绑定的驱动（参考信息）
```

`#` 开头的注释行、设备行后跟的缩进注释都会被构建端忽略；manifest 内容只
保留非注释行。没有对应驱动的设备会在构建日志中**显式 WARN**，不会静默丢弃。

## 三种探测路径

### A. 不探测，直接 core 模式（PVE 默认 VM 最省事）

core 兜底集固定包含：`virtio` 全家（pci/blk/scsi/net/ring）、`wireguard`、
`netfilter` 全家（nft/nat/masq/conntrack）、`ext4`、`af_packet`。这正是
PVE 默认 VM 需要的全部——在 build-probed workflow 里粘贴下面这份 manifest
即可（也等价于本地 `WGN1X_MODULES_MODE=core` 构建）：

```
pci:v00001AF4d*sv*sd*bc*sc*i*
```

### B. 临时 VM 探测（推荐流程，适用于确认要固化 VM 配置的场景）

1. 在 PVE 上按正式 appliance 的配置克隆/新建一台临时 VM（同机型、同网卡、
   同直通设备，内存随意）
2. 引导 baseline ISO（或任何 Linux live ISO），登录后：
   ```console
   wgn1x-probe > /tmp/manifest.txt   # baseline ISO 内直接可用
   cat /tmp/manifest.txt             # 复制输出全文
   ```
3. 销毁临时 VM
4. 打开 GitHub → Actions → **build-probed** → Run workflow → 把 manifest
   全文粘贴进 `manifest` 输入框 → 运行
5. 运行结束后在该 run 的 **Artifacts** 里下载 `wgn1x-probed-<版本>-x86_64.zip`
   （ISO + sha256）

> 推荐**直接用 full ISO 引导临时 VM**：full 定位就是 engineer tool（诊断/
> 探测/打底），镜像自带 `wgn1x-probe`，登录后一条命令出 manifest。baseline
> `v0.1.0` 冻结版不带该工具，那种情况用 `git clone` + `sh scripts/probe.sh`
> 代替。

### C. PCI 直通物理网卡

在 **PVE 宿主机**上跑（需要能读 sysfs 的任意 shell 环境）：

```sh
git clone https://github.com/w3cat/wgn1x && cd wgn1x
sudo sh scripts/probe.sh > /tmp/manifest.txt
```

宿主机的 PCI modalias 与直通后 guest 内完全一致。若不想把宿主机全部设备
都编进去，可从输出中只保留目标网卡的行（`-v` 模式能看到每台设备的当前驱动，
方便挑选），加上 virtio 那几行作为 VM 基础设施。

## 构建 manifest 之后

### workflow（推荐）

见上一节 B-4/5。冒烟测试与 release 构建用**同一套 37 项断言**（wg/nft/sshd
三大支柱 + 工具矩阵），所以 probed ISO 在 CI 里就被验证过真实流量。

### 本地 / 自有构建机

```sh
# manifest 放任意路径
sudo env WGN1X_MODULES_MODE=probed WGN1X_MODULES_FILE=/tmp/manifest.txt \
    VERSION=probed-myhost bash build.sh

# 不探测、只用 core 兜底集（PVE 默认 VM 够用）
sudo env WGN1X_MODULES_MODE=core VERSION=core-myhost bash build.sh

# 传统全量构建（等价 baseline）
sudo bash build.sh
```

## 验证与回退

- **构建日志**会打印 `probe: X/Y devices matched`、命中模块清单和
  `modules: 3776 -> N`。实测（PVE 默认 virtio 视图）：模块 3776 → ~210，
  initramfs.xz 从 ~76 MB → **14 MB**，ISO 从 98 MB → **~40 MB**
- **先用新 ISO 起一台测试 VM** 确认 `ip link` 出网卡、`wg show` 正常，再替换
  生产 VM 的 ISO
- **boot 后没网卡**：通常是 manifest 漏了设备或设备需要固件（见下）。回退
  顺序：core 模式 → full 模式（baseline-v0.1.0 分支的 ISO 永远可用）
- baseline 分支 `baseline-v0.1.0` 冻结了全量构建，`build.yml` 也保持不变，
  push tag 仍出全量 release

## 已知局限

1. **无固件 blob**：镜像刻意剔除 `/lib/firmware`。个别物理网卡（部分 Realtek
   无线/有线、WiFi 全系）需要 firmware 才能初始化——驱动会被编进镜像，但设备
   打不开。本项目的目标环境（VM 虚拟网卡、主流服务器有线网卡如 igb/e1000e/
   r8169/i210）均不需要固件；`wgn1x-probe -v` 里看到驱动绑定正常即可放心
2. **USB 设备要插着再探测**；热插拔新硬件需重新探测重新构建
3. **核心集外的新设备**要重新走一遍 probe→build，probed ISO 不是"通用镜像"，
   这正是它小的代价
4. `rcS` 启动时仍会尝试 `modprobe e1000 e1000e`（物理网卡兜底），缺失时静默
   跳过，无副作用
