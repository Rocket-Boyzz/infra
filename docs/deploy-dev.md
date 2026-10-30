# dev 환경 배포 (ROC-140)

아키텍처 다이어그램 §5 배포 구상을 dev 환경에 맞게 줄여 구성했다. backend와 AI 서버는 서로 다른 EC2에 배포한다.

```
브라우저 ─HTTPS─ CloudFront ─┬─ /*                        → S3 (프론트 정적 파일, 확장자 없는 경로는 index.html)
                             ├─ /product-images/*         → S3 (상품 이미지. backend가 올림)
                             └─ /api/*, /actuator/health → backend EC2:8080 ─┬─ http://ai.naeil-dev.internal:8000 → AI EC2 (외부 비공개)
                                                                             └─ RDS PostgreSQL (프라이빗 서브넷)
```

| 구성 | 내용 | 파일 |
|---|---|---|
| 네트워크 | VPC, 퍼블릭 서브넷 2(EC2), 프라이빗 서브넷 2(RDS). NAT 없음 | `terraform/dev/network.tf` |
| 서버 | backend EC2, AI EC2 각 1대(t3.small, Amazon Linux 2023, Docker). SSH 없이 SSM으로 접속·배포 | `terraform/dev/ec2.tf` |
| 서버 간 연결 | backend → `ai.naeil-dev.internal`(VPC 내부 DNS). AI 8000은 backend 보안 그룹에서만 받음 | `terraform/dev/ec2.tf`, `network.tf` |
| DB | RDS PostgreSQL 17(db.t4g.micro). backend 서버만 접속. Multi-AZ 없음 | `terraform/dev/rds.tf` |
| 프론트 | S3 + CloudFront(기본 도메인) | `terraform/dev/frontend.tf` |
| 상품 이미지 | S3(비공개). backend가 서버 IAM 역할로 올리고 지우며, 브라우저는 CloudFront `/product-images/*`로 받음 | `terraform/dev/images.tf` |
| 이미지·배포 파일 | ECR(`naeil-dev/backend`, `naeil-dev/ai`), 배포용 S3 | `terraform/dev/deploy.tf` |
| GitHub 권한 | OIDC 역할. 이 저장소 Environment `dev`에서만 받음 | `terraform/dev/github-oidc.tf` |
| 이미지 | backend·ai Dockerfile(앱 레포를 빌드 컨텍스트로 씀) | `docker/` |
| 서버 실행 | 서버별 compose, 서버에서 실행하는 배포 스크립트 | `deploy/dev/` |
| 환경변수 목록 | 서버별 키 목록(값 없음). AI 서버에는 DB 키를 넘기지 않음 | `env/dev.backend.env.example`, `env/dev.ai.env.example` |
| 워크플로 | 배포할 서비스 결정 → 빌드 → ECR → AI 배포 → backend 배포 → 프론트 배포 → Smoke Test | `.github/workflows/deploy-dev.yml`, `scripts/plan-deploy.sh` |

## 처음 한 번 설정

### 1. AWS 리소스 만들기
AWS CLI 자격 증명과 Terraform(1.6 이상)이 있는 PC에서 실행한다. 상태 파일(`terraform.tfstate`)에 DB 비밀번호가 들어가므로 커밋하지 않고(.gitignore에 등록됨) 안전하게 보관한다.

```bash
cd terraform/dev
terraform init
terraform apply
```

- AWS 계정에 GitHub OIDC 공급자가 이미 있으면 `terraform apply -var create_github_oidc_provider=false`로 실행한다.
- 배포 역할은 OIDC 토큰의 sub가 `<github_oidc_subject_prefix>:environment:dev`일 때만 받는다. infra 저장소는 변경 불가능한 식별자(immutable subject)를 써서 sub가 `repo:Rocket-Boyzz@<조직 ID>/infra@<저장소 ID>:...` 형식이다. 값은 `gh api repos/Rocket-Boyzz/infra/actions/oidc/customization/sub`의 `sub_claim_prefix`로 확인한다. 맞지 않으면 배포가 "Not authorized to perform sts:AssumeRoleWithWebIdentity"로 실패한다.
- 비용이 나가는 리소스: EC2 t3.small 2대, RDS db.t4g.micro, 고정 IP·퍼블릭 IP, Route 53 내부 호스팅 영역, CloudFront·S3·ECR 사용량.

### 2. GitHub 설정 (infra 저장소)
**Settings > Environments > `dev`** 를 만들고 아래를 넣는다.

Variables: `terraform output github_environment_variables`의 값을 같은 이름으로 넣는다.

```bash
terraform output -json github_environment_variables \
  | jq -r 'to_entries[] | "\(.key) \(.value)"' \
  | while read -r key value; do gh variable set "$key" --env dev --body "$value" -R Rocket-Boyzz/infra; done
```

Secrets:

