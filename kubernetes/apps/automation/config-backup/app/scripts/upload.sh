#!/bin/bash
# One object per day; nothing is ever deleted.
set -euo pipefail
umask 077
# The AWS CLI reads the keys from a file in memory (/tmp), not from the environment.
export AWS_SHARED_CREDENTIALS_FILE=/tmp/aws-credentials
{
  echo "[default]"
  echo "aws_access_key_id = $(cat /secrets/AWS_ACCESS_KEY_ID)"
  echo "aws_secret_access_key = $(cat /secrets/AWS_SECRET_ACCESS_KEY)"
} > "$AWS_SHARED_CREDENTIALS_FILE"
AWS_DEFAULT_REGION="$(cat /secrets/AWS_DEFAULT_REGION)"
export AWS_DEFAULT_REGION
S3_ENDPOINT="$(cat /secrets/S3_ENDPOINT)"
key="${PREFIX}/$(date -u +%Y/%Y-%m-%d)-${FILE}.sops"
aws --endpoint-url "$S3_ENDPOINT" s3 cp --only-show-errors "/work/${FILE}.sops" "s3://${BUCKET}/${key}"
want="$(stat -c %s "/work/${FILE}.sops")"
have="$(aws --endpoint-url "$S3_ENDPOINT" s3api head-object --bucket "$BUCKET" --key "$key" --query ContentLength --output text)"
[ "$want" = "$have" ] || { echo "size mismatch: local ${want}, stored ${have}" >&2; exit 1; }
echo "stored ${key} (${have} bytes)"
