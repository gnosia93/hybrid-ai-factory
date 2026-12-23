# 20. 인퍼런스: vLLM + LeaderWorkerSet + Inference Gateway

온프렘 `gpu-serve` 노드 그룹에서 멀티 노드 LLM 서빙을 운영한다. 에이전트와 애플리케이션은 클라우드의 AI Gateway를 거쳐 호출한다 ([30. 에이전틱 AI](30-agentic-ai.md)).

## 구성

```mermaid
flowchart LR
    client["에이전트 / 앱<br/>클라우드"] --> aigw["AI Gateway<br/>클라우드 · 팀 키 · 토큰 쿼터"]
    aigw ==>|"DX / VPN"| gw
    subgraph ONPREM["온프렘"]
        subgraph SYS["cpu-system"]
            gw["Gateway<br/>Envoy 데이터플레인"]
            epp["EPP<br/>Endpoint Picker"]
        end
        subgraph SERVE["gpu-serve"]
            subgraph G1["LWS 그룹 0"]
                l1["leader<br/>vllm serve"] --- w1["worker"]
            end
            subgraph G2["LWS 그룹 1"]
                l2["leader<br/>vllm serve"] --- w2["worker"]
            end
        end
        prom["Prometheus"]
    end
    gw -->|"어느 Pod로?"| epp
    epp -.->|"KV 캐시 · 대기열 조회"| l1
    epp -.-> l2
    gw --> l1
    gw --> l2
    l1 -.-> prom
    l2 -.-> prom
    prom -.->|"KEDA: 대기 요청 수"| SERVE
```

| 컴포넌트 | 역할 | 위치 | 매니페스트 |
|---|---|---|---|
| vLLM | 모델 서빙 엔진 (TP/PP, prefix caching, OpenAI 호환 API) | gpu-serve | [`vllm-lws.yaml`](../manifests/inference/vllm-lws.yaml) |
| LeaderWorkerSet | leader + worker를 하나의 서빙 그룹으로 배포 · 스케일 · 롤링 업데이트 | 컨트롤러는 클라우드 | 〃 |
| Gateway API Inference Extension | InferencePool + EPP. KV 캐시 사용률 · 대기열 길이로 요청을 보낼 Pod 선택 | cpu-system | [`inference-gateway.yaml`](../manifests/inference/inference-gateway.yaml) |
| llm-d (선택) | 같은 InferencePool 위에서 prefill/decode 분리, KV 캐시 인지 스케줄링 고도화 | cpu-system + gpu-serve | – |
| KEDA | 대기 요청 수 기준으로 서빙 그룹 수 조정 | 컨트롤러는 클라우드 | [`vllm-autoscale.yaml`](../manifests/inference/vllm-autoscale.yaml) |
| Kueue | inference ClusterQueue로 서빙 GPU 쿼터 관리 (팀 cohort 밖) | 클라우드 | [`queues.yaml`](../manifests/kueue/queues.yaml) |

## 왜 이렇게 구성하나

**LWS (Deployment/JobSet이 아닌 이유)**
- 모델 하나를 2노드 이상에 나눠 올리면 leader와 worker가 함께 떠야 하고, 하나가 죽으면 그룹 전체를 다시 만들어야 한다 (`RecreateGroupOnPodRestart`)
- `replicas` = 그룹 수. 롤링 업데이트와 스케일도 그룹 단위
- JobSet은 종료를 전제로 한 배치 리소스라 상시 서빙에 맞지 않는다

**Inference Gateway (일반 Service 로드밸런싱이 아닌 이유)**
- LLM 요청은 길이와 처리 시간이 제각각이라 round-robin은 특정 Pod에 대기열이 몰린다
- EPP가 Pod별 KV 캐시 사용률 · 대기 요청 수 · prefix 캐시 적중 가능성을 보고 고른다 → TTFT 감소, 처리량 증가
- 에이전트는 같은 시스템 프롬프트와 대화 이력을 반복해서 보내므로 prefix 캐시 인지 라우팅 효과가 크다

**Gateway를 온프렘 cpu-system에 두는 이유**
- EPP가 vLLM Pod의 메트릭을 수시로 조회하므로 Pod 바로 옆에 있어야 한다
- DX/VPN은 AI Gateway → Inference Gateway 한 구간만 건넌다
- 온프렘 평가/RL 잡은 DX를 건너지 않고 바로 호출할 수 있다

