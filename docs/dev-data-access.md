# dev DB·S3 팀원 접근 (ROC-166)

팀원이 로컬 PC에서 dev 환경의 DB(RDS PostgreSQL)와 상품 이미지(S3)를 쓰는 방법이다. 로컬 backend를 dev DB에 붙이거나 dev 데이터를 로컬 DB로 옮기는 방법은 [local-testing.md](local-testing.md)에 있다.

- DB는 인터넷에 열려 있지 않다. backend EC2를 거치는 **SSM 포트 포워딩**으로 PC의 `localhost:15432`를 RDS에 연결한다. SSH 키와 보안 그룹 변경은 필요 없다.
- 이미지는 S3 이미지 버킷의 `product-images/` 아래만 쓴다. 보기는 CloudFront 주소로 누구나 된다.
- 권한은 IAM 그룹 `naeil-dev-data-team`과 용도별 DB 계정으로 나눈다. 관리자 계정과 backend용 마스터 DB 계정(`naeil_app`)은 나눠 쓰지 않는다.

```
내 PC ──(AWS CLI · SSM 포트 포워딩)──▶ backend EC2 ──5432──▶ RDS (프라이빗)
내 PC ──(AWS CLI)──▶ S3 이미지 버킷 product-images/  ──▶ CloudFront /product-images/... (보기)
```

## 권한 구성

| 대상 | 내용 |
|---|---|
| IAM 그룹 `naeil-dev-data-team` | backend EC2로 **포트 포워딩 세션만** 열기(셸 세션 불가), 자기 세션 종료, DB 계정 비밀번호 파라미터 읽기, 이미지 버킷 `product-images/` 목록·읽기·쓰기·삭제, 자기 콘솔 비밀번호 변경 |
| DB `naeil_reader` | 모든 테이블 조회 |
| DB `naeil_loader` | 앱 테이블 조회·넣기·고치기·지우기. 테이블 구조 변경과 `flyway_schema_history` 수정은 불가 |
| 비밀번호 | Terraform이 만들어 Parameter Store에 둔다: `/naeil-dev/db/naeil_reader/password`, `/naeil-dev/db/naeil_loader/password` |

테이블 구조는 backend의 Flyway 마이그레이션만 바꾼다. DB에서 직접 바꾸면 backend가 시작할 때 스키마 검증에 걸려 뜨지 않는다.

## 처음 한 번: 관리자

1. **AWS 적용**: `terraform -chdir=terraform/dev apply` (IAM 그룹·정책, DB 계정 비밀번호 파라미터)
2. **DB 계정 만들기**: 아래 "DB 접속" 1~2단계로 터널을 연 뒤, 마스터 계정으로 `scripts/dev-db-roles.sql`을 한 번 실행한다. 다시 실행해도 된다(비밀번호·권한만 다시 맞춤).

```powershell
# 비밀번호는 화면에 출력하지 않고 환경변수로만 넘긴다.
$env:NAEIL_READER_PASSWORD = aws ssm get-parameter --region ap-northeast-2 --with-decryption --name /naeil-dev/db/naeil_reader/password --query Parameter.Value --output text
$env:NAEIL_LOADER_PASSWORD = aws ssm get-parameter --region ap-northeast-2 --with-decryption --name /naeil-dev/db/naeil_loader/password --query Parameter.Value --output text
$env:PGPASSWORD = terraform -chdir=terraform/dev output -raw db_password
psql "host=localhost port=15432 dbname=naeil user=naeil_app sslmode=require" -f scripts/dev-db-roles.sql
```

3. **팀원 추가**: IAM 콘솔 → 사용자 생성 → 콘솔 액세스(첫 로그인 때 비밀번호 변경) → 그룹 `naeil-dev-data-team`에 추가. 사용자에게 MFA를 등록하게 한다. AWS 계정 ID와 로그인 주소(`https://<계정ID>.signin.aws.amazon.com/console`)를 알려 준다.

## 처음 한 번: 팀원

1. AWS CLI v2와 Session Manager 플러그인 설치
   ```powershell
   winget install -e --id Amazon.AWSCLI
   winget install -e --id Amazon.SessionManagerPlugin
   ```
