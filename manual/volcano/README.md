# Volcano 운영 매뉴얼

이 레포에서 Volcano의 역할은 **실제 gang 배치**다. Kueue가 팀 쿼터를 확인하고 잡을 풀어주면(admit),
Volcano는 **잡의 모든 Pod를 동시에 올릴 수 있는 노드 조합이 있을 때만** 한 번에 bind한다.
쿼터/우선순위/선점은 Kueue가 담당한다 → [../kueue/README.md](../kueue/README.md)

> HyperNode(네트워크 토폴로지)는 Volcano v1.12 이상 필요. 필드명(HyperNode selector 종류, PodGroup `networkTopology`)은
> 버전마다 다르므로 설치된 버전 문서로 확인할 것.

---

## 1. 핵심 개념

| 리소스 | 의미 | 이 레포에서의 사용 |
|---|---|---|
| Queue | Volcano 내부 자원 큐 | `onprem-gpu` **하나만**, capability 없음 (쿼터는 Kueue) |
| PodGroup | gang 단위. `minMember`개 Pod가 동시에 배치될 때만 bind | JobSet 하나당 하나, `submit-training.sh`가 자동 생성 |
| HyperNode | 노드 묶음(rack, block 등) 계층 | tier 1 = rack, tier 2 = block |
| Volcano Job (`vcjob`) | Volcano 고유 잡 타입 | **사용 안 함** (JobSet 사용, Kueue가 관리) |

### PodGroup은 어디서 나오는 CRD인가

Kubernetes 기본 리소스가 아니라 **Volcano가 설치하는 CRD**다.

| 항목 | 값 |
|---|---|
| CRD 이름 | `podgroups.scheduling.volcano.sh` |
| apiVersion | `scheduling.volcano.sh/v1beta1` |
| 설치 경로 | Volcano helm chart 설치 시 함께 등록 |
| 읽는 컴포넌트 | volcano-scheduler(gang 판단), volcano-controllers(상태 관리) |

```bash
kubectl get crd podgroups.scheduling.volcano.sh
kubectl api-resources --api-group=scheduling.volcano.sh   # podgroups (pg), queues (q)
```

헷갈리기 쉬운 점:

1. **이름이 같은 다른 CRD가 있다** — 서로 호환되지 않으므로 Kubeflow 등 다른 도구 문서에서 "PodGroup"이라고 하면 어느 쪽인지 확인할 것

   | CRD | 만드는 곳 | apiVersion | Pod 표시 |
   |---|---|---|---|
   | Volcano PodGroup (이 레포에서 사용) | volcano-sh | `scheduling.volcano.sh/v1beta1` | annotation `scheduling.k8s.io/group-name` |
   | scheduler-plugins PodGroup | kubernetes-sigs/scheduler-plugins (coscheduling) | `scheduling.x-k8s.io/v1alpha1` | label `scheduling.x-k8s.io/pod-group` |

2. **annotation 키가 Kubernetes 표준처럼 보인다** — `scheduling.k8s.io/group-name`은 Volcano의 전신인 kube-batch 시절부터 써 온 Volcano 키다. 기본 kube-scheduler는 무시한다
3. **Kubernetes 자체 갱 스케줄링(Workload API, `scheduling.k8s.io`)은 별개 기능**이다. 아직 alpha라 EKS에서는 쓸 수 없다

이 레포에서 PodGroup을 만드는 주체:

- **`scripts/submit-training.sh`**: JobSet을 보고 `minMember`, `minResources`, `networkTopology`를 계산해 생성. ownerReference로 JobSet 삭제 시 함께 삭제
- **Volcano 자동 생성**: Volcano Job(`vcjob`)을 쓰거나, `schedulerName: volcano`인데 group-name annotation이 없는 Pod가 생기면 자동 생성. 단, 후자는 Pod 하나당 `minMember=1`이라 **gang이 되지 않는다** → 그래서 스크립트로 직접 만든다

### Pod가 Volcano로 스케줄되는 조건

