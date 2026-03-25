# syntax=docker/dockerfile:1.4
# Build nvgpu + custom kernel for Talos v1.12.6 / Jetson Orin Nano
# v4: Self-contained build (inline kernel), targets v1.12.6, iommu.passthrough via machine config
#
# Build on ARM64 host:
#   docker build -f Dockerfile.nvgpu-v4 -t nvgpu-installer:v1.12.6 .
#
# Then create installer:
#   docker tag nvgpu-installer:v1.12.6 localhost:5000/nvgpu-installer:v1.12.6
#   docker push localhost:5000/nvgpu-installer:v1.12.6

FROM ghcr.io/siderolabs/imager:v1.12.6 AS imager

FROM --platform=linux/arm64 ubuntu:22.04 AS builder

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y \
    build-essential bc bison flex libelf-dev libssl-dev \
    python3 python-is-python3 bash curl tar xz-utils coreutils \
    findutils kmod dwarves gawk rsync libncurses-dev \
    libgmp-dev libmpc-dev zstd cpio squashfs-tools \
    device-tree-compiler \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build

# ============================================================
# Stage 1: Build Talos kernel from source
# ============================================================
COPY linux-6.18.18 /build/linux
WORKDIR /build/linux

# Fix macOS case-insensitive filesystem conflicts
RUN sed -i \
    -e 's/CONFIG_NETFILTER_XT_TARGET_DSCP=y/# CONFIG_NETFILTER_XT_TARGET_DSCP is not set/' \
    -e 's/CONFIG_NETFILTER_XT_TARGET_TCPMSS=y/# CONFIG_NETFILTER_XT_TARGET_TCPMSS is not set/' \
    -e 's/CONFIG_NETFILTER_XT_TARGET_HL=y/# CONFIG_NETFILTER_XT_TARGET_HL is not set/' \
    -e 's/CONFIG_NETFILTER_XT_TARGET_RATEEST=y/# CONFIG_NETFILTER_XT_TARGET_RATEEST is not set/' \
    -e 's/CONFIG_NETFILTER_XT_MATCH_RATEEST=y/# CONFIG_NETFILTER_XT_MATCH_RATEEST is not set/' \
    /build/linux/.config && \
    make olddefconfig 2>&1 | tail -5

# Generate signing key
RUN cat /build/linux/certs/default_x509.genkey > /build/linux/certs/x509.genkey && \
    openssl req -new -nodes -utf8 -sha512 -days 36500 \
    -batch -x509 -config /build/linux/certs/x509.genkey \
    -outform PEM -out /build/linux/certs/signing_key.pem \
    -keyout /build/linux/certs/signing_key.pem 2>&1 && \
    openssl x509 -in /build/linux/certs/signing_key.pem \
    -outform DER -out /build/linux/certs/signing_key.x509

# Full kernel build (needed for Module.symvers + signing key)
RUN echo "=== Building kernel ===" && \
    make -j$(nproc) vmlinux 2>&1 | tail -5 && \
    make -j$(nproc) Image 2>&1 | tail -5 && \
    make -j$(nproc) DTC_FLAGS=-@ dtbs 2>&1 | tail -5 && \
    make -j$(nproc) modules 2>&1 | tail -5 && \
    echo "=== Kernel build done ==="

# Install kernel output
RUN mkdir -p /kernel-out/boot && \
    cp /build/linux/arch/arm64/boot/Image /kernel-out/boot/vmlinuz && \
    make modules_install INSTALL_MOD_PATH=/kernel-out INSTALL_MOD_STRIP=1 2>&1 | tail -5 && \
    mkdir -p /kernel-out/dtb && \
    make dtbs_install INSTALL_DTBS_PATH=/kernel-out/dtb 2>&1 | tail -5 || true

# ============================================================
# Stage 2: Build nvgpu + dependencies
# ============================================================
WORKDIR /build

