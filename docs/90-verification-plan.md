# 90. 남은 작업과 검증 계획

이 레포의 문서와 매니페스트는 **설계 단계**다. YAML/스크립트 문법과 문서 링크만 검증했고, 실제 EKS + 온프렘 환경 배포 테스트는 별도로 진행한다.
이 문서는 흩어져 있던 "버전 확인 필요", "검증 필요" 항목을 한곳에 모은 것이다.

---

## 1. 채워야 할 값 (placeholder)

| placeholder | 파일 | 내용 |
|---|---|---|
| `<cluster-name>`, `<region>` | `manifests/nodeadm/*.yaml`, `manifests/agentic/cloud-sandbox-nodepool.yaml` | EKS 클러스터 이름, 리전 |
| `<pool>-activation-code/id` 또는 IAM Roles Anywhere ARN | `manifests/nodeadm/*.yaml` | 노드 그룹별 SSM 하이브리드 활성화 / IAM Roles Anywhere 프로필 |
| `<block>`, `<rack>` | `manifests/nodeadm/gpu-*.yaml`, `manifests/volcano/queue-and-topology.yaml` | 실제 랙 · 블록 구성 (HyperNode와 일치) |
| `nominalQuota` 값 | `manifests/kueue/queues.yaml` | 실제 노드 그룹 용량 (예시: gpu-train 32, gpu-serve 32 GPU, cpu-batch 512 vCPU) |
| `<onprem-storage-class>`, `<onprem-rwx-storage-class>` | `manifests/monitoring/*-values.yaml`, `manifests/storage/pvcs.yaml` | 온프렘 StorageClass |
| `<onprem-inference-gateway-ip>` | `manifests/agentic/*.yaml` | 온프렘 Gateway LoadBalancer IP |
| `<kgateway \| istio \| envoy-gateway>` | `manifests/inference/inference-gateway.yaml` | Gateway 구현체 |
| `<tag>`, `<ray-version>`, `<ver>` | 이미지 · helm chart 전반 | 사용할 버전 고정 |
| `<agent-image>`, `<eval-harness-image>`, `<sandbox-executor-image>` | `manifests/agentic/*.yaml` | 실제 애플리케이션 이미지 |
| `<karpenter-node-role>` | `manifests/agentic/cloud-sandbox-nodepool.yaml` | Karpenter 노드 IAM Role |
| `<gpu-slurm-node-N>` | `manifests/slinky/slurm-values.yaml` (topology.conf) | Slurm 노드 이름 ↔ rack 매핑 |
| `<tracing-backend>` | `manifests/observability/otel-collector.yaml` | 트레이싱 백엔드 주소 |
| `<postgres-url>`, `<master-key>` | AI Gateway Secret | LiteLLM DB, master key |
| NCCL 인터페이스 (`NCCL_SOCKET_IFNAME`, `NCCL_IB_HCA`) | 학습/서빙 매니페스트 (주석) | 온프렘 NIC/HCA 이름 |

## 2. 버전 확인 항목

| 컴포넌트 | 확인할 것 | 확인 방법 |
|---|---|---|
| Kueue | API 버전(`v1beta1`/`v1beta2`), `cohort` vs `cohortName`, LWS · TrainJob · RayJob integration 이름, `job-min-parallelism` 부분 admit, admissionFairSharing feature gate | `kubectl api-resources \| grep kueue`, `helm show values` |
| Volcano | HyperNode selector 종류(`labelMatch` 지원), PodGroup `networkTopology` 필드, scheduler ConfigMap 이름 | `kubectl explain podgroup.spec --recursive` |
| JobSet | `v1alpha2` 필드 | `kubectl explain jobset.spec --recursive` |
| Kubeflow Trainer | `podGroupPolicy.volcano` 지원, runtime 규약 이름(`node`), JobSet 중복 설치 여부 | `kubectl explain clustertrainingruntime.spec --recursive` |
| KubeRay | `batchScheduler.name=volcano`, `ray.io/scheduler-name` 라벨, PodGroup 토폴로지 지정 가능 여부 | `helm show values kuberay/kuberay-operator` |
| LWS | API 버전, Kueue와의 그룹 단위 admit | `kubectl explain lws.spec --recursive` |
| Inference Extension | InferencePool API 그룹(`inference.networking.k8s.io/v1` vs `x-k8s.io/v1alpha2`), chart values 키 | `kubectl api-resources \| grep -i inference` |
| vLLM | 멀티 노드 Ray 백엔드 인자, 메트릭 이름(`kv_cache_usage_perc` / `gpu_cache_usage_perc`) | 이미지 버전 릴리스 노트 |
| GPU Operator / DCGM | ServiceMonitor 값, 프로파일링 메트릭(`DCGM_FI_PROF_*`) 활성화 | `helm show values nvidia/gpu-operator` |
| kube-prometheus-stack | nodeSelector/affinity 키, Service 이름 | `helm show values` |
| containerd | 1.x / 2.x 플러그인 경로 (`io.containerd.grpc.v1.cri` → `io.containerd.cri.v1.runtime`) | 노드에서 `containerd --version` |
| LiteLLM | 설정 키, 팀/키 API, OTel callback | 버전 문서 |
| Slinky | chart 이름(`ghcr.io/slinkyproject/charts/*`) · 버전, CRD(Controller/NodeSet/LoginSet 등) API 버전, values 키 구조 | `helm show values`, `kubectl api-resources \| grep -i slinky` |
| Karpenter | `karpenter.sh/v1` NodePool / EC2NodeClass, AL2023 userData(MIME + NodeConfig) | `kubectl api-resources \| grep karpenter` |

