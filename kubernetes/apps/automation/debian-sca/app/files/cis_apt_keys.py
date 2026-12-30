"""Exit 1 unless every active APT source names its key outside trusted.gpg.d
(harden.yml). Read only."""
import glob, os, re, sys

bad = []

def check(where, signed_by):
    if not signed_by:
        bad.append(where + ": no Signed-By")
    elif "BEGIN PGP" not in signed_by:
        for p in re.split(r"[\s,]+", signed_by.strip()):
            real = os.path.realpath(p)
            if not os.path.isfile(real) or real.startswith("/etc/apt/trusted.gpg"):
                bad.append("%s: key %s is missing or in trusted.gpg.d" % (where, p))

total = 0
for path in ["/etc/apt/sources.list"] + sorted(glob.glob("/etc/apt/sources.list.d/*.list")):
    if os.path.exists(path):
        for line in open(path):
            m = re.match(r"\s*deb(?:-src)?\s+(\[[^\]]*\])?", line)
            if m:
                total += 1
                s = re.search(r"signed-by=([^\s\]]+)", m.group(1) or "", re.I)
                check(path, s and s.group(1))
for path in sorted(glob.glob("/etc/apt/sources.list.d/*.sources")):
    for stanza in re.split(r"\n\s*\n", open(path).read()):
        text = "\n".join(x for x in stanza.splitlines() if not x.startswith("#"))
        if not re.search(r"^types\s*:", text, re.I | re.M):
            continue
        if re.search(r"^enabled\s*:\s*(no|false|0)[ \t]*(?=\n|\Z)", text, re.I | re.M):
            continue
        total += 1
        s = re.search(r"^signed-by\s*:((?:.*)(?:\n[ \t].*)*)", text, re.I | re.M)
        check(path, s and s.group(1).strip())
if not total:
    bad.append("no active source found")
print("\n".join(bad) or "%d sources, all with their own key" % total)
sys.exit(bool(bad))
