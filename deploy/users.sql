-- Deploy basket-mini:users to pg

BEGIN;

-- XXX Add DDLs here.
CREATE TABLE users (
    telegram_id     BIGINT PRIMARY KEY,
    username        TEXT,
    location_label  TEXT NOT NULL,
    lat             DOUBLE PRECISION,
    lon             DOUBLE PRECISION,
    pyaterochka_id  TEXT,
    perekrestok_id  TEXT,
    chizhik_id      TEXT,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_users_store_cluster
    ON users (pyaterochka_id, perekrestok_id, chizhik_id);



COMMIT;
