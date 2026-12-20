#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/test-helpers.sh"

readonly image="${IMAGE:-chroniclekeeper-postgres:test}"
readonly old_image="${OLD_IMAGE:-ghcr.io/chroniclekeeper/chroniclekeeper-postgres@sha256:e887a19879087430e7424e971c12f29bb4ecf6887b820a3e09f7f184e59da56b}"
readonly container_name="chroniclekeeper-postgres-upgrade-$$"
readonly volume_name="${container_name}-data"
readonly database_name=chroniclekeeper_upgrade

cleanup() {
    docker rm --force --volumes "$container_name" >/dev/null 2>&1 || true
    docker volume rm "$volume_name" >/dev/null 2>&1 || true
}
trap cleanup EXIT

if [[ "${SKIP_BUILD:-false}" != true ]]; then
    docker build --pull --tag "$image" .
fi

docker volume create "$volume_name" >/dev/null

start_database() {
    docker run --detach --name "$container_name" \
        --network none \
        --mount "type=volume,source=${volume_name},target=/var/lib/postgresql/data" \
        --shm-size=512m \
        --env POSTGRES_DB="$database_name" \
        --env POSTGRES_USER=postgres \
        --env POSTGRES_HOST_AUTH_METHOD=trust \
        "$1" >/dev/null
    wait_for_postgres "$container_name" "$database_name"
}

query() {
    query_postgres "$container_name" "$database_name" "$@"
}

start_database "$old_image"
query <<'SQL'
DO $$
BEGIN
    IF current_setting('server_version_num')::integer / 10000 <> 17 THEN
        RAISE EXCEPTION 'Upgrade fixture requires PostgreSQL 17';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_extension textsearch CROSS JOIN pg_extension vector
        WHERE textsearch.extname = 'pg_textsearch' AND vector.extname = 'vector'
          AND (textsearch.extversion, vector.extversion) IN (('1.5.1', '0.8.7'), ('1.3.1', '0.8.6'))
    ) THEN
        RAISE EXCEPTION 'Upgrade fixture requires the published 1.3.0 or legacy 1.2.0 extension pair';
    END IF;
END $$;
CREATE TABLE upgrade_source_versions AS
    SELECT extname, extversion FROM pg_extension WHERE extname IN ('pg_textsearch', 'vector');
SQL
query < "$(dirname "${BASH_SOURCE[0]}")/search-smoke.sql"
query --command='SELECT assert_search_smoke_indexes(); SELECT assert_search_smoke_hnsw(); CHECKPOINT;'

docker stop "$container_name" >/dev/null
docker rm --volumes "$container_name" >/dev/null
start_database "$image"

query <<'SQL'
DO $$
BEGIN
    IF current_setting('server_version_num')::integer <> 170012 THEN
        RAISE EXCEPTION 'Expected PostgreSQL 17.12, got %', current_setting('server_version');
    END IF;
    IF current_setting('pg_textsearch.library_version', true) IS DISTINCT FROM '1.6.1' THEN
        RAISE EXCEPTION 'Expected loaded pg_textsearch library 1.6.1';
    END IF;
    IF EXISTS (
        SELECT 1 FROM upgrade_source_versions source
        LEFT JOIN pg_extension current ON current.extname = source.extname
        WHERE current.extversion IS DISTINCT FROM source.extversion
    ) THEN
        RAISE EXCEPTION 'Replacing the image must not silently upgrade the extension catalog';
    END IF;
END $$;

BEGIN;
ALTER EXTENSION pg_textsearch UPDATE TO '1.6.1';
ALTER EXTENSION vector UPDATE TO '1.0.0';
COMMIT;

DO $$
BEGIN
    IF (SELECT provolatile FROM pg_proc WHERE oid = 'bm25_text_bm25query_score(text,bm25query)'::regprocedure) <> 's' THEN
        RAISE EXCEPTION 'BM25 standalone scoring must use STABLE volatility';
    END IF;
END $$;

CREATE FUNCTION assert_upgrade_versions() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF (SELECT extversion FROM pg_extension WHERE extname = 'pg_textsearch') IS DISTINCT FROM '1.6.1'
       OR (SELECT extversion FROM pg_extension WHERE extname = 'vector') IS DISTINCT FROM '1.0.0' THEN
        RAISE EXCEPTION 'Unexpected extension versions after upgrade';
    END IF;
END $$;
SELECT assert_upgrade_versions();
SQL
query < "$(dirname "${BASH_SOURCE[0]}")/negative-boolean-smoke.sql"
assert_search_smoke "$container_name" "$database_name"

query <<'SQL'
INSERT INTO search_smoke_documents VALUES (1000, 'Newly written silver compass.', true, 1, 'compendium');
UPDATE search_smoke_documents SET content = 'Updated silver compass.' WHERE id = 1000;
DELETE FROM search_smoke_documents WHERE id = 399;
INSERT INTO search_smoke_vectors VALUES (1000, '[1,0.15,0]', true, 1);
SELECT bm25_spill_index('search_smoke_documents_bm25');
SELECT bm25_force_merge('search_smoke_documents_bm25');
VACUUM ANALYZE search_smoke_documents;
VACUUM ANALYZE search_smoke_vectors;
DO $$
BEGIN
    IF (SELECT count(*) FROM search_smoke_documents) <> 307
       OR (SELECT id FROM search_smoke_documents ORDER BY content <@> to_bm25query('compass', 'search_smoke_documents_bm25') LIMIT 1) IS DISTINCT FROM 1000 THEN
        RAISE EXCEPTION 'Post-upgrade writes or maintenance lost data';
    END IF;
END $$;
BEGIN;
DROP INDEX search_smoke_documents_bm25;
ROLLBACK;
SQL
assert_search_smoke "$container_name" "$database_name"

docker restart "$container_name" >/dev/null
wait_for_postgres "$container_name" "$database_name"
query --command='SELECT assert_upgrade_versions();'
assert_search_smoke "$container_name" "$database_name"

echo "Existing-volume upgrade test passed for ${old_image} -> ${image}."
