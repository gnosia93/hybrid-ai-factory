# Kubeflow Trainer 매뉴얼

이 레포의 기본 학습 방식은 **JobSet 직접 사용**이다 ([manifests/training](../../manifests/training)).
Kubeflow Trainer v2는 그 위에 한 층을 더 얹어서 **플랫폼팀이 학습 런타임을 정의하고, 사용자는 TrainJob만 제출**하게 해 주는 선택지다.

> Trainer v2 API는 아직 `v1alpha1`이라 버전마다 필드가 바뀐다. 이 문서와 예제의 필드명은
> `kubectl explain trainjob.spec --recursive`, `kubectl explain clustertrainingruntime.spec --recursive`로 반드시 확인할 것.

---

## 1. JobSet, Training Operator, Trainer는 어떤 관계인가

| 컴포넌트 | 출처 | API 그룹 | 비고 |
|---|---|---|---|
| JobSet | kubernetes-sigs (SIG Apps) | `jobset.x-k8s.io` | 프레임워크 중립 멀티 노드 잡. **Kubeflow 아님** |
| Kueue | kubernetes-sigs (SIG Scheduling) | `kueue.x-k8s.io` | 쿼터/우선순위 |
| LeaderWorkerSet | kubernetes-sigs (SIG Apps) | `leaderworkerset.x-k8s.io` | 멀티 노드 서빙 |
| Volcano | CNCF 프로젝트 (volcano-sh) | `scheduling.volcano.sh` | gang 스케줄러 |
| Training Operator v1 | Kubeflow | `kubeflow.org` | `PyTorchJob`, `MPIJob`, `TFJob` 등. 자체 컨트롤러, **유지보수 위주** |
| Trainer v2 | Kubeflow | `trainer.kubeflow.org` | `TrainJob`, `TrainingRuntime`. 내부적으로 **JobSet을 생성** |

```
사용자 ── TrainJob ──▶ Trainer controller ──▶ JobSet ──▶ Job ──▶ Pod
                         (ClusterTrainingRuntime 템플릿 + TrainJob 값을 합침)
```

---

## 2. 왜 Training Operator / Trainer를 쓰는가

JobSet은 범용이라 분산 학습 프레임워크별 설정을 사용자가 직접 써야 한다. Trainer는 그걸 대신 해 준다.

| 항목 | JobSet 직접 (현재 레포) | Training Operator / Trainer |
|---|---|---|
| 분산 환경 변수 | `--nnodes`, `--node_rank`, `--master_addr` 직접 작성 | 자동 주입 (`PET_NNODES`, `PET_NODE_RANK`, `PET_MASTER_ADDR` 등) |
| 역할/Service | replicatedJob과 DNS 직접 구성 | 자동 |
| MPI (Horovod, DeepSpeed+mpirun) | hostfile, SSH 키, launcher 직접 구성 (매우 번거로움) | MPI runtime / `MPIJob`이 자동 생성 |
| Elastic 학습 | 직접 구현 | `elasticPolicy` (v1 PyTorchJob) |
| Volcano PodGroup | `submit-training.sh`로 직접 생성 | 자동 생성 (`podGroupPolicy` / `--gang-scheduler-name`) |
| 플랫폼 표준화 | 팀마다 YAML 복붙 → NCCL/IB 설정이 제각각 | 플랫폼팀이 Runtime에 고정, 사용자는 참조만 |
| 제출 인터페이스 | YAML | YAML + Python SDK |

### 언제 무엇을 쓰나

| 상황 | 추천 |
|---|---|
| 플랫폼팀이 직접 잡을 작성, PyTorch(torchrun)만 사용 | **JobSet 직접** — 컴포넌트가 적고 동작이 투명 |
| 여러 팀 연구자가 YAML 없이 제출 | **Trainer v2** |
| DeepSpeed/Horovod를 mpirun으로 실행 | Trainer v2 MPI runtime 또는 v1 `MPIJob` |
| 신규 구축 | v1보다 **v2** |

---

## 3. 핵심 개념 (Trainer v2)

