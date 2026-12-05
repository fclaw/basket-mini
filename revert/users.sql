-- Revert basket-mini:users from pg

BEGIN;

-- XXX Add DDLs here.
DROP TABLE IF EXISTS users;

COMMIT;
