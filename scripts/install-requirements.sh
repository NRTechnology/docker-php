#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# docker-php
# System Requirements Checker & Installer
#
# Checks and installs:
#   - Ubuntu/Debian APT requirements (archive.ubuntu.com)
#   - Logrotate & Filesystem ACL
#   - Nginx + 00-default-drop.conf (Anti Direct-IP Bypass)
#   - Docker Engine & Docker Compose Plugin
#   - Database choice: MariaDB or PostgreSQL
#   - ClamAV (installed / disabled by default)
#   - Linux Malware Detect (LMD) + YARA integration
#   - Versioning baseline (/opt/docker-php/.version)
#   - Auto-execute manage-nginx-realip.sh init
#
# Run as root:
#   sudo ./scripts/install-requirements.sh
# ============================================================

SCRIPT_NAME="$(basename "$0")"
APP_ROOT="/opt/docker-php"
APP_BACKUP="${APP_ROOT}/backup"
VERSION_FILE="${APP_ROOT}/.version"
TARGET_VERSION="1.1.4"
REALIP_SCRIPT="${APP_ROOT}/scripts/manage-nginx-realip.sh"
MONITORING_APPS_DIR="/var/lib/docker-php/monitoring/applications"

# ------------------------------------------------------------
# Colors & Logging
# ------------------------------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'

info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[ OK ]${NC} $*"; }
warning() { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*"; }
section() {
    echo
    echo -e "${CYAN}============================================================${NC}"
    echo -e "${CYAN}$*${NC}"
    echo -e "${CYAN}============================================================${NC}"
}

trap 'error "Script gagal pada baris ${LINENO}: ${BASH_COMMAND}"' ERR

# ------------------------------------------------------------
# Helper Functions
# ------------------------------------------------------------
ensure_service() {
    local svc="$1"
    if ! systemctl list-unit-files "${svc}.service" --no-legend 2>/dev/null | grep -q "^${svc}.service"; then
        warning "Unit ${svc}.service tidak ditemukan."
        return 1
    fi

    if systemctl is-enabled --quiet "${svc}" 2>/dev/null; then
        success "${svc} sudah enabled."
    else
        info "Mengaktifkan ${svc} saat boot..."
        systemctl enable "${svc}"
        success "${svc} berhasil di-enable."
    fi

    if systemctl is-active --quiet "${svc}"; then
        success "${svc} sedang running."
    else
        warning "${svc} belum running. Menjalankan ${svc}..."
        systemctl start "${svc}"
        if systemctl is-active --quiet "${svc}"; then
            success "${svc} berhasil dijalankan."
        else
            error "${svc} gagal dijalankan."
            systemctl status "${svc}" --no-pager || true
            exit 1
        fi
    fi
}

set_maldet_opt() {
    local key="$1" val="$2" conf="/usr/local/maldetect/conf.maldet"
    [[ -f "${conf}" ]] || return 1
    if grep -Eq "^[[:space:]]*${key}[[:space:]]*=" "${conf}"; then
        sed -i -E "s/^[[:space:]]*${key}[[:space:]]*=.*/${key}=${val}/" "${conf}"
    else
        printf '\n%s=%s\n' "${key}" "${val}" >> "${conf}"
    fi
}

apply_clamav_apps_acl() {
    [[ -d /var/apps ]] || install -d -m 0755 /var/apps
    if id clamav >/dev/null 2>&1; then
        if getfacl -cpd /var/apps 2>/dev/null | grep -Eq '^user:clamav:'; then
            setfacl -x d:u:clamav /var/apps
            info "Default ACL ClamAV pada /var/apps dihapus."
        fi
        setfacl -m u:clamav:--x /var/apps
        if getfacl -cp /var/apps | grep -Fqx 'user:clamav:--x'; then
            success "ACL ClamAV /var/apps diverifikasi: traversal only (--x)."
        else
            error "ACL traversal-only ClamAV gagal diterapkan pada /var/apps."
            exit 1
        fi
    else
        warning "User clamav belum tersedia; ACL /var/apps akan diterapkan setelah ClamAV terinstall."
    fi
    info "ACL /var/apps:"
    getfacl -p /var/apps | sed -n '1,16p'
}

# ------------------------------------------------------------
# Database selection
# ------------------------------------------------------------
usage() {
    printf 'Usage: sudo %s [--database mariadb|postgresql]\n' "${SCRIPT_NAME}"
    printf 'mariadb installs MariaDB or reuses an existing MySQL server.\n'
    printf 'Without an option, interactive runs prompt and non-interactive runs use mariadb.\n'
}

DATABASE_ENGINE=""
case "$#" in
    0) ;;
    1)
        case "$1" in
            -h|--help) usage; exit 0 ;;
            *) usage >&2; exit 2 ;;
        esac
        ;;
    2)
        [[ "$1" == "--database" ]] || { usage >&2; exit 2; }
        case "$2" in
            mariadb|postgresql) DATABASE_ENGINE="$2" ;;
            mysql) DATABASE_ENGINE="mariadb" ;;
            *) usage >&2; exit 2 ;;
        esac
        ;;
    *) usage >&2; exit 2 ;;