COPY nvidia-oot /build/nvidia-oot
COPY nvgpu /build/nvgpu
COPY nvdisplay /build/nvdisplay

# GPU firmware blobs
COPY firmware/nvidia/ga10b /build/firmware/nvidia/ga10b

# L4T userspace libraries
COPY l4t-libs/nvidia /build/l4t-libs/nvidia

# ============================================================
# Conftest headers
# ============================================================
RUN mkdir -p /build/conftest-out/nvidia/conftest

COPY <<EOF /build/conftest-out/nvidia/conftest/headers.h
#undef NV_DRM_DISPLAY_DRM_DP_AUX_BUS_H_PRESENT
#undef NV_DRM_DISPLAY_DRM_DP_HELPER_H_PRESENT
#undef NV_DRM_DISPLAY_DRM_SCDC_HELPER_H_PRESENT
#undef NV_DRM_DP_DRM_DP_AUX_BUS_H_PRESENT
#undef NV_DRM_DP_DRM_DP_HELPER_H_PRESENT
#undef NV_DRM_DRM_DP_AUX_BUS_H_PRESENT
#undef NV_DRM_DRM_ELD_H_PRESENT
#define NV_GENERATED_AUTOCONF_H_PRESENT
#define NV_LINUX_KCONFIG_H_PRESENT
#define NV_LINUX_IOSYS_MAP_H_PRESENT
#define NV_NET_GSO_H_PRESENT
#undef NV_NET_PAGE_POOL_H_PRESENT
#undef NV_UFS_UFSHCD_H_PRESENT
EOF

COPY <<EOF /build/conftest-out/nvidia/conftest/functions.h
#undef NV_IOMMU_MAP_HAS_GFP_ARG
#define NV_KTHREAD_COMPLETE_AND_EXIT_PRESENT
#define NV_CLASS_CREATE_HAS_NO_OWNER_ARG
#define NV_PDE_DATA_LOWER_CASE_PRESENT
#define NV_VM_AREA_STRUCT_HAS_CONST_VM_FLAGS
#undef NV_GET_USER_PAGES_HAS_ARGS_WRITE_FORCE_VMAS
#undef NV_GET_USER_PAGES_HAS_ARGS_TSK_WRITE_FORCE_VMAS
#undef NV_GET_USER_PAGES_HAS_ARGS_TSK_FLAGS_VMAS
#undef NV_GET_USER_PAGES_HAS_ARGS_FLAGS_VMAS
#define NV_GET_USER_PAGES_HAS_ARGS_FLAGS
#undef NV_BUS_TYPE_STRUCT_REMOVE_HAS_INT_RETURN_TYPE
#define NV_SHRINKER_ALLOC_PRESENT
#undef NV_REGISTER_SHRINKER_HAS_FMT_ARG
#define NV_DEVM_THERMAL_OF_ZONE_REGISTER_PRESENT
#define NV_THERMAL_ZONE_DEVICE_PRIV_PRESENT
#undef NV_TEGRA_DEV_IOMMU_GET_STREAM_ID_PRESENT
#define NV_I2C_DRIVER_STRUCT_PROBE_WITHOUT_I2C_DEVICE_ID_ARG
#undef NV_I2C_DRIVER_STRUCT_REMOVE_RETURN_TYPE_INT
#define NV___ASSIGN_STR_HAS_NO_SRC_ARG
#undef NV_SLAB_MEM_SPREAD
#define NV_FOLIO_ENTIRE_MAPCOUNT_PRESENT
#define NV_OF_PROPERTY_FOR_EACH_REMOVED_INTERNAL_ARGS
#define NV_DEFINE_SEMAPHORE_HAS_NUMBER_ARG
#undef NV_OF_GET_NAMED_GPIO_FLAGS_PRESENT
#define NV_GPIO_DEVICE_FIND_PRESENT
#define NV_GPIO_DEVICE_FIND_HAS_CONST_DATA_ARG
#define NV_GPIO_DEVICE_GET_CHIP_PRESENT
#undef NV_DEVM_TEGRA_CORE_DEV_INIT_OPP_TABLE_COMMON_PRESENT
#define NV_CONFTEST_REMOVE_STRUCT_CRYPTO_ENGINE_CTX
#define NV_SPI_GET_CHIPSELECT_PRESENT
#define NV_CLASS_STRUCT_DEVNODE_HAS_CONST_DEV_ARG
#define NV_FD_FILE_ACCESSOR_PRESENT
#define NV_GET_FILE_RCU_HAS_DOUBLE_PTR_FILE_ARG
#define NV_PLATFORM_DRIVER_STRUCT_REMOVE_RETURNS_VOID
EOF

