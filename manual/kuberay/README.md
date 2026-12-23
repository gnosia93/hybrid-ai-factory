# KubeRay (Ray on Kubernetes) 매뉴얼

Ray는 **Kubeflow도 아니고 JobSet과도 별개**인 분산 실행 프레임워크다. Kubernetes에서는 **KubeRay** operator로 운영한다.
이 레포 구조(Kueue 팀 쿼터 + Volcano gang)에 그대로 얹을 수 있다.

> KubeRay·Kueue·Volcano 연동 라벨과 필드는 버전마다 다르다. 적용 전에 설치 버전의 문서와
> `kubectl explain rayjob.spec --recursive`로 확인할 것.

---

## 1. Ray / KubeRay는 무엇인가

| 항목 | 내용 |
|---|---|
| Ray | 분산 실행 프레임워크 (Anyscale이 시작, 2025년 PyTorch Foundation으로 이관) |
| KubeRay | Ray를 Kubernetes에서 운영하는 operator (`ray-project/kuberay`) |
| API 그룹 | `ray.io` |
| Kubeflow와의 관계 | 없음. 같이 쓸 수는 있지만 별개 프로젝트 |
| JobSet과의 관계 | 없음. KubeRay가 Pod를 직접 생성/관리 |

### CRD

| CRD | 용도 | 수명 |
|---|---|---|
| `RayCluster` | head 1 + worker 그룹으로 된 Ray 클러스터 | 직접 삭제할 때까지 (대화형 개발, 공유 클러스터) |
| `RayJob` | 잡 전용 RayCluster 생성 → entrypoint 실행 → 종료 후 삭제 | 잡 단위 (**배치 학습/RL은 이것 사용**) |
| `RayService` | Ray Serve 앱 + RayCluster, 무중단 업그레이드 | 상시 (서빙) |

### 동작 구조

```
RayJob ──▶ KubeRay operator ──▶ RayCluster ──▶ head Pod (GCS, 스케줄러, dashboard)
                                             └▶ worker Pod x N (GPU)
          submitter Pod ── ray job submit ──▶ head
                                              └ head가 task/actor를 worker에 분배
```

---

## 2. JobSet / Kubeflow Trainer / Ray 비교

| 항목 | JobSet 직접 | Kubeflow Trainer (TrainJob) | KubeRay (RayJob) |
|---|---|---|---|
| 출처 | kubernetes-sigs | Kubeflow | Ray 프로젝트 |
| 하는 일 | Pod N개 띄우고 torchrun 실행 | JobSet + 프레임워크별 자동 설정 | head/worker로 **분산 실행 환경 자체**를 띄움 |
| 분산 방식 | torch.distributed (NCCL) | torch.distributed / MPI | Ray task·actor. 학습 부분은 Ray Train이 내부에서 torch.distributed 사용 |
| 잘 맞는 작업 | 단일 대규모 학습 (pretraining, SFT) | 위와 같음 + 여러 팀 표준화, MPI | 이질적인 단계 혼합: 데이터 처리 → 학습 → 평가, **RL/RLHF**, HPO |
| 이질적인 GPU 역할 | 어려움 (replicatedJob 여러 개 + 직접 통신) | 어려움 | 쉬움 (actor마다 GPU 수 지정, 학습/롤아웃/리워드 분리) |
| 서빙 | 해당 없음 | 해당 없음 | Ray Serve (`RayService`), vLLM 멀티 노드 Ray 백엔드 |
| Kueue 연동 | `jobset.x-k8s.io/jobset` | `trainer.kubeflow.org/trainjob` (버전 확인) | `ray.io/rayjob`, `ray.io/raycluster` |
| Volcano gang | PodGroup 직접 생성 | `podGroupPolicy` (버전 확인) | operator `batchScheduler=volcano` → PodGroup 자동 |
| 추가 컴포넌트 | 없음 | Trainer controller | KubeRay operator + 잡마다 head Pod |
| 실패 처리 | `failurePolicy`로 전체 재시작 | 런타임에서 지정 | Ray 내부 재시도(actor/task) + RayJob `backoffLimit` |
| 디버깅 | YAML이 곧 실행 형태 | TrainJob → JobSet 변환 확인 | Ray dashboard, Ray 로그 (Kubernetes 로그와 별도) |

### 언제 Ray를 쓰나

| 상황 | 추천 |
|---|---|
| 단순 pretraining / SFT | JobSet 또는 Trainer. Ray는 컴포넌트만 늘어남 |
| veRL, OpenRLHF 같은 **RLHF/RL 프레임워크** | **Ray 필수** (대부분 Ray 위에서 동작) |
| 학습 + 롤아웃(인퍼런스) + 리워드 모델을 한 잡에서 다른 GPU 그룹으로 | **Ray** |
| 대규모 데이터 전처리(Ray Data) → 학습 파이프라인 | Ray |
| 하이퍼파라미터 탐색 (Ray Tune) | Ray |
| 멀티 노드 vLLM 서빙 | LWS + vLLM(내부 Ray 백엔드) 또는 RayService |

---

## 3. 설치

```bash
helm repo add kuberay https://ray-project.github.io/kuberay-helm/
helm repo update
helm install kuberay-operator kuberay/kuberay-operator \
  --version <ver> \
  --namespace kuberay-system --create-namespace \
  --set batchScheduler.name=volcano
kubectl -n kuberay-system get pod -o wide
```

