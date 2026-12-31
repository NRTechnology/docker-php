#!/usr/bin/env bash

set -Eeuo pipefail

# ==============================================================================
# build-image.sh
# PHP-FPM and Django Docker Image Builder
# ==============================================================================

# Supported PHP versions:
#   7.4
#   8.2
#   8.3
#   8.4
#   8.5
#
# Optional image:
#   django (Python 3.14)
#
# Usage:
#   ./build-image.sh
#   ./build-image.sh all
#   ./build-image.sh 8.2
#   ./build-image.sh 8.2 8.3
#   ./build-image.sh 8.2 --no-cache
#   ./build-image.sh all --no-cache
#   ./build-image.sh django [--no-cache]
#   ./build-image.sh --version
#
# ==============================================================================

SCRIPT_NAME="build-image.sh"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_INSTALL_ROOT="/opt/docker-php"
VERSION_FILE="${APP_INSTALL_ROOT}/.version"

if [[ -f "$VERSION_FILE" ]]; then
    SCRIPT_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
else
    SCRIPT_VERSION="1.1.4"
fi

VERSIONS=(
    "7.4"
    "8.2"
    "8.3"
    "8.4"
    "8.5"
)

NO_CACHE=false


# ==============================================================================
# COLORS
# ==============================================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'


# ==============================================================================
# FUNCTIONS
# ==============================================================================

info() {
    echo -e "${BLUE}[INFO]${NC} $*"
}

success() {
    echo -e "${GREEN}[ OK ]${NC} $*"
}

warning() {
    echo -e "${YELLOW}[WARN]${NC} $*"
}

error() {
    echo -e "${RED}[ERROR]${NC} $*" >&2
}

section() {
    echo
    echo -e "${CYAN}============================================================${NC}"
    echo -e "${CYAN}$*${NC}"
    echo -e "${CYAN}============================================================${NC}"
}

die() {
    error "$*"
    exit 1
}


# ==============================================================================
# USAGE
# ==============================================================================

usage() {
    cat <<EOF

${SCRIPT_NAME} v${SCRIPT_VERSION}

Usage:
  $0
  $0 all
  $0 <php-version>
  $0 <php-version> [php-version ...]
  $0 django [--no-cache]
  $0 [all|php-version] --no-cache
  $0 --version | -V
  $0 --help | -h

Catatan:
  Opsi 'all' hanya mencakup semua versi PHP (7.4 - 8.5).
  Image 'django' bersifat opsional dan dipanggil terpisah.

Supported PHP versions:
  7.4
  8.2
  8.3
  8.4
  8.5

Examples:

  Build melalui menu:
    $0

  Build semua versi PHP:
    $0 all

  Build PHP 8.2:
    $0 8.2

  Build PHP 8.3:
    $0 8.3

  Build PHP 8.2 dan 8.3:
    $0 8.2 8.3

  Build PHP 8.2 tanpa cache:
    $0 8.2 --no-cache

  Build PHP 8.3 tanpa cache:
    $0 8.3 --no-cache

  Build semua versi PHP tanpa cache:
    $0 all --no-cache

  Build Django (Python 3.14):
    $0 django

  Build Django tanpa cache:
    $0 django --no-cache

EOF
}


# ==============================================================================
# IMAGE NAME
# ==============================================================================

image_name_for() {
    case "$1" in
        django) printf '%s\n' 'local/django:3.14' ;;
        *) printf 'local/php:%s\n' "$1" ;;
    esac
}

# ==============================================================================
# CHECK REQUIREMENTS
# ==============================================================================

check_requirements() {

    section "CHECK REQUIREMENTS"

    command -v docker >/dev/null 2>&1 \
        || die "Docker tidak ditemukan."

    success "Docker tersedia."

    if ! docker info >/dev/null 2>&1; then
        die "Docker daemon tidak dapat diakses."
    fi

    success "Docker daemon berjalan."

    # Buildx bersifat opsional karena script menggunakan docker build standar.
    if docker buildx version >/dev/null 2>&1; then
        success "Docker Buildx tersedia (opsional)."
    else
        warning "Docker Buildx tidak tersedia; menggunakan docker build standar."
    fi

    info "Repository root:"
    echo "  ${ROOT_DIR}"
}


# ==============================================================================
# CHECK DOCKERFILE
# ==============================================================================

