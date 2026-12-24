# EKS 하이브리드 노드 + GPU 고속 네트워킹 정리

## Part 1. 테스트 환경 구성

### 1.1 목표
- AWS에 하이브리드 노드용 VPC를 따로 만들고, EC2 인스턴스를 띄워 nodeadm으로 EKS 클러스터에 조인합니다.
- 최종 목적은 **온프레미스 GPU 클러스터(RoCE/IB)를 미리 검증**하는 것입니다.
- AWS는 EC2를 하이브리드 노드로 쓰는 구성을 테스트와 검증 용도로만 봅니다. 프로덕션 지원 대상이 아닙니다.

### 1.2 네트워크 설계

| 항목 | 내용 |
|---|---|
| CIDR | EKS VPC, 하이브리드 VPC(노드), 파드 CIDR은 서로 겹치면 안 되고 모두 RFC1918 대역이어야 함. 서비스 CIDR과도 겹치면 안 됨 |
| 예시 | EKS VPC `10.0.0.0/16`, 하이브리드 VPC `10.80.0.0/16`, 파드 `10.85.0.0/16` |
| 클러스터 설정 | 클러스터를 만들 때 `remoteNetworkConfig`에 노드 CIDR과 파드 CIDR을 지정 |
| VPC 간 연결 | TGW 또는 VPC Peering (실제 환경의 VPN/DX를 대신함) |
| 라우팅 | EKS VPC: 노드·파드 CIDR → TGW/Peering<br>하이브리드 VPC: EKS VPC CIDR → TGW/Peering |
| 아웃바운드 | nodeadm 설치 파일과 ECR 이미지를 받기 위해 NAT Gateway 필요 |

### 1.3 파드 CIDR 라우팅
VPC 라우터는 BGP를 받지 않으므로 Cilium BGP로 파드 CIDR을 광고할 수 없습니다. 둘 중 하나를 고릅니다.
- **A. 정적 라우트**: EC2의 Source/Dest Check를 끄고, 노드별 파드 CIDR을 해당 인스턴스 ENI로 보내는 라우트를 추가합니다. 컨트롤 플레인이 파드에 직접 접근할 수 있어 웹훅이 정상 동작합니다.
- **B. 오버레이**: Cilium VXLAN과 마스커레이드를 씁니다. 구성은 간단하지만 웹훅은 클라우드 노드에서 실행해야 합니다.

### 1.4 보안 그룹
- **클러스터 보안 그룹**: 노드·파드 CIDR에서 오는 443 인바운드 허용
- **하이브리드 노드 보안 그룹**: EKS VPC에서 오는 10250(kubelet) 허용, VXLAN을 쓰면 8472/UDP 허용
- **Soft-RoCE**: 노드 간 UDP 4791 허용
- **EFA**: 자기 자신을 참조해서 모든 트래픽의 인바운드와 아웃바운드 허용

### 1.5 자격 증명과 조인
- 인증 방식은 SSM 하이브리드 활성화나 IAM Roles Anywhere 중에서 고릅니다.
- **EC2에는 인스턴스 프로파일을 붙이지 않습니다.** 붙어 있으면 SSM Agent가 EC2 관리형 인스턴스(`i-xxx`)로 먼저 등록되어, 하이브리드 활성화 등록(`mi-xxx`)과 충돌합니다.
- Hybrid Nodes IAM Role을 만들고, Access Entry를 `HYBRID_LINUX` 타입으로 등록합니다.
- CNI로 Cilium이나 Calico를 설치합니다(VPC CNI는 지원되지 않음). CNI를 설치하기 전까지 노드가 `NotReady`인 것은 정상입니다.

```bash
nodeadm install <k8s-version> --credential-provider ssm
nodeadm init -c file://nodeConfig.yaml
```

