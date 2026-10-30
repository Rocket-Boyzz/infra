# 로컬 테스트 (ROC-167)

팀원이 자기 PC에서 서비스를 띄워 테스트하는 방법이다. 무엇을 로컬에서 띄우고 어떤 DB를 쓰는지에 따라 세 가지로 나눈다. 앱별 실행 방법의 원본은 각 앱 레포 README다.

| 방식 | 로컬에서 띄우는 것 | DB | AWS dev가 켜져 있어야 하나 | 맞는 용도 |
|---|---|---|---|---|
| **A. 완전 로컬** | backend, frontend, (ai) | 로컬 PostgreSQL 컨테이너 | 아니요 (dev 데이터를 받을 때만 잠깐) | 평소 기능 개발, 스키마를 바꾸는 작업, 이미지 업로드 |
| **B. 로컬 backend + dev DB** | backend, (frontend) | dev RDS (SSM 터널) | backend EC2·RDS | dev에 넣은 실제 데이터로 backend 코드 확인 |
| **C. 로컬 frontend + dev backend** | frontend | dev RDS (dev backend가 사용) | backend EC2·RDS (+ AI EC2) | 배포된 backend에 붙여 화면 확인. **지금은 frontend 설정 변경이 필요** |

- 처음이면 A를 쓴다. B·C는 팀이 함께 쓰는 dev 데이터를 읽고 바꾼다.
- B와 dev DB 접근 준비(AWS CLI, Session Manager 플러그인, `aws login`, IAM 그룹)는 [dev-data-access.md](dev-data-access.md)에 있다.
- dev 서버를 꺼 두는 시간이 있다. B·C 전에 backend EC2와 RDS가 켜져 있는지 관리자에게 확인한다. 켜져 있어도 `TargetNotConnected`가 나면 backend EC2가 꺼진 것이다.

## 준비물

| 앱 | 필요한 것 | 실행 방법 |
|---|---|---|
| backend | Java 21, Docker | backend 레포 README "실행" (`docker compose up -d` → `.\gradlew.bat bootRun`) |
| frontend | Node.js | frontend 레포 README "실행" (`npm ci` → `.env.local` → `npm run dev`) |
| ai | uv | ai 레포 README "실행" (`uv sync` → `uv run uvicorn app.main:app --reload`) |

## A. 완전 로컬

1. backend 레포 README대로 로컬 PostgreSQL과 backend를 띄운다. backend가 시작할 때 Flyway가 테이블을 만든다.
2. 상품 이미지를 dev와 같게 보려면 backend `.env`에 `IMAGE_PUBLIC_BASE_URL=https://d2tscbz6fe3u93.cloudfront.net`을 넣는다. 로컬 DB의 이미지 경로가 dev CloudFront 주소로 나간다. 새로 올리는 이미지는 `STORAGE_TYPE=local`이면 PC의 `build/local-storage`에 저장된다.
3. frontend 레포 README대로 띄운다. 프록시 기본값이 `http://localhost:8080`이라 따로 설정할 것이 없다.

### dev 상품 데이터를 로컬 DB로 옮기기

로컬 DB는 처음에 비어 있다. dev에 넣은 상품 카탈로그(category 49 · productImage 413 · product 413, 2026-10-30 기준)를 그대로 쓰려면 CSV로 받아 넣는다. 사용자·주문 같은 다른 테이블은 옮기지 않는다.

1. **받기** — SSM 터널을 연 상태에서([dev-data-access.md](dev-data-access.md) "DB 접속" 1단계), infra 레포 루트에서 실행한다. 조회용 계정 `naeil_reader`를 쓴다.

   ```powershell
   $env:PGPASSWORD = aws ssm get-parameter --region ap-northeast-2 --with-decryption --name /naeil-dev/db/naeil_reader/password --query Parameter.Value --output text
   New-Item -ItemType Directory -Force .\local-data | Out-Null
   docker run --rm -e PGPASSWORD -v "${PWD}\local-data:/data" -v "${PWD}\scripts:/s:ro" postgres:17 psql "host=host.docker.internal port=15432 dbname=naeil user=naeil_reader sslmode=require" -f /s/dev-catalog-export.sql
   Remove-Item Env:\PGPASSWORD
   ```

   `COPY 49`, `COPY 413`, `COPY 413`이 나오면 `local-data`에 CSV 3개가 생긴다. 이 폴더는 git에 올리지 않는다(`.gitignore`).

2. **넣기** — backend를 한 번 띄워 테이블이 만들어진 로컬 DB에, backend 레포 폴더에서 실행한다. `<infra>`는 infra 레포 경로다.

   ```powershell
   Copy-Item <infra>\scripts\local-catalog-import.sql <infra>\local-data\
   docker compose cp <infra>\local-data postgres:/data
   docker compose exec -T postgres psql -U <DB_USERNAME> -d <DB_NAME> -f /data/local-catalog-import.sql
   ```

   `<DB_USERNAME>`·`<DB_NAME>`은 backend `.env` 값이다. 마지막에 `category 49 · productImage 413 · product 413`이 나오면 된다. 한 트랜잭션이라 실패하면 아무것도 들어가지 않는다. 다시 넣으려면 `docker compose down -v`로 DB를 비우고 backend를 다시 띄운 뒤 넣는다.