| 리소스 | 범위 | 누가 관리 | 내용 |
|---|---|---|---|
| ClusterTrainingRuntime | 클러스터 | 플랫폼팀 | 이미지, 프레임워크(torch/mpi), NCCL/IB env, 볼륨, gang 정책, JobSet 템플릿 |
| TrainingRuntime | 네임스페이스 | 팀 | 팀 전용 런타임 |
| TrainJob | 네임스페이스 | 사용자 | 어떤 런타임으로, 몇 노드, 어떤 스크립트를 돌릴지 |

torch 런타임의 동작:
- `mlPolicy.torch`가 있으면 torch 플러그인이 `PET_*` 환경 변수를 주입 → 컨테이너에서 인자 없이 `torchrun train.py`만 실행
- `numProcPerNode: auto`이면 노드당 GPU 수만큼 프로세스
- 런타임 템플릿의 replicatedJob/container 이름(`node`)은 Trainer 규약이므로 바꾸지 말 것

---

## 4. 설치

```bash
VERSION=v2.x.y   # 실제 릴리스 확인
# controller (+ 의존성)
kubectl apply --server-side -k "https://github.com/kubeflow/trainer.git/manifests/overlays/manager?ref=${VERSION}"
# Kubeflow가 제공하는 기본 런타임 (선택)
kubectl apply --server-side -k "https://github.com/kubeflow/trainer.git/manifests/overlays/runtimes?ref=${VERSION}"
kubectl get clustertrainingruntime
```

주의:
- **JobSet 중복 설치**: Trainer manager overlay는 JobSet을 의존성으로 함께 설치할 수 있다. 이미 JobSet을 별도로 설치했다면 버전 충돌이 없는지 확인하고, 하나만 관리 주체로 둘 것
- **하이브리드 노드**: Trainer controller도 webhook을 가지므로 Kueue/Volcano와 마찬가지로 **클라우드 노드에 고정** (`eks.amazonaws.com/compute-type NotIn [hybrid]`)
- **Kueue 연동**: Kueue가 TrainJob integration을 지원하는 버전인지 확인하고 `integrations.frameworks`에 `trainer.kubeflow.org/trainjob` 추가
- **Volcano 연동**: 설치한 Trainer가 `podGroupPolicy.volcano`를 지원하는지 확인. 미지원이면 Volcano gang은 JobSet 직접 방식 유지

---

## 5. 사용법

```bash
# 플랫폼팀: 런타임 등록
kubectl apply -f manifests/kubeflow-trainer/cluster-training-runtime.yaml

# 사용자: 잡 제출 (PodGroup은 Trainer가 자동 생성하므로 submit-training.sh 불필요)
kubectl apply -f manifests/kubeflow-trainer/trainjob.yaml

# 상태
kubectl -n team-a get trainjob
kubectl -n team-a get jobset                     # Trainer가 만든 JobSet
kubectl -n team-a get workloads                  # Kueue admit 여부
kubectl -n team-a get podgroup                   # Volcano gang
kubectl -n team-a logs -l jobset.sigs.k8s.io/jobset-name=llm-train -c node --prefix
```

예제 비교:

| 파일 | 방식 |
|---|---|
| [`manifests/training/pytorch-jobset.yaml`](../../manifests/training/pytorch-jobset.yaml) | JobSet 직접 — torchrun 인자, DNS, PodGroup 직접 |
| [`manifests/kubeflow-trainer/trainjob.yaml`](../../manifests/kubeflow-trainer/trainjob.yaml) | TrainJob — 노드 수, GPU, 스크립트만 |
| [`manifests/kubeflow-trainer/cluster-training-runtime.yaml`](../../manifests/kubeflow-trainer/cluster-training-runtime.yaml) | 플랫폼팀 런타임 — 이미지, NCCL, 볼륨, gang 정책 |

### 같은 학습(4노드 x 8GPU), 두 방식 비교

**JobSet 직접** — 사용자가 쓰는 것 (요약)

