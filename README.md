# eks-hybrid-gpu

EKS 하이브리드 노드로 연결된 온프렘 GPU/CPU 노드 위에 **GPU 훈련 · 인퍼런스 · 에이전틱 AI 클러스터**를 구성하는 레포.
하이브리드 노드 설치는 완료된 것으로 가정한다.

> **검증 상태**: 문서와 매니페스트는 설계 단계다. YAML/스크립트 문법만 검증했고, 실제 EKS + 온프렘 환경 배포 테스트는 별도로 진행할 예정이다.
> 각 파일에 "버전 확인 필요"로 표시한 필드는 설치 버전에 맞춰 확인할 것.

## 아키텍처

```mermaid
flowchart LR
    users["사용자 / 애플리케이션"]
    researchers["연구자 / 팀<br/>훈련 · RL · 평가 잡 제출"]

    subgraph AWS["AWS Region"]
        cp["EKS Control Plane"]
        subgraph CLOUD["VPC 클라우드 노드 - Karpenter 오토스케일"]
            subgraph CTRL["클러스터 애드온 - 컨트롤러 · 웹훅"]
                kueue["Kueue<br/>팀 쿼터 · 우선순위 · 선점 · fair share"]
                volcano["Volcano<br/>gang · rack 토폴로지 · binpack"]
                ops["JobSet · Kubeflow Trainer · KubeRay<br/>LWS · GPU Operator controller"]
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
    OGPU --- storage
    OGPU -.->|"DCGM exporter · vLLM 메트릭"| prom
    CTRL -.->|"Kueue · Volcano 메트릭"| prom
    otel -.->|"remote write"| prom
    prom --> graf
```

### 배치 원칙

| 위치 | 워크로드 | 이유 |
|---|---|---|
| 클라우드 노드 | 컨트롤러 · 웹훅 | EKS 컨트롤 플레인이 직접 호출해야 함 (온프렘 Pod IP 라우팅 회피) |
| 클라우드 노드 | AI Gateway, 에이전트 런타임, MCP, 도구 샌드박스, 메모리 · 관측성 | 사용자 트래픽 처리, 요청량에 따라 Karpenter로 오토스케일 |
| 온프렘 `cpu-system` | Inference Gateway (llm-d 스케줄러) | vLLM Pod 바로 앞에서 KV 캐시 · 부하를 보고 라우팅. DX는 게이트웨이 사이 한 구간만 건넘 |
| 온프렘 `cpu-system` | Prometheus · Grafana | 메트릭 대부분이 온프렘 GPU 노드에서 나옴. 수집 트래픽이 DX를 건너지 않음 |
| 온프렘 `cpu-batch` | RL 롤아웃 · 평가 샌드박스, Ray head, CPU 배치 잡 | GPU와 같은 데이터센터에 둬서 롤아웃 루프 지연 최소화. Kueue 팀 쿼터로 관리 |
| 온프렘 `gpu-train` | 훈련 · RL | Kueue 팀 쿼터 + Volcano gang |
| 온프렘 `gpu-serve` | 서빙 | 별도 ClusterQueue(cohort 밖) → 훈련 팀이 빌려가거나 선점할 수 없음 |

### 온프렘 노드 그룹

EKS 하이브리드 노드에는 관리형 노드 그룹이 없다. 그룹마다 **nodeadm NodeConfig 템플릿**(`manifests/nodeadm/<pool>.yaml`)을 두고,
노드 등록 시 `--node-labels`, `--register-with-taints`로 그룹 라벨과 taint를 붙여 노드 그룹처럼 운영한다.

| 노드 그룹 | 라벨 `node.example.com/pool` | taint | Kueue flavor | 워크로드 |
|---|---|---|---|---|
| GPU 훈련 | `gpu-train` | `nvidia.com/gpu=present:NoSchedule` | `gpu-train` (팀 ClusterQueue) | JobSet · TrainJob · RayJob 학습, RL 정책 학습 |
| GPU 서빙 | `gpu-serve` | `nvidia.com/gpu=present:NoSchedule` | `gpu-serve` (inference ClusterQueue) | vLLM on LWS |
| CPU 시스템 | `cpu-system` | `dedicated=system:NoSchedule` | – (Kueue 관리 안 함) | Prometheus · Grafana, Inference Gateway |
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

