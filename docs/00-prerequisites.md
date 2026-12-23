# 00. 전제 조건

이 레포는 **EKS 하이브리드 노드 설치가 끝난 상태**를 전제로 한다. 아래는 훈련 · 인퍼런스 · 에이전트 워크로드를 올리기 전에 갖춰져 있어야 하는 것들이다.

## 체크리스트

| 항목 | 필요 상태 | 확인 |
|---|---|---|
| 하이브리드 노드 등록 | 온프렘 노드가 노드 그룹별 NodeConfig(`manifests/nodeadm/`)로 등록됨 | `kubectl get nodes -L eks.amazonaws.com/compute-type,node.example.com/pool` |
| 네트워크 | Direct Connect 또는 Site-to-Site VPN. `remoteNodeNetworks`, `remotePodNetworks` CIDR 지정 | `aws eks describe-cluster --query cluster.remoteNetworkConfig` |
| CNI | Cilium 또는 Calico (VPC CNI는 하이브리드 노드 미지원). 온프렘 노드 간 Pod 통신 가능 | 온프렘 Pod 간 ping / NCCL 테스트 |
| 방화벽 | 노드 → EKS API 443, 컨트롤 플레인 → kubelet 10250 | `kubectl logs` / `kubectl exec`가 온프렘 Pod에서 동작 |
| 컨트롤러 배치 | 웹훅을 가진 컨트롤러는 **클라우드 노드**에 (`eks.amazonaws.com/compute-type NotIn [hybrid]`) | 아래 "웹훅과 Pod 라우팅" |
| GPU 스택 | NVIDIA GPU Operator (드라이버 사전 설치 시 `driver.enabled=false`), DCGM exporter | `kubectl get nodes -o custom-columns=N:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu` |
| 고속 네트워크 (멀티 노드 학습/서빙) | IB/RoCE. NVIDIA Network Operator로 RDMA · GPUDirect · SR-IOV, 필요 시 Multus. Cilium과 공존 검증 | NCCL all-reduce 테스트에서 IB 전송 확인 |
| 샌드박스 런타임 (에이전트 · RL) | `cpu-batch` 노드에 gVisor(runsc) / Kata 설치 | `kubectl get runtimeclass` |
| 공유 스토리지 | 온프렘 NFS/Lustre 등 (체크포인트, 데이터셋, 모델 가중치) | StorageClass, PVC 생성 |

## 하이브리드 노드에서 자주 막히는 부분

1. **웹훅과 Pod 라우팅**
   - 컨트롤 플레인이 온프렘 Pod IP에 도달할 수 없으면, 온프렘에서 실행되는 웹훅 호출이 timeout 나서 리소스 생성 자체가 실패한다
   - 해결: 웹훅 컨트롤러(Kueue, Volcano, JobSet, Trainer, KubeRay, LWS, prometheus-operator, cert-manager 등)를 클라우드 노드에 배치하거나, remote pod CIDR을 BGP/정적 라우팅으로 VPC에 광고
2. **애드온 배치**: 하이브리드 노드에는 `eks.amazonaws.com/compute-type=hybrid` 라벨이 붙는다. CoreDNS와 컨트롤러 위치를 nodeAffinity로 지정
3. **오토스케일 없음**: Karpenter/Cluster Autoscaler는 하이브리드 노드에 쓸 수 없다. 온프렘은 고정 용량으로 계획하고 Kueue 쿼터와 일치시킨다 (클라우드 노드 그룹은 Karpenter 사용 가능)
4. **MTU**: VPN/터널 경유 시 MTU 불일치로 대용량 트래픽이 끊기는 경우가 많다
5. **업그레이드**: 노드 그룹 라벨로 대상을 골라 drain → `nodeadm upgrade`. 컨트롤 플레인과의 버전 skew 정책 준수

## GPU 장애 대응

- EKS Node Monitoring Agent가 XID, NVLink 등 GPU 상태를 감지하지만, 하이브리드 노드는 노드 자동 교체가 없다
- **NVSentinel** 등으로 감지 → cordon → drain → 복구 흐름을 자동화하고, 학습 잡은 체크포인트에서 재개
- 알림은 [모니터링 구성](../manifests/monitoring/alerts.yaml)의 `GPUXidError` 등을 참고

## 비용

- 하이브리드 노드는 vCPU-시간 단위로 과금된다