```yaml
kind: JobSet
metadata:
  labels: {kueue.x-k8s.io/queue-name: training, kueue.x-k8s.io/priority-class: production}
  annotations: {gang.example.com/network-topology-highest-tier: "1"}
spec:
  failurePolicy: {maxRestarts: 3}
  network: {enableDNSHostnames: true}
  replicatedJobs:
  - name: worker
    template:
      spec:
        parallelism: 4
        completions: 4
        completionMode: Indexed
        template:
          metadata:
            annotations: {scheduling.k8s.io/group-name: llm-train}   # PodGroup 이름과 일치해야 함
          spec:
            schedulerName: volcano
            containers:
            - image: ...
              args: ["torchrun --nnodes=4 --nproc_per_node=8 --node_rank=${JOB_COMPLETION_INDEX}
                      --master_addr=llm-train-worker-0-0.llm-train --master_port=29500 train.py"]
              env: [NCCL_DEBUG, NCCL_SOCKET_IFNAME, NCCL_IB_HCA ...]
              resources: {limits: {nvidia.com/gpu: 8}}
              volumeMounts: [dshm, checkpoints]
            volumes: [dshm, checkpoints]
# + scripts/submit-training.sh로 PodGroup 생성
```

**TrainJob** — 사용자가 쓰는 것 (전부)

```yaml
kind: TrainJob
metadata:
  labels: {kueue.x-k8s.io/queue-name: training, kueue.x-k8s.io/priority-class: production}
spec:
  runtimeRef: {name: torch-onprem-gpu}
  trainer:
    numNodes: 4
    numProcPerNode: 8
    command: [torchrun, train.py]
    resourcesPerNode: {limits: {nvidia.com/gpu: 8}}
# PodGroup, rank, master 주소, NCCL, 볼륨, gang 정책은 런타임이 처리
```

| 항목 | JobSet 직접 | TrainJob |
|---|---|---|
| 사용자 YAML 분량 | 약 90줄 | 약 20줄 |
| 노드 수 변경 | `parallelism`, `completions`, `--nnodes`, `NNODES` 네 곳 일치시켜야 함 | `numNodes` 한 곳 |
| master 주소 | JobSet DNS 규칙을 알고 직접 작성 | 자동 |
| Volcano PodGroup | 이름 맞추기 + 제출 스크립트 필요 | 런타임 `podGroupPolicy`로 자동 (버전 지원 시) |
| NCCL/IB/볼륨 설정 | 잡마다 복사 → 팀마다 달라짐 | 런타임에 고정, 플랫폼팀이 일괄 변경 |
| 실패 시 재시작 정책 | `failurePolicy` 직접 지정 | 런타임 템플릿에서 지정 |
| 제출 | `./scripts/submit-training.sh` | `kubectl apply` / Python SDK |
| 추가 컴포넌트 | 없음 (JobSet, Kueue, Volcano) | + Trainer controller (webhook 포함) |
| 디버깅 | 생성 결과가 곧 YAML이라 투명 | TrainJob → JobSet 변환 결과를 따로 확인해야 함 |
| API 안정성 | JobSet `v1alpha2` | Trainer `v1alpha1` (필드 변경 잦음) |
| 버전 리스크 | 낮음 | Kueue TrainJob 연동, Volcano podGroupPolicy 지원 여부 확인 필요 |

**결론**: 사용자가 플랫폼팀 소수라면 JobSet 직접이 단순하다. 여러 팀의 연구자가 직접 잡을 제출하는 구조(이 레포의 팀 단위 쿼터 목표)라면,
설정 실수를 런타임으로 막을 수 있는 TrainJob이 운영상 유리하다. 단, 도입 전 Kueue·Volcano와의 연동을 설치 버전에서 먼저 검증할 것.

---

## 6. 트러블슈팅

| 증상 | 확인 | 원인 / 조치 |
|---|---|---|
| TrainJob 생성 시 `unknown field` | `kubectl explain trainjob.spec --recursive` | 설치 버전과 필드명 불일치 → 예제 수정 |
| TrainJob 생성 시 webhook timeout | `kubectl -n kubeflow-system get pod -o wide` | Trainer controller가 하이브리드 노드에 있음 |
| JobSet이 생성 안 됨 | `kubectl describe trainjob` | runtimeRef 이름 오타, Kueue가 suspend 중(정상 대기) |
| Kueue가 TrainJob을 관리 안 함 | `kubectl get workloads` 비어 있음 | Kueue 버전 미지원 / integrations에 trainjob 미추가 |
| PodGroup이 안 생김 | `kubectl get podgroup` | Trainer가 Volcano podGroupPolicy 미지원 → JobSet 직접 방식 사용 |
| rank/master 주소 오류 | Pod env의 `PET_*` 확인 | 컨테이너에서 torchrun 인자를 직접 줘서 주입값과 충돌 |
