#!/usr/bin/env python3
"""ISMS checks for the Debian servers dnssrv and n8n-sandbox, second half.

Called by srv-sca (isms_srv_sca.sh) for the keys it does not know itself:
  isms_srv_sca.py <key>   prints one line, "PASS: ..." or "FAIL: ..."
  isms_srv_sca.py --keys  lists the keys

The functions are the ones of proxmox-ansible (isms_summary.py). Target values
come from /usr/local/lib/isms/baseline.json (srv_baseline of the playbook).
Read only, except for the first-seen dates of pending updates in /var/lib/isms.
"""
import fnmatch
import functools
import glob
import grp
import ipaddress
import json
import os
import pwd
import re
import shlex
import stat
import subprocess
import sys
import time

# ================================================================ CIS rec re-checks
# Read only. One function per recommendation the playbook is responsible for;
# each returns (verified, detail) and never raises.

_RC_BIN_DIRS = ("/usr/sbin", "/usr/bin", "/sbin", "/bin")
_RC_SYSCTL_DIRS = ("/etc/sysctl.d", "/run/sysctl.d", "/usr/local/lib/sysctl.d",
                   "/usr/lib/sysctl.d", "/lib/sysctl.d")
_RC_AUDITD_CONF = "/etc/audit/auditd.conf"
_RC_AUDIT_TOOLS = ("auditctl", "aureport", "ausearch", "auditd", "augenrules")
_RC_SSHD_CONFIG = "/etc/ssh/sshd_config"
_RC_SSHD_DROPIN = "/etc/ssh/sshd_config.d"
_RC_WALK_LIMIT = 50000

# ---------------------------------------------------------------- generic helpers

def _rc_d(msg, limit=160):
    msg = " ".join(str(msg).split())
    return msg if len(msg) <= limit else msg[:limit - 3] + "..."

def _rc_safe(fn):
    """Wrap a check so it never raises and always yields (bool, short str)."""
    @functools.wraps(fn)
    def wrapper():
        try:
            ok, msg = fn()
            return bool(ok), _rc_d(msg)
        except Exception as exc:  # noqa: BLE001 - checks must never raise
            return False, _rc_d("error: %s: %s" % (type(exc).__name__, exc))
    return wrapper

def _rc_which(name, dirs=_RC_BIN_DIRS):
    for d in dirs:
        p = os.path.join(d, name)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return None

def _rc_run(args, timeout=10):
    """Run a command (no shell); returns (returncode or None, stdout)."""
    try:
        env = dict(os.environ, LC_ALL="C", LANG="C")
        p = subprocess.run(args, capture_output=True, text=True, timeout=timeout, env=env)
        return p.returncode, p.stdout
    except (OSError, subprocess.SubprocessError, ValueError):
        return None, ""

def _rc_read(path):
    with open(path, encoding="utf-8", errors="replace") as fh:
        return fh.read()

def _rc_uname(uid):
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return str(uid)

def _rc_gname(gid):
    try:
        return grp.getgrgid(gid).gr_name
    except KeyError:
        return str(gid)

def _rc_gids(*names):
    """Resolve group names to gids; unknown names are dropped."""
    out = {0} if "root" in names else set()
    for g in grp.getgrall():
        if g.gr_name in names:
            out.add(g.gr_gid)
    return out

def _rc_mode_excess(mode, maxmode):
    """Bits set in mode that are not allowed by maxmode (0 means compliant)."""
    return mode & ~maxmode & 0o7777

def _rc_attr_problems(path, maxmode=None, uids=(0,), gids=(0,), follow=True):
    """List of problems for one path. Raises OSError if the path is missing."""
    st = os.stat(path) if follow else os.lstat(path)
    mode = stat.S_IMODE(st.st_mode)
    probs = []
    if maxmode is not None and _rc_mode_excess(mode, maxmode):
        probs.append("%s mode %04o (max %04o)" % (path, mode, maxmode))
    if uids is not None and st.st_uid not in uids:
        probs.append("%s owner %s" % (path, _rc_uname(st.st_uid)))
    if gids is not None and st.st_gid not in gids:
        probs.append("%s group %s" % (path, _rc_gname(st.st_gid)))
    return probs

def _rc_path_check(path, maxmode, uids=(0,), gids=(0,), missing_ok=False):
    """Single path check (stat follows symlinks, like stat -L)."""
    try:
        probs = _rc_attr_problems(path, maxmode, uids, gids)
    except FileNotFoundError:
        return missing_ok, "%s does not exist" % path
    if probs:
        return False, "; ".join(probs)
    return True, "%s ok%s" % (path, "" if maxmode is None else " (max %04o)" % maxmode)

def _rc_files_check(paths, maxmode, uids=(0,), gids=(0,), label="files", follow=True):
    """Check many paths; vanished paths are skipped. Pass if no problems."""
    bad, n = [], 0
    for p in sorted(set(paths)):
        try:
            probs = _rc_attr_problems(p, maxmode, uids, gids, follow=follow)
        except OSError:
            continue
        n += 1
        bad.extend(probs)
    if bad:
        return False, "%d issue(s): %s" % (len(bad), "; ".join(bad[:3]))
    return True, "%d %s checked, all ok" % (n, label)

