# 10. 훈련: 온프렘 GPU 멀티 노드 분산 학습 — Kueue(팀 쿼터) + Volcano(gang 배치)

## 전제

- EKS 컨트롤 플레인과 일반 워크로드는 AWS(VPC 노드), **GPU는 온프렘 하이브리드 노드에만** 있음
- 분산 학습 Pod는 **모두 온프렘**에 있어야 함 (NCCL 트래픽이 VPN/DX를 건너면 안 됨)
- 요구사항
  - Slurm처럼 **팀 단위 GPU 쿼터, 우선순위, fair share** → Kueue
  - **GPU가 전부 확보됐을 때만 Pod를 한꺼번에 배치** (scheduler 레벨 gang) → Volcano

## 역할 분담

같은 기능을 두 시스템이 동시에 하면 서로 충돌하므로 기능마다 담당을 하나로 정한다.

| 기능 | 담당 | 끄는 쪽 |
|---|---|---|
| 팀 쿼터, 빌려 쓰기/빌려주기 | Kueue ClusterQueue + cohort | Volcano Queue는 1개, capability 없음 |
| 우선순위, 선점 | Kueue WorkloadPriorityClass + preemption | Volcano `preempt`, `reclaim` action 끔 |
| fair share | Kueue fairSharing (선택: admissionFairSharing) | Volcano 쪽 DRF 등 사용 안 함 |
| gang (모든 Pod 동시 bind) | Volcano PodGroup `minMember` | – |
| 토폴로지 (같은 rack/block) | Volcano HyperNode + `networkTopology` | Kueue TAS 사용 안 함 |
| GPU 단편화 방지 | Volcano `binpack` | – |
| 장시간 배치 실패 시 쿼터 반환 | Kueue `waitForPodsReady` | – |

충돌 예시 (그래서 끄는 이유):
- **선점을 둘 다 켜면**: Kueue는 "team-b가 빌려간 GPU를 회수"하려고 잡 X를 내리는데, Volcano는 자기 기준으로 잡 Y를 죽인다. 엉뚱한 잡이 죽고 쿼터 계산이 어긋남
- **토폴로지를 둘 다 하면**: Kueue TAS가 Pod마다 노드를 미리 정해(nodeSelector) 넣으므로, Volcano는 그 노드에만 배치 가능. Volcano가 더 좋은 자리를 찾을 수 없고 둘의 판단이 다르면 gang이 영원히 안 맞음
- **쿼터를 둘 다 걸면**: Kueue가 admit한 잡이 Volcano Queue capability에 막혀 Pending → 쿼터만 잡고 실행 안 됨

## 제출 흐름

```
사용자 ── submit-training.sh ──▶ JobSet (team-a, priority=production) + PodGroup(minMember=4)
                                    │
  Kueue   ① JobSet suspend → team-a 대기열
          ② 쿼터(16 + 빌릴 수 있는 GPU) ≥ 32 → admit, nodeSelector/toleration 주입, unsuspend
                                    │
  Volcano ③ Pod 4개 생성됨, schedulerName=volcano
          ④ 같은 rack(HyperNode tier 1)에 4노드 x 8GPU 자리가 있을 때만 4개 동시 bind
                                    │
  Kueue   ⑤ 15분 내 전부 Ready 아님 → evict → 쿼터 반환 → backoff 후 requeue
  JobSet  ⑥ 학습 중 Pod 하나 실패 → 전체 재시작(maxRestarts) → 체크포인트에서 재개
```

## Slurm 개념 대응

| Slurm | Kueue |
|---|---|
| account | ClusterQueue (팀별) |
| GrpTRES=gres/gpu=16 | `nominalQuota: 16` |
| 다른 account 유휴 자원 사용 | cohort + `borrowingLimit` |
| 최소 보장량 | `lendingLimit` (nominal - lending = 항상 보장) |
| shares / fairshare | `fairSharing.weight`, (선택) admissionFairSharing |
| QOS priority, PreemptMode | WorkloadPriorityClass + `preemption` |
| partition | ResourceFlavor |
| `sbatch` | `scripts/submit-training.sh` |
| `squeue` | `kubectl get workloads -A`, `kubectl get podgroup -A` |

## 하이브리드 노드 특이사항

