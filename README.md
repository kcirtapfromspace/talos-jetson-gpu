# Talos Linux GPU Compute for Jetson Orin Nano

CUDA GPU compute on [Talos Linux](https://www.talos.dev/) for NVIDIA Jetson Orin Nano on the [Turing Pi 2](https://turingpi.com/) board.

**What this is:** A custom Talos installer that adds the NVIDIA `nvgpu` kernel driver, GPU firmware, and L4T CUDA userspace libraries to Talos Linux, enabling full GPU compute on the Jetson Orin Nano's integrated GPU.

## Quick Start

```bash
# Upgrade a Jetson node to the GPU-enabled installer
talosctl upgrade --image ghcr.io/kcirtapfromspace/talos-jetson-gpu-installer:v1.12.6 --force
```

## Verified Working

| Feature | Status |
|---------|--------|
| cuInit / cuCtxCreate / cuMemAlloc | Pass |
| cuMemcpyHtoD / cuMemcpyDtoH | Pass |
| cuMemsetD32 (GPU fills memory) | Pass |
| PTX kernel JIT compile + launch | Pass |
| torch.randn(device='cuda') | Pass |
| torch.matmul on GPU | Pass |
| Ollama with GPU acceleration | ~111 tok/s (qwen2.5:3b) |

**GPU:** Orin (CC 8.7), CUDA 12.6, PyTorch 2.4.0

## What's Inside the Installer

- **Kernel:** 6.18.18-talos (compiled from Talos pkgs source)
- **Modules:** `nvgpu.ko` + `host1x.ko` (with fence_extract) + `nvmap_stub.ko`
- **Firmware:** 17 ga10b firmware blobs from L4T R36.4
- **CUDA libs:** 55 L4T userspace libraries (libcuda.so, libnvrm, etc.)
- **UKI cmdline:** `iommu.passthrough=1 arm-smmu.disable_bypass=0 cma=256M`

## Architecture

The Jetson Orin Nano's integrated GPU uses NVIDIA's `nvgpu` driver (not the desktop `nvidia.ko`). This project solves 8 issues that prevent GPU compute on Talos:

1. **GPU SMMU Architecture** — The GPU has no direct SMMU StreamID; it uses host1x context DMAs (SIDs 0x35-0x3c)
2. **SMMU Bypass Blocking** — `CONFIG_ARM_SMMU_DISABLE_BYPASS_BY_DEFAULT=y` blocks GPU DMA even in passthrough mode
3. **UBSAN Array Bounds** — Flexible array member `regions[1]` triggers kernel UBSAN
4. **Missing SYNCPT_WAITEX** — nvhost-ctrl ioctl nr=9 must poll real host1x syncpoint hardware
5. **Hardware Syncpoint Polling** — Must ioremap host1x registers at `0x13e60000` for real wait
6. **UKI for SDBoot** — Kernel args must be baked into UKI via `ukify`, not `extraKernelArgs`
7. **PTX JIT Symlinks** — `libnvidia-ptxjitcompiler.so.1` symlink required for JIT compilation
8. **PTX Version** — sm_87 requires PTX version >= 7.8

## Building

### Prerequisites

You need the NVIDIA kernel sources and L4T libraries in the build context:

```
├── Dockerfile              # Build recipe
├── linux-6.18.18/          # Talos kernel source with .config
├── nvidia-oot/             # NVIDIA out-of-tree kernel modules
├── nvgpu/                  # NVIDIA GPU driver source (from L4T R36.4)
├── nvdisplay/              # NVIDIA display driver source
├── firmware/nvidia/ga10b/  # GPU firmware blobs
├── l4t-libs/nvidia/        # L4T CUDA userspace libraries
└── nvmap-stub/             # Custom /dev/nvmap + /dev/nvhost-ctrl stub
```

### Obtaining Sources

```bash
# Kernel source: extract from Talos pkgs or download
# https://github.com/siderolabs/pkgs

# NVIDIA sources: from L4T R36.4 public_sources.tbz2
# https://developer.nvidia.com/embedded/jetson-linux-r364
wget https://developer.nvidia.com/downloads/embedded/l4t/r36_release_v4.0/sources/public_sources.tbz2
tar xf public_sources.tbz2
tar xf Linux_for_Tegra/source/nvidia-oot.tbz2
tar xf Linux_for_Tegra/source/nvgpu.tbz2

# Firmware: from nvidia-l4t-firmware deb package
# L4T libs: from nvidia-l4t-core + nvidia-l4t-cuda deb packages
```

### Build (Mac Apple Silicon, ~8 min)

```bash
DOCKER_BUILDKIT=1 docker build -t talos-jetson-gpu-installer:v1.12.6 .
```

### Build (ARM64 jumphost, ~2 hours)

```bash
docker build -t talos-jetson-gpu-installer:v1.12.6 .
```

## Deployment

### Upgrade an existing Talos Jetson node

```bash
# Apply machine config with GPU modules
talosctl patch mc -n <NODE_IP> --patch-file machine-patch.yaml

# Upgrade to GPU installer
talosctl upgrade -n <NODE_IP> \
  --image ghcr.io/kcirtapfromspace/talos-jetson-gpu-installer:v1.12.6 \
  --force
```

### Fresh install (from L4T recovery)

```bash
# 1. Flash UEFI via RCM
tpi usb flash -n <SLOT>
tpi power off -n <SLOT> && sleep 5 && tpi power on -n <SLOT>
cd ~/jetson/Linux_for_Tegra
export BOARDID=3767 BOARDSKU=0003 FAB=300 CHIPID=0x23 ADDITIONAL_DTB_OVERLAY=BootOrderNvme.dtbo
sudo -E ./flash.sh -r -c bootloader/generic/cfg/flash_t234_qspi_nvme.xml \
  jetson-orin-nano-devkit-nvme nvme0n1p1

# 2. Write Talos to NVMe (from L4T SSH)
scp talos-metal-arm64.raw.xz nvidia@<JETSON_IP>:/tmp/
ssh nvidia@<JETSON_IP> "sudo dd if=<(xz -dc /tmp/talos-metal-arm64.raw.xz) of=/dev/nvme0n1 bs=4M"

# 3. Reboot into Talos maintenance mode, apply config
talosctl apply-config --insecure -n <NODE_IP> --file examples/machine-config.yaml

# 4. Upgrade to GPU installer
talosctl upgrade -n <NODE_IP> \
  --image ghcr.io/kcirtapfromspace/talos-jetson-gpu-installer:v1.12.6 --force
```

### Machine Config Patch

The `machine-patch.yaml` adds the required kernel modules:

```yaml
machine:
  kernel:
    modules:
      - name: dwmac_tegra
      - name: nvgpu
      - name: nvmap_stub
  install:
    extraKernelArgs:
      - iommu.passthrough=1
      - cma=256M
```

> **Note:** `extraKernelArgs` is ignored on SDBoot. The kernel args are baked into the UKI during build.

## Running Ollama with GPU

See `examples/ollama-daemonset.yaml` for deploying GPU-accelerated Ollama across Jetson nodes:

```bash
kubectl apply -f examples/ollama-daemonset.yaml

# Pull a model
kubectl exec -n ollama <POD> -- ollama pull qwen2.5:3b

# Test inference (~111 tok/s on GPU)
kubectl port-forward -n ollama svc/ollama 11434:11434
curl http://localhost:11434/api/generate -d '{"model":"qwen2.5:3b","prompt":"hello","stream":false}'
```

Use `dustynv/ollama:r36.4.0` for the Jetson-optimized build with CUDA support.

## Hardware

- **Board:** Turing Pi 2
- **GPU Nodes:** 3x Jetson Orin Nano 8GB (Slot 1, 2, 4)
- **Control Plane:** RK1 RK3588 (Slot 3)
- **NIC:** RTL8168 PCIe (uses mainline r8169 driver)
- **Storage:** NVMe on each node
- **GPU:** Orin (1024 CUDA cores, CC 8.7, 625 MHz)

## nvmap_stub

The `nvmap_stub/` directory contains a minimal kernel module that provides `/dev/nvmap` and `/dev/nvhost-ctrl` for the NvRm userspace libraries. Key features:

- Page-based memory allocation with dma-buf export
- Hardware syncpoint polling (reads host1x registers at `0x13e60000`)
- SYNCPT_WAITEX with configurable timeout
- Handles CREATE, ALLOC, FREE, GET_FD, FROM_FD, DUP_HANDLE ioctls

## License

The nvmap_stub is GPL-2.0. NVIDIA kernel sources and firmware are subject to NVIDIA's license terms.