def _rc_walk(top, follow=False, maxdepth=None, xdev=False, prune=()):
    """Yield regular files below top, roughly like find [-L] -type f [-maxdepth] [-xdev]."""
    try:
        tst = os.stat(top)
    except OSError:
        return
    if not stat.S_ISDIR(tst.st_mode):
        return
    seen, stack, count = set(), [(top, 1)], 0
    while stack:
        d, depth = stack.pop()
        try:
            dst = os.stat(d)
            names = sorted(os.listdir(d))
        except OSError:
            continue
        if (dst.st_dev, dst.st_ino) in seen:
            continue  # symlink loop guard
        seen.add((dst.st_dev, dst.st_ino))
        for n in names:
            count += 1
            if count > _RC_WALK_LIMIT:
                return
            p = os.path.join(d, n)
            try:
                st = os.stat(p) if follow else os.lstat(p)
            except OSError:
                continue
            if xdev and st.st_dev != tst.st_dev:
                continue
            if stat.S_ISREG(st.st_mode):
                yield p
            elif stat.S_ISDIR(st.st_mode) and p not in prune \
                    and (maxdepth is None or depth < maxdepth):
                stack.append((p, depth + 1))

def _rc_list_entries(d):
    """Non-hidden entries of a directory (what a shell '*' glob returns)."""
    try:
        return [os.path.join(d, n) for n in sorted(os.listdir(d)) if not n.startswith(".")]
    except OSError:
        return []

# ---------------------------------------------------------------- APT key / source helpers

_RC_SIGNED_BY = re.compile(r"\bSigned-By\b\s*[=:]\s*(\S+)", re.I)

def _rc_signed_by_paths(files):
    """Key file paths referenced by Signed-By in .list/.sources files."""
    out = set()
    for f in files:
        try:
            text = _rc_read(f)
        except OSError:
            continue
        for m in _RC_SIGNED_BY.finditer(text):
            for part in m.group(1).rstrip("]").split(","):
                if part.startswith("/"):
                    out.add(part)
    return out

def _rc_apt_source_files(base="/etc/apt"):
    d = os.path.join(base, "sources.list.d")
    return [os.path.join(base, "sources.list")] + sorted(
        glob.glob(os.path.join(d, "*.list")) + glob.glob(os.path.join(d, "*.sources")))

# ---------------------------------------------------------------- sysctl helpers

def _rc_ufw_sysctl_file(default_file="/etc/default/ufw"):
    try:
        text = _rc_read(default_file)
    except OSError:
        return None
    path = None
    for line in text.splitlines():
        m = re.match(r"\s*IPT_SYSCTL=(.*)$", line)
        if m:
            path = m.group(1).strip().strip("\"'")
    return path if path and os.path.isfile(path) else None

def _rc_sysctl_files(dirs=_RC_SYSCTL_DIRS, conf="/etc/sysctl.conf", ufw_default="/etc/default/ufw"):
    """Config files in the order they are applied (last one wins)."""
    chosen = {}
    for d in dirs:
        try:
            names = os.listdir(d)
        except OSError:
            continue
        for n in names:
            if n.endswith(".conf") and n not in chosen:  # earlier dir masks later ones
                chosen[n] = os.path.join(d, n)
    files = [chosen[n] for n in sorted(chosen)]
    seen = {os.path.realpath(f) for f in files}
    if os.path.isfile(conf) and os.path.realpath(conf) not in seen:
        files.append(conf)
    ufw = _rc_ufw_sysctl_file(ufw_default)
    if ufw and os.path.realpath(ufw) not in seen:
        files.append(ufw)  # ufw applies its file after systemd-sysctl
    return files

def _rc_sysctl_file_value(path, key):
    """Last value assigned to key in one file (dot or slash notation), or None."""
    val = None
    try:
        text = _rc_read(path)
    except OSError:
        return None
    for line in text.splitlines():
        s = line.strip()
        if not s or s[0] in "#;" or "=" not in s:
            continue
        k, v = s.split("=", 1)
        if k.strip().lstrip("-").strip().replace("/", ".") == key:
            val = v.strip()
    return val

def _rc_sysctl_persisted(key, **kw):
    """(effective persisted value, file it came from) or (None, None)."""
    val, src = None, None
    for f in _rc_sysctl_files(**kw):
        v = _rc_sysctl_file_value(f, key)
        if v is not None:
            val, src = v, f
    return val, src

def _rc_sysctl_running(key, proc="/proc/sys"):
    try:
        return _rc_read(os.path.join(proc, key.replace(".", "/"))).strip()
    except OSError:
        return None

def _rc_ipv6_enabled(sysfs="/sys/module/ipv6/parameters/disable", proc="/proc/sys"):
    try:
        if not re.match(r"\s*0\b", _rc_read(sysfs)):
            return False
    except OSError:
        return False  # module parameter missing: the audit treats IPv6 as not enabled
    return not (_rc_sysctl_running("net.ipv6.conf.all.disable_ipv6", proc) == "1"
                and _rc_sysctl_running("net.ipv6.conf.default.disable_ipv6", proc) == "1")

