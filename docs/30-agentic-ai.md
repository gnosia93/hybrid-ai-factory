# 30. 에이전틱 AI 클러스터

이 레포에서 "에이전틱 AI 클러스터"는 네 가지 워크로드를 한 클러스터에서 운영하는 것을 뜻한다.

| 워크로드 | 내용 | 위치 |
|---|---|---|
| 에이전트 실행 환경 | 에이전트 런타임, MCP 서버/도구, 도구 샌드박스, 세션 · 메모리 | 클라우드 노드 (Karpenter 오토스케일) |
| 에이전트용 모델 서빙 | AI Gateway(팀 키 · 토큰 쿼터) → 온프렘 Inference Gateway → vLLM | 클라우드 + 온프렘 `gpu-serve` ([20. 인퍼런스](20-inference.md)) |
| 에이전트 RL 훈련 | 정책 학습 + 롤아웃 vLLM(GPU) + 코드 실행 샌드박스(CPU) 루프 | 온프렘 `gpu-train` + `cpu-batch` |
| 평가 / 벤치마크 | 수백~수천 개 샌드박스에서 에이전트 태스크 병렬 실행 | 온프렘 `cpu-batch` |

## 1. 에이전트 실행 환경 (클라우드)

```mermaid
flowchart LR
    user["사용자 / 앱"] --> agent["에이전트 런타임"]
    agent -->|"LLM 호출<br/>팀 virtual key"| aigw["AI Gateway"]
    agent --> mcp["MCP 서버"]
    agent -->|"코드 실행"| tsb["도구 샌드박스<br/>gvisor-cloud"]
    agent --> mem[("세션 · 메모리 · 벡터 DB")]
    aigw ==>|"DX / VPN"| igw["온프렘 Inference Gateway"]
    agent -.->|"OTel trace"| otel["OTel Collector"]
    aigw -.-> otel
```

| 구성 요소 | 이 레포의 선택 | 매니페스트 |
|---|---|---|
| AI Gateway | LiteLLM proxy (대안: Envoy AI Gateway). 팀별 virtual key, TPM/RPM 제한, 예산, 모델 라우팅 | [`ai-gateway-litellm.yaml`](../manifests/agentic/ai-gateway-litellm.yaml) |
| 에이전트 런타임 | 프레임워크 자유. LLM은 AI Gateway로만, 도구 코드는 샌드박스로, 트레이스는 OTel로 | [`agent-runtime.yaml`](../manifests/agentic/agent-runtime.yaml) |
| 도구 샌드박스 | RuntimeClass `gvisor-cloud` (runsc가 설치된 Karpenter NodePool) | [`runtimeclass.yaml`](../manifests/agentic/runtimeclass.yaml) |
| 세션 · 메모리 | 관리형 서비스(ElastiCache, RDS/pgvector, OpenSearch 등) 권장 | – |

**왜 클라우드인가**: 사용자 트래픽에 따라 에이전트 수가 크게 변한다. 온프렘은 노드 오토스케일이 없으므로 CPU 탄력이 필요한 계층은 클라우드에 둔다.
GPU를 쓰는 부분(모델 호출)만 DX를 건넌다.

### 팀별 토큰 쿼터

GPU 쿼터(Kueue)와 별개로, 공유 서빙 모델에 대한 사용량은 AI Gateway에서 팀 단위로 제한한다.

```bash
# LiteLLM 예: team-a 생성 (분당 토큰 200k, 월 예산) → 팀 키 발급
curl -s http://litellm.agent-gateway.svc/team/new -H "Authorization: Bearer $MASTER_KEY" \
  -d '{"team_alias":"team-a","tpm_limit":200000,"rpm_limit":600,"max_budget":1000}'
curl -s http://litellm.agent-gateway.svc/key/generate -H "Authorization: Bearer $MASTER_KEY" \
  -d '{"team_id":"<team-a-id>","models":["llm-large"]}'
```

| 자원 | 관리 주체 | 단위 |
|---|---|---|
| 훈련 · RL · 평가 GPU/CPU | Kueue ClusterQueue | GPU 장수, vCPU |
| 서빙 GPU | Kueue inference ClusterQueue | GPU 장수 |
| 공유 모델 사용량 | AI Gateway | 토큰 (TPM), 요청 (RPM), 예산 |

## 2. 에이전트 RL 훈련 (온프렘)

```mermaid
flowchart LR
    subgraph TRAIN["gpu-train"]
        actor["정책 학습<br/>FSDP / Megatron"]
        rollout["롤아웃 vLLM<br/>최신 정책 가중치"]
        actor -->|"가중치 동기화"| rollout
    end
    subgraph BATCH["cpu-batch"]
        head["Ray head"]
        sb["코드 실행 샌드박스 풀<br/>gVisor"]
    end
    rollout -->|"에이전트 궤적 생성<br/>도구 호출"| sb
    sb -->|"실행 결과 · 보상"| actor
    head --- actor
    head --- rollout
```

