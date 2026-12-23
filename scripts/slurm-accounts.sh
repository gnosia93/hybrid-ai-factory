#!/usr/bin/env bash
# Slinky Slurm 클러스터의 팀 account / QOS / fairshare 초기 설정
# Kueue 설계(manifests/kueue/queues.yaml)와 같은 개념을 Slurm 네이티브로 구성한다.
#
#   Kueue ClusterQueue nominalQuota  ↔  account GrpTRES=gres/gpu=N
#   Kueue fairSharing.weight          ↔  account Fairshare
#   WorkloadPriorityClass production/dev ↔ QOS production/dev (Priority, Preempt)
#
# 사용법: login 또는 controller Pod 안에서 실행 (sacctmgr 필요)
#   kubectl -n slurm exec -it <login-pod> -- bash -s < scripts/slurm-accounts.sh
# 값은 gpu-slurm 노드 그룹 용량(예: 4노드 x 8GPU = 32)에 맞출 것.
set -euo pipefail

S="sacctmgr -i"

# QOS: production이 dev를 선점(REQUEUE)
$S add qos dev        Priority=100  || true
$S add qos production Priority=1000 Preempt=dev PreemptMode=requeue || true

# 팀 account: GPU 상한(GrpTRES)과 fairshare
# GrpTRES는 "하드 상한"이다. Kueue처럼 "기본 16 + 유휴 시 16 더 빌림"을 흉내 내려면 상한을 32로 두고
# fairshare(사용량이 많은 팀은 우선순위 하락)와 QOS 선점으로 균형을 맞춘다.
# Kueue의 lendingLimit(최소 보장량)에 정확히 대응하는 기능은 없다.
for team in team-a team-b; do
  $S add account "$team" Description="$team" Organization=ml || true
  $S modify account "$team" set GrpTRES=gres/gpu=32 Fairshare=1 QOS=dev,production DefaultQOS=dev
done

# 사용자 등록 예: sacctmgr -i add user <user> Account=team-a
echo "done. 확인: sacctmgr show assoc format=account,user,grptres,fairshare,qos"
