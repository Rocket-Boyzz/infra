# dev 환경 AWS 계정 이관 런북 (ROC-145)

dev 환경을 지금 AWS 계정(끝자리 4640, 이 문서에서 "옛 계정")에서 새 AWS 계정("새 계정")으로 옮긴다.

- 도메인은 그대로다: `naeil-market.kro.kr`, `api.naeil-market.kro.kr`. DNS는 내도메인.한국에서 CNAME으로 CloudFront를 가리키므로, 전환 때 CNAME 두 개의 값만 새 CloudFront 도메인으로 바꾼다.
- 데이터는 옮긴다: RDS DB, S3 상품 이미지, AI 월 예산 파일. Grafana·Prometheus 기록은 옮기지 않는다(대시보드·알림은 파일로 만들어져 새 서버에서 다시 생긴다).
- `terraform apply`·`destroy`와 AWS·GitHub 설정 변경은 모두 사용자가 실행한다. Claude는 `plan` 결과 검토와 문서·스크립트 관리만 한다.
- **새 계정(끝자리 2358)은 다른 팀이 함께 쓰는 공용 계정이다.** 다른 프로젝트(ipgo, glowship 등)의 리소스와 IAM 사용자(모두 AdministratorAccess)가 있다. 우리 리소스 이름(`naeil-dev-*`)과 겹치는 것은 없지만, 그래서 다음을 지킨다.
  - GitHub OIDC 공급자(`token.actions.githubusercontent.com`)가 이미 있다. 계정당 하나라서 우리가 만들거나 지우면 안 된다. 새 계정 workspace는 항상 `create_github_oidc_provider=false`로 쓴다(만들려 하면 이미 있다는 오류가 나고, 상태에 들어오면 나중에 destroy가 다른 팀의 공급자를 지운다).
  - VPC CIDR은 `10.30.0.0/16`을 쓴다. `glowship-dev-vpc`가 `10.20.0.0/16`(우리 기본값), ipgo가 `10.40`대를 쓴다. 겹쳐도 VPC끼리 연결하지 않으면 동작에는 문제없지만 혼동과 나중의 피어링을 피한다. 서브넷은 `cidrsubnet(var.vpc_cidr, ...)`로 계산되어(`network.tf`) 하드코딩된 값이 없다.
  - 새 계정에서 `terraform destroy`나 `-replace`·`-target` 같은 삭제성 명령은 반드시 우리 workspace(`naeil-new`)와 `allowed_account_id`를 맞춘 창에서만 실행하고, 다른 팀 리소스는 콘솔·CLI로도 건드리지 않는다.
- 같은 CloudFront 대체 도메인은 동시에 한 배포에만 붙는다(`CNAMEAlreadyExists`). 그래서 새 계정은 도메인 없이 먼저 만들어 검증하고, 전환 때 옛 배포에서 도메인을 떼고 새 배포에 붙인다. 이 순서를 바꾸지 않는다.

## 전체 흐름

| 단계 | 내용 | 옛 환경 중단 |
|---|---|---|
| 0 | 준비: 새 계정 CLI 프로필, CloudFront 사용 가능 확인, 상태 백업 | 없음 |
| 1 | 새 workspace에 새 계정 리소스 생성(도메인 없이) | 없음 |
| 2 | 새 계정 인증서 검증 CNAME 추가 → `ISSUED` | 없음 |
| 3 | 1차 데이터 복사, GitHub 값 교체, 새 계정에 배포하고 CloudFront 기본 주소로 확인 | 없음(옛 환경은 마지막 배포 상태로 유지) |
| 4 | 전환: 쓰기 중지, 최종 복사, 도메인 옮기기, 확인 | 약 10~30분 |
| 5 | 팀원 로컬 `.env` 안내 | 없음 |
| 6 | 옛 계정 정리(전환 1주 뒤) | 없음 |

## Terraform 변경 요약 (이미 코드에 들어 있음)

| 변수 | 기본값 | 역할 |
|---|---|---|
| `attach_custom_domain` | `true` | `false`면 CloudFront에 대체 도메인·ACM 인증서를 연결하지 않는다(기본 `*.cloudfront.net`만). 인증서는 항상 만들어서 `dns_records` 출력으로 검증 CNAME을 먼저 받는다. `true`일 때는 이관 전과 같은 구성이다 |
| `allowed_account_id` | `""`(제한 없음) | 두 provider의 `allowed_account_ids`에 연결한다. 다른 계정의 자격 증명으로 실수로 apply·destroy하는 것을 막는다 |

- 계정별 상태는 Terraform workspace로 나눈다. 지금 상태는 `default` workspace 그대로 두고, 새 계정은 `naeil-new`를 쓴다. 로컬 backend라서 새 상태는 `terraform/dev/terraform.tfstate.d/naeil-new/`에 생긴다(`.gitignore`의 `*.tfstate.*`로 무시된다. DB 비밀번호가 들어 있으니 커밋·공유하지 않는다).
- 이관 전 구성은 `attach_custom_domain=true`·빈 `allowed_account_id`에서 `terraform plan`이 변경 0개로 나오는 것을 확인했다(인증서 검증 리소스에 `count`를 붙이면서 `moved` 블록으로 상태를 이어받는다).

## 공통: PowerShell 창 두 개

PowerShell 5.1 기준이다(`&&` 없이 한 줄씩 실행). 저장소 루트(`D:\workspace\infra`)에서 연다. 창마다 환경변수로 계정과 workspace를 고정해서 두 계정을 섞지 않는다.

옛 계정 창:

```powershell
Remove-Item Env:AWS_PROFILE -ErrorAction SilentlyContinue
$env:TF_WORKSPACE = 'default'
$OLD_ID = '050198504640'
$env:TF_VAR_allowed_account_id = $OLD_ID                 # 다른 계정에 apply·destroy하는 것을 막는다
aws sts get-caller-identity --query Account --output text      # 050198504640 이어야 한다
$oldVars = terraform -chdir=terraform/dev output -json github_environment_variables | Out-String | ConvertFrom-Json
```

