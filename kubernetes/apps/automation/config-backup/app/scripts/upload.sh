#!/bin/bash
# One object per day; nothing is ever deleted (about 60 MB a year).
set -euo pipefail
key="opnsense/$(date -u +%Y/%Y-%m-%d)-config.xml.sops"
aws --endpoint-url "$S3_ENDPOINT" s3 cp --only-show-errors /work/config.xml.sops "s3://${BUCKET}/${key}"
want="$(stat -c %s /work/config.xml.sops)"
have="$(aws --endpoint-url "$S3_ENDPOINT" s3api head-object --bucket "$BUCKET" --key "$key" --query ContentLength --output text)"
[ "$want" = "$have" ] || { echo "size mismatch: local ${want}, stored ${have}" >&2; exit 1; }
echo "stored ${key} (${have} bytes)"
