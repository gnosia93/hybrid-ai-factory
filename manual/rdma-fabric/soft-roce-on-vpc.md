# Soft-RoCE on VPC 구성 매뉴얼

EC2 하이브리드 노드(VPC) 위에 **Soft-RoCE(`rdma_rxe`)** 를 올려, 온프렘 RoCE/IB 클러스터에 들어갈 RDMA · NCCL · Kubernetes 연동을 미리 검증하는 절차입니다.

- 전제: [readme.md](readme.md) Part 1의 1.1 ~ 1.5(VPC, TGW, 하이브리드 노드 조인, Cilium)가 끝나 있어야 합니다.
- 범위: [readme.md](readme.md) Part 3의 4번(Soft-RoCE RC 동작 확인)과 5번(K8s 연동, NCCL 테스트)을 구체적인 명령 수준으로 풀어 씁니다.
- 이 문서는 **추가 문서**입니다. 기존 파일은 고치지 않았고, 기존 내용과 맞지 않는 부분은 [8. 기존 문서와의 충돌 및 수정 제안](#8-기존-문서와의-충돌-및-수정-제안)에 모았습니다. 본문 중에는 `> [기존 문서 수정 제안 #N]` 형태로 표시합니다.
- 상태: 설계 단계. 명령과 YAML은 실환경에서 돌려 보지 않았습니다. "검증 필요"로 표시한 부분은 테스트 결과로 확정해야 합니다.

---

## 1. 전체 아키텍처

### 1.1 테스트 환경 구성도

```mermaid
flowchart LR
    subgraph AWS["AWS Region"]
        cp["EKS Control Plane"]

        subgraph EKSVPC["EKS VPC 10.0.0.0/16"]
            cloud["클라우드 노드<br/>Kueue · Volcano · JobSet 등 웹훅 컨트롤러"]
        end

        tgw{{"Transit Gateway<br/>(온프렘 DX/VPN 대역)"}}

        subgraph HYVPC["하이브리드 VPC 10.80.0.0/16 (온프렘 역할)"]
            subgraph SUBNET["단일 AZ · 단일 서브넷 (선택: Cluster Placement Group)"]
                subgraph N1["EC2 하이브리드 노드 A (Ubuntu, nodeadm)"]
                    p1["학습 Pod<br/>NCCL_NET=IB, NCCL_IB_HCA=rxe0"]
                    rxe1["rxe0<br/>(rdma_rxe, 소프트웨어 RoCEv2)"]
                    ena1["ens5 = 기본 ENI (ENA)<br/>노드 IP · Cilium · rxe0"]
                    efa1["(선택) efa-only ENI<br/>Soft-RoCE와 무관"]
                    p1 --> rxe1 --> ena1
                end
                subgraph N2["EC2 하이브리드 노드 B"]
                    p2["학습 Pod"]
                    rxe2["rxe0"]
                    ena2["ens5 (ENA)"]
                    p2 --> rxe2 --> ena2
                end
            end
            sg["보안 그룹 (자기 참조)<br/>UDP 4791 RoCEv2 데이터<br/>TCP NCCL 부트스트랩 · torchrun"]
        end
    end

    cp <-->|"443 / 10250"| tgw
    cloud --- tgw
    tgw --- HYVPC
    ena1 <==>|"RoCEv2 = UDP/IP 4791<br/>노드 IP ↔ 노드 IP"| ena2
    ena1 <-.->|"TCP: NCCL bootstrap,<br/>torchrun 29500"| ena2
    sg -.- SUBNET
```

핵심은 세 가지입니다.

1. **rxe0은 기본 ENI(ENA, `ens5`) 위에 만듭니다.** RoCEv2 패킷은 노드 IP를 출발지 · 목적지로 하는 평범한 UDP 패킷이므로 VPC가 그대로 전달합니다.
2. **RDMA 데이터는 Cilium을 거치지 않습니다.** `rdma_rxe`는 호스트 커널의 UDP 소켓으로 직접 송수신하므로 Pod veth, VXLAN, NetworkPolicy가 적용되지 않습니다. 반면 NCCL 부트스트랩(TCP)은 Pod 네트워크를 탈 수 있습니다.
3. **EFA와는 독립입니다.** EFA ENI(`efa-only`)가 있어도 Soft-RoCE는 그것을 쓰지 않습니다. 반대로 NCCL이 EFA로 빠지지 않게 막아야 합니다([5.3](#53-nccl-환경-변수)).

### 1.2 온프렘 목표 구성과의 대응

| 구성 요소 | VPC 테스트 환경 (이 문서) | 온프렘 목표 환경 | 검증이 옮겨 가는가 |
|---|---|---|---|
| RDMA 장치 | `rxe0` (소프트웨어) | ConnectX `mlx5_*` (하드웨어 RoCE) 또는 IB HCA | verbs · NCCL 설정 방식은 옮겨 감. 장치 이름은 바뀜 |
| 물리 망 | ENA, VPC (손실 가능, PFC/ECN 없음) | 무손실 이더넷(PFC/ECN/DCQCN) 또는 IB | 옮겨 가지 않음 |
| 전송 | RoCEv2 (UDP 4791) | RoCEv2 또는 IB | RoCEv2면 같은 패킷 형식 |
| K8s 노출 | hostNetwork + privileged, 또는 RDMA shared device plugin | NVIDIA Network Operator (shared device plugin / SR-IOV, Multus) | hostNetwork 경로는 옮겨 감. SR-IOV/Multus는 재현 불가 |
| GPUDirect RDMA | 불가 (호스트 메모리 경유) | `nvidia-peermem` / DMA-BUF | 옮겨 가지 않음 |
| 성능 | CPU 바인딩, 하드웨어 대비 매우 낮음 | 라인 레이트 근처 | 옮겨 가지 않음 |

---

## 2. RDMA 전송 방식 비교 (IB / RoCE / Soft-RoCE / iWARP / EFA)

[readme.md](readme.md) 2.2의 비교표를, VPC에서 무엇을 쓸 수 있는가라는 관점으로 다시 정리합니다.

### 2.1 프로토콜 스택

```mermaid
flowchart TB
    subgraph APP["애플리케이션 / 통신 라이브러리"]
        nccl["NCCL · MPI · UCX"]
    end
    subgraph API["API"]
        verbs["ibverbs (libibverbs + rdma_cm)"]
        lf["libfabric (aws-ofi-nccl)"]
    end
    nccl --> verbs
    nccl --> lf

    subgraph IB["InfiniBand"]
        ib1["IB 전송 (RC/UD/...)"] --> ib2["IB 네트워크 계층 (LID/GRH)"] --> ib3["IB 링크 · 크레딧 흐름제어<br/>IB 스위치 · Subnet Manager"]
    end
    subgraph ROCE["RoCEv2 (하드웨어)"]
        r1["IB 전송 (BTH)"] --> r2["UDP 4791"] --> r3["IP"] --> r4["이더넷 + PFC/ECN<br/>ConnectX NIC가 처리"]
    end
    subgraph RXE["Soft-RoCE (rdma_rxe)"]
        s1["IB 전송 (BTH)<br/>커널 소프트웨어 처리"] --> s2["UDP 4791"] --> s3["IP"] --> s4["일반 이더넷 NIC (ENA)"]
    end
    subgraph IW["iWARP (하드웨어) / siw (소프트웨어)"]
        w1["RDMAP / DDP / MPA"] --> w2["TCP"] --> w3["IP"] --> w4["이더넷"]
    end
    subgraph EFA["EFA"]
        e1["SRD (Nitro 카드)"] --> e2["AWS 내부 망"]
    end

    verbs --> ib1
    verbs --> r1
    verbs --> s1
    verbs --> w1
    lf --> e1
```

### 2.2 패킷 모양

```
IB      : | LRH | GRH(옵션) | BTH | 페이로드 | ICRC | VCRC |
RoCEv1  : | Eth (EtherType 0x8915) | GRH | BTH | 페이로드 | ICRC | FCS |         ← L2 전용, 라우팅 불가
RoCEv2  : | Eth | IPv4/IPv6 | UDP dst 4791 | BTH | 페이로드 | ICRC | FCS |      ← Soft-RoCE도 이 형식
iWARP   : | Eth | IP | TCP | MPA | DDP | RDMAP | 페이로드 | CRC | FCS |
EFA/SRD : AWS 비공개 형식 (Nitro 카드가 VPC 캡슐화)
```

RoCEv2와 Soft-RoCE는 **선로 위 패킷이 같습니다.** 그래서 rxe ↔ ConnectX 사이에서도 통신이 됩니다(성능은 느린 쪽에 맞춰짐). VPC가 Soft-RoCE를 통과시키는 이유는 이 패킷이 VPC 입장에서 그냥 UDP이기 때문입니다.

### 2.3 비교표

| | InfiniBand | RoCEv2 (HW) | **Soft-RoCE (rxe)** | iWARP (HW) | siw (Soft-iWARP) | EFA |
|---|---|---|---|---|---|---|
| 물리 망 | IB 전용 스위치 | 이더넷 (무손실 설정 권장) | 아무 이더넷 | 이더넷 | 아무 이더넷 | AWS 망 |
| 전송 | IB | IB 전송 over UDP 4791 | 같음 (소프트웨어) | TCP (NIC 오프로드) | TCP (커널) | SRD |
| 손실 처리 | 크레딧 → 손실 없음 | PFC/ECN + go-back-N | go-back-N (소프트웨어 재전송) | TCP 재전송 | TCP 재전송 | 하드웨어 멀티패스 재전송 |
| QP 타입 | RC/UC/UD/XRC/DC | RC/UC/UD/XRC (DC는 NVIDIA 확장) | RC/UC/UD | RC 상당 | RC 상당 | SRD/UD |
| 연결 수립 | 앱이 QP 정보 교환 또는 rdma_cm | 같음 | 같음 | **rdma_cm 필수** | **rdma_cm 필수** | libfabric |
| 커널 우회 · 제로 카피 | 예 | 예 | **아니요** (API는 verbs지만 커널이 처리) | 예 | 아니요 | 예 |
| GPUDirect RDMA | 예 | 예 | 아니요 | 일부 NIC | 아니요 | 예 (p4d/p5 등) |
| NCCL 지원 | IB transport | IB transport | IB transport (기능 검증용) | 지원 안 함 (NCCL은 rdma_cm을 쓰지 않음, 검증 필요) | 지원 안 함 | aws-ofi-nccl 플러그인 |
| VPC에서 사용 | 불가 | 불가 (ConnectX 없음) | **가능** | 불가 | 가능 | 지원 인스턴스에서 가능 |
| 보안 그룹 | – | – | UDP 4791 | – | TCP (기본 포트 없음, rdma_cm이 고름) | 자기 참조 전체 허용 |
| 이 레포에서의 용도 | 온프렘 목표 | 온프렘 목표 | **VPC에서 RoCE 경로 사전 검증** | – | verbs/rdma_cm 앱 참고용 | VPC에서 GPU 성능 테스트 |

**Soft-RoCE를 고르는 이유**: 온프렘이 RoCEv2든 IB든 NCCL은 같은 `IB` transport와 같은 verbs API를 씁니다. Soft-RoCE는 VPC에서 이 경로를 그대로 타는 유일한 방법입니다. iWARP(siw)는 NCCL이 쓰지 않고, EFA는 다른 플러그인(OFI)을 탑니다.

### 2.4 NCCL이 전송 경로를 고르는 순서

```mermaid
flowchart TD
    start["NCCL init"] --> net{"NCCL_NET 지정?"}
    net -->|"없음"| plug{"외부 net 플러그인<br/>(libnccl-net.so, aws-ofi-nccl) 있음?"}
    plug -->|"있음"| ofi["OFI 플러그인 → EFA 사용 시도<br/>⚠ Soft-RoCE 테스트가 EFA로 샘"]
    plug -->|"없음"| ibchk
    net -->|"IB"| ibchk{"verbs 장치 중<br/>NCCL_IB_HCA와 일치하는 것?"}
    net -->|"Socket"| sock["TCP 소켓 (NCCL_SOCKET_IFNAME)"]
    ibchk -->|"rxe0 찾음"| ib["NET/IB : Using rxe0:1/RoCE<br/>✅ 목표 경로"]
    ibchk -->|"없음 / 권한 부족"| fallback["Socket으로 조용히 폴백<br/>⚠ 기능 검증 실패로 봐야 함"]
```

---

## 3. AWS 리소스 구성

### 3.1 인스턴스

| 용도 | 인스턴스 예시 | 비고 |
|---|---|---|
| verbs · perftest만 확인 | `c6i.xlarge`, `m6i.large` 등 아무 Nitro 인스턴스 2대 | GPU 불필요. 가장 싸게 RDMA 경로 확인 |
| NCCL IB transport 확인 | `g5.xlarge`, `g6.xlarge` 등 GPU 1장짜리 2대 | GPUDirect가 없으므로 GPU 종류는 중요하지 않음 |
| EFA와 함께 확인 | p4d/p5 등 EFA 지원 타입 | [readme.md](readme.md) 1.6 참고. Soft-RoCE는 기본 ENI에서만 동작 |

- OS는 **Ubuntu 22.04 / 24.04**를 권장합니다. 하이브리드 노드가 지원하는 OS이고, `rdma_rxe` 모듈과 `rdma-core`를 패키지로 받을 수 있습니다. RHEL/AL2023을 쓰면 `modinfo rdma_rxe`로 모듈 존재부터 확인합니다.
- 같은 AZ의 같은 서브넷에 둡니다. Soft-RoCE는 라우팅되므로 서브넷이 달라도 동작하지만, 지연과 손실 변수를 줄이기 위해서입니다. Cluster Placement Group은 선택입니다.
- Soft-RoCE는 패킷을 CPU로 처리합니다. vCPU가 너무 적으면 NCCL과 rxe가 CPU를 두고 경쟁합니다.

### 3.2 보안 그룹

하이브리드 노드 보안 그룹에 **자기 자신을 참조하는** 규칙을 추가합니다. `0.0.0.0/0`이나 VPC 전체 대역은 열지 않습니다.

| 방향 | 프로토콜 · 포트 | 소스/대상 | 용도 |
|---|---|---|---|
| 인바운드 | UDP 4791 | 하이브리드 노드 SG (자기 참조) | RoCEv2 데이터 |
| 인바운드 | TCP 1024-65535 | 하이브리드 노드 SG (자기 참조) | NCCL 부트스트랩 · 프록시(임의 포트), torchrun rendezvous 29500, perftest 18515 |
| 인바운드 | ICMP 전체 | 하이브리드 노드 SG (자기 참조) | ping, PMTU 확인 |

```bash
SG=<hybrid-node-sg-id>
aws ec2 authorize-security-group-ingress --group-id "$SG" \
  --ip-permissions \
  "IpProtocol=udp,FromPort=4791,ToPort=4791,UserIdGroupPairs=[{GroupId=$SG,Description=RoCEv2}]" \
  "IpProtocol=tcp,FromPort=1024,ToPort=65535,UserIdGroupPairs=[{GroupId=$SG,Description=NCCL-bootstrap}]" \
  "IpProtocol=icmp,FromPort=-1,ToPort=-1,UserIdGroupPairs=[{GroupId=$SG,Description=ICMP}]"
```

테스트 환경이라 규칙을 단순하게 하고 싶다면 자기 참조 "모든 트래픽" 규칙 하나로 대신해도 됩니다. EFA를 함께 쓰면 어차피 그 규칙이 필요합니다([readme.md](readme.md) 1.4).

> [기존 문서 수정 제안 #1] [readme.md](readme.md) 1.4는 Soft-RoCE에 "노드 간 UDP 4791 허용"만 적고 있습니다. NCCL과 torchrun은 TCP 부트스트랩이 먼저 성공해야 RDMA로 넘어가므로, 4791만 열면 NCCL 초기화가 멈춥니다.

### 3.3 Source/Dest Check와 Pod IP

- RoCEv2 패킷의 출발지 · 목적지는 **노드 IP**이므로 Source/Dest Check와 관계없습니다.
- [readme.md](readme.md) 1.3의 A안(정적 라우트, Source/Dest Check 끔)이나 B안(VXLAN)은 **NCCL 부트스트랩 TCP가 Pod IP를 쓸 때만** 영향을 줍니다. hostNetwork 방식([5.1](#51-방식-a-hostnetwork--privileged-권장-출발점))이면 둘 다 상관없습니다.
- **macvlan/ipvlan 같은 Multus 2차 네트워크는 VPC에서 쓰기 어렵습니다.** ENA는 ENI에 할당되지 않은 MAC/IP의 패킷을 버립니다. 온프렘 SR-IOV + Multus 구성은 VPC에서 재현하지 않는 것으로 범위를 정합니다.

---

## 4. 노드 구성 (각 하이브리드 노드에서)

### 4.1 패키지와 커널 모듈

```bash
sudo apt-get update
sudo apt-get install -y rdma-core ibverbs-utils ibverbs-providers rdmacm-utils perftest iproute2

# rdma_rxe 모듈. AWS 커널(linux-aws)에서 모듈이 없으면 extra 모듈 패키지를 설치
sudo modprobe rdma_rxe || {
  sudo apt-get install -y "linux-modules-extra-$(uname -r)"
  sudo modprobe rdma_rxe
}
lsmod | grep rdma_rxe
```

> [기존 문서 수정 제안 #2] [readme.md](readme.md) 1.7의 설치 명령에는 `ibverbs-providers`(rxe 사용자 공간 드라이버), `rdmacm-utils`(rping), 커널 extra 모듈 패키지가 빠져 있습니다. Ubuntu AWS 커널에서는 extra 패키지가 없으면 `modprobe rdma_rxe`가 실패할 수 있습니다.

### 4.2 rxe 장치 생성

```bash
IFACE=ens5      # 기본 ENI. `ip -br addr`에서 노드 IP가 붙은 인터페이스 확인
sudo rdma link add rxe0 type rxe netdev "$IFACE"

rdma link show          # link rxe0/1 state ACTIVE physical_state LINK_UP netdev ens5
ibv_devices             # rxe0 표시
ibv_devinfo -d rxe0     # transport: InfiniBand, link_layer: Ethernet, active_mtu: 4096
```

EFA가 있는 인스턴스에서는 `ibv_devices`에 EFA 장치(`rdmap*` 등)도 함께 보입니다. 정상입니다. 아래부터는 항상 `-d rxe0`으로 장치를 지정합니다.

### 4.3 재부팅 후에도 유지

`rdma link add`는 재부팅하면 사라집니다. 모듈 자동 로드와 systemd 유닛을 둡니다.

```bash
echo rdma_rxe | sudo tee /etc/modules-load.d/rdma_rxe.conf

sudo tee /etc/systemd/system/soft-roce.service >/dev/null <<'EOF'
[Unit]
Description=Create Soft-RoCE device rxe0 on ens5
After=network-online.target
Wants=network-online.target
Before=kubelet.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=/sbin/modprobe rdma_rxe
ExecStart=/bin/sh -c 'rdma link show rxe0 >/dev/null 2>&1 || rdma link add rxe0 type rxe netdev ens5'
ExecStop=/bin/sh -c 'rdma link delete rxe0 || true'

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now soft-roce.service
```

### 4.4 GID 인덱스 확인

RoCEv2는 GID 테이블에서 IPv4 주소에 해당하는 항목을 골라야 합니다. 인덱스는 인터페이스에 붙은 주소(IPv6 링크 로컬 등)에 따라 바뀌므로 노드마다 확인합니다.

```bash
ibv_devinfo -v -d rxe0 | grep -E 'GID\['
#   GID[  0]:  fe80::xxxx:xxxx:xxxx:xxxx, RoCE v2     ← IPv6 링크 로컬
#   GID[  1]:  ::ffff:10.80.1.10, RoCE v2             ← 노드 IPv4  → 이 인덱스를 사용
```

보통 `1`이지만, 모든 노드에서 같은 값인지 확인한 뒤 `NCCL_IB_GID_INDEX`와 perftest `-x`에 씁니다.

### 4.5 MTU

| 구간 | MTU | Soft-RoCE에 미치는 영향 |
|---|---|---|
| 같은 VPC 안 ENA | 9001 | `active_mtu 4096` (RoCE 최대값) |
| TGW 경유 | 8500 | 노드 간 RDMA는 같은 VPC 안이므로 보통 해당 없음 |
| 인터넷 게이트웨이/VPN 경유 | 1500 이하 | RDMA 트래픽이 이 경로를 타면 안 됨 |

`ibv_devinfo -d rxe0 | grep mtu`에서 `active_mtu`가 1024 이하로 나오면 인터페이스 MTU를 먼저 확인합니다(`ip link show ens5`).

### 4.6 containerd memlock

RDMA 메모리 등록(`ibv_reg_mr`)은 페이지를 고정하므로 memlock 한도가 필요합니다. 컨테이너는 containerd의 rlimit을 물려받습니다.

```bash
sudo mkdir -p /etc/systemd/system/containerd.service.d
sudo tee /etc/systemd/system/containerd.service.d/memlock.conf >/dev/null <<'EOF'
[Service]
LimitMEMLOCK=infinity
EOF
sudo systemctl daemon-reload
sudo systemctl restart containerd

# 확인: 노드의 아무 컨테이너에서
#   ulimit -l   → unlimited
```

> [기존 문서 수정 제안 #3] [readme.md](readme.md) 1.7과 2.5는 "memlock unlimited와 `IPC_LOCK`"이 필요하다고만 적고 있습니다. Kubernetes Pod spec에는 rlimit 필드가 없으므로 **노드의 containerd 설정**으로 풀어야 한다는 점을 명시해야 합니다. 온프렘 GPU 노드도 마찬가지입니다.

### 4.7 노드 라벨

Soft-RoCE가 켜진 노드를 구분하는 라벨을 붙입니다. 기존 노드 그룹 라벨(`node.example.com/pool`)과는 별개입니다.

```bash
kubectl label node <node> node.example.com/rdma=soft-roce
```

nodeadm으로 새로 조인하는 노드라면 NodeConfig의 `--node-labels`에 `node.example.com/rdma=soft-roce`를 덧붙입니다.

> [기존 문서 수정 제안 #4] `manifests/nodeadm/gpu-*.yaml`과 `scripts/label-onprem-node.sh`에는 RDMA 종류를 나타내는 라벨이 없습니다. 테스트 환경(`soft-roce`)과 온프렘(`roce`/`ib`)에서 NCCL 설정이 다르므로, `node.example.com/rdma` 같은 라벨을 NodeConfig 템플릿에 추가하고 학습 매니페스트의 nodeSelector와 NCCL 환경 변수를 그 라벨에 맞추는 것을 권장합니다.

---

## 5. Kubernetes에서 사용

Pod가 rxe0을 쓰려면 세 가지가 필요합니다.

1. `/dev/infiniband/uverbs*`, `/dev/infiniband/rdma_cm` 장치 접근
2. memlock 무제한 ([4.6](#46-containerd-memlock)) + `IPC_LOCK` capability
3. 컨테이너 이미지 안의 rxe 사용자 공간 드라이버 (`/etc/libibverbs.d/rxe.driver`, `librxe-rdmav*.so`)

```mermaid
flowchart LR
    subgraph A["방식 A: hostNetwork + privileged (권장 출발점)"]
        pa["Pod<br/>netns = 호스트"] -->|"/dev/infiniband (privileged)"| ra["rxe0"] --> ea["ens5"]
        pa -->|"NCCL bootstrap TCP<br/>NCCL_SOCKET_IFNAME=ens5"| ea
    end
    subgraph B["방식 B: Pod 네트워크 + RDMA shared device plugin (검증 필요)"]
        pb["Pod<br/>netns = Pod (Cilium)"] -->|"rdma/rxe 리소스<br/>(device plugin이 장치 주입)"| rb["rxe0<br/>rdma netns = shared"] --> eb["ens5"]
        pb -->|"NCCL bootstrap TCP<br/>NCCL_SOCKET_IFNAME=eth0"| cil["Cilium (veth / VXLAN)"] --> eb
    end
```

| | 방식 A: hostNetwork + privileged | 방식 B: shared device plugin |
|---|---|---|
| 구성 난이도 | 낮음 | 플러그인 설치 · 설정 필요 |
| 보안 | 낮음 (테스트 전용) | privileged 불필요 |
| 온프렘과 비슷한 정도 | `manifests/training/pytorch-jobset.yaml` 주석의 hostNetwork 경로와 같음 | Network Operator의 shared device plugin 경로와 같음 |
| 불확실성 | 낮음 | 플러그인이 PCI 장치가 없는 rxe를 찾을 수 있는지 검증 필요 |

### 5.1 방식 A: hostNetwork + privileged (권장 출발점)

먼저 Pod 두 개로 perftest를 돌려 Pod 안에서 RDMA가 되는지 확인합니다. Kueue는 `queue-name` 라벨이 없는 Pod를 관리하지 않으므로(`manageJobsWithoutQueueName` 미설정) 테스트 네임스페이스에서 바로 뜹니다. **팀 쿼터를 거치지 않으므로 테스트 환경에서만** 씁니다.

```yaml
# rdma-test.yaml — kubectl create ns rdma-test && kubectl apply -f rdma-test.yaml
apiVersion: v1
kind: Pod
metadata:
  name: rdma-server
  namespace: rdma-test
  labels: {app: rdma-test}
spec:
  hostNetwork: true
  dnsPolicy: ClusterFirstWithHostNet
  nodeSelector: {node.example.com/rdma: soft-roce}
  tolerations:
    - {key: nvidia.com/gpu, operator: Exists, effect: NoSchedule}
  affinity:
    podAntiAffinity:            # server와 client를 다른 노드에
      requiredDuringSchedulingIgnoredDuringExecution:
        - labelSelector: {matchLabels: {app: rdma-test}}
          topologyKey: kubernetes.io/hostname
  containers:
    - name: perftest
      image: ubuntu:24.04
      command: ["bash", "-c"]
      args:
        - |
          apt-get update -qq && apt-get install -y -qq ibverbs-utils ibverbs-providers rdmacm-utils perftest >/dev/null
          ulimit -l
          ibv_devinfo -d rxe0
          sleep infinity
      securityContext:
        privileged: true        # /dev/infiniband 접근. 테스트 전용
        capabilities: {add: ["IPC_LOCK"]}
---
# rdma-client: 이름만 바꾼 같은 spec
apiVersion: v1
kind: Pod
metadata:
  name: rdma-client
  namespace: rdma-test
  labels: {app: rdma-test}
spec:
  hostNetwork: true
  dnsPolicy: ClusterFirstWithHostNet
  nodeSelector: {node.example.com/rdma: soft-roce}
  tolerations:
    - {key: nvidia.com/gpu, operator: Exists, effect: NoSchedule}
  affinity:
    podAntiAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        - labelSelector: {matchLabels: {app: rdma-test}}
          topologyKey: kubernetes.io/hostname
  containers:
    - name: perftest
      image: ubuntu:24.04
      command: ["bash", "-c"]
      args:
        - |
          apt-get update -qq && apt-get install -y -qq ibverbs-utils ibverbs-providers rdmacm-utils perftest >/dev/null
          sleep infinity
      securityContext:
        privileged: true
        capabilities: {add: ["IPC_LOCK"]}
```

> [기존 문서 수정 제안 #5] `manifests/training/pytorch-jobset.yaml`의 주석은 "hostNetwork를 켜고 `NCCL_SOCKET_IFNAME`/`NCCL_IB_HCA` 지정"만 안내합니다. hostNetwork만으로는 `/dev/infiniband`에 접근할 수 없으므로, **장치 노출(privileged 또는 RDMA device plugin 리소스)** 과 **`IPC_LOCK`** 도 함께 적어야 합니다.

### 5.2 방식 B: RDMA shared device plugin (검증 필요)

```bash
# rdma netns 모드가 shared여야 Pod netns에서도 rxe0이 보임 (기본값)
rdma system show        # netns shared ...
```

[k8s-rdma-shared-dev-plugin](https://github.com/Mellanox/k8s-rdma-shared-dev-plugin) ConfigMap 예시입니다.

```json
{
  "periodicUpdateInterval": 300,
  "configList": [
    {
      "resourceName": "rxe",
      "rdmaHcaMax": 100,
      "selectors": { "ifNames": ["ens5"] }
    }
  ]
}
```

- 플러그인은 `rdma/rxe` 리소스를 광고하고, 이 리소스를 요청한 Pod에 `/dev/infiniband/*`를 주입합니다. Pod는 `resources.limits: {rdma/rxe: 1}`과 `IPC_LOCK`만 있으면 되고 privileged가 필요 없습니다.
- **검증 필요**: 플러그인은 NIC의 PCI 장치 아래에서 RDMA 장치를 찾습니다. rxe0은 PCI 장치에 붙어 있지 않은 소프트웨어 장치라 `ifNames` 셀렉터로 찾지 못할 수 있습니다. `kubectl describe node`의 `Allocatable`에 `rdma/rxe`가 나오지 않으면 방식 A로 검증을 진행하고, 결과를 [readme.md](readme.md)의 검증 표에 반영합니다.
- DaemonSet은 `node.example.com/rdma=soft-roce` 노드에만 배치하고, GPU taint에 대한 toleration을 줍니다.

> [기존 문서 수정 제안 #6] [readme.md](readme.md) 1.7 표는 "Multus, RDMA shared device plugin 등 K8s 연동: 대체로 가능"으로 적고 있습니다. VPC에서는 ENA가 할당되지 않은 MAC/IP를 버리므로 Multus macvlan/ipvlan 2차 네트워크는 사실상 안 되고, shared device plugin도 rxe 탐지가 확인되지 않았습니다. "hostNetwork 방식: 가능 / shared device plugin: 검증 필요 / Multus 2차 네트워크 · SR-IOV: 불가"로 나눠 적는 것을 권장합니다.

### 5.3 NCCL 환경 변수

| 변수 | 값 | 이유 |
|---|---|---|
| `NCCL_NET` | `IB` | 이미지에 `aws-ofi-nccl`이 있으면 NCCL이 OFI(EFA) 플러그인을 먼저 고릅니다. IB transport를 강제합니다 |
| `NCCL_IB_HCA` | `rxe0` | EFA 등 다른 verbs 장치를 제외합니다. 온프렘에서는 `mlx5` 등으로 바뀝니다 |
| `NCCL_IB_GID_INDEX` | `1` ([4.4](#44-gid-인덱스-확인)에서 확인한 값) | RoCEv2 IPv4 GID |
| `NCCL_SOCKET_IFNAME` | 방식 A: `ens5`, 방식 B: `eth0` | 부트스트랩 TCP 인터페이스. 잘못 잡으면 `lo`나 `cilium_*`로 시도함 |
| `NCCL_NET_GDR_LEVEL` | `LOC` | GPUDirect RDMA를 쓰지 않음을 명시 (rxe는 GPU 메모리 등록 불가) |
| `NCCL_DEBUG` | `INFO` | 로그에서 선택된 전송 확인 |
| `NCCL_DEBUG_SUBSYS` | `INIT,NET` | 로그 양 줄이기 |

> [기존 문서 수정 제안 #7] [readme.md](readme.md) 1.6은 "컨테이너 이미지에 NCCL과 `aws-ofi-nccl`이 들어 있어야 한다"고 하고, 1.7은 Soft-RoCE에 `NCCL_IB_HCA`와 `NCCL_IB_GID_INDEX`만 지정하라고 합니다. 같은 이미지로 Soft-RoCE를 테스트하면 NCCL이 OFI 플러그인(EFA)을 먼저 골라 IB 경로를 검증하지 못합니다. 1.7에 `NCCL_NET=IB`를 추가해야 합니다.

> [기존 문서 수정 제안 #8] `manifests/kubeflow-trainer/cluster-training-runtime.yaml` 주석은 `NCCL_IB_HCA` 예시로 `mlx5`만 보여 줍니다. 테스트 환경용 런타임(`rxe0`, `NCCL_NET=IB`, `NCCL_IB_GID_INDEX`)을 별도 `ClusterTrainingRuntime`으로 두거나, [수정 제안 #4](#47-노드-라벨)의 RDMA 라벨에 따라 값을 나누는 방안을 주석에 추가하는 것을 권장합니다.

### 5.4 NCCL 테스트 (JobSet, 2노드 x GPU 1장)

GPU 인스턴스 2대에서 실행합니다. 기존 [`pytorch-jobset.yaml`](../../manifests/training/pytorch-jobset.yaml)과 같은 JobSet 구조이고, Kueue · Volcano를 거치지 않는 테스트 전용 형태입니다.

```yaml
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata:
  name: nccl-rxe
  namespace: rdma-test
spec:
  network:
    enableDNSHostnames: true
  replicatedJobs:
    - name: worker
      replicas: 1
      template:
        spec:
          parallelism: 2
          completions: 2
          completionMode: Indexed
          backoffLimit: 0
          template:
            spec:
              restartPolicy: Never
              hostNetwork: true
              dnsPolicy: ClusterFirstWithHostNet
              nodeSelector: {node.example.com/rdma: soft-roce}
              tolerations:
                - {key: nvidia.com/gpu, operator: Exists, effect: NoSchedule}
              containers:
                - name: nccl
                  image: nvcr.io/nvidia/pytorch:<tag>-py3   # rxe 드라이버 포함 여부는 아래 확인 명령으로
                  command: ["bash", "-c"]
                  args:
                    - |
                      ls /etc/libibverbs.d/ | grep -q rxe || { echo "rxe provider 없음"; exit 1; }
                      cat > /tmp/ar.py <<'EOF'
                      import os, time, torch, torch.distributed as dist
                      dist.init_process_group("nccl")
                      torch.cuda.set_device(int(os.environ["LOCAL_RANK"]))
                      x = torch.ones(64 * 1024 * 1024 // 4, device="cuda")   # 64 MiB
                      for _ in range(5): dist.all_reduce(x)
                      torch.cuda.synchronize(); t = time.time()
                      for _ in range(20): dist.all_reduce(x)
                      torch.cuda.synchronize()
                      if dist.get_rank() == 0:
                          print(f"all_reduce 64MiB avg {(time.time() - t) / 20 * 1000:.1f} ms")
                      dist.destroy_process_group()
                      EOF
                      torchrun --nnodes=2 --nproc_per_node=1 \
                        --node_rank=${JOB_COMPLETION_INDEX} \
                        --master_addr=nccl-rxe-worker-0-0.nccl-rxe --master_port=29500 \
                        /tmp/ar.py
                  env:
                    - {name: NCCL_NET, value: "IB"}
                    - {name: NCCL_IB_HCA, value: "rxe0"}
                    - {name: NCCL_IB_GID_INDEX, value: "1"}
                    - {name: NCCL_SOCKET_IFNAME, value: "ens5"}
                    - {name: NCCL_NET_GDR_LEVEL, value: "LOC"}
                    - {name: NCCL_DEBUG, value: "INFO"}
                    - {name: NCCL_DEBUG_SUBSYS, value: "INIT,NET"}
                  securityContext:
                    privileged: true
                    capabilities: {add: ["IPC_LOCK"]}
                  resources:
                    limits: {nvidia.com/gpu: 1}
                  volumeMounts:
                    - {name: dshm, mountPath: /dev/shm}
              volumes:
                - name: dshm
                  emptyDir: {medium: Memory, sizeLimit: 8Gi}
```

로그에서 확인할 것:

```bash
kubectl -n rdma-test logs -l jobset.sigs.k8s.io/jobset-name=nccl-rxe --prefix | grep -E 'NET/|Using|all_reduce'
#   NCCL INFO NET/IB : Using [0]rxe0:1/RoCE [RO]; OOB ens5:10.80.1.10<0>   ← 성공
#   NCCL INFO Channel 00/0 : 0[0] -> 1[0] [send] via NET/IB/0               ← 성공
#   NCCL INFO NET/Socket : Using ...  /  via NET/Socket                    ← 실패 (소켓 폴백)
#   NCCL INFO NET/OFI ...                                                   ← 실패 (EFA 플러그인 선택)
```

시간 수치는 Soft-RoCE에서 의미가 없습니다. **`via NET/IB`가 찍혔는가**만 판정 기준으로 씁니다.

---

## 6. 검증 순서와 판정 기준

```mermaid
flowchart LR
    s1["① 노드: rdma link<br/>rxe0 ACTIVE"] --> s2["② 노드 ↔ 노드<br/>rping (rdma_cm)"]
    s2 --> s3["③ ibv_rc_pingpong<br/>RC QP"]
    s3 --> s4["④ ib_write_bw / ib_send_lat<br/>RDMA Write"]
    s4 --> s5["⑤ Pod ↔ Pod perftest<br/>(방식 A)"]
    s5 --> s6["⑥ NCCL all-reduce<br/>via NET/IB"]
    s6 --> s7["⑦ (선택) 방식 B<br/>shared device plugin"]
```

| # | 위치 | 명령 (서버 → 클라이언트) | 통과 기준 |
|---|---|---|---|
| ① | 각 노드 | `rdma link show`, `ibv_devinfo -d rxe0` | `state ACTIVE`, `link_layer: Ethernet` |
| ② | 노드 2대 | `rping -s -a <A-ip> -v -C 5` → `rping -c -a <A-ip> -v -C 5` | ping 데이터 5회 출력 |
| ③ | 노드 2대 | `ibv_rc_pingpong -d rxe0 -g 1` → `ibv_rc_pingpong -d rxe0 -g 1 <A-ip>` | `bytes in ... seconds` 출력 |
| ④ | 노드 2대 | `ib_write_bw -d rxe0 -x 1 -F --report_gbits` → 같은 명령 뒤에 `<A-ip>` | 대역폭 표 출력 (수치는 참고만) |
| ④ | 노드 2대 | `ib_send_lat -d rxe0 -x 1 -F` → 같은 명령 뒤에 `<A-ip>` | 지연 표 출력 |
| ⑤ | Pod 2개 | `kubectl -n rdma-test exec rdma-server -- ib_write_bw -d rxe0 -x 1 -F` → `kubectl -n rdma-test exec rdma-client -- ib_write_bw -d rxe0 -x 1 -F <server-node-ip>` | ④와 같은 결과 |
| ⑥ | JobSet | [5.4](#54-nccl-테스트-jobset-2노드-x-gpu-1장) | 로그에 `via NET/IB` |
| ⑦ | Pod | 방식 B Pod에서 ⑤ 반복 | `rdma/rxe` 할당 + perftest 성공 |

`-g`(ibv_rc_pingpong)와 `-x`(perftest)는 GID 인덱스입니다. [4.4](#44-gid-인덱스-확인)의 값을 씁니다.

> [기존 문서 수정 제안 #9] `docs/90-verification-plan.md` 단계 0의 0-4는 "NCCL all-reduce (2노드 x 8GPU) → IB/RoCE 전송, 기대 대역폭" 하나뿐입니다. VPC 테스트 환경에서는 대역폭 기준을 쓸 수 없으므로, 위 ①~⑥을 "0-4a Soft-RoCE 기능 검증(VPC): 판정 기준 `via NET/IB`"로 따로 두고, 기존 0-4는 "온프렘 실하드웨어: 기대 대역폭"으로 범위를 좁히는 것을 권장합니다.

---

## 7. 트러블슈팅

| 증상 | 확인 | 원인 · 조치 |
|---|---|---|
| `modprobe: FATAL: Module rdma_rxe not found` | `uname -r`, `modinfo rdma_rxe` | `linux-modules-extra-$(uname -r)` 설치. RHEL/AL2023은 커널에 모듈이 있는지 확인 |
| `ibv_devices`에 rxe0이 없음 | `rdma link show` | 재부팅 후 사라짐 → [4.3](#43-재부팅-후에도-유지) systemd 유닛 |
| `ibv_devinfo`가 `No IB devices found` (컨테이너 안) | `ls /dev/infiniband`, `ls /etc/libibverbs.d/` | privileged/device plugin 누락, 또는 이미지에 `ibverbs-providers`(rxe) 없음 |
| `ibv_rc_pingpong` 멈춤, 타임아웃 | `sudo tcpdump -ni ens5 udp port 4791` | 보안 그룹 UDP 4791 누락, 또는 GID 인덱스 불일치(IPv6 GID 선택) |
| perftest가 연결 전 멈춤 | `ss -tlnp \| grep 18515` | 보안 그룹 TCP 18515(perftest 제어 채널) 누락 |
| `ibv_reg_mr` / `Cannot allocate memory` | 컨테이너에서 `ulimit -l` | [4.6](#46-containerd-memlock) containerd `LimitMEMLOCK=infinity`, `IPC_LOCK` |
| NCCL 로그에 `NET/OFI` | 이미지의 `libnccl-net.so` | `NCCL_NET=IB` 지정 |
| NCCL 로그에 `NET/Socket` | `NCCL_DEBUG=INFO` 전체 로그 | `NCCL_IB_HCA` 오타, `/dev/infiniband` 접근 불가, rxe provider 없음 |
| NCCL bootstrap timeout | `NCCL_SOCKET_IFNAME`, 보안 그룹 TCP | 인터페이스 이름 불일치(방식 A `ens5` / 방식 B `eth0`), TCP 포트 차단 |
| 대역폭이 들쭉날쭉, 재전송 많음 | `ethtool -S ens5 \| grep allowance_exceeded`, `rdma statistic show link rxe0` | ENA pps/대역폭 허용치 초과로 드롭 → go-back-N 재전송. 인스턴스 크기 상향. 성능 측정 목적이 아니므로 기능 검증엔 영향 없음 |
| `active_mtu`가 1024 이하 | `ip link show ens5` | 인터페이스 MTU 확인 (VPC 내부 9001) |
| NetworkPolicy로 RDMA를 막으려 했는데 통신됨 | – | 정상. rxe 트래픽은 호스트 커널 UDP로 나가 Cilium 정책 밖. 제어는 보안 그룹으로 |

---

## 8. 기존 문서와의 충돌 및 수정 제안

이 문서를 쓰면서 확인한 기존 파일과의 차이입니다. 기존 파일은 수정하지 않았습니다. 반영 여부는 검토 후 결정해 주세요.

| # | 대상 파일 · 위치 | 현재 내용 | 문제 | 수정 제안 |
|---|---|---|---|---|
| 1 | `manual/rdma-fabric/readme.md` 1.4 보안 그룹 | "Soft-RoCE: 노드 간 UDP 4791 허용" | NCCL · torchrun · perftest는 TCP 부트스트랩이 먼저 필요. 4791만 열면 초기화가 멈춤 | "UDP 4791(RoCEv2) + 노드 간 TCP(NCCL 부트스트랩, torchrun 29500, perftest 18515). 테스트 환경은 자기 참조 전체 허용 규칙 하나로 대체 가능"으로 변경 |
| 2 | `manual/rdma-fabric/readme.md` 1.7 설치 명령 | `sudo apt install rdma-core ibverbs-utils perftest` | rxe 사용자 공간 드라이버(`ibverbs-providers`), `rdmacm-utils`, 커널 extra 모듈 누락. `rdma link add`는 재부팅 시 사라짐 | 패키지 추가, `modprobe` 실패 시 `linux-modules-extra-$(uname -r)` 안내, 영구화(systemd) 언급 또는 이 문서 [4.1](#41-패키지와-커널-모듈)~[4.3](#43-재부팅-후에도-유지) 링크 |
| 3 | `manual/rdma-fabric/readme.md` 1.7, 2.5 | "memlock unlimited와 `IPC_LOCK` 필요" | Pod spec으로는 memlock을 설정할 수 없음 | "노드 containerd에 `LimitMEMLOCK=infinity` + Pod에 `IPC_LOCK`"으로 구체화 |
| 4 | `manifests/nodeadm/gpu-*.yaml`, `scripts/label-onprem-node.sh` | RDMA 종류 라벨 없음 | 테스트(soft-roce)와 온프렘(roce/ib)의 NCCL 설정을 노드 단위로 구분할 수 없음 | `--node-labels`에 `node.example.com/rdma=<soft-roce\|roce\|ib>` 추가, 스크립트에 해당 인자 추가 |
| 5 | `manifests/training/pytorch-jobset.yaml` 46~48행 주석 | "hostNetwork를 켜고 `NCCL_SOCKET_IFNAME`/`NCCL_IB_HCA` 지정" | hostNetwork만으로는 `/dev/infiniband` 접근 불가, memlock · `IPC_LOCK` 누락 | 주석에 "장치 노출(RDMA device plugin 리소스 또는 privileged), `IPC_LOCK`, 노드 memlock"을 추가. `NCCL_IB_GID_INDEX`(RoCE) 주석도 추가 |
| 6 | `manual/rdma-fabric/readme.md` 1.7 검증 표 | "Multus, RDMA shared device plugin 등 K8s 연동: 대체로 가능" | VPC는 미할당 MAC/IP를 버려 Multus 2차 네트워크가 사실상 불가. shared device plugin의 rxe 탐지는 미확인 | "hostNetwork: 가능 / shared device plugin: 검증 필요 / Multus 2차 네트워크 · SR-IOV: 불가"로 분리 |
| 7 | `manual/rdma-fabric/readme.md` 1.6과 1.7 | 1.6: 이미지에 `aws-ofi-nccl` 포함. 1.7: `NCCL_IB_HCA`, `NCCL_IB_GID_INDEX`만 지정 | 같은 이미지에서 NCCL이 OFI(EFA) 플러그인을 먼저 골라 Soft-RoCE 경로를 타지 않음 | 1.7에 `NCCL_NET=IB` 추가, `NCCL_IB_GID_INDEX` 값 확인 방법(`ibv_devinfo -v`) 추가, 판정 기준 `via NET/IB` 명시 |
| 8 | `manifests/kubeflow-trainer/cluster-training-runtime.yaml` 44~47행 주석 | `NCCL_IB_HCA: mlx5` 예시만 있음 | 테스트 환경 값이 없음 | 테스트용 런타임(`torch-softroce`) 분리 또는 주석에 `rxe0` / `NCCL_NET=IB` / `NCCL_IB_GID_INDEX` 예시 추가 |
| 9 | `docs/90-verification-plan.md` 단계 0, 0-4 | "NCCL all-reduce (2노드 x 8GPU) → IB/RoCE 전송, 기대 대역폭" | VPC Soft-RoCE에서는 대역폭 기준을 쓸 수 없음 | "0-4a Soft-RoCE 기능 검증(VPC), 판정: `via NET/IB`"를 추가하고 0-4는 온프렘 실하드웨어로 한정 |
| 10 | `docs/90-verification-plan.md` 1장 placeholder 표 | `NCCL_SOCKET_IFNAME`, `NCCL_IB_HCA` | 테스트 환경 값과 `NCCL_NET`, `NCCL_IB_GID_INDEX`가 빠짐 | 행 추가: "VPC 테스트: `ens5` / `rxe0` / `NCCL_NET=IB` / GID 인덱스(노드에서 확인)" |
| 11 | `docs/00-prerequisites.md` 체크리스트 "고속 네트워크" 행 | "NVIDIA Network Operator로 RDMA · GPUDirect · SR-IOV, 필요 시 Multus" | VPC 테스트 환경에는 해당하지 않음 (ConnectX 없음) | 비고 추가: "VPC 테스트 환경은 Soft-RoCE + hostNetwork로 기능만 검증 ([manual/rdma-fabric/soft-roce-on-vpc.md](soft-roce-on-vpc.md))" |
| 12 | `README.md` 3.2 Scale-out, `manual/rdma-fabric/readme.md` Part 3 | 이 문서로의 링크 없음 | 문서를 찾기 어려움 | README 3.2와 readme.md Part 3의 4~5번에 이 문서 링크 추가 |
| 13 | `docs/15-slurm-slinky.md` 검증 필요, `manual/slinky/README.md` 트러블슈팅 | "slurmd Pod 간 IB/RoCE, hostNetwork 필요 여부" | Soft-RoCE로 같은 질문을 VPC에서 먼저 확인할 수 있음 | "VPC 사전 검증: slurmd NodeSet에 hostNetwork + `/dev/infiniband` + `IPC_LOCK` 적용 후 `srun` NCCL에서 `via NET/IB` 확인" 항목 추가 |

---

## 9. 정리 (테스트 종료 후)

```bash
kubectl delete ns rdma-test

# 각 노드
sudo systemctl disable --now soft-roce.service
sudo rm /etc/systemd/system/soft-roce.service /etc/modules-load.d/rdma_rxe.conf
sudo systemctl daemon-reload
sudo modprobe -r rdma_rxe

kubectl label node <node> node.example.com/rdma-
```

보안 그룹 규칙은 EFA 테스트에 계속 쓸 수 있으므로 필요할 때 따로 제거합니다(`aws ec2 revoke-security-group-ingress`).
