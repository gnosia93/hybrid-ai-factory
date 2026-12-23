# Kueue 운영 매뉴얼

이 레포에서 Kueue의 역할은 **팀 단위 GPU 쿼터, 우선순위, 선점, fair share**다 (Slurm의 account, QOS, fairshare에 해당).
실제 Pod를 노드에 배치하는 gang 스케줄링은 Volcano가 맡는다 → [../volcano/README.md](../volcano/README.md)

> API 버전과 필드명은 Kueue 버전에 따라 다르다. 적용 전에 `kubectl api-resources | grep kueue`와
> `helm show values oci://registry.k8s.io/kueue/charts/kueue --version <ver>`로 확인할 것.
> (예: v1beta2에서는 ClusterQueue `spec.cohort` → `spec.cohortName`)

---

## 1. 핵심 개념

| 리소스 | 범위 | 의미 | Slurm 대응 |
|---|---|---|---|
| ResourceFlavor | 클러스터 | "어떤 노드의 자원인가" (nodeLabels, taint) | partition |
| ClusterQueue | 클러스터 | 팀 쿼터, 선점 정책, fair share weight | account (GrpTRES) |
| Cohort | 클러스터 | ClusterQueue 묶음. 묶인 팀끼리 유휴 GPU를 빌려 씀 | account 계층 / shares |
| LocalQueue | 네임스페이스 | 사용자가 잡을 제출하는 큐. ClusterQueue를 가리킴 | `sbatch -A` |
| WorkloadPriorityClass | 클러스터 | 잡 우선순위 (Pod PriorityClass와 독립) | QOS |
| Workload | 네임스페이스 | Kueue가 잡마다 자동 생성하는 내부 객체. admit 상태 확인용 | job record |

### Admission 흐름

1. 사용자가 `kueue.x-k8s.io/queue-name` 라벨을 붙여 JobSet 제출
2. Kueue webhook이 JobSet을 **suspend** → Workload 생성 → ClusterQueue 대기열
3. 잡 전체가 요구하는 자원(예: GPU 32장)을 쿼터 안에서 **한 번에** 확보할 수 있으면 admit
   - 내 팀 `nominalQuota` → 부족하면 cohort에서 `borrowingLimit`까지 빌림 → 그래도 부족하면 선점 검토
4. admit 시 ResourceFlavor의 nodeLabels/tolerations를 Pod 템플릿에 주입하고 unsuspend
5. `waitForPodsReady.timeout` 안에 모든 Pod가 Ready가 아니면 evict → 쿼터 반환 → backoff 후 requeue

---

## 2. 설치

```bash
helm install kueue oci://registry.k8s.io/kueue/charts/kueue \
  --version <ver> \
  --namespace kueue-system --create-namespace \
  -f kueue-values.yaml
kubectl -n kueue-system rollout status deploy/kueue-controller-manager
```

### 하이브리드 노드 주의: controller를 클라우드 노드에 둘 것

Kueue는 JobSet/Pod 생성 시 호출되는 **admission webhook**을 갖는다. EKS 컨트롤 플레인이 온프렘 Pod IP로 라우팅되지 않으면
webhook 호출이 timeout 나서 **잡 제출 자체가 실패**한다. controller를 VPC 노드에 고정한다.

helm values의 nodeSelector/affinity 키는 차트 버전마다 달라서 `helm show values`로 확인 후 지정한다. 임시로는 patch:

```bash
kubectl -n kueue-system patch deploy kueue-controller-manager --type merge -p '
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
```

(patch는 다음 `helm upgrade` 때 되돌아가므로 최종적으로는 values에 반영)

### Controller 설정 반영

설정 파일: [`manifests/kueue/kueue-config.yaml`](../../manifests/kueue/kueue-config.yaml)

```bash
# helm으로 설치했다면 values의 managerConfig.controllerManagerConfigYaml에 넣고 helm upgrade (권장)
# 또는 ConfigMap 직접 수정 후 재시작
kubectl -n kueue-system edit cm kueue-manager-config
kubectl -n kueue-system rollout restart deploy/kueue-controller-manager
```