esac

# ------------------------------------------------------------
# Root & OS Detection
# ------------------------------------------------------------
if [[ "${EUID}" -ne 0 ]]; then
    error "Script harus dijalankan sebagai root."
    echo -e "\nGunakan:\n    sudo ./${SCRIPT_NAME}\n"
    exit 1
fi

if [[ ! -f /etc/os-release ]]; then
    error "Tidak dapat mendeteksi operating system."
    exit 1
fi

source /etc/os-release
OS_ID="${ID:-}"
OS_VERSION="${VERSION_ID:-}"
OS_CODENAME="${VERSION_CODENAME:-}"
ARCH="$(dpkg --print-architecture)"

case "${OS_ID}" in
    ubuntu|debian) ;;
    *)
        error "Operating system tidak didukung: ${OS_ID}"
        error "Script ini hanya mendukung Ubuntu dan Debian."
        exit 1
        ;;
esac

section "SYSTEM INFORMATION"
info "Operating System : ${PRETTY_NAME:-${OS_ID}}"
info "OS ID / Version  : ${OS_ID} ${OS_VERSION} (${OS_CODENAME:-unknown})"
info "Architecture     : ${ARCH}"
info "App Root         : ${APP_ROOT}"

case "${ARCH}" in
    amd64|arm64|armhf|ppc64el|s390x) success "Architecture didukung: ${ARCH}" ;;
    *) warning "Architecture ${ARCH} belum diverifikasi untuk script ini." ;;
esac

if [[ -z "${DATABASE_ENGINE}" ]]; then
    if [[ -t 0 ]]; then
        echo "1) MariaDB"
        echo "2) PostgreSQL"
        if ! read -r -p "Pilih database [1]: " database_choice; then
            error "Pilihan database belum diterima."
            exit 2
        fi
        case "${database_choice}" in
            ""|1|mysql|mariadb) DATABASE_ENGINE="mariadb" ;;
            2|postgresql) DATABASE_ENGINE="postgresql" ;;
            *) error "Pilihan database tidak valid."; exit 2 ;;
        esac
    else
        DATABASE_ENGINE="mariadb"
    fi
fi
info "Database Engine   : ${DATABASE_ENGINE}"

# ------------------------------------------------------------
# Versioning Baseline (Adaptasi Brebes-WAF)
# ------------------------------------------------------------
section "VERSIONING CHECK"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
CURRENT_VERSION=""

if [[ -f "${VERSION_FILE}" ]]; then
    CURRENT_VERSION="$(tr -d '[:space:]' < "${VERSION_FILE}")"
fi

if [[ -z "${CURRENT_VERSION}" ]]; then
    warning "File ${VERSION_FILE} tidak ditemukan (instalasi baru / pre-versioning)."
    LEGACY_BACKUP="${APP_BACKUP}/legacy-${TIMESTAMP}"
    mkdir -p "${LEGACY_BACKUP}"

    [[ -d /etc/nginx/conf.d ]] && cp -a /etc/nginx/conf.d "${LEGACY_BACKUP}/nginx-conf.d"
    [[ -d /etc/nginx/sites-enabled ]] && cp -a /etc/nginx/sites-enabled "${LEGACY_BACKUP}/nginx-sites-enabled"
    info "Backup konfigurasi lama disimpan ke: ${LEGACY_BACKUP}"
    success "Akan menerapkan standar baseline v${TARGET_VERSION}."
elif [[ "${CURRENT_VERSION}" == "${TARGET_VERSION}" ]]; then
    success "Versi sudah sesuai baseline: v${CURRENT_VERSION}."
else
    warning "Perubahan versi terdeteksi: v${CURRENT_VERSION} -> v${TARGET_VERSION}."
    UPGRADE_BACKUP="${APP_BACKUP}/v${CURRENT_VERSION}-${TIMESTAMP}"
    mkdir -p "${UPGRADE_BACKUP}"
    [[ -d /etc/nginx/conf.d ]] && cp -a /etc/nginx/conf.d "${UPGRADE_BACKUP}/nginx-conf.d"
    info "Backup versi sebelumnya disimpan ke: ${UPGRADE_BACKUP}"
fi

