# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# check=error=true

ARG POSTGRES_IMAGE=postgres:17.12@sha256:1b1eb5b6a5814539681da4115da7c68dba070af277f94e0a771b05d3b2ff4b3a
ARG POSTGRES_VERSION=17.12
ARG POSTGRES_MAJOR=17
ARG PGVECTOR_VERSION=1.0.0
ARG PGVECTOR_SHA256=4c51677b5620bce4544f06b34e354805ce05662be58927ae6119ce54c4d15952
ARG PG_TEXTSEARCH_VERSION=1.6.1
ARG PG_TEXTSEARCH_SHA256=ab8d12cf67ae5b838deed415b2e3a1fd2fae8e627d2ef4dcdf43d6be3f5445b3

# Rebuild the entrypoint helper with a patched Go standard library.
FROM golang:1.27.5-trixie@sha256:9e90ede802d84ae4c908cea5ebd9751386bd5c925d94e51c45b38844341e4e50 AS gosu

ARG GOSU_VERSION=1.20
ARG GOSU_SHA256=207a2045e890d3ca3326027c5f585733085960b401a49dbc00e3bb628c054cf8
WORKDIR /usr/src/gosu
SHELL ["/bin/bash", "-euxo", "pipefail", "-c"]
RUN curl --fail --location --show-error --silent \
        "https://github.com/tianon/gosu/archive/refs/tags/${GOSU_VERSION}.tar.gz" --output gosu.tar.gz \
    && echo "${GOSU_SHA256}  gosu.tar.gz" | sha256sum --check --strict \
    && tar --extract --gzip --file gosu.tar.gz --strip-components=1 \
    && CGO_ENABLED=0 go build -mod=readonly -trimpath -o /gosu . \
    && /gosu nobody id -u | grep -Fx 65534

FROM ${POSTGRES_IMAGE} AS extensions

ARG POSTGRES_MAJOR
ARG PGVECTOR_VERSION
ARG PGVECTOR_SHA256
ARG PG_TEXTSEARCH_VERSION
ARG PG_TEXTSEARCH_SHA256

SHELL ["/bin/bash", "-euxo", "pipefail", "-c"]

# Build-only packages follow the pinned PostgreSQL base's package repository.
# hadolint ignore=DL3008
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update \
    && apt-get install --yes --no-install-recommends \
        build-essential \
        ca-certificates \
        curl \
        "postgresql-server-dev-${POSTGRES_MAJOR}=${PG_VERSION}"

WORKDIR /usr/src

RUN curl --fail --location --show-error --silent \
        "https://github.com/pgvector/pgvector/archive/refs/tags/v${PGVECTOR_VERSION}.tar.gz" \
        --output pgvector.tar.gz \
    && echo "${PGVECTOR_SHA256}  pgvector.tar.gz" | sha256sum --check --strict \
    && tar --extract --gzip --file pgvector.tar.gz \
    && make --directory="pgvector-${PGVECTOR_VERSION}" --jobs="$(nproc)" \
    && make --directory="pgvector-${PGVECTOR_VERSION}" DESTDIR=/opt/extensions install \
    && install --directory /opt/extensions/usr/share/doc/pgvector \
    && install --mode=0444 "pgvector-${PGVECTOR_VERSION}/LICENSE" /opt/extensions/usr/share/doc/pgvector/LICENSE

RUN curl --fail --location --show-error --silent \
        "https://github.com/timescale/pg_textsearch/archive/refs/tags/v${PG_TEXTSEARCH_VERSION}.tar.gz" \
        --output pg_textsearch.tar.gz \
    && echo "${PG_TEXTSEARCH_SHA256}  pg_textsearch.tar.gz" | sha256sum --check --strict \
    && tar --extract --gzip --file pg_textsearch.tar.gz \
    && make --directory="pg_textsearch-${PG_TEXTSEARCH_VERSION}" --jobs="$(nproc)" \
    && make --directory="pg_textsearch-${PG_TEXTSEARCH_VERSION}" DESTDIR=/opt/extensions install \
    && install --directory /opt/extensions/usr/share/doc/pg_textsearch \
    && install --mode=0444 "pg_textsearch-${PG_TEXTSEARCH_VERSION}/LICENSE" /opt/extensions/usr/share/doc/pg_textsearch/LICENSE

FROM ${POSTGRES_IMAGE}

ARG POSTGRES_VERSION
ARG PGVECTOR_VERSION
ARG PG_TEXTSEARCH_VERSION

LABEL org.opencontainers.image.title="Atlavium PostgreSQL" \
      org.opencontainers.image.description="PostgreSQL with pgvector, pg_textsearch, pg_trgm, fuzzystrmatch, and unaccent for Atlavium" \
      org.opencontainers.image.source="https://github.com/ChronicleKeeper/postgres" \
      org.opencontainers.image.vendor="Atlavium" \
      org.chroniclekeeper.postgresql.version="${POSTGRES_VERSION}" \
      org.chroniclekeeper.pgvector.version="${PGVECTOR_VERSION}" \
      org.chroniclekeeper.pg-textsearch.version="${PG_TEXTSEARCH_VERSION}"

COPY --from=gosu /gosu /usr/local/bin/gosu
COPY --from=extensions /opt/extensions/ /
COPY --chmod=0555 initdb/00-create-extensions.sh /docker-entrypoint-initdb.d/00-create-extensions.sh

CMD ["postgres", "-c", "shared_preload_libraries=pg_textsearch"]
