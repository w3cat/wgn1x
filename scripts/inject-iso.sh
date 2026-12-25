#!/usr/bin/env bash
# inject-iso.sh — bake production configuration into a wgn1x ISO.
#
# The ISOs built by CI are INERT by design: no ssh keys (console only),
# wg0.conf holds CHANGE-ME placeholders and rcS refuses to start wireguard.
# To make one production-ready, inject real config into the initramfs and
# repack a new ISO:
#
#   scripts/inject-iso.sh -i wgn1x-v0.1.0-x86_64.iso -o prod.iso -c prod.d/
#
# prod.d/ (a plain directory):
#   wg0.conf         required   -> /etc/wireguard/wg0.conf   (600)
#   authorized_keys  required   -> /root/.ssh/authorized_keys (600)
#   network.conf     optional   -> /etc/wgn1x/network.conf
#   rules.nft        optional   -> /etc/nftables.d/rules.nft
#
# Data-disk overrides still win over everything baked here, so injected
# config stays a fallback layer, not a lock-in.
#
# Requirements on the injection host (Debian/PVE):
#   apt install xorriso cpio xz-utils grub-pc-bin grub-efi-amd64-bin mtools
# Run as root (the initramfs contains device nodes).
set -euo pipefail

usage() {
    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

IN_ISO=""; OUT_ISO=""; PROD=""
while getopts "i:o:c:h" opt; do
    case "$opt" in
        i) IN_ISO="$OPTARG" ;;
        o) OUT_ISO="$OPTARG" ;;
        c) PROD="$OPTARG" ;;
        *) usage ;;
    esac
done
[ -n "$IN_ISO" ] && [ -n "$OUT_ISO" ] && [ -n "$PROD" ] || usage
[ -f "$IN_ISO" ] || { echo "error: input ISO not found: $IN_ISO"; exit 1; }
[ -d "$PROD" ] || { echo "error: prod config dir not found: $PROD"; exit 1; }
[ "$(realpath "$IN_ISO")" != "$(realpath "$OUT_ISO")" ] || \
    { echo "error: output must be a NEW file (never overwrite the source ISO)"; exit 1; }

for dep in xorriso cpio xz grub-mkrescue sha256sum; do
    command -v "$dep" >/dev/null 2>&1 || {
        echo "error: missing '$dep' — install: apt install xorriso cpio xz-utils grub-pc-bin grub-efi-amd64-bin mtools"
        exit 1
    }
done
[ "$(id -u)" = 0 ] || echo "WARN: not root — device nodes in the initramfs may not extract"

die() { echo "error: $*"; exit 1; }

# ---- validate prod inputs BEFORE touching the ISO --------------------------
WG="$PROD/wg0.conf"
AK="$PROD/authorized_keys"
[ -f "$WG" ] || die "$PROD/wg0.conf is required"
[ -f "$AK" ] || die "$PROD/authorized_keys is required"

grep -q CHANGE-ME "$WG" && \
    die "wg0.conf still contains CHANGE-ME placeholders — refusing to inject an unusable config"
grep -qE '^Address *= *[^ ]+' "$WG" || die "wg0.conf has no Address"
grep -qE '^PrivateKey *= *[^ ]+' "$WG" || die "wg0.conf has no PrivateKey"
grep -qE '^PublicKey *= *[^ ]+' "$WG" || die "wg0.conf has no PublicKey (the VPS hub's)"

KEYS=$(grep -cvE '^\s*(#|$)' "$AK" || true)
[ "$KEYS" -ge 1 ] || die "authorized_keys contains no usable keys"
while IFS= read -r line; do
    case "$line" in ''|\#*) continue ;; esac
    echo "$line" | grep -qE '^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp[0-9]+|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com) ' || \
        die "authorized_keys has a line that is not a public key: ${line:0:40}..."
done < "$AK"

if [ -f "$PROD/rules.nft" ]; then
    if command -v nft >/dev/null 2>&1; then
        nft -c -f "$PROD/rules.nft" || die "rules.nft fails nft -c syntax check"
    else
        echo "WARN: nft not installed — skipping rules.nft syntax check"
    fi
fi
if [ -f "$PROD/network.conf" ]; then
    grep -qE '^IFACE=' "$PROD/network.conf" || die "network.conf has no IFACE="
    grep -qE '^MODE=' "$PROD/network.conf" || die "network.conf has no MODE="
fi

# ---- extract the ISO and unpack the initramfs ------------------------------
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
ISOROOT="$WORK/iso"
ROOT="$WORK/rootfs"

echo "==> extracting $IN_ISO"
xorriso -osirrox on -indev "$IN_ISO" -extract / "$ISOROOT" >/dev/null 2>&1 \
    || die "could not extract ISO (xorriso)"
INITRAMFS=$(find "$ISOROOT" -name 'initramfs*' -type f | head -n1)
[ -n "$INITRAMFS" ] || die "no initramfs file inside the ISO"

echo "==> unpacking $(basename "$INITRAMFS")"
mkdir -p "$ROOT"
(cd "$ROOT" && xz -dc "$INITRAMFS" | cpio -idm --quiet) \
    || die "initramfs unpack failed"
[ -d "$ROOT/etc" ] || die "unpacked tree has no /etc — wrong initramfs?"

# ---- inject -----------------------------------------------------------------
echo "==> injecting production config ($KEYS ssh key(s))"
install -d -m 700 "$ROOT/root/.ssh" "$ROOT/etc/wireguard" "$ROOT/etc/wgn1x" "$ROOT/etc/nftables.d"
install -m 600 "$WG" "$ROOT/etc/wireguard/wg0.conf"
install -m 600 "$AK" "$ROOT/root/.ssh/authorized_keys"
[ -f "$PROD/network.conf" ] && install -m 644 "$PROD/network.conf" "$ROOT/etc/wgn1x/network.conf"
[ -f "$PROD/rules.nft" ] && install -m 644 "$PROD/rules.nft" "$ROOT/etc/nftables.d/rules.nft"

# ---- repack initramfs (same parameters as build.sh) and rebuild the ISO -----
echo "==> repacking initramfs"
(cd "$ROOT" && find . -print0 | cpio --null -o -H newc --quiet \
    | xz -9e -C crc32 -T0) > "$INITRAMFS"

echo "==> building $OUT_ISO"
grub-mkrescue -o "$OUT_ISO" "$ISOROOT" >/dev/null 2>&1 || die "grub-mkrescue failed"

echo "==> injected ISO ready: $OUT_ISO"
ls -lh "$OUT_ISO"
(cd "$(dirname "$OUT_ISO")" && sha256sum "$(basename "$OUT_ISO")" > "$(basename "$OUT_ISO").sha256")
echo "==> WARNING: this ISO now contains your wg PRIVATE key — distribute like a secret"
