#!/usr/bin/env bash
# Build a portable Alpine rootfs tarball and its matching AOT apk repository.
# Same entrypoint is used locally and in CI.
#
# Required: docker (with QEMU/binfmt for the target arch).
# Output:   dist/<OUT_NAME>, dist/<OUT_NAME>.sha256, dist/aot-repo/
set -euo pipefail

ARCH="${ARCH:-aarch64}"
ALPINE_VERSION="${ALPINE_VERSION:-3.24.4}"
ALPINE_BRANCH="${ALPINE_BRANCH:-v${ALPINE_VERSION%.*}}"
AOT_SNAPSHOT_TAG="${AOT_SNAPSHOT_TAG:-v${ALPINE_VERSION}-$(date -u +%Y%m%d-%H%M)}"
AOT_REPO_BASE_URL="${AOT_REPO_BASE_URL:-https://repo.vishapp.dev/alpine-aot}"

case "$ARCH" in
  aarch64) DOCKER_PLATFORM="linux/arm64" ;;
  *) echo "unsupported ARCH: $ARCH (only aarch64 is wired up today)" >&2; exit 1 ;;
esac

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$REPO_ROOT/dist"
OUT_NAME="alpine-${ARCH}-rootfs.tar.gz"
OUT_NAME_ZSTD="alpine-${ARCH}-rootfs.tar.zst"

mkdir -p "$DIST_DIR"
rm -rf \
  "$DIST_DIR/$OUT_NAME" "$DIST_DIR/$OUT_NAME.sha256" \
  "$DIST_DIR/$OUT_NAME_ZSTD" "$DIST_DIR/$OUT_NAME_ZSTD.sha256" \
  "$DIST_DIR/aot-repo"

# Optional signing key: CI sets ALPINE_REPO_SIGNING_KEY (PEM) or
# ALPINE_REPO_SIGNING_KEY_FILE. Mounted read-only outside /build and /out.
KEY_TMP=""
DOCKER_KEY_ARGS=()
cleanup() {
  if [ -n "$KEY_TMP" ]; then
    rm -rf "$KEY_TMP"
  fi
}
trap cleanup EXIT

if [ -n "${ALPINE_REPO_SIGNING_KEY_FILE:-}" ]; then
  DOCKER_KEY_ARGS=(-v "${ALPINE_REPO_SIGNING_KEY_FILE}:/run/secrets/vish-aot.rsa:ro")
elif [ -n "${ALPINE_REPO_SIGNING_KEY:-}" ]; then
  KEY_TMP="$(mktemp -d)"
  chmod 700 "$KEY_TMP"
  printf '%s\n' "$ALPINE_REPO_SIGNING_KEY" > "$KEY_TMP/vish-aot.rsa"
  chmod 600 "$KEY_TMP/vish-aot.rsa"
  DOCKER_KEY_ARGS=(-v "$KEY_TMP/vish-aot.rsa:/run/secrets/vish-aot.rsa:ro")
fi

echo ">> Building $OUT_NAME, $OUT_NAME_ZSTD (alpine $ALPINE_VERSION, $ARCH on $DOCKER_PLATFORM, tag $AOT_SNAPSHOT_TAG)"

docker run --rm --platform "$DOCKER_PLATFORM" \
  -v "$REPO_ROOT/build:/build:ro" \
  -v "$DIST_DIR:/out" \
  "${DOCKER_KEY_ARGS[@]}" \
  -e ALPINE_BRANCH="$ALPINE_BRANCH" \
  -e ALPINE_VERSION="$ALPINE_VERSION" \
  -e ARCH="$ARCH" \
  -e OUT_NAME="$OUT_NAME" \
  -e OUT_NAME_ZSTD="$OUT_NAME_ZSTD" \
  -e AOT_SNAPSHOT_TAG="$AOT_SNAPSHOT_TAG" \
  -e AOT_REPO_BASE_URL="$AOT_REPO_BASE_URL" \
  "alpine:${ALPINE_VERSION}" \
  /build/inside.sh

cd "$DIST_DIR"
if command -v sha256sum >/dev/null 2>&1; then
  SHA=sha256sum
else
  SHA="shasum -a 256"
fi
for f in "$OUT_NAME" "$OUT_NAME_ZSTD"; do
  $SHA "$f" > "$f.sha256"
done

echo ">> Done"
ls -lah "$DIST_DIR/$OUT_NAME" "$DIST_DIR/$OUT_NAME.sha256" \
        "$DIST_DIR/$OUT_NAME_ZSTD" "$DIST_DIR/$OUT_NAME_ZSTD.sha256"
cat "$DIST_DIR/$OUT_NAME.sha256" "$DIST_DIR/$OUT_NAME_ZSTD.sha256"
