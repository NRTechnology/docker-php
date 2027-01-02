#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_NAME="create-app.sh"
APP_INSTALL_ROOT="/opt/docker-php"
VERSION_FILE="${APP_INSTALL_ROOT}/.version"
if [[ -f "$VERSION_FILE" ]]; then
    SCRIPT_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
else
    SCRIPT_VERSION="1.7.3"
fi

# ==============================================================================
# create-app.sh
# PHP-FPM and Django Docker application generator
# ==============================================================================

DOCKER_APPS_DIR="/opt/docker-apps"
APPS_DIR="/var/apps"
NGINX_AVAILABLE="/etc/nginx/sites-available"
NGINX_ENABLED="/etc/nginx/sites-enabled"
NGINX_REALIP_CONFIG="/etc/nginx/conf.d/realip-trusted-proxies.conf"
NGINX_WAF_ALLOW_CONFIG="/etc/nginx/conf.d/waf-only-allow.conf"
PHP_RUN_DIR="/run/php"

# Shared Redis service created by create-redis.sh.
REDIS_INSTANCE="shared"
REDIS_CONTAINER="redis-${REDIS_INSTANCE}"
REDIS_NETWORK="docker-php-redis"
REDIS_CONFIG_DIR="/opt/docker-redis/${REDIS_INSTANCE}"
REDIS_ENV_FILE="${REDIS_CONFIG_DIR}/.env"

# Docker-PHP application registry (consumed by DefenseOps/Wazuh collectors).
MONITORING_ROOT="/var/lib/docker-php/monitoring"
MONITORING_APPLICATIONS_DIR="${MONITORING_ROOT}/applications"

# Detected database engine globals
DB_ENGINE=""
DB_PORT=""
DATABASE_CLIENT=""


# ==============================================================================
# USAGE
# ==============================================================================

usage() {
    cat <<USAGE

${SCRIPT_NAME} v${SCRIPT_VERSION}
Standard PHP-FPM and Django Docker application generator

Usage (PHP-FPM):
  $0 --name <app-name> --php <php-version> --framework <laravel|ci|generic> --domain <domain-name> [--max-body <size>] [--enable-feature <feature1,feature2,...>] [--enable-redis]

Usage (Django - dari folder lokal):
  $0 --name <app-name> --framework django --domain <domain-name> --source <abs-path> --wsgi <module:app> [--env-file <abs-path>] [--max-body <size>]

Usage (Django - dari repository Git):
  $0 --name <app-name> --framework django --domain <domain-name> --repo <git-url> [--branch <branch>] --wsgi <module:app> [--env-file <abs-path>] [--max-body <size>]

Required options:
  --name          Nama aplikasi / identifier internal.
  --framework     Framework: laravel | ci | generic | django
  --domain        Domain yang digunakan oleh Nginx.

PHP-FPM options:
  --php           Versi PHP-FPM: 7.4 | 8.2 | 8.3 | 8.4 | 8.5 (wajib untuk PHP).
  --enable-feature Fitur PHP berisiko yang diizinkan, dipisahkan koma.
                  Pilihan: exec, system, shell_exec, passthru, popen, proc_open.
                  Default: semua fitur tersebut dinonaktifkan.
  --enable-redis  Aktifkan integrasi Redis untuk aplikasi (PHP 8.2-8.5).
                  PHP 7.4 tidak mendukung opsi ini. Default: nonaktif.

Django options:
  --source        Path absolut source code Django (disalin ke /var/apps/<app>/app kecuali sudah di sana).
  --repo          URL repository Git untuk di-clone langsung ke /var/apps/<app>/app.
                  (Pilih salah satu: --source ATAU --repo)
  --branch        (Opsional) Branch Git saat menggunakan --repo.
  --wsgi          Target WSGI Gunicorn (contoh: config.wsgi:application).
  --env-file      (Opsional) Override template .env dari path lain selain <app>/app/.env.example.

Optional options:
  --max-body      Batas ukuran HTTP request body Nginx (default: 8m).
                  Contoh: 512k, 8m, 16m, 1g.
  -h, --help      Tampilkan bantuan.
  -V, --version   Tampilkan versi script.

Examples:
  $0 --name connector --framework django --domain connector.example.go.id --repo https://github.com/org/connector.git --branch main --wsgi config.wsgi:application
  $0 --name connector --framework django --domain connector.example.go.id --source /srv/connector --wsgi config.wsgi:application
  $0 --name myapp --php 8.3 --framework generic --domain app.example.go.id
  $0 --name laravelapp --php 8.4 --framework laravel --domain laravel.example.go.id --max-body 32m

Database:
  Script otomatis mendeteksi engine database aktif di VM (MariaDB/MySQL atau PostgreSQL).
  Untuk Django, script membuat database & user baru lalu mengisi app.env dari .env.example.

USAGE
    exit 0
}


# ==============================================================================
# LOGGING
# ==============================================================================

log() {
    echo "[INFO] $*"
}

warn() {
    echo "[WARN] $*" >&2
}

die() {
    echo "[ERROR] $*" >&2
    exit 1
}


# ==============================================================================
# DATABASE ENGINE AUTO-DETECTION
# ==============================================================================

detect_db_engine() {
    local has_mariadb=0
    local has_postgres=0

    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet mariadb 2>/dev/null && has_mariadb=1
        systemctl is-active --quiet mysql 2>/dev/null && has_mariadb=1
        systemctl is-active --quiet postgresql 2>/dev/null && has_postgres=1
    fi

    if [[ "$has_mariadb" -eq 1 && "$has_postgres" -eq 1 ]]; then
        die "Terdeteksi MariaDB/MySQL dan PostgreSQL aktif bersamaan. Harap sisakan satu engine database."
    elif [[ "$has_mariadb" -eq 1 ]]; then
        DB_ENGINE="mariadb"
        DB_PORT="3306"
        if command -v mariadb >/dev/null 2>&1; then
            DATABASE_CLIENT="mariadb"
        elif command -v mysql >/dev/null 2>&1; then
            DATABASE_CLIENT="mysql"
        else
            die "Service MariaDB/MySQL aktif, tetapi client mariadb/mysql tidak ditemukan."
        fi
    elif [[ "$has_postgres" -eq 1 ]]; then
        DB_ENGINE="postgresql"
        DB_PORT="5432"
        command -v psql >/dev/null 2>&1 || die "Service PostgreSQL aktif, tetapi client psql tidak ditemukan."
        DATABASE_CLIENT="psql"
    else
        die "Tidak ada service database aktif (mariadb/mysql/postgresql)."
    fi

    log "Database engine terdeteksi: ${DB_ENGINE} (client: ${DATABASE_CLIENT}, port: ${DB_PORT})"
}


# ==============================================================================
# ARGUMENTS
# ==============================================================================

if [[ "${1:-}" == "--version" || "${1:-}" == "-V" ]]; then
    echo "${SCRIPT_NAME} version ${SCRIPT_VERSION}"
    exit 0
fi

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" || $# -eq 0 ]]; then
    usage
    exit 0
fi


# ==============================================================================
# DJANGO GENERATOR
# ==============================================================================

configure_postgres_hba() {
    local app_name="$1" subnet="$2"

    python3 - "$app_name" "$subnet" "$DB_PORT" <<'PY'
import fcntl
import ipaddress
import os
import re
import stat
import subprocess
import sys
import tempfile
from pathlib import Path


app, subnet, port = sys.argv[1:]
if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", app):
    raise SystemExit("Nama aplikasi PostgreSQL tidak valid.")
network = ipaddress.IPv4Network(subnet)


def query(sql):
    return subprocess.check_output(
        ["runuser", "-u", "postgres", "--", "psql", "-XAtq",
         "-v", "ON_ERROR_STOP=1", "-p", port, "-d", "postgres", "-c", sql],
        text=True,
    ).strip()


path = Path(query("SHOW hba_file")).resolve(strict=True)
connection_type = "hostssl" if query("SHOW ssl") == "on" else "host"
marker = f"# docker-php:django:{app}"
rule = f'{connection_type} "{app}" "{app}" {network} scram-sha-256 {marker}'
errors_sql = "SELECT line_number, error FROM pg_hba_file_rules WHERE error IS NOT NULL"


def write_hba(contents, metadata):
    fd, staged = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            os.fchown(handle.fileno(), metadata.st_uid, metadata.st_gid)
            os.fchmod(handle.fileno(), stat.S_IMODE(metadata.st_mode))
            handle.write(contents)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(staged, path)
    finally:
        Path(staged).unlink(missing_ok=True)


lock_path = path.with_name(f".{path.name}.docker-php.lock")
lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
with os.fdopen(lock_fd, "r+") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    metadata = path.stat()
    original = path.read_bytes()
    lines = original.decode("utf-8").splitlines(keepends=True)
    existing = query(errors_sql)
    if existing:
        raise SystemExit(f"pg_hba.conf sudah mengandung kesalahan:\n{existing}")

    # Put the app's rule ahead of broader host/reject rules.
    remaining = [line for line in lines if not line.rstrip().endswith(" " + marker)]
    replacement = (rule + "\n" + "".join(remaining)).encode("utf-8")
    if replacement != original:
        write_hba(replacement, metadata)
        try:
            errors = query(errors_sql)
            if errors:
                raise RuntimeError(f"Validasi pg_hba.conf gagal:\n{errors}")
            if query("SELECT pg_reload_conf()") != "t":
                raise RuntimeError("PostgreSQL menolak permintaan reload.")
        except BaseException:
            write_hba(original, metadata)
            raise

print(f"Aturan {connection_type} SCRAM untuk {app} ({network}) tersedia di {path}.")
PY
}