## 1. 기본 구성

| 항목 | 내용 |
|---|---|
| **노드 등록** | `nodeadm init`으로 노드를 클러스터에 붙임. 자격 증명은 **SSM 하이브리드 활성화** 또는 **IAM Roles Anywhere** 중 선택 |
| **지원 OS** | Ubuntu, RHEL, AL2023, Bottlerocket(vSphere·베어메탈). OS 이미지와 드라이버는 직접 관리 |
| **네트워크** | Direct Connect 또는 Site-to-Site VPN 필요. 클러스터 생성 시 `remoteNodeNetworks`, `remotePodNetworks` CIDR 지정 |
| **CNI** | VPC CNI 미지원 → **Cilium 또는 Calico** 사용 (보통 Cilium BGP 모드) |
| **방화벽** | 노드 → EKS API 443, 컨트롤 플레인 → kubelet 10250, 웹훅 포트 등 양방향 개방 필요 |

## 2. GPU 스택

- **NVIDIA GPU Operator**가 표준
  - 호스트에 드라이버를 미리 설치했다면 `driver.enabled=false`. Operator가 드라이버까지 관리할지는 운영 정책에 따라 결정
  - Container Toolkit, Device Plugin, GFD, DCGM Exporter, MIG Manager가 함께 설치됨
- **Bottlerocket NVIDIA 변형**을 쓰면 드라이버와 toolkit이 이미지에 포함되어 있어 Operator는 일부 기능만 활성화
- 멀티노드 학습 시 **NVIDIA Network Operator**로 RDMA, GPUDirect, SR-IOV를 구성하고 Multus 연동. Cilium과의 공존 설정 검증 필수

## 3. 자주 막히는 부분

1. **웹훅과 Pod 라우팅**
   - 하이브리드 노드에서 실행되는 웹훅(GPU Operator, Kueue, cert-manager 등)이 동작하려면 컨트롤 플레인이 해당 Pod IP에 도달할 수 있어야 함
   - 해결 방법 (둘 중 하나)
     - remote pod CIDR을 BGP 또는 정적 라우팅으로 VPC에 광고
     - 웹훅 컨트롤러를 클라우드 노드에 배치
2. **애드온 배치**
   - 하이브리드 노드에는 `eks.amazonaws.com/compute-type=hybrid` 라벨이 붙음
   - 이 라벨 기준으로 CoreDNS와 각종 컨트롤러의 위치를 nodeAffinity로 지정
3. **오토스케일링 없음**
   - Karpenter와 Cluster Autoscaler는 하이브리드 노드에 사용 불가 → 고정 용량으로 계획
4. **MTU 불일치**
   - VPN이나 터널 경유 시 MTU 불일치로 대용량 트래픽이 끊기는 경우가 많음
5. **업그레이드**
   - `nodeadm upgrade` 실행 전 drain 먼저 수행
   - 컨트롤 플레인과의 버전 skew 정책 준수

## 4. 운영과 장애 대응

- **모니터링:** DCGM Exporter → Prometheus/AMP → Grafana. CloudWatch Observability 애드온 병행 가능
- **GPU 장애 감지:** EKS Node Monitoring Agent가 Xid 에러, NVLink 등 GPU 상태를 감지. 단, 하이브리드 노드는 노드 교체 같은 자동 복구가 안 되므로 복구는 직접 구성해야 함
  - **NVSentinel** 등으로 장애 감지 → cordon → drain → 복구 흐름을 자동화하는 패턴이 일반적
