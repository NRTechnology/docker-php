FROM python:3.14-slim-trixie

LABEL org.opencontainers.image.title="Docker-PHP Django Base"

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1

# libpq supports psycopg installations that use the system PostgreSQL client library.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libpq5 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 django \
    && useradd --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin django \
    && install -d -o django -g django /app /run/django

WORKDIR /app
USER django:django

# Derived application images install their pinned requirements and define the server command.
