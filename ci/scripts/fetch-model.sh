#!/bin/sh
# Baked into the model-fetcher image; runs as the model-server init container.
# Downloads the model (if not cached) and ALWAYS verifies integrity before the server starts.
set -eu

: "${MODEL_NAME:?}" "${MODEL_VERSION:?}" "${MODEL_SUMS_DIGEST:?}" "${S3_ENDPOINT:?}"

DEST="/cache/${MODEL_NAME}/${MODEL_VERSION}"
SRC="s3://models/${MODEL_NAME}/${MODEL_VERSION}"
KEEP_VERSIONS=2   # current + previous, for fast rollback

mkdir -p "$DEST"

# 1. Checksum list must be signed by the release key and match the pinned digest.
s5cmd --endpoint-url "$S3_ENDPOINT" cp "$SRC/SHA256SUMS" "$SRC/SHA256SUMS.sig" /tmp/
cosign verify-blob --key /keys/release.pub --signature /tmp/SHA256SUMS.sig /tmp/SHA256SUMS
echo "${MODEL_SUMS_DIGEST#sha256:}  /tmp/SHA256SUMS" | sha256sum -c -

# 2. Download missing or changed files (resumable).
s5cmd --endpoint-url "$S3_ENDPOINT" sync "$SRC/*" "$DEST/"

# 3. Verify every file; on mismatch delete and fail so the pod never becomes ready.
if ! (cd "$DEST" && sha256sum -c /tmp/SHA256SUMS); then
  echo "model checksum verification failed for ${MODEL_NAME}/${MODEL_VERSION}" >&2
  rm -rf "$DEST"
  exit 1
fi

# 4. Evict old versions, never the one just verified.
ls -1t "/cache/${MODEL_NAME}" | grep -vx "$MODEL_VERSION" | tail -n +"$KEEP_VERSIONS" \
  | while read -r old; do rm -rf "/cache/${MODEL_NAME}/${old}"; done

echo "model ${MODEL_NAME}/${MODEL_VERSION} verified"