### 1.6 GPU와 EFA 구성
- **인스턴스와 배치**: p4d, p5, p5e, p5en, p6, g6e 같은 EFA 지원 타입을 씁니다. 같은 AZ의 같은 서브넷에 두고 Cluster Placement Group을 적용합니다.
- **용량**: p5급은 Capacity Blocks나 ODCR로 미리 확보해야 합니다.
- **ENI**: 기본 ENI 하나만 IP 통신에 쓰고, 나머지는 `efa-only` 타입으로 붙입니다.
- **직접 설치할 것**: NVIDIA 드라이버, Fabric Manager, nvidia-container-toolkit, EFA 설치 프로그램, NVIDIA device plugin, `aws-efa-k8s-device-plugin`
- **이미지**: 컨테이너 이미지에 NCCL과 `aws-ofi-nccl`이 들어 있어야 합니다.
- **하이브리드 노드 설정**:
  - kubelet `--node-ip`를 명시합니다.
  - Cilium `devices`를 기본 ENI로 한정합니다.
  - MTU를 확인합니다(VPC 9001, TGW 8500, VXLAN 오버헤드).

### 1.7 RoCE 재현: Soft-RoCE (rdma_rxe)
- **EFA 위에 RoCE나 IB를 올릴 수는 없습니다.** EFA는 SRD와 UD QP만 지원하고 RC QP를 지원하지 않습니다.
- Soft-RoCE는 **ENA 위에서** 동작하는 소프트웨어 RoCEv2입니다. EFA와 한 인스턴스에서 함께 쓸 수 있습니다.

```bash
sudo apt install rdma-core ibverbs-utils perftest
sudo modprobe rdma_rxe
sudo rdma link add rxe0 type rxe netdev ens5
ibv_devices
ib_write_bw -d rxe0 ...
```

- NCCL에서는 `NCCL_IB_HCA=rxe0`을 지정하고 `NCCL_IB_GID_INDEX`를 설정합니다.
- 파드에는 memlock unlimited와 `IPC_LOCK` capability가 필요합니다.

| 검증 항목 | Soft-RoCE로 가능한가 |
|---|---|
| verbs, NCCL IB transport 기능 동작 | 가능 |
| Multus, RDMA shared device plugin 등 K8s 연동 | 대체로 가능 |
| 성능(대역폭, 지연) | 불가 |
| GPUDirect RDMA | 불가 |
| Network Operator, SR-IOV, ConnectX 전용 기능 | 불가 |
| PFC, ECN, SHARP, Subnet Manager | 불가 |

**검증 범위 분리**
- **EC2 환경**: 조인, 라우팅, CNI, GPU 스케줄링, RDMA 기능
- **실제 하드웨어**: 성능, GPUDirect RDMA, 스위치 혼잡 제어 설정

---

## Part 2. 네트워크 배경 지식

### 2.1 RDMA란

```
TCP/IP: 앱 → (복사) → 커널 → CPU 처리 → NIC → 망 → NIC → 커널 → (복사) → 앱
RDMA:   앱 메모리 → NIC → 망 → NIC → 상대 앱 메모리
```

- **커널 우회(OS-bypass)**: 앱이 커널을 거치지 않고 NIC에 직접 명령합니다.
- **제로 카피**: 중간 버퍼로 복사하지 않습니다.
- **CPU 오프로드**: 전송, 재전송, 순서 보장을 NIC 하드웨어가 처리합니다.

### 2.2 기술 비교

| | TCP/IP | InfiniBand | RoCEv2 | iWARP | EFA/SRD |
|---|---|---|---|---|---|
| 물리 망 | 이더넷 등 | IB 전용 | 이더넷 | 이더넷 | AWS 이더넷 망 |
| 전송 계층 | TCP | IB 전송 | IB 전송 + **UDP 4791** | **TCP**(NIC 오프로드) | SRD(Nitro 카드) |
| 손실 처리 | TCP 재전송 | 크레딧 기반으로 손실 없음 | PFC/ECN + go-back-N | TCP 재전송 | 하드웨어 빠른 재전송 |
| 순서 보장 | 보장 | 보장 | 보장 | 보장 | 보장 안 함 |
| API | 소켓 | verbs | verbs | verbs(`rdma_cm` 필수) | libfabric |
| 비유 | 우체국 창구 | 전용 고속도로 | IB 트럭이 일반 도로를 달림 | 일반 도로 + 등기우편 | 여러 길로 동시 발송 |

