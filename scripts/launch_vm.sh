#!/usr/bin/env bash
# AIDEV-NOTE: Cross-platform VM launcher script for T003
# Detects OS/architecture, selects QEMU binary, launches microVMs with proper parameters

set -Eeuo pipefail

# Source utilities
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/utils.sh"

# Configuration
PROJECT_ROOT="${SCRIPT_DIR}/.."
CLOUD_INIT_DIR="${PROJECT_ROOT}/cloud_init"
PID_DIR="${HOME}/.local/share/siloai/pids"
DEFAULT_MEMORY="2048"
DEFAULT_CPUS="2"

# VM type configurations
declare -A VM_CONFIGS=(
    ["orchestrator"]="memory=4096,cpus=4"
    ["coder1"]="memory=2048,cpus=2"
    ["coder2"]="memory=2048,cpus=2"
    ["coder3"]="memory=2048,cpus=2"
    ["coder4"]="memory=2048,cpus=2"
    ["ci"]="memory=1024,cpus=1"
)

# -----------------------------------------------------------------------------
# Functions
# -----------------------------------------------------------------------------

function show_help() {
    cat << EOF
Usage: $0 [OPTIONS] VM_TYPE

Cross-platform QEMU MicroVM launcher

VM Types:
  orchestrator    Main orchestrator VM (4GB RAM, 4 CPUs)
  coder1-4       Coder VMs (2GB RAM, 2 CPUs each)
  ci             CI/test VM (1GB RAM, 1 CPU)

Options:
  -h, --help     Show this help message
  -d, --dry-run  Show QEMU command without executing
  -m, --memory   Override memory allocation (MB)
  -c, --cpus     Override CPU count
  -p, --port     Override SSH port (default: auto)
  -n, --name     Override VM name

Examples:
  $0 orchestrator                    # Launch orchestrator VM
  $0 coder1                         # Launch coder1 VM
  $0 --dry-run ci                   # Show CI VM launch command
  $0 -m 8192 -c 8 orchestrator      # Launch with custom resources

Environment:
  SILOAI_QEMU_EXTRA   Additional QEMU arguments

EOF
}

function detect_platform() {
    local os=$(uname -s | tr '[:upper:]' '[:lower:]')
    local arch=$(uname -m)
    
    # Normalize architecture names
    case "${arch}" in
        x86_64|amd64)
            arch="x86_64"
            ;;
        aarch64|arm64)
            arch="aarch64"
            ;;
        *)
            _log_error "Unsupported architecture: ${arch}"
            return 1
            ;;
    esac
    
    echo "${os}-${arch}"
}

function setup_qemu() {
    local platform="$1"
    local qemu_bin=""
    local accel=""
    
    case "${platform}" in
        darwin-aarch64)
            qemu_bin="qemu-system-aarch64"
            accel="-accel hvf -cpu host"
            ;;
        darwin-x86_64)
            qemu_bin="qemu-system-x86_64"
            accel="-accel hvf -cpu host"
            ;;
        linux-x86_64)
            qemu_bin="qemu-system-x86_64"
            # Check if KVM is available
            if [[ -w /dev/kvm ]]; then
                accel="-accel kvm -cpu host"
            else
                _log_warn "KVM not available, falling back to TCG"
                accel="-cpu max"
            fi
            ;;
        linux-aarch64)
            qemu_bin="qemu-system-aarch64"
            if [[ -w /dev/kvm ]]; then
                accel="-accel kvm -cpu host"
            else
                _log_warn "KVM not available, falling back to TCG"
                accel="-cpu max"
            fi
            ;;
        *)
            _log_error "Unsupported platform: ${platform}"
            return 1
            ;;
    esac
    
    # Check if QEMU is installed
    if ! command -v "${qemu_bin}" &> /dev/null; then
        _log_error "QEMU not found: ${qemu_bin}"
        _log_error "Please install QEMU for your platform"
        return 1
    fi
    
    echo "${qemu_bin} ${accel}"
}

function find_free_port() {
    local base_port="${1:-2222}"
    local port="${base_port}"
    
    while nc -z localhost "${port}" 2>/dev/null; do
        ((port++))
        if [[ ${port} -gt $((base_port + 100)) ]]; then
            _log_error "Could not find free port in range ${base_port}-${port}"
            return 1
        fi
    done
    
    echo "${port}"
}

function get_vm_config() {
    local vm_type="$1"
    local config="${VM_CONFIGS[${vm_type}]:-}"
    
    if [[ -z "${config}" ]]; then
        _log_error "Unknown VM type: ${vm_type}"
        _log_error "Valid types: ${!VM_CONFIGS[*]}"
        return 1
    fi
    
    echo "${config}"
}

function parse_config() {
    local config="$1"
    local key="$2"
    
    echo "${config}" | tr ',' '\n' | grep "^${key}=" | cut -d'=' -f2
}

function get_image_paths() {
    local arch="$1"
    local kernel="${CLOUD_INIT_DIR}/ubuntu-24.04-${arch}-vmlinuz"
    local initrd="${CLOUD_INIT_DIR}/ubuntu-24.04-${arch}-initrd"
    local rootfs="${CLOUD_INIT_DIR}/ubuntu-24.04-${arch}-base.qcow2"
    
    # Check if images exist
    for file in "${kernel}" "${initrd}" "${rootfs}"; do
        if [[ ! -f "${file}" ]]; then
            _log_error "Image file not found: ${file}"
            _log_error "Please run scripts/prepare_images.sh first"
            return 1
        fi
    done
    
    echo "${kernel} ${initrd} ${rootfs}"
}

