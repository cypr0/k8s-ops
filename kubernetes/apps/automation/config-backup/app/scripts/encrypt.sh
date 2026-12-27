#!/bin/sh
# Encrypt for the repository's age key and drop the clear text, so that the
# upload container never sees it.
set -eu
sops encrypt --age "$AGE_RECIPIENT" --input-type binary --output-type binary \
  --output /work/config.xml.sops /work/config.xml
rm /work/config.xml
echo "encrypted $(wc -c < /work/config.xml.sops) bytes"
