# Slinky (Slurm on Kubernetes) 운영 매뉴얼

설계 배경은 [docs/15-slurm-slinky.md](../../docs/15-slurm-slinky.md). 이 문서는 설치 · 팀 관리 · 일상 운영 · 트러블슈팅을 다룬다.

> Slinky chart와 CRD는 버전에 따라 구조가 바뀐다. 적용 전 `helm show values`와
> `kubectl api-resources | grep -i slinky`로 확인할 것.

---

## 1. 설치

```bash
# CRD + operator (operator와 webhook은 클라우드 노드에 고정)
helm install slurm-operator-crds oci://ghcr.io/slinkyproject/charts/slurm-operator-crds --version <ver>
helm install slurm-operator oci://ghcr.io/slinkyproject/charts/slurm-operator --version <ver> \
  -n slinky --create-namespace
kubectl -n slinky get pod -o wide

# gpu-slurm 노드 준비 (신규: NodeConfig, 기존: 라벨 변경)
#   sudo nodeadm init -c file://manifests/nodeadm/gpu-slurm.yaml
#   ./scripts/label-onprem-node.sh <node> gpu-slurm <block> <rack>

# Slurm 클러스터
helm install slurm oci://ghcr.io/slinkyproject/charts/slurm --version <ver> \
  -n slurm --create-namespace -f manifests/slinky/slurm-values.yaml
kubectl -n slurm get pod -o wide

# 팀 account / QOS
kubectl -n slurm exec -i <login-pod> -- bash -s < scripts/slurm-accounts.sh
```

## 2. 사용자 사용법

```bash
ssh <user>@<login-lb-ip>
sinfo                                        # 파티션 / 노드 상태
sbatch -A team-a --qos=production -p gpu -N 4 --gpus-per-node=8 train.sbatch
squeue -A team-a
sacct -j <jobid> --format=jobid,state,elapsed,alloctres
scancel <jobid>
```

멀티 노드 PyTorch 예 (`train.sbatch`):

```bash
#!/bin/bash
#SBATCH -N 4
#SBATCH --gpus-per-node=8
#SBATCH --ntasks-per-node=1
#SBATCH -t 48:00:00
export MASTER_ADDR=$(scontrol show hostnames "$SLURM_JOB_NODELIST" | head -n1)
srun torchrun --nnodes=$SLURM_NNODES --nproc_per_node=8 --node_rank=$SLURM_NODEID \
  --master_addr=$MASTER_ADDR --master_port=29500 train.py --checkpoint-dir=/checkpoints
```

## 3. 팀 관리

| 작업 | 명령 |
|---|---|
| 팀 추가 | `sacctmgr -i add account team-c` → `modify account team-c set GrpTRES=gres/gpu=N Fairshare=1 QOS=dev,production` |
| 사용자 추가 | `sacctmgr -i add user <user> Account=team-a` |
| 팀 GPU 상한 변경 | `sacctmgr -i modify account team-a set GrpTRES=gres/gpu=24` |
| 현재 설정 | `sacctmgr show assoc format=account,user,grptres,fairshare,qos` |
| fairshare 상태 | `sshare -a` |
| 우선순위 계산 내역 | `sprio -l` |
| 팀별 사용량 | `sreport cluster AccountUtilizationByUser start=<date> -t hours` |

## 4. 노드 운영

```bash
# 점검: Slurm에서 drain → 잡 종료 대기 → Kubernetes drain
scontrol update nodename=<slurm-node> state=drain reason="maintenance"
kubectl drain <k8s-node> --ignore-daemonsets --delete-emptydir-data
# 복귀
kubectl uncordon <k8s-node>
scontrol update nodename=<slurm-node> state=resume
```

gpu-slurm ↔ gpu-train 노드 이동 시: drain → `label-onprem-node.sh`로 그룹 변경 → NodeSet `replicas`와 Kueue `nominalQuota`를 함께 갱신.

## 5. 트러블슈팅

| 증상 | 확인 | 원인 / 조치 |
|---|---|---|
| operator 리소스 생성 시 webhook timeout | `kubectl -n slinky get pod -o wide` | operator가 하이브리드 노드에 있음 → 클라우드 노드로 |
| slurmd Pod Pending | `describe pod` | gpu-slurm 노드 부족, GPU toleration 누락, 노드당 GPU가 limit(8)보다 적음 |
| `sinfo`에 노드가 `down`/`unk` | `scontrol show node`, slurmd 로그 | slurmd ↔ slurmctld 통신(온프렘 Pod 네트워크), 노드 이름 불일치 |
| GPU가 Slurm에 안 보임 | `scontrol show node | grep Gres` | `GresTypes=gpu`, `gres.conf AutoDetect=nvml`, slurmd Pod의 GPU 할당 |
| 잡이 계속 PD (`AssocGrpGRES`) | `squeue -l`의 사유 | 팀 `GrpTRES` 상한 도달 (정상) |
| 잡이 계속 PD (`Priority`/`Resources`) | `sprio`, `sinfo` | 앞선 잡 대기 / 노드 부족 |
| 멀티 노드 `srun` NCCL 실패 | 잡 로그 `NCCL_DEBUG=INFO` | slurmd Pod 간 IB/RoCE, hostNetwork/SR-IOV 구성 |
| accounting 정보 없음 | `sacctmgr show cluster` | slurmdbd/MariaDB 연결, `AccountingStorageEnforce` |