새 계정 창(프로필 `naeil-new`는 이미 설정되어 있다):

```powershell
$env:AWS_PROFILE = 'naeil-new'
$NEW_ID = aws sts get-caller-identity --query Account --output text    # 끝자리 2358 이어야 한다
$NEW_ID
# 새 계정 workspace에서만 쓰는 값. 한 번 설정하면 이 창의 모든 terraform 명령에 적용된다.
$env:TF_VAR_allowed_account_id = $NEW_ID                 # 다른 계정에 apply하는 것을 막는다
$env:TF_VAR_create_github_oidc_provider = 'false'        # 공용 계정에 이미 있는 OIDC 공급자를 건드리지 않는다
$env:TF_VAR_vpc_cidr = '10.30.0.0/16'                    # glowship(10.20)·ipgo(10.40)와 겹치지 않게
# 1단계에서 workspace를 만든 뒤에 아래를 설정한다
$env:TF_WORKSPACE = 'naeil-new'
```

- 아래 명령 예시는 두 창의 이 환경변수(`TF_VAR_*`)를 전제로 하므로 `-var "allowed_account_id=..."`를 따로 붙이지 않는다. 프로필을 잘못 잡으면 `allowed_account_ids` 오류로 멈춘다.
- 여러 `-var`를 한 파일(`*.tfvars`, `.gitignore`로 무시됨)로 묶는 방법도 있지만 쓰지 않는다. 파일은 명령마다 `-var-file`을 빠뜨리면 조용히 기본값으로 돌아가는데(특히 `vpc_cidr`가 기본값이 되면 VPC 교체 plan이 나온다), 창 환경변수는 한 번 설정하면 빠뜨릴 수 없다. `-var`로 직접 넘기는 값은 단계마다 바뀌는 `attach_custom_domain`뿐이다.
- 새 창에서 plan에 VPC·서브넷·RDS 교체(`-/+`)나 OIDC 공급자 생성이 보이면 위 환경변수가 빠진 것이니 멈춘다.
- 창에 `TF_WORKSPACE`가 있으면 `terraform workspace select` 없이도 그 workspace를 쓴다. 옛 창은 `default`, 새 창은 `naeil-new`로 고정한다.

## 0. 준비

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 계정 CLI 프로필 `naeil-new`는 이미 설정되어 있다(읽기 확인 완료: 공용 계정, CloudFront 생성 가능, EIP·VPC 한도 여유, AL2023 AMI 조회 가능, `naeil-dev-*` 이름 충돌 없음). 계정 ID 끝자리가 2358인지만 다시 본다 | `aws sts get-caller-identity --profile naeil-new`의 `Account`가 새 계정 ID |
| 사용자 | CloudFront 생성이 막혀 있지 않은지는 읽기 확인으로 끝났다(공용 계정에 다른 팀 배포가 있다). 최종 확인은 1단계 apply다. 막히면 `Your account must be verified before you can add new CloudFront resources`가 나오므로 AWS Support에 해제를 요청한다 | `aws cloudfront list-distributions --profile naeil-new`가 오류 없이 끝남 |
| 사용자 | 옛 상태 파일을 저장소 밖에 백업한다. 비밀번호가 들어 있으니 안전한 위치에 둔다: `Copy-Item terraform\dev\terraform.tfstate D:\backup\naeil-dev-old.tfstate` | 파일이 있음 |
| 사용자 | 되돌리기에 쓸 값을 적어 둔다: 내도메인.한국의 CNAME 2개(루트, `api`)의 현재 값, `gh variable list --env dev -R Rocket-Boyzz/infra`, 옛 `terraform output cloudfront_domain` | 메모에 있음 |
| 사용자 | 옛 계정 창에서 새 코드로 상태만 갱신한다. 변경 0개에 출력 1개 추가여야 한다: `terraform -chdir=terraform/dev plan` 확인 후 `terraform -chdir=terraform/dev apply` | `Plan: 0 to add, 0 to change, 0 to destroy`. 변경·삭제가 보이면 멈추고 Claude에게 결과를 보여 준다 |
| 사용자 | 팀에 전환 시간(약 30분 중단)을 미리 알리고, 그 사이 앱 레포 develop 병합을 멈춰 달라고 요청한다 | 공지함 |

## 1. 새 계정에 리소스 만들기 (도메인 없이)

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 workspace를 만든다. `workspace new`는 새 workspace로 바꾸므로 바로 `default`로 되돌린 뒤 이 창의 `TF_WORKSPACE`로 고정한다. 새 창에서 실행한다 | `terraform -chdir=terraform/dev workspace list`에 `naeil-new`가 있음 |
| 사용자 | plan을 본다 | `Plan: 57 to add, 0 to change, 0 to destroy`(2026-11-12 확인). 변경(`~`)·삭제(`-`)·교체(`-/+`)가 0개. `aws_acm_certificate_validation`은 0개. 결과는 Claude에게 보여 줘도 된다 |
| 사용자 | apply한다. RDS·CloudFront 때문에 10~20분 걸린다 | 오류 없이 끝나고 `terraform output custom_domain_attached`가 `false` |

```powershell
terraform -chdir=terraform/dev workspace new naeil-new
terraform -chdir=terraform/dev workspace select default
$env:TF_WORKSPACE = 'naeil-new'
terraform -chdir=terraform/dev init
terraform -chdir=terraform/dev plan -var attach_custom_domain=false
terraform -chdir=terraform/dev apply -var attach_custom_domain=false
```