def _rc_sysctl_zero(key, ipv6=False):
    if ipv6 and not _rc_ipv6_enabled():
        return True, "IPv6 not enabled; %s not applicable" % key
    run = _rc_sysctl_running(key)
    val, src = _rc_sysctl_persisted(key)
    probs = []
    if run is None:
        probs.append("running value unreadable")
    elif run != "0":
        probs.append("running %s=%s" % (key, run))
    if val is None:
        probs.append("not set in any sysctl config file")
    elif val != "0":
        probs.append("persisted %s=%s (%s)" % (key, val, src))
    if probs:
        return False, "; ".join(probs)
    return True, "%s=0 running and persisted in %s" % (key, src)

# ---------------------------------------------------------------- service / ssh / audit helpers

def _rc_unit_state(unit):
    """(enabled, active) as the audit greps them; None if systemctl is unavailable."""
    sc = _rc_which("systemctl")
    if not sc:
        return None
    _, en = _rc_run([sc, "is-enabled", unit])
    _, ac = _rc_run([sc, "is-active", unit])
    return "enabled" in en, any(l.startswith("active") for l in ac.splitlines())

def _rc_sshd_includes(conf=_RC_SSHD_CONFIG):
    """Include patterns from the main sshd config (relative ones resolve under /etc/ssh)."""
    pats = []
    try:
        text = _rc_read(conf)
    except OSError:
        return pats
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0].lower() == "include":
            for p in parts[1:]:
                pats.append(p if p.startswith("/") else os.path.join("/etc/ssh", p))
    return pats

def _rc_parse_sshd_banner(text):
    m = re.search(r"^banner\s+(/\S+)", text, re.I | re.M)
    return m.group(1) if m else None

def _rc_auditd_value(name, conf=_RC_AUDITD_CONF):
    """Last 'name = value' in auditd.conf; None if unset. Raises OSError if conf missing."""
    val = None
    for line in _rc_read(conf).splitlines():
        m = re.match(r"\s*%s\s*=\s*(.*?)\s*$" % re.escape(name), line, re.I)
        if m:
            val = m.group(1)
    return val or None

def _rc_audit_logdir(conf=_RC_AUDITD_CONF):
    """(directory, None) or (None, reason)."""
    if not os.path.exists(conf):
        return None, "%s not found (auditd installed?)" % conf
    lf = _rc_auditd_value("log_file", conf)
    if not lf:
        return None, "log_file not set in %s" % conf
    d = os.path.dirname(lf)
    if not os.path.isdir(d):
        return None, "audit log directory %s missing" % d
    return d, None

def _rc_audit_conf_files(base="/etc/audit"):
    return [p for p in _rc_walk(base)
            if fnmatch.fnmatch(os.path.basename(p), "*.conf")
            or fnmatch.fnmatch(os.path.basename(p), "*.rules")]

def _rc_audit_tools():
    """(resolved paths, missing names); /sbin is a symlink to /usr/sbin on trixie."""
    found, missing = [], []
    for t in _RC_AUDIT_TOOLS:
        for d in ("/sbin", "/usr/sbin"):
            if os.path.exists(os.path.join(d, t)):
                found.append(os.path.join(d, t))
                break
        else:
            missing.append(t)
    return found, missing

def _rc_tools_check(maxmode, uids, gids):
    found, missing = _rc_audit_tools()
    if missing:
        return False, "audit tool(s) missing: %s" % ", ".join(missing)
    return _rc_files_check(found, maxmode, uids, gids, "audit tools")

def _rc_parse_apt_policy(text):
    inst = cand = None
    for line in text.splitlines():
        s = line.strip()
        if inst is None and s.startswith("Installed:"):
            inst = s.split(":", 1)[1].strip()
        elif cand is None and s.startswith("Candidate:"):
            cand = s.split(":", 1)[1].strip()
    return inst, cand

def _rc_chrony_files(main="/etc/chrony/chrony.conf"):
    """Main chrony config plus files pulled in via confdir/sourcedir."""
    files = [main]
    try:
        text = _rc_read(main)
    except OSError:
        return files
    for line in text.splitlines():
        parts = line.split()
        if len(parts) < 2 or parts[0] not in ("confdir", "sourcedir"):
            continue
        for loc in parts[1:]:
            if os.path.isdir(loc):
                d, pat = loc, "*"
            elif re.search(r"/\*\.[^#/]*\s*$", loc) or os.path.isfile(loc):
                d, pat = os.path.dirname(loc), os.path.basename(loc)
            else:
                continue
            files += [os.path.realpath(p) for p in _rc_walk(d, follow=True)
                      if fnmatch.fnmatch(os.path.basename(p), pat)]
    return files

def _rc_chrony_sources(files):
    rx = re.compile(r"^\s*(server|pool)(\s+|\s*:\s*).+\b", re.I | re.M)
    hits = []
    for f in files:
        try:
            if rx.search(_rc_read(f)):
                hits.append(f)
        except OSError:
            continue
    return hits

# ---------------------------------------------------------------- checks

