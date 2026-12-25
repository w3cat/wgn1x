#!/bin/sh
#
# wgn1x hardware probe — emit a manifest of modalias lines describing the
# hardware this machine can see. Feed the manifest to the build-probed
# GitHub workflow (or build.sh with WGN1X_MODULES_MODE=probed) to get an
# image that ships ONLY the drivers this hardware needs. See docs/probe.md.
#
# usage:
#   wgn1x-probe        print the manifest (machine readable)
#   wgn1x-probe -v     also print which driver each PCI device is
#                      currently bound to (human info, still valid manifest)
#
# IMPORTANT: run it where the appliance VM will run — the hardware view
# must match. PVE default VMs see virtio devices; probe a throwaway VM
# configured like the real one, or the PVE host itself when you pass
# physical NICs through. Details and recipes: docs/probe.md.
#
set -eu

verbose=0
[ "${1:-}" = "-v" ] && verbose=1

echo "# wgn1x hardware manifest v1"
echo "# host=$(hostname 2>/dev/null || echo unknown)"
echo "# kernel=$(uname -r)"
echo "# date=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "# lines below (pci:/usb:/input:...) are the payload; '#' lines are comments"

n=0
for f in /sys/bus/pci/devices/*/modalias; do
    [ -r "$f" ] || continue
    echo "$(cat "$f")"
    n=$((n + 1))
    if [ "$verbose" = 1 ]; then
        d="$(dirname "$f")"
        drv="$(basename "$(readlink "$d/driver" 2>/dev/null || echo '.')" 2>/dev/null || echo none)"
        echo "    # ${d##*/} driver=${drv#./}"
    fi
done

for f in /sys/bus/usb/devices/*/modalias; do
    [ -r "$f" ] || continue
    m="$(cat "$f")"
    case "$m" in
        usb:*) echo "$m"; n=$((n + 1)) ;;
    esac
done

if [ "$n" = 0 ]; then
    echo "# WARN: no PCI/USB devices found — are you in a container?" >&2
    echo "#       run this on the PVE host or inside a VM instead" >&2
fi
echo "# total: $n modalias lines"
