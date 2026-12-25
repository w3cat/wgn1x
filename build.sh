#!/usr/bin/env bash
#
# wgn1x build script
# Alpine minirootfs -> RAM-only WireGuard/nft appliance ISO
#
# Approach based on palen1x (https://github.com/palera1n/palen1x)
# See docs/ for the design spec.
#
set -euo pipefail

# ------------------------------------------------------------------ config --
ALPINE_BRANCH="${ALPINE_BRANCH:-v3.24}"
ALPINE_VERSION="${ALPINE_VERSION:-3.24.4}"
ARCH="${ARCH:-x86_64}"
MIRROR="${MIRROR:-https://dl-cdn.alpinelinux.org/alpine}"
VERSION="${VERSION:-$(date +%Y%m%d)}"
OUT="${OUT:-out}"
WORK="${WORK:-work}"
ROOTFS="$WORK/rootfs"
ISO="$WORK/iso"

STEP() { printf '\033[1;32m==> %s\033[0m\n' "$*"; }
WARN() { printf '\033[1;33m[WARN] %s\033[0m\n' "$*"; }

[ "$(id -u)" = 0 ] || { echo "error: run as root (sudo ./build.sh)"; exit 1; }

# run from the repo root regardless of caller's cwd
cd "$(dirname "$(readlink -f "$0")")"

umount_all() {
    umount "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys" 2>/dev/null || true
}
trap umount_all EXIT

# ---------------------------------------------------------------- fetch ----
STEP "wgn1x $VERSION — Alpine $ALPINE_VERSION / $ARCH"
rm -rf "$WORK" "$OUT"
mkdir -p "$ROOTFS" "$ISO/boot/grub" "$OUT"

ROOTFS_URL="$MIRROR/$ALPINE_BRANCH/releases/$ARCH/alpine-minirootfs-$ALPINE_VERSION-$ARCH.tar.gz"
STEP "fetching minirootfs"
TARBALL="alpine-minirootfs-$ALPINE_VERSION-$ARCH.tar.gz"
curl -fsSL --retry 5 --retry-delay 3 -o "$WORK/$TARBALL" "$ROOTFS_URL"
curl -fsSL --retry 5 --retry-delay 3 -o "$WORK/$TARBALL.sha256" "$ROOTFS_URL.sha256"
(cd "$WORK" && sha256sum -c "$TARBALL.sha256" --status && echo "sha256 OK")
tar -xzf "$WORK/$TARBALL" -C "$ROOTFS"

# ------------------------------------------------------------- chroot apk --
STEP "apk: installing packages"
mount --bind /dev "$ROOTFS/dev"
mount -t proc /proc "$ROOTFS/proc"
mount -t sysfs /sys "$ROOTFS/sys"
cp /etc/resolv.conf "$ROOTFS/etc/"

cat > "$ROOTFS/etc/apk/repositories" <<EOF
$MIRROR/$ALPINE_BRANCH/main
$MIRROR/$ALPINE_BRANCH/community
EOF

apk_env() {  # apk_env <args...> — run apk in chroot with retry + optional CA env
    local attempt
    for attempt in 1 2 3 4 5; do
        if chroot "$ROOTFS" env ${APK_ENV:-} apk "$@" 2>&1; then
            return 0
        fi
        WARN "apk $* failed (attempt $attempt/5), retrying in 5s"
        sleep 5
    done
    return 1
}

# some CI/sandbox networks TLS-intercept; if apk distrusts the mirror,
# temporarily use the host CA bundle (restored right after).
# note: paths must exist *inside* the chroot, so point SSL_CERT_FILE there.
if ! chroot "$ROOTFS" apk update --quiet 2>/dev/null; then
    HOST_CA="${SSL_CERT_FILE:-/etc/ssl/certs/ca-certificates.crt}"
    [ -f "$HOST_CA" ] || HOST_CA=/etc/ssl/certs/ca-certificates.crt
    cp "$ROOTFS/etc/ssl/certs/ca-certificates.crt" "$WORK/ca-bundle.orig" 2>/dev/null || true
    cp "$HOST_CA" "$ROOTFS/etc/ssl/certs/ca-certificates.crt"
    ln -sf certs/ca-certificates.crt "$ROOTFS/etc/ssl/cert.pem"
    APK_ENV="SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"
    APK_CA_INJECTED=yes