check_dockerfile() {

    local version="$1"

    local image_dir="${ROOT_DIR}/images/${version}"
    local dockerfile="${image_dir}/Dockerfile"

    if [[ ! -d "$image_dir" ]]; then
        die "Directory image tidak ditemukan: ${image_dir}"
    fi

    if [[ ! -f "$dockerfile" ]]; then
        die "Dockerfile tidak ditemukan: ${dockerfile}"
    fi

    if [[ "$version" != "django" && ! -f "${image_dir}/php.ini" ]]; then
        warning "php.ini tidak ditemukan: ${image_dir}/php.ini"
    fi
}


# ==============================================================================
# BUILD IMAGE
# ==============================================================================

build_image() {

    local version="$1"

    local image_name
    image_name="$(image_name_for "$version")"
    local image_dir="${ROOT_DIR}/images/${version}"

    check_dockerfile "$version"

    section "BUILD ${image_name}"

    info "Image      : ${image_name}"
    info "Build path : ${image_dir}"

    # Skip rebuilding when the image already exists.
    # --no-cache explicitly requests a fresh build, so it bypasses this check.
    if [[ "$NO_CACHE" != true ]] && docker image inspect "$image_name" >/dev/null 2>&1; then
        success "Image ${image_name} sudah tersedia. Build dilewati."
        info "Gunakan --no-cache jika ingin membangun ulang image tanpa cache."
        return 0
    fi

    if [[ "$NO_CACHE" == true ]]; then
        info "Build mode : --no-cache"
    else
        info "Build mode : cache enabled"
    fi

    echo

    local -a BUILD_ARGS=(
        build
        -t "$image_name"
    )

    if [[ "$NO_CACHE" == true ]]; then
        BUILD_ARGS+=("--no-cache")
    fi

    BUILD_ARGS+=("$image_dir")

    if docker "${BUILD_ARGS[@]}"; then
        success "Image ${image_name} berhasil dibuild."
    else
        error "Build image ${image_name} gagal."
        return 1
    fi
}


# ==============================================================================
# VERIFY IMAGE
# ==============================================================================

verify_image() {

    local version="$1"
    local image_name
    image_name="$(image_name_for "$version")"

    section "VERIFY ${image_name}"

    if ! docker image inspect "$image_name" >/dev/null 2>&1; then
        error "Image tidak ditemukan setelah build: ${image_name}"
        return 1
    fi

    success "Image tersedia."

    echo

    info "Image information:"

    docker image inspect "$image_name" \
        --format '  ID          : {{.Id}}
  Created     : {{.Created}}
  Architecture: {{.Architecture}}
  OS          : {{.Os}}' || return 1

    echo

    if [[ "$version" == "django" ]]; then
        info "Python 3.14 dan library PostgreSQL:"
        docker run --rm "$image_name" python -c '
import ctypes
import os
import sys

assert sys.version_info[:2] == (3, 14), sys.version
assert os.getuid() == 10001, "Unexpected runtime UID"
ctypes.CDLL("libpq.so.5")
print(sys.version)
' || return 1
        success "Image ${image_name} berhasil diverifikasi."
        return 0
    fi

    info "PHP version:"

    docker run --rm \
        "$image_name" \
        php -v || return 1

    echo

    info "PHP-FPM configuration test:"

    docker run --rm \
        "$image_name" \
        php-fpm -t || return 1

    success "Image ${image_name} berhasil diverifikasi."
}


# ==============================================================================
# SHOW IMAGES
# ==============================================================================

show_images() {

    section "LOCAL PHP AND DJANGO IMAGES"

    docker images \
        --filter 'reference=local/php:*' \
        --filter 'reference=local/django:*' \
        --format 'table {{.Repository}}\t{{.Tag}}\t{{.ID}}\t{{.CreatedSince}}\t{{.Size}}'
}


# ==============================================================================
# INTERACTIVE MENU
# ==============================================================================

