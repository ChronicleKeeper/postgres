# Image contract and configuration

For what this image is and why it has its own lifecycle, start at the [repository introduction](../README.md). This page defines the runtime contract a consuming service can rely on.

## What is included?

| Component | Version | Purpose |
| --- | --- | --- |
| PostgreSQL | 17.12 | Database server and PostgreSQL-contrib extensions |
| pgvector | 1.0.0 | Vector columns, indexes, and distance operators |
| pg_textsearch | 1.6.1 | BM25 relevance-ranked full-text search |
| pg_trgm | 1.6 | Indexed substring and word-similarity retrieval |
| fuzzystrmatch | 1.2 | Bounded Levenshtein distance for complete-title proximity |
| unaccent | 1.1 | Accent-insensitive English/German full-text configurations |

The [Dockerfile](../Dockerfile) pins PostgreSQL 17.12 on Debian trixie by manifest digest and installs matching server headers. The three contrib extensions travel with that base. Both native extensions are built from SHA-256-verified sources. pgvector 1.0 uses portable build flags by default.

The official entrypoint still uses gosu 1.20 to drop privileges. A separate pinned Go 1.27.5 build recompiles the verified upstream archive with its locked dependencies to refresh the embedded standard library. The build checks the user switch. Only the resulting helper and extension artifacts enter the PostgreSQL runtime stage.

## What happens on first start?

The upstream PostgreSQL entrypoint initializes `POSTGRES_DB` and then executes [`initdb/00-create-extensions.sh`](../initdb/00-create-extensions.sh). That script enables `vector`, `pg_textsearch`, `pg_trgm`, `fuzzystrmatch`, and `unaccent` in the selected database. Without `POSTGRES_DB`, the upstream entrypoint uses `POSTGRES_USER`, which defaults to `postgres`. The included Compose stack and quick-start command select the compatibility database name `chroniclekeeper` explicitly.

`pg_textsearch` must be available through `shared_preload_libraries`. The image's default command starts PostgreSQL with that setting. If you replace the container command, preserve the setting yourself:

```yaml
command:
  - postgres
  - -c
  - shared_preload_libraries=pg_textsearch
```

Have in mind that `/docker-entrypoint-initdb.d` only runs when `PGDATA` is empty. Attaching an existing volume will not create missing extensions or update installed versions. See [operations and extension upgrades](operations.md) before changing a running database.

## How should a service consume it?

Set `POSTGRES_IMAGE` to the verified GHCR image reference including its published SHA-256 digest. Require that variable in production Compose files.

```yaml
services:
  postgres:
    image: ${POSTGRES_IMAGE:?set the verified PostgreSQL image digest}
    environment:
      POSTGRES_DB: chroniclekeeper
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?required}
      POSTGRES_USER: postgres
```

`latest`, major, and minor tags are convenient tracking channels, but they move. Use the exact semantic version and full commit SHA tags to identify a release. Record its resolved digest for deployment and recovery.

The image inherits normal configuration, secrets, storage, locale, and authentication behavior from the official PostgreSQL image. PostgreSQL 17 storage remains mounted at `/var/lib/postgresql/data`. A future PostgreSQL 18 adoption needs an explicit cluster migration and the official image's changed `PGDATA`/volume layout; see the [upstream storage contract](https://github.com/docker-library/docs/blob/master/postgres/README.md#pgdata). The image does not bundle schema migrations, backup scheduling, connection pooling, or application-specific configuration.

Atlavium is the image title and vendor. Preserve the registry path, GitHub organization, and `org.chroniclekeeper.*` labels when consuming metadata; these technical identifiers remain stable.

## How can you inspect a running image?

```bash
docker exec chroniclekeeper-postgres \
  psql -U postgres -d chroniclekeeper \
  -c "SELECT extname, extversion FROM pg_extension ORDER BY extname;"
```

Please keep this contract current when an extension, initialization step, or supported architecture changes.