# ------------------------------------------------------------
# Ubuntu Official Archive Repository
# ------------------------------------------------------------
configure_ubuntu_repository() {
    if [[ "${OS_ID}" != "ubuntu" ]]; then
        info "OS bukan Ubuntu. Repository Debian tidak diubah."
        return 0
    fi

    section "UBUNTU MAIN REPOSITORY"
    [[ -n "${OS_CODENAME}" ]] || { error "Ubuntu codename tidak dapat dideteksi."; exit 1; }

    local ubuntu_sources="/etc/apt/sources.list.d/ubuntu.sources"
    local legacy_sources="/etc/apt/sources.list"
    mkdir -p "${APP_BACKUP}/apt"

    if [[ -f "${ubuntu_sources}" ]]; then
        cp -a "${ubuntu_sources}" "${APP_BACKUP}/apt/ubuntu.sources.${TIMESTAMP}.bak"
        success "Backup repository Ubuntu dibuat: ${APP_BACKUP}/apt/ubuntu.sources.${TIMESTAMP}.bak"
    fi
    if [[ -f "${legacy_sources}" ]]; then
        cp -a "${legacy_sources}" "${APP_BACKUP}/apt/sources.list.${TIMESTAMP}.bak"
    fi

    if [[ -f "${ubuntu_sources}" ]] || dpkg --compare-versions "${OS_VERSION}" ge "24.04"; then
        cat > "${ubuntu_sources}" <<EOF
Types: deb
URIs: http://archive.ubuntu.com/ubuntu
Suites: ${OS_CODENAME} ${OS_CODENAME}-updates ${OS_CODENAME}-backports
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: http://security.ubuntu.com/ubuntu
Suites: ${OS_CODENAME}-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
        if [[ -f "${legacy_sources}" ]]; then
            sed -i -E '/^[[:space:]]*deb(-src)?[[:space:]]+https?:\/\/([^[:space:]]+\.)?ubuntu\.com\/ubuntu/d' "${legacy_sources}"
        fi
    else
        cat > "${legacy_sources}" <<EOF
deb http://archive.ubuntu.com/ubuntu ${OS_CODENAME} main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu ${OS_CODENAME}-updates main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu ${OS_CODENAME}-backports main restricted universe multiverse
deb http://security.ubuntu.com/ubuntu ${OS_CODENAME}-security main restricted universe multiverse
EOF
    fi

    success "Repository Ubuntu diarahkan ke official archive."
    info "Main archive : http://archive.ubuntu.com/ubuntu"
    info "Security     : http://security.ubuntu.com/ubuntu"
}

configure_ubuntu_repository

# ------------------------------------------------------------
# APT Update & Basic Packages
# ------------------------------------------------------------
section "BASIC PACKAGES"
info "Updating APT package index..."
apt-get update || { error "APT repository tidak dapat diakses."; exit 1; }
apt-get install -y ca-certificates curl gnupg lsb-release apt-transport-https acl logrotate
success "Package dasar (termasuk acl & logrotate) tersedia."

section "CHECK LOGROTATE"
if command -v logrotate >/dev/null 2>&1; then
    success "Logrotate tersedia: $(logrotate --version | head -n 1)"
    info "Konfigurasi logrotate yang sudah ada tidak diubah."
else
    error "Logrotate belum tersedia setelah instalasi package."
    exit 1
fi

section "FILESYSTEM ACL"
command -v setfacl >/dev/null 2>&1 && command -v getfacl >/dev/null 2>&1 \
    || { error "Tools setfacl/getfacl tidak tersedia."; exit 1; }
success "ACL tools tersedia: setfacl=$(command -v setfacl), getfacl=$(command -v getfacl)"
apply_clamav_apps_acl

# Menyiapkan direktori Application Registry untuk Wazuh/DefenseOps
install -d -o root -g root -m 0755 "${MONITORING_APPS_DIR}"
success "Direktori monitoring registry siap: ${MONITORING_APPS_DIR}"

# ------------------------------------------------------------
# Nginx + Catch-all Default Drop (Anti Direct-IP Bypass)
# ------------------------------------------------------------
section "CHECK NGINX"
if command -v nginx >/dev/null 2>&1; then
    success "Nginx sudah tersedia."
else
    warning "Nginx belum tersedia. Menginstall Nginx..."
    apt-get install -y nginx
    success "Nginx berhasil diinstall."
fi
info "Version: $(nginx -v 2>&1 | sed 's#nginx version: nginx/##')"

# Putus koneksi langsung ke IP server tanpa Host header valid
cat > /etc/nginx/conf.d/00-default-drop.conf <<'EOF'
# Managed by docker-php (Anti Origin-Bypass / Direct-IP Drop)
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    return 444;
}
EOF

if [[ -L /etc/nginx/sites-enabled/default ]]; then
    rm -f /etc/nginx/sites-enabled/default
    info "Menonaktifkan /etc/nginx/sites-enabled/default bawaan."
fi

