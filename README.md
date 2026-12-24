# hybrid-ai-factory

**hybrid-ai-factory** is a reference design for running a **GPU training, inference, and agentic AI cluster** on Amazon EKS,
where all GPUs live **on-premises** and are attached to the cluster as **EKS Hybrid Nodes**. The cloud side (VPC nodes)
hosts the control-plane add-ons and the elastic, user-facing agent tier; the on-premises side hosts GPU and CPU node groups
for training, serving, RL rollouts, and evaluation.

Key design points:

- **On-prem node groups without managed node groups** — each pool (`gpu-train`, `gpu-serve`, `gpu-slurm`, `cpu-system`, `cpu-batch`) is defined by a
  `nodeadm` NodeConfig template that applies labels and taints at registration time.
- **Slurm-like team resource management with Kueue** — per-team ClusterQueues in a cohort with borrowing/lending limits,
  workload priority classes, preemption, and fair sharing. Serving GPUs live in a separate queue that training cannot borrow from.
- **Real gang scheduling with Volcano** — a job's pods are bound only when all of them fit at once, with rack/block placement via
  HyperNode topology. Kueue handles quota and preemption; Volcano handles placement — overlapping features are disabled on each side.
- **Training** — JobSet by default, with Kubeflow Trainer v2 and KubeRay (for RL/RLHF) as options.
- **Slurm on Kubernetes (Slinky)** — a dedicated `gpu-slurm` node group runs a real Slurm cluster for users who prefer `sbatch`/`srun`,
  managed with native Slurm accounts, QOS, and fairshare, and kept isolated from the Kueue/Volcano GPUs.
  The two GPU paths are **mutually exclusive**: every on-prem GPU node belongs to exactly one of them, separated by the node-group
  label and taints. Kueue has no flavor for `gpu-slurm`, and `gpu-slurm` nodes carry an extra `dedicated=slurm` taint, so neither
  side can schedule onto the other's GPUs. Nodes move between paths only through drain → relabel → quota/NodeSet update.
- **Inference** — vLLM on LeaderWorkerSet for multi-node serving, Gateway API Inference Extension / llm-d for KV-cache-aware routing,
  KEDA autoscaling within the serving quota.
- **Agentic AI** — an AI gateway (LiteLLM) with per-team token quotas in the cloud, agent runtimes and tool sandboxes (gVisor/Kata via
  RuntimeClass), on-prem sandbox pools for RL rollouts, and massively parallel evaluation jobs.
- **Observability** — Prometheus and Grafana on on-prem CPU nodes (DCGM, Kueue, Volcano, vLLM metrics, alerts, a GPU dashboard),
  plus an OTel Collector for agent traces.

> **Status**: design stage. Manifests and scripts are syntax-validated only; end-to-end testing on a real EKS + on-prem environment
> is planned separately — see [docs/90-verification-plan.md](docs/90-verification-plan.md). Documentation below is in Korean.

---

EKS 하이브리드 노드로 연결된 온프렘 GPU/CPU 노드 위에 **GPU 훈련 · 인퍼런스 · 에이전틱 AI 클러스터**를 구성하는 레포.
하이브리드 노드 설치는 완료된 것으로 가정한다.

> **검증 상태**: 문서와 매니페스트는 설계 단계다. YAML/스크립트 문법만 검증했고, 실제 EKS + 온프렘 환경 배포 테스트는 별도로 진행할 예정이다.
> 각 파일에 "버전 확인 필요"로 표시한 필드는 설치 버전에 맞춰 확인할 것.

## 아키텍처

