-- dev DB 용도별 계정 (ROC-166). 마스터 계정(naeil_app)으로 한 번 실행한다. 다시 실행하면 비밀번호와 권한만 다시 맞춘다.
--   naeil_reader: 모든 테이블 조회
--   naeil_loader: 앱 테이블 조회·넣기·고치기·지우기. 테이블 구조 변경(CREATE·ALTER·DROP)과 Flyway 기록 수정은 할 수 없다.
-- 비밀번호는 Terraform이 만들어 Parameter Store(/naeil-dev/db/<계정>/password)에 둔 값을 환경변수로 넘긴다. 파일에 적지 않는다.
--   NAEIL_READER_PASSWORD, NAEIL_LOADER_PASSWORD
-- 실행 방법: docs/dev-data-access.md
\set ON_ERROR_STOP on
\getenv reader_password NAEIL_READER_PASSWORD
\getenv loader_password NAEIL_LOADER_PASSWORD

SELECT format('CREATE ROLE %I LOGIN', r) FROM unnest(ARRAY['naeil_reader', 'naeil_loader']) AS r
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) \gexec

-- RDS 마스터는 superuser가 아니어서 SUPERUSER 속성을 지정하면 거부된다. 속성은 CREATE ROLE 기본값(권한 없음)을 그대로 쓰고, 마지막 조회로 확인한다.
ALTER ROLE naeil_reader WITH LOGIN PASSWORD :'reader_password';
ALTER ROLE naeil_loader WITH LOGIN PASSWORD :'loader_password';

GRANT CONNECT ON DATABASE naeil TO naeil_reader, naeil_loader;
GRANT USAGE ON SCHEMA public TO naeil_reader, naeil_loader;
REVOKE CREATE ON SCHEMA public FROM naeil_reader, naeil_loader;

-- 지금 있는 테이블
GRANT SELECT ON ALL TABLES IN SCHEMA public TO naeil_reader, naeil_loader;
GRANT INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO naeil_loader;
REVOKE INSERT, UPDATE, DELETE ON flyway_schema_history FROM naeil_loader;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO naeil_loader;

-- backend(Flyway)가 앞으로 만드는 테이블에도 같은 권한
ALTER DEFAULT PRIVILEGES FOR ROLE naeil_app IN SCHEMA public GRANT SELECT ON TABLES TO naeil_reader, naeil_loader;
ALTER DEFAULT PRIVILEGES FOR ROLE naeil_app IN SCHEMA public GRANT INSERT, UPDATE, DELETE ON TABLES TO naeil_loader;
ALTER DEFAULT PRIVILEGES FOR ROLE naeil_app IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO naeil_loader;

SELECT rolname, rolcanlogin, rolsuper, rolcreatedb, rolcreaterole
FROM pg_roles WHERE rolname IN ('naeil_reader', 'naeil_loader') ORDER BY rolname;