function prepare_directories() {
    mkdir -p "${PID_DIR}"
}

function save_vm_pid() {
    local vm_name="$1"
    local pid="$2"
    local ssh_port="$3"
    local pid_file="${PID_DIR}/${vm_name}.pid"
    
    cat > "${pid_file}" << EOF
PID=${pid}
NAME=${vm_name}
SSH_PORT=${ssh_port}
STARTED=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
EOF
    
    _log "VM PID saved to: ${pid_file}"
}

function build_qemu_command() {
    local qemu_cmd="$1"
    local vm_name="$2"
    local memory="$3"
    local cpus="$4"
    local ssh_port="$5"
    local kernel="$6"
    local initrd="$7"
    local rootfs="$8"
    
    # Build kernel command line
    local kernel_append="console=ttyS0 root=/dev/vda1 rw"
    
    # AIDEV-TODO: Add cloud-init support when seed ISOs are ready (T012)
    # For now, using basic kernel boot
    
    # Build QEMU command
    local cmd="${qemu_cmd}"
    cmd+=" -M microvm"
    cmd+=" -m ${memory}"
    cmd+=" -smp ${cpus}"
    cmd+=" -nographic"
    cmd+=" -no-reboot"
    cmd+=" -nodefaults"
    cmd+=" -no-user-config"
    cmd+=" -serial stdio"
    
    # Storage
    cmd+=" -drive id=root,file=${rootfs},format=qcow2,if=none"
    cmd+=" -device virtio-blk-device,drive=root"
    
    # Network
    cmd+=" -netdev user,id=net0,hostfwd=tcp::${ssh_port}-:22"
    cmd+=" -device virtio-net-device,netdev=net0"
    
    # Direct kernel boot
    cmd+=" -kernel ${kernel}"
    cmd+=" -initrd ${initrd}"
    cmd+=" -append \"${kernel_append}\""
    
    # Add any extra QEMU arguments from environment
    if [[ -n "${SILOAI_QEMU_EXTRA:-}" ]]; then
        cmd+=" ${SILOAI_QEMU_EXTRA}"
    fi
    
    echo "${cmd}"
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

function main() {
    local vm_type=""
    local dry_run=false
    local custom_memory=""
    local custom_cpus=""
    local custom_port=""
    local custom_name=""
    
    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            -d|--dry-run)
                dry_run=true
                shift
                ;;
            -m|--memory)
                custom_memory="$2"
                shift 2
                ;;
            -c|--cpus)
                custom_cpus="$2"
                shift 2
                ;;
            -p|--port)
                custom_port="$2"
                shift 2
                ;;
            -n|--name)
                custom_name="$2"
                shift 2
                ;;
            -*)
                _log_error "Unknown option: $1"
                show_help
                exit 1
                ;;
            *)
                vm_type="$1"
                shift
                ;;
        esac
    done
    
    # Validate VM type
    if [[ -z "${vm_type}" ]]; then
        _log_error "VM type required"
        show_help
        exit 1
    fi
    
    # Get VM configuration
    local vm_config
    vm_config=$(get_vm_config "${vm_type}") || exit 1
    
    # Extract configuration values
    local memory="${custom_memory:-$(parse_config "${vm_config}" "memory")}"
    local cpus="${custom_cpus:-$(parse_config "${vm_config}" "cpus")}"
    local vm_name="${custom_name:-siloai-${vm_type}}"
    
    _log "Launching VM: ${vm_name} (${memory}MB RAM, ${cpus} CPUs)"
    
    # Detect platform and setup QEMU
    local platform
    platform=$(detect_platform) || exit 1
    _log "Detected platform: ${platform}"
    
    local qemu_cmd
    qemu_cmd=$(setup_qemu "${platform}") || exit 1
    
    # Get architecture from platform
    local arch="${platform##*-}"
    
    # Get image paths
    local image_paths
    image_paths=$(get_image_paths "${arch}") || exit 1
    read -r kernel initrd rootfs <<< "${image_paths}"
    
    # Find free SSH port
    local ssh_port="${custom_port:-$(find_free_port 2222)}"
    _log "SSH port: ${ssh_port}"
    
    # Prepare directories
    prepare_directories
    
    # Build QEMU command
    local full_cmd
    full_cmd=$(build_qemu_command "${qemu_cmd}" "${vm_name}" "${memory}" \
               "${cpus}" "${ssh_port}" "${kernel}" "${initrd}" "${rootfs}")
    
    if [[ "${dry_run}" == "true" ]]; then
        echo "Dry run - would execute:"
        echo "${full_cmd}"
        exit 0
    fi
    
    # Launch VM
    _log "Starting QEMU MicroVM..."
    
    # AIDEV-NOTE: Running in background and capturing PID
    # The VM output goes to a log file for monitoring
    local log_file="${PID_DIR}/${vm_name}.log"
    
    eval "${full_cmd}" > "${log_file}" 2>&1 &
    local vm_pid=$!
    
    # Check if process started successfully
    sleep 1
    if ! kill -0 "${vm_pid}" 2>/dev/null; then
        _log_error "Failed to start VM"
        _log_error "Check log file: ${log_file}"
        tail -20 "${log_file}"
        exit 1
    fi
    
    # Save PID information
    save_vm_pid "${vm_name}" "${vm_pid}" "${ssh_port}"
    
    _log "VM started successfully (PID: ${vm_pid})"
    _log "SSH access: ssh -p ${ssh_port} ubuntu@localhost"
    _log "Log file: ${log_file}"
    _log "To stop: scripts/stop_microvms.sh ${vm_name}"
}

# Run main function
main "$@"