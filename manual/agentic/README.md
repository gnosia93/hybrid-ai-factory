# 에이전틱 AI 운영 매뉴얼 (AI Gateway · 샌드박스 · 평가)

설계 배경은 [docs/30-agentic-ai.md](../../docs/30-agentic-ai.md). 이 문서는 설치 · 일상 운영 · 트러블슈팅을 다룬다.

---

## 1. 구성 요소와 위치

| 컴포넌트 | 매니페스트 | 위치 |
|---|---|---|
| AI Gateway (LiteLLM) | [`ai-gateway-litellm.yaml`](../../manifests/agentic/ai-gateway-litellm.yaml) | 클라우드 |
| 에이전트 런타임 | [`agent-runtime.yaml`](../../manifests/agentic/agent-runtime.yaml) | 클라우드 |
| 도구 샌드박스 노드 | [`cloud-sandbox-nodepool.yaml`](../../manifests/agentic/cloud-sandbox-nodepool.yaml) (Karpenter) | 클라우드 `cloud-sandbox` |
| RuntimeClass | [`runtimeclass.yaml`](../../manifests/agentic/runtimeclass.yaml) — `gvisor`, `kata`, `gvisor-cloud` | – |
| RL 샌드박스 풀 | [`rl-sandbox-pool.yaml`](../../manifests/agentic/rl-sandbox-pool.yaml) | 온프렘 `cpu-batch` |
| 평가 벤치마크 | [`eval-benchmark-job.yaml`](../../manifests/agentic/eval-benchmark-job.yaml) | 온프렘 `cpu-batch` |
| 네트워크 격리 | [`sandbox-networkpolicy.yaml`](../../manifests/agentic/sandbox-networkpolicy.yaml) | – |
| OTel Collector | [`otel-collector.yaml`](../../manifests/observability/otel-collector.yaml) | 클라우드 |

## 2. 설치 순서

```bash
# 샌드박스 런타임
#   온프렘 cpu-batch: runsc / kata 바이너리 설치 + NodeConfig containerd 설정(manifests/nodeadm/cpu-batch.yaml)
#   클라우드: Karpenter NodePool (userData로 runsc 설치)
kubectl apply -f manifests/agentic/cloud-sandbox-nodepool.yaml
kubectl apply -f manifests/agentic/runtimeclass.yaml

# 관측성, AI Gateway
kubectl apply -f manifests/observability/otel-collector.yaml
kubectl -n agent-gateway create secret generic ai-gateway-secrets \
  --from-literal=DATABASE_URL=<postgres-url> --from-literal=LITELLM_MASTER_KEY=<master-key>
kubectl apply -f manifests/agentic/ai-gateway-litellm.yaml

# 샌드박스 풀 · 네트워크 정책 · 평가
kubectl apply -f manifests/agentic/rl-sandbox-pool.yaml
kubectl apply -f manifests/agentic/sandbox-networkpolicy.yaml
kubectl apply -f manifests/storage/pvcs.yaml
kubectl apply -f manifests/agentic/eval-benchmark-job.yaml
```

## 3. 샌드박스 런타임 확인

```bash
kubectl get runtimeclass
# gVisor 동작 확인: 커널 메시지가 gVisor 것이면 정상
kubectl run gvisor-test --rm -it --restart=Never --image=busybox \
  --overrides='{"spec":{"runtimeClassName":"gvisor"}}' -- dmesg | head -3
kubectl get pod -o wide -l sandbox.example.com/role   # cpu-batch / cloud-sandbox 노드에만 있어야 함
```

## 4. 팀 · 키 관리 (LiteLLM)

| 작업 | API |
|---|---|
| 팀 생성 (TPM/RPM/예산) | `POST /team/new` |
| 팀 한도 변경 | `POST /team/update` |
| 팀 키 발급 | `POST /key/generate` (`team_id`, `models`) |
| 키 폐기 | `POST /key/delete` |
| 사용량 조회 | `GET /spend/logs`, `GET /team/info` |

발급한 키는 에이전트 네임스페이스의 Secret(`team-a-llm-key`)으로 넣는다. 모델 추가는 `litellm-config`의 `model_list`에 등록 후 재시작.

## 5. 평가 벤치마크 운영

```bash
kubectl -n team-a get job agent-eval-swe
kubectl -n team-a get workloads                     # admit 여부, 부분 admit 시 실제 병렬도
kubectl -n team-a get pods -l job-name=agent-eval-swe --field-selector=status.phase=Failed
kubectl -n team-a get job agent-eval-swe -o jsonpath='{.status.failedIndexes}'
```

태스크 실패가 `maxFailedIndexes`(50)를 넘으면 Job 전체가 실패 처리된다.

## 6. 트러블슈팅

| 증상 | 확인 | 원인 / 조치 |
|---|---|---|
| Pod가 `ContainerCreating`에서 멈춤, `no runtime for "runsc"` | `describe pod` | 노드 containerd에 runsc handler 미등록 → NodeConfig `containerd.config`, containerd 2.x 플러그인 경로 |
| 샌드박스 Pod가 Pending | `describe pod` | RuntimeClass nodeSelector와 맞는 노드 없음 / Karpenter NodePool limit |
| 샌드박스에서 DNS 실패 | NetworkPolicy | kube-dns 허용 규칙의 라벨(`k8s-app: kube-dns`) 확인 |
| 샌드박스에서 Inference Gateway 호출 실패 | NetworkPolicy | LoadBalancer IP로 호출하면 `ipBlock` 규칙 필요 |
| 에이전트 LLM 호출 429 | LiteLLM 로그 | 팀 TPM/RPM 한도 초과 (정상 동작) 또는 한도 상향 |
| 에이전트 LLM 호출 timeout | LiteLLM → Inference Gateway | DX/VPN 경로, Gateway IP 라우팅, vLLM 대기열 |
| 평가 Job이 admit 안 됨 | `describe workload` | 팀 cpu-batch 쿼터 부족 → `job-min-parallelism`, 쿼터 조정 |
| 평가 Pod가 GPU 노드에 뜸 | Pod nodeSelector | cpu-batch 쿼터 소진으로 gpu-train flavor로 넘어감 → 쿼터/flavorFungibility 조정 |
| 트레이스가 안 보임 | OTel Collector 로그 | `OTEL_EXPORTER_OTLP_ENDPOINT`, 트레이싱 백엔드 주소 |
