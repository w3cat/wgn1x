#!/usr/bin/env bash
#
# wgn1x QEMU smoke test
#
# boots the built ISO twice inside QEMU:
#   appliance VM : eth0 = slirp WAN (hostfwd ssh), eth1 = tap0 on br-lan
#   client VM    : eth0 = tap1 on br-lan (a real LAN host), eth1 = slirp diag
# the LAN between them is a real kernel bridge+tap pair: deterministic
# carrier from t0, no QEMU socket listen/connect lifecycle races.
#
# and asserts the three pillars with REAL traffic, not just config checks:
#   wg   : handshake with the runner hub + iperf3 through the tunnel
#   nft  : peer->LAN forwarding with masquerade, proven from the client side
#          (tcpdump sees the box's LAN IP as source) + conntrack + e2e iperf
#   sshd : password auth rejected, host key fingerprint persists across reboot,
#          sftp upload/download roundtrip with sha256 comparison
# plus a curl pillar:
#   https://ipwho.is echo + latest mihomo linux-amd64-v3 deb fetched from
#   GitHub and verified against the API's sha256 digest
# plus a tool-coverage pass (socat relay, nc, ethtool, fsck, nslookup,
# wireguard module, wg-quick strip, crond)
# plus: reboot test (fresh handshake, data disk remounted, same host key)
#
set -uo pipefail

ISO="${ISO:-$(ls out/wgn1x-*-x86_64.iso 2>/dev/null | head -n1)}"
[ -n "$ISO" ] || { echo "error: no ISO found (set ISO=<path> or build first)"; exit 1; }

WORK=$(mktemp -d)
QEMU_PID=""
CLI_PID=""
FACTORY_PID=""
IPERF_PID=""
PASS=0
FAILURES=0
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