이 레포의 주요 설정:

| 설정 | 값 | 이유 |
|---|---|---|
| `waitForPodsReady.enable` | true | admit 후 Volcano가 gang을 못 올리면 쿼터를 잡고 있지 않도록 |
| `waitForPodsReady.timeout` | 15m | 대형 이미지 pull + Volcano gang 대기 |
| `waitForPodsReady.blockAdmission` | false | 팀이 여럿이므로 잡 하나 때문에 전체 admission을 멈추지 않음 |
| `fairSharing.enable` | true | cohort 안에서 weight 기준으로 빌린 GPU 회수 |
| `integrations.frameworks` | batch/job, jobset | 사용하는 잡 타입만 |

### 큐 생성

```bash
kubectl apply -f manifests/kueue/queues.yaml
kubectl get resourceflavor,clusterqueue,workloadpriorityclass
kubectl get localqueue -A
```

---

## 3. 팀 쿼터 설계

### 쿼터 필드

```yaml
- name: "nvidia.com/gpu"
  nominalQuota: 16     # 팀 기본 할당량
  borrowingLimit: 16   # 다른 팀 유휴 GPU를 최대 몇 장 더 빌릴지 (미설정 = 무제한)
  lendingLimit: 8      # 내 GPU 중 최대 몇 장 빌려줄지 → 16-8 = 8장은 항상 즉시 사용 보장
```

### 규칙

- **팀 nominalQuota 합계 = 실제 온프렘 GPU 총량.** 합이 더 크면 Kueue가 admit해도 실제 노드가 없어 Volcano에서 대기 → timeout 반복
- GPU만이 아니라 **cpu, memory도 coveredResources에 포함**해야 한다. Pod가 요청하는 자원이 어느 flavor에도 없으면 해당 잡은 영원히 admit 안 됨
- 노드 추가/제거, 장기 장애 시 ClusterQueue 쿼터도 함께 수정

### 새 팀 추가

```bash
TEAM=team-c
kubectl create namespace $TEAM
# queues.yaml의 team-a ClusterQueue를 복사해서 name/namespaceSelector를 바꾸고,
# 다른 팀들의 nominalQuota를 줄여 총량을 맞춘 뒤 apply
kubectl apply -f - <<EOF
apiVersion: kueue.x-k8s.io/v1beta1
kind: LocalQueue
metadata:
  name: training
  namespace: $TEAM
spec:
  clusterQueue: $TEAM
EOF
```

---

## 4. 우선순위와 선점

| WorkloadPriorityClass | value | 용도 |
|---|---|---|
| `production` | 1000 | 본 학습 |
| `dev` | 100 | 실험/디버깅 |

잡에 라벨로 지정: `kueue.x-k8s.io/priority-class: production`

ClusterQueue 선점 정책:

| 필드 | 값 | 동작 |
|---|---|---|
| `withinClusterQueue` | LowerPriority | 같은 팀 안에서 production이 dev를 선점 |
| `reclaimWithinCohort` | Any | 다른 팀에 빌려준 GPU가 필요하면 그 팀 잡을 선점해서 회수 |
| `borrowWithinCohort.policy` | LowerPriority | 빌리는 중에도 다른 팀의 낮은 우선순위 잡 선점 허용 |
| `borrowWithinCohort.maxPriorityThreshold` | 100 | 단, dev(100) 이하만 선점 |

선점된 잡은 Kueue가 **JobSet 전체를 suspend**(Pod 전부 삭제)하고 다시 대기열에 넣는다. 학습 코드는 반드시 체크포인트에서 재개할 것.

---

## 5. 일상 운영 명령