2. 로그인: `aws login --region ap-northeast-2` → 브라우저에서 받은 IAM 사용자로 로그인·승인
3. 확인: `aws sts get-caller-identity`에 내 사용자 이름이 나오면 된다.
4. DB 클라이언트: DBeaver, DataGrip, psql 중 편한 것

## DB 접속

dev 서버를 꺼 두는 시간이 있다. 접속 전에 backend EC2와 RDS가 켜져 있어야 한다(관리자에게 요청).

1. 터널 열기 (창을 열어 둔 동안만 연결됨)
   ```powershell
   aws ssm start-session --region ap-northeast-2 --target i-0a35d6e51d0db4a4a --document-name AWS-StartPortForwardingSessionToRemoteHost --parameters host=naeil-dev-db.c3suq0kk6h7e.ap-northeast-2.rds.amazonaws.com,portNumber=5432,localPortNumber=15432
   ```
   `Waiting for connections...`가 나오면 준비된 것이다.
2. 비밀번호 확인 (적재용이면 `naeil_loader`)
   ```powershell
   aws ssm get-parameter --region ap-northeast-2 --with-decryption --name /naeil-dev/db/naeil_reader/password --query Parameter.Value --output text
   ```
3. DB 클라이언트 접속 정보

   | 항목 | 값 |
   |---|---|
   | 호스트 | `localhost` |
   | 포트 | `15432` |
   | DB | `naeil` |
   | 사용자 | `naeil_reader` 또는 `naeil_loader` |
   | SSL | `require` |

4. 끝나면 터널 창에서 Ctrl+C

## 데이터 넣기 (naeil_loader)

- 넣는 순서: `category` → `productImage` → `product` (외래 키 순서)
- 기존 상품: `productType = 'existing'`, `companyId` 비움, 이미지는 `imageType = 'internal'`
- 이미지 `storageKey`는 S3 경로와 같게 `product-images/<UUID>.<확장자>`. 화면 주소는 `https://d2tscbz6fe3u93.cloudfront.net/<storageKey>`
- 큰 작업은 트랜잭션(`BEGIN` … `COMMIT`)으로 묶고, 먼저 로컬 PostgreSQL에 같은 SQL을 넣어 본다.
- 2026-10-30 전처리 데이터(카테고리 49, 이미지 413, 상품 413)가 이미 들어가 있다. 같은 id로 다시 넣으면 중복 오류가 난다.

## 이미지 (S3)

```powershell
# 목록
aws s3 ls s3://naeil-dev-images-775f66c004ef736927d9019a30/product-images/ --region ap-northeast-2
# 폴더째 올리기 (같은 이름은 덮어씀, 확장자로 Content-Type 자동)
aws s3 sync .\product-images s3://naeil-dev-images-775f66c004ef736927d9019a30/product-images/ --region ap-northeast-2 --cache-control "public, max-age=31536000, immutable"
```

- `product-images/` 밖에는 쓸 수 없다. 다른 경로에 올리면 화면에서도 403이 난다.
- 이미지 키에 매번 새 UUID를 쓴다. 같은 키에 다른 그림을 덮어쓰면 CloudFront 캐시 때문에 한동안 예전 그림이 보인다.
- 허용 형식: jpeg, png, webp

## 문제 해결

| 증상 | 확인할 것 |
|---|---|
| `SessionManagerPlugin is not found` | Session Manager 플러그인 설치 후 터미널을 새로 연다 |
| `TargetNotConnected` | backend EC2가 꺼져 있다. 관리자에게 켜 달라고 요청 |
| 터널은 열렸는데 DB 접속이 안 됨 | RDS가 꺼져 있거나(중지 7일 뒤 자동 시작) SSL이 `require`가 아님 |
| `AccessDeniedException` (start-session) | `--document-name AWS-StartPortForwardingSessionToRemoteHost`를 빠뜨림. 셸 세션은 막혀 있다 |
| `permission denied for table ...` | 조회용 계정으로 쓰려 함. 적재는 `naeil_loader` |
| S3 `AccessDenied` | `product-images/` 밖 경로이거나, 그룹에 아직 안 들어감 |
| `NoRegion: You must specify a region` | 명령에 `--region ap-northeast-2`를 붙이거나, 터미널에서 `$env:AWS_REGION = 'ap-northeast-2'`를 먼저 실행 |
