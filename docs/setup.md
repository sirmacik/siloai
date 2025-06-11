# SiloAI Setup Guide

This document provides detailed installation and setup instructions for the SiloAI VM Orchestration Framework on both macOS and Linux platforms.

## Table of Contents
- [Prerequisites](#prerequisites)
- [macOS Setup](#macos-setup)
- [Linux Setup](#linux-setup)
- [Post-Installation Verification](#post-installation-verification)
- [Troubleshooting](#troubleshooting)

## Prerequisites

### Hardware Requirements
- **CPU**: x86_64 processor with virtualization support (Intel VT-x or AMD-V)
- **RAM**: Minimum 8GB, recommended 16GB+
- **Storage**: At least 50GB free disk space
- **Network**: Internet connection for downloading images and packages

### Software Requirements
- Git
- Python 3.11 or higher
- Make

## macOS Setup

### 1. Install Homebrew (if not already installed)
```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

### 2. Install Required Packages
```bash
# Install QEMU and dependencies
brew install qemu python@3.11 gnu-getopt make

# Install additional tools
brew install coreutils findutils

# AIDEV-NOTE: gnu-getopt is required for proper script compatibility
```

### 3. Configure Environment
```bash
# Add gnu-getopt to PATH (add to ~/.zshrc or ~/.bash_profile)
echo 'export PATH="/opt/homebrew/opt/gnu-getopt/bin:$PATH"' >> ~/.zshrc
source ~/.zshrc
```

### 4. Verify Installation
```bash
qemu-system-x86_64 --version
python3.11 --version
make --version
```

## Linux Setup

### Debian/Ubuntu

```bash
# Update package list
sudo apt-get update

# Install QEMU and dependencies
sudo apt-get install -y qemu-system-x86 qemu-utils qemu-kvm

# Install build tools and Python
sudo apt-get install -y make git python3.11 python3.11-venv python3-pip

# Install cloud-init tools (for seed generation)
sudo apt-get install -y cloud-image-utils

# Enable KVM (optional but recommended for performance)
sudo modprobe kvm
sudo modprobe kvm_intel  # For Intel processors
# OR
sudo modprobe kvm_amd    # For AMD processors

# Add user to kvm group
sudo usermod -aG kvm $USER
```

### Fedora/RHEL/CentOS

```bash
# Install QEMU and dependencies
sudo dnf install -y qemu-system-x86 qemu-img qemu-kvm

# Install build tools and Python
sudo dnf install -y make git python3.11 python3-pip

# Install cloud-init tools
sudo dnf install -y cloud-utils

# Enable and start libvirtd (optional)
sudo systemctl enable --now libvirtd
```

### Arch Linux

```bash
# Install QEMU and dependencies
sudo pacman -S qemu-full python make git

# Install cloud-init tools from AUR
yay -S cloud-utils
```

## Post-Installation Verification

### 1. Clone the Repository
```bash
git clone https://github.com/your-org/siloai.git
cd siloai
```

### 2. Run Setup Verification
```bash
# Check all dependencies
make check-deps

# Initialize the project
make init
```

### 3. Test VM Launch
```bash
# Launch a test VM
make test-vm
```

## Advanced Configuration

### GPU Passthrough (Optional)
For GPU passthrough support (required for T025), additional configuration is needed:

```bash
# Check IOMMU support
dmesg | grep -e DMAR -e IOMMU

# Enable IOMMU in GRUB (Linux)
# Add to /etc/default/grub:
# GRUB_CMDLINE_LINUX_DEFAULT="quiet intel_iommu=on iommu=pt"
# Then update grub:
sudo update-grub
```

### Networking Configuration
The default configuration uses user-mode networking. For bridge networking:

```bash
# Linux: Create bridge interface
sudo ip link add br0 type bridge
sudo ip link set br0 up

# macOS: Use vmnet framework (requires sudo)
# Configuration will be handled by scripts
```

## Troubleshooting

### Common Issues

#### QEMU Permission Denied
```bash
# Linux: Add user to kvm group
sudo usermod -aG kvm $USER
# Log out and back in for changes to take effect
```

#### Python Version Mismatch
```bash
# Use pyenv to manage Python versions
curl https://pyenv.run | bash
pyenv install 3.11.7
pyenv global 3.11.7
```

#### Network Issues
```bash
# Check if QEMU can access network
qemu-system-x86_64 -netdev user,id=n1 -device virtio-net,netdev=n1
```

### Debug Mode
Enable verbose logging for troubleshooting:
```bash
export SILOAI_DEBUG=1
make run-vm name=test
```

## Security Considerations

1. **VM Isolation**: Each VM runs with restricted permissions
2. **Network Security**: Default configuration uses NAT with no exposed ports
3. **File Sharing**: virtiofs is used for secure file sharing between host and VMs

## Next Steps

After successful setup:
1. Review the [Architecture Documentation](architecture.md)
2. Try the [Hello World Example](../examples/hello_world/README.md)
3. Configure your environment variables in `.env` file

## Support

For issues or questions:
- Check the [FAQ](faq.md)
- Review existing [GitHub Issues](https://github.com/your-org/siloai/issues)
- Join our community chat

---
*Last updated: 2025-06-11*