```mermaid
flowchart LR
    users["사용자 / 애플리케이션"]
    researchers["연구자 / 팀<br/>훈련 · RL · 평가 잡 제출"]
    hpc["Slurm 사용자<br/>ssh → sbatch / srun"]

    subgraph AWS["AWS Region"]
        cp["EKS Control Plane"]
        subgraph CLOUD["VPC 클라우드 노드 - Karpenter 오토스케일"]
            subgraph CTRL["클러스터 애드온 - 컨트롤러 · 웹훅"]
                kueue["Kueue<br/>팀 쿼터 · 우선순위 · 선점 · fair share"]
                volcano["Volcano<br/>gang · rack 토폴로지 · binpack"]
                ops["JobSet · Kubeflow Trainer · KubeRay<br/>LWS · GPU Operator controller"]
                slinkyop["Slinky slurm-operator"]
            end
            subgraph AGENT["에이전트 계층"]
                aigw["AI Gateway<br/>인증 · 팀별 토큰 쿼터 · rate limit"]
                agent["에이전트 런타임"]
                mcp["MCP 서버 / 도구"]
                tsb["도구 샌드박스<br/>gVisor / Kata"]
                mem[("세션 · 메모리 · 벡터 DB")]
                otel["OTel Collector<br/>에이전트 트레이스 · 토큰 메트릭"]
            end
        end
    end

    subgraph ONPREM["온프렘 데이터센터 - EKS Hybrid Nodes"]
        subgraph OCPU["CPU 노드"]
            subgraph SYS["cpu-system 노드 그룹"]
                igw["Inference Gateway<br/>Gateway API Inference Extension<br/>llm-d 스케줄러 · KV 캐시 인지 라우팅"]
                prom["Prometheus<br/>kube-prometheus-stack"]
                graf["Grafana<br/>GPU · 팀 쿼터 · 서빙 대시보드"]
                slurmctl["Slurm 컨트롤 계층<br/>slurmctld · slurmdbd · login"]
            end
            subgraph BATCH["cpu-batch 노드 그룹"]
                sandbox["샌드박스 gVisor / Kata<br/>RL 롤아웃 · 평가 벤치마크"]
                rayhead["Ray head · CPU 배치 잡"]
            end
        end
        subgraph OGPU["GPU 노드 - rack / block HyperNode"]
            subgraph SERVE["gpu-serve 노드 그룹"]
                serve["vLLM on LWS<br/>prefill / decode 분리"]
            end
            subgraph TRAIN["gpu-train 노드 그룹"]
                train["훈련<br/>JobSet · TrainJob · RayJob"]
                rl["RL<br/>Ray 정책 학습 + 롤아웃 vLLM"]
            end
            subgraph SLURMG["gpu-slurm 노드 그룹"]
                slurmd["slurmd NodeSet<br/>Slurm 잡 · Kueue/Volcano 관리 밖"]
            end
        end
        ib{{"IB / RoCE<br/>NCCL · KV 캐시 전송"}}
        storage[("공유 스토리지 · 모델 저장소<br/>체크포인트 · 데이터셋 · 가중치")]
    end

    users --> agent
    agent --> mcp
    agent --> tsb
    agent --> mem
    agent --> aigw
    aigw ==>|"DX / VPN"| igw
    igw --> serve
    researchers --> cp
    cp --> kueue
    kueue -->|"admit"| volcano
    volcano -->|"gang bind"| TRAIN
    volcano -->|"bind"| BATCH
    rl <-->|"롤아웃"| sandbox
    rl <--> rayhead
    train -.->|"체크포인트 배포"| serve
    serve --- ib
    train --- ib
    rl --- ib
    slurmd --- ib
    hpc -->|"온프렘 LB"| slurmctl
    slurmctl -->|"잡 배치"| slurmd
    slinkyop -.->|"NodeSet 관리"| slurmd
    OGPU --- storage
    OGPU -.->|"DCGM exporter · vLLM 메트릭"| prom
    CTRL -.->|"Kueue · Volcano 메트릭"| prom
    otel -.->|"remote write"| prom
    prom --> graf
```

> **두 GPU 스케줄링 경로는 배타적(exclusive)이다.**
> 온프렘 GPU 노드는 **Kueue + Volcano 경로**(`gpu-train`, `gpu-serve` — JobSet · TrainJob · RayJob · LWS)와
> **Slurm(Slinky) 경로**(`gpu-slurm` — `sbatch`/`srun`) 중 정확히 한쪽에만 속한다.
> 구분은 노드 그룹 라벨 `node.example.com/pool`과 taint로 하며, 각 경로는 상대 노드를 보지 못한다.
> - Kueue에는 `gpu-slurm` flavor가 없으므로 Kueue가 admit한 Pod는 nodeSelector상 Slurm 노드에 갈 수 없고, 그 GPU는 Kueue 쿼터에도 잡히지 않는다
> - `gpu-slurm` 노드에는 `dedicated=slurm:NoSchedule` taint가 추가로 붙어, GPU toleration만 가진 다른 Pod도 들어오지 못한다
> - slurmd Pod는 노드의 GPU 8장을 전부 점유하고, 그 안의 분배 · 쿼터 · 우선순위 · gang은 Slurm(account · QOS · fairshare)이 맡는다
> - Volcano는 `schedulerName: volcano` Pod만, Slurm은 자기 잡만 배치하므로 스케줄러끼리도 겹치지 않는다
>
> 노드를 한쪽에서 다른 쪽으로 옮길 때만 두 경로가 만난다: **drain → 그룹 라벨 변경 → NodeSet `replicas`와 Kueue `nominalQuota` 동시 갱신** 순서를 지킨다.