COPY <<EOF /build/conftest-out/nvidia/conftest/types.h
#undef NV_REQUEST_STRUCT_HAS_COMPLETION_DATA_ARG
EOF

RUN touch /build/conftest-out/nvidia/conftest/generic.h \
         /build/conftest-out/nvidia/conftest/macros.h \
         /build/conftest-out/nvidia/conftest/symbols.h \
         /build/conftest-out/nvidia/conftest/patches.h

RUN cp /build/nvidia-oot/scripts/conftest/conftest.h /build/conftest-out/nvidia/conftest.h

# ============================================================
# Kernel 6.18 compatibility patches for nvgpu
# ============================================================

RUN sed -i \
    -e 's/if (!fd\.file)/if (fd_empty(fd))/g' \
    -e 's/fd\.file->f_op/fd_file(fd)->f_op/g' \
    -e 's/(struct nvgpu_clk_dev \*) fd\.file->private_data/fd_file(fd)->private_data/g' \
    -e 's/dev = fd\.file->private_data/dev = fd_file(fd)->private_data/g' \
    /build/nvgpu/drivers/gpu/nvgpu/os/linux/ioctl_clk_arb.c

RUN sed -i 's/MODULE_IMPORT_NS(DMA_BUF)/MODULE_IMPORT_NS("DMA_BUF")/' \
    /build/nvgpu/drivers/gpu/nvgpu/os/linux/module.c

RUN sed -i \
    -e 's/hrtimer_init(&timer->timer, CLOCK_MONOTONIC, HRTIMER_MODE_REL);/hrtimer_setup(\&timer->timer, timer_callback, CLOCK_MONOTONIC, HRTIMER_MODE_REL);/' \
    -e '/timer->timer\.function = timer_callback;/d' \
    /build/nvgpu/drivers/gpu/nvgpu/os/linux/periodic_timer.c

# ============================================================
# Add host1x_fence_extract to upstream host1x
# ============================================================

RUN printf '\n/* Added for nvgpu compatibility - extracts syncpoint info from a host1x fence */\nint host1x_fence_extract(struct dma_fence *fence, u32 *id, u32 *threshold)\n{\n\tstruct host1x_syncpt_fence *f;\n\n\tif (fence->ops != &host1x_syncpt_fence_ops)\n\t\treturn -EINVAL;\n\n\tf = container_of(fence, struct host1x_syncpt_fence, base);\n\n\t*id = f->sp->id;\n\t*threshold = f->threshold;\n\n\treturn 0;\n}\nEXPORT_SYMBOL(host1x_fence_extract);\n' >> /build/linux/drivers/gpu/host1x/fence.c

RUN echo 'int host1x_fence_extract(struct dma_fence *fence, u32 *id, u32 *threshold);' >> /build/linux/include/linux/host1x.h

RUN grep -q 'host1x_fence_extract' /build/nvidia-oot/drivers/gpu/host1x/include/linux/host1x-next.h || \
    sed -i '/host1x_fence_cancel/a int host1x_fence_extract(struct dma_fence *fence, u32 *id, u32 *threshold);' \
    /build/nvidia-oot/drivers/gpu/host1x/include/linux/host1x-next.h

