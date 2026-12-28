#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# delete-php-app.sh
# Backup and delete PHP application
# ============================================================

SCRIPT_NAME="delete-php-app.sh"
APP_INSTALL_ROOT="/opt/docker-php"
VERSION_FILE="${APP_INSTALL_ROOT}/.version"
if [[ -f "$VERSION_FILE" ]]; then
    SCRIPT_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
else
    SCRIPT_VERSION="1.3.0"
fi

# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------

APPS_DIR="/var/apps"
DOCKER_APPS_DIR="/opt/docker-apps"
BACKUP_DIR="/opt/docker-php/appsbackup"

NGINX_SITES_AVAILABLE="/etc/nginx/sites-available"
NGINX_SITES_ENABLED="/etc/nginx/sites-enabled"

MONITORING_REGISTRY_DIR="/var/lib/docker-php/monitoring/applications"

# ------------------------------------------------------------
# Usage & Input
# ------------------------------------------------------------

usage() {
    cat <<USAGE

${SCRIPT_NAME} v${SCRIPT_VERSION}
Backup and delete PHP application

Usage:
  $0 <app-name>
  $0 --version | -V
  $0 --help | -h

Example:
  $0 testa

USAGE
}

APP_NAME="${1:-}"

case "$APP_NAME" in
    --version|-V)
        echo "${SCRIPT_NAME} version ${SCRIPT_VERSION}"
        exit 0
        ;;
    --help|-h)
        usage
        exit 0
        ;;
    "")
        usage
        exit 1
        ;;
esac

# Root check
if [[ "$EUID" -ne 0 ]]; then
    echo "[ERROR] Script harus dijalankan sebagai root." >&2
    exit 1
fi

