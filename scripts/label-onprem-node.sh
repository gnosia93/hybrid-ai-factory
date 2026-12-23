#!/usr/bin/env bash
# 이미 등록된 온프렘 노드의 그룹 라벨/taint를 붙이거나 바꾼다.
# 신규 노드는 manifests/nodeadm/<pool>.yaml NodeConfig로 등록 시점에 라벨/taint가 붙으므로 이 스크립트가 필요 없다.
#
# 사용법:
#   ./label-onprem-node.sh <node> <pool> [<block> <rack>]
#   pool: gpu-train | gpu-serve | gpu-slurm | cpu-system | cpu-batch
#   GPU 풀은 block/rack 필수 (Volcano HyperNode 토폴로지에 사용)
# 예:
#   ./label-onprem-node.sh mi-0abc gpu-train block-a rack-01
#   ./label-onprem-node.sh mi-0def cpu-batch
set -euo pipefail

node=${1:?usage: $0 <node> <pool> [<block> <rack>]}
pool=${2:?pool required}

topo=()
extra_taint=""
case $pool in
  gpu-train|gpu-serve|gpu-slurm)
    taint="nvidia.com/gpu=present:NoSchedule"
    [[ $pool == gpu-slurm ]] && extra_taint="dedicated=slurm:NoSchedule"
    block=${3:?GPU pool requires <block> <rack>}
    rack=${4:?GPU pool requires <block> <rack>}
    topo=(topology.example.com/block="$block" topology.example.com/rack="$rack") ;;
  cpu-system) taint="dedicated=system:NoSchedule" ;;
  cpu-batch)  taint="dedicated=batch:NoSchedule" ;;
  *) echo "unknown pool: $pool" >&2; exit 1 ;;
esac

if [[ $(kubectl get node "$node" -o jsonpath='{.metadata.labels.eks\.amazonaws\.com/compute-type}') != hybrid ]]; then
  echo "$node is not an EKS hybrid node" >&2
  exit 1
fi

# 이전 그룹의 taint 제거 (없으면 무시)
kubectl taint node "$node" nvidia.com/gpu- >/dev/null 2>&1 || true
kubectl taint node "$node" dedicated- >/dev/null 2>&1 || true
kubectl label node "$node" --overwrite node.example.com/pool="$pool" ${topo[@]+"${topo[@]}"}
kubectl taint node "$node" --overwrite "$taint"
[[ -n $extra_taint ]] && kubectl taint node "$node" --overwrite "$extra_taint"
echo "$node -> $pool ($taint${extra_taint:+, $extra_taint})"