| 이름 | 값 | 넘기는 서버 |
|---|---|---|
| `DB_URL` | `terraform output -raw db_url` | backend |
| `DB_USERNAME` | `terraform output -raw db_username` | backend |
| `DB_PASSWORD` | `terraform output -raw db_password` | backend |
| `JWT_SECRET` | JWT 서명 키. `openssl rand -base64 48` 결과. 없으면 backend가 뜨지 않는다 | backend |
| `KAKAO_CLIENT_ID`, `KAKAO_CLIENT_SECRET` | 카카오 로그인 키(REST API 키, Client Secret). 선택(비우면 그 제공자 로그인 불가) | backend. `*_CLIENT_ID`는 프론트 빌드에도 넘김 |
| `NAVER_CLIENT_ID`, `NAVER_CLIENT_SECRET` | 네이버 로그인 키. 선택 | backend. `*_CLIENT_ID`는 프론트 빌드에도 넘김 |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` | 구글 로그인 키. 선택 | backend. `*_CLIENT_ID`는 프론트 빌드에도 넘김 |
| `OPENAI_API_KEY` | OpenAI 키. 아직 쓰는 곳이 없으면 비워 둬도 된다 | AI |
| `APP_REPOS_TOKEN` | backend·ai·frontend 저장소 Contents 읽기 권한만 준 fine-grained 토큰(비공개 저장소 checkout용) | 워크플로 |

```bash
terraform output -raw db_password | gh secret set DB_PASSWORD --env dev -R Rocket-Boyzz/infra
```

- 소셜 로그인 클라이언트 ID는 프론트 빌드(`VITE_OAUTH_*_CLIENT_ID`)에도 같은 값으로 들어간다. 브라우저에 공개되는 값이고, Client Secret은 프론트에 넘기지 않는다.
- 프론트는 `VITE_API_BASE_URL`을 비워서 빌드한다. 앱이 같은 출처의 `/api/v1`을 부르고, CloudFront가 `/api/*`를 backend로 보낸다.
- backend의 이미지 저장소(`STORAGE_TYPE=s3`, `S3_BUCKET`, `S3_REGION`, `IMAGE_PUBLIC_BASE_URL`)와 소셜 로그인 콜백 주소(`OAUTH_ALLOWED_REDIRECT_URIS`)는 Secrets가 아니다. 워크플로가 위 Variables(`IMAGE_BUCKET`, `AWS_REGION`, `DEV_BASE_URL`)로 채운다.
  - 콜백 주소: `<DEV_BASE_URL>/oauth/callback/kakao`, `.../naver`, `.../google`. 소셜 로그인을 쓰려면 각 제공자 개발자 콘솔에 같은 주소를 등록한다.

마지막으로 저장소 변수(Repository variables) `DEV_DEPLOY_ENABLED`를 `true`로 둔다. 이 값이 없으면 워크플로는 실행되지만 작업을 모두 건너뛴다.

## 배포하기
바뀐 서비스만 새로 빌드·배포하고, 나머지 서비스는 떠 있는 그대로 둔다. Smoke Test는 매번 전체 경로를 확인한다.

| 실행 이벤트 | 배포하는 서비스 |
|---|---|
| **앱 레포 develop push** (아래 워크플로를 각 앱 레포에 넣은 뒤) | push된 레포의 서비스. ref는 push된 커밋 |
| **수동:** Actions > **Deploy dev** > Run workflow | 고른 서비스(`all`·`backend`·`ai`·`frontend`). ref는 입력값(기본 `develop`) |
| **infra develop push:** `docker/`, `deploy/dev/`, `env/dev.*.env.example`, 배포 스크립트, 워크플로가 바뀔 때 | 전부(`develop`) |

- 처음 배포는 수동 실행 `all`로 한다. 서비스 하나만 배포해도 Smoke Test가 나머지 서비스까지 확인하기 때문이다.
- 같은 서비스의 배포는 들어온 순서대로 하나씩 한다. 배포 중에 같은 레포에 push가 여러 번 들어오면 마지막 커밋만 배포한다. 다른 서비스의 배포는 서로 막지 않는다.
- 배포 중에는 그 서버의 컨테이너를 바꾸는 동안(backend는 최대 1~2분) 요청이 실패할 수 있다.
- 배포에 실패하면 이전 컨테이너가 이미 내려가 있을 수 있다. 수동 실행에서 서비스와 이전 커밋을 지정해 다시 배포한다.

직접 dispatch를 보내려면(ref가 있는 서비스만 배포한다):

```bash
gh api repos/Rocket-Boyzz/infra/dispatches -f event_type=deploy-dev -f "client_payload[backend_ref]=develop"
```

### 앱 레포 develop push 때 자동 배포 연결
각 앱 레포(backend·ai·frontend)에 아래 파일을 넣는다. 앱 레포 작업이라 각 레포 담당자가 넣는다.

1. infra 저장소에 dispatch를 보낼 토큰을 만든다.
   - fine-grained 토큰, Repository access는 `Rocket-Boyzz/infra`만, 권한은 **Contents: Read and write**(dispatch에 필요한 권한).
   - 이 권한으로는 infra에 push도 할 수 있으므로 다른 곳에 쓰지 않는다. 토큰에는 만료일이 있고 만든 사람 계정에 묶이므로, 장기적으로는 GitHub App 토큰으로 바꾼다.
2. 각 앱 레포 **Settings > Secrets and variables > Actions** 에 `INFRA_DISPATCH_TOKEN`으로 넣는다.
3. 각 앱 레포에 `.github/workflows/request-dev-deploy.yml`을 추가한다. 아래는 backend용이고, ai·frontend는 `backend_ref`만 `ai_ref`·`frontend_ref`로 바꾼다.

```yaml
name: Request dev deploy

# develop에 push되면 infra 저장소의 Deploy dev 워크플로에 이 레포의 배포를 요청한다.
# 실제 빌드·배포·확인은 infra에서 한다: https://github.com/Rocket-Boyzz/infra/actions/workflows/deploy-dev.yml
on:
  push:
    branches: [develop]
    paths-ignore:
      - docs/**
      - '**/*.md'

