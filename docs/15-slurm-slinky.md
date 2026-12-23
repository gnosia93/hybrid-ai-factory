# 15. Slurm on Kubernetes: Slinky

[Slinky](https://slinky.schedmd.com/)는 Slurm 개발사 SchedMD가 만든 "Kubernetes 위의 Slurm" 프로젝트다.
이 레포에서는 **`sbatch`/`srun`을 그대로 쓰고 싶은 연구자**를 위해, GPU 노드 일부를 진짜 Slurm 클러스터로 제공하는 데 쓴다.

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

## 1. Slinky 구성 요소

| 프로젝트 | 하는 일 | 이 레포에서 |
|---|---|---|
| **slurm-operator** | Slurm 클러스터(slurmctld, slurmd, slurmdbd, slurmrestd, login)를 Kubernetes Pod로 운영. slurmd 노드 묶음은 `NodeSet` CRD | **사용** |
| slurm-bridge | Slurm을 Kubernetes 스케줄러로 사용 (Pod를 Slurm이 배치) | 사용 안 함 — 배치는 Volcano, 쿼터는 Kueue가 담당하므로 역할이 겹침 |
| slurm-exporter | Slurm 메트릭(파티션 · 노드 · 잡 · account)을 Prometheus로 | 사용 |

## 2. 왜 Kueue + Volcano와 별도로 Slurm을 두는가

| | Kueue + Volcano (기본 경로) | Slinky Slurm |
|---|---|---|
| 사용자 인터페이스 | YAML (JobSet, TrainJob, RayJob) | `sbatch`, `srun`, `squeue`, `sacct` (기존 HPC 스크립트 그대로) |
| 팀 쿼터 | ClusterQueue `nominalQuota` + cohort 빌려 쓰기/빌려주기 | account `GrpTRES` (하드 상한) |
| 우선순위 · 선점 | WorkloadPriorityClass, preemption 정책 | QOS `Priority`, `Preempt`, `PreemptMode=requeue` |
| fair share | Kueue fairSharing (weight) | multifactor priority + `Fairshare` (사용량 감쇠) — Slurm이 더 성숙 |
| gang | Volcano PodGroup `minMember` | Slurm 기본 동작 (잡의 모든 노드가 확보돼야 시작) |
| 토폴로지 | Volcano HyperNode | `topology/tree` (topology.conf) |
| 실행 단위 | 잡마다 컨테이너 이미지 | slurmd Pod 안에서 프로세스로 실행 (Pyxis/Enroot로 컨테이너 실행 가능) |
| 서빙 · 에이전트 · RL 샌드박스 | 지원 | 대상 아님 |
| 적합한 사용자 | 플랫폼 · ML 엔지니어, 쿠버네티스 네이티브 | 기존 Slurm/HPC 사용자, 연구자 |

**결론**: 두 경로를 같은 GPU에 겹쳐 쓰지 않는다. **노드 그룹으로 나눈다.**

## 3. 배치

```mermaid
flowchart LR
    user["연구자<br/>ssh → sbatch / srun"] -->|"온프렘 LB IP"| login
    subgraph ONPREM["온프렘"]
        subgraph SYS["cpu-system"]
            login["login Pod"]
            ctld["slurmctld"]
            dbd[("slurmdbd + MariaDB<br/>account · QOS · fairshare")]
            rest["slurmrestd"]
        end
        subgraph SLURM["gpu-slurm 노드 그룹"]
            d1["slurmd Pod<br/>GPU 8"]
            d2["slurmd Pod<br/>GPU 8"]
            d3["slurmd Pod<br/>GPU 8"]
            d4["slurmd Pod<br/>GPU 8"]
        end
        fs[("공유 스토리지<br/>/home · /data · /checkpoints")]
    end
    subgraph CLOUD["클라우드 노드"]
        op["slurm-operator<br/>+ webhook"]
    end
    login --> ctld
    ctld --> d1 & d2 & d3 & d4
    ctld --- dbd
    op -.->|"NodeSet · Controller 관리"| SLURM
    login --- fs
    SLURM --- fs
```

| 구성 요소 | 위치 | 이유 |
|---|---|---|
| slurm-operator (webhook 포함) | 클라우드 노드 | EKS 컨트롤 플레인이 webhook을 호출 |
| slurmctld · slurmdbd · slurmrestd · login | 온프렘 `cpu-system` | slurmd와 계속 통신 → DX를 건너지 않게 |
| slurmd NodeSet | 온프렘 `gpu-slurm` | 노드당 slurmd Pod 1개가 GPU 8장 전부를 잡고 Slurm이 job에 분배 |
| login 접속 | 온프렘 LoadBalancer IP (SSH) | 사내망/DX에서 접속 |

## 4. GPU 분할: gpu-slurm 노드 그룹

- 새 노드 그룹 `gpu-slurm` ([`manifests/nodeadm/gpu-slurm.yaml`](../manifests/nodeadm/gpu-slurm.yaml)) — 라벨 `node.example.com/pool=gpu-slurm`, GPU taint
- **Kueue flavor가 없다** → Kueue 잡이 들어오지 않고, Kueue 쿼터 계산에서도 빠진다
- Slurm과 Kubernetes 사이에서 GPU 노드를 옮길 때:
  1. 대상 노드 drain (Slurm: `scontrol update nodename=<n> state=drain`, Kubernetes: `kubectl drain`)
  2. `scripts/label-onprem-node.sh <node> gpu-train|gpu-slurm <block> <rack>`
  3. NodeSet `replicas`와 Kueue `nominalQuota`를 함께 갱신

## 5. 팀 관리 (Slurm 네이티브)

[`scripts/slurm-accounts.sh`](../scripts/slurm-accounts.sh)

| Kueue 설계 | Slurm 설정 |
|---|---|
| ClusterQueue team-a, `nominalQuota: 16`, `borrowingLimit: 16` | account team-a, `GrpTRES=gres/gpu=32` (하드 상한) + fairshare |
| `fairSharing.weight` | `Fairshare=1` + `PriorityWeightFairshare`, `PriorityDecayHalfLife=7-0` |
| WorkloadPriorityClass `production` / `dev` | QOS `production`(Preempt=dev) / `dev` |
| `lendingLimit` (최소 보장량) | 정확한 대응 없음 — QOS 선점과 fairshare로 근사 |

## 5-1. Kueue · Volcano 쪽 프레임워크와 충돌하지 않는가

같은 클러스터에 있지만 **GPU 노드를 나눠 쓰고, 서로의 Pod를 건드리지 않도록** 구성했다.

| 충돌 지점 | 왜 안 부딪치나 | 설정 |
|---|---|---|
| 같은 GPU를 두 시스템이 할당 | gpu-slurm 노드는 Kueue flavor가 없다 → JobSet · TrainJob · RayJob · LWS · 평가 Job(전부 Kueue 경유)은 nodeSelector상 들어갈 수 없음 | `queues.yaml`에 gpu-slurm flavor 없음 |
| Kueue를 안 거친 GPU Pod 유입 | GPU taint에 더해 `dedicated=slurm:NoSchedule` → GPU toleration만 가진 Pod도 차단 | `nodeadm/gpu-slurm.yaml`, slurmd toleration |
| Kueue 쿼터 계산 | gpu-slurm GPU는 어떤 ClusterQueue에도 없음 → 쿼터 ≠ 용량 문제 없음 | – |
| Volcano 스케줄러 | Volcano는 `schedulerName: volcano` Pod만 배치. slurmd Pod는 기본 스케줄러. HyperNode에 gpu-slurm 노드가 포함돼도 Volcano Pod는 nodeSelector로 걸러짐 | – |
| Kueue / Volcano webhook | Kueue는 queue-name 라벨이 있는 잡만, Volcano는 volcano 스케줄 Pod만 처리. Slinky CR · slurmd Pod는 대상 아님 (Kueue `pod` integration은 켜지 않음) | `kueue-config.yaml` |
| 선점 | Kueue 선점은 Kueue 워크로드만, Slurm QOS 선점은 Slurm 잡만 대상 | – |
| GPU DaemonSet (드라이버, device plugin, DCGM) | `dedicated=slurm` toleration 추가 필요 | `gpu-operator-dcgm-values.yaml` `daemonsets.tolerations` |
| GPU 유휴 알림 | slurmd Pod는 GPU를 상시 점유 → 알림 대상에서 `slurm` 네임스페이스 제외 | `alerts.yaml` |

**주의할 것** (설정이 아니라 운영 절차로 막아야 하는 것)
- 노드를 gpu-slurm ↔ gpu-train으로 옮길 때 drain 없이 라벨만 바꾸면, 실행 중인 Slurm 잡이나 Kueue 잡이 죽는다
- NVSentinel 등이 gpu-slurm 노드를 cordon/drain하면 slurmd Pod가 내려가 Slurm 노드가 `down`이 된다 → Slurm에서 먼저 drain하도록 연동
- 노드 이동 후 NodeSet `replicas`와 Kueue `nominalQuota`를 함께 고치지 않으면 한쪽이 없는 노드를 기대하게 된다

## 6. 모니터링

- slurm-exporter → Prometheus ([`monitors.yaml`](../manifests/monitoring/monitors.yaml)의 `slurm-exporter` ServiceMonitor)
- GPU 메트릭은 다른 노드 그룹과 동일하게 DCGM exporter가 수집. DCGM의 `pod` 라벨은 slurmd Pod로 나오므로, Slurm job 단위 GPU 사용량은 slurm-exporter / `sacct` 기준으로 본다

## 검증 필요 (설계 단계)

전체 검증 계획은 [90. 남은 작업과 검증 계획](90-verification-plan.md) 참고.

- Slinky chart 이름 · 버전, values 키 구조 ([`slurm-values.yaml`](../manifests/slinky/slurm-values.yaml)은 예시 구조)
- slurmd Pod에 GPU 8장 할당 + `gres.conf AutoDetect=nvml` 동작
- 멀티 노드 `srun` NCCL 통신 (slurmd Pod 간 IB/RoCE, hostNetwork 필요 여부)
- login Pod 사용자 인증(LDAP/SSSD), `/home` 공유
- Pyxis/Enroot로 컨테이너 잡 실행 여부
