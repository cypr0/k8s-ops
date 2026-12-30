"""Which fs/ and net/ kernel modules can be disabled (harden.yml).

stdin:  {"allow": [glob over paths below kernel/], "unused_loaded": [name]}
stdout: {"disable": [name], "unload": [name], "kept_loaded": [name]}

Read only. Every installed kernel is looked at. What an allowed or a loaded
module depends on is never disabled."""
import fnmatch, glob, json, os, sys

def name(path):
    return os.path.basename(path).split(".ko")[0].replace("-", "_")

want = json.load(sys.stdin)
unused = {n.replace("-", "_") for n in want["unused_loaded"]}
with open("/proc/modules") as f:
    loaded = {line.split()[0] for line in f if line.strip()}
paths, deps = {}, {}
for dep_file in glob.glob("/lib/modules/*/modules.dep"):
    with open(dep_file) as f:
        for line in f:
            mod, _, needs = line.partition(":")
            deps.setdefault(name(mod), set()).update(name(n) for n in needs.split())
            rel = mod.split("kernel/", 1)[-1] if mod.startswith("kernel/") else ""
            if rel.startswith(("fs/", "net/")) and not rel.startswith("fs/nls"):
                paths.setdefault(name(mod), set()).add(rel)
if not paths:
    sys.exit("no modules found below /lib/modules")

def closure(names):
    out = set()
    todo = list(names)
    while todo:
        n = todo.pop()
        if n not in out:
            out.add(n)
            todo.extend(deps.get(n, ()))
    return out

allowed = closure(n for n, ps in paths.items()
                  if any(fnmatch.fnmatchcase(p, a) for p in ps for a in want["allow"]))
keep = allowed | closure(loaded - unused)
disable = sorted(set(paths) - keep)
print(json.dumps({"disable": disable,
                  "unload": sorted(set(disable) & loaded),
                  "kept_loaded": sorted((set(paths) & loaded) - allowed - set(disable))}))