- **배치 스케줄링:** **Kueue**로 쿼터와 큐 관리, **JobSet**으로 분산 학습 잡 관리. 온프렘 GPU를 ClusterQueue/ResourceFlavor로 나누면 클라우드 GPU와 섞어 쓰는 bursting 구성도 가능
- **비용:** 하이브리드 노드는 vCPU-시간 단위 과금

## 5. 워크로드 프레임워크 구성

GPU가 온프렘에만 있는 환경에서 각 프레임워크의 역할. 자세한 설계 → [docs/distributed-training.md](docs/distributed-training.md)

| 계층 | 프레임워크 | 용도 | 이 레포에서 끄는 기능 |
|---|---|---|---|
| 자원 관리 | **Kueue** | 팀 단위 GPU 쿼터, 빌려 쓰기/빌려주기(cohort), 우선순위, 선점, fair share (Slurm의 account · QOS · fairshare) | TAS (토폴로지는 Volcano 담당) |
| 배치 | **Volcano** | gang 스케줄링 (잡의 모든 Pod를 동시에 bind), rack/block 토폴로지 배치, GPU binpack | preempt · reclaim, Queue capability (쿼터/선점은 Kueue 담당) |
| 학습 잡 (기본) | **JobSet** | 멀티 노드 PyTorch 학습 (torchrun). 컴포넌트가 적고 동작이 투명 | – |
| 학습 잡 (선택) | **Kubeflow Trainer** | 플랫폼팀이 런타임(이미지 · NCCL · gang 정책)을 고정하고 연구자는 TrainJob만 제출. MPI(DeepSpeed/Horovod) 학습 | – |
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
| `manifests/nodeadm/` | 온프렘 노드 그룹별 NodeConfig 템플릿 (gpu-train, gpu-serve, cpu-system, cpu-batch) |
| `scripts/label-onprem-node.sh` | 이미 등록된 온프렘 노드의 그룹 라벨 / taint / rack·block 라벨 변경 |
| `manifests/kueue/kueue-config.yaml` | Kueue 설정 (fairSharing, waitForPodsReady) |
| `manifests/kueue/queues.yaml` | 노드 그룹별 ResourceFlavor, 우선순위, 팀 ClusterQueue(cohort), 서빙 ClusterQueue, LocalQueue |
| `manifests/volcano/scheduler-config.yaml` | Volcano scheduler (gang/binpack/topology, preempt·reclaim 끔) |
| `manifests/volcano/queue-and-topology.yaml` | Volcano Queue(단일), HyperNode(rack/block) |
| `manifests/training/pytorch-jobset.yaml` | 4노드 x 8GPU PyTorch JobSet (schedulerName: volcano) |
| `scripts/submit-training.sh` | JobSet 제출 + PodGroup(minMember) 자동 생성 |
| `manifests/kubeflow-trainer/` | Kubeflow Trainer v2 ClusterTrainingRuntime + TrainJob 예제 |
| `manifests/kuberay/rayjob.yaml` | KubeRay RayJob 예제 (RL/RLHF 등 Ray 기반 학습) |
| `manifests/monitoring/` | kube-prometheus-stack values(온프렘 CPU 노드 배치), DCGM exporter, Kueue/Volcano/vLLM 수집, 알림 규칙, Grafana GPU 대시보드 |

## 6. 매뉴얼

| 문서 | 내용 |
|---|---|
| [manual/kueue](manual/kueue/README.md) | 팀 쿼터, 우선순위/선점, fair share, 운영 명령, 트러블슈팅, 모니터링 |
| [manual/volcano](manual/volcano/README.md) | gang 배치, PodGroup, HyperNode 토폴로지, Queue 설계, 운영 명령, 트러블슈팅, 모니터링 |
| [manual/kubeflow-trainer](manual/kubeflow-trainer/README.md) | JobSet/Training Operator/Trainer 관계, 쓰는 이유, JobSet과 비교, 설치, TrainJob 사용법 |
| [manual/kuberay](manual/kuberay/README.md) | Ray/KubeRay 개념, JobSet·Trainer·Ray 비교, Kueue+Volcano 연동, 트러블슈팅 |