info "Testing konfigurasi Nginx..."
nginx -t || { error "Konfigurasi Nginx tidak valid."; exit 1; }
success "Konfigurasi Nginx valid."
ensure_service nginx
systemctl reload nginx

# ------------------------------------------------------------
# Docker Engine & Compose Plugin
# ------------------------------------------------------------
section "CHECK DOCKER"
if command -v docker >/dev/null 2>&1; then
    success "Docker sudah tersedia: $(docker --version)"
else
    warning "Docker belum tersedia. Menginstall Docker Engine..."
    apt-get remove -y docker.io docker-compose docker-compose-v2 docker-doc docker-buildx podman-docker containerd runc 2>/dev/null || true
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/${OS_ID}/gpg" -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc

    DOCKER_CODENAME="${UBUNTU_CODENAME:-${OS_CODENAME}}"
    cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/${OS_ID}
Suites: ${DOCKER_CODENAME}
Components: stable
Architectures: ${ARCH}
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    apt-get update
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    success "Docker Engine berhasil diinstall."
fi

ensure_service docker
docker compose version >/dev/null 2>&1 || { error "Docker Compose Plugin tidak tersedia."; exit 1; }
docker info >/dev/null 2>&1 || { error "Docker daemon tidak dapat diakses."; exit 1; }
success "Docker & Compose siap."

# ------------------------------------------------------------
# Database Server (PostgreSQL or Preserve MySQL / MariaDB)
# ------------------------------------------------------------
section "CHECK DATABASE SERVER"
DB_SERVER=""
MARIADB_BIND_ADDRESS=""
POSTGRESQL_LISTEN_ADDRESS=""
REMOTE_ROOT_ACCOUNTS=""

if [[ "${DATABASE_ENGINE}" == "postgresql" ]]; then
    if ! command -v pg_lsclusters >/dev/null 2>&1 || ! command -v psql >/dev/null 2>&1; then
        apt-get install -y postgresql postgresql-client
    elif [[ -z "$(pg_lsclusters --no-header)" ]]; then
        apt-get install -y postgresql postgresql-client
    fi

    ensure_service postgresql
    POSTGRESQL_PORT="$(pg_lsclusters --no-header | awk '$4 ~ /^online(,|$)/ && !found { print $3; found = 1 }')"
    if [[ -z "${POSTGRESQL_PORT}" ]]; then
        error "Tidak ada cluster PostgreSQL yang online. Periksa pg_lsclusters."
        exit 1
    fi

    if ! DATABASE_VERSION="$(runuser -u postgres -- psql -X -w -h /var/run/postgresql \
        -p "${POSTGRESQL_PORT}" -d postgres -Atqc 'SHOW server_version')"; then
        error "Koneksi PostgreSQL melalui Unix socket gagal pada port ${POSTGRESQL_PORT}."
        exit 1
    fi
    DB_SERVER="PostgreSQL"
    success "PostgreSQL ${DATABASE_VERSION} menerima koneksi melalui Unix socket."

    section "POSTGRESQL NETWORK CONFIGURATION"
    POSTGRESQL_CONFIG="$(runuser -u postgres -- psql -X -w -h /var/run/postgresql \
        -p "${POSTGRESQL_PORT}" -d postgres -Atqc 'SHOW config_file')"
    [[ -f "${POSTGRESQL_CONFIG}" ]] || { error "File konfigurasi PostgreSQL tidak ditemukan: ${POSTGRESQL_CONFIG:-unknown}"; exit 1; }

    POSTGRESQL_BACKUP="${POSTGRESQL_CONFIG}.bak-${TIMESTAMP}"
    cp -a "${POSTGRESQL_CONFIG}" "${POSTGRESQL_BACKUP}"
    success "Backup konfigurasi PostgreSQL dibuat: ${POSTGRESQL_BACKUP}"

    if grep -Eq '^[[:space:]]*#?[[:space:]]*listen_addresses[[:space:]]*=' "${POSTGRESQL_CONFIG}"; then
        sed -i -E "s/^[[:space:]]*#?[[:space:]]*listen_addresses[[:space:]]*=.*/listen_addresses = '0.0.0.0'/" "${POSTGRESQL_CONFIG}"
    else
        printf "\n# docker-php PostgreSQL network configuration\nlisten_addresses = '0.0.0.0'\n" >> "${POSTGRESQL_CONFIG}"
    fi

    info "Restarting PostgreSQL..."
    systemctl restart postgresql

    POSTGRESQL_LISTEN_ADDRESS="$(runuser -u postgres -- psql -X -w -h /var/run/postgresql \
        -p "${POSTGRESQL_PORT}" -d postgres -Atqc 'SHOW listen_addresses')"
    [[ "${POSTGRESQL_LISTEN_ADDRESS}" == "0.0.0.0" ]] \
        || { error "PostgreSQL listen_addresses bukan 0.0.0.0 (Current: ${POSTGRESQL_LISTEN_ADDRESS:-unknown})"; exit 1; }
    success "PostgreSQL menerima koneksi pada 0.0.0.0:${POSTGRESQL_PORT}."

    info "Memeriksa database listener TCP/${POSTGRESQL_PORT}..."
    if command -v ss >/dev/null 2>&1; then
        if ss -lntp | grep -q ":${POSTGRESQL_PORT}"; then
            ss -lntp | grep ":${POSTGRESQL_PORT}"
            success "PostgreSQL listener TCP/${POSTGRESQL_PORT} ditemukan."
        else
            warning "Listener TCP/${POSTGRESQL_PORT} belum ditemukan."
        fi
    fi

    warning "Pastikan akses jaringan/user dibatasi melalui pg_hba.conf (mis. subnet Docker) dan firewall (UFW)."