interactive_menu() {

    while true; do

        section "PHP-FPM AND DJANGO IMAGE BUILDER (v${SCRIPT_VERSION})"

        echo "Repository:"
        echo "  ${ROOT_DIR}"

        echo
        echo "Pilih image yang ingin dibuild:"
        echo
        echo "  1) PHP 7.4"
        echo "  2) PHP 8.2"
        echo "  3) PHP 8.3"
        echo "  4) PHP 8.4"
        echo "  5) PHP 8.5"
        echo "  6) Semua versi PHP"
        echo "  7) Tampilkan image yang tersedia"
        echo "  8) Django (Python 3.14)"
        echo "  0) Keluar"

        echo
        read -r -p "Pilihan [0-8]: " choice

        case "$choice" in

            1)
                SELECTED_VERSIONS=("7.4")
                break
                ;;

            2)
                SELECTED_VERSIONS=("8.2")
                break
                ;;

            3)
                SELECTED_VERSIONS=("8.3")
                break
                ;;

            4)
                SELECTED_VERSIONS=("8.4")
                break
                ;;

            5)
                SELECTED_VERSIONS=("8.5")
                break
                ;;

            6)
                SELECTED_VERSIONS=("${VERSIONS[@]}")
                break
                ;;

            7)
                show_images
                echo
                read -r -p "Tekan ENTER untuk kembali ke menu..."
                ;;

            8)
                SELECTED_VERSIONS=("django")
                break
                ;;

            0)
                echo
                info "Dibatalkan."
                exit 0
                ;;

            *)
                warning "Pilihan tidak valid."
                ;;

        esac

    done
}


# ==============================================================================
# PARSE ARGUMENTS
# ==============================================================================

SELECTED_VERSIONS=()

if [[ $# -eq 0 ]]; then

    interactive_menu

else

    for arg in "$@"; do

        case "$arg" in

            --no-cache)
                NO_CACHE=true
                ;;

            -V|--version)
                echo "${SCRIPT_NAME} version ${SCRIPT_VERSION}"
                exit 0
                ;;

            -h|--help)
                usage
                exit 0
                ;;

            all)
                SELECTED_VERSIONS=("${VERSIONS[@]}")
                ;;

            7.4|8.2|8.3|8.4|8.5|django)
                SELECTED_VERSIONS+=("$arg")
                ;;

            *)
                error "Argument tidak dikenal: $arg"
                usage
                exit 1
                ;;

        esac

    done

fi


# ==============================================================================
# REMOVE DUPLICATES
# ==============================================================================

if [[ ${#SELECTED_VERSIONS[@]} -gt 0 ]]; then

    mapfile -t SELECTED_VERSIONS < <(
        printf '%s\n' "${SELECTED_VERSIONS[@]}" | awk '!seen[$0]++'
    )

else

    die "Tidak ada image yang dipilih."

fi


# ==============================================================================
# PHP VERSION WARNINGS
# ==============================================================================

for version in "${SELECTED_VERSIONS[@]}"; do

    if [[ "$version" == "7.4" ]]; then
        warning "PHP 7.4 adalah versi legacy/EOL."
    fi

done


# ==============================================================================
# CONFIRMATION
# ==============================================================================

section "BUILD PLAN"

echo "Image yang dipilih:"
echo

for version in "${SELECTED_VERSIONS[@]}"; do
    echo "  - $(image_name_for "$version")"
done

echo

if [[ "$NO_CACHE" == true ]]; then
    echo "Build cache: DISABLED"
else
    echo "Build cache: ENABLED"
fi

echo


# ==============================================================================
# CHECK REQUIREMENTS
# ==============================================================================

check_requirements


# ==============================================================================
# BUILD
# ==============================================================================

FAILED_VERSIONS=()
SUCCESS_VERSIONS=()

for version in "${SELECTED_VERSIONS[@]}"; do

    if build_image "$version"; then

        if verify_image "$version"; then
            SUCCESS_VERSIONS+=("$version")
        else
            FAILED_VERSIONS+=("$version")
        fi

    else

        FAILED_VERSIONS+=("$version")

    fi

done


# ==============================================================================
# FINAL RESULT
# ==============================================================================

section "BUILD SUMMARY"

echo

if [[ ${#SUCCESS_VERSIONS[@]} -gt 0 ]]; then

    success "Build berhasil:"

    for version in "${SUCCESS_VERSIONS[@]}"; do
        echo "  - $(image_name_for "$version")"
    done

fi

if [[ ${#FAILED_VERSIONS[@]} -gt 0 ]]; then

    echo

    error "Build gagal:"

    for version in "${FAILED_VERSIONS[@]}"; do
        echo "  - $(image_name_for "$version")"
    done

fi

echo

show_images

echo

if [[ ${#FAILED_VERSIONS[@]} -gt 0 ]]; then
    error "Sebagian image gagal dibuild."
    exit 1
fi

success "Semua image yang dipilih berhasil dibuild dan diverifikasi."