## 3. 실환경 테스트 계획

각 단계는 앞 단계가 통과한 뒤 진행한다.

### 단계 0. 기반

| # | 테스트 | 기대 결과 |
|---|---|---|
| 0-1 | 노드 그룹별 NodeConfig로 노드 등록 | `kubectl get nodes -L node.example.com/pool`에 4개 그룹, taint 정상 |
| 0-2 | 웹훅을 가진 컨트롤러를 클라우드 노드에 배치 후 리소스 생성 | webhook timeout 없음 |
| 0-3 | 온프렘 Pod ↔ 온프렘 Pod, 클라우드 Pod → 온프렘 Service | 통신 정상 (remote pod network 라우팅 여부 확정) |
| 0-4 | NCCL all-reduce (2노드 x 8GPU) | IB/RoCE 전송, 기대 대역폭 |
| 0-5 | `runtimeClassName: gvisor` Pod (온프렘 cpu-batch, 클라우드 cloud-sandbox) | gVisor 커널로 기동 |

### 단계 1. 훈련 (Kueue + Volcano)

| # | 테스트 | 기대 결과 |
|---|---|---|
| 1-1 | team-a 32 GPU JobSet 제출 (`submit-training.sh`) | Kueue admit → Volcano가 4 Pod 동시 bind, 같은 rack |
| 1-2 | GPU가 28장만 남은 상태에서 32 GPU 잡 제출 | Pod 일부만 뜨지 않고 전체 대기 (gang) |
| 1-3 | team-b가 쿼터 내 잡 제출 → team-a가 빌린 GPU 회수 | team-a 잡 선점(evict) → requeue |
| 1-4 | 노드 1대 장애 상태에서 32 GPU 잡 | Volcano 대기 → 15분 후 Kueue evict → 쿼터 반환 |
| 1-5 | 학습 중 Pod 1개 kill | JobSet 전체 재시작, PodGroup이 다시 gang으로 동작 (Completed로 남지 않음) |
| 1-6 | RayJob (head + GPU worker) | head는 cpu-batch, worker는 gpu-train, PodGroup 자동 생성 |
| 1-7 | (선택) TrainJob | Trainer가 JobSet + PodGroup 생성, Kueue 관리 |
| 1-8 | Slinky: 4노드 `sbatch` (`--gpus-per-node=8`) | gpu-slurm 노드에서 실행, `srun` NCCL 정상, `GrpTRES` 상한 · QOS 선점 동작 |
| 1-9 | Kueue 잡이 gpu-train을 꽉 채운 상태에서 Slurm 잡 / 그 반대 | 서로 영향 없음 (노드 그룹 분리) |

### 단계 2. 인퍼런스

| # | 테스트 | 기대 결과 |
|---|---|---|
| 2-1 | LWS 서빙 그룹 배포 | Kueue `inference` 큐 admit, gpu-serve에 2노드 배치, leader Ready |
| 2-2 | Gateway → InferencePool 호출 (온프렘, 클라우드 양쪽) | `/v1/models`, chat completion 응답 |
| 2-3 | 부하 → KEDA 스케일 아웃 | 그룹 2개, 쿼터 초과 시 3번째 Pending |
| 2-4 | 모델 경로 변경 롤링 업데이트 | 새 그룹 먼저 Ready 후 기존 그룹 제거, 무중단 |
| 2-5 | 훈련 팀이 GPU를 꽉 채운 상태 | 서빙 GPU는 영향 없음 (cohort 분리) |

