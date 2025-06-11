#!/usr/bin/env bash
# AIDEV-NOTE: Stop script for QEMU MicroVMs (T003)
# Cleanly shuts down running VMs by name or all VMs

set -Eeuo pipefail

# Source utilities
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/utils.sh"

# Configuration
PID_DIR="${HOME}/.local/share/siloai/pids"
SHUTDOWN_TIMEOUT=30

# -----------------------------------------------------------------------------
# Functions
# -----------------------------------------------------------------------------

function show_help() {
    cat << EOF
Usage: $0 [OPTIONS] [VM_NAME...]

Stop QEMU MicroVMs gracefully

Arguments:
  VM_NAME        Name of VM to stop (can specify multiple)
                 If not specified, lists running VMs

Options:
  -h, --help     Show this help message
  -a, --all      Stop all running VMs
  -f, --force    Force kill if graceful shutdown fails
  -l, --list     List running VMs only
  -t, --timeout  Shutdown timeout in seconds (default: 30)

Examples:
  $0                         # List running VMs
  $0 siloai-orchestrator     # Stop orchestrator VM
  $0 siloai-coder1 siloai-coder2  # Stop multiple VMs
  $0 --all                   # Stop all VMs
  $0 --force siloai-ci       # Force stop CI VM

EOF
}

function list_running_vms() {
    if [[ ! -d "${PID_DIR}" ]]; then
        _log "No VMs are running"
        return 0
    fi
    
    local found=false
    echo "Running VMs:"
    echo "============"
    
    for pid_file in "${PID_DIR}"/*.pid; do
        if [[ ! -f "${pid_file}" ]]; then
            continue
        fi
        
        # Read PID file
        local pid=""
        local name=""
        local ssh_port=""
        local started=""
        
        while IFS='=' read -r key value; do
            case "${key}" in
                PID) pid="${value}" ;;
                NAME) name="${value}" ;;
                SSH_PORT) ssh_port="${value}" ;;
                STARTED) started="${value}" ;;
            esac
        done < "${pid_file}"
        
        # Check if process is still running
        if kill -0 "${pid}" 2>/dev/null; then
            found=true
            printf "%-20s PID: %-8s SSH: localhost:%-5s Started: %s\n" \
                   "${name}" "${pid}" "${ssh_port}" "${started}"
        else
            # Clean up stale PID file
            rm -f "${pid_file}"
        fi
    done
    
    if [[ "${found}" == "false" ]]; then
        echo "No VMs are running"
    fi
}

function get_vm_pid() {
    local vm_name="$1"
    local pid_file="${PID_DIR}/${vm_name}.pid"
    
    if [[ ! -f "${pid_file}" ]]; then
        return 1
    fi
    
    local pid=""
    while IFS='=' read -r key value; do
        if [[ "${key}" == "PID" ]]; then
            pid="${value}"
            break
        fi
    done < "${pid_file}"
    
    if [[ -z "${pid}" ]]; then
        return 1
    fi
    
    # Check if process is still running
    if ! kill -0 "${pid}" 2>/dev/null; then
        rm -f "${pid_file}"
        return 1
    fi
    
    echo "${pid}"
}

function stop_vm() {
    local vm_name="$1"
    local force="$2"
    local timeout="$3"
    
    local pid
    pid=$(get_vm_pid "${vm_name}")
    
    if [[ -z "${pid}" ]]; then
        _log_warn "VM not found or not running: ${vm_name}"
        return 1
    fi
    
    _log "Stopping VM: ${vm_name} (PID: ${pid})"
    
    # Try graceful shutdown first
    if [[ "${force}" != "true" ]]; then
        # Send SIGTERM for graceful shutdown
        kill -TERM "${pid}" 2>/dev/null || true
        
        # Wait for process to exit
        local elapsed=0
        while kill -0 "${pid}" 2>/dev/null && [[ ${elapsed} -lt ${timeout} ]]; do
            sleep 1
            ((elapsed++))
            
            # Show progress every 5 seconds
            if [[ $((elapsed % 5)) -eq 0 ]]; then
                _log "Waiting for VM to shutdown... (${elapsed}s/${timeout}s)"
            fi
        done
        
        # Check if process is still running
        if kill -0 "${pid}" 2>/dev/null; then
            _log_warn "Graceful shutdown timed out after ${timeout}s"
            
            if [[ "${force}" == "false" ]]; then
                _log_error "Use --force to kill the VM"
                return 1
            fi
        else
            _log "VM stopped gracefully"
        fi
    fi
    
    # Force kill if still running
    if kill -0 "${pid}" 2>/dev/null; then
        _log "Force killing VM..."
        kill -KILL "${pid}" 2>/dev/null || true
        sleep 1
        
        if kill -0 "${pid}" 2>/dev/null; then
            _log_error "Failed to kill VM process"
            return 1
        fi
        
        _log "VM force killed"
    fi
    
    # Clean up PID file and log
    rm -f "${PID_DIR}/${vm_name}.pid"
    rm -f "${PID_DIR}/${vm_name}.log"
    
    return 0
}

function stop_all_vms() {
    local force="$1"
    local timeout="$2"
    
    if [[ ! -d "${PID_DIR}" ]]; then
        _log "No VMs to stop"
        return 0
    fi
    
    local vm_count=0
    local failed_count=0
    
    for pid_file in "${PID_DIR}"/*.pid; do
        if [[ ! -f "${pid_file}" ]]; then
            continue
        fi
        
        # Extract VM name from filename
        local vm_name=$(basename "${pid_file}" .pid)
        
        ((vm_count++))
        if ! stop_vm "${vm_name}" "${force}" "${timeout}"; then
            ((failed_count++))
        fi
    done
    
    if [[ ${vm_count} -eq 0 ]]; then
        _log "No VMs were running"
    elif [[ ${failed_count} -eq 0 ]]; then
        _log "Successfully stopped ${vm_count} VM(s)"
    else
        _log_warn "Stopped $((vm_count - failed_count)) VM(s), failed to stop ${failed_count}"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

function main() {
    local vm_names=()
    local stop_all=false
    local force=false
    local list_only=false
    local timeout="${SHUTDOWN_TIMEOUT}"
    
    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            -a|--all)
                stop_all=true
                shift
                ;;
            -f|--force)
                force=true
                shift
                ;;
            -l|--list)
                list_only=true
                shift
                ;;
            -t|--timeout)
                timeout="$2"
                shift 2
                ;;
            -*)
                _log_error "Unknown option: $1"
                show_help
                exit 1
                ;;
            *)
                vm_names+=("$1")
                shift
                ;;
        esac
    done
    
    # Create PID directory if needed
    mkdir -p "${PID_DIR}"
    
    # List only mode
    if [[ "${list_only}" == "true" ]] || \
       ([[ "${#vm_names[@]}" -eq 0 ]] && [[ "${stop_all}" == "false" ]]); then
        list_running_vms
        exit 0
    fi
    
    # Stop all VMs
    if [[ "${stop_all}" == "true" ]]; then
        if [[ "${#vm_names[@]}" -gt 0 ]]; then
            _log_error "Cannot specify VM names with --all"
            exit 1
        fi
        
        stop_all_vms "${force}" "${timeout}"
        exit $?
    fi
    
    # Stop specific VMs
    local failed_count=0
    for vm_name in "${vm_names[@]}"; do
        if ! stop_vm "${vm_name}" "${force}" "${timeout}"; then
            ((failed_count++))
        fi
    done
    
    if [[ ${failed_count} -gt 0 ]]; then
        exit 1
    fi
}

# Run main function
main "$@"