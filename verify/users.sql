-- Verify basket-mini:users on pg

BEGIN;

-- XXX Add verifications here.
SELECT
    telegram_id,
    username,
    location_label,
    lat,
    lon,
    pyaterochka_id,
    perekrestok_id,
    chizhik_id,
    is_pro,
    created_at,
    updated_at
FROM users
WHERE FALSE;

ROLLBACK;