def _rc_c_apt_keys():
    roots = ("/usr/share/keyrings/", "/etc/apt/trusted.gpg.d/")
    step1 = [p for r in roots for p in _rc_walk(r, follow=True, xdev=True)
             if fnmatch.fnmatch(os.path.basename(p), "*gpg")]
    ok1, d1 = _rc_files_check(step1, 0o644, label="keyring files")
    extra = set()
    for ref in _rc_signed_by_paths(_rc_apt_source_files()):
        real = os.path.realpath(ref)
        if os.path.exists(ref) and not real.startswith(roots):
            extra.add(real)  # keys outside the two standard dirs
    ok2, d2 = _rc_files_check(extra, 0o644, label="other Signed-By keys")
    if not ok1:
        return False, d1
    if not ok2:
        return False, "Signed-By key: " + d2
    return True, "%s; %s" % (d1, d2)

def _rc_c_sources_files():
    files = [p for p in _rc_list_entries("/etc/apt/sources.list.d") if os.path.isfile(p)]
    return _rc_files_check(files, 0o644, label="sources.list.d files")

def _rc_c_banner():
    sshd = _rc_which("sshd")
    if not sshd:
        return True, "sshd not installed; no banner file to check"
    rc, out = _rc_run([sshd, "-T"])
    if rc != 0:
        return False, "error: sshd -T failed (rc=%s)" % rc
    banner = _rc_parse_sshd_banner(out)
    if not banner:
        return True, "no sshd Banner file configured (see 1.6.5)"
    return _rc_path_check(banner, 0o644, missing_ok=True)

def _rc_c_single_timesync():
    tsd = _rc_unit_state("systemd-timesyncd.service")
    chr_ = _rc_unit_state("chrony.service")
    if tsd is None or chr_ is None:
        return False, "systemctl not available; cannot determine time daemons"
    in_use = [n for n, s in (("systemd-timesyncd", tsd), ("chrony", chr_)) if any(s)]
    if len(in_use) == 1:
        return True, "only %s is enabled/active" % in_use[0]
    if not in_use:
        return False, "no time sync daemon enabled or active"
    return False, "both chrony and systemd-timesyncd are enabled/active"

def _rc_c_chrony():
    st = _rc_unit_state("chrony.service")
    if st is None:
        return False, "systemctl not available; cannot tell if chrony is in use"
    if not any(st):
        return True, "chrony not in use; not applicable"
    hits = _rc_chrony_sources(_rc_chrony_files())
    if hits:
        return True, "server/pool configured in %d file(s), e.g. %s" % (len(hits), hits[0])
    return False, "no server/pool line in chrony configuration"

def _rc_c_sshd_config():
    ok, d = _rc_path_check(_RC_SSHD_CONFIG, 0o600)
    if not ok:
        return False, d
    files = {p for p in _rc_walk(_RC_SSHD_DROPIN, xdev=True) if p.endswith(".conf")}
    for pat in _rc_sshd_includes():
        files.update(p for p in glob.glob(pat) if os.path.isfile(p))
    ok2, d2 = _rc_files_check(files, 0o600, label="drop-in files")
    return ok2, d2 if not ok2 else "%s; %s" % (d, d2)

def _rc_c_sshd_dropin_dir():
    dirs = [_RC_SSHD_DROPIN]
    for pat in _rc_sshd_includes():  # extra Include dirs (other than /etc/ssh itself)
        d = os.path.dirname(pat)
        if glob.has_magic(pat) and not glob.has_magic(d) and d not in dirs \
                and d.rstrip("/") != "/etc/ssh":
            dirs.append(d)
    bad = []
    for d in dirs:
        try:
            bad += _rc_attr_problems(d, 0o700)
        except FileNotFoundError:
            continue
    if bad:
        return False, "; ".join(bad)
    return True, "sshd drop-in dir(s) ok or absent: %s" % ", ".join(dirs)

def _rc_c_cracklib_latest():
    pkg = "cracklib-runtime"
    dq, ac = _rc_which("dpkg-query"), _rc_which("apt-cache")
    if not dq or not ac:
        return False, "dpkg-query/apt-cache not available"
    rc, out = _rc_run([dq, "-W", "-f=${Status}", pkg])
    if rc != 0 or not out.strip().endswith(" installed"):
        return False, "%s is not installed" % pkg
    _, pol = _rc_run([ac, "policy", pkg], timeout=30)  # local lists only, no update
    inst, cand = _rc_parse_apt_policy(pol)
    if not inst or inst == "(none)" or not cand or cand == "(none)":
        return False, "cannot determine installed/candidate version of %s" % pkg
    if inst != cand:
        return False, "%s %s installed, candidate %s" % (pkg, inst, cand)
    return True, "%s %s installed and equals apt candidate" % (pkg, inst)

def _rc_c_auditlog(maxmode, uids, label):
    d, why = _rc_audit_logdir()
    if not d:
        return False, why
    return _rc_files_check(_rc_walk(d, maxdepth=1), maxmode, uids, None, label, False)