- 이 단계부터 새 창의 모든 `terraform` 명령에 `-var attach_custom_domain=false`를 붙인다(4단계에서 `true`로 바꿀 때까지). 빠뜨리면 plan이 도메인 연결을 시도한다.
- 새 계정에는 GitHub OIDC 공급자가 이미 있어 `create_github_oidc_provider=false`(환경변수)로 쓴다. 그러면 Terraform은 공급자를 만들지 않고 `data` 조회로 기존 공급자를 읽어 배포 역할의 신뢰 정책에만 쓴다(옛 계정은 기본값 `true`로 공급자를 직접 만들었다). plan에 공급자 생성이 없고 `data.aws_iam_openid_connect_provider.github[0]`만 보여야 한다.
- VPC는 `10.30.0.0/16`, 서브넷은 `10.30.0.0/24`·`10.30.1.0/24`(퍼블릭), `10.30.10.0/24`·`10.30.11.0/24`(프라이빗)로 계산된다.
- apply가 CloudFront 오류로 실패하면 0단계의 계정 확인이 안 된 것이다. 다시 지우지 말고 AWS 안내를 따른 뒤 같은 apply를 다시 실행한다.

## 2. 새 계정 인증서 검증 (DNS)

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 창에서 검증 CNAME을 확인한다: `terraform -chdir=terraform/dev output -json dns_records \| ConvertFrom-Json` 대신 `terraform -chdir=terraform/dev output dns_records`의 `certificate_validation`(2개: `naeil-market.kro.kr`용, `api.naeil-market.kro.kr`용) | `input_name`·`value`가 보임 |
| 사용자 | 내도메인.한국 **DNS(별칭 CNAME)** 에 위 2개를 추가한다. 이름은 `input_name`, 값은 `value`. 옛 인증서의 검증 CNAME은 지우지 않는다(이름이 달라 같이 둘 수 있고, 옛 인증서가 갱신에 쓴다). 접속 주소 CNAME(루트, `api`)은 아직 건드리지 않는다 | `nslookup -type=CNAME <name>`에 값이 그대로 나옴 |
| 사용자 | 인증서가 발급될 때까지 기다린다(보통 수 분~30분) | 아래 명령에서 `ISSUED` |

```powershell
aws acm list-certificates --region us-east-1 --query 'CertificateSummaryList[].[DomainName,Status,CertificateArn]' --output text
```

## 3. 1차 데이터 복사와 새 계정 배포

옛 환경은 계속 서비스한다. 이 단계에서 복사한 데이터는 4단계에서 최신으로 다시 맞춘다.

### 3-1. 배포 스위치 끄기

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | `gh variable set DEV_DEPLOY_ENABLED --body false -R Rocket-Boyzz/infra` | 앱 레포 push가 배포를 일으키지 않음(Actions에서 작업이 모두 건너뜀) |

### 3-2. 도구 준비 (옛 계정에서 쓰기 권한 임시 부여)

서버 IAM 역할은 배포 버킷의 `dev/<서버>/*`를 **읽고 지우기만** 한다(`ec2.tf`의 `server_deploy_bucket`). 옛 서버가 덤프를 버킷에 올리려면 쓰기 권한이 필요한데, `aws s3 presign`은 내려받기(GET) 주소만 만들 수 있고 올리기(PUT) 주소는 SDK가 필요하다. 그래서 옛 backend 역할에 **쓰기 정책을 임시로 붙이고** 이관이 끝나면 지운다(Terraform 밖의 변경이라 이 작업 안에서만 쓰고 4단계 끝에서 반드시 삭제). 새 계정 서버는 읽기만 하면 되므로 정책 변경이 필요 없다(내려받기는 `dev/backend/*`를 읽는 기존 권한으로 충분하다).

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 옛 계정 창에서 임시 쓰기 정책을 붙인다(아래 1) | `aws iam get-role-policy --role-name naeil-dev-backend --policy-name migration-put`이 성공 |
| 사용자 | 이관 스크립트를 두 계정의 배포 버킷에 올린다. 서버는 `dev/<서버>/*`만 읽을 수 있어 `migration/` 하위에 둔다(아래 2). `Deploy dev`는 이 경로를 지우지 않는다 | `aws s3 ls`에 파일이 보임 |

```powershell
# 1) 옛 계정 창: 임시 쓰기 정책(덤프 업로드 경로 하나만)
$f = "$env:TEMP\migration-put.json"
@"
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3:PutObject","Resource":"arn:aws:s3:::$($oldVars.DEPLOY_BUCKET)/dev/backend/migration/*"}]}
"@ | Set-Content -Encoding ascii $f
aws iam put-role-policy --role-name naeil-dev-backend --policy-name migration-put --policy-document "file://$($f -replace '\\','/')"

# 2) 스크립트 업로드(옛 창은 옛 버킷, 새 창은 새 버킷. 새 창은 $newVars가 있어야 한다: 3-6에서 만든다. 먼저 아래처럼 만들어 둔다)
aws s3 cp scripts/migrate-db.sh "s3://$($oldVars.DEPLOY_BUCKET)/dev/backend/migration/migrate-db.sh"
aws s3 cp scripts/migrate-ai-budget.sh "s3://$($oldVars.DEPLOY_BUCKET)/dev/ai/migration/migrate-ai-budget.sh"
# 새 창:
$newVars = terraform -chdir=terraform/dev output -json github_environment_variables | Out-String | ConvertFrom-Json
aws s3 cp scripts/migrate-db.sh "s3://$($newVars.DEPLOY_BUCKET)/dev/backend/migration/migrate-db.sh"
aws s3 cp scripts/migrate-ai-budget.sh "s3://$($newVars.DEPLOY_BUCKET)/dev/ai/migration/migrate-ai-budget.sh"
```

