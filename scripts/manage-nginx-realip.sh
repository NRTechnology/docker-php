#!/usr/bin/env bash
set -Eeuo pipefail

# ==============================================================================
# manage-nginx-realip.sh
# Manage Nginx Trusted Reverse Proxy (Real IP) & WAF-Only Access Allowlist
# ==============================================================================

SCRIPT_NAME="manage-nginx-realip.sh"
APP_ROOT="/opt/docker-php"
VERSION_FILE="${APP_ROOT}/.version"
if [[ -f "$VERSION_FILE" ]]; then
    SCRIPT_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
else
    SCRIPT_VERSION="1.1.3"
fi

NGINX_CONF_DIR="/etc/nginx/conf.d"
REALIP_CONFIG="${NGINX_CONF_DIR}/realip-trusted-proxies.conf"
WAF_ALLOW_CONFIG="${NGINX_CONF_DIR}/waf-only-allow.conf"
BACKUP_DIR="/var/backups/nginx-realip"
TIMESTAMP="$(date '+%Y-%m-%d_%H-%M-%S')"

# ==============================================================================
# COLORS & LOGGING
# ==============================================================================
if [[ -t 1 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; NC=''
fi

log()   { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die()   { error "$*"; exit 1; }

usage() {
    cat <<USAGE

${SCRIPT_NAME} v${SCRIPT_VERSION}
Manage Nginx Trusted Reverse Proxy (Real IP) & WAF-Only Allowlist

Usage:
  ${SCRIPT_NAME} init
  ${SCRIPT_NAME} add <IP-or-CIDR>
  ${SCRIPT_NAME} remove <IP-or-CIDR>
  ${SCRIPT_NAME} sync
  ${SCRIPT_NAME} list
  ${SCRIPT_NAME} show
  ${SCRIPT_NAME} status
  ${SCRIPT_NAME} --version
  ${SCRIPT_NAME} --help

Managed Files:
  Real IP config     : ${REALIP_CONFIG}
  WAF allowlist conf : ${WAF_ALLOW_CONFIG}
  Backup directory   : ${BACKUP_DIR}

USAGE
}

require_root() {
    [[ "$EUID" -eq 0 ]] || die "Script harus dijalankan sebagai root."
}

check_requirements() {
    command -v nginx >/dev/null 2>&1 || die "Nginx tidak ditemukan."
    command -v ip >/dev/null 2>&1    || die "Command 'ip' tidak ditemukan."
    mkdir -p "$NGINX_CONF_DIR"
}

validate_nginx() {
    nginx -t >/dev/null 2>&1
}

reload_nginx() {
    log "Reload Nginx..."
    systemctl reload nginx || die "Gagal reload Nginx."
    log "Nginx berhasil di-reload."
}

# ==============================================================================
# IP / CIDR VALIDATION
# ==============================================================================
is_valid_ipv4() {
    local ip="$1" octet
    IFS='.' read -r -a octets <<< "$ip"
    [[ "${#octets[@]}" -eq 4 ]] || return 1
    for octet in "${octets[@]}"; do
        [[ "$octet" =~ ^[0-9]+$ ]] || return 1
        (( octet >= 0 && octet <= 255 )) || return 1
        [[ "$octet" == "0" || "$octet" != 0* ]] || return 1
    done
    return 0
}

is_valid_ipv6() {
    local ip="$1"
    [[ "$ip" == *:* && "$ip" =~ ^[0-9A-Fa-f:]+$ && "$ip" != "::" ]] || return 1
    return 0
}

validate_proxy() {
    local value="$1" address prefix
    [[ -n "$value" ]] || die "IP/CIDR tidak boleh kosong."

    if [[ "$value" == */* ]]; then
        address="${value%%/*}"
        prefix="${value##*/}"
        [[ "$prefix" =~ ^[0-9]+$ ]] || die "Prefix CIDR tidak valid: ${value}"

        if is_valid_ipv4 "$address"; then
            (( prefix >= 0 && prefix <= 32 )) || die "Prefix IPv4 harus 0-32: ${value}"
            [[ "$value" != "0.0.0.0/0" ]] || die "Tidak diizinkan menggunakan 0.0.0.0/0."
            return 0
        fi
        if is_valid_ipv6 "$address"; then
            (( prefix >= 0 && prefix <= 128 )) || die "Prefix IPv6 harus 0-128: ${value}"
            [[ "$value" != "::/0" ]] || die "Tidak diizinkan menggunakan ::/0."
            return 0
        fi
        die "IP/CIDR tidak valid: ${value}"
    fi

    if is_valid_ipv4 "$value" || is_valid_ipv6 "$value"; then
        return 0
    fi
    die "IP/CIDR tidak valid: ${value}"
}

# ==============================================================================
# BACKUP & RESTORE
# ==============================================================================
backup_config() {
    mkdir -p "$BACKUP_DIR"
    local backup_file="${BACKUP_DIR}/realip-trusted-proxies-${TIMESTAMP}.conf"
    cp -a -- "$REALIP_CONFIG" "$backup_file"
    chown root:root "$backup_file"
    chmod 0600 "$backup_file"
    echo "$backup_file"
}

restore_backup() {
    local backup_file="$1"
    [[ -f "$backup_file" ]] || die "Backup tidak ditemukan: ${backup_file}"
    cp -a -- "$backup_file" "$REALIP_CONFIG"
    chown root:root "$REALIP_CONFIG"
    chmod 0644 "$REALIP_CONFIG"
    sync_waf_allow_config
    log "Konfigurasi dikembalikan dari backup: ${backup_file}"
}

# ==============================================================================
# SYNC WAF-ONLY ALLOWLIST (Anti Origin-Bypass)
# ==============================================================================
sync_waf_allow_config() {
    [[ -f "$REALIP_CONFIG" ]] || die "File belum ada: ${REALIP_CONFIG}"
    local tmp_allow
    tmp_allow="$(mktemp)"

    {
        echo "# =============================================================================="
        echo "# WAF-ONLY ACCESS ALLOWLIST (Anti Origin-Bypass)"
        echo "# Auto-generated by ${SCRIPT_NAME} v${SCRIPT_VERSION}"
        echo "# Include this file inside every Nginx application server {} block."
        echo "# =============================================================================="
        echo "allow 127.0.0.1;"
        echo "allow ::1;"
        sed -n -E 's/^[[:space:]]*set_real_ip_from[[:space:]]+([^;]+);.*$/allow \1;/p' "$REALIP_CONFIG"
        echo "deny all;"
    } > "$tmp_allow"

    chown root:root "$tmp_allow"
    chmod 0644 "$tmp_allow"
    mv -f -- "$tmp_allow" "$WAF_ALLOW_CONFIG"
    log "WAF allowlist disinkronkan: ${WAF_ALLOW_CONFIG}"
}

# ==============================================================================
# CORE COMMANDS
# ==============================================================================
init_config() {
    if [[ -e "$REALIP_CONFIG" || -L "$REALIP_CONFIG" ]]; then
        if [[ -f "$REALIP_CONFIG" ]]; then
            warn "File sudah ada: ${REALIP_CONFIG} (tidak ditimpa)."
            sync_waf_allow_config
            return 0
        fi
        die "Path sudah ada tetapi bukan regular file: ${REALIP_CONFIG}"
    fi

    cat > "$REALIP_CONFIG" <<EOF
# ==============================================================================
# TRUSTED REVERSE PROXIES
# Managed by ${SCRIPT_NAME} v${SCRIPT_VERSION}
#
# DO NOT add arbitrary client IPs here.
# Only add IP/CIDR addresses belonging to trusted reverse proxies (Brebes-WAF).
# ==============================================================================

# Example:
# set_real_ip_from 15.0.1.10;
# set_real_ip_from 10.10.10.0/24;

real_ip_header X-Forwarded-For;
real_ip_recursive on;
EOF
    chown root:root "$REALIP_CONFIG"
    chmod 0644 "$REALIP_CONFIG"

    sync_waf_allow_config

    if validate_nginx; then
        log "Inisialisasi selesai. nginx -t: PASS"
    else
        rm -f -- "$REALIP_CONFIG" "$WAF_ALLOW_CONFIG"
        die "nginx -t gagal. File baru telah dihapus."
    fi
}

proxy_exists() {
    local proxy="$1"
    awk -v target="$proxy" '
        /^[[:space:]]*set_real_ip_from[[:space:]]+/ {
            val = $2; sub(/;$/, "", val)
            if (val == target) { found = 1; exit }
        }
        END { exit(found ? 0 : 1) }
    ' "$REALIP_CONFIG"
}

add_proxy() {
    local proxy="$1" backup_file temp_file
    validate_proxy "$proxy"
    [[ -f "$REALIP_CONFIG" ]] || die "File belum ada. Jalankan: ${SCRIPT_NAME} init"

    if proxy_exists "$proxy"; then
        warn "Trusted proxy sudah terdaftar: ${proxy}"
        sync_waf_allow_config
        return 0
    fi

    backup_file="$(backup_config)"
    temp_file="$(mktemp)"

    awk -v proxy="$proxy" '
        BEGIN { added = 0 }
        /^[[:space:]]*real_ip_header[[:space:]]+X-Forwarded-For;/ && added == 0 {
            print "set_real_ip_from " proxy ";"
            print ""
            added = 1
        }
        { print }
        END {
            if (added == 0) {
                print ""
                print "set_real_ip_from " proxy ";"
            }
        }
    ' "$REALIP_CONFIG" > "$temp_file"

    chown root:root "$temp_file"
    chmod 0644 "$temp_file"
    mv -f -- "$temp_file" "$REALIP_CONFIG"

    sync_waf_allow_config
    log "Trusted proxy ditambahkan: ${proxy} (Backup: ${backup_file})"

    if validate_nginx; then
        log "nginx -t: PASS"
        reload_nginx
    else
        error "nginx -t: FAILED"
        restore_backup "$backup_file"
        validate_nginx || die "Konfigurasi backup juga gagal nginx -t."
        die "Perubahan dibatalkan."
    fi
}

remove_proxy() {
    local proxy="$1" backup_file temp_file
    validate_proxy "$proxy"
    [[ -f "$REALIP_CONFIG" ]] || die "File belum ada: ${REALIP_CONFIG}"

    if ! proxy_exists "$proxy"; then
        warn "Trusted proxy tidak ditemukan: ${proxy}"
        return 0
    fi

    backup_file="$(backup_config)"
    temp_file="$(mktemp)"

    awk -v target="$proxy" '
        /^[[:space:]]*set_real_ip_from[[:space:]]+/ {
            val = $2; sub(/;$/, "", val)
            if (val == target) next
        }
        { print }
    ' "$REALIP_CONFIG" > "$temp_file"

    chown root:root "$temp_file"
    chmod 0644 "$temp_file"
    mv -f -- "$temp_file" "$REALIP_CONFIG"

    sync_waf_allow_config
    log "Trusted proxy dihapus: ${proxy} (Backup: ${backup_file})"

    if validate_nginx; then
        log "nginx -t: PASS"
        reload_nginx
    else
        error "nginx -t: FAILED"
        restore_backup "$backup_file"
        validate_nginx || die "Konfigurasi backup juga gagal nginx -t."
        die "Perubahan dibatalkan."
    fi
}

list_proxies() {
    [[ -f "$REALIP_CONFIG" ]] || die "File belum ada: ${REALIP_CONFIG}"
    echo -e "\nTrusted Reverse Proxies (${REALIP_CONFIG}):"
    local found=0
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        echo "  - ${line}"
        found=1
    done < <(sed -n -E 's/^[[:space:]]*set_real_ip_from[[:space:]]+([^;]+);.*$/\1/p' "$REALIP_CONFIG")
    [[ "$found" -eq 1 ]] || echo "  (belum ada trusted proxy)"
    echo
}

show_config() {
    [[ -f "$REALIP_CONFIG" ]] || die "File belum ada: ${REALIP_CONFIG}"
    echo -e "\n=== ${REALIP_CONFIG} ==="
    cat "$REALIP_CONFIG"
    if [[ -f "$WAF_ALLOW_CONFIG" ]]; then
        echo -e "\n=== ${WAF_ALLOW_CONFIG} ==="
        cat "$WAF_ALLOW_CONFIG"
    fi
    echo
}

status_config() {
    echo -e "\n=== Nginx Real IP & WAF Allowlist Status ==="
    [[ -f "$REALIP_CONFIG" ]]    && echo "  Real IP Config   : PRESENT (${REALIP_CONFIG})"    || { echo "  Real IP Config   : NOT FOUND"; return 1; }
    [[ -f "$WAF_ALLOW_CONFIG" ]] && echo "  WAF Allowlist    : PRESENT (${WAF_ALLOW_CONFIG})" || echo "  WAF Allowlist    : NOT FOUND (jalankan: ${SCRIPT_NAME} sync)"
    validate_nginx && log "nginx -t: PASS" || { error "nginx -t: FAILED"; return 1; }
    list_proxies
}

# ==============================================================================
# MAIN (Parse --help / --version before require_root)
# ==============================================================================
COMMAND="${1:-}"

case "$COMMAND" in
    --version|-V) echo "${SCRIPT_NAME} version ${SCRIPT_VERSION}"; exit 0 ;;
    --help|-h|"") usage; exit 0 ;;
esac

require_root
check_requirements

case "$COMMAND" in
    init)   init_config ;;
    add)    [[ $# -eq 2 ]] || die "Usage: ${SCRIPT_NAME} add <IP-or-CIDR>"; add_proxy "$2" ;;
    remove) [[ $# -eq 2 ]] || die "Usage: ${SCRIPT_NAME} remove <IP-or-CIDR>"; remove_proxy "$2" ;;
    sync)   sync_waf_allow_config; validate_nginx && reload_nginx || die "nginx -t gagal setelah sync." ;;
    list)   list_proxies ;;
    show)   show_config ;;
    status) status_config ;;
    *)      die "Command tidak dikenal: ${COMMAND}. Gunakan --help." ;;
esac