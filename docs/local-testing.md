# 로컬 테스트 (ROC-167)

내 PC에서 frontend·backend·ai를 띄워 테스트하는 방법이다. 아래 **따라하기**는 dev 환경에 들어 있는 실제 상품(DB)과 상품 사진(S3)으로 화면까지 확인하는 순서이고, 명령을 복사해 붙여 넣으면 된다. 화면은 모두 2026-10-30에 실제로 실행하며 찍었다.

PowerShell 창을 **4개** 띄워 두고 테스트한다. 테스트하는 동안 4개 모두 닫지 않는다.

| 창 | 하는 일 | 주소 |
|---|---|---|
| 창 1 · DB 터널 | dev DB로 가는 통로 | `localhost:15432` |
| 창 2 · backend | API 서버 | `localhost:8080` |
| 창 3 · ai | AI 서버 | `localhost:8000` |
| 창 4 · frontend | 화면 (브라우저로 연다) | `localhost:5173` |

브라우저 → frontend(5173) → backend(8080) → 창 1 터널 → dev DB 순서로 이어진다. 상품 사진은 브라우저가 dev 사진 주소(CloudFront)에서 바로 받는다.

다른 방식(로컬 DB만 쓰기, 배포된 dev backend에 붙이기)은 아래 [다른 방식](#다른-방식)에 있다.

## 시작 전에 받아 둘 것

- **AWS 로그인 계정**: 관리자에게 요청한다. 계정은 IAM 그룹 `naeil-dev-data-team`에 들어 있어야 한다([dev-data-access.md](dev-data-access.md)).
- **backend `.env` 값**: backend 레포 README대로 만들고, 소셜 로그인 키는 팀에서 받는다.
- **소셜 로그인 클라이언트 ID 3개**(카카오·네이버·Google): frontend `.env.local`에 넣는다. backend `.env`의 `*_CLIENT_ID`와 같은 값이다.
- **dev 서버가 켜져 있는지**: backend EC2와 DB는 꺼 두는 시간이 있다. 테스트 전에 관리자에게 확인한다.

## 따라하기

### 1. 도구가 설치돼 있는지 확인 (처음 한 번)

PowerShell(또는 Windows 터미널)에 붙여 넣는다. 줄마다 버전이 나오면 설치된 것이다. Java는 21, Node는 24(frontend README 기준)여야 한다.

```powershell
git --version
java --version
node -v
uv --version
docker --version
aws --version
session-manager-plugin --version
```

![7개 도구의 버전이 출력된 창](images/local-testing/01-tools.png)

없는 것만 설치하고 **PowerShell을 새로 연 뒤** 다시 확인한다. Docker Desktop은 설치 후 한 번 실행해 둔다.

```powershell
winget install -e --id Git.Git
winget install -e --id Amazon.Corretto.21.JDK
winget install -e --id OpenJS.NodeJS.LTS
winget install -e --id astral-sh.uv
winget install -e --id Docker.DockerDesktop
winget install -e --id Amazon.AWSCLI
winget install -e --id Amazon.SessionManagerPlugin
```

### 2. AWS에 로그인 (처음 한 번, 로그인이 풀리면 다시)

브라우저가 열리면 받은 계정으로 로그인하고 "허용"을 누른다.

```powershell
aws login --region ap-northeast-2
```

로그인됐는지 확인한다. 마지막에 내 사용자 이름이 나오면 된다.

```powershell
aws sts get-caller-identity --region ap-northeast-2 --query Arn --output text
```

![arn ... user/사용자 이름이 출력된 창](images/local-testing/02-aws-login.png)

`NoRegion` 오류가 나면 명령에 `--region ap-northeast-2`가 빠진 것이다. 이 문서의 명령은 모두 붙어 있다.

### 3. 코드 받기

세 레포를 같은 폴더에 받는다. 예시는 `D:\workspace`다. 이미 받았다면 각 폴더에서 `git pull`만 한다.

```powershell
cd D:\workspace
git clone -b develop https://github.com/Rocket-Boyzz/backend.git
git clone -b develop https://github.com/Rocket-Boyzz/frontend.git
git clone -b develop https://github.com/Rocket-Boyzz/ai.git
```

### 4. 설정 파일 두 개 (처음 한 번)

- **backend `.env`**: backend README대로 만든다. DB 접속은 6단계에서 창에만 넣으므로 README 값 그대로 둔다.
- **frontend `.env.local`**: frontend 폴더에 만들고 아래처럼 쓴다. `<…>`에는 받은 클라이언트 ID를 넣는다.

```
VITE_API_BASE_URL=
VITE_DEV_AUTH_MOCK=
VITE_OAUTH_KAKAO_CLIENT_ID=<카카오 클라이언트 ID>
VITE_OAUTH_NAVER_CLIENT_ID=<네이버 클라이언트 ID>
VITE_OAUTH_GOOGLE_CLIENT_ID=<Google 클라이언트 ID>
```

> **제일 많이 틀리는 곳:** `VITE_API_BASE_URL`은 **비워 둔다.** `http://localhost:8080/api/v1`을 넣으면 주소가 `/api/v1/api/v1`로 두 번 붙고, 다른 출처라 브라우저가 막아(backend에 CORS 설정 없음) 로그인을 포함한 모든 기능이 안 된다.

클라이언트 ID가 비어 있으면 로그인 버튼을 눌렀을 때 "준비 중이에요"가 나온다. 두 파일은 git에 올라가지 않는다.

### 5. 창 1 · DB 터널 (테스트할 때마다, 닫지 않기)

새 PowerShell 창에 붙여 넣는다. 내 PC의 `15432` 포트가 dev DB로 이어진다.

```powershell
aws ssm start-session --region ap-northeast-2 --target i-0a35d6e51d0db4a4a --document-name AWS-StartPortForwardingSessionToRemoteHost --parameters host=naeil-dev-db.c3suq0kk6h7e.ap-northeast-2.rds.amazonaws.com,portNumber=5432,localPortNumber=15432
```

`Waiting for connections...`가 나오면 성공이다. 이 창은 그대로 두고 다음 단계는 새 창에서 한다.

![Waiting for connections 가 나온 터널 창](images/local-testing/05-tunnel.png)

`TargetNotConnected`가 나오면 dev 서버가 꺼져 있는 것이다. 관리자에게 켜 달라고 요청한다.

### 6. 창 2 · backend (테스트할 때마다, 닫지 않기)

새 PowerShell 창에 붙여 넣는다. 이 창에서만 dev DB를 쓰도록 접속 정보를 넣는다. `.env`는 고치지 않는다(환경변수가 `.env`보다 우선한다). 비밀번호는 화면에 나오지 않는다.

```powershell
cd D:\workspace\backend
$env:DB_URL = 'jdbc:postgresql://localhost:15432/naeil?sslmode=require'
$env:DB_USERNAME = 'naeil_loader'
$env:DB_PASSWORD = aws ssm get-parameter --region ap-northeast-2 --with-decryption --name /naeil-dev/db/naeil_loader/password --query Parameter.Value --output text
$env:IMAGE_PUBLIC_BASE_URL = 'https://d2tscbz6fe3u93.cloudfront.net'
.\gradlew.bat bootRun
```

![접속 정보 4줄을 입력한 창](images/local-testing/06-backend-env.png)

`Started RocketApplication`이 나오면 성공이다.

![Started RocketApplication 이 나온 backend 창](images/local-testing/06-backend-started.png)

- 맨 아래가 `80% EXECUTING`에서 멈춰 있어도 정상이다. 서버가 켜져 있는 동안 계속 그렇게 보인다. 일부 한글 로그가 깨져 보이는 것도 동작과는 관계없다.
- **계정 고르기:** 화면에서 로그인·장바구니·구매까지 해 보려면 `naeil_loader`(위 명령). 보기만 할 거라면 두 곳의 `naeil_loader`를 `naeil_reader`로 바꾼다. 이때는 처음 로그인(가입)이 안 된다.

### 7. 창 3 · ai (테스트할 때마다, 닫지 않기)

```powershell
cd D:\workspace\ai
uv sync
uv run uvicorn app.main:app --port 8000
```

`Application startup complete.`가 나오면 성공이다.

![Application startup complete 가 나온 ai 창](images/local-testing/07-ai.png)

### 8. 창 4 · frontend (테스트할 때마다, 닫지 않기)

처음 한 번은 `npm ci`로 패키지를 설치한다. 다음부터는 `npm run dev`만 한다.

```powershell
cd D:\workspace\frontend
npm ci
npm run dev
```

`Local: http://localhost:5173/`이 나오면 성공이다.

![VITE ready, Local http://localhost:5173 이 나온 창](images/local-testing/08-frontend.png)

### 9. 브라우저로 확인

Chrome이나 Edge에서 `http://localhost:5173`을 연다.

| ① 첫 화면 → "가상 쇼핑 시작하기" | ② 카카오로 로그인 (처음이면 닉네임·연령대·성별 입력) |
|---|---|
| ![첫 화면](images/local-testing/09-landing.jpg) | ![로그인 화면](images/local-testing/09-login.jpg) |
| **③ 위 메뉴 "장보기": dev DB 상품과 사진이 보이면 성공** | **④ 상품을 누르면 상세 화면** |
| ![장보기 화면](images/local-testing/09-shop.jpg) | ![상품 상세](images/local-testing/09-product.jpg) |

지금은 이렇게 보이는 게 정상이다: 홈은 "화면 준비 중", 상세의 "분류"와 "상품 설명"은 빈칸, 검색은 결과 0개(검색은 상품의 `keywords`만 보는데 dev 상품 데이터에 아직 없음).

네이버 로그인은 지금 안 될 수 있다. 카카오나 Google을 쓴다([안 될 때](#안-될-때)).

### 끝낼 때

창 4 → 3 → 2 → 1 순서로 각 창에서 `Ctrl + C`를 누르고 닫는다. 다음에는 5단계부터 하면 된다.

> **dev DB는 팀 전체가 같이 쓴다.** 로그인하면 내 소비자 계정이 생기고, 장바구니·구매·조회 기록도 dev DB에 남아 다른 팀원과 dev 서비스에서 보인다. 계정 테이블(`operator`, `company`, `consumer`, `consumerIdentity`)은 DB 클라이언트로 직접 고치지 않는다. 이미지 업로드는 내 PC에만 저장되고 DB 행은 dev에 남아 다른 사람에게 깨진 이미지가 되므로, 업로드 테스트는 아래 A로 한다.

## 다른 방식

| 방식 | 로컬에서 띄우는 것 | DB | AWS dev가 켜져 있어야 하나 | 맞는 용도 |
|---|---|---|---|---|
| **따라하기 (위)** | frontend, backend, ai | dev RDS (터널) | backend EC2·RDS | dev의 실제 데이터로 화면·API 확인 |
| **A. 완전 로컬** | frontend, backend, (ai) | 로컬 PostgreSQL 컨테이너 | 아니요 (dev 데이터를 받을 때만 잠깐) | 평소 기능 개발, DB 구조를 바꾸는 작업, 이미지 업로드 |
| **C. 로컬 frontend + dev backend** | frontend | dev RDS (배포된 backend가 사용) | backend EC2·RDS (+AI EC2) | 배포된 backend에 화면 붙여 보기. **지금은 frontend 설정 변경이 필요** |

### A. 완전 로컬

1. backend 레포 README대로 로컬 PostgreSQL과 backend를 띄운다(`docker compose up -d` → `.\gradlew.bat bootRun`). 시작할 때 Flyway가 테이블을 만든다.
2. 상품 사진을 dev와 같게 보려면 backend `.env`에 `IMAGE_PUBLIC_BASE_URL=https://d2tscbz6fe3u93.cloudfront.net`을 넣는다. 새로 올리는 이미지는 `STORAGE_TYPE=local`이면 PC의 `build/local-storage`에 저장된다.
3. ai, frontend는 위 7·8단계와 같다.

로컬 DB는 처음에 비어 있다. dev에 넣은 상품 카탈로그(category 49 · productImage 413 · product 413, 2026-10-30 기준)를 쓰려면 CSV로 받아 넣는다. 사용자·주문 같은 다른 테이블은 옮기지 않는다.

**받기**: 터널(5단계)을 연 상태에서 infra 레포 루트에서 실행한다. 조회용 계정 `naeil_reader`를 쓴다.

```powershell
$env:PGPASSWORD = aws ssm get-parameter --region ap-northeast-2 --with-decryption --name /naeil-dev/db/naeil_reader/password --query Parameter.Value --output text
New-Item -ItemType Directory -Force .\local-data | Out-Null
docker run --rm -e PGPASSWORD -v "${PWD}\local-data:/data" -v "${PWD}\scripts:/s:ro" postgres:17 psql "host=host.docker.internal port=15432 dbname=naeil user=naeil_reader sslmode=require" -f /s/dev-catalog-export.sql
Remove-Item Env:\PGPASSWORD
```

`COPY 49`, `COPY 413`, `COPY 413`이 나오면 `local-data`에 CSV 3개가 생긴다. 이 폴더는 git에 올리지 않는다(`.gitignore`).

**넣기**: backend를 한 번 띄워 테이블이 만들어진 빈 로컬 DB에, backend 레포 폴더에서 실행한다. `<infra>`는 infra 레포 경로다.

```powershell
Copy-Item <infra>\scripts\local-catalog-import.sql <infra>\local-data\
docker compose cp <infra>\local-data postgres:/data
docker compose exec -T postgres psql -U <DB_USERNAME> -d <DB_NAME> -f /data/local-catalog-import.sql
```

`<DB_USERNAME>`·`<DB_NAME>`은 backend `.env` 값이다. 마지막에 `category 49 · productImage 413 · product 413`이 나오면 된다. 한 트랜잭션이라 실패하면 아무것도 들어가지 않는다. 다시 넣으려면 `docker compose down -v`로 DB를 비우고 backend를 다시 띄운 뒤 넣는다.

- SQL은 파일(`-f`)로 넘긴다. Windows PowerShell 5.1은 명령 안의 큰따옴표를 지워 `psql -c '... "productImage" ...'`가 `relation "productimage" does not exist`로 실패한다.
- 조회용 계정은 시퀀스 권한이 없어 `pg_dump`가 `permission denied for sequence category_id_seq`로 실패한다. 그래서 CSV로 받고, 넣을 때 시퀀스를 맞춘다.

### C. 로컬 frontend + 배포된 dev backend

배포된 dev backend(`https://d2tscbz6fe3u93.cloudfront.net/api/...`)에 로컬 frontend를 붙이는 방식이다. **지금 frontend develop 설정으로는 동작하지 않는다**(2026-10-30 확인).

- `.env.local`에 `VITE_DEV_API_PROXY_TARGET=https://d2tscbz6fe3u93.cloudfront.net`을 넣으면 API 요청이 502가 나고, 개발 서버 로그에 `ERR_TLS_CERT_ALTNAME_INVALID ... Host: localhost.`가 찍힌다. 개발 서버 프록시가 Host 헤더를 `localhost`로 보내는데 CloudFront는 자기 도메인이 아니면 받지 않는다.
- `VITE_API_BASE_URL`에 dev 주소를 넣는 방법도 backend에 CORS 설정이 없어 브라우저에서 막힌다.
- frontend `vite.config.ts`의 `/api` 프록시에 `changeOrigin: true`를 넣으면 동작하는 것을 임시 복사본으로 확인했다. frontend 레포에 반영되면 위 한 줄 설정으로 쓸 수 있다. 그 전까지 배포된 화면은 브라우저로 `https://d2tscbz6fe3u93.cloudfront.net`을 연다.

## 안 될 때

| 보이는 것 | 원인 | 할 일 |
|---|---|---|
| 로그인 버튼을 누르면 "준비 중이에요" | `.env.local`에 클라이언트 ID가 없음 | 4단계대로 넣고 창 4를 껐다 켠다 |
| 로그인해도 계속 로그인 화면, F12 콘솔에 `CORS`·`/api/v1/api/v1` | `VITE_API_BASE_URL`에 값이 들어 있음 | 비워 두고 창 4를 껐다 켠다 |
| 네이버 로그인 뒤 앱으로 돌아오지 않음 | 확인 중. 네이버 앱이 '개발 중' 상태면 등록된 아이디만 로그인된다 | 카카오·Google을 쓰거나 관리자에게 네이버 멤버 등록 요청 |
| `NoRegion` | 명령에 리전이 없음 | 명령 끝에 `--region ap-northeast-2` |
| 창 1에서 `TargetNotConnected` | dev 서버(backend EC2)가 꺼져 있음 | 관리자에게 켜 달라고 요청 |
| 창 1에서 `SessionManagerPlugin is not found` | 플러그인 미설치, 또는 설치 후 창을 새로 열지 않음 | 1단계 설치 후 PowerShell 새로 열기 |
| 창 2에서 `'url' must start with "jdbc"` | `DB_URL`이 비어 있음 | 6단계 명령을 같은 창에서 다시 |
| 창 2에서 `Connection refused` (15432) | 창 1이 닫혔음 | 5단계 다시 |
| 창 2에서 `password authentication failed` | 계정 이름과 비밀번호 줄의 계정이 다름 | 두 줄 모두 `naeil_loader`(또는 둘 다 `naeil_reader`) |
| 창 2에서 `permission denied for schema public` | 내 브랜치에 dev보다 새 Flyway 마이그레이션이 있음(공용 DB 보호로 막힘, Flyway 기록은 바뀌지 않음) | 그 작업은 A(로컬 DB)로 테스트 |
| 창 2에서 `Port 8080 was already in use` | backend가 이미 하나 떠 있음 | 다른 backend 창을 `Ctrl + C`로 끄기 |
| 장보기 사진이 안 나옴 | 창 2에 `IMAGE_PUBLIC_BASE_URL` 줄을 빠뜨림 | 6단계 다시 |
| A 넣기에서 `duplicate key value` | 로컬 DB에 이미 데이터가 있음 | `docker compose down -v` 후 다시 |
| A 넣기에서 `relation "category" does not exist` | backend를 한 번도 안 띄워 테이블이 없음 | backend를 한 번 띄운 뒤 넣기 |
| C에서 API가 502 | 위 C 절 | frontend 설정 변경 전에는 동작하지 않음 |

![클라이언트 ID가 비어 있을 때 보이는 문구](images/local-testing/trouble-client-id-missing.jpg)

## 확인한 버전

2026-10-30 backend `7b589c3`, frontend `9a74d32`, ai `6eb6016`(develop)으로 위 순서를 실제로 실행했다. 화면 캡처는 Windows 11 · Windows 터미널 · PowerShell 5.1에서 찍었다.