create_django_app() {
    local root="/var/apps/$APP_NAME"
    local app_dir="$root/app"
    local media_dir="$root/data/media"
    local static_dir="$root/data/static"
    local logs_dir="$root/logs"
    local run_dir="$root/run"
    local backup_dir="$root/backup"
    local deploy="/opt/docker-apps/$APP_NAME"
    local vhost="$NGINX_AVAILABLE/$APP_NAME.conf"
    local link="$NGINX_ENABLED/$APP_NAME.conf"
    local registry_file="$MONITORING_APPLICATIONS_DIR/$APP_NAME.json"
    local network_name="${APP_NAME}-network"
    local db_creds_file="$deploy/db-credentials.env"
    local env_template=""
    local registry_tmp target postgres_mount=""
    local network_subnet network_gateway network_cidr network_base oct1 oct2 oct3 oct4 db_host_pattern
    local db_password db_password_sql db_url db_exists db_user_exists
    local pre_cloned_inplace=0 nginx_group nginx_gid

    [[ "$APP_NAME" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "Nama aplikasi Django tidak valid."
    [[ -z "$PHP_VERSION" && "$SEEN_ENABLE_FEATURE" == 0 && "$ENABLE_REDIS" == false ]] || die "Opsi PHP/Redis tidak berlaku untuk Django."
    [[ "$DJANGO_WSGI" =~ ^[a-zA-Z_][a-zA-Z0-9_]*(\.[a-zA-Z_][a-zA-Z0-9_]*)+:[a-zA-Z_][a-zA-Z0-9_]*$ ]] \
        || die "Gunakan --wsgi config.wsgi:application."

    nginx_group="$(getent group www-data)" || die "Grup www-data tidak ditemukan pada host."
    IFS=':' read -r _ _ nginx_gid _ <<< "$nginx_group"
    [[ "$nginx_gid" =~ ^[0-9]+$ ]] || die "GID www-data tidak valid."

    # Validate mutually exclusive --source vs --repo
    if [[ -n "$DJANGO_SOURCE" && -n "$DJANGO_REPO" ]]; then
        die "Gunakan salah satu: --source ATAU --repo, tidak boleh keduanya."
    fi
    if [[ -z "$DJANGO_SOURCE" && -z "$DJANGO_REPO" ]]; then
        die "Django memerlukan --source <abs-path> atau --repo <git-url>."
    fi
    if [[ -n "$DJANGO_BRANCH" && -z "$DJANGO_REPO" ]]; then
        die "Opsi --branch hanya dapat digunakan bersama --repo."
    fi

    if [[ -n "$DJANGO_SOURCE" ]]; then
        [[ "$DJANGO_SOURCE" =~ ^/[a-zA-Z0-9._/-]+$ && -d "$DJANGO_SOURCE" ]] \
            || die "--source harus berupa direktori dengan path absolut yang valid."
        if [[ "$(realpath -m "$DJANGO_SOURCE")" == "$(realpath -m "$app_dir")" ]]; then
            pre_cloned_inplace=1
        fi
    fi

    if [[ -n "$DJANGO_ENV" ]]; then
        [[ "$DJANGO_ENV" =~ ^/[a-zA-Z0-9._/-]+$ && -f "$DJANGO_ENV" ]] \
            || die "--env-file harus berupa file dengan path absolut."
    fi

    command -v docker >/dev/null && docker compose version >/dev/null || die "Docker Compose tidak tersedia."
    command -v python3 >/dev/null 2>&1 || die "python3 tidak ditemukan."
    if [[ -n "$DJANGO_REPO" ]]; then
        command -v git >/dev/null 2>&1 || die "git tidak ditemukan."
    fi
    docker image inspect local/django:3.14 >/dev/null || die "Jalankan scripts/build-image.sh django."
    [[ -f "$NGINX_WAF_ALLOW_CONFIG" && -f "$NGINX_REALIP_CONFIG" ]] || die "Konfigurasi WAF dan Real IP wajib tersedia."
    nginx -t || die "Konfigurasi awal Nginx tidak valid."

    # Conflict check (allow $root only when user already cloned directly into $app_dir)
    if [[ "$pre_cloned_inplace" -eq 0 ]]; then
        [[ ! -e "$root" && ! -L "$root" ]] || die "Target sudah ada: $root"
    else
        for target in "$root/data" "$logs_dir" "$run_dir" "$backup_dir"; do
            [[ ! -e "$target" && ! -L "$target" ]] || die "Target sudah ada: $target"
        done
    fi
    for target in "$deploy" "$vhost" "$link" "$registry_file"; do
        [[ ! -e "$target" && ! -L "$target" ]] || die "Target sudah ada: $target"
    done

    # Auto-detect active DB engine on VM (MariaDB/MySQL or PostgreSQL)
    detect_db_engine

    # Preflight DB conflict check
    if [[ "$DB_ENGINE" == "mariadb" ]]; then
        if ! env -u MYSQL_PWD "$DATABASE_CLIENT" -u root -e "SELECT 1;" >/dev/null 2>&1; then
            die "User root MySQL/MariaDB tidak dapat login tanpa password."
        fi
        db_exists="$("${DATABASE_CLIENT}" -Nse "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='${APP_NAME}';")"
        db_user_exists="$("${DATABASE_CLIENT}" -Nse "SELECT COUNT(*) FROM mysql.user WHERE User='${APP_NAME}';")"
        [[ "$db_exists" == "0" && "$db_user_exists" == "0" ]] \
            || die "Database atau user '${APP_NAME}' sudah ada di MariaDB/MySQL."
    else
        db_exists="$(su - postgres -c "psql -tAc \"SELECT 1 FROM pg_database WHERE datname='${APP_NAME}'\"" || true)"
        db_user_exists="$(su - postgres -c "psql -tAc \"SELECT 1 FROM pg_roles WHERE rolname='${APP_NAME}'\"" || true)"
        [[ -z "$db_exists" && -z "$db_user_exists" ]] \
            || die "Database atau role '${APP_NAME}' sudah ada di PostgreSQL."
        if [[ -d /var/run/postgresql ]]; then
            postgres_mount="      - /var/run/postgresql:/var/run/postgresql:ro"
        fi
    fi

    # Prepare directory layout: /var/apps/<app>/{app,data/media,data/static,logs,run,backup}
    install -d -m 0755 "$root" "$deploy" "$root/data" "$backup_dir"
    if [[ -n "$DJANGO_REPO" ]]; then
        log "Meng-clone repository ${DJANGO_REPO} ke ${app_dir}..."
        if [[ -n "$DJANGO_BRANCH" ]]; then
            git clone --depth 1 --branch "$DJANGO_BRANCH" "$DJANGO_REPO" "$app_dir" \
                || die "Gagal clone repository: ${DJANGO_REPO} (branch: ${DJANGO_BRANCH})"
        else
            git clone --depth 1 "$DJANGO_REPO" "$app_dir" \
                || die "Gagal clone repository: ${DJANGO_REPO}"
        fi
    elif [[ "$pre_cloned_inplace" -eq 0 ]]; then
        log "Menyalin source dari ${DJANGO_SOURCE} ke ${app_dir}..."
        install -d -m 0755 "$app_dir"
        cp -a "${DJANGO_SOURCE}/." "${app_dir}/" || die "Gagal menyalin source ke ${app_dir}."
    else
        log "Menggunakan source yang sudah ada di ${app_dir}..."
    fi

    # Validate Django project files in /var/apps/<app>/app
    [[ -f "$app_dir/manage.py" && -f "$app_dir/requirements.txt" ]] \
        || die "Source di ${app_dir} harus berisi manage.py dan requirements.txt."

    if [[ -n "$DJANGO_ENV" ]]; then
        env_template="$DJANGO_ENV"
    else
        [[ -f "$app_dir/.env.example" ]] \
            || die "File template tidak ditemukan: ${app_dir}/.env.example (atau berikan --env-file)."
        env_template="$app_dir/.env.example"
    fi

    # Create Docker network to determine host gateway IP for database access
    log "Membuat Docker network ${network_name}..."
    docker network inspect "$network_name" >/dev/null 2>&1 && die "Docker network sudah ada: $network_name"
    docker network create --driver bridge "$network_name" >/dev/null || die "Gagal membuat Docker network: $network_name"

    network_subnet="$(docker network inspect "$network_name" --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}')"
    network_gateway="$(docker network inspect "$network_name" --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}')"
    [[ -n "$network_subnet" && -n "$network_gateway" ]] || die "Subnet/Gateway Docker network tidak dapat ditentukan."

    network_cidr="${network_subnet#*/}"
    network_base="${network_subnet%/*}"
    IFS='.' read -r oct1 oct2 oct3 oct4 <<< "$network_base"
    case "$network_cidr" in
        8)  db_host_pattern="${oct1}.%" ;;
        16) db_host_pattern="${oct1}.${oct2}.%" ;;
        24) db_host_pattern="${oct1}.${oct2}.${oct3}.%" ;;
        *)  die "Subnet Docker tidak didukung: ${network_subnet}" ;;
    esac

    # Generate DB password & create DB/User
    if command -v openssl >/dev/null 2>&1; then
        db_password="$(openssl rand -hex 24)"
    else
        db_password="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
    fi
    db_password_sql="$(printf '%s' "$db_password" | sed "s/'/''/g")"

    if [[ "$DB_ENGINE" == "mariadb" ]]; then
        "${DATABASE_CLIENT}" <<SQL