### 3-3. DB 1차 덤프 (옛 backend 서버)

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 옛 창에서 서버에 들어간다: `aws ssm start-session --target $oldVars.BACKEND_INSTANCE_ID --region ap-northeast-2` | 셸 프롬프트가 나옴 |
| 사용자 | 세션 안에서 아래를 실행한다. `B`는 `$oldVars.DEPLOY_BUCKET` 값이다 | `덤프 완료` 줄과 테이블별 행 수 파일 |

```bash
sudo -i
export AWS_DEFAULT_REGION=ap-northeast-2
B=<옛 deploy 버킷 이름>
mkdir -p /var/tmp/migration && cd /var/tmp/migration
df -h /var/tmp | tail -1                  # 여유 공간 확인(DB 약 1.6GB, 덤프는 그보다 작다)
aws s3 cp s3://$B/dev/backend/migration/migrate-db.sh .
bash migrate-db.sh dump /var/tmp/migration/naeil-1.dump
aws s3 cp naeil-1.dump s3://$B/dev/backend/migration/
aws s3 cp naeil-1.dump.counts s3://$B/dev/backend/migration/
exit
```

- 옛 backend는 멈추지 않는다. `pg_dump`는 시작 시점의 일관된 스냅샷을 만든다.
- 스크립트는 `.env`의 `DB_URL`·`DB_USERNAME`·`DB_PASSWORD`로 `postgres:17` 컨테이너(ECR Public 미러)를 실행한다. 값은 출력하지 않는다.

### 3-4. 덤프를 새 계정으로 옮기기 (내 PC 경유)

```powershell
# 옛 창: 내려받기
$work = "$env:USERPROFILE\naeil-migration"
New-Item -ItemType Directory -Force $work | Out-Null
aws s3 cp "s3://$($oldVars.DEPLOY_BUCKET)/dev/backend/migration/naeil-1.dump" $work\
aws s3 cp "s3://$($oldVars.DEPLOY_BUCKET)/dev/backend/migration/naeil-1.dump.counts" $work\

# 새 창: 올리기(새 서버는 dev/backend/* 읽기 권한이 이미 있다)
$work = "$env:USERPROFILE\naeil-migration"
aws s3 cp "$work\naeil-1.dump" "s3://$($newVars.DEPLOY_BUCKET)/dev/backend/migration/"
aws s3 cp "$work\naeil-1.dump.counts" "s3://$($newVars.DEPLOY_BUCKET)/dev/backend/migration/"
```

| 확인 | 방법 |
|---|---|
| 크기 일치 | `Get-Item $work\naeil-1.dump`의 Length와 서버의 `ls -l`·`aws s3 ls` 크기가 같음 |

덤프에는 개인정보가 들어 있다. 이관이 끝나면(4단계 마지막) PC·S3·서버에서 지운다.

### 3-5. DB 1차 복원 (새 backend 서버)

새 서버는 아직 배포 전이라 `.env`가 없다. 접속 정보를 환경변수로 넣는다. 비밀번호는 클립보드로 옮겨 화면에 남기지 않는다.

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 창: `terraform -chdir=terraform/dev output -raw db_password \| Set-Clipboard` | 클립보드에 비밀번호가 있음 |
| 사용자 | 새 창: `aws ssm start-session --target $newVars.BACKEND_INSTANCE_ID --region ap-northeast-2`. 서버를 만든 직후면 SSM에 나타나기까지 몇 분 걸린다 | 셸 프롬프트가 나옴 |
| 사용자 | 세션 안에서 아래를 실행한다. `read -rs` 줄에서는 붙여 넣고 Enter를 누른다(화면에 보이지 않는다). `DB_URL`은 `terraform output -raw db_url` 값(비밀 아님)이다 | `확인: 덤프 시점의 행 수와 모두 일치합니다.` 1차에서는 옛 backend가 쓰고 있어 조금 다를 수 있다(경고에 차이가 표시됨) |
| 사용자 | 끝나면 클립보드를 비운다: `Set-Clipboard -Value $null` | |

```bash
sudo -i
export AWS_DEFAULT_REGION=ap-northeast-2
B=<새 deploy 버킷 이름>
export DB_URL='<새 db_url 값>'
export DB_USERNAME=naeil_app
read -rs DB_PASSWORD; export DB_PASSWORD
mkdir -p /var/tmp/migration && cd /var/tmp/migration
aws s3 cp s3://$B/dev/backend/migration/migrate-db.sh .
aws s3 cp s3://$B/dev/backend/migration/naeil-1.dump .
aws s3 cp s3://$B/dev/backend/migration/naeil-1.dump.counts .
bash migrate-db.sh restore /var/tmp/migration/naeil-1.dump      # "yes" 입력
exit
```

- 복원은 `pg_restore --clean --if-exists --no-owner --no-privileges`다. 새 DB의 소유자(`naeil_app`)로 들어간다.
- 끝에 테이블 이름과 행 수만 출력한다. 옛 DB와 같은 테이블 목록이 나와야 한다.

### 3-6. 이미지 1차 동기화

```powershell
# 옛 창: 옛 버킷 → 내 PC (약 659MB)
aws s3 sync "s3://$($oldVars.IMAGE_BUCKET)" "$work\images"
# 새 창: 내 PC → 새 버킷
aws s3 sync "$work\images" "s3://$($newVars.IMAGE_BUCKET)"
```

| 확인 | 방법 |
|---|---|
| 개수·크기 일치 | 두 창에서 `aws s3 ls "s3://<버킷>" --recursive --summarize \| Select-Object -Last 2`의 `Total Objects`, `Total Size`가 같음 |

- 버킷 설정은 Terraform이 새 계정에 같은 구성으로 만든다: 공개 차단, CloudFront(OAC)만 읽기(버킷 정책은 새 CloudFront ARN으로 자동 생성), 암호화는 S3 기본(SSE-S3). 따로 맞출 것이 없다.
- `sync`는 내용과 확장자 기반 Content-Type만 옮긴다. backend가 올릴 때 붙인 사용자 메타데이터가 있다면 사라진다(이미지는 확장자에서 Content-Type이 정해져 화면에는 영향이 없다).