# Prevent dangerous path traversal / absolute path input
if [[ "$APP_NAME" == "." || "$APP_NAME" == ".." || ! "$APP_NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; then
    echo "[ERROR] Nama aplikasi tidak valid: $APP_NAME" >&2
    echo "[ERROR] Gunakan hanya huruf, angka, titik, underscore, dan dash (bukan '.' atau '..')." >&2
    exit 1
fi

# ------------------------------------------------------------
# Application paths
# ------------------------------------------------------------

APP_ROOT="${APPS_DIR}/${APP_NAME}"
APP_DOCKER="${DOCKER_APPS_DIR}/${APP_NAME}"

NGINX_AVAILABLE="${NGINX_SITES_AVAILABLE}/${APP_NAME}.conf"
NGINX_ENABLED="${NGINX_SITES_ENABLED}/${APP_NAME}.conf"

CONTAINER_NAME="${APP_NAME}-php"
NETWORK_NAME="${APP_NAME}-network"

# Database name follows application name
DB_NAME="${APP_NAME}"

# ------------------------------------------------------------
# Backup paths
# ------------------------------------------------------------

TIMESTAMP="$(date '+%Y-%m-%d_%H-%M-%S')"

BACKUP_ROOT="${BACKUP_DIR}/${APP_NAME}/${TIMESTAMP}"

APP_BACKUP="${BACKUP_ROOT}/app.tar.gz"
RESOURCE_BACKUP="${BACKUP_ROOT}/resources.tar.gz"
PERMISSION_BACKUP="${BACKUP_ROOT}/permissions-backup.txt"
DB_BACKUP="${BACKUP_ROOT}/database.sql.gz"
INFO_FILE="${BACKUP_ROOT}/backup-info.txt"

APP_REGISTRY_FILE="${MONITORING_REGISTRY_DIR}/${APP_NAME}.json"
NGINX_ACCESS_LOG="/var/log/nginx/${APP_NAME}.access.log"
NGINX_ERROR_LOG="/var/log/nginx/${APP_NAME}.error.log"
PHP_SOCKET="/run/php/${APP_NAME}.sock"

# ------------------------------------------------------------
# Basic checks & Client Auto-Detection
# ------------------------------------------------------------

if [[ ! -d "$APP_ROOT" ]]; then
    echo "[ERROR] Application tidak ditemukan: $APP_ROOT" >&2
    exit 1
fi

for cmd in docker tar gzip; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[ERROR] Command '$cmd' tidak ditemukan." >&2
        exit 1
    fi
done

DATABASE_CLIENT=""
if command -v mariadb >/dev/null 2>&1; then
    DATABASE_CLIENT="mariadb"
elif command -v mysql >/dev/null 2>&1; then
    DATABASE_CLIENT="mysql"
else
    echo "[ERROR] Database client (mariadb/mysql) tidak ditemukan." >&2
    exit 1
fi

DUMP_CLIENT=""
if command -v mariadb-dump >/dev/null 2>&1; then
    DUMP_CLIENT="mariadb-dump"
elif command -v mysqldump >/dev/null 2>&1; then
    DUMP_CLIENT="mysqldump"
else
    echo "[ERROR] Database dump tool (mariadb-dump/mysqldump) tidak ditemukan." >&2
    exit 1
fi

# ------------------------------------------------------------
# Header
# ------------------------------------------------------------

echo "============================================================"
echo " Backup & Delete PHP Application"
echo "============================================================"
echo
echo "Script      : ${SCRIPT_NAME}"
echo "Version     : ${SCRIPT_VERSION}"
echo "DB Client   : ${DATABASE_CLIENT} (dump: ${DUMP_CLIENT})"
echo
echo "Application : ${APP_NAME}"
echo "App root    : ${APP_ROOT}"
echo "Docker dir  : ${APP_DOCKER}"
echo "Container   : ${CONTAINER_NAME}"
echo "Network     : ${NETWORK_NAME}"
echo "Database    : ${DB_NAME}"
echo
echo "Nginx:"
echo "  Available : ${NGINX_AVAILABLE}"
echo "  Enabled   : ${NGINX_ENABLED}"
echo
echo "Backup      : ${BACKUP_ROOT}"
echo

echo "PERINGATAN:"
echo "Aplikasi, database, database user, Docker resources,"
echo "dan konfigurasi Nginx akan dihapus setelah backup berhasil."
echo
echo "Yang akan dihapus:"
echo "  - Database         : ${DB_NAME}"
echo "  - Database user    : ${APP_NAME}"
echo "  - Docker container : ${CONTAINER_NAME}"
echo "  - Docker network   : ${NETWORK_NAME}"
echo "  - Docker config    : ${APP_DOCKER}"
echo "  - Application      : ${APP_ROOT}"
echo "  - Nginx available  : ${NGINX_AVAILABLE}"
echo "  - Nginx enabled    : ${NGINX_ENABLED}"
echo "  - Nginx access log : ${NGINX_ACCESS_LOG} (+ rotated)"
echo "  - Nginx error log  : ${NGINX_ERROR_LOG} (+ rotated)"
echo "  - PHP-FPM socket   : ${PHP_SOCKET}"
echo "  - App registry     : ${APP_REGISTRY_FILE}"
echo "  - Resource backup  : ${RESOURCE_BACKUP}"
echo
echo "Database akan dibackup terlebih dahulu."
echo

# ------------------------------------------------------------
# First confirmation
# ------------------------------------------------------------

read -r -p "Ketik '${APP_NAME}' untuk melanjutkan: " CONFIRM

if [[ "$CONFIRM" != "$APP_NAME" ]]; then
    echo
    echo "[ABORT] Konfirmasi tidak sesuai."
    exit 1
fi

# ------------------------------------------------------------
# Prepare backup directory (restricted permissions)
# ------------------------------------------------------------

mkdir -p "$BACKUP_ROOT"
chown root:root "$BACKUP_ROOT"
chmod 700 "$BACKUP_ROOT"

echo
echo "============================================================"
echo "[1/7] Backup application"
echo "============================================================"

# Backup seluruh /var/apps/<app> dengan mempertahankan permission
tar \
    -czpf "$APP_BACKUP" \
    -C "$APPS_DIR" \
    "$APP_NAME"

chmod 600 "$APP_BACKUP"
echo "[OK] Application backup selesai: $APP_BACKUP"

# ------------------------------------------------------------
# Backup supporting resources created by create-php-app.sh
# ------------------------------------------------------------

echo
echo "============================================================"
echo "[1b/7] Backup Docker, Nginx, registry, and related resources"
echo "============================================================"

RESOURCE_PATHS=()
for path in \
    "opt/docker-apps/${APP_NAME}" \
    "etc/nginx/sites-available/${APP_NAME}.conf" \
    "etc/nginx/sites-enabled/${APP_NAME}.conf" \
    "var/lib/docker-php/monitoring/applications/${APP_NAME}.json" \
    "var/log/nginx/${APP_NAME}.access.log" \
    "var/log/nginx/${APP_NAME}.error.log"
do
    if [[ -e "/${path}" || -L "/${path}" ]]; then
        RESOURCE_PATHS+=("$path")
    fi
done

if (( ${#RESOURCE_PATHS[@]} > 0 )); then
    tar -czpf "$RESOURCE_BACKUP" -C / "${RESOURCE_PATHS[@]}"
else
    tar -czf "$RESOURCE_BACKUP" --files-from /dev/null
fi
chmod 600 "$RESOURCE_BACKUP"

if ! tar -tzf "$RESOURCE_BACKUP" >/dev/null 2>&1; then
    echo "[ERROR] Resource backup tidak valid. Tidak ada data yang dihapus." >&2
    exit 1
fi
echo "[OK] Resource backup valid: $RESOURCE_BACKUP"

# Snapshot permission global sebelum cleanup.
{
    echo "Timestamp: ${TIMESTAMP}"
    for path in "$APPS_DIR" "$APP_ROOT" "/run/php"; do
        if [[ -e "$path" ]]; then
            echo
            echo "===== STAT: $path ====="
            stat -c 'owner=%U:%G mode=%a type=%F' "$path" 2>&1 || true
            echo "===== ACL: $path ====="
            if command -v getfacl >/dev/null 2>&1; then
                getfacl -p "$path" 2>&1 || true
            else
                echo "getfacl tidak tersedia"
            fi
        fi
    done
} > "$PERMISSION_BACKUP"
chmod 600 "$PERMISSION_BACKUP"
echo "[OK] Permission snapshot: $PERMISSION_BACKUP"

# ------------------------------------------------------------
# Check database
# ------------------------------------------------------------

echo
echo "============================================================"
echo "[2/7] Memeriksa database"
echo "============================================================"

if ! "${DATABASE_CLIENT}" \
    --batch \
    --skip-column-names \
    -e "SELECT SCHEMA_NAME
        FROM INFORMATION_SCHEMA.SCHEMATA
        WHERE SCHEMA_NAME='${DB_NAME}';" \
    | grep -Fxq "$DB_NAME"; then

    echo "[ERROR] Database '${DB_NAME}' tidak ditemukan." >&2
    echo "Backup database dibatalkan. Tidak ada data yang dihapus."
    echo "Application backup yang sudah dibuat: $APP_BACKUP"
    exit 1
fi

echo "[OK] Database ditemukan: ${DB_NAME}"

# ------------------------------------------------------------
# Backup database
# ------------------------------------------------------------

echo
echo "============================================================"
echo "[3/7] Backup database"
echo "============================================================"

"${DUMP_CLIENT}" \
    --single-transaction \
    --routines \
    --triggers \
    "$DB_NAME" \
    | gzip > "$DB_BACKUP"

chmod 600 "$DB_BACKUP"
echo "[OK] Database backup selesai: $DB_BACKUP"

# ------------------------------------------------------------
# Validate backup
# ------------------------------------------------------------

echo
echo "============================================================"
echo "[4/7] Validasi backup"
echo "============================================================"

if ! tar -tzf "$APP_BACKUP" >/dev/null 2>&1; then
    echo "[ERROR] Application backup tidak valid. Tidak ada data yang dihapus." >&2
    exit 1
fi
echo "[OK] Application backup valid."

if ! gzip -t "$DB_BACKUP" >/dev/null 2>&1; then
    echo "[ERROR] Database backup tidak valid. Tidak ada data yang dihapus." >&2
    exit 1
fi
echo "[OK] Database backup valid."

if ! tar -tzf "$RESOURCE_BACKUP" >/dev/null 2>&1; then
    echo "[ERROR] Resource backup tidak valid. Tidak ada data yang dihapus." >&2
    exit 1
fi
echo "[OK] Resource backup valid."

# ------------------------------------------------------------
# Collect database users
# ------------------------------------------------------------

echo
echo "[CHECK] Memeriksa database user '${APP_NAME}'..."

DB_USER_HOSTS="$(
    "${DATABASE_CLIENT}" \
        --batch \
        --skip-column-names \
        -e "SELECT Host
            FROM mysql.user
            WHERE User='${APP_NAME}'
            ORDER BY Host;"
)"

if [[ -n "$DB_USER_HOSTS" ]]; then
    echo "[INFO] Database user ditemukan:"
    while IFS= read -r HOST; do
        [[ -z "$HOST" ]] && continue
        echo "  - ${APP_NAME}@${HOST}"
    done <<< "$DB_USER_HOSTS"
else
    echo "[INFO] Database user '${APP_NAME}' tidak ditemukan."
fi

# ------------------------------------------------------------
# Backup information
# ------------------------------------------------------------

cat > "$INFO_FILE" <<EOF
Application : ${APP_NAME}
Database    : ${DB_NAME}
Timestamp   : ${TIMESTAMP}
Hostname    : $(hostname)
Script      : ${SCRIPT_NAME} v${SCRIPT_VERSION}

Application root:
${APP_ROOT}

Docker configuration:
${APP_DOCKER}

Container:
${CONTAINER_NAME}

Network:
${NETWORK_NAME}

Nginx sites-available:
${NGINX_AVAILABLE}

Nginx sites-enabled:
${NGINX_ENABLED}

Database user:
${APP_NAME}

Database user hosts:
${DB_USER_HOSTS:-NONE}

Application backup:
${APP_BACKUP}

Database backup:
${DB_BACKUP}

Supporting resources backup:
${RESOURCE_BACKUP}

Permission snapshot:
${PERMISSION_BACKUP}

Application registry:
${APP_REGISTRY_FILE}

Nginx logs:
${NGINX_ACCESS_LOG}
${NGINX_ERROR_LOG}

PHP-FPM socket:
${PHP_SOCKET}
EOF
chmod 600 "$INFO_FILE"
echo "[OK] Backup metadata dibuat: $INFO_FILE"

# ------------------------------------------------------------
# Final confirmation before deletion
# ------------------------------------------------------------

echo
echo "============================================================"
echo " BACKUP BERHASIL"
echo "============================================================"
echo
echo "Backup aplikasi : OK"
echo "Backup database : OK"
echo "Backup resource : OK"
echo
echo "PERINGATAN FINAL:"
echo "  - Aplikasi        : ${APP_ROOT}"
echo "  - Docker config   : ${APP_DOCKER}"
echo "  - Nginx config    : ${NGINX_AVAILABLE}, ${NGINX_ENABLED}"
echo "  - Nginx logs      : ${NGINX_ACCESS_LOG}*, ${NGINX_ERROR_LOG}*"
echo "  - Registry/Socket : ${APP_REGISTRY_FILE}, ${PHP_SOCKET}"
echo "  - Database        : ${DB_NAME}"
echo "  - Database user   : ${APP_NAME}"
if [[ -n "$DB_USER_HOSTS" ]]; then
    while IFS= read -r HOST; do
        [[ -z "$HOST" ]] && continue
        echo "      * ${APP_NAME}@${HOST}"
    done <<< "$DB_USER_HOSTS"
else
    echo "      (tidak ditemukan)"
fi
echo
echo "Backup tetap tersedia di: ${BACKUP_ROOT}"
echo

read -r -p "Ketik 'DELETE' untuk menghapus aplikasi, database, dan user database: " DELETE_CONFIRM

if [[ "$DELETE_CONFIRM" != "DELETE" ]]; then
    echo
    echo "[ABORT] Penghapusan dibatalkan."
    echo "Backup tetap tersedia di: $BACKUP_ROOT"
    exit 0
fi

# ------------------------------------------------------------
# Drop database & users
# ------------------------------------------------------------

echo
echo "============================================================"
echo "[5/7] Menghapus database dan database user"
echo "============================================================"

if "${DATABASE_CLIENT}" -e "DROP DATABASE IF EXISTS \`${DB_NAME}\`;"; then
    echo "[OK] Database dihapus: ${DB_NAME}"
else
    echo "[ERROR] Gagal menghapus database: ${DB_NAME}" >&2
    echo "Application dan Docker resources BELUM dihapus."
    echo "Backup tetap tersedia di: ${BACKUP_ROOT}"
    exit 1
fi

if [[ -n "$DB_USER_HOSTS" ]]; then
    while IFS= read -r HOST; do
        [[ -z "$HOST" ]] && continue
        ESCAPED_HOST="${HOST//\'/\'\'}"
        if "${DATABASE_CLIENT}" -e "DROP USER IF EXISTS '${APP_NAME}'@'${ESCAPED_HOST}';"; then
            echo "[OK] Database user dihapus: ${APP_NAME}@${HOST}"
        else
            echo "[ERROR] Gagal menghapus database user: ${APP_NAME}@${HOST}" >&2
            echo "Application dan Docker resources BELUM dihapus."
            echo "Backup tetap tersedia di: ${BACKUP_ROOT}"
            exit 1
        fi
    done <<< "$DB_USER_HOSTS"
else
    echo "[INFO] Database user '${APP_NAME}' tidak ditemukan."
fi

# ------------------------------------------------------------
# Remove Docker resources
# ------------------------------------------------------------

echo
echo "============================================================"
echo "[6/7] Menghapus Docker resources"
echo "============================================================"

if docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    docker rm -f "$CONTAINER_NAME" >/dev/null
    echo "[OK] Container dihapus: ${CONTAINER_NAME}"
else
    echo "[INFO] Container tidak ditemukan: ${CONTAINER_NAME}"
fi

if docker network inspect "$NETWORK_NAME" >/dev/null 2>&1; then
    if docker network rm "$NETWORK_NAME" >/dev/null 2>&1; then
        echo "[OK] Network dihapus: ${NETWORK_NAME}"
    else
        echo "[WARNING] Network tidak dapat dihapus (mungkin masih digunakan container lain): ${NETWORK_NAME}"
    fi
else
    echo "[INFO] Network tidak ditemukan: ${NETWORK_NAME}"
fi

# ------------------------------------------------------------
# Remove Nginx configuration, validate, and reload
# ------------------------------------------------------------

echo
echo "[INFO] Menghapus konfigurasi Nginx..."

for nginx_file in "$NGINX_ENABLED" "$NGINX_AVAILABLE"; do
    if [[ -f "$nginx_file" || -L "$nginx_file" ]]; then
        rm -f -- "$nginx_file"
        echo "[OK] Dihapus: $nginx_file"
    else
        echo "[INFO] Tidak ditemukan: $nginx_file"
    fi
done

echo
echo "[CHECK] Validasi konfigurasi Nginx..."
if command -v nginx >/dev/null 2>&1 && nginx -t; then
    echo "[OK] Konfigurasi Nginx valid."
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl reload nginx; then
            echo "[OK] Nginx berhasil direload."
        else
            echo "[WARNING] Reload Nginx gagal. Lakukan reload manual."
        fi
    else
        echo "[WARNING] systemctl tidak ditemukan. Reload Nginx manual diperlukan."
    fi
else
    echo "[WARNING] nginx -t gagal atau binary nginx tidak ditemukan. Nginx tidak direload."
fi

# ------------------------------------------------------------
# Remove app-specific logs (including rotated), socket, and registry
# ------------------------------------------------------------

echo
echo "[INFO] Menghapus resource aplikasi di luar direktori aplikasi..."

shopt -s nullglob
for file in \
    "$NGINX_ACCESS_LOG" \
    "${NGINX_ACCESS_LOG}".* \
    "$NGINX_ERROR_LOG" \
    "${NGINX_ERROR_LOG}".*
do
    rm -f -- "$file"
    echo "[OK] Nginx log dihapus: $file"
done
shopt -u nullglob

if [[ -S "$PHP_SOCKET" || -e "$PHP_SOCKET" || -L "$PHP_SOCKET" ]]; then
    rm -f -- "$PHP_SOCKET"
    echo "[OK] PHP-FPM socket dihapus: $PHP_SOCKET"
else
    echo "[INFO] PHP-FPM socket tidak ditemukan: $PHP_SOCKET"
fi

if [[ -f "$APP_REGISTRY_FILE" || -L "$APP_REGISTRY_FILE" ]]; then
    rm -f -- "$APP_REGISTRY_FILE"
    echo "[OK] Application Registry dihapus: $APP_REGISTRY_FILE"
else
    echo "[INFO] Application Registry tidak ditemukan: $APP_REGISTRY_FILE"
fi

# ------------------------------------------------------------
# Remove application files
# ------------------------------------------------------------

echo
echo "============================================================"
echo "[7/7] Menghapus application files"
echo "============================================================"

if [[ -d "$APP_DOCKER" ]]; then
    rm -rf -- "$APP_DOCKER"
    echo "[OK] Docker configuration dihapus: ${APP_DOCKER}"
else
    echo "[INFO] Docker configuration tidak ditemukan: ${APP_DOCKER}"
fi

if [[ -d "$APP_ROOT" ]]; then
    rm -rf -- "$APP_ROOT"
    echo "[OK] Application dihapus: ${APP_ROOT}"
else
    echo "[INFO] Application directory tidak ditemukan: ${APP_ROOT}"
fi

# ------------------------------------------------------------
# Shared permission / ACL handling
# ------------------------------------------------------------

echo
echo "[INFO] Memeriksa permission dan ACL shared..."

OTHER_APP_DIRS=0
if [[ -d "$APPS_DIR" ]]; then
    while IFS= read -r -d '' dir; do
        [[ "$dir" == "$APP_ROOT" ]] && continue
        ((OTHER_APP_DIRS+=1))
    done < <(find "$APPS_DIR" -mindepth 1 -maxdepth 1 -type d -print0)
fi

if (( OTHER_APP_DIRS == 0 )) && command -v setfacl >/dev/null 2>&1; then
    if getfacl -cp "$APPS_DIR" 2>/dev/null | grep -q '^user:clamav:'; then
        setfacl -x user:clamav "$APPS_DIR" 2>/dev/null || true
        echo "[OK] ACL user clamav pada $APPS_DIR dilepas."
    fi
else
    echo "[INFO] ACL $APPS_DIR dipertahankan karena masih ada aplikasi lain."
fi

echo "[INFO] Permission /run/php dipertahankan sebagai direktori shared."
echo "[INFO] Snapshot permission: $PERMISSION_BACKUP"

# ------------------------------------------------------------
# Final
# ------------------------------------------------------------

echo
echo "============================================================"
echo "[DONE] Proses penghapusan aplikasi selesai"
echo "============================================================"
echo
echo "Application : ${APP_NAME}"
echo "Database    : ${DB_NAME}"
echo "DB user     : ${APP_NAME}"
echo
echo "Nginx:"
echo "  Available : ${NGINX_AVAILABLE}"
echo "  Enabled   : ${NGINX_ENABLED}"
echo
echo "Backup tersedia di:"
echo "  ${BACKUP_ROOT}"
echo "  Application : ${APP_BACKUP}"
echo "  Database    : ${DB_BACKUP}"
echo "  Resources   : ${RESOURCE_BACKUP}"
echo "  Info        : ${INFO_FILE}"
echo