# dev 환경 AWS 계정 이관 런북 (ROC-145)

dev 환경을 지금 AWS 계정(끝자리 4640, 이 문서에서 "옛 계정")에서 새 AWS 계정(끝자리 2358, "새 계정")으로 옮긴다.

- 도메인은 그대로다: `naeil-market.kro.kr`, `api.naeil-market.kro.kr`. DNS는 내도메인.한국에서 CNAME으로 CloudFront를 가리키므로, 전환 때 CNAME 두 개의 값만 새 CloudFront 도메인으로 바꾼다.
- 데이터는 옮긴다: RDS DB, S3 상품 이미지, AI 월 예산 파일. Grafana·Prometheus 기록은 옮기지 않는다(대시보드·알림은 파일로 만들어져 새 서버에서 다시 생긴다).
- `terraform apply`·`destroy`와 AWS·GitHub 설정 변경은 모두 사용자가 실행한다. Claude는 `plan` 결과 검토와 문서·스크립트 관리만 한다.
- **새 계정은 다른 팀이 함께 쓰는 공용 계정이다.** 다른 프로젝트(ipgo, glowship 등)의 리소스와 IAM 사용자(모두 AdministratorAccess)가 있다. 우리 리소스 이름(`naeil-dev-*`)과 겹치는 것은 없지만 다음을 지킨다.
  - GitHub OIDC 공급자(`token.actions.githubusercontent.com`)가 이미 있다. 계정당 하나라서 우리가 만들거나 지우면 안 된다. 새 계정 workspace는 항상 `create_github_oidc_provider=false`로 쓴다(만들려 하면 이미 있다는 오류가 나고, 상태에 들어오면 나중에 destroy가 다른 팀의 공급자를 지운다).
  - VPC CIDR은 `10.30.0.0/16`을 쓴다. `glowship-dev-vpc`가 `10.20.0.0/16`(우리 기본값), ipgo가 `10.40`대를 쓴다. 겹쳐도 VPC끼리 연결하지 않으면 동작에는 문제없지만 혼동과 나중의 피어링을 피한다. 서브넷은 `cidrsubnet(var.vpc_cidr, ...)`로 계산되어(`network.tf`) 하드코딩된 값이 없다.
  - 새 계정에서 `terraform destroy`나 `-replace`·`-target` 같은 삭제성 명령은 반드시 우리 workspace(`naeil-new`)와 `allowed_account_id`를 맞춘 창에서만 실행하고, 다른 팀 리소스는 콘솔·CLI로도 건드리지 않는다.
