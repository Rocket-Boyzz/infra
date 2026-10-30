-- dev-catalog-export.sql로 받은 CSV를 로컬 PostgreSQL에 넣는다 (ROC-167).
-- backend를 한 번 띄워 Flyway가 테이블을 만든 뒤, 비어 있는 로컬 DB에 실행한다. 이미 데이터가 있으면 id가 겹쳐 실패한다.
-- 한 트랜잭션이라 중간에 실패하면 아무것도 들어가지 않는다.
-- 실행 방법: docs/local-testing.md
\set ON_ERROR_STOP on
BEGIN;
\copy category from /data/category.csv csv header
\copy "productImage" from /data/productImage.csv csv header
\copy product from /data/product.csv csv header
-- category id를 그대로 넣었으므로 시퀀스를 다음 값으로 맞춘다.
SELECT setval(pg_get_serial_sequence('category', 'id'), (SELECT max(id) FROM category));
COMMIT;

SELECT 'category' AS t, count(*) FROM category
UNION ALL SELECT 'productImage', count(*) FROM "productImage"
UNION ALL SELECT 'product', count(*) FROM product;
