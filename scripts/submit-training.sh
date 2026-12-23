#!/usr/bin/env bash
# JobSet을 제출하고, 같은 이름의 Volcano PodGroup을 JobSet ownerReference와 함께 생성한다.
#   - minMember     = sum(replicas * parallelism)  → 모든 Pod가 동시에 배치될 때만 bind
#   - minResources  = Pod 수 * Pod당 GPU          → enqueue 단계에서 GPU 총량 확인
#   - ownerReference → JobSet 삭제 시 PodGroup도 자동 삭제
# JobSet은 Kueue가 생성 즉시 suspend하므로 PodGroup이 Pod보다 먼저 준비된다.
#
# 사용법: ./submit-training.sh manifests/training/pytorch-jobset.yaml
set -euo pipefail

file=${1:?usage: $0 <jobset.yaml>}

ref=$(kubectl create -f "$file" -o jsonpath='{.metadata.namespace}/{.metadata.name}')
ns=${ref%/*}
name=${ref#*/}

kubectl -n "$ns" get jobset "$name" -o json | python3 -c '
import json, sys
js = json.load(sys.stdin)
meta, ann = js["metadata"], js["metadata"].get("annotations", {})

members, gpus = 0, 0
for rj in js["spec"]["replicatedJobs"]:
    job = rj["template"]["spec"]
    pods = rj.get("replicas", 1) * job.get("parallelism", 1)
    tmpl = job["template"]
    rjname, want = rj["name"], meta["name"]
    group = tmpl.get("metadata", {}).get("annotations", {}).get("scheduling.k8s.io/group-name")
    if group != meta["name"]:
        sys.exit(f"replicatedJob {rjname}: annotation scheduling.k8s.io/group-name must be {want!r}, got {group!r}")
    if tmpl["spec"].get("schedulerName") != "volcano":
        sys.exit(f"replicatedJob {rjname}: schedulerName must be volcano")
    per_pod = sum(int(c.get("resources", {}).get("limits", {}).get("nvidia.com/gpu", 0))
                  for c in tmpl["spec"]["containers"])
    members += pods
    gpus += pods * per_pod

spec = {
    "minMember": members,
    "minResources": {"nvidia.com/gpu": str(gpus)},
    "queue": ann.get("gang.example.com/volcano-queue", "onprem-gpu"),
}
tier = ann.get("gang.example.com/network-topology-highest-tier")
if tier:
    spec["networkTopology"] = {"mode": "hard", "highestTierAllowed": int(tier)}

print(json.dumps({
    "apiVersion": "scheduling.volcano.sh/v1beta1",
    "kind": "PodGroup",
    "metadata": {
        "name": meta["name"],
        "namespace": meta["namespace"],
        "ownerReferences": [{
            "apiVersion": js["apiVersion"], "kind": "JobSet",
            "name": meta["name"], "uid": meta["uid"],
            "controller": False, "blockOwnerDeletion": False,
        }],
    },
    "spec": spec,
}))
' | kubectl create -f -

echo "submitted $ns/$name"
echo "  kueue:   kubectl -n $ns get workloads"
echo "  volcano: kubectl -n $ns get podgroup $name -o wide"