fi
apk_env update || true   # tolerate a flaky repo as long as add() finds packages

grep -vE '^\s*(#|$)' resources/packages.txt > "$ROOTFS/tmp/packages.txt"
apk_env add --no-scripts $(cat "$ROOTFS/tmp/packages.txt")
if [ "${APK_CA_INJECTED:-}" = yes ] && [ -f "$WORK/ca-bundle.orig" ]; then
    mv "$WORK/ca-bundle.orig" "$ROOTFS/etc/ssl/certs/ca-certificates.crt"
fi
rm -rf "$ROOTFS/var/cache/apk/"*

# linux-lts pulls in dozens of linux-firmware-* blobs we don't need in a VM
STEP "removing firmware blobs (VM needs none)"
du -sh "$ROOTFS/lib/firmware" 2>/dev/null || true
rm -rf "$ROOTFS/lib/firmware"

# -------------------------------------------------------------- our files --
STEP "installing wgn1x configuration and scripts"

cp resources/inittab             "$ROOTFS/etc/inittab"
cp resources/issue               "$ROOTFS/etc/issue"
cp resources/hostname            "$ROOTFS/etc/hostname"
cp resources/hosts               "$ROOTFS/etc/hosts"
echo "wgn1x $VERSION" > "$ROOTFS/etc/wgn1x-version"

install -d -m 755 \
    "$ROOTFS/etc/wireguard" \
    "$ROOTFS/etc/nftables.d" \
    "$ROOTFS/etc/sysctl.d" \
    "$ROOTFS/etc/wgn1x" \
    "$ROOTFS/etc/dropbear" \
    "$ROOTFS/etc/crontabs" \
    "$ROOTFS/media/data" \
    "$ROOTFS/root/.ssh"

cp resources/wireguard/wg0.conf        "$ROOTFS/etc/wireguard/wg0.conf"
cp resources/nftables/rules.nft        "$ROOTFS/etc/nftables.d/rules.nft"
cp resources/sysctl/10-forward.conf    "$ROOTFS/etc/sysctl.d/10-forward.conf"
cp resources/sysctl/20-tuning.conf     "$ROOTFS/etc/sysctl.d/20-tuning.conf"
cp resources/wgn1x/network.conf        "$ROOTFS/etc/wgn1x/network.conf"
cp resources/crontabs/root             "$ROOTFS/etc/crontabs/root"

# factory ssh access: bake resources/ssh/authorized_keys into the ISO (optional).
# Skipped when the file is absent/empty -> factory boots have no key, use console.
if [ -s resources/ssh/authorized_keys ]; then
    cp resources/ssh/authorized_keys "$ROOTFS/root/.ssh/authorized_keys"
    chmod 700 "$ROOTFS/root/.ssh"
    chmod 600 "$ROOTFS/root/.ssh/authorized_keys"
    echo "factory ssh authorized_keys baked into ISO ($(grep -cvE '^\s*(#|$)' resources/ssh/authorized_keys) key(s))"
fi
cp resources/mkinitfs/features.d/wgn1x.modules \
                                       "$ROOTFS/etc/mkinitfs/features.d/wgn1x.modules"

install -m 755 scripts/rcS             "$ROOTFS/etc/rcS"
install -m 755 scripts/wgn1x           "$ROOTFS/usr/bin/wgn1x"
install -m 755 scripts/probe.sh        "$ROOTFS/usr/bin/wgn1x-probe"

# console is the trust boundary: root shell without password (docs/README)
sed -i 's/^root:[^:]*:/root::/' "$ROOTFS/etc/shadow"

# kernel executes /init inside the initramfs -> busybox init -> /etc/inittab
ln -sf sbin/init "$ROOTFS/init"

# modprobe must exist for kernel request_module (on-demand module loading)
[ -e "$ROOTFS/sbin/modprobe" ] || ln -sf /usr/bin/kmod "$ROOTFS/sbin/modprobe"