cleanup() {
    [ -n "$IPERF_PID" ] && kill "$IPERF_PID" 2>/dev/null
    [ -n "$CLI_PID" ] && kill "$CLI_PID" 2>/dev/null
    [ -n "$FACTORY_PID" ] && kill "$FACTORY_PID" 2>/dev/null
    [ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null
    ip link del wg-hub 2>/dev/null
    ip route del 192.168.100.0/24 dev wg-hub 2>/dev/null
    ip tuntap del dev tap1 mode tap 2>/dev/null
    ip tuntap del dev tap0 mode tap 2>/dev/null
    ip link del br-lan 2>/dev/null
    # keep serial logs for CI artifact upload / post-mortem
    cp -f "$WORK/serial.log" "$WORK/cli-serial.log" "$WORK/factory-serial.log" \
        "$WORK/inj-serial.log" out/ 2>/dev/null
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
# 'clidiag' = same client but through its private slirp diag channel (:2223),
# reachable even when the LAN path is broken — used for post-mortem only.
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
Host clidiag
    HostName 127.0.0.1
    Port 2223
    User root
    IdentityFile $WORK/id_ed25519
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null
    ConnectTimeout 5
EOF
SSH="ssh -F $WORK/ssh.cfg ap"
SSHCLI="ssh -F $WORK/ssh.cfg cli"
SSHDIAG="ssh -F $WORK/ssh.cfg clidiag"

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
LAN_IFACE=eth1
LAN_ADDRESS=10.0.2.15/24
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

# ------------------------------------------------- LAN transport -----------
# prefer a real bridge+tap L2: deterministic carrier from t0, no QEMU socket
# listen/connect lifecycle races. fall back to socket netdev only when the
# host has no /dev/net/tun (e.g. some sandboxes); CI runners always have it.
if ip tuntap add dev tap0 mode tap 2>/dev/null \
   && ip tuntap add dev tap1 mode tap 2>/dev/null; then
    LAN_TRANSPORT=tap
    ip link add br-lan type bridge 2>/dev/null || { echo "error: cannot create br-lan"; exit 1; }
    ip link set tap0 master br-lan
    ip link set tap1 master br-lan
    ip link set br-lan up
    ip link set tap0 up
    ip link set tap1 up
    echo "  LAN transport: tap+bridge (deterministic)"
else
    LAN_TRANSPORT=socket
    echo "  WARN: /dev/net/tun unavailable — falling back to socket LAN"
fi
if [ "$LAN_TRANSPORT" = tap ]; then
    AP_LAN_NETDEV=(-netdev tap,id=n1,ifname=tap0,script=no,downscript=no -device virtio-net-pci,netdev=n1)
    CLI_LAN_NETDEV=(-netdev tap,id=n0,ifname=tap1,script=no,downscript=no)
else
    AP_LAN_NETDEV=(-netdev socket,id=n1,listen=127.0.0.1:12345 -device virtio-net-pci,netdev=n1)
    CLI_LAN_NETDEV=(-netdev socket,id=n0,connect=127.0.0.1:12345)
fi

# ---------------------------------------------------------------- boot -----
STEP "booting appliance ISO (eth1 = LAN via $LAN_TRANSPORT)"
KVM=""
[ -w /dev/kvm ] && KVM="-enable-kvm -cpu host"
qemu-system-x86_64 -m 512 $KVM -nographic \
    -cdrom "$ISO" -boot d \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22,hostfwd=tcp:127.0.0.1:2224-:9901 \
    -device virtio-net-pci,netdev=n0 \
    "${AP_LAN_NETDEV[@]}" \
    -drive file="$WORK/ap.img",format=raw,if=virtio \
    > "$WORK/serial.log" 2>&1 &
QEMU_PID=$!

STEP "booting LAN client VM (LAN via $LAN_TRANSPORT, plus slirp diag channel)"
start_client() {
    qemu-system-x86_64 -m 1024 $KVM -nographic \
        -cdrom "$ISO" -boot d \
        "${CLI_LAN_NETDEV[@]}" -device virtio-net-pci,netdev=n0 \
        -netdev user,id=u0,hostfwd=tcp:127.0.0.1:2223-:22 \
        -device virtio-net-pci,netdev=u0 \
        -drive file="$WORK/cli.img",format=raw,if=virtio \
        > "$WORK/cli-serial.log" 2>&1 &
    CLI_PID=$!
}
start_client

wait_boot() { # $1 = serial log, $2 = label, $3 = qemu pid
    local dl=$(( $(date +%s) + 420 ))
    while ! grep -q 'boot complete' "$1" 2>/dev/null; do
        if ! kill -0 "$3" 2>/dev/null; then
            echo "error: $2 QEMU exited early"; tail -30 "$1"; exit 1
        fi
        [ "$(date +%s)" -gt "$dl" ] && { \
            echo "error: $2 boot timeout"; tail -30 "$1"; exit 1; }
        sleep 2
    done
}

wait_boot "$WORK/serial.log" "appliance" "$QEMU_PID"
echo "  appliance serial marker reached"

STEP "waiting for LAN client boot"
wait_boot "$WORK/cli-serial.log" "client" "$CLI_PID"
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
    $SSH "command -v iperf3 && command -v nft && command -v socat && command -v tcpdump && command -v conntrack && command -v ethtool && command -v wg && test -x /usr/lib/ssh/sftp-server"

# wgn1x-probe ships in EVERY image (full = engineer tool, probed = consumer
# of its own manifest); CI keeps proving it emits a usable manifest
PROBE_LINES=$($SSH "wgn1x-probe 2>/dev/null | grep -c '^pci:'" 2>/dev/null || echo 0)
[ "${PROBE_LINES:-0}" -ge 1 ] \
    && PASSN "wgn1x-probe emits hardware manifest (${PROBE_LINES:-0} pci lines)" \
    || FAILN "wgn1x-probe emitted no manifest"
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

# --- sshd pillar: sftp upload/download roundtrip ---------------------------
STEP "sshd: sftp file upload/download roundtrip (1 MiB random)"
SFTP_OK=no
head -c 1048576 /dev/urandom > "$WORK/sftp-up.bin"
cat > "$WORK/sftp.cmd" <<EOF
cd /tmp
put $WORK/sftp-up.bin sftp-up.bin
get sftp-up.bin $WORK/sftp-down.bin
rm sftp-up.bin
EOF
if sftp -P 2222 -i "$WORK/id_ed25519" -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -b "$WORK/sftp.cmd" \
        root@127.0.0.1 >/dev/null 2>&1 && [ -f "$WORK/sftp-down.bin" ]; then
    UP=$(sha256sum "$WORK/sftp-up.bin" | awk '{print $1}')
    DN=$(sha256sum "$WORK/sftp-down.bin" | awk '{print $1}')
    [ -n "$UP" ] && [ "$UP" = "$DN" ] && SFTP_OK=yes
fi
[ "$SFTP_OK" = yes ] && PASSN "sftp upload+download sha256 identical" || \
    FAILN "sftp upload/download broken"

# --- curl pillar 1: real-world https GET (ip echo) --------------------------
STEP "curl: https://ipwho.is echoes the box's public IP"
CURL_IP=no
if $SSH "curl -fsS --max-time 20 https://ipwho.is -o /tmp/ipwho.json" 2>/dev/null; then
    if $SSH "grep -q '\"success\": *true' /tmp/ipwho.json && \
             grep -q '\"ip\": *\"' /tmp/ipwho.json"; then
        CURL_IP=yes
        echo "  $($SSH "grep -o '\"ip\": *\"[^\"]*\"' /tmp/ipwho.json | head -1")"
    fi
fi
[ "$CURL_IP" = yes ] && PASSN "ipwho.is https GET + JSON parse ok" || \
    { FAILN "ipwho.is https GET failed"
      $SSH "curl -sS --max-time 20 https://ipwho.is 2>&1 | tail -3" 2>/dev/null | sed 's/^/    /'; }

# --- curl pillar 2: fetch mihomo latest amd64-v3 deb, verify sha256 ---------
STEP "curl: download latest mihomo linux-amd64-v3 deb + sha256 verify"
MIHOMO_OK=no
cat > "$WORK/mihomo-check.sh" <<'EOF'
set -eu
# normalize: strip whitespace/newlines then split fields, one per line
# (works for both pretty and compact GitHub API JSON)
curl -fsSL --max-time 60 -H "Accept: application/vnd.github+json" \
    https://api.github.com/repos/MetaCubeX/mihomo/releases/latest \
    | tr -d ' \t\n' | tr ',' '\n' > /tmp/mihomo-rel.txt
if [ ! -s /tmp/mihomo-rel.txt ] || \
   ! grep -q '"browser_download_url"' /tmp/mihomo-rel.txt; then
    echo "GitHub API response unusable (rate limit or proxy?)"
    head -c 300 /tmp/mihomo-rel.txt 2>/dev/null
    exit 1
fi
NAME=""; DIGEST=""; URL=""; IN=0
while IFS= read -r line; do
    case "$line" in
        *'"name":"mihomo-linux-amd64-v3-'*'.deb"')
            IN=1; NAME=$(printf '%s' "$line" | sed 's/.*"name":"//; s/".*//')
            DIGEST=""; URL="";;
        *'"digest":"sha256:'*)
            [ "$IN" = 1 ] && [ -z "$DIGEST" ] && \
                DIGEST=$(printf '%s' "$line" | sed 's/.*"digest":"sha256://; s/".*//');;
        *'"browser_download_url":"'*'/MetaCubeX/mihomo/releases/download/'*)
            [ "$IN" = 1 ] && [ -z "$URL" ] && \
                URL=$(printf '%s' "$line" | sed 's/.*"browser_download_url":"//; s/".*//');;
    esac
    [ "$IN" = 1 ] && [ -n "$NAME" ] && [ -n "$DIGEST" ] && [ -n "$URL" ] && break
