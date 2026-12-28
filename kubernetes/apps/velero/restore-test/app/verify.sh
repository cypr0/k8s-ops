# Runs inside each restored pod (busybox sh) once Velero's restore-wait has
# finished. One line per restored volume: files, symlinks, bytes, errors
# reading a random sample of files, errors walking the tree. link_bytes is
# the length of the symlink targets: Kopia's total for a volume includes them
# in some backups and leaves them out in others, so restore-test.sh accepts
# both sums. The output is the container's termination message, so the job
# needs no access to logs.
{
  for d in /restore/*; do
    [ -d "$d" ] || continue
    files=$(find "$d" -type f 2>/dev/null | wc -l | tr -d " ")
    links=$(find "$d" -type l 2>/dev/null | wc -l | tr -d " ")
    fbytes=$(find "$d" -type f -exec stat -c %s {} + 2>/dev/null | awk '{s += $1} END {printf "%.0f", s}')
    lbytes=$(find "$d" -type l 2>/dev/null | while IFS= read -r l; do readlink "$l" | tr -d '\n' | wc -c; done | awk '{s += $1} END {printf "%.0f", s}')
    rerr=$(find "$d" -type f 2>/dev/null | shuf -n 25 | while IFS= read -r f; do cat -- "$f" >/dev/null 2>&1 || echo x; done | wc -l | tr -d " ")
    werr=$(find "$d" 2>&1 >/dev/null | wc -l | tr -d " ")
    echo "RT-VOLUME name=${d##*/} files=$files links=$links bytes=${fbytes:-0} link_bytes=${lbytes:-0} read_errors=$rerr walk_errors=$werr"
  done
  echo RT-DONE
} | tee /dev/termination-log
