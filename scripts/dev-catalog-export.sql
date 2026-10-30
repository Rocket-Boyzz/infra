-- dev DB의 상품 카탈로그(category·productImage·product)를 CSV로 내려받는다 (ROC-167).
-- 조회용 계정 naeil_reader로 SSM 터널(localhost:15432)을 거쳐 실행한다. 받은 파일은 로컬 DB에 넣을 때 쓴다.
-- 조회용 계정은 시퀀스 권한이 없어 pg_dump가 실패하므로 테이블 데이터만 CSV로 받는다. 시퀀스는 넣을 때 맞춘다.
-- 실행 방법: docs/local-testing.md
\set ON_ERROR_STOP on
\copy category to /data/category.csv csv header
\copy "productImage" to /data/productImage.csv csv header
\copy product to /data/product.csv csv header