else
    if systemctl is-active --quiet mysql 2>/dev/null || systemctl is-active --quiet mysqld 2>/dev/null; then
        DB_SERVER="MySQL"
        success "MySQL service sudah running. MariaDB tidak akan diinstall atau dikonfigurasi."
    elif systemctl is-active --quiet mariadb 2>/dev/null; then
        DB_SERVER="MariaDB"
        success "MariaDB service sedang running."
    elif command -v ss >/dev/null 2>&1 && ss -lntp 2>/dev/null | grep -q ':3306'; then
        DB_PROCESS="$(ss -lntp 2>/dev/null | awk '/:3306/ {print}' | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | head -n 1)"
        case "${DB_PROCESS}" in
            mysqld|mysqld_safe|mysql)
                DB_SERVER="MySQL"
                success "MySQL-compatible server terdeteksi pada TCP/3306 (${DB_PROCESS:-unknown})."
                ;;
            mariadbd|mariadbd-safe)
                DB_SERVER="MariaDB"
                success "MariaDB terdeteksi pada TCP/3306 (${DB_PROCESS:-unknown})."
                ;;
        esac
    fi

    if [[ -z "${DB_SERVER}" ]]; then
        warning "MySQL/MariaDB aktif tidak ditemukan. Menginstall MariaDB..."
        apt-get install -y mariadb-server mariadb-client
        success "MariaDB berhasil diinstall."
        DB_SERVER="MariaDB"
    fi

    if [[ "${DB_SERVER}" == "MySQL" ]]; then
        info "Existing MySQL server dipertahankan apa adanya."
    else
        ensure_service mariadb
        section "MARIADB NETWORK CONFIGURATION"
        MARIADB_CONFIG="/etc/mysql/mariadb.conf.d/50-server.cnf"
        [[ -f "${MARIADB_CONFIG}" ]] || MARIADB_CONFIG="/etc/mysql/my.cnf"
        [[ -f "${MARIADB_CONFIG}" ]] || { error "File konfigurasi MariaDB tidak ditemukan."; exit 1; }

        MARIADB_BACKUP="${MARIADB_CONFIG}.bak-${TIMESTAMP}"
        cp -a "${MARIADB_CONFIG}" "${MARIADB_BACKUP}"
        success "Backup konfigurasi MariaDB dibuat: ${MARIADB_BACKUP}"

        if grep -Eq '^[[:space:]]*#?[[:space:]]*bind-address[[:space:]]*=' "${MARIADB_CONFIG}"; then
            sed -i -E 's/^[[:space:]]*#?[[:space:]]*bind-address[[:space:]]*=.*/bind-address = 0.0.0.0/' "${MARIADB_CONFIG}"
        else
            printf '\n# docker-php MariaDB network configuration\nbind-address = 0.0.0.0\n' >> "${MARIADB_CONFIG}"
        fi

        info "Validating konfigurasi MariaDB..."
        if mariadbd --help --verbose >/dev/null 2>&1 || mysqld --help --verbose >/dev/null 2>&1; then
            success "Konfigurasi MariaDB valid."
        else
            error "Konfigurasi MariaDB gagal divalidasi."
            exit 1
        fi

        info "Restarting MariaDB..."
        systemctl restart mariadb
        MARIADB_BIND_ADDRESS="$(mariadb -N -B -e "SHOW VARIABLES LIKE 'bind_address';" 2>/dev/null | awk '{print $2}')"
        [[ "${MARIADB_BIND_ADDRESS}" == "0.0.0.0" ]] \
            || { error "MariaDB bind-address bukan 0.0.0.0 (Current: ${MARIADB_BIND_ADDRESS:-unknown})"; exit 1; }
        success "MariaDB menerima koneksi pada 0.0.0.0."

        section "MARIADB ROOT SECURITY"
        ROOT_ACCOUNTS="$(mariadb -N -B -e "SELECT User, Host FROM mysql.user WHERE User='root' ORDER BY Host;" 2>/dev/null || true)"
        echo -e "\nRoot accounts:\n${ROOT_ACCOUNTS:-Tidak ditemukan}\n"

        REMOTE_ROOT_ACCOUNTS="$(mariadb -N -B -e "SELECT CONCAT(User,'@',Host) FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost','127.0.0.1','::1');" 2>/dev/null || true)"
        if [[ -n "${REMOTE_ROOT_ACCOUNTS}" ]]; then
            error "Ditemukan account root yang dapat digunakan dari luar localhost:"
            echo "${REMOTE_ROOT_ACCOUNTS}"
            error "Periksa account tersebut secara manual sebelum menghapus atau mengubahnya."
            exit 1
        fi
        success "Root hanya menerima koneksi dari localhost."

        echo
        warning "PERINGATAN PASSWORD ROOT"
        warning "Script ini TIDAK mengatur password root MariaDB."
        warning "Password root dibiarkan sesuai kondisi instalasi/server."
        warning "Jangan membuat root@'%' atau account root remote."
        warning "Untuk keamanan, root sebaiknya digunakan hanya dari localhost."
        warning "Jika root menggunakan authentication socket, pertahankan konfigurasi tersebut."
        echo

        section "MARIADB CONNECTION TEST"
        mariadb-admin ping >/dev/null 2>&1 || { error "mariadb-admin ping gagal."; exit 1; }
        success "MariaDB menerima koneksi."
    fi

    info "Memeriksa database listener TCP/3306..."
    if command -v ss >/dev/null 2>&1; then
        if ss -lntp | grep -q ':3306'; then
            ss -lntp | grep ':3306'
            success "${DB_SERVER} listener TCP/3306 ditemukan."
        else
            warning "Listener TCP/3306 belum ditemukan."
        fi
    fi