### 3-7. GitHub 값 교체

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 창에서 `dev` Environment 값을 새 계정 값으로 바꾼다(아래). Variables 12개와 Secrets `DB_URL`·`DB_PASSWORD`·`ORIGIN_VERIFY_SECRET`이다. `DB_USERNAME`과 나머지 Secrets는 그대로다 | `gh variable list --env dev -R Rocket-Boyzz/infra`에 새 값이 보임 |
| 사용자 | `DEV_BASE_URL`은 새 CloudFront 기본 주소로 **임시로** 바꾼다. 워크플로의 Smoke Test가 이 주소를 확인하기 때문이다. 전환 때 원래 값(`https://naeil-market.kro.kr`)으로 되돌린다 | |

```powershell
# 새 창
$newVars = terraform -chdir=terraform/dev output -json github_environment_variables | Out-String | ConvertFrom-Json
foreach ($p in $newVars.PSObject.Properties) { gh variable set $p.Name --env dev --body $p.Value -R Rocket-Boyzz/infra }
$cf = terraform -chdir=terraform/dev output -raw cloudfront_domain
gh variable set DEV_BASE_URL --env dev --body "https://$cf" -R Rocket-Boyzz/infra
gh secret set DB_URL --env dev -R Rocket-Boyzz/infra --body (terraform -chdir=terraform/dev output -raw db_url)
gh secret set DB_PASSWORD --env dev -R Rocket-Boyzz/infra --body (terraform -chdir=terraform/dev output -raw db_password)
gh secret set ORIGIN_VERIFY_SECRET --env dev -R Rocket-Boyzz/infra --body (terraform -chdir=terraform/dev output -raw origin_verify_secret)
```

- 바뀌는 Variables: `AWS_ROLE_ARN`, `ECR_REGISTRY`, `BACKEND_INSTANCE_ID`, `AI_INSTANCE_ID`, `CLOUDFRONT_DISTRIBUTION_ID`, `DEPLOY_BUCKET`, `FRONTEND_BUCKET`, `IMAGE_BUCKET`. `AWS_REGION`·`AI_INTERNAL_URL`·`ECR_REPOSITORY_PREFIX`는 같은 값으로 다시 쓰인다.
- 이 값은 비밀이 아닌 것도 있고 비밀인 것(`DB_PASSWORD`, `ORIGIN_VERIFY_SECRET`)도 있다. 값을 채팅·PR·로그에 붙이지 않는다.
- 이 상태에서 `DEV_BASE_URL`이 CloudFront 기본 주소라 소셜 로그인 콜백 주소가 맞지 않는다. 3단계에서는 로그인 확인을 하지 않는다(정상).

### 3-8. 새 계정에 배포하고 확인

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | `gh variable set DEV_DEPLOY_ENABLED --body true -R Rocket-Boyzz/infra` 후 전체 배포: `gh workflow run "Deploy dev" -R Rocket-Boyzz/infra -f services=all` (브랜치는 기본 `develop`. 옛 환경에 지금 올라가 있는 것과 같은 커밋으로 맞추려면 `-f backend_ref=... -f ai_ref=... -f frontend_ref=...`) | Actions의 모든 job 통과(Smoke Test 포함) |
| 사용자 | 새 CloudFront 기본 주소로 확인한다: `scripts/smoke-dev.sh https://<cloudfront_domain>`(Git Bash) | `통과` 3개 |
| 사용자 | 화면이 뜨고, 상품 목록 API가 응답하고, 이미지 주소(`https://<cloudfront_domain>/product-images/<키>`)가 200인지 본다. 키는 `aws s3 ls "s3://$($newVars.IMAGE_BUCKET)/product-images/"`에서 하나 고른다 | |
| 사용자 | 서버 확인: backend 컨테이너가 복원된 DB로 떠 있는지 `sudo docker compose -p naeil-dev-backend ps`(SSM 세션) | backend `healthy` |

- 이 시점부터 앱 레포 develop push는 `DEV_DEPLOY_ENABLED=true`이면 새 계정에만 배포된다. 옛 환경은 마지막 배포 상태로 남는다. 전환 전에 옛 환경을 갱신하고 싶지 않으면 3-8 확인이 끝난 뒤 `DEV_DEPLOY_ENABLED`를 다시 `false`로 둔다.
- 새 환경의 Grafana 알림도 같은 Slack 채널로 간다. 병행 기간에는 알림이 두 환경에서 올 수 있다.

## 4. 전환 (옛 환경 중단 10~30분)

시작 전에 확인한다: 2단계 인증서 `ISSUED`, 3단계 새 환경 확인 통과, 0단계 되돌리기 메모.