permissions: {}

jobs:
  dispatch:
    if: github.repository_owner == 'Rocket-Boyzz'
    runs-on: ubuntu-latest
    timeout-minutes: 5
    steps:
      - name: Request dev deploy
        env:
          GH_TOKEN: ${{ secrets.INFRA_DISPATCH_TOKEN }}
          SHA: ${{ github.sha }}
        run: |
          gh api repos/Rocket-Boyzz/infra/dispatches \
            -f event_type=deploy-dev \
            -f "client_payload[backend_ref]=$SHA"
```

배포 결과는 앱 레포가 아니라 infra 저장소의 Actions > **Deploy dev** 에서 본다.

## 배포 결과 확인 (요청 왕복)
워크플로가 자동으로 확인한다.

| 확인 | 위치 |
|---|---|
| AI 컨테이너 헬스체크 통과 | `deploy-ai` 작업 로그 (`docker compose up --wait`) |
| backend 컨테이너 헬스체크 통과 | `deploy-backend` 작업 로그 |
| backend 컨테이너 → AI 서버(`ai.naeil-dev.internal:8000/health`) | `deploy-backend` 작업 로그 (`deploy/dev/deploy.sh`). backend를 배포할 때만 확인한다 |
| 브라우저 경로: CloudFront → 프론트 `/`, SPA 경로, backend `/actuator/health` | `smoke-test` 작업 (`scripts/smoke-dev.sh`) |

서버에 직접 들어가야 하면 SSM Session Manager를 쓴다(`aws ssm start-session --target <BACKEND_INSTANCE_ID 또는 AI_INSTANCE_ID>`). 서비스 파일은 `/opt/naeil-dev/<서버>`에 있다.

## 아직 하지 않은 것
- **앱 레포 자동 배포 연결:** 위 `request-dev-deploy.yml`과 `INFRA_DISPATCH_TOKEN`을 각 앱 레포에 아직 넣지 않았다. 그 전까지는 수동 실행으로 배포한다.
- **AI만 배포할 때 backend → AI 확인:** backend 배포 때만 확인한다. AI만 배포하면 AI 컨테이너 헬스체크만 본다.
- **도메인(Route 53)·HTTPS 인증서:** 도메인이 없어 CloudFront 기본 도메인을 쓴다. CloudFront → backend EC2 구간은 HTTP다(보안 그룹이 CloudFront 외 접근을 막음).
- **AI 서버 프라이빗 서브넷:** NAT Gateway나 VPC 엔드포인트가 없어 AI EC2도 퍼블릭 서브넷에 두고(이미지 pull용 외부 연결), 들어오는 요청은 보안 그룹으로 backend 서버만 허용한다.
- **backend가 AI를 부르는 API와 주소 설정:** backend 코드에 아직 AI 호출이 없다. backend가 AI 서버 주소를 읽는 환경변수 이름이 정해지면 `env/dev.backend.env.example`과 `backend.compose.yaml`에 `http://ai.naeil-dev.internal:8000`으로 넣는다. 그 전까지는 backend 컨테이너 네트워크에서 AI를 직접 불러 연결을 확인한다.
- **소셜 로그인 콜백 화면:** frontend develop에 `/oauth/callback/*` 화면이 아직 없다. 생기면 각 제공자 콘솔에 dev 콜백 주소를 등록한다.
- **backend의 네이버 트렌드 API 키:** 공통 ADR-025가 2026-10-30에 "backend가 호출"로 바뀌었다. backend 레포에 키 이름이 정해지면 `env/dev.backend.env.example`, `backend.compose.yaml`, 워크플로, 위 Secrets 표에 추가한다.
- **Terraform 상태 공유:** 로컬 상태 파일. 여러 명이 적용하게 되면 S3 backend로 옮긴다.
- 정해지지 않은 결정: 스테이징·운영 환경 구분(ADR-022).