CREATE DATABASE \`${APP_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER '${APP_NAME}'@'${db_host_pattern}' IDENTIFIED BY '${db_password_sql}';
GRANT ALL PRIVILEGES ON \`${APP_NAME}\`.* TO '${APP_NAME}'@'${db_host_pattern}';
FLUSH PRIVILEGES;
SQL
        db_url="mysql://${APP_NAME}:${db_password}@${network_gateway}:${DB_PORT}/${APP_NAME}"
        log "Database MariaDB '${APP_NAME}' dan user '${APP_NAME}'@'${db_host_pattern}' berhasil dibuat."
    else
        su - postgres -c "psql -v ON_ERROR_STOP=1" <<SQL
SET password_encryption = 'scram-sha-256';
CREATE USER "${APP_NAME}" WITH PASSWORD '${db_password_sql}';
CREATE DATABASE "${APP_NAME}" OWNER "${APP_NAME}";
SQL
        db_url="postgresql://${APP_NAME}:${db_password}@${network_gateway}:${DB_PORT}/${APP_NAME}"
        log "Database PostgreSQL '${APP_NAME}' dan user '${APP_NAME}' berhasil dibuat."
    fi

    # Create writable subdirectories
    install -d -m 0750 "$deploy/build"
    install -d -o 10001 -g www-data -m 2750 "$run_dir" "$static_dir" "$media_dir" "$logs_dir"
    install -o root -g root -m 0644 "$app_dir/requirements.txt" "$deploy/build/requirements.txt"

    # Build app.env from .env.example (or --env-file) with generated DB credentials & writable paths
    python3 - "$env_template" "$deploy/app.env" \
        "$DB_ENGINE" "$network_gateway" "$DB_PORT" "$APP_NAME" "$APP_NAME" "$db_password" "$db_url" <<'PY'
import sys
from pathlib import Path

src, dst, db_engine, db_host, db_port, db_name, db_user, db_pass, db_url = sys.argv[1:]
conn_name = "mysql" if db_engine == "mariadb" else "postgresql"
mapping = {
    "DB_CONNECTION": conn_name,
    "DB_ENGINE": conn_name,
    "DB_HOST": db_host,
    "DB_PORT": db_port,
    "DB_NAME": db_name,
    "DB_DATABASE": db_name,
    "DB_USER": db_user,
    "DB_USERNAME": db_user,
    "DB_PASSWORD": db_pass,
    "DATABASE_URL": db_url,
    "DJANGO_MEDIA_ROOT": "/srv/media",
    "DJANGO_STATIC_ROOT": "/srv/static",
    "DJANGO_LOG_DIR": "/var/log/app",
}

out = []
seen = set()
for line in Path(src).read_text(encoding="utf-8").splitlines():
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in line:
        key = line.split("=", 1)[0].strip()
        if key in mapping:
            out.append(f"{key}={mapping[key]}")
            seen.add(key)
            continue
    out.append(line)

for key in ("DB_HOST", "DB_PORT", "DB_NAME", "DB_USER", "DB_PASSWORD",
            "DJANGO_MEDIA_ROOT", "DJANGO_STATIC_ROOT", "DJANGO_LOG_DIR"):
    if key not in seen:
        out.append(f"{key}={mapping[key]}")

Path(dst).write_text("\n".join(out) + "\n", encoding="utf-8")
PY
    chown root:root "$deploy/app.env"
    chmod 0600 "$deploy/app.env"

    cat > "$db_creds_file" <<EOF
# Database credentials generated by ${SCRIPT_NAME} v${SCRIPT_VERSION}
# Application: ${APP_NAME} (django / ${DB_ENGINE})
DB_CONNECTION=$([[ "$DB_ENGINE" == "mariadb" ]] && echo "mysql" || echo "postgresql")
DB_HOST=${network_gateway}
DB_PORT=${DB_PORT}
DB_NAME=${APP_NAME}
DB_USER=${APP_NAME}
DB_PASSWORD=${db_password}
DATABASE_URL=${db_url}
EOF
    chown root:root "$db_creds_file"
    chmod 0600 "$db_creds_file"

    cat > "$deploy/build/Dockerfile" <<'EOF'
FROM local/django:3.14
USER root
COPY requirements.txt /tmp/requirements.txt
RUN python -m pip install -r /tmp/requirements.txt \
    && python -m gunicorn --version \
    && rm /tmp/requirements.txt
USER 10001:10001
EOF

    cat > "$deploy/docker-compose.yml" <<EOF
services:
  django:
    build: ./build
    container_name: "$APP_NAME-django"
    user: "10001:$nginx_gid"
    restart: unless-stopped
    init: true
    read_only: true
    security_opt:
      - no-new-privileges:true
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "5"
    healthcheck:
      test: ["CMD-SHELL", "test -S /run/django/app.sock && kill -0 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 30s
    environment:
      TZ: Asia/Jakarta
    env_file:
      - ./app.env
    tmpfs:
      - /tmp:rw,noexec,nosuid,size=128m
    volumes:
      - "$app_dir:/app:ro"
      - "$run_dir:/run/django"
      - "$static_dir:/srv/static"
      - "$media_dir:/srv/media"
      - "$logs_dir:/var/log/app:rw"
$postgres_mount
    cpus: "2.0"
    mem_limit: 1g
    pids_limit: 100
    ulimits:
      nofile:
        soft: 65535
        hard: 65535
    stop_grace_period: 30s
    networks:
      - $network_name
    command:
      - python
      - -m
      - gunicorn
      - --bind=unix:/run/django/app.sock
      - --umask=0o007
      - --workers=2
      - --access-logfile=-
      - --error-logfile=-
      - "$DJANGO_WSGI"

networks:
  $network_name:
    external: true
    name: $network_name
EOF

    cat > "$vhost" <<EOF
server {
    listen 80;
    server_name $DOMAIN_NAME;

    # Anti Origin-Bypass: HANYA izinkan trafik dari localhost & IP Brebes-WAF
    include $NGINX_WAF_ALLOW_CONFIG;

    client_max_body_size $CLIENT_MAX_BODY_SIZE;
    access_log /var/log/nginx/$APP_NAME.access.log;
    error_log /var/log/nginx/$APP_NAME.error.log warn;

    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    set \$forwarded_proto \$http_x_forwarded_proto;
    if (\$forwarded_proto = "") {
        set \$forwarded_proto \$scheme;
    }

    location /static/ {
        alias $static_dir/;
        autoindex off;
    }

    location /media/ {
        alias $media_dir/;
        autoindex off;
    }

    location / {
        proxy_pass http://unix:$run_dir/app.sock;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$forwarded_proto;
    }

    location ~ /\.(?!well-known).* {
        deny all;
    }

    location ~* \.(env|ini|log|sql|bak|backup|old|orig|save|swp)$ {
        deny all;
    }
}
EOF

    chmod 0644 "$deploy/docker-compose.yml" "$vhost"
    chown root:root "$deploy/docker-compose.yml" "$vhost"

    docker compose -f "$deploy/docker-compose.yml" config --quiet || die "Compose Django tidak valid."
    docker compose -f "$deploy/docker-compose.yml" build || die "Build gagal. Konfigurasi tersedia di $deploy."
    ln -s "$vhost" "$link"
    if ! nginx -t; then
        rm -f -- "$link"
        die "Validasi Nginx gagal. Symlink Django dilepas."
    fi

    if [[ "$DB_ENGINE" == "postgresql" ]]; then
        configure_postgres_hba "$APP_NAME" "$network_subnet" \
            || die "Gagal mengatur akses PostgreSQL untuk ${APP_NAME}. Konfigurasi tersedia di $deploy."
    fi

    # Application Registry (Wazuh/DefenseOps compatible)
    install -d -o root -g root -m 0750 "$MONITORING_APPLICATIONS_DIR"
    registry_tmp="$(mktemp "${MONITORING_APPLICATIONS_DIR}/.${APP_NAME}.XXXXXX")"
    cat > "$registry_tmp" <<EOF
{
  "integration": "docker-django",
  "application": "${APP_NAME}",
  "container": "${APP_NAME}-django",
  "python_version": "3.14",
  "framework": "django",
  "db_engine": "${DB_ENGINE}",
  "source": "${app_dir}",
  "writable": ["${media_dir}", "${logs_dir}"],
  "compose": "${deploy}/docker-compose.yml",
  "nginx_config": "${vhost}",
  "monitoring": {
    "fim": true,
    "docker_health": true,
    "security": true,
    "malware": false,
    "php_fpm": false
  }
}
EOF
    chown root:root "$registry_tmp"
    chmod 0640 "$registry_tmp"
    mv -f "$registry_tmp" "$registry_file"

    cat <<SUMMARY

Application Django berhasil dibuat. (${SCRIPT_NAME} v${SCRIPT_VERSION})

============================================================
Ringkasan
============================================================
Application  : ${APP_NAME} (django / Python 3.14)
Domain       : ${DOMAIN_NAME} (WAF-only: ${NGINX_WAF_ALLOW_CONFIG})
Source (RO)  : ${app_dir} (container: /app)
Media/Upload : ${media_dir} (container: /srv/media)
Static       : ${static_dir} (container: /srv/static)
Logs         : ${logs_dir} (container: /var/log/app)
Socket/Run   : ${run_dir} (container: /run/django)
Backup       : ${backup_dir}
Env Template : ${env_template}
App Env      : ${deploy}/app.env
DB Engine    : ${DB_ENGINE} (${network_gateway}:${DB_PORT})
DB Name/User : ${APP_NAME}
DB Creds     : ${db_creds_file}
Compose      : ${deploy}/docker-compose.yml
Nginx Config : ${vhost}
Registry     : ${registry_file}
============================================================

Langkah berikutnya:
  1. Periksa app.env      : cat ${deploy}/app.env
  2. Jalankan migrasi & collectstatic di dalam container
  3. Jalankan container   : cd ${deploy} && docker compose up -d
  4. Reload Nginx         : systemctl reload nginx
  5. Test via Brebes-WAF  : curl -I http://${DOMAIN_NAME}

SUMMARY
}


# ==============================================================================
# PARSE ARGUMENTS
# ==============================================================================

DJANGO_SOURCE=""
DJANGO_REPO=""
DJANGO_BRANCH=""
DJANGO_WSGI=""
DJANGO_ENV=""
APP_NAME=""
PHP_VERSION=""
FRAMEWORK=""
DOMAIN_NAME=""
CLIENT_MAX_BODY_SIZE="8m"
SEEN_NAME=0
SEEN_PHP=0
SEEN_FRAMEWORK=0
SEEN_DOMAIN=0
SEEN_MAX_BODY=0
SEEN_ENABLE_FEATURE=0
ENABLE_FEATURES_RAW=""
ENABLE_REDIS=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --name)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "Opsi --name memerlukan nilai."
            [[ "$SEEN_NAME" -eq 0 ]] || die "Opsi --name tidak boleh diulang."
            APP_NAME="$2"; SEEN_NAME=1; shift 2
            ;;
        --php)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "Opsi --php memerlukan nilai."
            [[ "$SEEN_PHP" -eq 0 ]] || die "Opsi --php tidak boleh diulang."
            PHP_VERSION="$2"; SEEN_PHP=1; shift 2
            ;;
        --source|--repo|--branch|--wsgi|--env-file)
            [[ $# -ge 2 && -n "${2:-}" && "$2" != --* ]] || die "Opsi $1 memerlukan nilai."
            case "$1" in
                --source) [[ -z "$DJANGO_SOURCE" ]] || die "--source diulang."; DJANGO_SOURCE="$2" ;;
                --repo) [[ -z "$DJANGO_REPO" ]] || die "--repo diulang."; DJANGO_REPO="$2" ;;
                --branch) [[ -z "$DJANGO_BRANCH" ]] || die "--branch diulang."; DJANGO_BRANCH="$2" ;;
                --wsgi) [[ -z "$DJANGO_WSGI" ]] || die "--wsgi diulang."; DJANGO_WSGI="$2" ;;
                --env-file) [[ -z "$DJANGO_ENV" ]] || die "--env-file diulang."; DJANGO_ENV="$2" ;;
            esac
            shift 2
            ;;
        --framework)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "Opsi --framework memerlukan nilai."
            [[ "$SEEN_FRAMEWORK" -eq 0 ]] || die "Opsi --framework tidak boleh diulang."
            FRAMEWORK="$2"; SEEN_FRAMEWORK=1; shift 2
            ;;
        --domain)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "Opsi --domain memerlukan nilai."
            [[ "$SEEN_DOMAIN" -eq 0 ]] || die "Opsi --domain tidak boleh diulang."
            DOMAIN_NAME="$2"; SEEN_DOMAIN=1; shift 2
            ;;
        --max-body)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "Opsi --max-body memerlukan nilai."
            [[ "$SEEN_MAX_BODY" -eq 0 ]] || die "Opsi --max-body tidak boleh diulang."
            CLIENT_MAX_BODY_SIZE="$2"; SEEN_MAX_BODY=1; shift 2
            ;;
        --enable-feature)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "Opsi --enable-feature memerlukan daftar fitur dipisahkan koma."
            [[ "$SEEN_ENABLE_FEATURE" -eq 0 ]] || die "Opsi --enable-feature tidak boleh diulang."
            ENABLE_FEATURES_RAW="$2"; SEEN_ENABLE_FEATURE=1; shift 2
            ;;
        --enable-redis)
            [[ "$ENABLE_REDIS" == "false" ]] || die "Opsi --enable-redis tidak boleh diulang."
            ENABLE_REDIS=true; shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        --version|-V)
            echo "${SCRIPT_NAME} version ${SCRIPT_VERSION}"
            exit 0
            ;;
        --*)
            die "Opsi tidak dikenal: $1"
            ;;
        *)
            die "Argumen posisi tidak didukung: $1. Gunakan opsi bernama; lihat --help."
            ;;
    esac
done

[[ -n "$APP_NAME" ]] || die "Opsi --name wajib diisi."
[[ -n "$FRAMEWORK" ]] || die "Opsi --framework wajib diisi."
[[ -n "$DOMAIN_NAME" ]] || die "Opsi --domain wajib diisi."

[[ "$EUID" -eq 0 ]] || die "Script harus dijalankan sebagai root."

# Nginx size syntax: positive integer optionally followed by k, m, or g.
[[ "$CLIENT_MAX_BODY_SIZE" =~ ^[1-9][0-9]*[kKmMgG]?$ ]] \
    || die "Nilai --max-body tidak valid: ${CLIENT_MAX_BODY_SIZE}. Gunakan ukuran positif seperti 512k, 8m, 16m, atau 1g."


# ==============================================================================
# VALIDATE APPLICATION NAME & DOMAIN
# ==============================================================================

[[ "$APP_NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] \
    || die "Nama aplikasi tidak valid: $APP_NAME"
[[ "$APP_NAME" != "." && "$APP_NAME" != ".." ]] \
    || die "Nama aplikasi tidak valid."
[[ "$APP_NAME" != */* ]] \
    || die "Nama aplikasi tidak boleh mengandung '/'."

DOMAIN_REGEX='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$'
[[ "$DOMAIN_NAME" =~ $DOMAIN_REGEX ]] \
    || die "Domain tidak valid: $DOMAIN_NAME"
DOMAIN_NAME="$(printf '%s' "$DOMAIN_NAME" | tr '[:upper:]' '[:lower:]')"


# ==============================================================================
# DISPATCH DJANGO
# ==============================================================================

if [[ "$FRAMEWORK" == "django" ]]; then
    create_django_app
    exit 0
fi

[[ -z "$DJANGO_SOURCE" && -z "$DJANGO_REPO" && -z "$DJANGO_BRANCH" && -z "$DJANGO_WSGI" && -z "$DJANGO_ENV" ]] || die "Opsi Django tidak berlaku untuk PHP."
[[ -n "$PHP_VERSION" ]] || die "Opsi --php wajib diisi."

# Security baseline: disable process-execution functions unless explicitly allowed.
DANGEROUS_PHP_FEATURES=(exec system shell_exec passthru popen proc_open)
ENABLE_FEATURES=()
DISABLED_FEATURES=()

if [[ "$SEEN_ENABLE_FEATURE" -eq 1 ]]; then
    [[ "$ENABLE_FEATURES_RAW" != ,* && "$ENABLE_FEATURES_RAW" != *, && "$ENABLE_FEATURES_RAW" != *,,* ]] \
        || die "Format --enable-feature tidak valid. Gunakan daftar dipisahkan koma, misalnya exec,proc_open."

    IFS=',' read -r -a ENABLE_FEATURES <<< "$ENABLE_FEATURES_RAW"
    declare -A FEATURE_SEEN=()
    for feature in "${ENABLE_FEATURES[@]}"; do
        [[ "$feature" =~ ^[a-z_]+$ ]] || die "Nama fitur tidak valid: '${feature}'."
        case "$feature" in
            exec|system|shell_exec|passthru|popen|proc_open) ;;
            *) die "Fitur tidak dikenal: '${feature}'. Pilihan: exec, system, shell_exec, passthru, popen, proc_open." ;;
        esac
        [[ -z "${FEATURE_SEEN[$feature]+x}" ]] || die "Fitur diulang: '${feature}'."
        FEATURE_SEEN[$feature]=1
    done
fi

for feature in "${DANGEROUS_PHP_FEATURES[@]}"; do
    allowed=0
    for enabled in "${ENABLE_FEATURES[@]}"; do
        [[ "$feature" == "$enabled" ]] && allowed=1 && break
    done
    [[ "$allowed" -eq 1 ]] || DISABLED_FEATURES+=("$feature")
done

DISABLE_FUNCTIONS="$(IFS=,; printf '%s' "${DISABLED_FEATURES[*]}")"
ENABLED_FEATURES_DISPLAY="$(IFS=,; printf '%s' "${ENABLE_FEATURES[*]}")"
[[ -n "$ENABLED_FEATURES_DISPLAY" ]] || ENABLED_FEATURES_DISPLAY="(tidak ada; semua fitur berisiko dinonaktifkan)"
log "PHP enabled features: ${ENABLED_FEATURES_DISPLAY}"
log "PHP disabled_functions: ${DISABLE_FUNCTIONS}"


# ==============================================================================
# VALIDATE PHP VERSION & FRAMEWORK
# ==============================================================================

case "$PHP_VERSION" in
    7.4|8.2|8.3|8.4|8.5) ;;
    *) die "PHP version tidak didukung: $PHP_VERSION" ;;
esac

if [[ "$ENABLE_REDIS" == "true" && "$PHP_VERSION" == "7.4" ]]; then
    die "PHP 7.4 tidak mendukung Redis."
fi

case "$FRAMEWORK" in
    laravel|ci|generic) ;;
    *) die "Framework tidak didukung: $FRAMEWORK" ;;
esac


# ==============================================================================
# CHECK REQUIREMENTS
# ==============================================================================

command -v docker >/dev/null 2>&1 || die "Docker tidak ditemukan."
command -v nginx >/dev/null 2>&1  || die "Nginx tidak ditemukan."
docker compose version >/dev/null 2>&1 || die "Docker Compose plugin tidak ditemukan."


# ==============================================================================
# TRUSTED REVERSE PROXY / REAL CLIENT IP & WAF-ONLY ALLOWLIST
# ==============================================================================

[[ -f "$NGINX_REALIP_CONFIG" ]] \
    || die "Konfigurasi trusted reverse proxy tidak ditemukan: ${NGINX_REALIP_CONFIG}. Jalankan manage-nginx-realip.sh init terlebih dahulu."

grep -Eq '^[[:space:]]*real_ip_header[[:space:]]+X-Forwarded-For;' "$NGINX_REALIP_CONFIG" \
    || die "real_ip_header X-Forwarded-For tidak ditemukan di ${NGINX_REALIP_CONFIG}."

grep -Eq '^[[:space:]]*real_ip_recursive[[:space:]]+on;' "$NGINX_REALIP_CONFIG" \
    || die "real_ip_recursive on tidak ditemukan di ${NGINX_REALIP_CONFIG}."

[[ -f "$NGINX_WAF_ALLOW_CONFIG" ]] \
    || die "Konfigurasi WAF allowlist tidak ditemukan: ${NGINX_WAF_ALLOW_CONFIG}. Jalankan manage-nginx-realip.sh init dan add <IP_BREBES_WAF>."

log "Trusted reverse proxy config: ${NGINX_REALIP_CONFIG}"
log "WAF-only allowlist config   : ${NGINX_WAF_ALLOW_CONFIG}"
log "Nginx client_max_body_size  : ${CLIENT_MAX_BODY_SIZE}"


# ==============================================================================
# DATABASE CLIENT DETECTION & ROOT CHECK (PHP-FPM)
# ==============================================================================

detect_db_engine
if [[ "$DB_ENGINE" != "mariadb" ]]; then
    die "Aplikasi PHP-FPM saat ini memerlukan MariaDB/MySQL aktif di VM (terdeteksi: ${DB_ENGINE})."
fi

log "Memeriksa root MySQL/MariaDB tanpa password..."
if ! env -u MYSQL_PWD "$DATABASE_CLIENT" -u root -e "SELECT 1;" >/dev/null 2>&1; then
    die "User root MySQL/MariaDB tidak dapat login tanpa password. Pastikan root menggunakan akses socket/akun tanpa password."
fi
log "Root MySQL/MariaDB dapat login tanpa password."


# ==============================================================================
# APPLICATION PATHS
# ==============================================================================

APP_ROOT="${APPS_DIR}/${APP_NAME}"
APP_HTDOCS="${APP_ROOT}/htdocs"
APP_WRITABLE="${APP_ROOT}/data/writable"
APP_LOGS="${APP_ROOT}/logs"
APP_BACKUP="${APP_ROOT}/backup"
APP_COMPOSER="${APP_ROOT}/composer"
APP_STORAGE_APP="${APP_ROOT}/data/storage-app"
APP_STORAGE_FRAMEWORK="${APP_ROOT}/data/storage-framework"
APP_STORAGE_LOGS="${APP_ROOT}/data/storage-logs"
APP_BOOTSTRAP_CACHE="${APP_ROOT}/data/bootstrap-cache"

DOCKER_APP_ROOT="${DOCKER_APPS_DIR}/${APP_NAME}"
FPM_CONFIG="${DOCKER_APP_ROOT}/zz-custom.conf"
PHP_SECURITY_CONFIG="${DOCKER_APP_ROOT}/zz-security.ini"
COMPOSE_FILE="${DOCKER_APP_ROOT}/docker-compose.yml"

APP_REGISTRY_FILE="${MONITORING_APPLICATIONS_DIR}/${APP_NAME}.json"

NGINX_FILE="${NGINX_AVAILABLE}/${APP_NAME}.conf"
NGINX_LINK="${NGINX_ENABLED}/${APP_NAME}.conf"
SOCKET_PATH="${PHP_RUN_DIR}/${APP_NAME}.sock"

IMAGE_NAME="local/php:${PHP_VERSION}"
NETWORK_NAME="${APP_NAME}-network"
CONTAINER_NAME="${APP_NAME}-php"

DB_NAME="${APP_NAME}"
DB_USER="${APP_NAME}"
DB_CREDENTIALS_FILE="${DOCKER_APP_ROOT}/db-credentials.env"
REDIS_CREDENTIALS_FILE="${DOCKER_APP_ROOT}/redis-credentials.env"


# ==============================================================================
# CHECK EXISTING TARGETS
# ==============================================================================

for path in \
    "$APP_ROOT" \
    "$DOCKER_APP_ROOT" \
    "$NGINX_FILE" \
    "$NGINX_LINK" \
    "$APP_REGISTRY_FILE"
do
    [[ ! -e "$path" && ! -L "$path" ]] \
        || die "Target sudah ada: $path"
done


# ==============================================================================
# DATABASE PREFLIGHT & CONFLICT CHECK
# ==============================================================================

log "Memeriksa koneksi database..."
"${DATABASE_CLIENT}" -e "SELECT 1;" >/dev/null 2>&1 \
    || die "Tidak dapat terhubung ke MySQL/MariaDB menggunakan akun saat ini."

DB_EXISTS="$("${DATABASE_CLIENT}" -Nse "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='${DB_NAME}';")"
DB_USER_EXISTS="$("${DATABASE_CLIENT}" -Nse "SELECT COUNT(*) FROM mysql.user WHERE User='${DB_USER}';")"

DB_CONFLICT=0
[[ "$DB_EXISTS" != "0" ]] && { warn "Database sudah ada: ${DB_NAME}"; DB_CONFLICT=1; }
[[ "$DB_USER_EXISTS" != "0" ]] && { warn "Database user sudah ada: ${DB_USER}"; DB_CONFLICT=1; }

if [[ "$DB_CONFLICT" -ne 0 ]]; then
    die "Database atau database user sudah ada. Script tidak akan mengubah atau menghapus data existing."
fi
log "Database dan database user belum digunakan."


# ==============================================================================
# CHECK PHP IMAGE & REDIS PREFLIGHT
# ==============================================================================

docker image inspect "$IMAGE_NAME" >/dev/null 2>&1 \
    || die "Image tidak ditemukan: $IMAGE_NAME"

if [[ "$ENABLE_REDIS" == "true" ]]; then
    log "Memeriksa integrasi Redis..."
    [[ -f "$REDIS_ENV_FILE" && -r "$REDIS_ENV_FILE" ]] \
        || die "File konfigurasi Redis tidak ditemukan/tidak dapat dibaca: ${REDIS_ENV_FILE}."

    REDIS_PASSWORD="$(sed -n 's/^REDIS_PASSWORD=//p' "$REDIS_ENV_FILE" | head -n 1)"
    [[ -n "$REDIS_PASSWORD" ]] \
        || die "REDIS_PASSWORD tidak ditemukan di ${REDIS_ENV_FILE}."

    docker network inspect "$REDIS_NETWORK" >/dev/null 2>&1 \
        || die "Docker network Redis tidak ditemukan: ${REDIS_NETWORK}."

    REDIS_CONTAINER_STATE="$(docker inspect -f '{{.State.Status}}' "$REDIS_CONTAINER" 2>/dev/null || true)"
    [[ "$REDIS_CONTAINER_STATE" == "running" ]] \
        || die "Container Redis '${REDIS_CONTAINER}' tidak berjalan (status: ${REDIS_CONTAINER_STATE:-not-found})."

    REDIS_NETWORK_MEMBERS="$(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' "$REDIS_NETWORK")"
    [[ " ${REDIS_NETWORK_MEMBERS} " == *" ${REDIS_CONTAINER} "* ]] \
        || die "Container ${REDIS_CONTAINER} belum tergabung ke network ${REDIS_NETWORK}."

    PHP_MODULES="$(docker run --rm --entrypoint php "$IMAGE_NAME" -m 2>/dev/null)" \
        || die "Gagal memeriksa PHP modules pada image ${IMAGE_NAME}."
    grep -ixq 'redis' <<< "$PHP_MODULES" \
        || die "PHP extension Redis tidak ditemukan pada image ${IMAGE_NAME}."
    log "Redis OK: ${REDIS_CONTAINER} (${REDIS_NETWORK})"
fi

if [[ "$FRAMEWORK" == "laravel" ]]; then
    docker image inspect "composer:2" >/dev/null 2>&1 || {
        log "Pulling composer:2..."
        docker pull composer:2 >/dev/null || die "Gagal pull image composer:2."
    }
fi


# ==============================================================================
# DOCKER NETWORK
# ==============================================================================

log "Membuat Docker network..."
docker network inspect "$NETWORK_NAME" >/dev/null 2>&1 && die "Docker network sudah ada: $NETWORK_NAME"
docker network create --driver bridge "$NETWORK_NAME" >/dev/null || die "Gagal membuat Docker network: $NETWORK_NAME"

NETWORK_SUBNET="$(docker network inspect "$NETWORK_NAME" --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}')"
NETWORK_GATEWAY="$(docker network inspect "$NETWORK_NAME" --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}')"
[[ -n "$NETWORK_SUBNET" && -n "$NETWORK_GATEWAY" ]] || die "Subnet/Gateway Docker network tidak dapat ditentukan."

NETWORK_CIDR="${NETWORK_SUBNET#*/}"
NETWORK_BASE="${NETWORK_SUBNET%/*}"
IFS='.' read -r OCT1 OCT2 OCT3 OCT4 <<< "$NETWORK_BASE"
case "$NETWORK_CIDR" in
    8)  DB_HOST_PATTERN="${OCT1}.%" ;;
    16) DB_HOST_PATTERN="${OCT1}.${OCT2}.%" ;;
    24) DB_HOST_PATTERN="${OCT1}.${OCT2}.${OCT3}.%" ;;
    *)  die "Subnet Docker tidak didukung: ${NETWORK_SUBNET}" ;;
esac
log "Docker subnet: ${NETWORK_SUBNET} | Gateway: ${NETWORK_GATEWAY} | DB host: ${DB_HOST_PATTERN}"


# ==============================================================================
# FRAMEWORK CONFIGURATION
# ==============================================================================

case "$FRAMEWORK" in
    laravel)
        DOCUMENT_ROOT="/var/apps/${APP_NAME}/htdocs/public"
        PHP_ROOT="/public"
        WRITABLE_MOUNTS="\
      - ${APP_STORAGE_APP}:/var/www/html/storage/app:rw
      - ${APP_STORAGE_FRAMEWORK}:/var/www/html/storage/framework:rw
      - ${APP_STORAGE_LOGS}:/var/www/html/storage/logs:rw
      - ${APP_BOOTSTRAP_CACHE}:/var/www/html/bootstrap/cache:rw"
        WRITABLE_DIRS="storage-app storage-framework storage-logs bootstrap-cache"
        WRITABLE_DENY='    location ~ ^/(storage|bootstrap/cache)/.*\.php$ {
        deny all;
    }'
        LARAVEL_STORAGE_LOCATION='    location ^~ /storage/ {
        location ~* \.php(?:/|$) {
            deny all;
        }
        try_files $uri =404;
    }'
        ;;
    ci)
        DOCUMENT_ROOT="/var/apps/${APP_NAME}/htdocs/public"
        PHP_ROOT="/public"
        WRITABLE_MOUNTS="\
      - ${APP_WRITABLE}:/var/www/html/writable:rw"
        WRITABLE_DIRS="cache logs session uploads"
        WRITABLE_DENY='    location ~ ^/writable/.*\.php$ {
        deny all;
    }'
        LARAVEL_STORAGE_LOCATION=""
        ;;
    generic)
        DOCUMENT_ROOT="/var/apps/${APP_NAME}/htdocs"
        PHP_ROOT=""
        WRITABLE_MOUNTS="\
      - ${APP_WRITABLE}:/var/www/html/data:rw"
        WRITABLE_DIRS="cache logs session uploads"
        WRITABLE_DENY='    location ~ ^/data/.*\.php$ {
        deny all;
    }'
        LARAVEL_STORAGE_LOCATION=""
        ;;
esac


# ==============================================================================
# CREATE DIRECTORIES & PERMISSIONS
# ==============================================================================

log "Membuat directory aplikasi..."
mkdir -p "$APP_HTDOCS" "$APP_WRITABLE" "$APP_LOGS" "$APP_BACKUP" "$DOCKER_APP_ROOT" "$PHP_RUN_DIR"

if [[ "$FRAMEWORK" == "laravel" ]]; then
    mkdir -p \
        "$APP_COMPOSER" \
        "$APP_HTDOCS/public" \
        "$APP_STORAGE_APP/public" \
        "$APP_STORAGE_FRAMEWORK/cache/data" \
        "$APP_STORAGE_FRAMEWORK/sessions" \
        "$APP_STORAGE_FRAMEWORK/views" \
        "$APP_STORAGE_LOGS" \
        "$APP_BOOTSTRAP_CACHE"
    ln -s ../storage/app/public "${APP_HTDOCS}/public/storage"
else
    for dir in $WRITABLE_DIRS; do
        mkdir -p "${APP_WRITABLE}/${dir}"
    done
fi

chown root:root "$APP_HTDOCS" && chmod 0755 "$APP_HTDOCS"
if [[ "$FRAMEWORK" == "laravel" ]]; then
    chown -R www-data:www-data "${APP_ROOT}/data"
    find "${APP_ROOT}/data" -type d -exec chmod 0750 {} \;
    find "${APP_ROOT}/data" -type f -exec chmod 0640 {} \;
else
    chown -R www-data:www-data "$APP_WRITABLE"
    find "$APP_WRITABLE" -type d -exec chmod 0750 {} \;
    find "$APP_WRITABLE" -type f -exec chmod 0640 {} \;
fi

chown -R www-data:www-data "$APP_LOGS"
find "$APP_LOGS" -type d -exec chmod 0750 {} \;
find "$APP_LOGS" -type f -exec chmod 0640 {} \;
chown root:root "$APP_BACKUP" && chmod 0750 "$APP_BACKUP"
chown root:www-data "$PHP_RUN_DIR" && chmod 0775 "$PHP_RUN_DIR"


# ==============================================================================
# CLAMAV ACL
# ==============================================================================

acl_has_entry() { getfacl -cp "$1" 2>/dev/null | grep -Fqx "$2"; }
ensure_acl_entry() { [[ -e "$1" || -L "$1" ]] || return 0; acl_has_entry "$1" "$2" || setfacl -m "$2" "$1"; }
ensure_default_acl_entry() { [[ -d "$1" ]] || return 0; getfacl -cpd "$1" 2>/dev/null | grep -Fqx "$2" || setfacl -d -m "$2" "$1"; }

configure_clamav_acl() {
    command -v setfacl >/dev/null 2>&1 || die "setfacl tidak ditemukan."
    command -v getfacl >/dev/null 2>&1 || die "getfacl tidak ditemukan."
    id clamav >/dev/null 2>&1 || die "User clamav tidak ditemukan."

    log "Memeriksa ACL ClamAV..."
    ensure_acl_entry "$APPS_DIR" "user:clamav:--x"
    ensure_acl_entry "$APP_ROOT" "user:clamav:r-x"

    local app_dirs=("$APP_HTDOCS" "$APP_WRITABLE" "$APP_LOGS" "$APP_BACKUP")
    local runtime_dirs=("$APP_LOGS")
    local dir

    if [[ "$FRAMEWORK" == "laravel" ]]; then
        app_dirs+=("${APP_ROOT}/data" "$APP_COMPOSER" "$APP_STORAGE_APP" "$APP_STORAGE_FRAMEWORK" "$APP_STORAGE_LOGS" "$APP_BOOTSTRAP_CACHE" "$APP_HTDOCS/public")
        runtime_dirs+=("$APP_STORAGE_APP" "$APP_STORAGE_FRAMEWORK" "$APP_STORAGE_LOGS" "$APP_BOOTSTRAP_CACHE")
    else
        runtime_dirs+=("$APP_WRITABLE")
        for dir in $WRITABLE_DIRS; do
            app_dirs+=("${APP_WRITABLE}/${dir}")
            runtime_dirs+=("${APP_WRITABLE}/${dir}")
        done
    fi

    for dir in "${app_dirs[@]}"; do [[ -d "$dir" ]] && ensure_acl_entry "$dir" "user:clamav:r-x"; done
    for dir in "${runtime_dirs[@]}"; do
        [[ -d "$dir" ]] || continue
        ensure_acl_entry "$dir" "user:clamav:r-x"
        ensure_default_acl_entry "$dir" "user:clamav:r-X"
    done
    ensure_acl_entry "$APP_BACKUP" "user:clamav:r-x"
    log "ACL ClamAV selesai."
}
configure_clamav_acl


# Composer binary (Laravel)
if [[ "$FRAMEWORK" == "laravel" ]]; then
    log "Menyiapkan Composer..."
    COMPOSER_TEMP_CONTAINER="${APP_NAME}-composer-bootstrap"
    docker rm -f "$COMPOSER_TEMP_CONTAINER" >/dev/null 2>&1 || true
    docker create --name "$COMPOSER_TEMP_CONTAINER" composer:2 >/dev/null || die "Gagal membuat temporary Composer container."
    docker cp "${COMPOSER_TEMP_CONTAINER}:/usr/bin/composer" "${APP_COMPOSER}/composer" || {
        docker rm -f "$COMPOSER_TEMP_CONTAINER" >/dev/null 2>&1 || true
        die "Gagal mengambil Composer binary dari composer:2."
    }
    docker rm -f "$COMPOSER_TEMP_CONTAINER" >/dev/null 2>&1 || true
    chown root:root "${APP_COMPOSER}/composer" && chmod 0755 "${APP_COMPOSER}/composer"
fi


# ==============================================================================
# DATABASE CREATION & CREDENTIALS
# ==============================================================================

if command -v openssl >/dev/null 2>&1; then
    DB_PASSWORD="$(openssl rand -hex 24)"
else
    DB_PASSWORD="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
fi
DB_PASSWORD_SQL="$(printf '%s' "$DB_PASSWORD" | sed "s/'/''/g")"

"${DATABASE_CLIENT}" <<SQL
CREATE DATABASE \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER '${DB_USER}'@'${DB_HOST_PATTERN}' IDENTIFIED BY '${DB_PASSWORD_SQL}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'${DB_HOST_PATTERN}';
FLUSH PRIVILEGES;
SQL
log "Database '${DB_NAME}' dan user '${DB_USER}'@'${DB_HOST_PATTERN}' berhasil dibuat."

cat > "$DB_CREDENTIALS_FILE" <<EOF
# Database credentials generated by ${SCRIPT_NAME} v${SCRIPT_VERSION}
# Application: ${APP_NAME}
DB_CONNECTION=mysql
DB_HOST=${NETWORK_GATEWAY}
DB_PORT=3306
DB_DATABASE=${DB_NAME}
DB_USERNAME=${DB_USER}
DB_PASSWORD=${DB_PASSWORD}
EOF
chown root:root "$DB_CREDENTIALS_FILE" && chmod 0600 "$DB_CREDENTIALS_FILE"

if [[ "$ENABLE_REDIS" == "true" ]]; then
    cat > "$REDIS_CREDENTIALS_FILE" <<EOF
# Redis credentials generated by ${SCRIPT_NAME} v${SCRIPT_VERSION}
# Application: ${APP_NAME}
REDIS_HOST=${REDIS_CONTAINER}
REDIS_PORT=6379
REDIS_PASSWORD=${REDIS_PASSWORD}
REDIS_CLIENT=phpredis
REDIS_DB=0
REDIS_CACHE_DB=1
REDIS_QUEUE_DB=2
EOF
    if [[ "$FRAMEWORK" == "laravel" ]]; then
        cat >> "$REDIS_CREDENTIALS_FILE" <<EOF
CACHE_STORE=redis
CACHE_DRIVER=redis
SESSION_DRIVER=redis
QUEUE_CONNECTION=redis
EOF
    fi
    chown root:root "$REDIS_CREDENTIALS_FILE" && chmod 0600 "$REDIS_CREDENTIALS_FILE"
fi


# ==============================================================================
# PHP-FPM, SECURITY INI & DOCKER COMPOSE
# ==============================================================================

cat > "$FPM_CONFIG" <<EOF
[${APP_NAME}]
user = www-data
group = www-data
listen = /run/php/${APP_NAME}.sock
listen.owner = www-data
listen.group = www-data
listen.mode = 0660
pm = dynamic
pm.max_children = 20
pm.start_servers = 3
pm.min_spare_servers = 2
pm.max_spare_servers = 5
pm.max_requests = 500
request_terminate_timeout = 120s
request_slowlog_timeout = 10s
slowlog = /proc/self/fd/2
catch_workers_output = yes
php_admin_flag[log_errors] = on
php_admin_value[error_log] = /proc/self/fd/2
clear_env = no
php_admin_flag[expose_php] = off
EOF

cat > "$PHP_SECURITY_CONFIG" <<EOF
; Generated by ${SCRIPT_NAME} v${SCRIPT_VERSION}
; Application: ${APP_NAME}
; Features explicitly enabled: ${ENABLED_FEATURES_DISPLAY}
disable_functions = ${DISABLE_FUNCTIONS}
EOF

cat > "$COMPOSE_FILE" <<EOF
services:
  php:
    image: ${IMAGE_NAME}
    container_name: ${CONTAINER_NAME}
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "5"
    restart: unless-stopped
    healthcheck:
      test: ["CMD-SHELL", "php-fpm -t >/dev/null 2>&1 && kill -0 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 30s
    working_dir: /var/www/html
    read_only: true
    security_opt:
      - no-new-privileges:true
    tmpfs:
      - /tmp:rw,noexec,nosuid,size=128m
    volumes:
      - ${APP_HTDOCS}:/var/www/html:ro
$(if [[ "$FRAMEWORK" == "laravel" ]]; then
    printf '      - %s/composer:/usr/local/bin/composer:ro\n' "${APP_COMPOSER}"
fi)
${WRITABLE_MOUNTS}
      - ${PHP_RUN_DIR}:/run/php:rw
      - ${APP_LOGS}:/var/log/app:rw
      - ${FPM_CONFIG}:/usr/local/etc/php-fpm.d/zz-custom.conf:ro
      - ${PHP_SECURITY_CONFIG}:/usr/local/etc/php/conf.d/zz-security.ini:ro
$(if [[ "$ENABLE_REDIS" == "true" ]]; then
    printf '    env_file:\n      - %s\n' "${REDIS_CREDENTIALS_FILE}"
fi)
    environment:
      TZ: Asia/Jakarta
    cpus: "2.0"
    mem_limit: 1g
    pids_limit: 100
    ulimits:
      nofile:
        soft: 65535
        hard: 65535
    stop_grace_period: 30s
    networks:
      - ${NETWORK_NAME}
$(if [[ "$ENABLE_REDIS" == "true" ]]; then
    printf '      - redis-shared\n'
fi)

networks:
  ${NETWORK_NAME}:
    name: ${NETWORK_NAME}
    driver: bridge
$(if [[ "$ENABLE_REDIS" == "true" ]]; then
    cat <<REDIS_NETWORK_YAML
  redis-shared:
    external: true
    name: ${REDIS_NETWORK}
REDIS_NETWORK_YAML
fi)
EOF


# ==============================================================================
# NGINX VIRTUAL HOST (Anti Origin-Bypass)
# ==============================================================================

log "Membuat Nginx virtual host..."

cat > "$NGINX_FILE" <<EOF
server {
    listen 80;
    server_name ${DOMAIN_NAME};

    # Anti Origin-Bypass: HANYA izinkan trafik dari localhost & IP Brebes-WAF
    include ${NGINX_WAF_ALLOW_CONFIG};

    root ${DOCUMENT_ROOT};
    index index.php index.html;
    charset utf-8;
    client_max_body_size ${CLIENT_MAX_BODY_SIZE};

    access_log /var/log/nginx/${APP_NAME}.access.log;
    error_log /var/log/nginx/${APP_NAME}.error.log warn;

    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

${LARAVEL_STORAGE_LOCATION}

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php$ {
        try_files \$uri =404;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME /var/www/html${PHP_ROOT}\$fastcgi_script_name;
        fastcgi_param DOCUMENT_ROOT /var/www/html${PHP_ROOT};
        fastcgi_param HTTP_PROXY "";
        fastcgi_pass unix:${SOCKET_PATH};
        fastcgi_connect_timeout 10s;
        fastcgi_send_timeout 120s;
        fastcgi_read_timeout 120s;
    }

    location ~ /\.(?!well-known).* {
        deny all;
    }

    location ~* \.(env|ini|log|sql|bak|backup|old|orig|save|swp)$ {
        deny all;
    }

${WRITABLE_DENY}
}
EOF

chmod 0644 "$FPM_CONFIG" "$PHP_SECURITY_CONFIG" "$COMPOSE_FILE" "$NGINX_FILE"
chown root:root "$FPM_CONFIG" "$PHP_SECURITY_CONFIG" "$COMPOSE_FILE" "$NGINX_FILE"


# ==============================================================================
# VALIDATE & ENABLE
# ==============================================================================

log "Testing Docker Compose configuration..."
docker compose -f "$COMPOSE_FILE" config >/dev/null || die "Docker Compose configuration tidak valid."

log "Testing konfigurasi Nginx..."
ln -s "$NGINX_FILE" "$NGINX_LINK"
if ! nginx -t; then
    rm -f -- "$NGINX_LINK"
    die "nginx -t gagal. Symlink virtual host dilepas."
fi
log "Nginx virtual host diaktifkan: ${NGINX_LINK}"


# ==============================================================================
# DOCKER-PHP APPLICATION REGISTRY (Managed by DefenseOps / Wazuh inotify)
# ==============================================================================

case "$FRAMEWORK" in
    laravel)    REGISTRY_WRITABLE="${APP_ROOT}/data" ;;
    ci|generic) REGISTRY_WRITABLE="$APP_WRITABLE" ;;
    *)          die "Framework tidak dikenal saat membangun Registry: ${FRAMEWORK}" ;;
esac

install -d -o root -g root -m 0750 "$MONITORING_APPLICATIONS_DIR"
REGISTRY_TMP="$(mktemp "${MONITORING_APPLICATIONS_DIR}/.${APP_NAME}.XXXXXX")"

cat > "$REGISTRY_TMP" <<EOF
{
  "integration": "docker-php",
  "application": "${APP_NAME}",
  "container": "${CONTAINER_NAME}",
  "php_version": "${PHP_VERSION}",
  "framework": "${FRAMEWORK}",
  "source": "${APP_HTDOCS}",
  "writable": "${REGISTRY_WRITABLE}",
  "compose": "${COMPOSE_FILE}",
  "nginx_config": "${NGINX_FILE}",
  "fpm_pool": "${FPM_CONFIG}",
  "php_security_config": "${PHP_SECURITY_CONFIG}",
  "monitoring": {
    "fim": true,
    "docker_health": true,
    "security": true,
    "malware": false,
    "php_fpm": true
  }
}
EOF

chown root:root "$REGISTRY_TMP"
chmod 0640 "$REGISTRY_TMP"
mv -f "$REGISTRY_TMP" "$APP_REGISTRY_FILE"

FIM_STATUS="managed-by-defenseops-inotify"
log "Registry aplikasi tersimpan: ${APP_REGISTRY_FILE}"
log "FIM dikelola otomatis oleh daemon defenseops-docker-php-inotify (tanpa modifikasi ossec.conf)."


# ==============================================================================
# FINAL SUMMARY
# ==============================================================================

cat <<SUMMARY

Application berhasil dibuat. (${SCRIPT_NAME} v${SCRIPT_VERSION})

============================================================
Ringkasan
============================================================
Application  : ${APP_NAME} (${FRAMEWORK} / PHP ${PHP_VERSION})
Domain       : ${DOMAIN_NAME} (WAF-only: ${NGINX_WAF_ALLOW_CONFIG})
Max Body     : ${CLIENT_MAX_BODY_SIZE}
Source       : ${APP_HTDOCS}
Writable     : ${REGISTRY_WRITABLE}
Logs         : ${APP_LOGS}
Compose      : ${COMPOSE_FILE}
Nginx Config : ${NGINX_FILE}
PHP Socket   : ${SOCKET_PATH}
DB           : ${DB_NAME} (User: ${DB_USER}@${DB_HOST_PATTERN})
DB Env       : ${DB_CREDENTIALS_FILE}
Redis        : $([[ "$ENABLE_REDIS" == "true" ]] && echo "enabled (${REDIS_CONTAINER})" || echo "disabled")
Registry     : ${APP_REGISTRY_FILE}
Wazuh FIM    : ${FIM_STATUS}
============================================================

Langkah berikutnya:
  1. Upload source code ke: ${APP_HTDOCS}
  2. Cek kredensial DB    : cat ${DB_CREDENTIALS_FILE}
  3. Jalankan container   : cd ${DOCKER_APP_ROOT} && docker compose up -d
  4. Reload Nginx         : systemctl reload nginx
  5. Test via Brebes-WAF  : curl -I http://${DOMAIN_NAME}

SUMMARY