def _rc_c_auditlog_group():
    if not os.path.exists(_RC_AUDITD_CONF):
        return True, "%s not found; nothing to check" % _RC_AUDITD_CONF
    lg = _rc_auditd_value("log_group")
    if lg and lg.lower() not in ("root", "adm"):
        return False, "log_group=%s (expected root or adm)" % lg
    lf = _rc_auditd_value("log_file")
    if not lf:
        return False, "log_file not set in %s" % _RC_AUDITD_CONF
    d = os.path.dirname(lf)
    files = _rc_walk(d, follow=True, prune=(os.path.join(d, "lost+found"),))
    ok, det = _rc_files_check(files, None, None, _rc_gids("root", "adm"), "audit log files")
    return ok, det if not ok else "log_group %s; %s" % (lg or "unset", det)

def _rc_c_auditlog_dir():
    d, why = _rc_audit_logdir()
    if not d:
        return False, why
    return _rc_path_check(d, 0o750, None, None)

def _rc_c_auditconf(maxmode, uids, gids):
    return _rc_files_check(_rc_audit_conf_files(), maxmode, uids, gids, "audit config files")

_rc_S = _rc_safe

REC_CHECKS = {
    "1.2.1.3": _rc_S(_rc_c_apt_keys),
    "1.2.1.4": _rc_S(lambda: _rc_path_check("/etc/apt/trusted.gpg.d", 0o755)),
    "1.2.1.5": _rc_S(lambda: _rc_path_check("/etc/apt/auth.conf.d", 0o755)),
    "1.2.1.6": _rc_S(lambda: _rc_files_check(_rc_list_entries("/etc/apt/auth.conf.d"),
                                             0o640, label="auth.conf.d entries")),
    "1.2.1.7": _rc_S(lambda: _rc_path_check("/usr/share/keyrings", 0o755)),
    "1.2.1.8": _rc_S(lambda: _rc_path_check("/etc/apt/sources.list.d", 0o755)),
    "1.2.1.9": _rc_S(_rc_c_sources_files),
    "1.6.10": _rc_S(_rc_c_banner),
    "2.3.1.1": _rc_S(_rc_c_single_timesync),
    "2.3.3.1": _rc_S(_rc_c_chrony),
    "3.3.1.1": _rc_S(lambda: _rc_sysctl_zero("net.ipv4.ip_forward")),
    "3.3.1.2": _rc_S(lambda: _rc_sysctl_zero("net.ipv4.conf.all.forwarding")),
    "3.3.1.3": _rc_S(lambda: _rc_sysctl_zero("net.ipv4.conf.default.forwarding")),
    "3.3.2.1": _rc_S(lambda: _rc_sysctl_zero("net.ipv6.conf.all.forwarding", ipv6=True)),
    "3.3.2.2": _rc_S(lambda: _rc_sysctl_zero("net.ipv6.conf.default.forwarding", ipv6=True)),
    "5.1.1": _rc_S(_rc_c_sshd_config),
    "5.1.2": _rc_S(_rc_c_sshd_dropin_dir),
    "5.3.1.4": _rc_S(_rc_c_cracklib_latest),
    "6.2.4.1": _rc_S(lambda: _rc_c_auditlog(0o640, None, "audit log files")),
    "6.2.4.2": _rc_S(lambda: _rc_c_auditlog(None, (0,), "audit log files")),
    "6.2.4.3": _rc_S(_rc_c_auditlog_group),
    "6.2.4.4": _rc_S(_rc_c_auditlog_dir),
    "6.2.4.5": _rc_S(lambda: _rc_c_auditconf(0o640, None, None)),
    "6.2.4.6": _rc_S(lambda: _rc_c_auditconf(None, (0,), None)),
    "6.2.4.7": _rc_S(lambda: _rc_c_auditconf(None, None, (0,))),
    "6.2.4.8": _rc_S(lambda: _rc_tools_check(0o755, None, None)),
    "6.2.4.9": _rc_S(lambda: _rc_tools_check(None, (0,), None)),
    "6.2.4.10": _rc_S(lambda: _rc_tools_check(None, None, (0,))),
}


# ================================================================ inventory checks

def _run(cmd, timeout=30):
    """stdout of a command, "" if it is missing or fails to start."""
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def _read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return None


def _sysctl(key):
    v = _read("/proc/sys/" + key.replace(".", "/"))
    return None if v is None else v.strip()


def _ifaces(ignore):
    out = []
    for name in sorted(os.listdir("/sys/class/net")):
        if name == "lo" or any(fnmatch.fnmatchcase(name, p) for p in ignore):
            continue
        if not os.path.isdir(os.path.join("/sys/class/net", name)):
            continue                                # bonding_masters and other plain files
        out.append(name)
    return out


def _if_addrs(fam):
    """{iface: [ip_interface]} for global addresses of one family ("-4"/"-6")."""
    res = {}
    try:
        data = json.loads(_run(["ip", "-j", fam, "addr", "show", "scope", "global"]) or "[]")
    except ValueError:
        data = []
    for link in data:
        for a in link.get("addr_info", []):
            try:
                res.setdefault(link.get("ifname"), []).append(
                    ipaddress.ip_interface(f"{a['local']}/{a.get('prefixlen', 128)}"))
            except (KeyError, ValueError):
                pass
    return res