- PowerShell에서 `psql -c '... "productImage" ...'`처럼 명령 안에 큰따옴표가 있는 SQL을 쓰면 Windows PowerShell 5.1이 따옴표를 지워 `relation "productimage" does not exist`가 난다. SQL은 위처럼 파일(`-f`)로 넘긴다.
- 조회용 계정은 시퀀스 권한이 없어 `pg_dump`가 `permission denied for sequence category_id_seq`로 실패한다. 그래서 CSV로 받고, 넣을 때 시퀀스를 맞춘다.

## B. 로컬 backend + dev DB

1. SSM 터널을 연다([dev-data-access.md](dev-data-access.md) "DB 접속" 1단계). `localhost:15432`가 dev RDS다.
2. backend 레포 폴더의 PowerShell에서 접속 정보를 환경변수로 넣고 실행한다. 환경변수는 `.env`보다 우선하므로 `.env`를 고치지 않아도 된다. 창을 닫으면 사라진다.

   ```powershell
   $env:DB_URL = 'jdbc:postgresql://localhost:15432/naeil?sslmode=require'
   $env:DB_USERNAME = 'naeil_reader'   # 데이터를 바꾸는 기능을 확인할 때만 naeil_loader
   $env:DB_PASSWORD = aws ssm get-parameter --region ap-northeast-2 --with-decryption --name "/naeil-dev/db/$env:DB_USERNAME/password" --query Parameter.Value --output text
   $env:IMAGE_PUBLIC_BASE_URL = 'https://d2tscbz6fe3u93.cloudfront.net'
   .\gradlew.bat bootRun
   ```

   `JWT_SECRET` 같은 나머지 값은 `.env` 것을 그대로 쓴다.

3. 로그에 `Successfully validated N migrations`, `Schema "public" is up to date`가 나오고 `http://localhost:8080/actuator/health`가 `UP`이면 된다.

주의할 것
- **새 마이그레이션이 있으면 뜨지 않는다.** 로컬 브랜치에 dev보다 새 Flyway 파일(예: V5)이 있으면 `permission denied for schema public`으로 시작이 실패한다. 개발 중인 스키마가 공용 dev DB에 들어가지 않게 막혀 있는 것이다(Flyway 기록도 바뀌지 않음). 스키마를 바꾸는 작업은 A로 한다.
- **dev 데이터는 팀이 같이 쓴다.** `naeil_loader`로 가입·주문·리뷰를 만들면 dev 서비스와 다른 팀원에게 그대로 보인다. 확인이 끝나면 만든 데이터를 지운다. 계정 테이블(`operator`, `company`, `consumer`, `consumerIdentity`)은 건드리지 않는다.
- **이미지 업로드는 하지 않는다.** `STORAGE_TYPE=local`이면 파일은 내 PC에만 저장되고 DB 행은 dev에 남아, 다른 사람에게는 깨진 이미지가 된다. 이미지 업로드는 A로 확인한다.
- **마스터 계정(`naeil_app`)은 쓰지 않는다.**
- 터널 창을 닫으면 backend의 DB 연결이 끊긴다.

## C. 로컬 frontend + dev backend

dev backend(`https://d2tscbz6fe3u93.cloudfront.net/api/...`)에 로컬 frontend를 붙이는 방식이다. **지금 frontend develop 설정으로는 동작하지 않는다**(2026-10-30 확인).

- frontend `.env.local`에 `VITE_DEV_API_PROXY_TARGET=https://d2tscbz6fe3u93.cloudfront.net`을 넣으면 API 요청이 502가 나고, 개발 서버 로그에 `ERR_TLS_CERT_ALTNAME_INVALID ... Host: localhost.`가 찍힌다. 개발 서버 프록시가 Host 헤더를 `localhost`로 보내는데 CloudFront는 자기 도메인이 아니면 받지 않는다.
- `VITE_API_BASE_URL`에 dev 주소를 넣는 방법도 backend에 CORS 설정이 없어 브라우저에서 막힌다.
- frontend `vite.config.ts`의 `/api` 프록시에 `changeOrigin: true`를 넣으면 동작하는 것을 임시 복사본으로 확인했다(dev backend가 401·`INVALID_CREDENTIALS`로 응답). frontend 레포에 반영되면 위 한 줄 설정으로 쓸 수 있다.
- 그 전까지 배포된 화면 확인은 브라우저로 `https://d2tscbz6fe3u93.cloudfront.net`을 연다.

## 문제 해결

| 증상 | 확인할 것 |
|---|---|
| backend 시작 때 `'url' must start with "jdbc"` | `DB_URL`이 비어 있음. A는 `.env`, B는 환경변수 |
| B에서 `Connection refused` (localhost:15432) | 터널이 닫힘. 터널 창을 다시 연다 |
| B에서 `permission denied for schema public` | 로컬에 dev보다 새 마이그레이션이 있음. A로 확인 |
| B에서 `password authentication failed` | 계정 이름과 비밀번호 파라미터가 서로 다른 계정 |
| 넣기에서 `duplicate key value` | 로컬 DB에 이미 데이터가 있음. `docker compose down -v` 후 다시 |
| 넣기에서 `relation "category" does not exist` | backend를 한 번도 안 띄워 테이블이 없음 |
| C에서 API가 502 | 위 C 절. frontend 설정 변경 전에는 동작하지 않음 |
| `NoRegion` | 명령에 `--region ap-northeast-2` 또는 `$env:AWS_REGION = 'ap-northeast-2'` |
