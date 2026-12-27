#!/bin/sh
# Encrypt /work/$FILE for the repository's age key and drop the clear text, so
# that the upload container never sees it.
set -eu
sops encrypt --age "$AGE_RECIPIENT" --input-type binary --output-type binary \
  --output "/work/${FILE}.sops" "/work/${FILE}"
rm "/work/${FILE}"
echo "encrypted $(wc -c < "/work/${FILE}.sops") bytes"