| # | 누가 | 할 일 | 확인 |
|---|---|---|---|
| 1 | 사용자 | 팀에 시작을 알리고 `gh variable set DEV_DEPLOY_ENABLED --body false -R Rocket-Boyzz/infra` | |
| 2 | 사용자 | **쓰기 멈춤**: 옛 backend 서버(SSM 세션)에서 `cd /opt/naeil-dev/backend` 후 `sudo docker compose stop backend` | `https://naeil-market.kro.kr/actuator/health`가 오류(502 등). 옛 DB에 더 이상 쓰기가 없음 |
| 3 | 사용자 | **최종 덤프**: 3-3과 같게 `naeil-final.dump`를 만든다(옛 backend가 멈춰 있어 행 수가 고정된다) → 3-4로 새 계정 버킷까지 옮긴다 | 덤프 크기 일치 |
| 4 | 사용자 | **최종 복원**: 새 backend 서버(SSM)에서 `cd /opt/naeil-dev/backend` 후 `sudo docker compose stop backend`, 이어서 `sudo -i` 후 `.env`가 있으므로 환경변수 없이 `cd /var/tmp/migration` → `bash migrate-db.sh restore /var/tmp/migration/naeil-final.dump`(파일은 3-5처럼 `aws s3 cp`로 먼저 받는다) | `확인: 덤프 시점의 행 수와 모두 일치합니다.`(이번에는 반드시 일치해야 한다. 아니면 5 이후로 진행하지 않는다) |
| 5 | 사용자 | **이미지 최종 동기화**: 3-6의 두 `sync` 명령을 다시 실행한다(바뀐 파일만 복사) | 두 버킷의 `Total Objects`·`Total Size` 일치 |
| 6 | 사용자 | **AI 예산 파일**: 아래 AI 예산 이관 | 새 서버가 출력한 내용이 옛 서버와 같음 |
| 7 | 사용자 | **옛 계정에서 도메인 떼기**: 옛 창에서 `terraform -chdir=terraform/dev plan -var attach_custom_domain=false` | `Plan: 0 to add, 4 to change, 1 to destroy`. 바뀌는 것은 CloudFront `aliases`·`viewer_certificate`와 검증 리소스 삭제뿐이다. 나머지 변경 3개(IAM 정책, S3 버킷 정책 2개)는 CloudFront ARN이 "apply 후 결정"으로 표시되는 것이라 내용은 같다. 이 밖의 삭제·교체가 있으면 멈춘다 |
| 7 | 사용자 | 이어서 같은 명령의 `apply`. CloudFront 배포가 반영될 때까지 몇 분 기다린다(Terraform이 기다린다) | `aws cloudfront get-distribution --id $oldVars.CLOUDFRONT_DISTRIBUTION_ID --query 'Distribution.DistributionConfig.Aliases.Quantity'` 결과 `0` |
| 8 | 사용자 | **새 계정에 도메인 붙이기**: 새 창에서 `terraform -chdir=terraform/dev plan -var attach_custom_domain=true` | 추가 1(`aws_acm_certificate_validation`), 변경에 CloudFront(`aliases`·`viewer_certificate`)가 있음. 삭제·교체 0. 이어서 `apply`. 인증서가 이미 `ISSUED`라 바로 끝난다. `CNAMEAlreadyExists`면 7의 반영이 덜 끝난 것이니 몇 분 뒤 다시 실행 |
| 9 | 사용자 | **DNS 전환**: 내도메인.한국에서 접속 CNAME 2개(루트, `api`)의 값을 새 CloudFront 도메인(`terraform -chdir=terraform/dev output -raw cloudfront_domain`)으로 바꾼다 | `nslookup naeil-market.kro.kr`·`nslookup api.naeil-market.kro.kr`에 새 `*.cloudfront.net`이 나옴(캐시가 남으면 몇 분 기다린다) |
| 10 | 사용자 | **원래 설정으로**: `gh variable set DEV_BASE_URL --env dev --body https://naeil-market.kro.kr -R Rocket-Boyzz/infra`, `gh variable set DEV_DEPLOY_ENABLED --body true -R Rocket-Boyzz/infra` 후 `gh workflow run "Deploy dev" -R Rocket-Boyzz/infra -f services=backend`(옛 환경과 같은 커밋이면 `-f backend_ref=...`). backend `.env`의 `IMAGE_PUBLIC_BASE_URL`·소셜 로그인 콜백 주소가 도메인 기준으로 다시 만들어지고, 복원한 DB로 backend가 다시 뜬다 | 모든 job 통과(Smoke Test는 `naeil-market.kro.kr`을 확인) |
| 11 | 사용자 | **최종 확인**: `scripts/smoke-dev.sh https://naeil-market.kro.kr`, `https://api.naeil-market.kro.kr/actuator/health`가 200이고 `https://api.naeil-market.kro.kr/`는 404, 소셜 로그인 1회, 상품 이미지 표시, Slack 알림 테스트([deploy-dev.md](deploy-dev.md)의 알림 > 테스트) | 모두 통과 |
| 12 | 사용자 | 임시 권한과 덤프를 지운다(아래 "이관 도구 정리"). 팀에 완료를 알린다 | |

**AI 예산 이관 (4-6):**

```powershell
# 옛 창: 스크립트를 서버에서 받아 내용을 출력한다
aws ssm start-session --target $oldVars.AI_INSTANCE_ID --region ap-northeast-2
```

```bash
# 옛 AI 서버 세션
sudo -i
export AWS_DEFAULT_REGION=ap-northeast-2
aws s3 cp s3://<옛 deploy 버킷>/dev/ai/migration/migrate-ai-budget.sh /var/tmp/
bash /var/tmp/migrate-ai-budget.sh export       # JSON이 출력된다(달·누적 금액만 있고 비밀값은 없다). 복사한다
```

```powershell
# 새 창
aws ssm start-session --target $newVars.AI_INSTANCE_ID --region ap-northeast-2
```

```bash
# 새 AI 서버 세션
sudo -i
export AWS_DEFAULT_REGION=ap-northeast-2
aws s3 cp s3://<새 deploy 버킷>/dev/ai/migration/migrate-ai-budget.sh /var/tmp/
cat > /var/tmp/ai_budget.json <<'EOF'
<여기에 복사한 JSON을 붙여 넣는다>
EOF
bash /var/tmp/migrate-ai-budget.sh import /var/tmp/ai_budget.json    # ai 컨테이너를 멈추고 볼륨 naeil-dev-ai_ai_var의 파일을 바꾼 뒤 다시 시작한다
```

- 새 AI 서버에 ai 컨테이너가 있어야 한다(3-8의 배포로 만들어진다). 파일은 ai 이미지의 사용자(`app`)로 쓰여 앱이 계속 쓸 수 있다.
- 달이 바뀌었으면 ai가 알아서 0부터 센다. 이 파일을 옮기지 않으면 이번 달 누적이 0으로 돌아가 월 상한(`AI_MONTHLY_BUDGET_USD`) 검사가 처음부터 다시 센다.