- `batchScheduler.name=volcano`: RayCluster마다 Volcano PodGroup을 자동 생성 (구버전은 `batchScheduler.enabled=true`)
- **하이브리드 노드**: operator(webhook을 켠 경우 포함)는 클라우드 노드에 고정 (`eks.amazonaws.com/compute-type NotIn [hybrid]`)
- Kueue `integrations.frameworks`에 `ray.io/rayjob`(필요하면 `ray.io/raycluster`) 추가

---

## 4. Kueue + Volcano와 함께 쓰기

예제: [`manifests/kuberay/rayjob.yaml`](../../manifests/kuberay/rayjob.yaml)

```yaml
metadata:
  labels:
    kueue.x-k8s.io/queue-name: training        # Kueue: 팀 쿼터 / 우선순위
    kueue.x-k8s.io/priority-class: production
    ray.io/scheduler-name: volcano             # Volcano: gang
    volcano.sh/queue-name: onprem-gpu
```

흐름:
1. RayJob 제출 → Kueue가 suspend → 팀 쿼터 확보 시 admit (head + worker + submitter 전체 자원 기준)
2. KubeRay가 RayCluster 생성 + Volcano PodGroup 생성 (minMember = head 1 + worker `minReplicas`)
3. Volcano가 head와 worker 전부를 한 번에 bind
4. submitter Pod가 head에 entrypoint 제출 → 종료 후 `shutdownAfterJobFinishes`로 클러스터 삭제

### 규칙

| 규칙 | 이유 |
|---|---|
| `enableInTreeAutoscaling: false`, `minReplicas = maxReplicas = replicas` | 온프렘은 고정 용량. 오토스케일이 켜져 있으면 Kueue 쿼터 계산과 실제 Pod 수가 어긋남 |
| head는 온프렘 `cpu-batch` 노드 그룹에 배치 | head와 worker는 GCS/object store로 계속 통신하므로 VPN/DX 너머에 두면 느려짐. 팀 ClusterQueue의 flavor 순서(cpu-batch → gpu-train) 덕분에 GPU를 요청하지 않는 head는 cpu-batch, GPU worker는 gpu-train으로 간다 |
| head `num-gpus: "0"` | head에 GPU task가 배치되지 않게 |
| `submissionMode: K8sJobMode` | `HTTPMode`는 operator(클라우드)가 온프렘 head로 직접 HTTP 호출 → remote pod network 라우팅 필요 |
| 기존 RayCluster에 제출(`clusterSelector`) 하지 말 것 | Kueue가 쿼터를 관리할 수 없음 |
| 토폴로지(같은 rack) 제약 | KubeRay가 만드는 PodGroup에 `networkTopology`를 지정할 수 있는지 버전 확인. 불가하면 worker 템플릿에 rack 라벨 nodeAffinity로 대체 |

### Ray dashboard 접근

dashboard는 온프렘 head Pod에서 뜬다. 로컬에서 보려면:

```bash
kubectl -n team-a port-forward svc/$(kubectl -n team-a get raycluster -l ray.io/originated-from-cr-name=rl-train -o jsonpath='{.items[0].metadata.name}')-head-svc 8265
# http://localhost:8265
```

(port-forward는 API 서버 → kubelet 경로를 쓰므로 하이브리드 노드에서도 동작한다)

---

## 5. 일상 운영 명령

```bash
kubectl -n team-a get rayjob                     # JOB STATUS, DEPLOYMENT STATUS
kubectl -n team-a get raycluster
kubectl -n team-a get pod -l ray.io/node-type -o wide
kubectl -n team-a get workloads                  # Kueue admit 여부
kubectl -n team-a get podgroup                   # Volcano gang
kubectl -n team-a logs -l job-name=rl-train      # submitter (entrypoint 출력)
kubectl -n team-a delete rayjob rl-train         # RayCluster, PodGroup까지 정리
```

---

## 6. 트러블슈팅

| 증상 | 확인 | 원인 / 조치 |
|---|---|---|
| RayJob이 suspend 안 되고 바로 실행 | 라벨 확인 | `kueue.x-k8s.io/queue-name` 누락 / Kueue integrations에 rayjob 미추가 |
| Kueue가 RayJob 거부 | `describe rayjob` | autoscaling 켜짐, `clusterSelector` 사용 등 Kueue 미지원 구성 |
| PodGroup이 안 생김 | `kubectl get podgroup` | operator를 `batchScheduler=volcano` 없이 설치 / `ray.io/scheduler-name` 라벨 누락 |
| head만 Running, worker Pending | `describe podgroup` | gang 미충족 (GPU 부족, 단편화) → [Volcano 트러블슈팅](../volcano/README.md#6-트러블슈팅) |
| 잡이 제출되지 않음 (`HTTPMode`) | operator 로그 | operator가 온프렘 head에 접근 불가 → `K8sJobMode` 사용 |
| worker가 head에 연결 못 함 | worker 로그 `GCS` | 온프렘 노드 간 Pod 통신(Cilium 라우팅), 방화벽 6379 등 |
| NCCL이 느림 / Socket 사용 | worker 로그 NCCL INFO | IB/RoCE 설정. JobSet과 동일하게 `NCCL_*`, hostNetwork 또는 SR-IOV |
| 15분 후 Kueue evict | Kueue workload `PodsReadyTimeout` | head 이미지(대형 GPU 이미지) pull 시간, gang 미충족 |