### 단계 3. 에이전틱

| # | 테스트 | 기대 결과 |
|---|---|---|
| 3-1 | 에이전트 → AI Gateway → 온프렘 vLLM | 응답, 트레이스에 LLM 호출 스팬 |
| 3-2 | 팀 TPM 한도 초과 | 429 |
| 3-3 | 샌드박스에서 클러스터 내부/인터넷 접근 | 차단 (NetworkPolicy) |
| 3-4 | 평가 Job 500 태스크 | cpu-batch에서 실행, 일부 실패해도 계속, 쿼터 부족 시 부분 admit |
| 3-5 | RL 롤아웃 루프 | 롤아웃 vLLM → 샌드박스 풀 호출이 온프렘 안에서 완료 |

### 단계 4. 모니터링

| # | 테스트 | 기대 결과 |
|---|---|---|
| 4-1 | Grafana GPU 대시보드 | DCGM, Kueue, vLLM 패널에 데이터 |
| 4-2 | XID 오류 주입(또는 규칙 임계값 임시 변경) | `GPUXidError` 알림 |
| 4-3 | OTel Collector → Prometheus remote write | 에이전트 메트릭 조회 가능 |

## 4. 알려진 리스크와 열린 설계 결정

| 항목 | 내용 | 현재 대응 |
|---|---|---|
| CPU Pod의 GPU 노드 유입 | 팀 cpu-batch 쿼터가 바닥나면 CPU Pod가 gpu-train flavor로 넘어갈 수 있음 | 쿼터 여유, flavorFungibility 조정 검토 |
| Kueue 밖 워크로드 | RL 샌드박스 풀(Deployment), 시스템 서비스는 Kueue가 모름 | 해당 용량만큼 팀 쿼터 축소 |
| 쿼터 ≠ 실제 용량 | 노드 장애/추가 시 쿼터 미갱신 → admit 후 Volcano 대기 반복 | 운영 절차로 쿼터 갱신, evict 알림 |
| 서빙 롤링 업데이트 | 새 그룹용 GPU 여유(16장) 필요 | 업데이트 시 KEDA 상한 조정 또는 여유 확보 |
| LWS 그룹 gang | LWS 그룹은 Volcano gang을 쓰지 않음 → 부분 배치 가능성 | 전용 gpu-serve 풀이라 위험 낮음, 필요 시 LWS gang 옵션 검토 |
| 클라우드 → 온프렘 Pod IP | OTel remote write, 클라우드에서 온프렘 Service 호출 | remote pod network 라우팅 또는 LoadBalancer IP 노출 결정 필요 |
| 평가 트래픽 토큰 집계 | 평가는 Inference Gateway를 직접 호출 → AI Gateway 토큰 집계에서 빠짐 | 집계가 필요하면 AI Gateway 경유 |
| Slurm ↔ Kubernetes 노드 이동 | 라벨 변경만으로 옮기면 실행 중 잡이 죽음, NodeSet replicas · Kueue 쿼터 동시 갱신 필요 | drain 후 이동하는 운영 절차 ([15](15-slurm-slinky.md)) |
| NVSentinel과 Slurm | 자동 cordon/drain이 slurmd Pod를 내리면 Slurm 노드 down | Slurm drain 먼저 하도록 연동 |
| Ray head 위치 | flavor 순서에 의존 (cpu-batch 우선) | 1-6 테스트로 확인 |

## 5. 아직 다루지 않은 것

- 모델 레지스트리 / 가중치 버전 관리 (체크포인트 → 변환 → 평가 → 승격 파이프라인 자동화)
- 팀별 비용 정산(chargeback): GPU 시간(Kueue 메트릭) + 토큰(AI Gateway)
- 인증/권한: 팀 네임스페이스 RBAC, EKS access entry, 하이브리드 노드에서의 Pod 자격 증명(Pod Identity/IRSA)
- Prometheus 장기 보관 · 백업 (AMP remote write 여부)
- 에이전트 메모리/벡터 DB 매니페스트 (관리형 서비스 권장으로 생략)
- 재해 복구: 온프렘 장애 시 서빙 대체 경로 (GPU가 온프렘에만 있으므로 현재 없음)