**이관 도구 정리 (4-12):**

```powershell
# 옛 창: 임시 쓰기 정책 삭제와 올린 파일 삭제
aws iam delete-role-policy --role-name naeil-dev-backend --policy-name migration-put
aws s3 rm "s3://$($oldVars.DEPLOY_BUCKET)/dev/backend/migration/" --recursive
aws s3 rm "s3://$($oldVars.DEPLOY_BUCKET)/dev/ai/migration/" --recursive
# 새 창
aws s3 rm "s3://$($newVars.DEPLOY_BUCKET)/dev/backend/migration/" --recursive
aws s3 rm "s3://$($newVars.DEPLOY_BUCKET)/dev/ai/migration/" --recursive
```

- 두 backend 서버의 `/var/tmp/migration/`(덤프)와 두 AI 서버의 `/var/tmp/ai_budget.json`도 지운다: `sudo rm -rf /var/tmp/migration /var/tmp/ai_budget.json`.
- PC의 `$env:USERPROFILE\naeil-migration`은 6단계(옛 계정 정리)가 끝날 때까지 `naeil-final.dump`만 남기고, 끝나면 모두 지운다. 개인정보가 들어 있으니 공유 폴더·클라우드 동기화 폴더에 두지 않는다.

## 되돌리기 (전환 중 실패)

옛 DB는 읽기(덤프)만 했으므로, 옛 backend를 다시 켜면 중단 직전 상태 그대로 돌아온다. 새 환경에서 쓰기(실사용)가 시작된 뒤에는 되돌리면 새 쪽 쓰기가 사라지니, 11단계 확인 뒤에는 되돌리지 말고 새 환경에서 고친다.

| 실패한 지점 | 되돌리는 방법 |
|---|---|
| 2~6(복사 단계) | 옛 backend를 다시 켠다: 옛 서버에서 `cd /opt/naeil-dev/backend` 후 `sudo docker compose start backend`. 확인: `https://naeil-market.kro.kr/actuator/health` 200. 원인을 고친 뒤 2부터 다시 한다(최종 덤프·복원은 다시 해도 안전하다). GitHub 값은 이미 새 값이면 아래 "GitHub 값 되돌리기"를 하고 3단계 확인으로 돌아간다 |
| 7(옛에서 도메인을 뗀 뒤) 또는 8·9(새에 붙이는 중) | ① 새 계정에 도메인이 붙었다면 먼저 새 창에서 `terraform -chdir=terraform/dev apply -var attach_custom_domain=false`로 뗀다(이래야 옛 배포가 다시 붙일 수 있다). ② 옛 창에서 `terraform -chdir=terraform/dev apply`(기본값 `true`)로 옛 CloudFront에 별칭과 옛 인증서를 다시 붙인다(옛 인증서는 `ISSUED` 상태 그대로다). ③ 내도메인.한국 CNAME 2개를 0단계에서 적어 둔 옛 값으로 되돌린다. ④ 옛 backend를 켠다(위). ⑤ GitHub 값을 되돌린다 |
| 10(재배포 실패) | DNS는 이미 새 쪽이다. 새 환경에서 원인을 고치고 `Deploy dev`를 다시 실행한다. 정말 옛 환경으로 돌아가야 하면 바로 위 행의 ①~⑤를 한다 |

**GitHub 값 되돌리기:** 옛 창에서 옛 값으로 다시 쓴다.

```powershell
foreach ($p in $oldVars.PSObject.Properties) { gh variable set $p.Name --env dev --body $p.Value -R Rocket-Boyzz/infra }
gh secret set DB_URL --env dev -R Rocket-Boyzz/infra --body (terraform -chdir=terraform/dev output -raw db_url)
gh secret set DB_PASSWORD --env dev -R Rocket-Boyzz/infra --body (terraform -chdir=terraform/dev output -raw db_password)
gh secret set ORIGIN_VERIFY_SECRET --env dev -R Rocket-Boyzz/infra --body (terraform -chdir=terraform/dev output -raw origin_verify_secret)
```

(`$oldVars`는 `default` workspace의 출력이다. `TF_WORKSPACE='default'`인 옛 창에서 실행한다.) 되돌린 뒤 `DEV_DEPLOY_ENABLED`를 `true`로 두고 필요하면 `Deploy dev`를 실행한다. 새 계정 리소스는 지우지 않고 그대로 두어도 된다(비용은 계속 나가니 오래 두지 않는다). 지울 때는 6단계 끝의 공용 계정 주의(우리 workspace·`allowed_account_id`로만, 다른 팀 리소스는 건드리지 않는다)를 따른다.

## 5. 팀원 로컬 `.env` 안내

로컬에서 상품 이미지를 S3에 올리는 팀원의 backend `.env`를 새 계정 기준으로 바꾼다.

| 키 | 값 |
|---|---|
| `S3_BUCKET` | 새 이미지 버킷(`$newVars.IMAGE_BUCKET`) |
| `IMAGE_PUBLIC_BASE_URL` | `https://naeil-market.kro.kr` (전환 뒤. 이미지는 CloudFront `/product-images/*`로 받는다) |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | 새 계정에 만든 **이미지 버킷 전용 IAM 사용자**의 액세스 키(옛 계정 키는 쓰지 않는다) |

- IAM 사용자와 액세스 키는 사용자가 새 계정 콘솔에서 만든다(Claude가 만들거나 입력하지 않는다). 권한은 backend 서버 역할과 같게 이미지 경로의 올리기·지우기만 준다: `s3:PutObject`, `s3:DeleteObject` — 리소스 `arn:aws:s3:::<새 이미지 버킷>/product-images/*`(읽기는 CloudFront가 한다).
- 키는 개인별로 나누거나 팀 비밀 저장소로 전달한다. 채팅·저장소에 붙이지 않는다. 장기 키라 이관 뒤 정기적으로 교체한다.
- 로컬 `.env`는 커밋하지 않는다(`.gitignore`).