## 서빙 GPU와 훈련 GPU 분리

| 방법 | 설정 |
|---|---|
| 노드 그룹 분리 | `gpu-serve` 노드 그룹 (NodeConfig 라벨 + taint) |
| 쿼터 분리 | Kueue `inference` ClusterQueue는 팀 cohort에 넣지 않음 → 훈련 팀이 빌려가거나 선점할 수 없음 |
| 용량 | 쿼터 32 GPU = 2노드 x 8GPU 그룹 최대 2개. KEDA `maxReplicaCount`도 2 |

훈련 GPU가 남을 때 서빙에 빌려주는 구성(또는 그 반대)은 cohort로 묶으면 가능하지만, 서빙이 선점당하면 사용자 요청이 실패하므로 기본값은 분리다.

## 스케일링

- 신호: `vllm:num_requests_waiting` (Prometheus) → KEDA → LWS `replicas`
- 새 그룹은 Kueue 쿼터 안에서만 admit → 쿼터를 넘으면 Pending (온프렘은 노드 자동 추가가 없다)
- 모델 로딩에 수 분이 걸리므로 축소는 느리게 (`cooldownPeriod: 900`), 롤링 업데이트는 `maxSurge: 1`로 새 그룹을 먼저 띄움 → 업데이트 중에는 그룹 1개분 GPU 여유가 필요

## 모델 배포 (훈련 → 서빙)

1. 훈련 잡이 공유 스토리지에 체크포인트 저장 (`/checkpoints`)
2. 변환/평가 후 모델 가중치 볼륨(`model-weights` PVC)에 버전별 디렉토리로 배치
3. `vllm-lws.yaml`의 모델 경로를 바꿔 롤링 업데이트
4. 평가 벤치마크(`manifests/agentic/eval-benchmark-job.yaml`)로 새 버전 검증 후 트래픽 전환

모델 로딩 시간을 줄이려면 노드 로컬 NVMe 캐시(사전 다운로드 DaemonSet)를 고려한다.

## 모니터링

[Grafana GPU 대시보드](../manifests/monitoring/grafana-dashboard-gpu.yaml)의 "인퍼런스 (vLLM)" 행과 알림(`VLLMQueueBacklog`, `VLLMHighTTFT`).

| 지표 | 의미 |
|---|---|
| `vllm:num_requests_running` / `waiting` | 처리 중 / 대기 요청 — 스케일 신호 |
| TTFT p95 | 첫 토큰까지 시간 — 에이전트 체감 지연 |
| 토큰 간 지연 p95 | 스트리밍 속도 |
| KV 캐시 사용률 | 100%에 가까우면 선점(preemption)과 재계산 발생 |

## 적용 순서

```bash
# 0. LWS, KEDA, Gateway 구현체(kgateway/Istio 등) 설치 — 컨트롤러는 클라우드 노드에
kubectl apply -f manifests/kueue/queues.yaml               # inference ClusterQueue / LocalQueue serving
kubectl apply -f manifests/inference/vllm-lws.yaml
helm install llm-large oci://registry.k8s.io/gateway-api-inference-extension/charts/inferencepool ...  # inference-gateway.yaml 주석 참고
kubectl apply -f manifests/inference/inference-gateway.yaml  # Gateway, HTTPRoute
kubectl apply -f manifests/inference/vllm-autoscale.yaml

# 확인
kubectl -n inference get lws,pods -o wide
kubectl -n inference get workloads                 # Kueue admit
kubectl -n inference get inferencepool,httproute,gateway
curl http://<onprem-inference-gateway-ip>/v1/models
```

## 검증 필요 (설계 단계)

전체 검증 계획과 테스트 순서는 [90. 남은 작업과 검증 계획](90-verification-plan.md) 참고.

- LWS + Kueue integration 동작 (그룹 단위 admit), 설치 버전의 API 그룹
- InferencePool API 버전과 helm chart values 키, Gateway 구현체별 cpu-system 배치 방법
- vLLM 멀티 노드(Ray 백엔드) 기동 스크립트와 이미지 태그
- Gateway Service LoadBalancer IP가 VPC에서 라우팅되는지 (Cilium LB IPAM + BGP)
