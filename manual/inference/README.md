# 인퍼런스 운영 매뉴얼 (vLLM · LWS · Inference Gateway · KEDA)

설계 배경은 [docs/20-inference.md](../../docs/20-inference.md). 이 문서는 설치 · 일상 운영 · 트러블슈팅을 다룬다.

> LWS, Gateway API Inference Extension(InferencePool), KEDA, vLLM은 버전마다 API와 인자가 바뀐다.
> 적용 전 `kubectl explain lws.spec --recursive`, `kubectl api-resources | grep -i inference`로 확인할 것.

---

## 1. 구성 요소와 위치

| 컴포넌트 | 리소스 | 컨트롤러 위치 | 데이터 경로 위치 |
|---|---|---|---|
| LeaderWorkerSet | `LeaderWorkerSet` (`leaderworkerset.x-k8s.io`) | 클라우드 (webhook) | – |
| vLLM | LWS leader/worker Pod | – | 온프렘 `gpu-serve` |
| Gateway 구현체 | `Gateway`, `HTTPRoute` | 클라우드 (webhook) | Envoy: 온프렘 `cpu-system` |
| Inference Extension | `InferencePool` + EPP Deployment | – | EPP: 온프렘 `cpu-system` |
| KEDA | `ScaledObject` | 클라우드 (webhook) | – |
| Kueue | `inference` ClusterQueue, `serving` LocalQueue | 클라우드 | – |

## 2. 설치

```bash
# LeaderWorkerSet (컨트롤러는 클라우드 노드에)
helm install lws oci://registry.k8s.io/lws/charts/lws --version <ver> -n lws-system --create-namespace
# KEDA
helm repo add kedacore https://kedacore.github.io/charts
helm install keda kedacore/keda -n keda --create-namespace
# Gateway 구현체 (예: kgateway / Istio) — 데이터플레인은 cpu-system에 배치되도록 구현체 설정
# Inference Extension CRD + InferencePool/EPP
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/<ver>/manifests.yaml
helm install llm-large oci://registry.k8s.io/gateway-api-inference-extension/charts/inferencepool --version <ver> -n inference ...
```

각 컨트롤러 Deployment는 `eks.amazonaws.com/compute-type NotIn [hybrid]` affinity로 클라우드 노드에 고정한다 (helm values 또는 patch).

## 3. 배포 · 업데이트

```bash
kubectl apply -f manifests/storage/pvcs.yaml           # model-weights
kubectl apply -f manifests/inference/vllm-lws.yaml
kubectl apply -f manifests/inference/inference-gateway.yaml
kubectl apply -f manifests/inference/vllm-autoscale.yaml
```

| 작업 | 방법 |
|---|---|
| 모델 버전 교체 | `vllm-lws.yaml`의 모델 경로 변경 → apply (롤링 업데이트, `maxSurge: 1`) |
| 그룹 수 수동 조정 | `kubectl -n inference scale lws llm-large --replicas=2` (KEDA가 다시 조정함) |
| 서빙 일시 중지 | `kubectl -n inference scale lws llm-large --replicas=0` + ScaledObject `minReplicaCount: 0` 또는 일시 삭제 |
| 새 모델 추가 | LWS + InferencePool + HTTPRoute 한 세트 추가, AI Gateway `model_list`에 등록 |

롤링 업데이트 중에는 새 그룹이 먼저 떠야 하므로 **그룹 1개분 GPU(16장)가 비어 있어야** 한다. 쿼터를 꽉 채워 쓰는 중이면 업데이트가 Pending에 걸린다.

## 4. 일상 운영 명령

```bash
kubectl -n inference get lws
kubectl -n inference get pods -L leaderworkerset.sigs.k8s.io/group-index,role -o wide
kubectl -n inference get workloads                        # Kueue admit 여부
kubectl -n inference get inferencepool,httproute,gateway
kubectl -n inference get scaledobject,hpa
kubectl -n inference logs <leader-pod> -c vllm --tail=100
curl http://<onprem-inference-gateway-ip>/v1/models
curl http://<onprem-inference-gateway-ip>/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"model":"llm-large","messages":[{"role":"user","content":"ping"}],"max_tokens":8}'
```

## 5. 트러블슈팅

| 증상 | 확인 | 원인 / 조치 |
|---|---|---|
| LWS Pod가 생성되지 않음 | `kubectl -n inference get workloads`, `describe workload` | Kueue 쿼터 부족 / `serving` LocalQueue 없음 / Kueue LWS integration 미활성 |
| leader가 Ready 안 됨 | leader 로그 | worker가 Ray에 안 붙음(대기 루프), 모델 경로 오류, GPU 메모리 부족 |
| worker가 leader에 연결 못 함 | worker 로그 | 온프렘 노드 간 Pod 통신(Cilium), 6379 포트, `LWS_LEADER_ADDRESS` DNS |
| NCCL 초기화 실패/느림 | `NCCL_DEBUG=INFO`로 재시작 | IB/RoCE 설정, `NCCL_SOCKET_IFNAME`, hostNetwork/SR-IOV |
| 그룹 Pod 하나 재시작 시 전체 재생성 | 정상 동작 | `RecreateGroupOnPodRestart` |
| Gateway 404/503 | `describe httproute`, EPP 로그 | InferencePool selector가 leader Pod 라벨과 불일치, EPP 미기동 |
| 클라우드에서 Gateway 접근 불가 | VPC에서 `curl` | Gateway LoadBalancer IP가 DX/VPN으로 라우팅 안 됨 (Cilium LB IPAM + BGP 광고) |
| KEDA가 스케일 안 함 | `describe scaledobject` | Prometheus 주소/쿼리 오류, 쿼터 부족으로 새 그룹 Pending |
| TTFT 급증 | 대시보드 KV 캐시 사용률 | KV 캐시 포화 → 그룹 증설, `--max-num-seqs` 조정, prefix caching 확인 |

## 6. 모니터링

- 대시보드: [Grafana GPU 대시보드](../../manifests/monitoring/grafana-dashboard-gpu.yaml) "인퍼런스 (vLLM)" 행
- 수집: leader Pod 라벨 `monitoring.example.com/scrape: vllm` + 포트 `http` → [PodMonitor](../../manifests/monitoring/monitors.yaml)
- 알림: `VLLMQueueBacklog`, `VLLMHighTTFT` ([alerts.yaml](../../manifests/monitoring/alerts.yaml))