## 6. 옛 계정 정리 (전환 1주 뒤)

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 환경이 1주 동안 안정적인지 확인한다(배포·알림·로그인·이미지) | 문제 없음 |
| 사용자 | **destroy 전에 덤프를 확인한다.** 옛 RDS는 `skip_final_snapshot=true`라 삭제하면 복구할 수 없다. PC의 `naeil-final.dump`가 있고 읽히는지 본다(`docker run --rm -i public.ecr.aws/docker/library/postgres:17 pg_restore --list < naeil-final.dump`는 Git Bash에서, 목차가 출력되면 정상). 필요하면 새 DB에서 `migrate-db.sh dump`로 새 덤프를 한 번 더 만들어 둔다 | 목차 출력 |
| 사용자 | 옛 계정 창에서 삭제 대상을 확인한다: `terraform -chdir=terraform/dev plan -destroy`. `TF_WORKSPACE`가 `default`이고 `aws sts get-caller-identity`가 옛 계정인지 다시 본다 | 삭제 대상이 옛 계정 리소스만(약 50여 개) |
| 사용자 | `terraform -chdir=terraform/dev destroy`. 이미지·배포 버킷은 `force_destroy`, ECR은 `force_delete`라 내용이 함께 지워진다. OIDC 공급자(옛 계정에서는 Terraform이 만든 것)·CloudFront·RDS도 지워진다. 옛 계정에서 다른 곳이 그 OIDC 공급자를 쓰지 않는지 먼저 확인한다(`aws iam list-open-id-connect-providers`와 다른 역할의 신뢰 정책) | 옛 계정에 `naeil-dev-*` 리소스가 없음 |
| 사용자 | Terraform 밖에서 만든 것을 지운다: 옛 계정의 팀 로컬용 IAM 사용자·액세스 키, 콘솔에서 만든 알람·예산, 4-12에서 지우지 못한 임시 정책, 남은 ECR 이미지(destroy가 지움) | 콘솔 확인 |
| 사용자 | 옛 상태 백업 파일(`D:\backup\naeil-dev-old.tfstate`), PC의 덤프·`naeil-migration` 폴더를 지운다 | |

- 이관 뒤 평소의 Terraform 작업은 새 창처럼 공통 절의 새 계정 창 설정(`AWS_PROFILE`, `TF_WORKSPACE`, `TF_VAR_allowed_account_id`·`TF_VAR_create_github_oidc_provider`·`TF_VAR_vpc_cidr`)을 한 뒤 실행한다(새 계정의 `attach_custom_domain`은 `true`가 평소 값이다). `*.auto.tfvars`는 모든 workspace에 적용되므로 이 값들을 파일에 두지 않는다.
- **새 계정은 공용 계정이다. 새 계정에서 `terraform destroy`·`-replace`·`-target`을 쓸 때는 반드시 `TF_WORKSPACE=naeil-new`와 `TF_VAR_allowed_account_id`(새 계정)가 설정된 창에서, 실행 전 `terraform workspace show`와 plan의 삭제 대상이 `naeil-dev-*` 리소스뿐인지 확인한다.** `default` workspace(옛 계정 상태)로 새 계정 프로필을 쓰면 `allowed_account_ids`가 막아 주지만 그것에 기대지 않는다. 다른 팀(ipgo, glowship 등) 리소스·IAM 사용자·OIDC 공급자는 콘솔과 CLI로도 만지지 않는다. 새 계정에서 지워야 할 것이 Terraform 밖에 있으면(예: 이미지 전용 IAM 사용자) 이름이 우리 것인지 확인하고 하나씩 지운다.
- 문서(`deploy-dev.md`, 아키텍처 다이어그램 §5)의 계정 설명을 바꿔야 하는지 팀과 확인한다. 이관 결정을 ADR로 남길지는 사용자가 정한다.

## 자주 막히는 곳

| 증상 | 원인·해결 |
|---|---|
| `allowed_account_ids` 오류 | 프로필이 `TF_VAR_allowed_account_id`와 다른 계정이다. `aws sts get-caller-identity`로 창의 계정을 확인한다 |
| `CNAMEAlreadyExists` | 같은 별칭이 다른 CloudFront 배포에 아직 붙어 있다. 옛 배포의 별칭 제거(7)가 반영될 때까지 기다린다 |
| 인증서 검증 대기가 길다 | 검증 CNAME이 틀렸다. `nslookup -type=CNAME <이름>`으로 값이 `value`와 같은지 본다. 72시간이 지나면 실패하니 `terraform apply -replace=aws_acm_certificate.cloudfront`로 다시 만들고 CNAME을 새로 넣는다(`deploy-dev.md` 도메인 연결 참고) |
| `migrate-db.sh restore`가 backend 컨테이너가 실행 중이라며 멈춤 | `cd /opt/naeil-dev/backend` 후 `sudo docker compose stop backend`(복원 중 쓰기가 섞이지 않게 하는 안전장치) |
| 복원 뒤 행 수 경고 | 1차는 옛 backend가 쓰는 중이라 정상일 수 있다. 최종(backend 중지 후)에서 다르면 덤프를 새로 만들어 다시 복원한다 |
| SSM 세션이 안 열림 | 서버를 만든 직후 몇 분은 SSM에 안 나타난다. `aws ssm describe-instance-information --query 'InstanceInformationList[].InstanceId'`로 확인 |
| 서버에서 `aws s3 cp`가 `Could not connect to the endpoint` | `export AWS_DEFAULT_REGION=ap-northeast-2`를 빠뜨렸다 |
