#!/bin/sh
# Copy every backup bucket to $TARGET/<month>/<bucket>/, then prove that the key
# can neither change nor delete what it wrote.
#
# Only missing objects are copied. The first run of a month therefore makes a
# full copy, the later ones add what is new. Objects a source rewrites in place
# (kopia.maintenance) stay as they were at the first run; kopia does not need
# them for a restore.
set -eu
# shellcheck disable=SC3040  # busybox has it; without it a failed listing looks empty
set -o pipefail
umask 077
RCLONE_CONFIG=/tmp/rclone.conf
export RCLONE_CONFIG
cat > "$RCLONE_CONFIG" <<EOF
[s3]
type = s3
provider = Intercolo
access_key_id = $(cat /secrets/AWS_ACCESS_KEY_ID)
secret_access_key = $(cat /secrets/AWS_SECRET_ACCESS_KEY)
region = $(cat /secrets/AWS_DEFAULT_REGION)
endpoint = $(cat /secrets/S3_ENDPOINT)
no_check_bucket = true
EOF
month="$(date -u +%Y-%m)"
failed=0

list() { rclone lsf --recursive --files-only --fast-list "$1" | sort > "$2"; }

for bucket in $SOURCES; do
  dest="s3:${TARGET}/${month}/${bucket}"
  if ! list "s3:${bucket}" /tmp/before || [ ! -s /tmp/before ]; then
    echo "FAIL ${bucket}: the source is empty or cannot be read" >&2
    failed=1
    continue
  fi
  rclone copy "s3:${bucket}" "$dest" --ignore-existing --fast-list \
    --transfers 16 --checkers 16 --stats 5m --stats-one-line --stats-log-level NOTICE ||
    echo "${bucket}: rclone reported errors, the comparison below decides" >&2
  # Retention may delete objects while the copy runs, so only those count that
  # were there before and still are.
  if ! list "s3:${bucket}" /tmp/after || ! list "$dest" /tmp/copied; then
    echo "FAIL ${bucket}: cannot compare source and copy" >&2
    failed=1
    continue
  fi
  comm -12 /tmp/before /tmp/after | comm -23 - /tmp/copied > /tmp/missing
  if [ -s /tmp/missing ]; then
    echo "FAIL ${bucket}: $(wc -l < /tmp/missing) objects missing in the copy, the first ones:" >&2
    head -n 5 /tmp/missing >&2
    failed=1
  else
    echo "ok   ${bucket}: $(wc -l < /tmp/copied) objects in ${month}"
  fi
done

# The point of the copy: every attempt has to be refused, not just to fail.
refused() {
  what="$1"
  shift
  if "$@" > /tmp/out 2>&1; then
    echo "FAIL the key may ${what}" >&2
    failed=1
  elif grep -qiE 'access ?denied|forbidden|403' /tmp/out; then
    echo "ok   the key may not ${what}"
  else
    echo "FAIL unclear whether the key may ${what}: $(tail -n 1 /tmp/out | cut -c1-300)" >&2
    failed=1
  fi
}
once="--retries 1 --low-level-retries 1"
canary="s3:${TARGET}/${month}/canary/$(date -u +%Y%m%dT%H%M%SZ)"
source="s3:${SOURCES##* }/backup-copy-probe"
echo original > /tmp/original
echo changed > /tmp/changed
rclone copyto /tmp/original "$canary"
# shellcheck disable=SC2086
{
  refused "overwrite objects of the copy" rclone copyto --ignore-times $once /tmp/changed "$canary"
  refused "delete objects of the copy" rclone deletefile $once "$canary"
  refused "write to the backups" rclone copyto $once /tmp/changed "$source"
}
[ "$(rclone cat "$canary")" = original ] || { echo "FAIL the canary was changed" >&2; failed=1; }

echo "months in the copy: $(rclone lsf --dirs-only "s3:${TARGET}" | tr -d / | tr '\n' ' ')"
exit "$failed"