# mc_utils.h stub
RUN mkdir -p /build/nvidia-oot/include/linux/platform/tegra && \
    printf '#ifndef __TEGRA_MC_UTILS_H\n#define __TEGRA_MC_UTILS_H\n\nstatic inline unsigned long emc_freq_to_bw(unsigned long freq)\n{\n\treturn freq * 64;\n}\n\nstatic inline unsigned long emc_bw_to_freq(unsigned long bw)\n{\n\treturn bw / 64;\n}\n\n#endif\n' > /build/nvidia-oot/include/linux/platform/tegra/mc_utils.h

# ============================================================
# Build host1x with fence_extract
# ============================================================

RUN echo "=== Building host1x ===" && \
    make -j$(nproc) -C /build/linux \
        M=/build/linux/drivers/gpu/host1x \
        ARCH=arm64 \
        modules 2>&1 | tail -10

RUN cat /build/linux/drivers/gpu/host1x/Module.symvers >> /build/linux/Module.symvers 2>/dev/null || true

# ============================================================
# Build nvgpu
# ============================================================

RUN echo "=== Building nvgpu ===" && \
    make -j$(nproc) -C /build/linux \
        M=/build/nvgpu/drivers/gpu/nvgpu \
        srctree.nvgpu=/build/nvgpu \
        srctree.nvidia=/build/nvidia-oot \
        srctree.nvidia-oot=/build/nvidia-oot \
        srctree.nvconftest=/build/conftest-out \
        CONFIG_TEGRA_OOT_MODULE=m \
        CONFIG_TEGRA_NVMAP_NEXT= \
        CONFIG_NVGPU_VPR=n \
        CONFIG_NVGPU_NVMAP_NEXT= \
        CONFIG_NVGPU_LOGGING=y \
        CONFIG_NVGPU_HAL_NON_FUSA=y \
        CONFIG_NVGPU_RECOVERY=y \
        CONFIG_NVGPU_DEBUGGER=y \
        CONFIG_NVIDIA_CONFTEST=1 \
        KBUILD_MODPOST_WARN=1 \
        KCFLAGS="-Wno-error -DCONFIG_NVIDIA_CONFTEST -I/build/nvidia-oot/drivers/gpu/host1x/include -I/build/nvidia-oot/include -fno-sanitize=bounds -fno-sanitize=shift -fno-sanitize=bool -fno-sanitize=enum" \
        ARCH=arm64 \
        modules 2>&1 | tail -20

# ============================================================
# Build nvmap-stub
# ============================================================
COPY nvmap-stub /build/nvmap-stub

RUN echo "=== Building nvmap-stub ===" && \
    make -j$(nproc) -C /build/linux \
        M=/build/nvmap-stub \
        ARCH=arm64 \
        modules 2>&1 | tail -10

# ============================================================
# Sign modules
# ============================================================

RUN for ko in \
        /build/linux/drivers/gpu/host1x/host1x.ko \
        /build/nvgpu/drivers/gpu/nvgpu/nvgpu.ko \
        /build/nvmap-stub/nvmap_stub.ko \
    ; do \
        if [ -f "$ko" ]; then \
            strip --strip-debug "$ko" && \
            /build/linux/scripts/sign-file sha512 \
                /build/linux/certs/signing_key.pem \
                /build/linux/certs/signing_key.x509 \
                "$ko" && \
            echo "Signed: $ko ($(du -h "$ko" | cut -f1))" ; \
        else \
            echo "MISSING: $ko" ; \
        fi \
    done

# ============================================================
# Stage 3: Package into custom installer
# ============================================================

# Move modules to usr/lib/modules
RUN KREL=$(cat /build/linux/include/config/kernel.release) && \
    mkdir -p /kernel-out/usr/lib/modules && \
    mv /kernel-out/lib/modules/${KREL} /kernel-out/usr/lib/modules/${KREL} && \
    rm -rf /kernel-out/lib