done < /tmp/mihomo-rel.txt
[ -n "$NAME" ] && [ -n "$DIGEST" ] && [ -n "$URL" ] || { echo "asset not found in release JSON"; exit 1; }
echo "asset: $NAME"
curl -fsSL --max-time 300 -o /tmp/mihomo.deb "$URL"
echo "size: $(wc -c < /tmp/mihomo.deb) bytes"
ACTUAL=$(sha256sum /tmp/mihomo.deb | awk '{print $1}')
echo "expect: $DIGEST"
echo "actual: $ACTUAL"
[ "$ACTUAL" = "$DIGEST" ] || { echo "sha256 MISMATCH"; exit 1; }
rm -f /tmp/mihomo.deb
EOF
if MOUT=$($SSH "sh -s" < "$WORK/mihomo-check.sh" 2>&1); then
    MIHOMO_OK=yes
    echo "$MOUT" | sed 's/^/    /'
else
    echo "$MOUT" | sed 's/^/    /'
fi
[ "$MIHOMO_OK" = yes ] && PASSN "mihomo latest deb downloaded + sha256 verified" || \
    FAILN "mihomo download/sha256 verification"

# --- tool coverage: every shipped tool gets a real exercise -----------------
STEP "tools: socat TCP echo relay (host -> appliance :9901, hostfwd 2224)"
SOCAT_OK=no
$SSH "socat TCP-LISTEN:9901,fork,reuseaddr EXEC:/bin/cat" >/dev/null 2>&1 &
SOC_SSH_PID=$!
sleep 2
TOKEN="socat-ping-$$"
# /dev/tcp roundtrip in a child shell: a failed redirect must not kill us
R=$(bash -c '
    exec 3<>/dev/tcp/127.0.0.1/2224 || exit 1
    printf "%s\n" "$1" >&3
    read -r -t 5 line <&3 || exit 1
    printf "%s" "$line"
' _ "$TOKEN" 2>/dev/null)
[ "$R" = "$TOKEN" ] && SOCAT_OK=yes
kill "$SOC_SSH_PID" 2>/dev/null
[ "$SOCAT_OK" = yes ] && PASSN "socat relay echoed through the box" || \
    FAILN "socat relay broken (got: '$R')"

assert "tools: nc client (grab dropbear banner via loopback)" \
    $SSH "echo | nc -w 2 127.0.0.1 22 | grep -q SSH-2.0"
assert "tools: ethtool link detected on eth0+eth1" \
    $SSH "ethtool eth0 | grep -qi 'link detected: yes' && \
          ethtool eth1 | grep -qi 'link detected: yes'"
assert "tools: fsck.ext4 -n on the data disk (e2fsprogs)" \
    $SSH "fsck.ext4 -n /dev/vda >/dev/null 2>&1"
assert "tools: DNS resolution (busybox nslookup)" \
    $SSH "nslookup ipwho.is 2>/dev/null | grep -q Address"
assert "tools: wireguard kernel module loaded" \
    $SSH "grep -q '^wireguard' /proc/modules"
assert "tools: wg-quick strip parses wg0.conf" \
    $SSH "wg-quick strip wg0 | grep -q PrivateKey"
assert "tools: crond running" \
    $SSH "pidof crond | grep -q '[0-9]'"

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
diag_lan() { # deep post-mortem on both ends, safe even when LAN is dead
    echo "  --- diagnostics: appliance eth1 state ---"
    $SSH "ip -br addr show eth1; ip link show eth1 | head -1; \
          ethtool eth1 2>/dev/null | grep -i 'link detected'; ip neigh show dev eth1" \
        2>/dev/null | sed 's/^/    /'
    echo "  --- diagnostics: client via diag channel (slirp 2223) ---"
    $SSHDIAG "ip -br addr; ip link show eth0 | head -1; \
              ethtool eth0 2>/dev/null | grep -i 'link detected'; \
              ip neigh show dev eth0" 2>/dev/null | sed 's/^/    /'
    echo "  --- diagnostics: ARP capture while appliance pings client ---"
    ( $SSHDIAG "timeout 6 tcpdump -ni eth0 -c 4 arp or icmp" 2>&1 | sed 's/^/    cli| /' ) &
    CDUMP=$!
    $SSH "ping -c2 -W2 192.168.100.2; \
          timeout 6 tcpdump -ni eth1 -c 4 arp or icmp" 2>&1 | sed 's/^/    ap| /'
    wait $CDUMP 2>/dev/null
    echo "  --- diagnostics: client serial tail ---"
    tail -25 "$WORK/cli-serial.log" 2>/dev/null | sed 's/^/    /'
}

# L2 health first: appliance->client ping is hub-independent, so a dead link
# is distinguishable from a missing host tunnel (and self-heal can act on it)
STEP "nft: LAN L2 path up (appliance -> client)"
L2_UP=no
for _ in $(seq 1 12); do
    $SSH "ping -c1 -W2 192.168.100.2" >/dev/null 2>&1 && { L2_UP=yes; break; }
    sleep 3
done
RETRIED=no
if [ "$L2_UP" != yes ]; then
    # transport-level race insurance: restart the client VM once, re-probe
    echo "  WARN: LAN L2 path dead after first boot — restarting client VM once"
    diag_lan
    kill "$CLI_PID" 2>/dev/null; wait "$CLI_PID" 2>/dev/null
    start_client
    wait_boot "$WORK/cli-serial.log" "client(restart)" "$CLI_PID"
    RETRIED=yes
    for _ in $(seq 1 12); do
        $SSH "ping -c1 -W2 192.168.100.2" >/dev/null 2>&1 && { L2_UP=yes; break; }
        sleep 3
    done
fi
if [ "$L2_UP" = yes ]; then
    [ "$RETRIED" = yes ] && echo "  NOTE: LAN path recovered after client restart" \
        && cp -f "$WORK/cli-serial.log" out/cli-serial-restart-context.log 2>/dev/null
    PASSN "LAN L2 path up (appliance->client)"
else
    # the socket fallback is best-effort only: its listen/connect lifecycle
    # has known silent-drop failure modes (see README "socket netdev"). the
    # authoritative LAN assertion transport is tap+bridge, used on CI where
    # /dev/net/tun always exists. don't turn local transport flakiness into
    # a false ISO regression.
    if [ "$LAN_TRANSPORT" = socket ]; then
        echo "  SKIP: LAN L2 path dead over the socket fallback (best-effort transport)"
        echo "        tap+bridge on CI is the authoritative LAN test"
    else
        FAILN "LAN L2 path dead (appliance->client)"
    fi
    diag_lan
fi

STEP "nft: host reaches LAN client through tunnel (forward+masq e2e)"
if [ "$WG_TESTS" = yes ]; then
    UP=no
    for _ in $(seq 1 40); do
        ping -c1 -W2 192.168.100.2 >/dev/null 2>&1 && { UP=yes; break; }
        sleep 3
    done
    [ "$UP" = yes ] && PASSN "host reaches LAN client via tunnel (forward+masq e2e)" || \
        { FAILN "host cannot reach LAN client via tunnel"
          echo "  --- diagnostics: client alive via appliance ssh? ---"
          $SSH "ping -c1 -W2 192.168.100.2 | tail -1" 2>/dev/null | sed 's/^/    /'; }
else
    echo "  SKIP: wg assertions unavailable on this host"
fi

STEP "nft: masquerade source-IP check (tcpdump on the LAN client)"
if [ "$WG_TESTS" = yes ] && [ "$L2_UP" = yes ]; then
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
else
    echo "  SKIP: needs host tunnel + L2"
fi

STEP "nft: end-to-end iperf3 host -> LAN client (through the appliance)"
if [ "$WG_TESTS" = yes ] && [ "$L2_UP" = yes ]; then
    $SSHCLI "iperf3 -s -D" >/dev/null 2>&1
    sleep 1
    if iperf3 -c 192.168.100.2 -t 2 >/dev/null 2>&1; then
        PASSN "iperf3 through appliance NAT ok"
    else
        FAILN "iperf3 through appliance NAT"
    fi
    $SSHCLI "pkill iperf3" >/dev/null 2>&1
else
    echo "  SKIP: needs host tunnel + L2"
fi

if [ "$WG_TESTS" = yes ]; then
    assert "nft: conntrack shows masqueraded flow" \
        $SSH "conntrack -L 2>/dev/null | grep -q 'src=192.168.100.1'"
    assert "nft: LAN client reaches the hub (reverse direction)" \
        $SSHCLI "ping -c1 -W3 10.10.0.1"
else
    echo "  SKIP: wg-dependent nft assertions unavailable on this host"
fi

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
if [ "$WG_TESTS" != yes ]; then
    echo "  SKIP: wg handshake re-establishment unavailable on this host"
elif [ "$HS" = yes ]; then
    PASSN "wg handshake re-established after reboot"
else
    FAILN "wg handshake missing after reboot"
fi

assert "data disk mounted after reboot" \
    $SSH "grep -q ' /media/data ' /proc/mounts"
BC=$(grep -c 'boot complete' "$WORK/serial.log" 2>/dev/null)
[ "$BC" -ge 2 ] 2>/dev/null && PASSN "clean second boot (serial markers)" || \
    FAILN "second boot marker missing"

# --- factory defaults: boot WITHOUT a data disk ------------------------------
# proves the ISO-baked configuration path: no data disk -> factory keys and
# factory wg/nft/network configs are what keeps the box reachable.
STEP "factory boot: no data disk, ISO-baked defaults only"
qemu-system-x86_64 -m 512 $KVM -nographic \
    -cdrom "$ISO" -boot d \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2225-:22 \
    -device virtio-net-pci,netdev=n0 \
    > "$WORK/factory-serial.log" 2>&1 &
FACTORY_PID=$!

DEADLINE=$(( $(date +%s) + 420 ))
FUP=no
while :; do
    if ! kill -0 "$FACTORY_PID" 2>/dev/null; then
        echo "error: factory QEMU exited early"; tail -30 "$WORK/factory-serial.log"
        break
    fi
    grep -q 'boot complete' "$WORK/factory-serial.log" 2>/dev/null && { FUP=yes; break; }
    [ "$(date +%s)" -gt "$DEADLINE" ] && { FAILN "factory boot timeout"; break; }
    sleep 3
done
[ "$FUP" = yes ] && PASSN "factory boot completes without a data disk" || \
    FAILN "factory boot failed"

grep -q 'using factory defaults' "$WORK/factory-serial.log" 2>/dev/null && \
    PASSN "factory path taken (no data disk warning)" || \
    FAILN "factory path marker missing in serial log"

# baked ssh keys: compare serial log with what the repo resources actually bake
EK="none"
[ -f "$REPO_ROOT/resources/ssh/authorized_keys" ] && \
    EK=$(grep -cvE '^\s*(#|$)' "$REPO_ROOT/resources/ssh/authorized_keys" 2>/dev/null)
grep -q "factory ssh keys: ${EK}" "$WORK/factory-serial.log" 2>/dev/null && \
    PASSN "factory authorized_keys baked into ISO ($EK key(s))" || \
    FAILN "factory ssh key count mismatch (expected $EK)"

grep -q 'factory wg0.conf present' "$WORK/factory-serial.log" 2>/dev/null && \
    PASSN "factory wg0.conf baked into ISO" || FAILN "factory wg0.conf missing"

# sshd itself must be up in a factory boot (banner via hostfwd, no login needed)
sleep 2
B=$(echo | nc -w 3 127.0.0.1 2225 2>/dev/null | head -1)
case "$B" in SSH-2.0-*) PASSN "sshd answering on a factory boot";; *) FAILN "sshd not answering on factory boot";; esac

