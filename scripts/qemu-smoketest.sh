#!/usr/bin/env bash
#
# wgn1x QEMU smoke test
# boots the built ISO, asserts the full boot chain:
#   RAM rootfs, data disk overlay, network, sysctl, nft, WG handshake
#   (against a WG hub on the runner), dropbear login, tool set, iperf3
#
set -uo pipefail

ISO="${ISO:-$(ls out/wgn1x-*-x86_64.iso 2>/dev/null | head -n1)}"
[ -n "$ISO" ] || { echo "error: no ISO found (set ISO=<path> or build first)"; exit 1; }

WORK=$(mktemp -d)
QEMU_PID=""
IPERF_PID=""
PASS=0

cleanup() {
    [ -n "$IPERF_PID" ] && kill "$IPERF_PID" 2>/dev/null
    ip link del wg-hub 2>/dev/null
    [ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null
    [ -n "$MNT" ] && umount "$MNT" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

STEP() { printf '\033[1;32m==> %s\033[0m\n' "$*"; }
assert() { # assert <desc> <cmd...>
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo "  PASS: $desc"; PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc"; FAILURES=$((FAILURES + 1))
    fi
}

FAILURES=0
MNT="$WORK/mnt"

# ---------------------------------------------------------------- keys -----
STEP "generating test keys"
WG_PRIV=$(wg genkey); WG_PUB=$(printf '%s' "$WG_PRIV" | wg pubkey)
HUB_PRIV=$(wg genkey); HUB_PUB=$(printf '%s' "$HUB_PRIV" | wg pubkey)
ssh-keygen -t ed25519 -f "$WORK/id_ed25519" -N '' -q

# ------------------------------------------------------------- data disk ---
STEP "preparing data disk (label wgdata)"
truncate -s 64M "$WORK/data.img"
mkdir -p "$WORK/tree/etc/wireguard" "$WORK/tree/etc/wgn1x" "$WORK/tree/ssh" "$WORK/tree/log"
cat > "$WORK/tree/etc/wireguard/wg0.conf" <<EOF
[Interface]
Address = 10.10.0.2/24
PrivateKey = $WG_PRIV
ListenPort = 51820

[Peer]
PublicKey = $HUB_PUB
Endpoint = 10.0.2.2:51820
AllowedIPs = 10.10.0.0/24
PersistentKeepalive = 25
EOF
cat > "$WORK/tree/etc/wgn1x/network.conf" <<EOF
IFACE=eth0
MODE=dhcp
DHCP_FALLBACK=yes
NTP=
EOF
cp "$WORK/id_ed25519.pub" "$WORK/tree/ssh/authorized_keys"
# mkfs.ext4 -d populates the fs from a tree — no loop mount needed
mkfs.ext4 -L wgdata -d "$WORK/tree" -q "$WORK/data.img"

# ------------------------------------------------------- WG hub on host ----
WG_TESTS=yes
HUB_OK=no
STEP "starting WG hub on runner (10.10.0.1, udp/51820)"
if ip link add wg-hub type wireguard 2>/dev/null; then
    # private key fed via /dev/fd pipe: no key file on disk
    # (some hardened runners deny root fopen of /tmp files)
    if wg set wg-hub private-key <(printf '%s' "$HUB_PRIV") listen-port 51820 \
           peer "$WG_PUB" allowed-ips 10.10.0.2/32 \
       && ip addr add 10.10.0.1/24 dev wg-hub \
       && ip link set wg-hub up; then
        iperf3 -s -B 10.10.0.1 >/dev/null 2>&1 &
        IPERF_PID=$!
        HUB_OK=yes
    else
        echo "  WARN: wg hub setup failed on host — skipping wg assertions"
    fi
else
    echo "  SKIP: host kernel lacks wireguard support"
fi
[ "$HUB_OK" = yes ] || WG_TESTS=no

# ---------------------------------------------------------------- boot -----
STEP "booting $ISO in QEMU"
KVM=""
[ -w /dev/kvm ] && KVM="-enable-kvm -cpu host"
qemu-system-x86_64 -m 512 $KVM -nographic \
    -cdrom "$ISO" -boot d \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22 \
    -device virtio-net-pci,netdev=n0 \
    -drive file="$WORK/data.img",format=raw,if=virtio \
    > "$WORK/serial.log" 2>&1 &
QEMU_PID=$!

DEADLINE=$(( $(date +%s) + 420 ))
while ! grep -q 'boot complete' "$WORK/serial.log" 2>/dev/null; do
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
        echo "error: QEMU exited early"; tail -30 "$WORK/serial.log"; exit 1
    fi
    [ "$(date +%s)" -gt "$DEADLINE" ] && { \
        echo "error: boot timeout"; tail -30 "$WORK/serial.log"; exit 1; }
    sleep 2
done
echo "  serial marker reached"

# ------------------------------------------------------------- asserts -----
STEP "ssh assertions (via hostfwd 2222->22)"
SSH="ssh -i $WORK/id_ed25519 -o StrictHostKeyChecking=no \
     -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -p 2222 root@127.0.0.1"

UP=no
for _ in $(seq 1 30); do
    $SSH 'true' 2>/dev/null && { UP=yes; break; }
    sleep 2
done
[ "$UP" = yes ] || { echo "error: ssh never came up"; tail -30 "$WORK/serial.log"; exit 1; }
echo "  ssh reachable"

assert "root fs runs from RAM (rootfs/tmpfs)" \
    $SSH "grep -qE '^(rootfs|tmpfs) / ' /proc/mounts"
assert "data disk mounted" \
    $SSH "grep -q ' /media/data ' /proc/mounts"
assert "router tools absent (dnsmasq)" \
    $SSH "! command -v dnsmasq"
assert "core tools present" \
    $SSH "command -v iperf3 && command -v nft && command -v socat && command -v tcpdump && command -v conntrack && command -v ethtool && command -v wg"
assert "ip_forward=1" \
    $SSH "test \$(sysctl -n net.ipv4.ip_forward) = 1"
assert "rp_filter disabled" \
    $SSH "test \$(sysctl -n net.ipv4.conf.all.rp_filter) = 0"
assert "nft masquerade rule loaded" \
    $SSH "nft list ruleset | grep -q masquerade"
assert "conntrack table reachable" \
    $SSH "cat /proc/sys/net/netfilter/nf_conntrack_count"
assert "dropbear running" \
    $SSH "netstat -tln 2>/dev/null | grep -q ':22' || ss -tln | grep -q ':22'"

STEP "wireguard handshake check"
HS=no
if [ "$WG_TESTS" = yes ]; then
    for _ in $(seq 1 10); do
        $SSH "wg show wg0 | grep -q 'latest handshake'" 2>/dev/null && { HS=yes; break; }
        sleep 3
    done
    [ "$HS" = yes ] && { echo "  PASS: wg handshake established"; PASS=$((PASS + 1)); } || \
        { echo "  FAIL: no wg handshake"
          echo "  --- diagnostics: VM wg0 state ---"
          $SSH "wg show wg0; echo ---; ip addr show wg0; echo ---; \
                ip route get 10.10.0.1; echo ---; ip route show | head -5; \
                echo ---; ping -c1 -W2 10.10.0.1; echo ---; \
                ping -c1 -W2 10.0.2.2" 2>&1 | sed 's/^/    /' || true
          echo "  --- diagnostics: hub state ---"
          wg show wg-hub 2>&1 | sed 's/^/    /' || true
          echo "  --- diagnostics: VM boot serial tail ---"
          tail -40 "$WORK/serial.log" 2>/dev/null | sed 's/^/    /' || true
          FAILURES=$((FAILURES + 1)); }
else
    echo "  SKIP: wg assertions unavailable on this host"
fi

STEP "iperf3 through tunnel (TCP, 2s)"
if [ "$WG_TESTS" = yes ]; then
    if $SSH "iperf3 -c 10.10.0.1 -t 2" 2>/dev/null | grep -q 'receiver'; then
        echo "  PASS: iperf3 tunnel traffic ok"; PASS=$((PASS + 1))
    else
        echo "  FAIL: iperf3 tunnel traffic"; FAILURES=$((FAILURES + 1))
    fi
else
    echo "  SKIP: wg assertions unavailable on this host"
fi

echo
echo "===== smoke test: $PASS passed, $FAILURES failed ====="
[ "$FAILURES" -eq 0 ] || exit 1
echo "SMOKE TEST PASSED"