- **RoCEv1**은 이더넷 L2 위에서 동작하고(EtherType 0x8915) 라우팅되지 않습니다. **RoCEv2**는 UDP 위에서 동작하고 라우팅됩니다.
- **iWARP**는 RoCE를 TCP로 구현한 것이 아니라 별개의 프로토콜입니다. 소프트웨어 구현은 `siw`입니다.
- RoCE가 UDP인데도 신뢰성이 있는 이유는 UDP 안에 들어 있는 IB 전송 헤더(BTH)가 순서 보장, ACK, 재전송을 처리하기 때문입니다.

### 2.3 IB와 RoCE가 EFA보다 지연이 낮은 이유
**대역폭은 비슷합니다.** p5의 EFA는 100G × 32 = 3200Gbps이고, IB NDR은 400G × 8 = 3200Gbps입니다. 차이는 **지연**에서 납니다. 대략 IB는 1~2µs, EFA는 십수 µs 수준으로 알려져 있습니다.

1. **망 규모**: IB/RoCE는 전용 망이라 홉이 적고 cut-through 스위치를 씁니다. EFA는 대규모 공용 망을 씁니다.
2. **가상화와 보안**: EFA 패킷은 Nitro 카드에서 VPC 캡슐화, 보안 그룹 검사, 암호화를 거칩니다.
3. **설계 목표**: RC는 최소 지연을 목표로 합니다. SRD는 대규모에서의 안정성을 목표로 하고, 순서 정렬을 호스트에 맡깁니다.
4. **무손실과 손실 허용**: IB는 패킷을 버리지 않습니다. EFA는 재전송으로 손실을 메웁니다.
5. **SHARP**: IB 스위치는 all-reduce 연산 일부를 직접 처리합니다.

**EFA의 장점**: 멀티패스 덕분에 혼잡하거나 장애가 생겨도 꼬리 지연이 안정적이고, PFC 관련 문제가 없습니다. 큰 메시지 위주의 학습에서는 차이가 작고, 작은 메시지가 많은 워크로드(MoE all-to-all, HPC)에서는 차이가 큽니다.

### 2.4 QP 타입
**QP(Queue Pair)**는 RDMA 통신 통로로, 보내기 큐와 받기 큐 한 쌍입니다.

| 타입 | 의미 | 특징 |
|---|---|---|
| **RC** | Reliable Connected | 1:1 연결, 전달과 순서 보장, RDMA Write/Read/Atomic 지원. 대부분의 앱이 사용. 상대마다 QP가 필요해 규모가 커지면 부담 |
| UC | Unreliable Connected | 거의 안 씀 |
| **UD** | Unreliable Datagram | QP 하나로 누구와도 통신. 보장 없음, MTU 이하, RDMA Write/Read 불가 |
| XRC, DC | IB/RoCE의 확장 방식 | QP 수를 줄여 규모 문제를 해결 |
| **SRD** | EFA | QP 하나로 여러 상대와 통신하고 전달은 보장, 순서는 보장 안 함 |

EFA에서 RoCE/IB 앱이 돌지 않는 이유는 대부분의 앱이 **RC를 전제로 만들어졌기 때문**입니다.

### 2.5 메모리 등록 (MR)
- **필요한 이유**: NIC는 물리 주소로 DMA를 합니다. OS가 페이지를 스왑하거나 옮기면 데이터가 잘못된 곳에 쓰입니다.
- **`ibv_reg_mr`이 하는 일**: 페이지 고정, NIC에 주소 변환표 전달, 접근 권한 설정, `lkey`와 `rkey` 발급
- **rkey**: 상대가 내 메모리에 접근할 때 쓰는 열쇠입니다. 상대에게 주소와 rkey를 함께 전달합니다.
- **실무 주의점**:
  - 등록은 비싸므로 미리 등록하고 재사용합니다.
  - 컨테이너에서는 **memlock unlimited와 `IPC_LOCK`**이 필요합니다. 가장 흔한 장애 원인입니다.

