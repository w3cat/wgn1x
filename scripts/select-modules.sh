#!/usr/bin/env bash
#
# wgn1x module selector — rebuilds lib/modules/<kver> with a minimal set.
#
#   mode=core   : fixed minimal set every appliance needs
#                 (virtio, wireguard, netfilter/nft, ext4, af_packet)
#   mode=probed : core + every module matched from a probe.sh manifest.
#                 Each manifest modalias (a pure hardware fact, e.g.
#                 pci:v00008086d00001533...) is matched against the FULL
#                 modules.alias shipped by Alpine, then the dependency
#                 closure is pulled in via modules.dep. Unmatched devices
#                 are reported loudly so missing drivers are visible.
#
# Called by build.sh; runs on the host, not inside the chroot.
#
set -euo pipefail

usage() {
    echo "usage: select-modules.sh <path/to/lib/modules/<kver>> <core|probed> [manifest]" >&2
    exit 2
}
KMODDIR="${1:?$(usage)}"
MODE="${2:?$(usage)}"
MANIFEST="${3:-}"

[ -d "$KMODDIR" ] || { echo "error: $KMODDIR not a directory"; exit 1; }
[ "$MODE" = core ] || [ "$MODE" = probed ] || usage
if [ "$MODE" = probed ]; then
    [ -n "$MANIFEST" ] && [ -r "$MANIFEST" ] || { \
        echo "error: probed mode needs a manifest file (probe.sh output)"; exit 1; }
fi

DEP="$KMODDIR/modules.dep"
ALIAS="$KMODDIR/modules.alias"
[ -r "$DEP" ] || { echo "error: $DEP missing"; exit 1; }

# ------------------------------------------------------------ indexes ------
# module path -> its dependencies (full paths, space separated)
declare -A DEPS_OF=()
# module name (no .ko*) -> path
declare -A PATH_OF=()
while IFS= read -r line; do
    [ -n "$line" ] || continue
    p="${line%%:*}"
    rest="${line#*:}"
    DEPS_OF["$p"]="${rest# }"
    b="${p##*/}"
    PATH_OF["${b%%.ko*}"]="$p"
done < "$DEP"
TOTAL=$(find "$KMODDIR" -name '*.ko*' | wc -l)

# ------------------------------------------------------- seed set ----------
# Fixed minimum: everything rcS/wg/nft/data-disk boot needs, regardless of
# what hardware probe finds. Directories (trailing /) pull whole subtrees.
SEEDS=(
    kernel/drivers/virtio/
    kernel/drivers/block/virtio_blk.ko.gz
    kernel/drivers/scsi/virtio_scsi.ko.gz
    kernel/drivers/net/virtio_net.ko.gz
    kernel/drivers/net/wireguard/     # wireguard.ko lives here since 5.6
    kernel/net/netfilter/
    kernel/fs/ext4/
    kernel/net/packet/af_packet.ko.gz
)

declare -A KEEP=()
queue=()

add_path() { # add a module path + let BFS below pull its deps
    local p="$1"
    [ -n "$p" ] || return 1
    if [ -z "${KEEP[$p]:-}" ]; then KEEP["$p"]=1; queue+=("$p"); fi
    return 0
}

for s in "${SEEDS[@]}"; do
    hit=0
    if [ "${s%/}" != "$s" ]; then                     # directory seed
        d="${s%/}"
        for p in "${!DEPS_OF[@]}"; do                 # keys are full paths
            if [[ "$p" == "$d"/* ]]; then add_path "$p"; hit=1; fi
        done
    else                                              # file seed: must exist
        if [ -f "$KMODDIR/$s" ]; then add_path "$s"; hit=1; fi
    fi
    [ "$hit" = 1 ] || { echo "error: seed '$s' matched no module - kernel layout changed?"; exit 1; }
done

# ------------------------------------------------------- probed set --------
UNMATCHED=()
if [ "$MODE" = probed ]; then
    [ -r "$ALIAS" ] || { echo "error: $ALIAS missing"; exit 1; }
    # alias lines: "alias <pattern> <module>" -> TSV pattern<TAB>module
    awk '$1 == "alias" && NF >= 3 { print $2 "\t" $3 }' "$ALIAS" > "${TMPDIR:-/tmp}/wm-aliases.$$"
    ALIASES="${TMPDIR:-/tmp}/wm-aliases.$$"
    trap 'rm -f "$ALIASES"' EXIT

    n_total=0; n_matched=0
    while IFS= read -r m; do
        m="$(printf '%s' "$m" | tr -d '[:space:]')"
        [ -n "$m" ] || continue
        case "$m" in \#*) continue ;; esac
        n_total=$((n_total + 1))
        hit=""
        while IFS=$'\t' read -r pat mod; do
            # patterns use only '*' wildcards; bash glob matches those
            if [[ "$m" == $pat ]]; then
                hit="$hit $mod"
            fi
        done < "$ALIASES"
        if [ -n "$hit" ]; then
            n_matched=$((n_matched + 1))
            for mod in $hit; do
                [ -n "${PATH_OF[$mod]:-}" ] && add_path "${PATH_OF[$mod]}"
            done
        else
            UNMATCHED+=("$m")
        fi
    done < <(grep -Ev '^[[:space:]]*(#|$)' "$MANIFEST")
    echo "probe: $n_matched/$n_total devices matched to modules"
    if [ "${#UNMATCHED[@]}" -gt 0 ]; then
        echo "WARN: unmatched devices (no module in this kernel):"
        printf '  %s\n' "${UNMATCHED[@]}"
    fi
fi

# --------------------------------------------------- dependency closure ----
while [ "${#queue[@]}" -gt 0 ]; do
    p="${queue[0]}"; queue=("${queue[@]:1}")
    for d in ${DEPS_OF["$p"]:-}; do
        [ -n "$d" ] && add_path "$d"
    done
done

# ------------------------------------------------------- rebuild tree ------
NEW="$KMODDIR.new"
rm -rf "$NEW"
mkdir -p "$NEW"
for f in modules.builtin modules.builtin.modinfo modules.order \
         modules.builtin.alias.bin modules.builtin.bin; do
    [ -f "$KMODDIR/$f" ] && cp "$KMODDIR/$f" "$NEW/"
done
for p in "${!KEEP[@]}"; do
    mkdir -p "$NEW/$(dirname "$p")"
    cp "$KMODDIR/$p" "$NEW/$p"
done
rm -rf "$KMODDIR"
mv "$NEW" "$KMODDIR"

echo "modules: $TOTAL -> ${#KEEP[@]}"
echo "selected set:"
printf '  %s\n' "${!KEEP[@]}" | sort