def facts_kernel_modules(bl, inv):
    """Filesystem (kernel/fs, without nls) and network (kernel/net) modules of the
    running kernel against the allow-list: loaded ones, and loadable ones that are
    neither allow-listed nor disabled (install /bin/false|true AND blacklist)."""
    allow = bl.get("kernel_modules", {}).get("allow", [])
    base = f"/lib/modules/{os.uname().release}/kernel"
    mods = {}                                     # name -> relative path
    for top in ("fs", "net"):
        for root, _, files in os.walk(os.path.join(base, top)):
            rel_root = os.path.relpath(root, base)
            if rel_root.startswith("fs/nls"):
                continue
            for fn in files:
                if ".ko" in fn:
                    mods.setdefault(fn.split(".ko")[0].replace("-", "_"), f"{rel_root}/{fn}")
    if not mods:
        return None
    deps = {}
    for line in (_read(f"/lib/modules/{os.uname().release}/modules.dep") or "").splitlines():
        mod, _, needs = line.partition(":")
        deps[os.path.basename(mod).split(".ko")[0].replace("-", "_")] = [
            os.path.basename(n).split(".ko")[0].replace("-", "_") for n in needs.split()]
    listed = {n for n, p in mods.items() if any(fnmatch.fnmatchcase(p, a) for a in allow)}
    # modules.dep lists every module a module needs, not only the next one
    listed |= {d for n in list(listed) for d in deps.get(n, ()) if d in mods}
    loaded = {l.split()[0] for l in (_read("/proc/modules") or "").splitlines() if l.strip()}
    cfg = _run(["modprobe", "--showconfig"], 60)
    inst = {m.replace("-", "_") for m in re.findall(r"^install\s+(\S+)\s+(?:/usr)?/bin/(?:false|true)\s*$", cfg, re.M)}
    black = {m.replace("-", "_") for m in re.findall(r"^blacklist\s+(\S+)\s*$", cfg, re.M)}
    unl_loaded = sorted(n for n in mods if n in loaded and n not in listed)
    unl_open = sorted(n for n in mods if n not in listed and not (n in inst and n in black))
    inv["kernel_modules_unlisted_loaded"] = [mods[n] for n in unl_loaded]
    inv["kernel_modules_unlisted_loadable_dirs"] = sorted(
        {os.path.dirname(mods[n]) for n in unl_open})
    return {"modules_total": len(mods), "allowlisted": len(listed),
            "unlisted_loaded": len(unl_loaded), "unlisted_loadable_not_disabled": len(unl_open)}


ALLOWED_KEYRING_DIRS = ("/usr/share/keyrings/", "/etc/apt/keyrings/")


def facts_apt_sources(bl, inv):
    entries = []                                   # (file, signed_by or None)
    files = ["/etc/apt/sources.list"] + sorted(glob.glob("/etc/apt/sources.list.d/*.list"))
    for f in files:
        for line in (_read(f) or "").splitlines():
            m = re.match(r"^\s*deb(?:-src)?\s+(\[[^\]]*\])?", line)
            if not m:
                continue
            opts = m.group(1) or ""
            sb = re.search(r"signed-by=([^\s\]]+)", opts)
            entries.append((f, sb.group(1) if sb else None))
    for f in sorted(glob.glob("/etc/apt/sources.list.d/*.sources")):
        for stanza in re.split(r"\n\s*\n", _read(f) or ""):
            fields, key = {}, None
            for line in stanza.splitlines():
                if line.startswith("#"):
                    continue
                if line[:1] in (" ", "\t") and key:
                    fields[key] += "\n" + line.strip()
                elif ":" in line:
                    key, _, val = line.partition(":")
                    key = key.strip().lower()
                    fields[key] = val.strip()
            if "types" not in fields or fields.get("enabled", "yes").lower() in ("no", "false", "0"):
                continue
            sb = fields.get("signed-by")
            if sb and "BEGIN PGP" in sb:
                sb = "inline"
            entries.append((f, sb or None))
    without = sum(1 for _, sb in entries if not sb)
    outside = sorted({sb for _, sb in entries if sb and sb != "inline"
                      for p in sb.split(",") if not p.startswith(ALLOWED_KEYRING_DIRS)})
    trusted = [p for p in glob.glob("/etc/apt/trusted.gpg.d/*") if os.path.isfile(p)]
    if os.path.isfile("/etc/apt/trusted.gpg"):
        trusted.append("/etc/apt/trusted.gpg")
    inv["apt_without_signed_by"] = sorted({f for f, sb in entries if not sb})
    inv["apt_keyrings_outside"] = outside
    inv["apt_trusted_gpg"] = sorted(trusted)
    return {"sources_total": len(entries), "sources_without_signed_by": without,
            "keyrings_outside_allowed_dirs": len(outside), "trusted_gpg_keys": len(trusted)}