### 배치 원칙

| 위치 | 워크로드 | 이유 |
|---|---|---|
| 클라우드 노드 | 컨트롤러 · 웹훅 | EKS 컨트롤 플레인이 직접 호출해야 함 (온프렘 Pod IP 라우팅 회피) |
| 클라우드 노드 | AI Gateway, 에이전트 런타임, MCP, 도구 샌드박스, 메모리 · 관측성 | 사용자 트래픽 처리, 요청량에 따라 Karpenter로 오토스케일 |
| 온프렘 `cpu-system` | Inference Gateway (llm-d 스케줄러) | vLLM Pod 바로 앞에서 KV 캐시 · 부하를 보고 라우팅. DX는 게이트웨이 사이 한 구간만 건넘 |
| 온프렘 `cpu-system` | Prometheus · Grafana | 메트릭 대부분이 온프렘 GPU 노드에서 나옴. 수집 트래픽이 DX를 건너지 않음 |
| 온프렘 `cpu-batch` | RL 롤아웃 · 평가 샌드박스, Ray head, CPU 배치 잡 | GPU와 같은 데이터센터에 둬서 롤아웃 루프 지연 최소화. Kueue 팀 쿼터로 관리 |
| 온프렘 `gpu-train` | 훈련 · RL | Kueue 팀 쿼터 + Volcano gang |
| 온프렘 `cpu-system` | Slurm 컨트롤 계층 (slurmctld · slurmdbd · slurmrestd · login) | slurmd와 계속 통신하므로 온프렘에 |
| 온프렘 `gpu-slurm` | Slinky slurmd NodeSet (`sbatch`/`srun` 사용자) | Kueue flavor 없음 + `dedicated=slurm` taint → Kueue · Volcano 쪽과 GPU를 나눠 씀 |
| 온프렘 `gpu-serve` | 서빙 | 별도 ClusterQueue(cohort 밖) → 훈련 팀이 빌려가거나 선점할 수 없음 |

### 온프렘 노드 그룹

EKS 하이브리드 노드에는 관리형 노드 그룹이 없다. 그룹마다 **nodeadm NodeConfig 템플릿**(`manifests/nodeadm/<pool>.yaml`)을 두고,
노드 등록 시 `--node-labels`, `--register-with-taints`로 그룹 라벨과 taint를 붙여 노드 그룹처럼 운영한다.

| 노드 그룹 | 라벨 `node.example.com/pool` | taint | Kueue flavor | 워크로드 |
|---|---|---|---|---|
| GPU 훈련 | `gpu-train` | `nvidia.com/gpu=present:NoSchedule` | `gpu-train` (팀 ClusterQueue) | JobSet · TrainJob · RayJob 학습, RL 정책 학습 |
| GPU 서빙 | `gpu-serve` | `nvidia.com/gpu=present:NoSchedule` | `gpu-serve` (inference ClusterQueue) | vLLM on LWS |
| GPU Slurm | `gpu-slurm` | `nvidia.com/gpu=present:NoSchedule`, `dedicated=slurm:NoSchedule` | – (Slurm account/QOS가 관리) | Slinky slurmd NodeSet |
| CPU 시스템 | `cpu-system` | `dedicated=system:NoSchedule` | – (Kueue 관리 안 함) | Prometheus · Grafana, Inference Gateway, Slurm 컨트롤 계층 |
| CPU 배치/샌드박스 | `cpu-batch` | `dedicated=batch:NoSchedule` | `cpu-batch` (팀 ClusterQueue) | RL 롤아웃 · 평가 샌드박스(gVisor/Kata), Ray head, CPU 배치 잡 |