- RL 프레임워크(veRL, OpenRLHF 등)는 대부분 Ray 위에서 동작 → [KubeRay RayJob](../manifests/kuberay/rayjob.yaml)으로 제출
- Kueue 팀 ClusterQueue의 flavor 순서(cpu-batch → gpu-train) 덕분에 Ray head는 `cpu-batch`, GPU worker는 `gpu-train`
- 롤아웃이 생성한 코드/도구 호출은 [`rl-sandbox-pool.yaml`](../manifests/agentic/rl-sandbox-pool.yaml)의 gVisor 샌드박스 풀이 실행
- 정책 학습 · 롤아웃 · 샌드박스가 모두 온프렘에 있으므로 롤아웃 루프가 DX를 건너지 않는다
- 샌드박스 풀(Deployment)은 Kueue 밖이므로, 그만큼 팀 `cpu-batch` 쿼터를 줄여 실제 용량과 맞춘다

## 3. 평가 / 벤치마크 (온프렘)

[`eval-benchmark-job.yaml`](../manifests/agentic/eval-benchmark-job.yaml): 태스크 500개를 Indexed Job으로 100개씩 병렬 실행.

| 설정 | 이유 |
|---|---|
| Kueue 팀 큐, `priority-class: dev` | 팀 CPU 쿼터 안에서 실행, 본 학습보다 낮은 우선순위 |
| `kueue.x-k8s.io/job-min-parallelism: "20"` | 쿼터가 부족하면 병렬도를 줄여서라도 시작 (부분 admit) |
| Volcano 사용 안 함 | 태스크끼리 독립 → gang 불필요 |
| `backoffLimitPerIndex`, `maxFailedIndexes` | 일부 태스크 실패가 전체 평가를 멈추지 않게 |
| `runtimeClassName: gvisor` | 에이전트가 만든 코드를 격리 실행 |
| 모델 호출은 온프렘 Inference Gateway 직접 | DX 왕복 회피. 토큰 집계가 필요하면 AI Gateway 경유로 변경 |

## 4. 샌드박스 격리

| 계층 | 설정 | 매니페스트 |
|---|---|---|
| 런타임 | gVisor(기본, 고밀도) / Kata(강한 격리, 베어메탈 필요). RuntimeClass가 노드 그룹 배치까지 처리 | [`runtimeclass.yaml`](../manifests/agentic/runtimeclass.yaml) |
| 네트워크 | 기본 차단. DNS와 Inference Gateway만 허용, 클러스터 내부 · VPC · 인터넷 차단 | [`sandbox-networkpolicy.yaml`](../manifests/agentic/sandbox-networkpolicy.yaml) |
| Pod 보안 | non-root, read-only rootfs, capability 전부 제거, SA 토큰 미마운트, ephemeral-storage 제한 | `rl-sandbox-pool.yaml` |
| 노드 | 샌드박스는 `cpu-batch`(온프렘) / `cloud-sandbox`(클라우드) 전용 노드 그룹에서만 실행 | NodeConfig, Karpenter NodePool |

샌드박스 수명 관리(생성 · 재사용 · 정리)를 Kubernetes 리소스로 다루고 싶다면 kubernetes-sigs의 agent-sandbox(Sandbox CRD) 같은 프로젝트를 검토한다 (성숙도 확인 필요).

## 5. 관측성

| 신호 | 수집 | 보는 곳 |
|---|---|---|
| GPU · 서빙 · 팀 쿼터 메트릭 | Prometheus (온프렘 cpu-system) | [Grafana GPU 대시보드](../manifests/monitoring/grafana-dashboard-gpu.yaml) |
| 에이전트 트레이스 (스텝 · 도구 호출 · LLM 호출) | OTel Collector (클라우드) | 트레이싱 백엔드 (Tempo, X-Ray, Langfuse 등) |
| 팀별 토큰 사용량 · 비용 | AI Gateway → OTel / Prometheus | Grafana |

## 검증 필요 (설계 단계)

전체 검증 계획과 테스트 순서는 [90. 남은 작업과 검증 계획](90-verification-plan.md) 참고.

- 클라우드 `cloud-sandbox` NodePool에 runsc 설치 방법 (AMI/userData), Kata 사용 시 metal 인스턴스
- 온프렘 `cpu-batch`의 gVisor/Kata 설치와 containerd handler 이름
- LiteLLM 버전별 설정 키, Postgres 연결, 팀/키 API
- RL 프레임워크(veRL 등)의 샌드박스 호출 방식과 `rl-sandbox-pool` 인터페이스
- Kueue 부분 admit(`job-min-parallelism`) 지원 버전
