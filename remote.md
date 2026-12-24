## 로컬 PC (Mac)

| 항목 | 내용 |
|---|---|
| SSH 키 파일 | 예: `~/.ssh/bastion.pem`. 권한은 `chmod 600`으로 설정해야 합니다. |
| SSH 접속 설정 | `~/.ssh/config`에 별칭을 등록해 두면 편합니다. 아래 예시를 참고하세요. |
| 네트워크 접근 | 배스천의 퍼블릭 IP로 바로 접속하거나, 사내 VPN을 쓰거나, SSM을 거치는 방식 중 하나가 되어야 합니다. |
| (SSM 방식일 때) | 로컬에 AWS CLI, Session Manager 플러그인, 자격 증명이 있어야 합니다. |
| 작업 안내 문서 | `.kiro/steering/bastion.md` 같은 파일에 접속 방법, 작업 디렉터리, 리전, 규칙을 적어 둡니다. |
| 결과 저장 폴더 | 예: 워크스페이스 안의 `reports/` |

`~/.ssh/config` 예시:
```
Host bastion
  HostName <퍼블릭IP 또는 DNS>
  User ec2-user
  IdentityFile ~/.ssh/bastion.pem
  ServerAliveInterval 60
```
SSM 방식이면 `HostName`에 인스턴스 ID를 넣고 `ProxyCommand aws ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p`를 추가합니다.

`ssh bastion 'echo ok'`가 비밀번호나 MFA 입력 없이 통과하면 로컬 준비는 끝난 것입니다.

## 배스천 EC2

**접속 관련**
- 보안 그룹에서 내 IP의 22번 포트를 허용해야 합니다. SSM 방식이면 SSM Agent가 돌고 있고 인스턴스 역할에 `AmazonSSMManagedInstanceCore` 정책이 있으면 됩니다.

**AWS 권한 (인스턴스 IAM 역할)**
- eksctl로 클러스터를 만들려면 EKS, EC2, VPC, CloudFormation, IAM(역할 생성, PassRole), Auto Scaling 권한이 필요합니다. 테스트 계정이라면 넓은 권한을 주는 경우가 많고, 운영 계정이라면 범위를 좁히는 게 좋습니다.
- 기본 리전을 설정해 둡니다. `~/.aws/config`에 `region = ap-northeast-2`처럼 적거나 `AWS_REGION` 환경변수를 씁니다.
- `aws sts get-caller-identity`가 성공하면 됩니다.

**설치할 도구**
- `aws` CLI v2, `eksctl`, `kubectl`(EKS 버전과 맞춰서), `helm`, `git`, `jq`
- 필요하면 `vcctl`(Volcano CLI)도 설치합니다.

**시스템 환경**
- 인터넷 아웃바운드가 열려 있어야 합니다. Helm 차트, 컨테이너 이미지, 도구를 내려받을 때 필요합니다.
- 디스크 여유 공간은 10GB 이상이면 충분합니다.
- 장시간 작업용으로 `tmux`가 있으면 좋습니다.
- 접속 사용자가 비밀번호 없이 `sudo`를 쓸 수 있어야 합니다. ec2-user와 ubuntu 계정은 기본으로 그렇게 되어 있습니다.

**EKS 접근**
- 배스천 역할로 클러스터를 만들면 그 역할에 자동으로 관리자 권한이 생깁니다.
- 다른 사람이 만든 클러스터를 다룰 때는 EKS Access Entry에 배스천 역할을 추가해야 합니다.

## 주의할 점
- 키 파일 내용이나 액세스 키는 markdown 문서에 적지 말고, 파일 경로만 적어 두세요.
- 배스천에서는 액세스 키보다 인스턴스 역할을 쓰는 것이 안전합니다.
