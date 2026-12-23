# eks-hybrid-gpu

EKS 하이브리드 노드(EKS Hybrid Nodes)로 온프렘 GPU 노드를 관리할 때의 구성 요소와 고려사항 정리.

## 1. 기본 구성

| 항목 | 내용 |
|---|---|
| **노드 등록** | `nodeadm init`으로 노드를 클러스터에 붙임. 자격 증명은 **SSM 하이브리드 활성화** 또는 **IAM Roles Anywhere** 중 선택 |
| **지원 OS** | Ubuntu, RHEL, AL2023, Bottlerocket(vSphere·베어메탈). OS 이미지와 드라이버는 직접 관리 |
| **네트워크** | Direct Connect 또는 Site-to-Site VPN 필요. 클러스터 생성 시 `remoteNodeNetworks`, `remotePodNetworks` CIDR 지정 |
| **CNI** | VPC CNI 미지원 → **Cilium 또는 Calico** 사용 (보통 Cilium BGP 모드) |
| **방화벽** | 노드 → EKS API 443, 컨트롤 플레인 → kubelet 10250, 웹훅 포트 등 양방향 개방 필요 |

## 2. GPU 스택

- **NVIDIA GPU Operator**가 표준
  - 호스트에 드라이버를 미리 설치했다면 `driver.enabled=false`. Operator가 드라이버까지 관리할지는 운영 정책에 따라 결정
  - Container Toolkit, Device Plugin, GFD, DCGM Exporter, MIG Manager가 함께 설치됨
- **Bottlerocket NVIDIA 변형**을 쓰면 드라이버와 toolkit이 이미지에 포함되어 있어 Operator는 일부 기능만 활성화
- 멀티노드 학습 시 **NVIDIA Network Operator**로 RDMA, GPUDirect, SR-IOV를 구성하고 Multus 연동. Cilium과의 공존 설정 검증 필수

## 3. 자주 막히는 부분

1. **웹훅과 Pod 라우팅**
   - 하이브리드 노드에서 실행되는 웹훅(GPU Operator, Kueue, cert-manager 등)이 동작하려면 컨트롤 플레인이 해당 Pod IP에 도달할 수 있어야 함
   - 해결 방법 (둘 중 하나)
     - remote pod CIDR을 BGP 또는 정적 라우팅으로 VPC에 광고
     - 웹훅 컨트롤러를 클라우드 노드에 배치
2. **애드온 배치**
   - 하이브리드 노드에는 `eks.amazonaws.com/compute-type=hybrid` 라벨이 붙음
   - 이 라벨 기준으로 CoreDNS와 각종 컨트롤러의 위치를 nodeAffinity로 지정
3. **오토스케일링 없음**
   - Karpenter와 Cluster Autoscaler는 하이브리드 노드에 사용 불가 → 고정 용량으로 계획
4. **MTU 불일치**
   - VPN이나 터널 경유 시 MTU 불일치로 대용량 트래픽이 끊기는 경우가 많음
5. **업그레이드**
   - `nodeadm upgrade` 실행 전 drain 먼저 수행
   - 컨트롤 플레인과의 버전 skew 정책 준수

## 4. 운영과 장애 대응

- **모니터링:** DCGM Exporter → Prometheus/AMP → Grafana. CloudWatch Observability 애드온 병행 가능
- **GPU 장애 감지:** EKS Node Monitoring Agent가 Xid 에러, NVLink 등 GPU 상태를 감지. 단, 하이브리드 노드는 노드 교체 같은 자동 복구가 안 되므로 복구는 직접 구성해야 함
  - **NVSentinel** 등으로 장애 감지 → cordon → drain → 복구 흐름을 자동화하는 패턴이 일반적
- **배치 스케줄링:** **Kueue**로 쿼터와 큐 관리, **JobSet**으로 분산 학습 잡 관리. 온프렘 GPU를 ClusterQueue/ResourceFlavor로 나누면 클라우드 GPU와 섞어 쓰는 bursting 구성도 가능
- **비용:** 하이브리드 노드는 vCPU-시간 단위 과금