# ------------------------------------------------- trim kernel modules -----
# MODULES_MODE:
#   full   (default) — whole whitelisted subtrees via mkinitfs; boots anywhere
#   core             — fixed minimum (virtio/wireguard/netfilter/ext4)
#   probed           — core + drivers matched from a probe.sh manifest
#                      (see docs/probe.md and scripts/select-modules.sh)
KVER="$(ls "$ROOTFS/lib/modules" | head -n1)"
MODULES_MODE="${WGN1X_MODULES_MODE:-full}"
MODULES_FILE="${WGN1X_MODULES_FILE:-}"
STEP "trimming kernel modules (mode=$MODULES_MODE, $KVER)"

if [ "$MODULES_MODE" = full ]; then
    if chroot "$ROOTFS" /sbin/mkinitfs -F wgn1x -k -t /tmp -q "$KVER"; then
        if [ -d "$ROOTFS/tmp/lib/modules" ]; then
            rm -rf "$ROOTFS/lib/modules"
            mv "$ROOTFS/tmp/lib/modules" "$ROOTFS/lib/modules"
            echo "module set trimmed (whitelist + dependency closure)"
        else
            WARN "mkinitfs tmpdir not found, keeping FULL module set"
        fi
    else
        WARN "mkinitfs failed, keeping FULL module set"
    fi
else
    # rebuild lib/modules directly; depmod below regenerates the index files
    bash scripts/select-modules.sh "$ROOTFS/lib/modules/$KVER" \
        "$MODULES_MODE" ${MODULES_FILE:+"$MODULES_FILE"}
fi

STEP "stripping + compressing modules"
find "$ROOTFS/lib/modules" -type f -name '*.ko' | while read -r m; do
    strip --strip-unneeded "$m" 2>/dev/null || true
    xz -9e -T0 "$m"
done
chroot "$ROOTFS" depmod -a "$KVER"

STEP "stripping binaries"
find "$ROOTFS/bin" "$ROOTFS/sbin" "$ROOTFS/usr/bin" "$ROOTFS/usr/sbin" "$ROOTFS/usr/lib" \
    -type f 2>/dev/null | while read -r f; do
    if head -c 4 "$f" | grep -q $'\x7fELF'; then
        strip --strip-unneeded "$f" 2>/dev/null || true
    fi
done

# ---------------------------------------------------------------- pack -----
STEP "packing rootfs as initramfs"
umount_all   # sysfs/devtmpfs/proc must be unmounted before cleanup

rm -rf "$ROOTFS/tmp"/* "$ROOTFS/var/cache/apk"/* "$ROOTFS/etc/resolv.conf"
mkdir -p "$ROOTFS/tmp"

cp "$ROOTFS/boot/vmlinuz-lts" "$ISO/boot/vmlinuz"
rm -rf "$ROOTFS/boot"/* "$ROOTFS/tmp/lib"

(cd "$ROOTFS" && find . -print0 | cpio --null -o -H newc --quiet \
    | xz -9e -C crc32 -T0) > "$ISO/boot/initramfs.xz"

# sanity guard: a runaway initramfs means trimming failed silently
INITRAMFS_MB=$(($(stat -c %s "$ISO/boot/initramfs.xz") / 1024 / 1024))
echo "initramfs.xz: ${INITRAMFS_MB} MB"
[ "$INITRAMFS_MB" -lt 100 ] || {
    echo "error: initramfs unexpectedly large (${INITRAMFS_MB} MB) — module trimming failed"
    exit 1
}

cat > "$ISO/boot/grub/grub.cfg" <<EOF
set timeout=0
set default=0
menuentry "wgn1x" {
    linux /boot/vmlinuz console=tty0 console=ttyS0,115200 quiet loglevel=3 wgn1x.datawait=5
    initrd /boot/initramfs.xz
}
EOF

STEP "creating ISO"
grub-mkrescue -o "$OUT/wgn1x-$VERSION-$ARCH.iso" "$ISO"

(cd "$OUT" && sha256sum "wgn1x-$VERSION-$ARCH.iso" > "wgn1x-$VERSION-$ARCH.iso.sha256")

STEP "done — artifacts:"
ls -lh "$OUT"