```yaml
metadata:
  annotations:
    scheduling.k8s.io/group-name: llm-train   # PodGroup 이름
spec:
  schedulerName: volcano
```

두 가지 중 하나라도 빠지면:
- `schedulerName` 없음 → 기본 kube-scheduler가 Pod를 하나씩 배치 (gang 깨짐)
- `group-name` 없음 → Volcano가 Pod마다 minMember=1 PodGroup을 자동 생성 (gang 깨짐)

### Scheduler 동작 (session 단위 반복)

| action | 하는 일 |
|---|---|
| `enqueue` | PodGroup의 `minResources`가 클러스터에 들어갈 수 있으면 Pending → Inqueue |
| `allocate` | Inqueue PodGroup의 Pod를 노드에 할당. **gang 플러그인**이 minMember 미달이면 할당 전체를 취소 |
| `backfill` | 남는 자리에 작은 Pod 채우기 |
| ~~`preempt`~~, ~~`reclaim`~~ | **끔** — 선점/회수는 Kueue 담당. 둘 다 켜면 서로 다른 잡을 죽이며 충돌 |

| plugin | 역할 |
|---|---|
| `gang` | minMember 보장 |
| `priority` | Pod/PodGroup 우선순위 순서로 처리 |
| `predicates` | nodeSelector, toleration(Kueue가 주입), GPU 수 등 필터 |
| `binpack` | GPU를 꽉 채워 배치 → 큰 gang이 들어갈 빈 노드 확보 |
| `network-topology-aware` | HyperNode 기준 같은 rack/block에 배치 |
| `proportion` | Queue 간 비율 (Queue가 하나라 사실상 영향 없음) |

---

## 2. 설치

```bash
helm repo add volcano-sh https://volcano-sh.github.io/helm-charts
helm repo update
helm install volcano volcano-sh/volcano \
  --version <ver> \
  --namespace volcano-system --create-namespace
kubectl -n volcano-system get deploy
# volcano-scheduler, volcano-controllers, volcano-admission
```

### 하이브리드 노드 주의: 컴포넌트를 클라우드 노드에 둘 것

`volcano-admission`은 webhook이라 EKS 컨트롤 플레인이 호출할 수 있어야 한다. scheduler와 controller도 함께 VPC 노드에 고정한다.

```bash
for d in volcano-scheduler volcano-controllers volcano-admission; do
  kubectl -n volcano-system patch deploy $d --type merge -p '
spec:
  template:
    spec:
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
            - matchExpressions:
              - key: eks.amazonaws.com/compute-type
                operator: NotIn
                values: ["hybrid"]'
done
```

(patch는 `helm upgrade` 시 되돌아가므로 최종적으로는 helm values에 반영. 키 이름은 `helm show values volcano-sh/volcano`로 확인)

### Scheduler 설정

설정 파일: [`manifests/volcano/scheduler-config.yaml`](../../manifests/volcano/scheduler-config.yaml)

```bash
kubectl apply -f manifests/volcano/scheduler-config.yaml
kubectl -n volcano-system rollout restart deploy/volcano-scheduler
kubectl -n volcano-system logs deploy/volcano-scheduler | grep -i -E 'action|plugin' | head
```

`helm upgrade` 시 ConfigMap이 차트 기본값으로 덮어써질 수 있다. upgrade 후 반드시 재적용하거나 helm values로 관리한다.

### Queue, HyperNode 생성

```bash
kubectl apply -f manifests/volcano/queue-and-topology.yaml
kubectl get queue
kubectl get hypernode
```

---

## 2-1. Queue 설계: 왜 하나만 두는가

### Queue가 하나면 분산 학습도 하나만 도는가? → 아니다

Volcano Queue는 잡을 한 줄로 세우는 대기열이 아니라 **여러 잡이 같이 쓰는 자원 풀**이다.
같은 Queue 안에서도 GPU만 남아 있으면 여러 PodGroup(gang)이 **동시에** 실행된다.
Volcano는 PodGroup마다 따로 "이 잡의 Pod를 전부 올릴 자리가 있는가"만 판단한다.

