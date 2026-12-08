#!/bin/sh
# Fails if rendered manifests violate release/security rules.
# Usage: check-config-policy.sh <rendered-manifests.yaml>
set -eu
FILE="${1:?usage: $0 <rendered.yaml>}"
FAIL=0

if grep -nE 'image: [^@]+$' "$FILE"; then
  echo "ERROR: image without digest" >&2; FAIL=1
fi
if grep -nE ':latest' "$FILE"; then
  echo "ERROR: :latest tag found" >&2; FAIL=1
fi
if grep -nE 'LOG_REQUEST_BODIES: *"?true' "$FILE"; then
  echo "ERROR: request body logging enabled" >&2; FAIL=1
fi
if grep -nE 'bodies: *true' "$FILE"; then
  echo "ERROR: gateway body logging enabled" >&2; FAIL=1
fi
if grep -nE '^kind: Secret$' "$FILE"; then
  echo "ERROR: plain Secret in manifests; use ExternalSecret" >&2; FAIL=1
fi

exit "$FAIL"