def _days_since(ts, now):
    return max(0, int((now - ts) // 86400))


def facts_patch_state(bl, inv, state_dir, write_state):
    now = time.time()
    out = _run(["apt", "list", "--upgradable"], 120)
    pending = sorted({l.split("/")[0] for l in out.splitlines() if "/" in l and "[upgradable" in l})
    held = set(_run(["apt-mark", "showhold"]).split())
    unheld = [p for p in pending if p not in held]
    sf = os.path.join(state_dir, "patch-state.json")
    try:
        first = json.loads(_read(sf) or "{}").get("first_seen", {})
    except ValueError:
        first = {}
    first = {p: first.get(p, now) for p in unheld}
    if write_state:
        os.makedirs(state_dir, mode=0o750, exist_ok=True)
        tmp = sf + ".tmp"
        with open(tmp, "w") as f:
            json.dump({"first_seen": first}, f)
        os.replace(tmp, sf)
    oldest = _days_since(min(first.values()), now) if first else None
    # Newest installed kernel of the running flavour (the Pi has two) vs the running
    # one; the image's mtime dates the install.
    running = os.uname().release
    flavour = running.split("-", 1)[-1]
    kernels = [os.path.basename(p)[len("vmlinuz-"):] for p in glob.glob("/boot/vmlinuz-*")]
    kernels = [k for k in kernels if k.split("-", 1)[-1] == flavour]

    def vkey(v):
        return [int(x) if x.isdigit() else x for x in re.split(r"[.\-+~]", v)]

    reboot = None
    if kernels:
        newest = max(kernels, key=vkey)
        if newest != running:
            try:
                reboot = _days_since(os.stat(f"/boot/vmlinuz-{newest}").st_mtime, now)
            except OSError:
                reboot = None
        inv["kernel_running_newest"] = [running, newest]
    inv["patch_pending_unheld"] = unheld[:50]
    return {"upgradable_unheld": len(unheld), "oldest_pending_days": oldest,
            "kernel_reboot_pending_days": reboot}


def _bind_class(addr, uplink_addrs):
    a = addr.strip("[]").split("%")[0]
    if a in ("*", "0.0.0.0", "::"):
        return "wildcard"
    try:
        ip = ipaddress.ip_address(a)
    except ValueError:
        return "other"
    if ip.is_loopback:
        return "loopback"
    if any(ip == i.ip for i in uplink_addrs):
        return "uplink"
    return "local"


def _sockets(uplink_addrs):
    socks = []
    for line in _run(["ss", "-H", "-tulpn"]).splitlines():
        parts = line.split()
        if len(parts) < 5:
            continue
        proto = parts[0]
        local = parts[4]
        addr, _, port = local.rpartition(":")
        procs = re.findall(r'\("([^"]+)"', line)
        socks.append({"proto": "tcp" if proto.startswith("tcp") else "udp",
                      "port": int(port) if port.isdigit() else -1,
                      "proc": procs[0] if procs else "?",
                      "bind": _bind_class(addr, uplink_addrs)})
    return socks


def facts_listening_services(bl, inv, ctx):
    allow = bl.get("listening_services", {}).get("allow", [])

    def listed(s):
        for a in allow:
            ports = a.get("ports", [a.get("port")])
            if a.get("proc") not in ("*", s["proc"]) or a.get("proto", s["proto"]) != s["proto"]:
                continue
            if "*" not in ports and s["port"] not in ports:
                continue
            if s["bind"] in a.get("bind", ["loopback", "local", "wildcard", "uplink"]):
                return True
        return False

    socks = ctx["sockets"]
    unl = [s for s in socks if not listed(s)]
    upl = [s for s in unl if s["bind"] in ("wildcard", "uplink")]
    inv["listening_unlisted"] = sorted({f"{s['proto']}/{s['port']} {s['proc']} {s['bind']}" for s in unl})
    return {"sockets_total": len(socks), "unlisted": len(unl), "uplink_bound_unlisted": len(upl)}


SUID_SKIP_FS = {"nfs", "nfs4", "proc", "smb", "smb3", "cifs", "vfat", "iso9660", "efivarfs",
                "selinuxfs", "sysfs", "cgroup", "cgroup2", "bpf", "tracefs", "debugfs", "securityfs",
                "pstore", "configfs", "fusectl", "mqueue", "hugetlbfs", "autofs", "binfmt_misc", "devpts"}


def _suid_mounts(prune):
    """Mount points to search: what findmnt lists, minus pseudo/remote/removable
    file systems, mounts that are noexec or nosuid anyway, and guest storage."""
    res = []
    for line in _run(["findmnt", "-Rnl", "-o", "TARGET,FSTYPE,OPTIONS"]).splitlines():
        parts = line.split()
        if len(parts) < 3:
            continue
        target, fs, opts = parts[0], parts[1], parts[2].split(",")
        if fs in SUID_SKIP_FS or "noexec" in opts or "nosuid" in opts:
            continue
        if any(target == g or target.startswith(g + "/") for g in prune):
            continue
        res.append(target)
    return res or ["/"]


def facts_suid_sgid(bl, inv, ctx):
    base = bl.get("suid_sgid", {}).get("baseline", {})
    prune = ctx["guest_paths"]
    found = {}
    for mnt in _suid_mounts(prune):
        try:
            dev = os.lstat(mnt).st_dev
        except OSError:
            continue
        for root, dirs, files in os.walk(mnt, topdown=True):
            keep = []
            for d in dirs:
                p = os.path.join(root, d)
                if p in prune:
                    continue
                try:
                    if os.lstat(p).st_dev != dev:   # -xdev: another mount, searched on its own
                        continue
                except OSError:
                    continue
                keep.append(d)
            dirs[:] = keep
            for fn in files:
                p = os.path.join(root, fn)
                try:
                    st = os.lstat(p)
                except OSError:
                    continue
                if stat.S_ISREG(st.st_mode) and st.st_mode & 0o6000:
                    found[p] = f"{stat.S_IMODE(st.st_mode):o} {_uname(st.st_uid)} {_gname(st.st_gid)}"
    new = sorted(p for p in found if p not in base)
    changed = sorted(p for p in found if p in base and base[p] != found[p])
    inv["suid_sgid_not_in_baseline"] = [f"{p} {found[p]}" for p in new]
    inv["suid_sgid_changed"] = [f"{p} {base[p]} -> {found[p]}" for p in changed]
    return {"files_total": len(found), "not_in_baseline": len(new), "changed_vs_baseline": len(changed)}


def _uname(uid):
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return str(uid)


def _gname(gid):
    try:
        return grp.getgrgid(gid).gr_name
    except KeyError:
        return str(gid)


def facts_ipv6(bl, inv):
    """disable_ipv6 / has a global address / forwarding of every interface against the baseline."""
    want = bl["ipv6"]
    v6, dev = _if_addrs("-6"), []
    ifs = _ifaces(want.get("ignore_ifaces", []))
    for i in ifs:
        a = {"disable_ipv6": _sysctl(f"net.ipv6.conf.{i}.disable_ipv6") in (None, "1"),
             "global": bool(v6.get(i)),
             "forwarding": _sysctl(f"net.ipv6.conf.{i}.forwarding") == "1"}
        s = want["ifaces"].get(i)
        if s is None:
            dev.append(f"{i}: no target state")
            continue
        dev += [f"{i}.{k}={a[k]}" for k in a if s[k] != a[k]]
    inv["ipv6_deviations"] = dev
    return {"interfaces_total": len(ifs), "deviations": len(dev)}


def _baseline():
    with open("/usr/local/lib/isms/baseline.json", encoding="utf-8") as f:
        return json.load(f)


def _verdict(facts, inv, zero, positive):
    """ok only if every counter in zero is 0 and every one in positive is above 0."""
    if facts is None:
        return False, "nothing found to check"
    bad = [f"{k}={facts[k]}" for k in zero if facts[k] != 0] + [f"{k}={facts[k]}" for k in positive if facts[k] < 1]
    if bad:
        detail = [str(x) for v in inv.values() if isinstance(v, list) for x in v]
        return False, "; ".join(bad) + ": " + ", ".join(detail)
    return True, ", ".join(f"{k}={v}" for k, v in facts.items())


def c_modules():
    inv = {}
    return _verdict(facts_kernel_modules(_baseline(), inv), inv,
                    ("unlisted_loaded", "unlisted_loadable_not_disabled"), ("modules_total",))


def c_apt():
    inv = {}
    return _verdict(facts_apt_sources(_baseline(), inv), inv,
                    ("sources_without_signed_by", "keyrings_outside_allowed_dirs", "trusted_gpg_keys"),
                    ("sources_total",))


def c_patches():
    bl, inv = _baseline(), {}
    r = facts_patch_state(bl, inv, "/var/lib/isms", True)
    days, reboot = r["oldest_pending_days"], r["kernel_reboot_pending_days"]
    # A list that has not been refreshed would hide every pending update.
    lists = max((os.stat(p).st_mtime for p in glob.glob("/var/lib/apt/lists/*InRelease")), default=0)
    age = _days_since(lists, time.time())
    text = f"{r['upgradable_unheld']} pending, oldest {days} days, reboot pending {reboot} days, lists {age} days old"
    grace = bl["patch_grace_days"]
    return age <= 2 and (days or 0) <= grace and (reboot or 0) <= grace, text


def c_sockets():
    inv = {}
    return _verdict(facts_listening_services(_baseline(), inv, {"sockets": _sockets([])}), inv,
                    ("unlisted",), ("sockets_total",))


def c_ipv6():
    inv = {}
    return _verdict(facts_ipv6(_baseline(), inv), inv, ("deviations",), ("interfaces_total",))


def c_suid():
    bl, inv = _baseline(), {}
    return _verdict(facts_suid_sgid(bl, inv, {"guest_paths": set(bl.get("guest_paths", []))}), inv,
                    ("not_in_baseline", "changed_vs_baseline"), ("files_total",))


CHECKS = dict(REC_CHECKS)
CHECKS.update({"1.1.1.11": _rc_safe(c_modules), "3.2.7": _rc_safe(c_modules), "1.2.1.1": _rc_safe(c_apt),
               "1.2.2.1": _rc_safe(c_patches), "2.1.23": _rc_safe(c_sockets), "3.1.1": _rc_safe(c_ipv6),
               "7.1.13": _rc_safe(c_suid)})

if __name__ == "__main__":
    if sys.argv[1:] == ["--keys"]:
        print("\n".join(CHECKS))
    elif len(sys.argv) == 2 and sys.argv[1] in CHECKS:
        ok, text = CHECKS[sys.argv[1]]()
        print(("PASS: " if ok else "FAIL: ") + text)
    else:
        print("FAIL: unknown check")