fi

# ------------------------------------------------------------
# ClamAV (Installed / Disabled Default)
# ------------------------------------------------------------
section "CHECK CLAMAV"
if command -v clamscan >/dev/null 2>&1; then
    success "ClamAV sudah tersedia: $(clamscan --version | head -n 1 || true)"
else
    info "Menginstall ClamAV, daemon, dan FreshClam..."
    apt-get install -y clamav clamav-daemon clamav-freshclam
    success "ClamAV berhasil diinstall."
fi

CLAMAV_ENABLED="NO"
for svc in clamav-daemon clamav-freshclam; do
    if systemctl list-unit-files "${svc}.service" --no-legend 2>/dev/null | grep -q "^${svc}.service"; then
        systemctl disable --now "${svc}.service" >/dev/null 2>&1 || true
        if systemctl is-active --quiet "${svc}.service"; then
            error "${svc} masih aktif; gagal memastikan default disabled."
            exit 1
        fi
        success "${svc} dipastikan disabled dan stopped."
    else
        info "Unit ${svc}.service belum tersedia; dilewati."
    fi
done

apply_clamav_apps_acl

if command -v freshclam >/dev/null 2>&1; then
    info "Memastikan database signature ClamAV tersedia..."
    if freshclam --stdout >/tmp/docker-php-freshclam.log 2>&1; then
        success "Database signature ClamAV diperbarui."
    else
        warning "Update signature ClamAV gagal. Lihat: /tmp/docker-php-freshclam.log"
    fi
fi

# ------------------------------------------------------------
# LMD & YARA Integration
# ------------------------------------------------------------
section "CHECK LMD & YARA"
if command -v maldet >/dev/null 2>&1; then
    success "Linux Malware Detect (LMD) sudah tersedia."
    maldet --version 2>/dev/null | head -n 2 || true
else
    info "Mengunduh source LMD lengkap dari repository resmi..."
    LMD_TMP="$(mktemp -d)"
    curl -fsSL "https://github.com/rfxn/linux-malware-detect/archive/refs/heads/master.tar.gz" -o "${LMD_TMP}/lmd.tar.gz"
    tar -xzf "${LMD_TMP}/lmd.tar.gz" -C "${LMD_TMP}"
    LMD_DIR="$(find "${LMD_TMP}" -maxdepth 1 -type d -name 'linux-malware-detect-*' -print -quit)"
    if [[ -z "${LMD_DIR}" || ! -f "${LMD_DIR}/install.sh" || ! -f "${LMD_DIR}/files/internals/pkg_lib.sh" ]]; then
        error "Source LMD tidak lengkap atau struktur repository berubah."
        rm -rf "${LMD_TMP}"
        exit 1
    fi
    chmod 0755 "${LMD_DIR}/install.sh"
    (cd "${LMD_DIR}" && ./install.sh)
    rm -rf "${LMD_TMP}"
    command -v maldet >/dev/null 2>&1 || { error "Command maldet tidak ditemukan setelah instalasi."; exit 1; }
    success "LMD berhasil diinstall."