예: 온프렘 GPU 32장, Queue `onprem-gpu` 하나

| 잡 | 팀 | GPU | 상태 |
|---|---|---|---|
| llm-train | team-a | 16 (2노드 x 8) | Running |
| vision-train | team-b | 8 (1노드 x 8) | Running |
| rl-exp | team-b | 8 (1노드 x 8) | Running |

### 동시 실행 수를 정하는 것

| 단계 | 결정 요소 |
|---|---|
| Kueue | 팀 쿼터(`nominalQuota` + `borrowingLimit`) 안에서 몇 개의 잡을 admit할지 |
| Volcano | 실제 여유 GPU에 gang이 통째로 들어갈 수 있는지 |
| Volcano Queue | capability를 걸지 않았으므로 **동시 실행 수를 제한하지 않음** |

주의: Kueue `waitForPodsReady.blockAdmission: true`로 두면 앞 잡의 Pod가 전부 Ready가 될 때까지
다음 잡을 admit하지 않아서 **잡이 하나씩 순서대로 처리된다.** 이 레포에서는 `false`로 꺼 두었다.

### 팀별로 Volcano Queue를 나눠도 되는가

가능하다. `kubectl get queue`에서 팀별로 바로 보이는 장점이 있다. 단, 지켜야 할 조건:

- **capability를 걸지 말 것**: 걸면 Kueue가 cohort에서 GPU를 빌려 쓰도록 admit한 잡이 Volcano Queue 상한에 막혀 실행되지 못한다 (이중 쿼터)
- **reclaim은 계속 끌 것**: 회수는 Kueue 담당
- **팀별 Queue를 미리 만들 것**: PodGroup `queue`에 팀 Queue를 지정해야 하고 (`gang.example.com/volcano-queue` annotation), 팀 추가 시 Volcano Queue도 함께 생성해야 한다

쿼터 계산은 어차피 Kueue가 하므로 **Queue 하나가 설정이 단순하고 실수할 여지가 적다.**
팀별 사용량은 `kubectl get clusterqueue -o wide`로 확인한다.

---

## 3. 토폴로지 (HyperNode)

온프렘에는 AWS 토폴로지 라벨이 없으므로 직접 구성한다.

1. 노드 라벨 부여: GPU 노드 그룹 NodeConfig(`manifests/nodeadm/gpu-*.yaml`)로 등록 시 부여, 기존 노드는 `./scripts/label-onprem-node.sh <node> gpu-train <block> <rack>`
2. HyperNode 정의 (tier가 작을수록 가까움)

```
block-a (tier 2)
├── rack-01 (tier 1) ── gpu-node-1, gpu-node-2
└── rack-02 (tier 1) ── gpu-node-3, gpu-node-4
```

3. 잡에서 허용 범위 지정 — JobSet annotation `gang.example.com/network-topology-highest-tier`
   → `submit-training.sh`가 PodGroup `networkTopology`로 변환

| 값 | 의미 |
|---|---|
| `1` | 모든 Pod가 **같은 rack** 안에 있어야 함 (hard). 자리 없으면 대기 |
| `2` | 같은 block 안이면 됨 |
| 미지정 | 토폴로지 제약 없음 |

rack 구성이 바뀌면 노드 라벨과 HyperNode를 함께 수정한다. `hard` 모드는 조건이 안 맞으면 영원히 대기하므로
rack 하나에 들어가지 않는 크기의 잡에는 tier 2 이상을 지정해야 한다.

---

## 4. PodGroup

`scripts/submit-training.sh`가 JobSet에서 자동 계산해서 만든다.

```yaml
apiVersion: scheduling.volcano.sh/v1beta1
kind: PodGroup
metadata:
  name: llm-train            # = JobSet 이름 = Pod annotation group-name
  namespace: team-a
  ownerReferences: [JobSet]  # JobSet 삭제 시 함께 삭제
spec:
  minMember: 4               # sum(replicas * parallelism)
  minResources:
    nvidia.com/gpu: "32"     # Pod 수 * Pod당 GPU
  queue: onprem-gpu
  networkTopology:
    mode: hard
    highestTierAllowed: 1
```