```bash
# 전체 현황 (팀별 대기/사용 GPU, 빌린 양)
kubectl get clusterqueue -o wide
kubectl get clusterqueue team-a -o jsonpath='{.status.flavorsUsage}' | jq

# 잡 상태
kubectl get workloads -A
kubectl -n team-a describe workload <name>      # 미admit / evict / 선점 사유

# 잡 제출 / 삭제
./scripts/submit-training.sh manifests/training/pytorch-jobset.yaml
kubectl -n team-a delete jobset llm-train

# 잡 일시 중지 (쿼터 반환, 대기열에서도 빠짐) / 재개
kubectl -n team-a patch workload <name> --type merge -p '{"spec":{"active":false}}'
kubectl -n team-a patch workload <name> --type merge -p '{"spec":{"active":true}}'
```

`kubectl-kueue` 플러그인(kueuectl)을 설치하면 `kubectl kueue list workloads`, `kubectl kueue stop workload <name>` 등을 쓸 수 있다.

### 유지보수: 새 잡 받지 않기

```bash
# Hold: 새 admit 중지, 실행 중 잡은 유지 / HoldAndDrain: 실행 중 잡도 evict
kubectl patch clusterqueue team-a --type merge -p '{"spec":{"stopPolicy":"Hold"}}'
kubectl patch clusterqueue team-a --type merge -p '{"spec":{"stopPolicy":"None"}}'
```

노드 점검 순서: ClusterQueue `Hold` → 해당 노드 잡 종료 대기(또는 `HoldAndDrain`) → `kubectl cordon/drain` → 점검 → `uncordon` → `None`

---

## 6. 트러블슈팅

| 증상 | 확인 | 원인 / 조치 |
|---|---|---|
| JobSet이 suspend 안 되고 바로 실행 | `kubectl get jobset -o yaml \| grep queue-name` | `kueue.x-k8s.io/queue-name` 라벨 누락, 또는 integrations에 jobset 미포함 |
| 잡 제출 시 `failed calling webhook ... timeout` | `kubectl -n kueue-system get pod -o wide` | Kueue controller가 하이브리드 노드에 있음 → 클라우드 노드로 이동 |
| Workload가 계속 Pending | `describe workload` → `couldn't assign flavors` | 쿼터 부족(정상 대기), 또는 요청 자원(cpu/memory 등)이 coveredResources에 없음 |
| `LocalQueue ... doesn't exist` | `kubectl -n <ns> get localqueue` | 네임스페이스에 LocalQueue 없음 / 이름 오타 |
| `ClusterQueue is inactive` | `kubectl describe clusterqueue` | ResourceFlavor 이름 오타, stopPolicy가 Hold |
| admit 후 15분마다 evict 반복 | `describe workload` → `PodsReadyTimeout` | 실제 노드가 부족(쿼터 > 실 용량), Volcano gang 미충족, 이미지 pull 실패 → [Volcano 트러블슈팅](../volcano/README.md#6-트러블슈팅) |
| 다른 팀 잡이 계속 선점됨 | `describe workload` → `Preempted` | borrowWithinCohort / reclaimWithinCohort 정책과 weight 검토 |

로그:

```bash
kubectl -n kueue-system logs deploy/kueue-controller-manager | grep -i <workload-name>
```

---

## 7. 모니터링

Kueue controller는 Prometheus 메트릭을 노출한다 (ServiceMonitor는 helm 값으로 활성화).

| 메트릭 | 의미 |
|---|---|
| `kueue_pending_workloads` | ClusterQueue별 대기 잡 수 |
| `kueue_admitted_active_workloads` | 실행 중 잡 수 |
| `kueue_cluster_queue_resource_usage` | 팀별 GPU 사용량 |
| `kueue_cluster_queue_nominal_quota` | 팀별 할당량 |
| `kueue_admission_wait_time_seconds` | 제출 → admit 대기 시간 |
| `kueue_evicted_workloads_total` | evict 횟수 (사유별) |

대시보드 권장: 팀별 `usage / nominal_quota`, 빌린 GPU, 대기 시간 p50/p95, evict 사유 추이.