fi

# Quarantine alias
LMD_QUARANTINE="/usr/local/maldetect/quarantine"
QUARANTINE_ALIAS="/opt/quarantine"
mkdir -p "${LMD_QUARANTINE}" && chmod 0700 "${LMD_QUARANTINE}" 2>/dev/null || true

if [[ -L "${QUARANTINE_ALIAS}" ]]; then
    [[ "$(readlink "${QUARANTINE_ALIAS}")" == "${LMD_QUARANTINE}" ]] \
        || { error "Target symlink ${QUARANTINE_ALIAS} salah."; exit 1; }
    success "Quarantine alias sudah benar: ${QUARANTINE_ALIAS} -> ${LMD_QUARANTINE}"
elif [[ -e "${QUARANTINE_ALIAS}" ]]; then
    error "${QUARANTINE_ALIAS} sudah ada tetapi bukan symlink."
    exit 1
else
    ln -s "${LMD_QUARANTINE}" "${QUARANTINE_ALIAS}"
    success "Quarantine alias dibuat: ${QUARANTINE_ALIAS} -> ${LMD_QUARANTINE}"
fi

if command -v yara >/dev/null 2>&1; then
    success "YARA sudah tersedia: $(yara --version || true)"
else
    info "Menginstall YARA..."
    apt-get install -y yara
    success "YARA berhasil diinstall."
fi

LMD_ENABLED="YES"
YARA_INTEGRATED="NO"

if [[ -f /usr/local/maldetect/conf.maldet ]]; then
    set_maldet_opt "cron_daily_scan" "1"
    if command -v yara >/dev/null 2>&1; then
        set_maldet_opt "scan_yara" "1"
        set_maldet_opt "scan_yara_scope" '"custom"'
        YARA_INTEGRATED="YES"
        success "YARA berhasil diintegrasikan dengan LMD (scope=custom)."
    fi
    if systemctl list-unit-files maldet.service --no-legend 2>/dev/null | grep -q '^maldet.service'; then
        systemctl enable --now maldet.service
        success "LMD service dipastikan enabled dan running."
    else
        info "Unit maldet.service tidak tersedia; konfigurasi scheduled scan LMD tetap aktif."
    fi
    info "Real-time monitoring LMD belum diarahkan ke directory aplikasi."
fi

if [[ -L "${QUARANTINE_ALIAS}" && "$(readlink "${QUARANTINE_ALIAS}")" == "${LMD_QUARANTINE}" && -d "${LMD_QUARANTINE}" ]]; then
    QUARANTINE_READY="YES"
else
    QUARANTINE_READY="NO"
fi

# ------------------------------------------------------------
# Inisialisasi Nginx Real IP (manage-nginx-realip.sh init)
# ------------------------------------------------------------
section "NGINX REAL IP INITIALIZATION"
if [[ -f "${REALIP_SCRIPT}" ]]; then
    chmod +x "${REALIP_SCRIPT}" 2>/dev/null || true
    info "Menjalankan ${REALIP_SCRIPT} init..."
    "${REALIP_SCRIPT}" init
    success "Inisialisasi manage-nginx-realip.sh selesai."
else
    warning "Script tidak ditemukan: ${REALIP_SCRIPT}. Lewati inisialisasi Real IP."
fi

# ------------------------------------------------------------
# Tulis Version Baseline
# ------------------------------------------------------------
mkdir -p "${APP_ROOT}"
echo "${TARGET_VERSION}" > "${VERSION_FILE}"
success "Version baseline tersimpan: ${VERSION_FILE} (${TARGET_VERSION})"

# ------------------------------------------------------------
# FINAL CHECK & AUDIT TABLE
# ------------------------------------------------------------
section "FINAL CHECK"
printf "%-20s : " "Logrotate"
command -v logrotate >/dev/null 2>&1 && echo -e "${GREEN}OK${NC}" || echo -e "${RED}FAILED${NC}"

printf "%-20s : " "Nginx"
command -v nginx >/dev/null 2>&1 && systemctl is-active --quiet nginx && echo -e "${GREEN}OK${NC}" || echo -e "${RED}FAILED${NC}"

printf "%-20s : " "Docker"
command -v docker >/dev/null 2>&1 && systemctl is-active --quiet docker && echo -e "${GREEN}OK${NC}" || echo -e "${RED}FAILED${NC}"

printf "%-20s : " "Docker Compose"
docker compose version >/dev/null 2>&1 && echo -e "${GREEN}OK${NC}" || echo -e "${RED}FAILED${NC}"

