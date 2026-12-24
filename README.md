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

push tag `v*` 或手动触发 workflow：构建 → QEMU 冒烟测试（RAM root、数据盘
overlay、ip_forward、nft、WG handshake、iperf3 过隧道）→ Release。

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