### 2.6 PFC, ECN, DCQCN
이더넷은 버퍼가 차면 패킷을 버리고, RoCE는 손실에 약합니다. 그래서 두 장치로 무손실 이더넷을 만듭니다.

| | 동작 | 비유 | 역할 |
|---|---|---|---|
| **ECN + DCQCN** | 스위치가 ECN 비트에 표시 → 받는 쪽이 CNP 전송 → 보낸 쪽 NIC가 속도를 줄임 | 내비게이션 정체 예고 | 주 수단 |
| **PFC** (802.1Qbb) | 버퍼가 차면 앞 장비에 PAUSE 프레임을 보내 해당 우선순위만 멈춤 | 교통경찰이 진입로를 막음 | 최후 수단 |

- **PFC 부작용**: head-of-line blocking, 혼잡 전파, PFC storm, 데드락
- **최근 흐름**: PFC 의존을 줄이는 방향입니다(Spectrum-X adaptive routing, Ultra Ethernet, SRD).
- VPC에서는 이 부분을 재현할 수 없습니다.

### 2.7 GPUDirect RDMA

```
없을 때: GPU → (복사) → 호스트 메모리 → NIC → 망 → NIC → 호스트 메모리 → (복사) → GPU
있을 때: GPU → NIC → 망 → NIC → GPU   (PCIe peer-to-peer)
```

- **MR과의 관계**: GPU 메모리를 MR로 등록하려면 `nvidia-peermem` 모듈이나 DMA-BUF가 필요합니다.
- **NIC 지원**: ConnectX 계열, EFA(p4d, p5)
- **PCIe 토폴로지**: `nvidia-smi topo -m`으로 확인합니다. `PIX`/`PXB`는 좋고, `SYS`는 CPU 소켓을 넘어가므로 느립니다.
- **K8s**: GPU와 NIC가 같은 PCIe 스위치에 있도록 Topology Manager를 설정합니다.
- **헷갈리기 쉬운 용어**: NVLink는 서버 안 GPU끼리 연결합니다. GPUDirect Storage는 스토리지와 GPU를 직접 연결합니다.
- Soft-RoCE에서는 GPUDirect RDMA를 쓸 수 없습니다.

### 2.8 Go-back-N과 Selective Repeat
3번 패킷이 손실된 경우:

```
Go-back-N:        받은 쪽이 4~10번을 버림 → 3~10번 재전송 (8개)
Selective Repeat: 받은 쪽이 4~10번을 보관 → 3번만 재전송 (1개)
```

- **RoCE가 go-back-N을 쓰는 이유**: NIC 하드웨어가 단순해지고, 원래 IB는 손실이 없는 망이기 때문입니다.
- **고속망에서 피해가 커지는 이유**:
  - 400Gbps, RTT 10µs면 전송 중인 데이터가 약 500KB(4KB 패킷 약 125개)입니다. 패킷 하나를 잃으면 이만큼 다시 보낼 수 있습니다.
  - 마지막 패킷이 손실되면 ms 단위 타임아웃까지 기다립니다.
  - 손실률이 0.1% 수준만 되어도 처리량이 크게 떨어집니다.

| 방식 | 재전송 범위 | 사용 기술 |
|---|---|---|
| Go-back-N | 손실된 패킷과 그 이후 전부 | RoCE, IB의 RC |
| Selective Repeat | 손실된 패킷만 | TCP SACK, iWARP, EFA SRD |

ConnectX 신형 NIC 일부는 RoCE에서도 selective repeat를 지원합니다. 지원 여부는 세대와 펌웨어마다 다릅니다.

---

## Part 3. 다음 단계
1. VPC, TGW, 라우팅, 보안 그룹 구성 (Terraform 또는 CLI)
2. EKS 클러스터에 `remoteNetworkConfig` 설정, Hybrid Nodes Role과 Access Entry 등록
3. EC2(Ubuntu)에 nodeadm으로 조인, Cilium 설치
4. Soft-RoCE를 켜고 `ibv_rc_pingpong`, `ib_write_bw`로 RC 동작 확인
5. RDMA shared device plugin과 NCCL 테스트 파드로 K8s 연동 확인
