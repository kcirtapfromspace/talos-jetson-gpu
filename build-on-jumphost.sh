#!/bin/bash
# Build nvgpu v4 on the ARM64 jumphost (native build, much faster than QEMU)
#
# Run from Mac: ./build-on-jumphost.sh
#
set -euo pipefail

JUMPHOST="think-nvidia@thinknvidia"
REMOTE_DIR="/home/think-nvidia/nvgpu-build"
BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "=== Step 1: Create remote build directory ==="
ssh $JUMPHOST "mkdir -p $REMOTE_DIR"

echo "=== Step 2: Copy build files to jumphost ==="
echo "  Copying Dockerfile..."
scp "$BUILD_DIR/Dockerfile.nvgpu-v4" "$JUMPHOST:$REMOTE_DIR/Dockerfile"

echo "  Copying .dockerignore..."
cat > /tmp/nvgpu-dockerignore << 'EOF'
*.log
*.tar.xz
*.tbz2
_out/
nvidia-driver-sbsa/
nvidia-driver-sbsa.tar.xz
linux.tar.xz
public_sources.tbz2
plan-*.md
build-tegra*.log
Dockerfile.nvgpu-*
Dockerfile.nvidia-*
Dockerfile.custom-*
Dockerfile.fullkernel
EOF
scp /tmp/nvgpu-dockerignore "$JUMPHOST:$REMOTE_DIR/.dockerignore"

echo "  Syncing source directories (rsync)..."
for dir in nvidia-oot nvgpu nvdisplay firmware l4t-libs nvmap-stub; do
    echo "    $dir..."
    rsync -az --delete "$BUILD_DIR/$dir/" "$JUMPHOST:$REMOTE_DIR/$dir/"
done

echo "  Syncing kernel source..."
rsync -az --delete "$BUILD_DIR/linux-6.18.18/" "$JUMPHOST:$REMOTE_DIR/linux-6.18.18/"

echo "=== Step 3: Start Docker build on jumphost ==="
echo "  This will take ~25-30 minutes..."
ssh -t $JUMPHOST "cd $REMOTE_DIR && docker build -f Dockerfile -t nvgpu-installer:v1.12.6 . 2>&1 | tee build.log"

echo ""
echo "=== Build complete! ==="
echo "Next steps:"
echo "  1. Start registry: ssh $JUMPHOST 'docker run -d -p 5000:5000 --restart always registry:2'"
echo "  2. Push image: ssh $JUMPHOST 'docker tag nvgpu-installer:v1.12.6 localhost:5000/nvgpu-installer:v1.12.6 && docker push localhost:5000/nvgpu-installer:v1.12.6'"
echo "  3. Apply to node (see deploy instructions)"
