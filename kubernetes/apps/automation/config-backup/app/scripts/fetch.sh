#!/bin/sh
# Copy config.xml and the time of its last commit out of GitLab.
set -eu
# The token goes through a credential helper, not the URL: git prints URLs in
# its error messages.
git -c credential.helper='!f() { echo "username=$(cat /secrets/GIT_USER)"; echo "password=$(cat /secrets/GIT_TOKEN)"; }; f' \
  clone --quiet --depth 1 "${GITLAB_URL}/${GIT_PROJECT}.git" /tmp/repo
cp /tmp/repo/config.xml /work/config.xml
git -C /tmp/repo log -1 --format=%ct > /work/commit_time
echo "fetched $(wc -c < /work/config.xml) bytes"