# fail-closed: the committed sample wg config has CHANGE-ME placeholders,
# so a factory boot must NOT bring up wireguard
if grep -q CHANGE-ME "$REPO_ROOT/resources/wireguard/wg0.conf" 2>/dev/null; then
    grep -q 'CHANGE-ME placeholders' "$WORK/factory-serial.log" 2>/dev/null && \
        PASSN "fail-closed: factory wg config with CHANGE-ME is not started" || \
        FAILN "fail-closed broken: factory wg started with CHANGE-ME"
fi
kill "$FACTORY_PID" 2>/dev/null; wait "$FACTORY_PID" 2>/dev/null; FACTORY_PID=""

# --- production injection: inject-iso.sh + boot the injected ISO -------------
# CI ISOs ship inert (no ssh keys, wg fail-closed); making one production-
# ready means baking wg0.conf + authorized_keys into the initramfs.
STEP "injection: inject-iso.sh bakes prod config into a copy of the ISO"
PROD="$WORK/prod.d"
mkdir -p "$PROD"
if command -v wg >/dev/null 2>&1; then
    PRIV=$(wg genkey) && PUB=$(printf '%s' "$PRIV" | wg pubkey)
else
    PRIV=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
    PUB=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
fi
cat > "$PROD/wg0.conf" <<EOF
[Interface]
Address = 10.10.0.2/24
PrivateKey = $PRIV
ListenPort = 51820