# Install our custom modules
RUN KREL=$(ls /kernel-out/usr/lib/modules/) && \
    cp /build/linux/drivers/gpu/host1x/host1x.ko \
       /kernel-out/usr/lib/modules/${KREL}/kernel/drivers/gpu/host1x/host1x.ko && \
    mkdir -p /kernel-out/usr/lib/modules/${KREL}/extras && \
    cp /build/nvgpu/drivers/gpu/nvgpu/nvgpu.ko \
       /kernel-out/usr/lib/modules/${KREL}/extras/ && \
    cp /build/nvmap-stub/nvmap_stub.ko \
       /kernel-out/usr/lib/modules/${KREL}/extras/

# depmod
RUN KREL=$(ls /kernel-out/usr/lib/modules/) && \
    rm -f /kernel-out/usr/lib/modules/${KREL}/build \
          /kernel-out/usr/lib/modules/${KREL}/source && \
    mkdir -p /kernel-out/lib/modules && \
    ln -s /kernel-out/usr/lib/modules/${KREL} /kernel-out/lib/modules/${KREL} && \
    depmod -b /kernel-out ${KREL} && \
    rm -f /kernel-out/lib/modules/${KREL} && \
    rm -rf /kernel-out/lib/modules

# ============================================================
# Build initramfs with firmware + L4T libs
# ============================================================

COPY --from=imager /usr/install/arm64/initramfs.xz /work/official/initramfs.zst
COPY --from=imager /usr/install/arm64/systemd-boot.efi /work/official/systemd-boot.efi
COPY --from=imager /usr/install/arm64/systemd-stub.efi /work/official/systemd-stub.efi

RUN mkdir -p /work/initramfs && \
    cd /work/initramfs && \
    zstd -d /work/official/initramfs.zst -o /work/initramfs.cpio && \
    cpio -id < /work/initramfs.cpio

RUN unsquashfs -no-xattrs -d /work/rootfs /work/initramfs/rootfs.sqsh

# Install kernel modules
RUN rm -rf /work/rootfs/usr/lib/modules/* && \
    KREL=$(ls /kernel-out/usr/lib/modules/) && \
    cp -a /kernel-out/usr/lib/modules/${KREL} /work/rootfs/usr/lib/modules/${KREL}

# GPU firmware
RUN mkdir -p /work/rootfs/lib/firmware/nvidia/ga10b && \
    cp /build/firmware/nvidia/ga10b/* /work/rootfs/lib/firmware/nvidia/ga10b/ && \
    echo "=== GPU firmware ===" && \
    ls /work/rootfs/lib/firmware/nvidia/ga10b/ | wc -l

# L4T CUDA userspace libraries
RUN mkdir -p /work/rootfs/usr/lib/aarch64-linux-gnu/nvidia && \
    cp /build/l4t-libs/nvidia/* /work/rootfs/usr/lib/aarch64-linux-gnu/nvidia/ && \
    cd /work/rootfs/usr/lib/aarch64-linux-gnu/nvidia && \
    ln -sf libcuda.so.1.1 libcuda.so.1 && \
    ln -sf libcuda.so.1 libcuda.so && \
    ln -sf libnvidia-rmapi-tegra.so.540.4.0 libnvidia-rmapi-tegra.so && \
    ln -sf libnvidia-tls.so.540.4.0 libnvidia-tls.so && \
    ln -sf libnvidia-ptxjitcompiler.so.540.4.0 libnvidia-ptxjitcompiler.so.1 && \
    ln -sf libnvidia-ptxjitcompiler.so.1 libnvidia-ptxjitcompiler.so && \
    ln -sf libnvidia-gpucomp.so.540.4.0 libnvidia-gpucomp.so.1 && \
    ln -sf libnvidia-gpucomp.so.1 libnvidia-gpucomp.so && \
    echo "=== L4T libs installed ==="

# Repack rootfs + initramfs
RUN rm /work/initramfs/rootfs.sqsh && \
    mksquashfs /work/rootfs /work/initramfs/rootfs.sqsh \
        -comp zstd -Xcompression-level 19 \
        -all-root -noappend -no-progress 2>&1 | tail -3

RUN cd /work/initramfs && \
    find . | cpio -o -H newc > /work/initramfs-new.cpio 2>/dev/null && \
    zstd -19 /work/initramfs-new.cpio -o /work/initramfs-final.zst

RUN mkdir -p /usr/install/arm64 && \
    cp /kernel-out/boot/vmlinuz /usr/install/arm64/vmlinuz && \
    cp /work/initramfs-final.zst /usr/install/arm64/initramfs.xz && \
    cp /work/official/systemd-boot.efi /usr/install/arm64/systemd-boot.efi && \
    cp /work/official/systemd-stub.efi /usr/install/arm64/systemd-stub.efi

# Verification
RUN echo "=== FINAL VERIFICATION ===" && \
    ls -lh /usr/install/arm64/ && \
    KREL=$(ls /kernel-out/usr/lib/modules/) && \
    echo "Kernel: ${KREL}" && \
    echo "Total modules: $(find /kernel-out/usr/lib/modules -name '*.ko' | wc -l)" && \
    echo "nvgpu: $(ls -lh /kernel-out/usr/lib/modules/*/extras/nvgpu.ko)" && \
    echo "host1x: $(ls -lh /kernel-out/usr/lib/modules/*/kernel/drivers/gpu/host1x/host1x.ko)" && \
    echo "nvmap_stub: $(ls -lh /kernel-out/usr/lib/modules/*/extras/nvmap_stub.ko)" && \
    echo "Firmware: $(ls /work/rootfs/lib/firmware/nvidia/ga10b/ | wc -l) files" && \
    echo "L4T libs: $(find /work/rootfs/usr/lib/aarch64-linux-gnu/nvidia/ -type f | wc -l) files"

