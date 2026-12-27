#!/bin/bash
# One object per day; nothing is ever deleted.
set -euo pipefail
key="${PREFIX}/$(date -u +%Y/%Y-%m-%d)-${FILE}.sops"
aws --endpoint-url "$S3_ENDPOINT" s3 cp --only-show-errors "/work/${FILE}.sops" "s3://${BUCKET}/${key}"
want="$(stat -c %s "/work/${FILE}.sops")"
have="$(aws --endpoint-url "$S3_ENDPOINT" s3api head-object --bucket "$BUCKET" --key "$key" --query ContentLength --output text)"
[ "$want" = "$have" ] || { echo "size mismatch: local ${want}, stored ${have}" >&2; exit 1; }
echo "stored ${key} (${have} bytes)"
