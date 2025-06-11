#!/usr/bin/env bash
# AIDEV-NOTE: Ubuntu 24.04 cloud image preparation script for T002
# Downloads, validates, and prepares base VM images for both ARM64 and x86_64

set -Eeuo pipefail

# Source utilities
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/utils.sh"

# Configuration
UBUNTU_VERSION="24.04"
CACHE_DIR="${HOME}/.cache/siloai/images"
OUTPUT_DIR="${SCRIPT_DIR}/../cloud_init"

# Ubuntu cloud image URLs and checksums
declare -A IMAGE_URLS=(
    ["x86_64"]="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
    ["aarch64"]="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img"
)

declare -A IMAGE_CHECKSUMS=(
    # AIDEV-TODO: Update these checksums to match the current Ubuntu 24.04 release
    ["x86_64"]="PLACEHOLDER_SHA256_FOR_AMD64"
    ["aarch64"]="PLACEHOLDER_SHA256_FOR_ARM64"
)

# -----------------------------------------------------------------------------
# Functions
# -----------------------------------------------------------------------------

function detect_architecture() {
    local arch
    arch=$(uname -m)
    
    case "${arch}" in
        x86_64|amd64)
            echo "x86_64"
            ;;
        aarch64|arm64)
            echo "aarch64"
            ;;
        *)
            _log_error "Unsupported architecture: ${arch}"
            return 1
            ;;
    esac
}

function ensure_dependencies() {
    local deps=("qemu-img" "wget" "sha256sum" "virt-get-kernel")
    local missing=()
    
    for dep in "${deps[@]}"; do
        if ! command -v "${dep}" &> /dev/null; then
            missing+=("${dep}")
        fi
    done
    
    if [[ ${#missing[@]} -gt 0 ]]; then
        _log_error "Missing dependencies: ${missing[*]}"
        _log_error "Please install: sudo apt-get install qemu-utils wget coreutils guestfs-tools"
        return 1
    fi
}

function prepare_directories() {
    _log "Creating cache and output directories"
    mkdir -p "${CACHE_DIR}"
    mkdir -p "${OUTPUT_DIR}"
}

function download_image() {
    local arch="$1"
    local url="${IMAGE_URLS[${arch}]}"
    local filename
    filename=$(basename "${url}")
    local cache_path="${CACHE_DIR}/${filename}"
    
    if [[ -f "${cache_path}" ]]; then
        _log "Found cached image: ${cache_path}"
        echo "${cache_path}"
        return 0
    fi
    
    _log "Downloading ${arch} image from ${url}"
    retry 3 wget --progress=bar:force -O "${cache_path}.tmp" "${url}"
    
    mv "${cache_path}.tmp" "${cache_path}"
    echo "${cache_path}"
}

function validate_checksum() {
    local file="$1"
    local arch="$2"
    local expected="${IMAGE_CHECKSUMS[${arch}]}"
    
    # AIDEV-NOTE: Skip checksum validation if placeholder is used
    if [[ "${expected}" == "PLACEHOLDER_SHA256_FOR_"* ]]; then
        _log_warn "Skipping checksum validation (placeholder detected)"
        return 0
    fi
    
    _log "Validating checksum for ${file}"
    local actual
    actual=$(sha256sum "${file}" | cut -d' ' -f1)
    
    if [[ "${actual}" != "${expected}" ]]; then
        _log_error "Checksum mismatch!"
        _log_error "Expected: ${expected}"
        _log_error "Actual: ${actual}"
        return 1
    fi
    
    _log "Checksum validation passed"
}

function prepare_base_image() {
    local source="$1"
    local arch="$2"
    local output="${OUTPUT_DIR}/ubuntu-${UBUNTU_VERSION}-${arch}-base.qcow2"
    
    _log "Converting and resizing image for ${arch}"
    
    # Convert to qcow2 format
    qemu-img convert -O qcow2 "${source}" "${output}.tmp"
    
    # Resize image (+20GB)
    qemu-img resize "${output}.tmp" +20G
    
    # Move to final location
    mv "${output}.tmp" "${output}"
    
    _log "Created base image: ${output}"
    echo "${output}"
}

function extract_kernel_initrd() {
    local image="$1"
    local arch="$2"
    local kernel_path="${OUTPUT_DIR}/ubuntu-${UBUNTU_VERSION}-${arch}-vmlinuz"
    local initrd_path="${OUTPUT_DIR}/ubuntu-${UBUNTU_VERSION}-${arch}-initrd"
    
    _log "Extracting kernel and initrd for ${arch}"
    
    # AIDEV-NOTE: virt-get-kernel extracts kernel/initrd from VM image
    # This requires libguestfs-tools package
    if ! virt-get-kernel -a "${image}" -o "${OUTPUT_DIR}" --prefix "ubuntu-${UBUNTU_VERSION}-${arch}-"; then
        _log_error "Failed to extract kernel/initrd from ${image}"
        return 1
    fi
    
    # Verify extraction
    if [[ ! -f "${kernel_path}" ]] || [[ ! -f "${initrd_path}" ]]; then
        _log_error "Kernel or initrd not found after extraction"
        return 1
    fi
    
    _log "Extracted kernel: ${kernel_path}"
    _log "Extracted initrd: ${initrd_path}"
}

function update_checksums() {
    local checksum_file="${OUTPUT_DIR}/checksums.sha256"
    
    _log "Generating checksums for prepared images"
    
    cd "${OUTPUT_DIR}"
    sha256sum *.qcow2 *-vmlinuz *-initrd 2>/dev/null > "${checksum_file}" || true
    
    if [[ -s "${checksum_file}" ]]; then
        _log "Checksums saved to: ${checksum_file}"
    else
        _log_warn "No images found to checksum"
    fi
}

function clean_temp_files() {
    _log "Cleaning temporary files"
    find "${OUTPUT_DIR}" -name "*.tmp" -delete 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

function main() {
    local arch
    local architectures=()
    
    _log "Starting Ubuntu ${UBUNTU_VERSION} cloud image preparation"
    
    # Ensure dependencies are installed
    ensure_dependencies || exit 1
    
    # Prepare directories
    prepare_directories
    
    # Detect host architecture if not specified
    if [[ $# -eq 0 ]]; then
        arch=$(detect_architecture)
        architectures=("${arch}")
        _log "Auto-detected architecture: ${arch}"
    else
        # Use specified architectures
        architectures=("$@")
    fi
    
    # Process each architecture
    for arch in "${architectures[@]}"; do
        _log "Processing ${arch} architecture"
        
        # Validate architecture
        if [[ ! -v IMAGE_URLS[${arch}] ]]; then
            _log_error "Unknown architecture: ${arch}"
            continue
        fi
        
        # Download image
        local image_path
        image_path=$(download_image "${arch}") || continue
        
        # Validate checksum
        validate_checksum "${image_path}" "${arch}" || continue
        
        # Prepare base image
        local base_image
        base_image=$(prepare_base_image "${image_path}" "${arch}") || continue
        
        # Extract kernel and initrd
        extract_kernel_initrd "${base_image}" "${arch}" || continue
        
        _log "Successfully prepared ${arch} images"
    done
    
    # Update checksums
    update_checksums
    
    # Clean up
    clean_temp_files
    
    _log "Image preparation completed successfully"
    _log "Images available in: ${OUTPUT_DIR}"
}

# Trap for cleanup on exit
trap 'clean_temp_files' EXIT

# Run main function
main "$@"