- 같은 CloudFront 대체 도메인은 동시에 한 배포에만 붙는다(`CNAMEAlreadyExists`). 그래서 새 계정은 도메인 없이 먼저 만들어 검증하고, 전환 때 옛 배포에서 도메인을 떼고 새 배포에 붙인다. 이 순서를 바꾸지 않는다.
- backend는 Flyway로 스키마를 관리한다(`ddl-auto=validate`). 새 환경에는 **옛 환경에 지금 올라가 있는 것과 같은 커밋**을 배포해야 덤프가 그대로 맞는다([3-1](#3-1-옛-환경에-올라간-커밋-확인-필수)).

## 전체 흐름

| 단계 | 내용 | 옛 환경 중단 |
|---|---|---|
| 0 | 준비: 상태 백업, 되돌리기 메모, DNS TTL 확인 | 없음 |
| 1 | 새 workspace에 새 계정 리소스 생성(도메인 없이) | 없음 |
| 2 | 새 계정 인증서 검증 CNAME 추가 → `ISSUED` | 없음 |
| 3 | 1차 데이터 복사, GitHub 값 교체, 옛 환경과 같은 커밋을 새 계정에 배포하고 CloudFront 기본 주소로 확인 | 없음(옛 환경은 마지막 배포 상태로 유지) |
| 4 | 전환: 쓰기 중지, 최종 복사, 도메인 옮기기, 확인 | 약 10~30분 |
| 5 | 팀원 로컬 `.env` 안내 | 없음 |
| 6 | 옛 계정 정리(전환 1주 안) | 없음 |

**병행 기간 비용(정확한 값이 아닌 대략치):** 새 계정의 EC2 t3.small 2대, RDS db.t4g.micro(20GB), 공인 IPv4 주소, CloudFront·S3·ECR을 합쳐 하루 3달러 안팎이다. 옛 계정도 6단계에서 지우기 전까지 같은 수준으로 계속 나간다. 둘이 겹치는 기간이 길수록 비용이 늘므로 병행 기간을 짧게 잡고, 전환 뒤 1주 안에 옛 계정을 정리한다. 이관 전에 일정을 정해 둔다.

## Terraform 변경 요약 (이미 코드에 들어 있음)

| 변수 | 기본값 | 역할 |
|---|---|---|
| `attach_custom_domain` | `true` | `false`면 CloudFront에 대체 도메인·ACM 인증서를 연결하지 않는다(기본 `*.cloudfront.net`만). 인증서는 항상 만들어서 `dns_records` 출력으로 검증 CNAME을 먼저 받는다. `true`일 때는 이관 전과 같은 구성이다. `base_url`·`api_base_url` 출력과 `DEV_BASE_URL` 값은 `false`여도 도메인 주소를 그대로 낸다 |
| `allowed_account_id` | `""`(제한 없음) | 두 provider의 `allowed_account_ids`에 연결한다. 다른 계정의 자격 증명으로 실수로 apply·destroy하는 것을 막는다 |

- 계정별 상태는 Terraform workspace로 나눈다. 지금 상태는 `default` workspace 그대로 두고, 새 계정은 `naeil-new`를 쓴다. 로컬 backend라서 새 상태는 `terraform/dev/terraform.tfstate.d/naeil-new/`에 생긴다(`.gitignore`의 `*.tfstate.*`로 무시된다. DB 비밀번호가 들어 있으니 커밋·공유하지 않는다).
- 이관 전 구성은 `attach_custom_domain=true`·빈 `allowed_account_id`에서 `terraform plan`이 변경 0개로 나오는 것을 확인했다(인증서 검증 리소스에 `count`를 붙이면서 `moved` 블록으로 상태를 이어받는다).

## 창 설정 (모든 단계 전에, 창마다 한 번)

PowerShell 5.1 기준이다(`&&` 없이 한 줄씩). 저장소 루트(`D:\workspace\infra`)에서 연다. **PowerShell 창은 옛 계정 창과 새 계정 창 두 개로 나누고, 서로 섞어 쓰지 않는다.** 아래 함수 `tf`는 매번 workspace와 계정을 확인한 뒤에만 terraform을 실행한다.

**규칙: default workspace인데 계정이 4640이 아니면 중단. naeil-new인데 계정이 2358이 아니면 중단.** `tf`가 "중단"을 출력하면 아무것도 실행되지 않으니 창 설정을 고친다. Terraform 명령은 이 문서의 `tf ...` 형태로만 실행한다(1단계의 workspace 만들기만 예외다).

옛 계정 창:

```powershell
Remove-Item Env:AWS_PROFILE -ErrorAction SilentlyContinue
$OLD_ID = aws sts get-caller-identity --query Account --output text
$OLD_ID.Substring($OLD_ID.Length - 4)                   # 4640 이어야 한다
$env:TF_VAR_allowed_account_id = $OLD_ID                # 다른 계정에 apply·destroy하는 것을 막는다
$env:TF_WORKSPACE = 'default'
function Assert-Env {
  $ws = terraform -chdir=terraform/dev workspace show
  $acct = aws sts get-caller-identity --query Account --output text
  Write-Host "workspace=$ws, 계정 끝자리=$($acct.Substring($acct.Length - 4))"
  return ($ws -eq 'default' -and $acct.EndsWith('4640'))
}
function tf {
  if (Assert-Env) { terraform -chdir=terraform/dev @args }
  else { Write-Host '중단: 옛 창은 default workspace와 계정 4640이어야 합니다.' -ForegroundColor Red }
}
$oldVars = tf output -json github_environment_variables | Out-String | ConvertFrom-Json
```

새 계정 창, 블록 A(1단계에서 workspace를 만들기 전까지. 프로필 `naeil-new`는 이미 설정되어 있다):

```powershell
$env:AWS_PROFILE = 'naeil-new'
$NEW_ID = aws sts get-caller-identity --query Account --output text
$NEW_ID.Substring($NEW_ID.Length - 4)                   # 2358 이어야 한다
if (-not $NEW_ID.EndsWith('2358')) { throw '중단: 새 계정(2358)이 아닙니다.' }
# 새 계정 workspace에서만 쓰는 값. 한 번 설정하면 이 창의 모든 terraform 명령에 적용된다.
$env:TF_VAR_allowed_account_id = $NEW_ID                # 다른 계정에 apply하는 것을 막는다
$env:TF_VAR_create_github_oidc_provider = 'false'       # 공용 계정에 이미 있는 OIDC 공급자를 건드리지 않는다
$env:TF_VAR_vpc_cidr = '10.30.0.0/16'                   # glowship(10.20)·ipgo(10.40)와 겹치지 않게
```

새 계정 창, 블록 B(1단계에서 `naeil-new` workspace를 만든 직후 실행):

```powershell
$env:TF_WORKSPACE = 'naeil-new'
function Assert-Env {
  $ws = terraform -chdir=terraform/dev workspace show
  $acct = aws sts get-caller-identity --query Account --output text
  Write-Host "workspace=$ws, 계정 끝자리=$($acct.Substring($acct.Length - 4))"
  return ($ws -eq 'naeil-new' -and $acct.EndsWith('2358'))
}
function tf {
  if (Assert-Env) { terraform -chdir=terraform/dev @args }
  else { Write-Host '중단: 새 창은 naeil-new workspace와 계정 2358이어야 합니다.' -ForegroundColor Red }
}
$newVars = tf output -json github_environment_variables | Out-String | ConvertFrom-Json    # 1단계 apply 뒤에 실행
```

- `-var`로 직접 넘기는 값은 단계마다 바뀌는 `attach_custom_domain`뿐이다. 나머지는 위 환경변수로 고정한다. 여러 값을 `*.tfvars` 파일로 묶는 방법도 있지만 쓰지 않는다. 파일은 `-var-file`을 빠뜨리면 조용히 기본값으로 돌아가고(특히 `vpc_cidr`가 기본값이면 VPC 교체 plan이 나온다), 창 환경변수는 한 번 설정하면 빠뜨릴 수 없다.
- 새 창의 plan에 VPC·서브넷·RDS 교체(`-/+`)나 OIDC 공급자 생성이 보이면 위 환경변수가 빠진 것이니 멈춘다.
- 서버(SSM 세션)에서도 시작할 때 `aws sts get-caller-identity --query Account --output text`를 실행해 계정 끝자리를 확인한다(옛 서버 4640, 새 서버 2358). 아래 세션 예시에 넣어 두었다.

## 0. 준비

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 계정 CLI 프로필 `naeil-new`는 이미 설정되어 있다(읽기 확인 완료: 공용 계정, CloudFront 생성 가능, EIP·VPC 한도 여유, AL2023 AMI 조회 가능, `naeil-dev-*` 이름 충돌 없음). 위 창 설정의 새 창 블록 A로 계정 끝자리가 2358인지 본다 | 출력 `2358` |
| 사용자 | CloudFront 생성이 막혀 있지 않은지는 읽기 확인으로 끝났다(공용 계정에 다른 팀 배포가 있다). 최종 확인은 1단계 apply다. 막히면 `Your account must be verified before you can add new CloudFront resources`가 나오므로 AWS Support에 해제를 요청한다 | `aws cloudfront list-distributions --profile naeil-new`가 오류 없이 끝남 |
| 사용자 | 옛 상태 파일을 저장소 밖에 백업한다. 비밀번호가 들어 있으니 안전한 위치에 둔다: `Copy-Item terraform\dev\terraform.tfstate D:\backup\naeil-dev-old.tfstate` | 파일이 있음 |
| 사용자 | 되돌리기에 쓸 값을 적어 둔다: 내도메인.한국의 CNAME 2개(루트, `api`)의 현재 값, `gh variable list --env dev -R Rocket-Boyzz/infra`, 옛 `tf output cloudfront_domain` | 메모에 있음 |
| 사용자 | 내도메인.한국 CNAME의 TTL을 확인한다. 화면에서 바꿀 수 있으면 전환 전날 60~300초로 낮춘다. 바꿀 수 없으면 4-9의 반영이 TTL만큼 늦을 수 있다고 보고 전환 시간을 넉넉히 잡는다 | TTL 값을 메모에 적음 |
| 사용자 | 옛 계정 창에서 새 코드로 상태만 갱신한다. 변경 0개에 출력 1개 추가여야 한다: `tf plan` 확인 후 `tf apply` | `Plan: 0 to add, 0 to change, 0 to destroy`. 변경·삭제가 보이면 멈추고 Claude에게 결과를 보여 준다 |
| 사용자 | 팀에 전환 시간(약 30분 중단)과 병행 기간을 미리 알리고, 3-1부터 4-12까지 앱 레포 develop 병합을 멈춰 달라고 요청한다 | 공지함 |

## 1. 새 계정에 리소스 만들기 (도메인 없이)

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 창에서 블록 A를 실행한 뒤 workspace를 만든다. `workspace new`는 새 workspace로 바꾸므로 바로 `default`로 되돌리고, 그 다음에 블록 B(`TF_WORKSPACE` 고정과 `tf` 함수)를 실행한다 | `tf workspace list`에 `naeil-new`가 있고 `*`가 `naeil-new` |
| 사용자 | plan을 본다 | `Plan: 57 to add, 0 to change, 0 to destroy`(2026-11-12 확인). 변경(`~`)·삭제(`-`)·교체(`-/+`)가 0개. `aws_acm_certificate_validation`은 0개. OIDC 공급자는 생성하지 않고 `data.aws_iam_openid_connect_provider.github[0]`만 읽는다. 결과는 Claude에게 보여 줘도 된다 |
| 사용자 | apply한다. RDS·CloudFront 때문에 10~20분 걸린다 | 오류 없이 끝나고 `tf output custom_domain_attached`가 `false` |

```powershell
# 새 창: 블록 A 실행 후
terraform -chdir=terraform/dev workspace new naeil-new
terraform -chdir=terraform/dev workspace select default
# 블록 B 실행 후
tf plan -var attach_custom_domain=false
tf apply -var attach_custom_domain=false
$newVars = tf output -json github_environment_variables | Out-String | ConvertFrom-Json
```

- 이 단계부터 4-8 전까지 새 창의 모든 `tf` 명령에 `-var attach_custom_domain=false`를 붙인다. 빠뜨리면 plan이 도메인 연결을 시도한다.
- 새 계정에는 GitHub OIDC 공급자가 이미 있어 Terraform은 공급자를 만들지 않고 `data` 조회로 기존 공급자를 읽어 배포 역할의 신뢰 정책에만 쓴다(옛 계정은 기본값 `true`로 공급자를 직접 만들었다).
- VPC는 `10.30.0.0/16`, 서브넷은 `10.30.0.0/24`·`10.30.1.0/24`(퍼블릭), `10.30.10.0/24`·`10.30.11.0/24`(프라이빗)로 계산된다.
- apply가 CloudFront 오류로 실패하면 0단계의 계정 확인이 안 된 것이다. 다시 지우지 말고 AWS 안내를 따른 뒤 같은 apply를 다시 실행한다.

## 2. 새 계정 인증서 검증 (DNS)

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 창에서 검증 CNAME을 확인한다: `tf output dns_records`의 `certificate_validation`(2개: `naeil-market.kro.kr`용, `api.naeil-market.kro.kr`용) | `input_name`·`value`가 보임 |
| 사용자 | 내도메인.한국 **DNS(별칭 CNAME)** 에 위 2개를 추가한다. 이름은 `input_name`, 값은 `value`. 옛 인증서의 검증 CNAME은 지우지 않는다(이름이 달라 같이 둘 수 있고, 옛 인증서가 갱신에 쓴다). 접속 주소 CNAME(루트, `api`)은 아직 건드리지 않는다 | `nslookup -type=CNAME <name>`에 값이 그대로 나옴 |
| 사용자 | 인증서가 발급될 때까지 기다린다(보통 수 분~30분) | 아래 명령에서 `ISSUED` |

```powershell
aws acm list-certificates --region us-east-1 --query 'CertificateSummaryList[].[DomainName,Status,CertificateArn]' --output text
```

(공용 계정이라 인증서가 여러 개일 수 있다. `naeil-market.kro.kr` 행만 본다.)

## 3. 1차 데이터 복사와 새 계정 배포

옛 환경은 계속 서비스한다. 이 단계에서 복사한 데이터는 4단계에서 최신으로 다시 맞춘다.

### 3-1. 옛 환경에 올라간 커밋 확인 (필수)

backend는 Flyway(`ddl-auto=validate`)를 쓴다. 새 환경의 첫 배포가 옛 환경보다 새 커밋이면 새 DB에 더 새로운 테이블이 만들어지고, 옛 덤프를 복원할 때 스키마가 어긋난다(`migrate-db.sh restore`는 이 경우를 감지해 거부한다). 그래서 **새 계정의 첫 배포는 옛 환경에 지금 올라가 있는 것과 같은 커밋으로 한다.**

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | `gh variable set DEV_DEPLOY_ENABLED --body false -R Rocket-Boyzz/infra`. 이 변수는 4-10까지 `false`로 유지한다(3-8에서 잠깐 켠 뒤 다시 끈다) | `gh variable get DEV_DEPLOY_ENABLED -R Rocket-Boyzz/infra`가 `false` |
| 사용자 | 옛 서버가 실행 중인 이미지 태그를 본다(아래). 태그의 `<번호>-<시도>`에서 앞의 숫자가 `Deploy dev` 실행(run) ID다 | `naeil-dev/backend:<run_id>-<attempt>`, `naeil-dev/ai:<run_id>-<attempt>` |
| 사용자 | 그 실행의 빌드 로그에서 커밋 SHA를 찾는다: Actions 화면에서 그 실행의 `Build backend image` 작업 → `Checkout backend` 단계, 또는 `gh run view <run_id> -R Rocket-Boyzz/infra --log`에서 `Checkout backend` 단계 로그(`HEAD is now at <sha>` 형태). ai도 같은 방법으로 `Checkout ai`를 본다. 로그 형식이 다르면 Actions 화면에서 확인한다 | backend SHA를 적어 둔다(필수). ai·frontend도 적는다 |

```powershell
# 옛 창: backend 서버에서 이미지 태그 확인(AI 서버도 같은 방법으로 $oldVars.AI_INSTANCE_ID)
aws ssm start-session --target $oldVars.BACKEND_INSTANCE_ID --region ap-northeast-2
```

```bash
aws sts get-caller-identity --query Account --output text      # 끝자리 4640 이어야 한다
sudo docker ps --format '{{.Names}} {{.Image}}'
exit
```

- frontend는 이미지가 없어 서버에서 알 수 없다. 같은 실행에서 frontend도 배포했다면 그 실행의 `Checkout frontend`를 보고, 못 찾으면 develop 최신을 쓴다(frontend는 DB 스키마와 무관하다. backend와의 호환은 팀 판단).
- 앞으로 쓸 명령(3-8, 4-10)의 `<backend_sha>`, `<ai_sha>`, `<frontend_sha>`는 여기서 적어 둔 값이다.

### 3-2. 도구 준비 (옛 계정에서 쓰기 권한 임시 부여)

서버 IAM 역할은 배포 버킷의 `dev/<서버>/*`를 **읽고 지우기만** 한다(`ec2.tf`의 `server_deploy_bucket`). 옛 서버가 덤프를 버킷에 올리려면 쓰기 권한이 필요한데, `aws s3 presign`은 내려받기(GET) 주소만 만들 수 있고 올리기(PUT) 주소는 SDK가 필요하다. 그래서 옛 backend 역할에 **쓰기 정책을 임시로 붙이고** 이관이 끝나면 지운다(Terraform 밖의 변경이라 4-12에서 반드시 삭제). 새 계정 서버는 읽기만 하면 되므로 정책 변경이 필요 없다(내려받기는 `dev/backend/*`를 읽는 기존 권한으로 충분하다).

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 옛 계정 창에서 임시 쓰기 정책을 붙인다(아래 1) | `aws iam get-role-policy --role-name naeil-dev-backend --policy-name migration-put`이 성공 |
| 사용자 | 이관 스크립트를 두 계정의 배포 버킷에 올린다. 서버는 `dev/<서버>/*`만 읽을 수 있어 `migration/` 하위에 둔다(아래 2). `Deploy dev`는 이 경로를 지우지 않는다 | `aws s3 ls`에 파일이 보임 |

```powershell
# 1) 옛 창: 임시 쓰기 정책(덤프 업로드 경로 하나만)
$f = "$env:TEMP\migration-put.json"
@"
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3:PutObject","Resource":"arn:aws:s3:::$($oldVars.DEPLOY_BUCKET)/dev/backend/migration/*"}]}
"@ | Set-Content -Encoding ascii $f
aws iam put-role-policy --role-name naeil-dev-backend --policy-name migration-put --policy-document "file://$($f -replace '\\','/')"

# 2) 스크립트 업로드(옛 창은 옛 버킷, 새 창은 새 버킷)
aws s3 cp scripts/migrate-db.sh "s3://$($oldVars.DEPLOY_BUCKET)/dev/backend/migration/migrate-db.sh"
aws s3 cp scripts/migrate-ai-budget.sh "s3://$($oldVars.DEPLOY_BUCKET)/dev/ai/migration/migrate-ai-budget.sh"
# 새 창:
aws s3 cp scripts/migrate-db.sh "s3://$($newVars.DEPLOY_BUCKET)/dev/backend/migration/migrate-db.sh"
aws s3 cp scripts/migrate-ai-budget.sh "s3://$($newVars.DEPLOY_BUCKET)/dev/ai/migration/migrate-ai-budget.sh"
```

### 3-3. DB 1차 덤프 (옛 backend 서버)

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 옛 창에서 서버에 들어간다: `aws ssm start-session --target $oldVars.BACKEND_INSTANCE_ID --region ap-northeast-2` | 셸 프롬프트가 나옴 |
| 사용자 | 세션 안에서 아래를 실행한다. `B`는 `$oldVars.DEPLOY_BUCKET` 값이다 | 계정 끝자리 4640, `덤프 완료` 줄, 파일 4개 |

```bash
sudo -i
aws sts get-caller-identity --query Account --output text      # 끝자리 4640 이어야 한다. 아니면 중단
export AWS_DEFAULT_REGION=ap-northeast-2
B=<옛 deploy 버킷 이름>
mkdir -p /var/tmp/migration && cd /var/tmp/migration
df -h /var/tmp | tail -1                  # 여유 공간 확인(DB 약 1.6GB, 덤프는 그보다 작다)
aws s3 cp s3://$B/dev/backend/migration/migrate-db.sh .
bash migrate-db.sh dump /var/tmp/migration/naeil-1.dump
for f in naeil-1.dump*; do aws s3 cp "$f" s3://$B/dev/backend/migration/; done     # 덤프, .counts, .source, .sha256 4개
exit
```

- 옛 backend는 멈추지 않는다. `pg_dump`는 시작 시점의 일관된 스냅샷을 만든다.
- (선택) SSM 세션은 유휴 시간이 길면 끊긴다. 덤프가 오래 걸리면 `nohup bash migrate-db.sh dump /var/tmp/migration/naeil-1.dump > dump.log 2>&1 &`로 돌리고 `tail -f dump.log`로 본다(세션이 끊겨도 계속 실행된다). 끝났는지는 `grep '덤프 완료' dump.log`로 확인한 뒤 업로드한다.
- 스크립트는 `.env`의 `DB_URL`·`DB_USERNAME`·`DB_PASSWORD`로 `postgres:17` 컨테이너(ECR Public 미러)를 실행한다. 값은 출력하지 않는다. `.source`에는 원본 RDS 호스트가 기록되어, 복원 때 같은 호스트로는 복원하지 못하게 막는 데 쓰인다.

### 3-4. 덤프를 새 계정으로 옮기기 (내 PC 경유)

```powershell
# 옛 창: 내려받기
$work = "$env:USERPROFILE\naeil-migration"
New-Item -ItemType Directory -Force $work | Out-Null
foreach ($n in 'naeil-1.dump','naeil-1.dump.counts','naeil-1.dump.source','naeil-1.dump.sha256') {
  aws s3 cp "s3://$($oldVars.DEPLOY_BUCKET)/dev/backend/migration/$n" "$work\"
}
# 전송이 깨지지 않았는지: 두 값이 같아야 한다
(Get-FileHash "$work\naeil-1.dump" -Algorithm SHA256).Hash.ToLower()
(Get-Content "$work\naeil-1.dump.sha256").Split(' ')[0]

# 새 창: 올리기(새 서버는 dev/backend/* 읽기 권한이 이미 있다)
$work = "$env:USERPROFILE\naeil-migration"
foreach ($n in 'naeil-1.dump','naeil-1.dump.counts','naeil-1.dump.source','naeil-1.dump.sha256') {
  aws s3 cp "$work\$n" "s3://$($newVars.DEPLOY_BUCKET)/dev/backend/migration/"
}
```

덤프에는 개인정보가 들어 있다. 이관이 끝나면(4-12) PC·S3·서버에서 지운다. 새 서버의 `migrate-db.sh restore`가 sha256을 다시 확인한다.

### 3-5. DB 1차 복원 (새 backend 서버)

**`restore`는 새 계정 서버의 SSM 창에서만 실행한다.** 옛 서버에서 실행하면 옛 DB가 지워진다. 스크립트가 원본 호스트와 같은 대상, 대상 호스트가 `EXPECT_DB_HOST`와 다른 경우, 대상 DB에 데이터가 있는 경우(`FORCE=1` 없이)를 거부하지만, 여기에 기대지 말고 세션에서 계정 끝자리가 2358인지 먼저 확인한다.

새 서버는 아직 배포 전이라 `.env`가 없다. 접속 정보를 환경변수로 넣는다. 비밀번호는 클립보드로 옮겨 화면에 남기지 않는다.

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 창: `tf output -raw db_password \| Set-Clipboard`, 그리고 새 RDS 호스트를 확인한다: `([uri]((tf output -raw db_url) -replace '^jdbc:','')).Host`(이 값이 아래 `EXPECT_DB_HOST`) | 클립보드에 비밀번호, 호스트가 출력됨 |
| 사용자 | 새 창: `aws ssm start-session --target $newVars.BACKEND_INSTANCE_ID --region ap-northeast-2`. 서버를 만든 직후면 SSM에 나타나기까지 몇 분 걸린다 | 셸 프롬프트가 나옴 |
| 사용자 | 세션 안에서 아래를 실행한다. `read -rs` 줄에서는 붙여 넣고 Enter를 누른다(화면에 보이지 않는다). `DB_URL`은 `tf output -raw db_url` 값(비밀 아님)이다 | `확인: 덤프 sha256 일치`, `대상 DB 현재 상태: 사용자 테이블 0개, 행 합계 0`, `확인: 덤프 시점의 행 수와 모두 일치합니다.` 1차에서는 옛 backend가 쓰고 있어 조금 다를 수 있다(경고에 차이가 표시됨) |
| 사용자 | 끝나면 클립보드를 비운다: `Set-Clipboard -Value $null` | |

```bash
sudo -i
aws sts get-caller-identity --query Account --output text      # 끝자리 2358 이어야 한다. 아니면 중단
export AWS_DEFAULT_REGION=ap-northeast-2
B=<새 deploy 버킷 이름>
export DB_URL='<새 db_url 값>'
export DB_USERNAME=naeil_app
read -rs DB_PASSWORD; export DB_PASSWORD
export EXPECT_DB_HOST='<새 RDS 호스트>'
mkdir -p /var/tmp/migration && cd /var/tmp/migration
aws s3 cp s3://$B/dev/backend/migration/ . --recursive --exclude '*' --include 'naeil-1.dump*' --include 'migrate-db.sh'
bash migrate-db.sh restore /var/tmp/migration/naeil-1.dump
exit
```

- 복원은 `pg_restore --clean --if-exists --no-owner --no-privileges`다. 새 DB의 소유자(`naeil_app`)로 들어간다. 종료 코드 1은 일부 항목에서 오류를 만났지만 끝까지 진행했다는 뜻이고, 스크립트가 행 수 비교로 판단한다.
- 1차 복원 대상은 비어 있어야 한다(사용자 테이블 0개). 데이터가 있다는 거부 메시지가 나오면 호스트가 새 RDS가 맞는지 먼저 확인한다. 다시 1차를 반복하는 것이 맞으면 `FORCE=1`을 붙인다.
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
| 사용자 | `DEV_BASE_URL`은 새 CloudFront 기본 주소로 **임시로** 바꾼다. 워크플로의 Smoke Test가 이 주소를 확인하기 때문이다. `tf output`의 `DEV_BASE_URL`은 `attach_custom_domain=false`여도 `https://naeil-market.kro.kr`이므로 아래 명령으로 덮어쓴다. 4-10에서 원래 값으로 되돌린다 | |

```powershell
# 새 창
$newVars = tf output -json github_environment_variables | Out-String | ConvertFrom-Json
foreach ($p in $newVars.PSObject.Properties) { gh variable set $p.Name --env dev --body $p.Value -R Rocket-Boyzz/infra }
$cf = tf output -raw cloudfront_domain
gh variable set DEV_BASE_URL --env dev --body "https://$cf" -R Rocket-Boyzz/infra
tf output -raw db_url | gh secret set DB_URL --env dev -R Rocket-Boyzz/infra
tf output -raw db_password | gh secret set DB_PASSWORD --env dev -R Rocket-Boyzz/infra
tf output -raw origin_verify_secret | gh secret set ORIGIN_VERIFY_SECRET --env dev -R Rocket-Boyzz/infra
```

- 바뀌는 Variables: `AWS_ROLE_ARN`, `ECR_REGISTRY`, `BACKEND_INSTANCE_ID`, `AI_INSTANCE_ID`, `CLOUDFRONT_DISTRIBUTION_ID`, `DEPLOY_BUCKET`, `FRONTEND_BUCKET`, `IMAGE_BUCKET`. `AWS_REGION`·`AI_INTERNAL_URL`·`ECR_REPOSITORY_PREFIX`는 같은 값으로 다시 쓰이고, `DEV_BASE_URL`은 위에서 임시 값으로 덮어쓴다.
- Secrets는 표준 입력으로 넘겨 명령줄·로그에 값이 남지 않는다. 끝의 줄바꿈은 `gh`가 제거한다. 줄바꿈이 섞이면 배포의 `.env` 생성 단계가 값을 거부하므로 첫 배포 초반에 드러난다. 값을 채팅·PR·로그에 붙이지 않는다.
- 이 상태에서 `DEV_BASE_URL`이 CloudFront 기본 주소라 소셜 로그인 콜백 주소가 맞지 않는다. 3단계에서는 로그인 확인을 하지 않는다(정상).

### 3-8. 새 계정에 배포하고 확인

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | `gh variable set DEV_DEPLOY_ENABLED --body true -R Rocket-Boyzz/infra` 후 3-1에서 적어 둔 커밋으로 전체 배포: `gh workflow run "Deploy dev" -R Rocket-Boyzz/infra -f services=all -f backend_ref=<backend_sha> -f ai_ref=<ai_sha> -f frontend_ref=<frontend_sha>` | Actions의 모든 job 통과(Smoke Test 포함). backend 로그에서 Flyway가 이미 적용된 마이그레이션을 새로 적용하지 않았는지 본다 |
| 사용자 | 새 CloudFront 기본 주소로 확인한다: `scripts/smoke-dev.sh https://<cloudfront_domain>`(Git Bash) | `통과` 3개 |
| 사용자 | 화면이 뜨고, 상품 목록 API가 응답하고, 이미지 주소(`https://<cloudfront_domain>/product-images/<키>`)가 200인지 본다. 키는 `aws s3 ls "s3://$($newVars.IMAGE_BUCKET)/product-images/"`에서 하나 고른다 | |
| 사용자 | 서버 확인: backend 컨테이너가 복원된 DB로 떠 있는지 `sudo docker compose -p naeil-dev-backend ps`(SSM 세션) | backend `healthy` |
| 사용자 | **확인이 끝나면 바로 `gh variable set DEV_DEPLOY_ENABLED --body false -R Rocket-Boyzz/infra`로 다시 끈다.** 켜 둔 채 앱 레포 병합이 들어오면 새 환경이 옛 환경보다 새 커밋이 되어 4-4 최종 복원이 거부된다 | `gh variable get DEV_DEPLOY_ENABLED -R Rocket-Boyzz/infra`가 `false` |

- 3-1부터 4-10 전까지 `DEV_DEPLOY_ENABLED`는 `false`다(3-8의 배포 시간만 `true`). 그동안 앱 레포 develop push는 배포되지 않는다. 옛 환경도 마지막 배포 상태 그대로다.
- 새 환경의 Grafana 알림도 같은 Slack 채널로 간다. 병행 기간에는 알림이 두 환경에서 올 수 있다.

## 4. 전환 (옛 환경 중단 10~30분)

시작 전에 확인한다: 2단계 인증서 `ISSUED`, 3단계 새 환경 확인 통과, 0단계 되돌리기 메모, `DEV_DEPLOY_ENABLED=false`, 앱 레포 병합 중지 공지.

### 4-1. 시작

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 팀에 시작을 알린다. `gh variable get DEV_DEPLOY_ENABLED -R Rocket-Boyzz/infra`가 `false`인지 다시 확인한다(아니면 `gh variable set DEV_DEPLOY_ENABLED --body false -R Rocket-Boyzz/infra`) | `false` |

### 4-2. 쓰기 멈춤 (옛 backend 중지)

옛 backend 서버(SSM 세션)에서 실행한다.

```bash
sudo -i
aws sts get-caller-identity --query Account --output text      # 끝자리 4640 이어야 한다
cd /opt/naeil-dev/backend
docker compose stop backend
exit
```

확인: `https://naeil-market.kro.kr/actuator/health`가 오류(502 등). 옛 DB에 더 이상 쓰기가 없다.

### 4-3. 최종 덤프

3-3과 같게 `naeil-final.dump`를 만든다(파일 이름만 `naeil-final`). 옛 backend가 멈춰 있어 행 수가 고정된다. 3-4처럼 파일 4개를 새 계정 버킷까지 옮기고 SHA-256 두 값이 같은지 본다. 확인: `덤프 완료`와 두 해시 일치.

### 4-4. 최종 복원 (새 backend 서버)

**`restore`는 새 계정 서버의 SSM 창에서만 실행한다.** 세션 시작 때 계정 끝자리가 2358인지 확인하고, 이번에는 대상 DB에 1차 데이터가 있으므로 **`FORCE=1`을 붙인다.**

```bash
sudo -i
aws sts get-caller-identity --query Account --output text      # 끝자리 2358 이어야 한다. 아니면 중단
export AWS_DEFAULT_REGION=ap-northeast-2
B=<새 deploy 버킷 이름>
cd /opt/naeil-dev/backend
docker compose stop backend
mkdir -p /var/tmp/migration && cd /var/tmp/migration
aws s3 cp s3://$B/dev/backend/migration/ . --recursive --exclude '*' --include 'naeil-final.dump*' --include 'migrate-db.sh'
export EXPECT_DB_HOST='<새 RDS 호스트>'      # 3-5에서 확인한 값. .env가 있으므로 DB 접속 정보는 따로 넣지 않는다
FORCE=1 bash migrate-db.sh restore /var/tmp/migration/naeil-final.dump
exit
```

확인:
- `확인: 덤프 sha256 일치`, `대상 DB 현재 상태`(1차 데이터가 있음), `확인: 덤프 시점의 행 수와 모두 일치합니다.` 이번에는 반드시 일치해야 한다. 아니면 4-5 이후로 진행하지 않는다.
- `대상 DB에 덤프에 없는 테이블이 있습니다`로 거부되면 새 환경이 옛 환경보다 새 커밋으로 떠서 Flyway가 테이블을 더 만든 것이다. 3-1의 커밋으로 새 환경을 다시 배포하거나(새 RDS의 스키마를 정리해야 하므로 Claude와 먼저 상의), 중단하고 되돌리기를 한다. 임의로 `ALLOW_EXTRA_TABLES=1`을 쓰지 않는다.

### 4-5. 이미지 최종 동기화

3-6의 두 `sync` 명령을 다시 실행한다(바뀐 파일만 복사). 확인: 두 버킷의 `Total Objects`·`Total Size` 일치.

### 4-6. AI 예산 파일

아래 "AI 예산 이관"을 실행한다. 확인: 새 서버가 출력한 내용이 옛 서버와 같고 `healthy`.

```powershell
# 옛 창
aws ssm start-session --target $oldVars.AI_INSTANCE_ID --region ap-northeast-2
```

```bash
# 옛 AI 서버 세션
sudo -i
aws sts get-caller-identity --query Account --output text      # 끝자리 4640 이어야 한다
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
aws sts get-caller-identity --query Account --output text      # 끝자리 2358 이어야 한다
export AWS_DEFAULT_REGION=ap-northeast-2
aws s3 cp s3://<새 deploy 버킷>/dev/ai/migration/migrate-ai-budget.sh /var/tmp/
cat > /var/tmp/ai_budget.json <<'EOF'
<여기에 복사한 JSON을 붙여 넣는다>
EOF
bash /var/tmp/migrate-ai-budget.sh import /var/tmp/ai_budget.json    # ai 컨테이너를 멈추고 볼륨 naeil-dev-ai_ai_var의 파일을 바꾼 뒤 다시 시작하고 healthy를 확인한다
```

- 새 AI 서버에 ai 컨테이너가 있어야 한다(3-8의 배포로 만들어진다). 파일은 ai 이미지의 사용자(`app`)로 쓰여 앱이 계속 쓸 수 있다. 멈춘 뒤 실패하면 스크립트가 컨테이너를 다시 시작한다.
- 달이 바뀌었으면 ai가 알아서 0부터 센다. 이 파일을 옮기지 않으면 이번 달 누적이 0으로 돌아가 월 상한(`AI_MONTHLY_BUDGET_USD`) 검사가 처음부터 다시 센다.

### 4-7. 옛 계정에서 도메인 떼기

옛 창에서 실행한다(`tf`가 default workspace와 계정 4640을 확인한다).

```powershell
tf plan -var attach_custom_domain=false
```

확인: `Plan: 0 to add, 4 to change, 1 to destroy`. 바뀌는 것은 CloudFront `aliases`·`viewer_certificate`와 검증 리소스 삭제뿐이다. 나머지 변경 3개(IAM 정책, S3 버킷 정책 2개)는 CloudFront ARN이 "apply 후 결정"으로 표시되는 것이라 내용은 같다. 이 밖의 삭제·교체가 있으면 멈춘다.

```powershell
tf apply -var attach_custom_domain=false
aws cloudfront get-distribution --id $oldVars.CLOUDFRONT_DISTRIBUTION_ID --query 'Distribution.DistributionConfig.Aliases.Quantity'
```

CloudFront 배포가 반영될 때까지 몇 분 기다린다(Terraform이 기다린다). 확인: `Quantity`가 `0`. 이 시점부터 DNS를 바꿀 때까지 도메인 접속이 안 된다.

### 4-8. 새 계정에 도메인 붙이기

새 창에서 실행한다.

```powershell
tf plan -var attach_custom_domain=true
```

확인: 추가 1(`aws_acm_certificate_validation`), 변경에 CloudFront(`aliases`·`viewer_certificate`)가 있음. 삭제·교체 0. 이어서:

```powershell
tf apply -var attach_custom_domain=true
```

인증서가 이미 `ISSUED`라 바로 끝난다. `CNAMEAlreadyExists`면 4-7의 반영이 덜 끝난 것이니 몇 분 뒤 다시 실행한다.

### 4-9. DNS 전환

내도메인.한국에서 접속 CNAME 2개(루트, `api`)의 값을 새 CloudFront 도메인(`tf output -raw cloudfront_domain`)으로 바꾼다. 확인: `nslookup naeil-market.kro.kr`, `nslookup api.naeil-market.kro.kr`에 새 `*.cloudfront.net`이 나온다. 0단계에서 적은 TTL만큼 캐시가 남을 수 있다.

### 4-10. 원래 설정으로 되돌리고 backend 재배포

```powershell
# 새 창
gh variable set DEV_BASE_URL --env dev --body https://naeil-market.kro.kr -R Rocket-Boyzz/infra
gh variable set DEV_DEPLOY_ENABLED --body true -R Rocket-Boyzz/infra
gh workflow run "Deploy dev" -R Rocket-Boyzz/infra -f services=backend -f backend_ref=<backend_sha>
```

backend `.env`의 `IMAGE_PUBLIC_BASE_URL`·소셜 로그인 콜백 주소가 도메인 기준으로 다시 만들어지고, 복원한 DB로 backend가 다시 뜬다. 3-1의 같은 커밋을 쓴다(그 뒤의 평소 배포는 develop 최신으로 돌아가 Flyway가 앞으로 이어서 적용한다). 확인: 모든 job 통과(Smoke Test는 `naeil-market.kro.kr`을 확인).

DNS·CloudFront 반영이 늦어 Smoke Test만 실패할 수 있다. 몇 분 기다린 뒤 실패한 job만 다시 돌린다: `gh run rerun <run_id> --failed -R Rocket-Boyzz/infra`. 또는 `scripts/smoke-dev.sh https://naeil-market.kro.kr`을 다시 실행한다.

### 4-11. 최종 확인

- `scripts/smoke-dev.sh https://naeil-market.kro.kr` 통과.
- `https://api.naeil-market.kro.kr/actuator/health`가 200이고 `https://api.naeil-market.kro.kr/`는 404.
- 소셜 로그인 1회, 상품 이미지 표시.
- Slack 알림 테스트([deploy-dev.md](deploy-dev.md)의 알림 > 테스트).

이 확인 뒤에는 되돌리지 않는다(아래 "되돌리기" 참고).

### 4-12. 이관 도구 정리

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
- PC의 `$env:USERPROFILE\naeil-migration`은 6단계(옛 계정 정리)가 끝날 때까지 `naeil-final.dump*`만 남기고, 끝나면 모두 지운다. 개인정보가 들어 있으니 공유 폴더·클라우드 동기화 폴더에 두지 않는다.
- 팀에 완료를 알리고 앱 레포 병합을 다시 허용한다.

## 되돌리기 (전환 중 실패)

옛 DB는 읽기(덤프)만 했으므로, 옛 backend를 다시 켜면 중단 직전 상태 그대로 돌아온다. 새 환경에서 쓰기(실사용)가 시작된 뒤에는 되돌리면 새 쪽 쓰기가 사라지니, 4-11 확인 뒤에는 되돌리지 말고 새 환경에서 고친다. 모든 terraform 명령은 `tf`로, 창은 해당 계정 창에서 실행한다.

| 실패한 지점 | 되돌리는 방법 |
|---|---|
| 4-2~4-6(복사 단계) | 옛 backend를 다시 켠다: 옛 서버에서 `cd /opt/naeil-dev/backend` 후 `sudo docker compose start backend`. 확인: `https://naeil-market.kro.kr/actuator/health` 200. 원인을 고친 뒤 4-2부터 다시 한다(최종 덤프·복원은 다시 해도 안전하다). 새 환경 GitHub 값은 그대로 두어도 되고, 옛 환경을 다시 배포해야 하면 아래 "GitHub 값 되돌리기"를 한다 |
| 4-7(옛에서 도메인을 뗀 뒤) 또는 4-8·4-9(새에 붙이는 중) | ① 새 계정에 도메인이 붙었다면 먼저 새 창에서 `tf apply -var attach_custom_domain=false`로 뗀다(이래야 옛 배포가 다시 붙일 수 있다). ② 옛 창에서 `tf apply`(기본값 `true`)로 옛 CloudFront에 별칭과 옛 인증서를 다시 붙인다(옛 인증서는 `ISSUED` 상태 그대로다). ③ 내도메인.한국 CNAME 2개를 0단계에서 적어 둔 옛 값으로 되돌린다. ④ 옛 backend를 켠다(위). ⑤ GitHub 값을 되돌린다 |
| 4-10(재배포 실패) | DNS는 이미 새 쪽이다. 새 환경에서 원인을 고치고 `Deploy dev`를 다시 실행한다. 정말 옛 환경으로 돌아가야 하면 바로 위 행의 ①~⑤를 한다 |

**GitHub 값 되돌리기:** 옛 창에서 옛 값으로 다시 쓴다.

```powershell
foreach ($p in $oldVars.PSObject.Properties) { gh variable set $p.Name --env dev --body $p.Value -R Rocket-Boyzz/infra }
tf output -raw db_url | gh secret set DB_URL --env dev -R Rocket-Boyzz/infra
tf output -raw db_password | gh secret set DB_PASSWORD --env dev -R Rocket-Boyzz/infra
tf output -raw origin_verify_secret | gh secret set ORIGIN_VERIFY_SECRET --env dev -R Rocket-Boyzz/infra
```

(`$oldVars`는 `default` workspace의 출력이다.) 되돌린 뒤 `DEV_DEPLOY_ENABLED`를 `true`로 두고 필요하면 `Deploy dev`를 실행한다. 새 계정 리소스는 지우지 않고 그대로 두어도 된다(비용은 계속 나가니 오래 두지 않는다). 지울 때는 6단계 끝의 공용 계정 주의(우리 workspace·`allowed_account_id`로만, 다른 팀 리소스는 건드리지 않는다)를 따른다.

## 5. 팀원 로컬 `.env` 안내

로컬에서 상품 이미지를 S3에 올리는 팀원의 backend `.env`를 새 계정 기준으로 바꾼다.

| 키 | 값 |
|---|---|
| `S3_BUCKET` | 새 이미지 버킷(`$newVars.IMAGE_BUCKET`) |
| `IMAGE_PUBLIC_BASE_URL` | `https://naeil-market.kro.kr` (전환 뒤. 이미지는 CloudFront `/product-images/*`로 받는다) |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | 새 계정에 만든 **이미지 버킷 전용 IAM 사용자**의 액세스 키(옛 계정 키는 쓰지 않는다) |

- IAM 사용자와 액세스 키는 사용자가 새 계정 콘솔에서 만든다(Claude가 만들거나 입력하지 않는다). 공용 계정이므로 이름에 `naeil-`을 붙여 다른 팀 사용자와 구분하고, 권한은 backend 서버 역할과 같게 이미지 경로의 올리기·지우기만 준다: `s3:PutObject`, `s3:DeleteObject` — 리소스 `arn:aws:s3:::<새 이미지 버킷>/product-images/*`(읽기는 CloudFront가 한다). AdministratorAccess를 주지 않는다.
- 키는 개인별로 나누거나 팀 비밀 저장소로 전달한다. 채팅·저장소에 붙이지 않는다. 장기 키라 이관 뒤 정기적으로 교체한다.
- 로컬 `.env`는 커밋하지 않는다(`.gitignore`).

## 6. 옛 계정 정리 (전환 1주 안)

| 누가 | 할 일 | 확인 |
|---|---|---|
| 사용자 | 새 환경이 안정적인지 확인한다(배포·알림·로그인·이미지). 병행 비용을 줄이기 위해 전환 뒤 1주를 넘기지 않는다 | 문제 없음 |
| 사용자 | **destroy 전에 덤프를 확인한다.** 옛 RDS는 `skip_final_snapshot=true`라 삭제하면 복구할 수 없다. PC의 `naeil-final.dump`와 `.sha256`이 있고 해시가 맞으며 읽히는지 본다(`(Get-FileHash <덤프> -Algorithm SHA256).Hash.ToLower()`가 `.sha256`의 값과 같음. 목차는 Git Bash에서 `docker run --rm -i public.ecr.aws/docker/library/postgres:17 pg_restore --list < naeil-final.dump`로 출력되면 정상). 필요하면 새 DB에서 `migrate-db.sh dump`로 새 덤프를 한 번 더 만들어 둔다 | 해시 일치, 목차 출력 |
| 사용자 | 옛 계정 창에서 삭제 대상을 확인한다: `tf plan -destroy` | 삭제 대상이 옛 계정 리소스만(약 50여 개) |
| 사용자 | `tf destroy`. 이미지·배포 버킷은 `force_destroy`, ECR은 `force_delete`라 내용이 함께 지워진다. OIDC 공급자(옛 계정에서는 Terraform이 만든 것)·CloudFront·RDS도 지워진다. 옛 계정에서 다른 곳이 그 OIDC 공급자를 쓰지 않는지 먼저 확인한다(`aws iam list-open-id-connect-providers`와 다른 역할의 신뢰 정책) | 옛 계정에 `naeil-dev-*` 리소스가 없음 |
| 사용자 | Terraform 밖에서 만든 것을 지운다: 옛 계정의 팀 로컬용 IAM 사용자·액세스 키, 콘솔에서 만든 알람·예산, 4-12에서 지우지 못한 임시 정책, 남은 ECR 이미지(destroy가 지움) | 콘솔 확인 |
| 사용자 | 옛 상태 백업 파일(`D:\backup\naeil-dev-old.tfstate`), PC의 덤프·`naeil-migration` 폴더를 지운다 | |

- 이관 뒤 평소의 Terraform 작업은 공통 절의 새 창 설정(블록 A·B)을 한 뒤 `tf ...`로 실행한다(새 계정의 `attach_custom_domain`은 `true`가 평소 값이다). `*.auto.tfvars`는 모든 workspace에 적용되므로 이 값들을 파일에 두지 않는다.
- **새 계정은 공용 계정이다. 새 계정에서 `destroy`·`-replace`·`-target`을 쓸 때는 반드시 `TF_WORKSPACE=naeil-new`와 `TF_VAR_allowed_account_id`(새 계정)가 설정된 창에서, 실행 전 `tf`가 보여 주는 workspace와 계정 끝자리, plan의 삭제 대상이 `naeil-dev-*` 리소스뿐인지 확인한다.** 다른 팀(ipgo, glowship 등) 리소스·IAM 사용자·OIDC 공급자는 콘솔과 CLI로도 만지지 않는다. 새 계정에서 지워야 할 것이 Terraform 밖에 있으면(예: 이미지 전용 IAM 사용자) 이름이 우리 것인지 확인하고 하나씩 지운다.
- 문서(`deploy-dev.md`, 아키텍처 다이어그램 §5)의 계정 설명을 바꿔야 하는지 팀과 확인한다. 이관 결정을 ADR로 남길지는 사용자가 정한다.

## 자주 막히는 곳

| 증상 | 원인·해결 |
|---|---|
| `tf`가 "중단"을 출력 | 창의 workspace·계정이 맞지 않는다. 옛 창은 default·4640, 새 창은 naeil-new·2358이어야 한다. 창 설정을 다시 한다 |
| `allowed_account_ids` 오류 | 프로필이 `TF_VAR_allowed_account_id`와 다른 계정이다. `aws sts get-caller-identity`로 창의 계정을 확인한다 |
| `CNAMEAlreadyExists` | 같은 별칭이 다른 CloudFront 배포에 아직 붙어 있다. 옛 배포의 별칭 제거(4-7)가 반영될 때까지 기다린다 |
| 인증서 검증 대기가 길다 | 검증 CNAME이 틀렸다. `nslookup -type=CNAME <이름>`으로 값이 `value`와 같은지 본다. 72시간이 지나면 실패하니 새 창에서 `tf apply -replace=aws_acm_certificate.cloudfront -var attach_custom_domain=false`로 다시 만들고 CNAME을 새로 넣는다(`deploy-dev.md` 도메인 연결 참고) |
| `migrate-db.sh restore`가 "원본 RDS와 같습니다"라며 거부 | 옛 서버에서 실행했거나 `.env`가 옛 DB를 가리킨다. 중단하고 새 서버 세션인지(계정 끝자리 2358) 확인한다 |
| `restore`가 "EXPECT_DB_HOST와 다릅니다"라며 거부 | 서버의 `.env`·`DB_URL`이 새 RDS가 아니다. 새 창 `tf output -raw db_url`의 호스트와 비교한다 |
| `restore`가 "대상 DB에 데이터가 있습니다"라며 거부 | 1차 복원 뒤라면 정상이다. 대상 호스트가 새 RDS가 맞는지 확인한 뒤 최종 복원에서만 `FORCE=1`을 붙인다 |
| `restore`가 "덤프에 없는 테이블이 있습니다"라며 거부 | 새 환경이 옛 환경보다 새 커밋으로 떠서 Flyway가 테이블을 더 만들었다. 3-1의 커밋으로 맞춘다 |
| `restore`가 backend 컨테이너가 실행 중이라며 멈춤 | `cd /opt/naeil-dev/backend` 후 `sudo docker compose stop backend`(복원 중 쓰기가 섞이지 않게 하는 안전장치) |
| 복원 뒤 행 수 경고 | 1차는 옛 backend가 쓰는 중이라 정상일 수 있다. 최종(backend 중지 후)에서 다르면 덤프를 새로 만들어 다시 복원한다 |
| SSM 세션이 안 열림 | 서버를 만든 직후 몇 분은 SSM에 나타나지 않는다. `aws ssm describe-instance-information --query 'InstanceInformationList[].InstanceId'`로 확인 |
| 서버에서 `aws s3 cp`가 `Could not connect to the endpoint` | `export AWS_DEFAULT_REGION=ap-northeast-2`를 빠뜨렸다 |