# ============================================================
# Final: Custom installer (for talosctl upgrade)
# ============================================================
# Build custom UKI with iommu.passthrough=1 baked into cmdline
FROM --platform=linux/arm64 ubuntu:24.04 AS uki-builder
RUN apt-get update && apt-get install -y systemd-ukify binutils 2>/dev/null && rm -rf /var/lib/apt/lists/*

COPY --from=builder /usr/install/arm64/vmlinuz /work/vmlinuz
COPY --from=builder /usr/install/arm64/initramfs.xz /work/initramfs.xz
COPY --from=imager /usr/install/arm64/systemd-stub.efi /work/systemd-stub.efi

RUN echo -n "talos.platform=metal console=ttyAMA0 console=tty0 init_on_alloc=1 slab_nomerge pti=on consoleblank=0 nvme_core.io_timeout=4294967295 printk.devkmsg=on selinux=1 module.sig_enforce=1 iommu.passthrough=1 arm-smmu.disable_bypass=0 cma=256M" > /work/cmdline.txt

RUN echo "=== Building UKI ===" && \
    ukify build \
        --stub /work/systemd-stub.efi \
        --linux /work/vmlinuz \
        --initrd /work/initramfs.xz \
        --cmdline @/work/cmdline.txt \
        --output /work/vmlinuz.efi && \
    ls -lh /work/vmlinuz.efi && \
    echo "=== UKI built ==="

# Final installer image
FROM --platform=linux/arm64 alpine:latest AS installer-prep
COPY --from=ghcr.io/siderolabs/installer:v1.12.6 / /installer-root/
COPY --from=builder /usr/install/arm64/vmlinuz /installer-root/usr/install/arm64/vmlinuz
COPY --from=builder /usr/install/arm64/initramfs.xz /installer-root/usr/install/arm64/initramfs.xz
COPY --from=uki-builder /work/vmlinuz.efi /installer-root/usr/install/arm64/vmlinuz.efi
RUN ls -lh /installer-root/usr/install/arm64/

FROM scratch
COPY --from=installer-prep /installer-root/ /