printf "%-20s : " "Database"
if [[ "${DB_SERVER}" == "PostgreSQL" ]]; then
    echo -e "${GREEN}PostgreSQL OK${NC}"
    printf "%-20s : %s\n" "PostgreSQL Port" "${POSTGRESQL_PORT}"
    printf "%-20s : " "PostgreSQL Listen"
    [[ "${POSTGRESQL_LISTEN_ADDRESS:-}" == "0.0.0.0" ]] && echo -e "${GREEN}0.0.0.0${NC}" || echo -e "${RED}${POSTGRESQL_LISTEN_ADDRESS:-UNKNOWN}${NC}"
elif [[ "${DB_SERVER}" == "MySQL" ]]; then
    (systemctl is-active --quiet mysql 2>/dev/null || systemctl is-active --quiet mysqld 2>/dev/null || (command -v mysqladmin >/dev/null 2>&1 && mysqladmin ping >/dev/null 2>&1)) \
        && echo -e "${GREEN}MySQL OK${NC}" || echo -e "${RED}MySQL FAILED${NC}"
    printf "%-20s : %b\n" "MySQL Config" "${YELLOW}UNCHANGED${NC}"
else
    command -v mariadb >/dev/null 2>&1 && systemctl is-active --quiet mariadb && echo -e "${GREEN}MariaDB OK${NC}" || echo -e "${RED}MariaDB FAILED${NC}"
    printf "%-20s : " "MariaDB Bind"
    [[ "${MARIADB_BIND_ADDRESS:-}" == "0.0.0.0" ]] && echo -e "${GREEN}0.0.0.0${NC}" || echo -e "${RED}${MARIADB_BIND_ADDRESS:-UNKNOWN}${NC}"
    printf "%-20s : " "MariaDB Root"
    [[ -z "${REMOTE_ROOT_ACCOUNTS:-}" ]] && echo -e "${GREEN}LOCALHOST ONLY${NC}" || echo -e "${RED}REMOTE ACCESS${NC}"
fi

printf "%-20s : " "ClamAV"
command -v clamscan >/dev/null 2>&1 && echo -e "${YELLOW}INSTALLED / DISABLED${NC}" || echo -e "${RED}FAILED${NC}"

printf "%-20s : " "LMD"
command -v maldet >/dev/null 2>&1 && echo -e "${GREEN}INSTALLED / ENABLED${NC}" || echo -e "${RED}FAILED${NC}"

printf "%-20s : " "LMD Quarantine"
[[ "${QUARANTINE_READY}" == "YES" ]] && echo -e "${GREEN}${QUARANTINE_ALIAS} -> ${LMD_QUARANTINE}${NC}" || echo -e "${RED}FAILED${NC}"

printf "%-20s : " "YARA"
if command -v yara >/dev/null 2>&1; then
    [[ "${YARA_INTEGRATED}" == "YES" ]] && echo -e "${GREEN}INSTALLED / INTEGRATED WITH LMD${NC}" || echo -e "${YELLOW}INSTALLED / NOT INTEGRATED${NC}"
else
    echo -e "${RED}FAILED${NC}"
fi

section "INSTALLED VERSIONS"
echo "Operating System : ${PRETTY_NAME:-${OS_ID}}"
echo "Nginx            : $(nginx -v 2>&1 || echo 'Tidak tersedia')"
echo "Docker           : $(docker --version || echo 'Tidak tersedia')"
echo "Docker Compose   : $(docker compose version || echo 'Tidak tersedia')"
if [[ "${DB_SERVER}" == "PostgreSQL" ]]; then
    echo "Database Server  : PostgreSQL ${DATABASE_VERSION}"
elif [[ "${DB_SERVER}" == "MySQL" ]]; then
    echo "Database Server  : $(mysql --version || echo 'Tidak tersedia')"
else
    echo "Database Server  : $(mariadb --version || echo 'Tidak tersedia')"
fi
echo "ClamAV           : $(clamscan --version 2>/dev/null | head -n 1 || echo 'Tidak tersedia')"
echo "LMD              : $(maldet --version 2>/dev/null | head -n 1 || echo 'Tidak tersedia')"
echo "YARA             : $(yara --version 2>/dev/null || echo 'Tidak tersedia')"
echo "Wazuh Registry   : ${MONITORING_APPS_DIR}"

echo
success "Pemeriksaan dependency selesai. ${SCRIPT_NAME} v${TARGET_VERSION}"
echo
echo "Langkah berikutnya:"
echo "  1. Tambahkan IP Brebes-WAF sebagai trusted proxy:"
echo "       sudo ${REALIP_SCRIPT} add <IP_BREBES_WAF>"
echo "  2. Build PHP images:"
echo "       cd ${APP_ROOT} && ./scripts/build-image.sh"
echo
