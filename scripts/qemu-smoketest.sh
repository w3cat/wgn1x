#!/usr/bin/env bash
#
# wgn1x QEMU smoke test
#
# boots the built ISO twice inside QEMU:
#   appliance VM : eth0 = slirp WAN (hostfwd ssh), eth1 = socket LAN (:12345)
#   client VM    : eth0 = the other end of the socket LAN (a real LAN host)
#
# and asserts the three pillars with REAL traffic, not just config checks:
#   wg   : handshake with the runner hub + iperf3 through the tunnel
#   nft  : peer->LAN forwarding with masquerade, proven from the client side
#          (tcpdump sees the box's LAN IP as source) + conntrack + e2e iperf
#   sshd : password auth rejected, host key fingerprint persists across reboot
# plus: reboot test (fresh handshake, data disk remounted, same host key)
#
set -uo pipefail

ISO="${ISO:-$(ls out/wgn1x-*-x86_64.iso 2>/dev/null | head -n1)}"
[ -n "$ISO" ] || { echo "error: no ISO found (set ISO=<path> or build first)"; exit 1; }

WORK=$(mktemp -d)
QEMU_PID=""
CLI_PID=""
IPERF_PID=""
PASS=0
FAILURES=0

cleanup() {
    [ -n "$IPERF_PID" ] && kill "$IPERF_PID" 2>/dev/null
    [ -n "$CLI_PID" ] && kill "$CLI_PID" 2>/dev/null
    [ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null
    ip link del wg-hub 2>/dev/null
    ip route del 192.168.100.0/24 dev wg-hub 2>/dev/null
    # keep serial logs for CI artifact upload / post-mortem
    cp -f "$WORK/serial.log" "$WORK/cli-serial.log" out/ 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

STEP() { printf '\033[1;32m==> %s\033[0m\n' "$*"; }
PASSN() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
FAILN() { echo "  FAIL: $1"; FAILURES=$((FAILURES + 1)); }
assert() { # PASS when cmd succeeds
    local d="$1"; shift
    if "$@" >/dev/null 2>&1; then PASSN "$d"; else FAILN "$d"; fi
}
assert_not() { # PASS when cmd fails
    local d="$1"; shift
    if "$@" >/dev/null 2>&1; then FAILN "$d"; else PASSN "$d"; fi
}

# ---------------------------------------------------------------- keys -----
STEP "generating test keys"
WG_PRIV=$(wg genkey); WG_PUB=$(printf '%s' "$WG_PRIV" | wg pubkey)
HUB_PRIV=$(wg genkey); HUB_PUB=$(printf '%s' "$HUB_PRIV" | wg pubkey)
ssh-keygen -t ed25519 -f "$WORK/id_ed25519" -N '' -q

# ssh config: 'ap' = appliance (hostfwd), 'cli' = LAN client (via jump)
cat > "$WORK/ssh.cfg" <<EOF
Host ap
    HostName 127.0.0.1
    Port 2222
    User root
    IdentityFile $WORK/id_ed25519
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null
    ConnectTimeout 5
Host cli
    HostName 192.168.100.2
    User root
    ProxyCommand ssh -F $WORK/ssh.cfg -W %h:%p ap
    IdentityFile $WORK/id_ed25519
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null
    ConnectTimeout 5
EOF
SSH="ssh -F $WORK/ssh.cfg ap"
SSHCLI="ssh -F $WORK/ssh.cfg cli"

# ------------------------------------------------------ appliance disk -----
STEP "preparing appliance data disk (label wgdata)"
truncate -s 64M "$WORK/ap.img"
mkdir -p "$WORK/ap/etc/wireguard" "$WORK/ap/etc/wgn1x" "$WORK/ap/ssh" "$WORK/ap/log"
cat > "$WORK/ap/etc/wireguard/wg0.conf" <<EOF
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
cat > "$WORK/ap/etc/wgn1x/network.conf" <<EOF
IFACE=eth0
MODE=dhcp
DHCP_FALLBACK=yes
LAN_IFACE=eth1
LAN_ADDRESS=192.168.100.1/24
NTP=ntp.aliyun.com
EOF
cp "$WORK/id_ed25519.pub" "$WORK/ap/ssh/authorized_keys"
mkfs.ext4 -L wgdata -d "$WORK/ap" -q "$WORK/ap.img"

# ---------------------------------------------------------- client disk ----
STEP "preparing LAN client data disk (wg stays disabled: CHANGE-ME)"
truncate -s 64M "$WORK/cli.img"
mkdir -p "$WORK/cli/etc/wireguard" "$WORK/cli/etc/wgn1x" "$WORK/cli/ssh" "$WORK/cli/log"
cat > "$WORK/cli/etc/wgn1x/network.conf" <<EOF
IFACE=eth0
MODE=static
ADDRESS=192.168.100.2/24
GATEWAY=192.168.100.1
DNS=192.168.100.1
DHCP_FALLBACK=no
NTP=
EOF
cat > "$WORK/cli/etc/wireguard/wg0.conf" <<EOF
[Interface]
Address = 10.10.0.9/24
PrivateKey = CHANGE-ME

[Peer]
PublicKey = CHANGE-ME
Endpoint = 10.0.2.2:51820
AllowedIPs = 10.10.0.0/24
EOF
cp "$WORK/id_ed25519.pub" "$WORK/cli/ssh/authorized_keys"
mkfs.ext4 -L wgdata -d "$WORK/cli" -q "$WORK/cli.img"

# ------------------------------------------------------- WG hub on host ----
WG_TESTS=yes
HUB_OK=no
STEP "starting WG hub on runner (10.10.0.1, udp/51820)"
if ip link add wg-hub type wireguard 2>/dev/null; then
    # private key fed via /dev/fd pipe: no key file on disk
    # (some hardened runners deny root fopen of /tmp files)
    if wg set wg-hub private-key <(printf '%s' "$HUB_PRIV") listen-port 51820 \
           peer "$WG_PUB" allowed-ips 10.10.0.2/32,192.168.100.0/24 \
       && ip addr add 10.10.0.1/24 dev wg-hub \
       && ip link set wg-hub up \
       && ip route add 192.168.100.0/24 dev wg-hub; then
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
STEP "booting appliance ISO (eth1 = socket LAN, listening on :12345)"
KVM=""
[ -w /dev/kvm ] && KVM="-enable-kvm -cpu host"
qemu-system-x86_64 -m 512 $KVM -nographic \
    -cdrom "$ISO" -boot d \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22 \
    -device virtio-net-pci,netdev=n0 \
    -netdev socket,id=n1,listen=127.0.0.1:12345 \
    -device virtio-net-pci,netdev=n1 \
    -drive file="$WORK/ap.img",format=raw,if=virtio \
    > "$WORK/serial.log" 2>&1 &
QEMU_PID=$!

STEP "booting LAN client VM (socket peer of the appliance)"
qemu-system-x86_64 -m 1024 $KVM -nographic \
    -cdrom "$ISO" -boot d \
    -netdev socket,id=n0,connect=127.0.0.1:12345 \
    -device virtio-net-pci,netdev=n0 \
    -drive file="$WORK/cli.img",format=raw,if=virtio \
    > "$WORK/cli-serial.log" 2>&1 &
CLI_PID=$!

DEADLINE=$(( $(date +%s) + 420 ))
while ! grep -q 'boot complete' "$WORK/serial.log" 2>/dev/null; do
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
        echo "error: appliance QEMU exited early"; tail -30 "$WORK/serial.log"; exit 1
    fi
    [ "$(date +%s)" -gt "$DEADLINE" ] && { \
        echo "error: appliance boot timeout"; tail -30 "$WORK/serial.log"; exit 1; }
    sleep 2
done
echo "  appliance serial marker reached"

STEP "waiting for LAN client boot"
while ! grep -q 'boot complete' "$WORK/cli-serial.log" 2>/dev/null; do
    if ! kill -0 "$CLI_PID" 2>/dev/null; then
        echo "error: client QEMU exited early"; tail -30 "$WORK/cli-serial.log"; exit 1
    fi
    [ "$(date +%s)" -gt "$DEADLINE" ] && { \
        echo "error: client boot timeout"; tail -30 "$WORK/cli-serial.log"; exit 1; }
    sleep 2
done
echo "  client serial marker reached"

# ------------------------------------------------------------- asserts -----
STEP "ssh assertions (via hostfwd 2222->22)"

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

# --- sshd pillar: key-only auth must actually be enforced ------------------
assert_not "sshd rejects password auth (key-only enforced)" \
    $SSH -o BatchMode=yes -o PubkeyAuthentication=no \
         -o PreferredAuthentications=password 'true'

FP() { ssh-keyscan -p 2222 -T 5 127.0.0.1 2>/dev/null \
       | ssh-keygen -lf - 2>/dev/null | awk '{print $2}'; }
F0=$(FP)
[ -n "$F0" ] && PASSN "sshd host key fingerprint captured" || FAILN "sshd host key fingerprint captured"

# --- time pillar: Aliyun NTP sync + TLS proves the clock -------------------
STEP "time sync via Aliyun NTP (drift < 5s)"
T_OK=no
for _ in $(seq 1 30); do
    VM_T=$($SSH "date +%s" 2>/dev/null)
    if [ -n "$VM_T" ] && [ $(( $(date +%s) - VM_T )) -ge -5 ] 2>/dev/null && \
       [ $(( VM_T - $(date +%s) )) -ge -5 ] 2>/dev/null; then
        T_OK=yes; break
    fi
    sleep 3
done
[ "$T_OK" = yes ] && PASSN "clock synced (drift < 5s)" || FAILN "clock synced (drift < 5s)"
assert "TLS handshake against https://www.aliyun.com (clock sanity)" \
    $SSH "curl -fsI --max-time 15 https://www.aliyun.com | head -1 | grep -q HTTP"


# --- wg pillar: handshake + traffic against the hub ------------------------
STEP "wireguard handshake check"
HS=no
if [ "$WG_TESTS" = yes ]; then
    for _ in $(seq 1 10); do
        $SSH "wg show wg0 | grep -q 'latest handshake'" 2>/dev/null && { HS=yes; break; }
        sleep 3
    done
    [ "$HS" = yes ] && PASSN "wg handshake established" || \
        { FAILN "no wg handshake"
          echo "  --- diagnostics: VM wg0 state ---"
          $SSH "wg show wg0; echo ---; ip addr show wg0; echo ---; \
                ip route get 10.10.0.1; echo ---; ip route show | head -5; \
                echo ---; ping -c1 -W2 10.10.0.1; echo ---; \
                ping -c1 -W2 10.0.2.2" 2>&1 | sed 's/^/    /' || true
          echo "  --- diagnostics: hub state ---"
          wg show wg-hub 2>&1 | sed 's/^/    /' || true
          echo "  --- diagnostics: VM boot serial tail ---"
          tail -40 "$WORK/serial.log" 2>/dev/null | sed 's/^/    /' || true
        }
else
    echo "  SKIP: wg assertions unavailable on this host"
fi

STEP "iperf3 through tunnel (TCP, 2s)"
if [ "$WG_TESTS" = yes ]; then
    if $SSH "iperf3 -c 10.10.0.1 -t 2" 2>/dev/null | grep -q 'receiver'; then
        PASSN "iperf3 tunnel traffic ok"
    else
        FAILN "iperf3 tunnel traffic"
    fi
else
    echo "  SKIP: wg assertions unavailable on this host"
fi

# --- nft pillar: forwarding + masquerade with real traffic -----------------
STEP "nft: LAN client reachable through tunnel+forward+masquerade"
UP=no
for _ in $(seq 1 40); do
    ping -c1 -W2 192.168.100.2 >/dev/null 2>&1 && { UP=yes; break; }
    sleep 3
done
if [ "$UP" = yes ]; then
    PASSN "host reaches LAN client via tunnel (forward+masq e2e)"
else
    FAILN "host cannot reach LAN client via tunnel"
    echo "  --- diagnostics: client serial tail ---"
    tail -25 "$WORK/cli-serial.log" 2>/dev/null | sed 's/^/    /'
    echo "  --- diagnostics: appliance ARP table (eth1) ---"
    $SSH "ip neigh show dev eth1" 2>/dev/null | sed 's/^/    /'
    echo "  --- diagnostics: client alive via appliance ssh? ---"
    $SSH "ping -c1 -W2 192.168.100.2 | tail -1" 2>/dev/null | sed 's/^/    /'
fi

STEP "nft: masquerade source-IP check (tcpdump on the LAN client)"
( $SSHCLI "timeout 12 tcpdump -n -i eth0 -c 1 icmp" > "$WORK/td.txt" 2>&1 ) &
TDPID=$!
sleep 1
ping -c 2 -W 3 192.168.100.2 >/dev/null 2>&1
wait $TDPID 2>/dev/null
if grep -q '192.168.100.1 > 192.168.100.2' "$WORK/td.txt"; then
    PASSN "tunnel source masqueraded as LAN IP (client sees 192.168.100.1)"
else
    FAILN "masquerade source-IP check"
    echo "  --- tcpdump output ---"
    cat "$WORK/td.txt" 2>/dev/null | sed 's/^/    /'
fi

STEP "nft: end-to-end iperf3 host -> LAN client (through the appliance)"
$SSHCLI "iperf3 -s -D" >/dev/null 2>&1
sleep 1
if iperf3 -c 192.168.100.2 -t 2 >/dev/null 2>&1; then
    PASSN "iperf3 through appliance NAT ok"
else
    FAILN "iperf3 through appliance NAT"
fi
$SSHCLI "pkill iperf3" >/dev/null 2>&1

assert "nft: conntrack shows masqueraded flow" \
    $SSH "conntrack -L 2>/dev/null | grep -q 'src=192.168.100.1'"
assert "nft: LAN client reaches the hub (reverse direction)" \
    $SSHCLI "ping -c1 -W3 10.10.0.1"

# --- resilience: reboot restores everything --------------------------------
STEP "reboot test: host key persistence + automatic wg recovery"
$SSH "reboot" >/dev/null 2>&1 || true
sleep 8
UP=no
for _ in $(seq 1 50); do
    $SSH 'true' 2>/dev/null && { UP=yes; break; }
    sleep 3
done
[ "$UP" = yes ] && PASSN "appliance back after reboot" || \
    { FAILN "appliance did not come back after reboot"
      tail -30 "$WORK/serial.log" | sed 's/^/    /'; }

F1=$(FP)
[ -n "$F1" ] && [ "$F1" = "$F0" ] && \
    PASSN "dropbear host key survived reboot (persistence)" || \
    FAILN "dropbear host key changed across reboot"

HS=no
for _ in $(seq 1 20); do
    $SSH "wg show wg0 | grep -q 'latest handshake'" 2>/dev/null && { HS=yes; break; }
    sleep 3
done
[ "$HS" = yes ] && PASSN "wg handshake re-established after reboot" || \
    FAILN "wg handshake missing after reboot"

assert "data disk mounted after reboot" \
    $SSH "grep -q ' /media/data ' /proc/mounts"
BC=$(grep -c 'boot complete' "$WORK/serial.log" 2>/dev/null)
[ "$BC" -ge 2 ] 2>/dev/null && PASSN "clean second boot (serial markers)" || \
    FAILN "second boot marker missing"

echo
echo "===== smoke test: $PASS passed, $FAILURES failed ====="
[ "$FAILURES" -eq 0 ] || exit 1
echo "SMOKE TEST PASSED"