- GPU 그룹 NodeConfig에는 rack/block 라벨(`topology.example.com/*`)도 포함 → Volcano HyperNode가 사용
- 그룹별 SSM 하이브리드 활성화(또는 IAM Roles Anywhere 프로필)로 그룹 단위 권한 · 노드 수 관리
- 업그레이드는 그룹 라벨로 노드를 골라 drain → `nodeadm upgrade` 순서로 몇 대씩 진행
- 이미 등록된 노드의 그룹 변경: `scripts/label-onprem-node.sh <node> <pool> [<block> <rack>]`

### 에이전트 요청 흐름

```mermaid
sequenceDiagram
    autonumber
    actor U as 사용자
    participant A as 에이전트 런타임 - 클라우드
    participant G as AI Gateway - 클라우드
    participant I as Inference Gateway - 온프렘 CPU
    participant M as vLLM - 온프렘 GPU
    participant T as MCP / 도구 샌드박스
    U->>A: 작업 요청
    loop 에이전트 루프
        A->>G: LLM 호출
        G->>G: 인증, 팀별 토큰 쿼터 확인
        G->>I: DX / VPN 경유
        I->>M: KV 캐시 적중이 높은 Pod로 라우팅
        M-->>A: 응답 스트리밍 (tool call 포함)
        A->>T: 도구 실행
        T-->>A: 결과
    end
    A-->>U: 최종 결과
```

### 잡 제출 흐름 (갱 스케줄링)

```mermaid
sequenceDiagram
    autonumber
    actor U as 사용자 team-a
    participant K as Kueue
    participant V as Volcano
    participant N as 온프렘 GPU 노드
    U->>K: 잡 제출 (queue-name, priority-class)
    Note over K: JobSet suspend, team-a ClusterQueue 대기
    K->>K: 팀 쿼터 + cohort에서 빌릴 GPU가 32장 이상인가
    alt 쿼터 부족
        K-->>U: 대기 또는 낮은 우선순위 잡 선점
    else 쿼터 확보
        K->>V: admit, Pod 4개 생성 (schedulerName volcano)
        V->>V: PodGroup minMember 4, 같은 rack에 자리 있는가
        V->>N: Pod 4개 동시 bind
    end
    opt 15분 안에 전부 Ready가 아님
        K->>K: evict, 쿼터 반환, backoff 후 requeue
    end
```

## 문서

| 문서 | 내용 |
|---|---|
| [00. 전제 조건](docs/00-prerequisites.md) | 하이브리드 노드 설치 이후 갖춰야 할 것 (네트워크, CNI, 컨트롤러 배치, GPU 스택, 샌드박스 런타임), 자주 막히는 부분 |
| [10. 훈련](docs/10-training.md) | Kueue 팀 쿼터 + Volcano gang, JobSet / Kubeflow Trainer / KubeRay |
| [15. Slurm (Slinky)](docs/15-slurm-slinky.md) | Slinky로 GPU 노드 일부를 Slurm 클러스터로 제공, Kueue/Volcano와의 비교 · 분리 · 충돌 점검 |
| [20. 인퍼런스](docs/20-inference.md) | vLLM + LeaderWorkerSet + Inference Gateway(llm-d), 서빙 GPU 분리, 오토스케일, 모델 배포 |
| [30. 에이전틱 AI](docs/30-agentic-ai.md) | 에이전트 실행 환경, AI Gateway 토큰 쿼터, 에이전트 RL, 평가 벤치마크, 샌드박스 격리 |
| [90. 남은 작업과 검증 계획](docs/90-verification-plan.md) | 채워야 할 값, 버전 확인 항목, 단계별 실환경 테스트 계획, 알려진 리스크, 아직 다루지 않은 것 |

## 1. 워크로드 프레임워크 구성