[Peer]
PublicKey = $PUB
Endpoint = 10.10.0.1:51820
AllowedIPs = 10.10.0.0/24
PersistentKeepalive = 25
EOF
ssh-keygen -t ed25519 -f "$WORK/inj_key" -N '' -q
cp "$WORK/inj_key.pub" "$PROD/authorized_keys"

if bash "$REPO_ROOT/scripts/inject-iso.sh" -i "$ISO" -o "$WORK/injected.iso" -c "$PROD" \
        > "$WORK/inject.log" 2>&1; then
    PASSN "inject-iso.sh produced an injected ISO"
else
    FAILN "inject-iso.sh failed"
    tail -15 "$WORK/inject.log" | sed 's/^/    /'
fi

STEP "injection: boot the injected ISO with NO data disk"
if [ -f "$WORK/injected.iso" ]; then
    qemu-system-x86_64 -m 512 $KVM -nographic \
        -cdrom "$WORK/injected.iso" -boot d \
        -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2227-:22 \
        -device virtio-net-pci,netdev=n0 \
        > "$WORK/inj-serial.log" 2>&1 &
    FACTORY_PID=$!
    DEADLINE=$(( $(date +%s) + 420 ))
    IUP=no
    while :; do
        kill -0 "$FACTORY_PID" 2>/dev/null || break
        grep -q 'boot complete' "$WORK/inj-serial.log" 2>/dev/null && { IUP=yes; break; }
        [ "$(date +%s)" -gt "$DEADLINE" ] && break
        sleep 3
    done
    [ "$IUP" = yes ] && PASSN "injected ISO boots without a data disk" || \
        { FAILN "injected ISO boot failed"; tail -20 "$WORK/inj-serial.log" | sed 's/^/    /'; }

    grep -q 'factory ssh keys: 1' "$WORK/inj-serial.log" 2>/dev/null && \
        PASSN "injected authorized_keys active in the guest" || \
        FAILN "injected ssh keys not visible in guest"

    grep -q 'CHANGE-ME placeholders' "$WORK/inj-serial.log" 2>/dev/null && \
        FAILN "injected wg0.conf wrongly rejected as CHANGE-ME" || \
        PASSN "injected wg0.conf accepted (not CHANGE-ME)"

    grep -qE 'wireguard up|wg-quick failed' "$WORK/inj-serial.log" 2>/dev/null && \
        PASSN "wireguard attempted with the injected config" || \
        FAILN "wireguard not attempted on injected ISO"

    sleep 2
    SSHINJ="ssh -i $WORK/inj_key -p 2227 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 root@127.0.0.1"
    LOGIN=no
    for _ in $(seq 1 15); do
        $SSHINJ 'true' 2>/dev/null && { LOGIN=yes; break; }
        sleep 3
    done
    [ "$LOGIN" = yes ] && PASSN "ssh login works with the injected key (no data disk)" || \
        FAILN "ssh login failed on injected ISO"
    kill "$FACTORY_PID" 2>/dev/null; wait "$FACTORY_PID" 2>/dev/null
else
    echo "  SKIP: no injected ISO to boot"
fi
FACTORY_PID=""

echo
echo "===== smoke test: $PASS passed, $FAILURES failed ====="
[ "$FAILURES" -eq 0 ] || exit 1
echo "SMOKE TEST PASSED"