- **컨트롤러/웹훅은 클라우드 노드에**: Kueue, JobSet, Volcano(scheduler, controller, admission webhook), GPU Operator controller는 nodeAffinity로 `eks.amazonaws.com/compute-type NotIn [hybrid]`. 컨트롤 플레인이 온프렘 Pod IP로 라우팅되지 않는 문제를 피함
- **온프렘 GPU 노드 taint**: `nvidia.com/gpu=present:NoSchedule`. Kueue ResourceFlavor가 admit된 학습 Pod에만 toleration을 붙여 줌
- **노드 그룹과 토폴로지 라벨**: 온프렘 노드는 `manifests/nodeadm/<pool>.yaml` NodeConfig로 등록하면서 그룹 라벨(`node.example.com/pool`), taint, rack/block 라벨을 붙인다. 기존 노드는 `scripts/label-onprem-node.sh`
- **쿼터 = 실제 용량**: 팀 nominalQuota 합계 = 온프렘 GPU 총량. 노드 추가/제거/장애 장기화 시 함께 갱신 (차이가 크면 Kueue admit → Volcano 대기 → timeout 반복)
- **체크포인트는 온프렘 공유 스토리지**

## 적용 순서

```bash
# 0. 설치: JobSet, Kueue, Volcano(v1.12+, HyperNode 지원), GPU Operator — controller는 클라우드 노드에
# 1. 노드 준비
#    신규: sudo nodeadm init -c file://manifests/nodeadm/<pool>.yaml
#    기존: ./scripts/label-onprem-node.sh <node> <pool> [<block> <rack>]
# 2. Kueue 설정(manifests/kueue/kueue-config.yaml) 반영 후 controller 재시작
# 3. Volcano scheduler 설정 반영 후 scheduler 재시작
kubectl apply -f manifests/volcano/scheduler-config.yaml
kubectl -n volcano-system rollout restart deploy/volcano-scheduler
# 4. Volcano Queue / HyperNode, Kueue 팀 큐
kubectl apply -f manifests/volcano/queue-and-topology.yaml
kubectl apply -f manifests/kueue/queues.yaml
# 5. 잡 제출
./scripts/submit-training.sh manifests/training/pytorch-jobset.yaml
```

## 확인

```bash
kubectl get clusterqueue -o wide                 # 팀별 대기/사용 GPU, 빌려 쓴 양
kubectl -n team-a get workloads                  # ADMITTED / 선점·evict 사유
kubectl -n team-a get podgroup llm-train -o wide # Inqueue / Running, gang 미충족 사유
kubectl -n team-a describe podgroup llm-train
kubectl -n team-a get pods -o wide               # 모두 온프렘, 같은 rack인지
```

## 컴포넌트 출처

| 컴포넌트 | 출처 |
|---|---|
| JobSet | kubernetes-sigs (SIG Apps) — **Kubeflow 아님** |
| Kueue | kubernetes-sigs (SIG Scheduling) |
| LeaderWorkerSet | kubernetes-sigs (SIG Apps) |
| Volcano | CNCF 프로젝트 (volcano-sh) |
| PyTorchJob (Training Operator v1) / TrainJob (Trainer v2) | Kubeflow |
| RayCluster / RayJob / RayService (KubeRay) | Ray 프로젝트 — Kubeflow, JobSet과 별개 |

## JobSet 직접 vs Kubeflow Trainer

이 레포의 기본은 JobSet 직접 사용(torchrun 인자, DNS, PodGroup을 직접 작성). Kubeflow Trainer v2를 쓰면
플랫폼팀이 `ClusterTrainingRuntime`에 이미지/NCCL/gang 정책을 고정하고 사용자는 `TrainJob`만 제출한다.
분산 환경 변수와 Volcano PodGroup도 자동 생성된다. 비교, 설치, 주의점 → [Kubeflow Trainer 매뉴얼](../manual/kubeflow-trainer/README.md)

## 반드시 검증할 것 (실환경 테스트 전 미검증)

전체 검증 계획과 테스트 순서는 [90. 남은 작업과 검증 계획](90-verification-plan.md) 참고.

- JobSet 재시작(failurePolicy)이나 Kueue evict 후 재admit 시 PodGroup이 다시 gang으로 동작하는지 (PodGroup 상태가 Completed로 남지 않는지)
- 설치된 Kueue/Volcano 버전의 API 버전과 필드명 (`cohort` vs `cohortName`, HyperNode selector 종류, `networkTopology` 필드)
- 노드 1대 장애 상태에서 32 GPU 잡 제출 → Volcano 대기 → 15분 후 Kueue evict → 다른 팀 잡이 쿼터를 쓰는지

## Slurm 사용자

`sbatch`/`srun`을 그대로 쓰려는 사용자는 Kueue/Volcano 경로 대신 전용 `gpu-slurm` 노드 그룹의 Slinky Slurm 클러스터를 쓴다 → [15. Slurm (Slinky)](15-slurm-slinky.md)

## 매뉴얼

- [Kueue 운영 매뉴얼](../manual/kueue/README.md)
- [Volcano 운영 매뉴얼](../manual/volcano/README.md)
- [Kubeflow Trainer 매뉴얼](../manual/kubeflow-trainer/README.md)
- [KubeRay 매뉴얼](../manual/kuberay/README.md)