PodGroup 상태:

| phase | 의미 |
|---|---|
| Pending | Pod 없음(Kueue가 아직 suspend 중) 또는 minResources 부족 |
| Inqueue | enqueue 통과, 배치 시도 중 |
| Running | minMember 이상 Pod가 실행 중 |
| Completed | 모든 Pod 종료 |

---

## 5. 일상 운영 명령

```bash
kubectl get podgroup -A -o wide
kubectl -n team-a describe podgroup llm-train      # Events에 gang 미충족 사유
kubectl get queue onprem-gpu -o yaml               # 상태, 실행 중 PodGroup 수
kubectl get hypernode
kubectl -n volcano-system logs deploy/volcano-scheduler --since=10m | grep llm-train
```

`vcctl` CLI를 설치하면 `vcctl queue list` 등도 사용 가능.

노드별 GPU 할당 현황:

```bash
kubectl describe nodes -l 'node.example.com/pool in (gpu-train,gpu-serve)' | grep -E '^Name:|nvidia.com/gpu'
```

---

## 6. 트러블슈팅

| 증상 | 확인 | 원인 / 조치 |
|---|---|---|
| Pod가 Pending, Events 없음 | `kubectl get pod -o jsonpath='{.spec.schedulerName}'` | schedulerName 오타 / volcano-scheduler 미동작 / PodGroup 없음 |
| PodGroup이 계속 Pending | `describe podgroup` | minResources > 클러스터 여유 GPU (다른 잡이 사용 중이거나 노드 장애) |
| `x/4 tasks in gang unschedulable` | `describe podgroup`, `describe pod` | 4개를 동시에 올릴 노드 조합 없음. GPU 단편화, taint/toleration, nodeSelector 불일치 |
| 일부 Pod만 Running | `get pod -o wide` | group-name annotation 누락 → Pod마다 별도 PodGroup 생성됨. JobSet 템플릿 확인 |
| 토폴로지 때문에 대기 | `describe podgroup` → network topology | `hard` + tier 1인데 한 rack에 자리 없음 → tier 상향 또는 대기 |
| 15분 후 Kueue가 evict | Kueue workload `PodsReadyTimeout` | 위 원인으로 gang이 시간 내 성립 안 됨. Kueue 쿼터 합계가 실제 GPU보다 크지 않은지 확인 |
| 재시작 후 gang 안 됨 | `get podgroup` phase | PodGroup이 Completed 상태로 남음 → PodGroup 삭제 후 재생성 (실환경 동작 검증 필요) |
| Pod 생성 시 webhook timeout | `kubectl -n volcano-system get pod -o wide` | volcano-admission이 하이브리드 노드에 있음 → 클라우드 노드로 이동 |

### GPU 단편화

GPU 8장 노드 4대에 1장짜리 dev 잡이 노드마다 흩어져 있으면, 총 여유가 28장이어도 8장짜리 Pod 4개 gang은 들어갈 수 없다.
- `binpack` 플러그인으로 작은 잡을 한 노드에 몰기
- dev 잡과 본 학습을 노드 풀(라벨/flavor)로 분리하는 것도 고려

---

## 7. 모니터링

volcano-scheduler는 Prometheus 메트릭을 노출한다 (포트/경로는 버전 문서 확인).

| 관심 지표 | 의미 |
|---|---|
| 스케줄링 latency (e2e) | session 처리 시간 — 노드/Pod 수 증가 시 확인 |
| unschedulable task 수 | gang 미충족으로 대기 중인 Pod |
| PodGroup phase별 개수 | Pending/Inqueue 장기 체류 감지 |

Kueue 메트릭(admit 대기 시간, evict 횟수)과 함께 보면 "쿼터 대기"인지 "물리 배치 대기"인지 구분할 수 있다.
- Kueue Pending 많음 → 팀 쿼터 부족
- Kueue Admitted인데 Volcano PodGroup Pending/Inqueue → 물리 자원/토폴로지/단편화 문제