각 프레임워크의 역할. 자세한 설계는 [문서](#문서) 참고.

| 계층 | 프레임워크 | 용도 | 이 레포에서 끄는 기능 |
|---|---|---|---|
| 자원 관리 | **Kueue** | 팀 단위 GPU 쿼터, 빌려 쓰기/빌려주기(cohort), 우선순위, 선점, fair share (Slurm의 account · QOS · fairshare) | TAS (토폴로지는 Volcano 담당) |
| 배치 | **Volcano** | gang 스케줄링 (잡의 모든 Pod를 동시에 bind), rack/block 토폴로지 배치, GPU binpack | preempt · reclaim, Queue capability (쿼터/선점은 Kueue 담당) |
| 학습 잡 (기본) | **JobSet** | 멀티 노드 PyTorch 학습 (torchrun). 컴포넌트가 적고 동작이 투명 | – |
| 학습 잡 (선택) | **Kubeflow Trainer** | 플랫폼팀이 런타임(이미지 · NCCL · gang 정책)을 고정하고 연구자는 TrainJob만 제출. MPI(DeepSpeed/Horovod) 학습 | – |
| 학습 잡 (선택) | **Slinky (Slurm on K8s)** | 기존 Slurm 사용자를 위한 `sbatch`/`srun` 환경. 전용 `gpu-slurm` 노드 그룹에서 Slurm account · QOS · fairshare로 팀 관리 | slurm-bridge (배치는 Volcano, 쿼터는 Kueue 담당) |
| 학습 잡 (선택) | **Ray (KubeRay)** | RL/RLHF(veRL, OpenRLHF), 학습 + 롤아웃 + 리워드를 다른 GPU 그룹으로 섞는 파이프라인, Ray Data/Tune, Ray Serve | 오토스케일 (온프렘 고정 용량) |
| 서빙 엔진 | **vLLM** | 모델 서빙 (TP/PP, prefix caching) | – |
| 서빙 배포 | **LeaderWorkerSet (LWS)** | 멀티 노드 서빙 그룹(leader + worker) 단위 배포 · 스케일 · 롤링 업데이트 | – |
| 서빙 라우팅 | **llm-d / Gateway API Inference Extension** | KV 캐시 · 큐 길이 인지 라우팅, prefill/decode 분리 (온프렘 CPU 노드) | – |
| 에이전트 진입점 | **AI Gateway** | 인증, 팀별 토큰 쿼터, rate limit, 모델 라우팅 (클라우드 노드) | – |
| 에이전트 실행 | 에이전트 런타임 · MCP 서버 | 에이전트 루프, 도구 연동 (클라우드 노드, 오토스케일) | – |
| 격리 | **gVisor / Kata** (RuntimeClass) | 에이전트 도구 실행, RL 롤아웃, 평가 벤치마크 샌드박스 | – |
| 모니터링 | **Prometheus · Grafana** (+ DCGM exporter) | GPU 사용률 · 메모리 · 온도 · XID, 팀별 GPU 쿼터 사용량, vLLM 지연 · KV 캐시 (온프렘 CPU 노드) | – |

어떤 잡 프레임워크를 쓰든 **Kueue → Volcano** 경로는 같다. 잡 프레임워크는 "Pod를 어떻게 구성하고 실행하는가"만 다르다.

> 온프렘에는 GPU 노드와 CPU 노드가 함께 있으므로 `eks.amazonaws.com/compute-type=hybrid` 라벨만으로는 노드를 구분할 수 없다.
> 모든 배치는 노드 그룹 라벨 `node.example.com/pool`과 그룹별 taint를 기준으로 한다 ([온프렘 노드 그룹](#온프렘-노드-그룹)).

| 파일 | 내용 |
|---|---|
| `manifests/nodeadm/` | 온프렘 노드 그룹별 NodeConfig 템플릿 (gpu-train, gpu-serve, gpu-slurm, cpu-system, cpu-batch) |
| `scripts/label-onprem-node.sh` | 이미 등록된 온프렘 노드의 그룹 라벨 / taint / rack·block 라벨 변경 |
| `manifests/kueue/kueue-config.yaml` | Kueue 설정 (fairSharing, waitForPodsReady) |
| `manifests/kueue/queues.yaml` | 노드 그룹별 ResourceFlavor, 우선순위, 팀 ClusterQueue(cohort), 서빙 ClusterQueue, LocalQueue |
| `manifests/volcano/scheduler-config.yaml` | Volcano scheduler (gang/binpack/topology, preempt·reclaim 끔) |
| `manifests/volcano/queue-and-topology.yaml` | Volcano Queue(단일), HyperNode(rack/block) |
| `manifests/training/pytorch-jobset.yaml` | 4노드 x 8GPU PyTorch JobSet (schedulerName: volcano) |
| `scripts/submit-training.sh` | JobSet 제출 + PodGroup(minMember) 자동 생성 |
| `manifests/kubeflow-trainer/` | Kubeflow Trainer v2 ClusterTrainingRuntime + TrainJob 예제 |
| `manifests/slinky/slurm-values.yaml` | Slinky Slurm 클러스터 values 예시 (컨트롤 계층 cpu-system, slurmd gpu-slurm, slurm.conf/gres/topology) |
| `scripts/slurm-accounts.sh` | Slurm 팀 account · QOS · fairshare 초기 설정 |
| `manifests/kuberay/rayjob.yaml` | KubeRay RayJob 예제 (RL/RLHF 등 Ray 기반 학습) |
| `manifests/inference/` | vLLM on LWS, Inference Gateway(Gateway · HTTPRoute · InferencePool), KEDA 오토스케일 |
| `manifests/agentic/` | RuntimeClass(gVisor/Kata), 클라우드 샌드박스 Karpenter NodePool, AI Gateway(LiteLLM), 에이전트 런타임 골격, RL 샌드박스 풀, 평가 벤치마크 Job, 샌드박스 NetworkPolicy |
| `manifests/observability/otel-collector.yaml` | 에이전트 · AI Gateway 트레이스/메트릭 수집 (클라우드) |
| `manifests/storage/pvcs.yaml` | 체크포인트 · 평가 결과 · 모델 가중치 PVC |
| `manifests/monitoring/` | kube-prometheus-stack values(온프렘 CPU 노드 배치), DCGM exporter, Kueue/Volcano/vLLM 수집, 알림 규칙, Grafana GPU 대시보드 |

## 2. 매뉴얼

| 문서 | 내용 |
|---|---|
| [manual/kueue](manual/kueue/README.md) | 팀 쿼터, 우선순위/선점, fair share, 운영 명령, 트러블슈팅, 모니터링 |
| [manual/volcano](manual/volcano/README.md) | gang 배치, PodGroup, HyperNode 토폴로지, Queue 설계, 운영 명령, 트러블슈팅, 모니터링 |
| [manual/kubeflow-trainer](manual/kubeflow-trainer/README.md) | JobSet/Training Operator/Trainer 관계, 쓰는 이유, JobSet과 비교, 설치, TrainJob 사용법 |
| [manual/kuberay](manual/kuberay/README.md) | Ray/KubeRay 개념, JobSet·Trainer·Ray 비교, Kueue+Volcano 연동, 트러블슈팅 |
| [manual/inference](manual/inference/README.md) | vLLM · LWS · Inference Gateway · KEDA 설치, 배포/업데이트, 운영 명령, 트러블슈팅 |
| [manual/agentic](manual/agentic/README.md) | AI Gateway 팀/키 관리, 샌드박스 런타임 확인, 평가 벤치마크 운영, 트러블슈팅 |
| [manual/slinky](manual/slinky/README.md) | Slinky 설치, Slurm 사용자 사용법, 팀 account 관리, 노드 운영, 트러블슈팅 |

## 3. AI 클러스터 네트워크 구성

### 3.1 Scale-up: NVLink fabric
- 서버(랙) 안 GPU 간 연결. NVSwitch, Fabric Manager

### 3.2 Scale-out: Backend Network (Compute fabric)
- [GPU 통신 전용 RDMA fabric (InfiniBand/RoCE/EFA)](https://github.com/gnosia93/hybrid-ai-factory/tree/main/manual/rdma-fabric)
- [Soft-RoCE on VPC](https://github.com/gnosia93/hybrid-ai-factory/blob/main/manual/rdma-fabric/soft-roce-on-vpc.md)
  
### 3.3 Storage fabric
- 데이터셋, 체크포인트 저장. NVMe-oF, 병렬 파일시스템
- 구성에 따라 Backend나 Frontend 망과 합쳐 쓰기도 함

### 3.4 Frontend Network
- 서비스, K8s, 사용자 트래픽 (일반 이더넷 DC fabric)

### 3.5 Management Network (OOB)
- BMC/IPMI 같은 장비 관리용



