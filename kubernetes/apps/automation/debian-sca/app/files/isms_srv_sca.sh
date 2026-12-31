#!/bin/bash
# ISMS checks for the Debian servers dnssrv and n8n-sandbox, scored by the Wazuh
# SCA policy isms_cis_debian13_srv (/var/ossec/etc/isms/). Installed by their
# playbooks (sca.yml); the source lives in k8s-ops, do not edit it on the host.
# Taken from proxmox-ansible (isms_pve_sca.sh): fix a shared check in both.
#
# They cover the CIS Debian Linux 13 v1.1.0 recommendations that Wazuh's
# upstream policy cis_debian13 leaves out, plus own ISMS checks. Each policy
# rule runs `srv-sca <key>` and passes only on a line starting with PASS, so a
# broken check fails instead of turning "not applicable".
#
#   srv-sca <key>   run one check, print one line: PASS[: detail] | FAIL: reason
#   srv-sca --all   run every check, one line per key (used by the playbook report)
#
# Read only: no check changes the host.

export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ---------------------------------------------------------------- helpers
# Every chk_* function ends by calling exactly one of pass/fail. Output is a
# single line; the SCA rule only matches ^PASS, so anything else is "failed"
# (never "not applicable", which the ISMS evaluates as error).

pass() { echo "PASS${1:+: $*}"; }
fail() { echo "FAIL: $*"; }

# Kernel module must not be loadable: either absent from every installed
# kernel, or (loaded = no) AND "install <mod> /bin/false|/bin/true" AND
# "blacklist <mod>" in the effective modprobe configuration.
# usage: mod_not_available <name>
mod_not_available() {
  local name="$1" u="${1//-/_}" files cfg why=()
  files=$(find /lib/modules/*/kernel /usr/lib/modules/*/kernel \
            \( -name "${name}.ko*" -o -name "${u}.ko*" \) -print -quit 2>/dev/null)
  if [ -z "$files" ]; then
    pass "$name not present in any installed kernel"; return
  fi
  if lsmod 2>/dev/null | awk '{print $1}' | grep -qx "$u"; then
    why+=("loaded")
  fi
  cfg=$(modprobe --showconfig 2>/dev/null)
  grep -Eq "^install[[:space:]]+${u}[[:space:]]+(/usr)?/bin/(false|true)[[:space:]]*$" <<<"$cfg" \
    || why+=("no install /bin/false")
  grep -Eq "^blacklist[[:space:]]+${u}[[:space:]]*$" <<<"$cfg" \
    || why+=("not blacklisted")
  if [ ${#why[@]} -eq 0 ]; then pass "$name disabled"; else fail "$name: ${why[*]}"; fi
}

# Effective persisted value of a sysctl key, following systemd-sysctl: all
# *.conf from the sysctl.d directories, a file name in an earlier directory
# masks the same name in a later one, files are read in name order and the
# last assignment wins. /etc/sysctl.conf is read last (Debian compatibility).
# Prints nothing if the key is not persisted anywhere.
sysctl_persisted() {
  local key="$1" d f base keyre
  declare -A seen=()
  local list=()
  for d in /etc/sysctl.d /run/sysctl.d /usr/local/lib/sysctl.d /usr/lib/sysctl.d /lib/sysctl.d; do
    for f in "$d"/*.conf; do
      [ -e "$f" ] || continue
      base=${f##*/}
      [ -n "${seen[$base]:-}" ] && continue
      seen[$base]=1
      list+=("$base	$f")
    done
  done
  keyre=$(sed 's/[.]/[.\/]/g' <<<"$key")
  {
    printf '%s\n' "${list[@]}" | sort | cut -f2
    [ -f /etc/sysctl.conf ] && echo /etc/sysctl.conf
  } | while read -r f; do
    [ -n "$f" ] && sed -nE "s/^[[:space:]]*-?${keyre}[[:space:]]*=[[:space:]]*([^#]*[^#[:space:]])[[:space:]]*(#.*)?$/\1/p" "$f" 2>/dev/null
  done | tail -n1
}

# Running AND persisted value must be one of the allowed values.
# usage: sysctl_is <key> <allowed> [<allowed>...]
sysctl_is() {
  local key="$1"; shift
  local run per ok_run=no ok_per=no v
  run=$(sysctl -n "$key" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/ $//')
  per=$(sysctl_persisted "$key" | tr -s '[:space:]' ' ' | sed 's/ $//')
  for v in "$@"; do
    [ "$run" = "$v" ] && ok_run=yes
    [ "$per" = "$v" ] && ok_per=yes
  done
  if [ "$ok_run" = yes ] && [ "$ok_per" = yes ]; then
    pass "$key=$run"
  else
    fail "$key running='${run:-unset}' persisted='${per:-unset}' (want $*)"
  fi
}

# True if IPv6 is disabled kernel-wide (CIS treats the IPv6 sysctls as met then).
ipv6_disabled() {
  [ ! -d /proc/sys/net/ipv6 ] && return 0
  grep -Eq '(^|[[:space:]])ipv6\.disable=1' /proc/cmdline && return 0
  [ "$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null)" = 1 ] \
    && [ "$(sysctl -n net.ipv6.conf.default.disable_ipv6 2>/dev/null)" = 1 ] && return 0
  return 1
}

# A systemd unit is "not in use": not enabled and not active (absent counts).
# usage: unit_not_in_use <unit> [<unit>...]
unit_not_in_use() {
  local u bad=()
  for u in "$@"; do
    systemctl is-enabled "$u" 2>/dev/null | grep -qx enabled && bad+=("$u enabled")
    systemctl is-active "$u" 2>/dev/null | grep -qx active && bad+=("$u active")
  done
  if [ ${#bad[@]} -eq 0 ]; then pass "$*"; else fail "${bad[*]}"; fi
}

# Mode no more permissive than <maxmode> (octal) and owner/group as given.
# Missing path -> fail unless <missing> is "ok". Prints a reason on stdout and
# returns 1 if violated, returns 0 silently otherwise (for use inside checks).
# usage: perm_ok <path> <maxmode> <owner|-> <group|-> [missing-ok]
perm_ok() {
  local p="$1" max="$2" own="$3" grp="$4" miss="${5:-}" st mode u g
  if [ ! -e "$p" ]; then
    [ "$miss" = ok ] && return 0
    echo "$p missing"; return 1
  fi
  st=$(stat -Lc '%a %U %G' "$p") || { echo "$p stat failed"; return 1; }
  read -r mode u g <<<"$st"
  if (( (8#$mode) & ~(8#$max) & 8#7777 )); then echo "$p mode $mode > $max"; return 1; fi
  [ "$own" != - ] && [ "$u" != "$own" ] && { echo "$p owner $u != $own"; return 1; }
  if [ "$grp" != - ]; then
    local ok=no gg
    for gg in ${grp//|/ }; do [ "$g" = "$gg" ] && ok=yes; done
    [ "$ok" = yes ] || { echo "$p group $g != $grp"; return 1; }
  fi
  return 0
}

# Value of one keyword from `sshd -T` (lower-case keyword, whole rest of line).
sshd_val() { sshd -T 2>/dev/null | awk -v k="$1" 'tolower($1)==k {sub(/^[^ ]+ /,""); print; exit}'; }

# shellcheck shell=bash
# Group 1 checks (CIS Debian 13 v1.1.0 numbering). Sourced after lib.sh.
# Every chk_* prints exactly one PASS/FAIL line via pass/fail. Read-only.

# ---------------------------------------------------------------- g1 helpers

# Run a command with a time limit when coreutils timeout is available.
g1_to() {
  local s="$1"; shift
  if command -v timeout >/dev/null 2>&1; then timeout "$s" "$@"; else "$@"; fi
}

# Package state from dpkg. Returns 0 = installed (any state other than
# not-installed / config-files), 1 = not installed, 2 = dpkg-query missing.
g1_pkg_installed() {
  local s
  command -v dpkg-query >/dev/null 2>&1 || return 2
  s=$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)
  case "$s" in
    ""|not-installed|config-files) return 1 ;;
    *) return 0 ;;
  esac
}

# Value a ufw IPT_SYSCTL file assigns to a key (empty if ufw does not set it).
g1_ufw_sysctl() {
  local f keyre
  [ -f /etc/default/ufw ] || return 0
  f=$(awk -F= '/^[[:space:]]*IPT_SYSCTL=/ {v=$2} END {print v}' /etc/default/ufw 2>/dev/null | tr -d "\"'")
  { [ -n "$f" ] && [ -f "$f" ]; } || return 0
  keyre=$(sed 's/[.]/[.\/]/g' <<<"$1")
  sed -nE "s/^[[:space:]]*${keyre}[[:space:]]*=[[:space:]]*([^#[:space:]]+).*/\1/p" "$f" 2>/dev/null | tail -n1
}

# Like sysctl_is, but a value set through ufw's sysctl file takes priority
# over the systemd-sysctl files (that is the order the benchmark evaluates).
g1_sysctl_is() {
  local key="$1"; shift
  local u run v okr=no oku=no
  u=$(g1_ufw_sysctl "$key")
  if [ -z "$u" ]; then sysctl_is "$key" "$@"; return; fi
  run=$(sysctl -n "$key" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/ $//')
  for v in "$@"; do
    [ "$run" = "$v" ] && okr=yes
    [ "$u" = "$v" ] && oku=yes
  done
  if [ "$okr" = yes ] && [ "$oku" = yes ]; then
    pass "$key=$run (ufw sysctl file)"
  else
    fail "$key running='${run:-unset}' ufw='$u' (want $*)"
  fi
}

# Effective value of an APT option from `apt-config dump` (key match is
# case-insensitive like APT itself). Prints nothing if unset.
g1_apt_val() {
  g1_to 10 apt-config dump 2>/dev/null | awk -v k="$1" '
    tolower($1) == tolower(k) {
      v = $0; sub(/^[^[:space:]]+[[:space:]]+/, "", v)
      sub(/;[[:space:]]*$/, "", v); gsub(/^"|"$/, "", v); val = v
    }
    END { print val }'
}

# Shared logic for the APT boolean options. usage: g1_apt_bool <key> <0|1>
g1_apt_bool() {
  local key="$1" want="$2" v lv
  command -v apt-config >/dev/null 2>&1 || { fail "apt-config not available"; return; }
  v=$(g1_apt_val "$key")
  [ -z "$v" ] && { fail "$key not set explicitly"; return; }
  lv=$(tr '[:upper:]' '[:lower:]' <<<"$v")
  if [ "$want" = 0 ]; then
    case "$lv" in 0|false|no|off|without|disable) pass "$key=$v"; return ;; esac
  else
    case "$lv" in 1|true|yes|on|with|enable) pass "$key=$v"; return ;; esac
  fi
  fail "$key=$v"
}

# Concatenated systemd-coredump configuration, each file preceded by a
# "# <path>" header line (systemd-analyze cat-config style).
g1_coredump_cat() {
  local out d f base main=""
  if command -v systemd-analyze >/dev/null 2>&1; then
    out=$(g1_to 10 systemd-analyze cat-config systemd/coredump.conf 2>/dev/null)
    [ -n "$out" ] && { printf '%s\n' "$out"; return; }
  fi
  # Fallback: emulate the lookup order ourselves.
  for f in /etc/systemd/coredump.conf /run/systemd/coredump.conf \
           /usr/local/lib/systemd/coredump.conf /usr/lib/systemd/coredump.conf; do
    [ -f "$f" ] && { main="$f"; break; }
  done
  [ -n "$main" ] && { echo "# $main"; cat "$main" 2>/dev/null; }
  declare -A seen=()
  local list=()
  for d in /etc/systemd/coredump.conf.d /run/systemd/coredump.conf.d \
           /usr/local/lib/systemd/coredump.conf.d /usr/lib/systemd/coredump.conf.d; do
    for f in "$d"/*.conf; do
      [ -e "$f" ] || continue
      base=${f##*/}
      [ -n "${seen[$base]:-}" ] && continue
      seen[$base]=1
      list+=("$base	$f")
    done
  done
  [ ${#list[@]} -gt 0 ] && printf '%s\n' "${list[@]}" | sort | cut -f2 | while read -r f; do
    echo "# $f"; cat "$f" 2>/dev/null
  done
}

# Last active assignment of <option> inside [Coredump] across all files.
g1_coredump_val() {
  g1_coredump_cat | awk -v k="$1" '
    /^# \// { insec = 0; next }
    /^[[:space:]]*[#;]/ { next }
    /^[[:space:]]*\[/ { s = $0; gsub(/[[:space:]]/, "", s); insec = (s == "[Coredump]"); next }
    insec {
      line = $0; sub(/^[[:space:]]+/, "", line); n = index(line, "=")
      if (n) {
        key = substr(line, 1, n - 1); sub(/[[:space:]]+$/, "", key)
        if (key == k) { v = substr(line, n + 1); gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); val = v }
      }
    }
    END { print val }'
}

# usage: g1_coredump_is <option> <wanted value>
g1_coredump_is() {
  local opt="$1" want="$2" v rc
  g1_pkg_installed systemd-coredump; rc=$?
  [ "$rc" = 1 ] && { pass "systemd-coredump not installed"; return; }
  v=$(g1_coredump_val "$opt")
  if [ "$v" = "$want" ]; then pass "$opt=$v"
  elif [ -z "$v" ]; then fail "$opt not set (built-in default applies)"
  else fail "$opt=$v"; fi
}

# Plain-http sources: one-line format (.list). Prints offending files.
g1_http_list_files() {
  local f
  for f in "$@"; do
    [ -f "$f" ] || continue
    grep -Eiq '^[[:space:]]*deb(-src)?[[:space:]]+(\[[^]]*\][[:space:]]+)?http://' "$f" 2>/dev/null && echo "$f"
  done
}

# Plain-http sources: deb822 format (.sources), any URI on a URIs: line.
g1_http_deb822_files() {
  local f
  for f in "$@"; do
    [ -f "$f" ] || continue
    grep -Eiq '^[[:space:]]*URIs:.*([[:space:]]|:)http://' "$f" 2>/dev/null && echo "$f"
  done
}

# A unit is not in use: covers enabled-runtime too, then the shared helper.
g1_unit_off() {
  local u="$1" e
  e=$(systemctl is-enabled "$u" 2>/dev/null)
  case "$e" in
    enabled-runtime) fail "$u enabled-runtime"; return ;;
  esac
  unit_not_in_use "$u"
}

# ---------------------------------------------------------------- 1.1.1.x
# Filesystem / driver modules that must not be loadable.
chk_1_1_1_1()  { mod_not_available cramfs; }
chk_1_1_1_2()  { mod_not_available freevxfs; }
chk_1_1_1_3()  { mod_not_available hfs; }
chk_1_1_1_4()  { mod_not_available hfsplus; }
chk_1_1_1_5()  { mod_not_available jffs2; }
chk_1_1_1_8()  { mod_not_available udf; }
chk_1_1_1_9()  { mod_not_available firewire-core; }
chk_1_1_1_10() { mod_not_available usb-storage; }

# ---------------------------------------------------------------- 1.2.1.x APT
# 1.2.1.10: a missing sources.list has no http entries and passes.
chk_1_2_1_10() {
  local f=/etc/apt/sources.list
  [ -e "$f" ] || { pass "$f absent"; return; }
  if [ -n "$(g1_http_list_files "$f")" ]; then
    fail "plain http repository in $f"
  else
    pass "no plain http entries in $f"
  fi
}

# 1.2.1.11: both one-line .list and deb822 .sources files.
chk_1_2_1_11() {
  local d=/etc/apt/sources.list.d bad
  bad=$( { g1_http_list_files "$d"/*.list; g1_http_deb822_files "$d"/*.sources; } | sort -u | tr '\n' ' ' | sed 's/ $//')
  if [ -n "$bad" ]; then fail "plain http repository in: $bad"; else pass "no plain http entries in $d"; fi
}

chk_1_2_1_12() { g1_apt_bool Acquire::AllowInsecureRepositories 0; }
chk_1_2_1_13() { g1_apt_bool Acquire::AllowWeakRepositories 0; }
chk_1_2_1_14() { g1_apt_bool Acquire::AllowDowngradeToInsecureRepositories 0; }
# 1.2.1.15: must be set explicitly; the compiled-in default does not count.
chk_1_2_1_15() { g1_apt_bool Acquire::Check-Date 1; }

# ---------------------------------------------------------------- 1.3.1.4
# Sysctl only exists on kernels carrying the corresponding AppArmor patch;
# if the running kernel lacks it the check fails (cannot be verified).
chk_1_3_1_4() { g1_sysctl_is kernel.apparmor_restrict_unprivileged_unconfined 1; }

# ---------------------------------------------------------------- 1.5.x
chk_1_5_1() { g1_sysctl_is fs.protected_hardlinks 1; }
chk_1_5_2() { g1_sysctl_is fs.protected_symlinks 1; }
chk_1_5_3() { g1_sysctl_is kernel.yama.ptrace_scope 1 2 3; }
chk_1_5_4() { g1_sysctl_is fs.suid_dumpable 0; }
chk_1_5_5() { g1_sysctl_is kernel.dmesg_restrict 1; }

chk_1_5_6() {
  local rc
  g1_pkg_installed prelink; rc=$?
  case "$rc" in
    1) pass "prelink not installed" ;;
    0) fail "prelink installed" ;;
    *) fail "dpkg-query not available" ;;
  esac
}

# 1.5.7: apport must not be switched on in its defaults file (only relevant
# when installed) and its service must not be running.
chk_1_5_7() {
  local why=() rc
  g1_pkg_installed apport; rc=$?
  if [ "$rc" != 1 ] && grep -Eiq '^[[:space:]]*enabled[[:space:]]*=[[:space:]]*[^0[:space:]]' /etc/default/apport 2>/dev/null; then
    why+=("apport enabled in /etc/default/apport")
  fi
  systemctl is-active apport.service 2>/dev/null | grep -q '^active' && why+=("apport.service active")
  if [ ${#why[@]} -eq 0 ]; then pass "apport not enabled/active"; else fail "${why[*]}"; fi
}

chk_1_5_8() { g1_sysctl_is kernel.kptr_restrict 1 2; }
chk_1_5_9() { g1_sysctl_is kernel.randomize_va_space 2; }

# 1.5.10: at least one "* hard core" entry (or "* - core", which sets both
# limits) and every such entry must be 0.
chk_1_5_10() {
  local files=() f vals bad
  [ -f /etc/security/limits.conf ] && files+=(/etc/security/limits.conf)
  for f in /etc/security/limits.d/*; do [ -f "$f" ] && files+=("$f"); done
  [ ${#files[@]} -eq 0 ] && { fail "no limits configuration found"; return; }
  vals=$(awk 'tolower($1) == "*" && (tolower($2) == "hard" || $2 == "-") && tolower($3) == "core" { print FILENAME ":" $4 }' "${files[@]}" 2>/dev/null)
  [ -z "$vals" ] && { fail "no hard core limit for *"; return; }
  bad=$(awk -F: '$NF !~ /^0+$/' <<<"$vals" | head -n3 | tr '\n' ' ' | sed 's/ $//')
  if [ -n "$bad" ]; then fail "core hard limit not 0: $bad"; else pass "core hard limit 0"; fi
}

chk_1_5_11() { g1_coredump_is ProcessSizeMax 0; }
chk_1_5_12() { g1_coredump_is Storage none; }

# ---------------------------------------------------------------- 1.6.x
# 1.6.4: motd files explicitly named via motd= in the PAM stacks of the
# login-type services must not contain getty escapes or the OS ID.
chk_1_6_4() {
  local id svc file line p hits=()
  id=$(awk -F= '$1 == "ID" { gsub(/["'\'']/, "", $2); print $2 }' /etc/os-release 2>/dev/null)
  for svc in sshd login su gdm-password; do
    if [ -f "/etc/pam.d/$svc" ]; then file="/etc/pam.d/$svc"
    elif [ -f "/usr/lib/pam.d/$svc" ]; then file="/usr/lib/pam.d/$svc"
    else continue; fi
    while IFS= read -r line; do
      while IFS= read -r p; do
        [ -n "$p" ] && [ -r "$p" ] || continue
        if grep -Eiq '\\[vrms]' "$p" 2>/dev/null \
           || { [ -n "$id" ] && grep -Fiqw -- "$id" "$p" 2>/dev/null; }; then
          hits+=("$p ($svc)")
        fi
      done < <(grep -oE "(^|[[:space:]])motd=(\"[^\"]+\"|'[^']+'|[^[:space:]]+)" <<<"$line" \
                 | sed -E "s/^[[:space:]]*motd=//; s/^[\"']//; s/[\"']\$//" | tr ':' '\n')
    done < <(grep -Ei '^[[:space:]]*session[[:space:]]+(required|optional)[[:space:]]+pam_motd\.so([[:space:]].*)?[[:space:]]motd=' "$file" 2>/dev/null)
  done
  if [ ${#hits[@]} -eq 0 ]; then
    pass "no OS information in PAM motd files"
  else
    fail "OS information in: $(printf '%s ' "${hits[@]}" | sed 's/ $//')"
  fi
}

# 1.6.9: every motd= path in /etc/pam.d must be <= 0644 and root:root.
# Paths that do not exist are skipped.
chk_1_6_9() {
  local p r bad=() n=0
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    n=$((n + 1))
    r=$(perm_ok "$p" 644 root root ok) || bad+=("$r")
  done < <(grep -hoE 'motd=[^[:space:]]+' /etc/pam.d/* 2>/dev/null \
             | sed -E "s/^motd=//; s/^[\"']//; s/[\"']\$//" | tr ':' '\n' | sort -u)
  if [ ${#bad[@]} -gt 0 ]; then fail "${bad[*]}"
  elif [ "$n" -eq 0 ]; then pass "no motd= paths in /etc/pam.d"
  else pass "$n motd file(s) ok"; fi
}

chk_1_6_11() { g1_unit_off update-notifier-motd.service; }
chk_1_6_12() { g1_unit_off update-notifier-motd.timer; }

# ---------------------------------------------------------------- 2.x services, cron, at

# 2.1.16: no telnet server package; if one is needed, its inetd unit stays off.
chk_2_1_16() {
  if dpkg-query -W -f='${Package} ${Status}\n' telnetd telnetd-ssl 2>/dev/null | grep -q ' installed$'; then
    if [ "$(unit_not_in_use inetutils-inetd.service)" = "PASS: inetutils-inetd.service" ]; then
      pass "telnetd installed as a dependency, inetd unit off"
    else
      fail "telnet server installed and inetutils-inetd in use"
    fi
  else
    pass "no telnet server package"
  fi
}

# 2.1.22: the MTA listens on loopback only (SMTP ports and its own bind setting).
chk_2_1_22() {
  local port bad=() ifs="" sock
  sock=$(ss -Hlntu 2>/dev/null | awk '{print $5}')
  for port in 25 465 587; do
    if grep -E ":${port}$" <<<"$sock" | grep -Evq "^(127\.[0-9.]+|\[?::1\]?|\[::ffff:127\.[0-9.]+\]):${port}$"; then
      bad+=("port $port on a non-loopback address")
    fi
  done
  if command -v postconf >/dev/null 2>&1; then
    ifs=$(postconf -h inet_interfaces 2>/dev/null)
  elif command -v exim >/dev/null 2>&1; then
    ifs=$(exim -bP local_interfaces 2>/dev/null)
  fi
  if [ -n "$ifs" ]; then
    if grep -qiw all <<<"$ifs"; then
      bad+=("MTA bound to all interfaces")
    elif ! grep -Eqi '(^|[ ,=])(loopback-only|localhost|127\.0\.0\.1|::1|\[::1\])([ ,]|$)' <<<"$ifs"; then
      bad+=("MTA bound to '$ifs'")
    fi
  fi
  if [ ${#bad[@]} -eq 0 ]; then pass "MTA local only${ifs:+ ($ifs)}"; else fail "${bad[*]}"; fi
}

# True if a package is installed.
g2_installed() { dpkg-query -W -f='${Status}\n' "$1" 2>/dev/null | grep -q ' installed$'; }

# 2.4.1.7: /etc/cron.yearly root:root, no group/other access (absent is fine).
chk_2_4_1_7() {
  local why
  if ! g2_installed cron && ! g2_installed cronie && ! g2_installed systemd-cron; then
    pass "cron not installed"; return
  fi
  why=$(perm_ok /etc/cron.yearly 700 root root ok) && pass "/etc/cron.yearly ok" || fail "$why"
}

# 2.4.1.9: cron.allow exists 0640 root:root|crontab; cron.deny absent or the same.
chk_2_4_1_9() {
  local why=""
  if ! g2_installed cron && ! g2_installed cronie && ! g2_installed systemd-cron; then
    pass "cron not installed"; return
  fi
  why=$(perm_ok /etc/cron.allow 640 root 'root|crontab') || { fail "$why"; return; }
  why=$(perm_ok /etc/cron.deny 640 root 'root|crontab' ok) || { fail "$why"; return; }
  pass "cron.allow present and restricted"
}

# 2.4.2.1: at.allow exists 0640 root:daemon|root; at.deny absent or the same.
chk_2_4_2_1() {
  local why=""
  if ! g2_installed at; then pass "at not installed"; return; fi
  why=$(perm_ok /etc/at.allow 640 root 'daemon|root') || { fail "$why"; return; }
  why=$(perm_ok /etc/at.deny 640 root 'daemon|root' ok) || { fail "$why"; return; }
  pass "at.allow present and restricted"
}

# ---------------------------------------------------------------- 3.x network

# 3.1.2: no wireless NIC, or its driver module is disabled, unloaded and blacklisted.
chk_3_1_2() {
  local d mods="" m bad=() cfg
  for d in /sys/class/net/*/wireless; do
    [ -d "$d" ] || continue
    m=$(basename "$(readlink -f "${d%/wireless}/device/driver/module" 2>/dev/null)" 2>/dev/null)
    [ -n "$m" ] && mods="$mods $m"
  done
  if [ -z "$mods" ]; then pass "no wireless interfaces"; return; fi
  cfg=$(modprobe --showconfig 2>/dev/null)
  for m in $(tr ' ' '\n' <<<"$mods" | sort -u); do
    modprobe -n -v "$m" 2>/dev/null | grep -Eq '^[[:space:]]*install (/usr)?/bin/(true|false)' || bad+=("$m loadable")
    lsmod 2>/dev/null | awk '{print $1}' | grep -qx "$m" && bad+=("$m loaded")
    grep -Eq "^[[:space:]]*blacklist[[:space:]]+$m([[:space:]]|$)" <<<"$cfg" || bad+=("$m not blacklisted")
  done
  if [ ${#bad[@]} -eq 0 ]; then pass "wireless drivers disabled"; else fail "${bad[*]}"; fi
}

# 3.2.x: uncommon network protocol modules cannot be loaded.
chk_3_2_1() { mod_not_available atm; }
chk_3_2_2() { mod_not_available can; }
chk_3_2_3() { mod_not_available dccp; }
chk_3_2_4() { mod_not_available rds; }
chk_3_2_5() { mod_not_available sctp; }
chk_3_2_6() { mod_not_available tipc; }

# 3.3.1.x: IPv4 kernel network parameters (running and persisted).
chk_3_3_1_4()  { sysctl_is net.ipv4.conf.all.send_redirects 0; }
chk_3_3_1_5()  { sysctl_is net.ipv4.conf.default.send_redirects 0; }
chk_3_3_1_6()  { sysctl_is net.ipv4.icmp_ignore_bogus_error_responses 1; }
chk_3_3_1_7()  { sysctl_is net.ipv4.icmp_echo_ignore_broadcasts 1; }
chk_3_3_1_8()  { sysctl_is net.ipv4.conf.all.accept_redirects 0; }
chk_3_3_1_9()  { sysctl_is net.ipv4.conf.default.accept_redirects 0; }
chk_3_3_1_10() { sysctl_is net.ipv4.conf.all.secure_redirects 0; }
chk_3_3_1_11() { sysctl_is net.ipv4.conf.default.secure_redirects 0; }
chk_3_3_1_12() { sysctl_is net.ipv4.conf.all.rp_filter 1; }
chk_3_3_1_13() { sysctl_is net.ipv4.conf.default.rp_filter 1; }
chk_3_3_1_14() { sysctl_is net.ipv4.conf.all.accept_source_route 0; }
chk_3_3_1_15() { sysctl_is net.ipv4.conf.default.accept_source_route 0; }
chk_3_3_1_16() { sysctl_is net.ipv4.conf.all.log_martians 1; }
chk_3_3_1_17() { sysctl_is net.ipv4.conf.default.log_martians 1; }
chk_3_3_1_18() { sysctl_is net.ipv4.tcp_syncookies 1; }
chk_3_3_1_19() { sysctl_is net.ipv4.conf.all.route_localnet 0; }

# 3.3.2.x: IPv6 kernel network parameters; met if IPv6 is disabled.
g2_ipv6_is() { if ipv6_disabled; then pass "IPv6 disabled"; else sysctl_is "$@"; fi; }
chk_3_3_2_3() { g2_ipv6_is net.ipv6.conf.all.accept_redirects 0; }
chk_3_3_2_4() { g2_ipv6_is net.ipv6.conf.default.accept_redirects 0; }
chk_3_3_2_5() { g2_ipv6_is net.ipv6.conf.all.accept_source_route 0; }
chk_3_3_2_6() { g2_ipv6_is net.ipv6.conf.default.accept_source_route 0; }
chk_3_3_2_7() { g2_ipv6_is net.ipv6.conf.all.accept_ra 0; }
chk_3_3_2_8() { g2_ipv6_is net.ipv6.conf.default.accept_ra 0; }

# ---------------------------------------------------------------- 4.x firewall

# 4.1.5: ufw's default policy for routed traffic is deny. ufw is the firewall here,
# so this is expected to fail.
chk_4_1_5() {
  if ! command -v ufw >/dev/null 2>&1; then fail "ufw not installed"; return; fi
  if ufw status verbose 2>/dev/null | awk '/^Default:/' | grep -Eq '(deny|reject) \(routed\)'; then
    pass "ufw routed default deny"
  elif grep -Eq '^DEFAULT_FORWARD_POLICY="?(DROP|REJECT)"?' /etc/default/ufw 2>/dev/null \
       && [ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" = 0 ]; then
    pass "forwarding off, ufw forward policy drop"
  else
    fail "ufw routed default is not deny"
  fi
}

# shellcheck shell=bash
# Group 3 checks.
# Sourced after lib.sh; every chk_* ends with exactly one pass/fail call.
# All checks are read-only. Filesystem walks are time-boxed (G3_BUDGET s),
# below the agent's sca.commands_timeout (120 s, set by isms_sca.yml).

G3_BUDGET=${G3_BUDGET:-100}

# The agent's environment may lack the sbin directories (auditctl, runuser,
# logrotate, rsyslogd live there).
case ":$PATH:" in *:/usr/sbin:*) ;; *) PATH="$PATH:/usr/sbin:/sbin" ;; esac

# ------------------------------------------------------------ g3 helpers

# Print up to 5 items comma-separated, then "+N more".
g3_list() {
  local n=$# i out=""
  for ((i = 1; i <= n && i <= 5; i++)); do out+="${out:+, }${!i}"; done
  (( n > 5 )) && out+=" +$((n - 5)) more"
  printf '%s' "$out"
}

# Valid login shells: absolute entries of /etc/shells whose basename is not
# "nologin". Loaded into the global associative array G3_SHELLS.
g3_load_shells() {
  declare -gA G3_SHELLS=()
  local s
  [ -r /etc/shells ] || return 0
  while IFS= read -r s; do
    s="${s%"${s##*[![:space:]]}"}"
    [[ $s == /* ]] || continue
    [ "${s##*/}" = nologin ] && continue
    G3_SHELLS[$s]=1
  done < /etc/shells
}

# True if $1 is a valid login shell (requires g3_load_shells).
g3_shell_valid() { [ -n "$1" ] && [ -n "${G3_SHELLS[$1]:-}" ]; }

g3_uid_min() {
  local v
  v=$(awk '/^[[:space:]]*UID_MIN[[:space:]]/{print $2}' /etc/login.defs 2>/dev/null | tail -n1)
  [[ $v =~ ^[0-9]+$ ]] && echo "$v" || echo 1000
}

# Lines "user<TAB>home" for every local interactive user (valid shell).
g3_interactive_users() {
  local u home sh
  g3_load_shells
  while IFS=: read -r u _ _ _ _ home sh; do
    [ -n "$u" ] && g3_shell_valid "$sh" && printf '%s\t%s\n' "$u" "$home"
  done < /etc/passwd
}

# True if the path lives on a network/remote filesystem.
g3_on_netfs() {
  local t
  t=$(findmnt -no FSTYPE --target "$1" 2>/dev/null)
  case "$t" in
    nfs|nfs4|cifs|smbfs|smb3|fuse.sshfs|afs|ncpfs|glusterfs|ceph|9p|virtiofs) return 0 ;;
  esac
  return 1
}

# Guest data / virtual areas that must never be walked. Fills G3_GUEST with
# -path compatible patterns: container storage.
g3_guest_paths() {
  G3_GUEST=(/var/lib/docker /var/lib/containerd)
  local t src
  while read -r t src; do
    case "$src" in
      */subvol-*|*/basevol-*) t=$(printf '%b' "$t"); [ "$t" != / ] && G3_GUEST+=("$t") ;;
    esac
  done < <(findmnt -rn -k -o TARGET,SOURCE 2>/dev/null)
}

# True if $1 is a guest path or below one.
g3_is_guest() {
  local t=$1 p
  for p in "${G3_GUEST[@]}"; do
    # shellcheck disable=SC2053
    [[ $t == $p || $t == $p/* ]] && return 0
  done
  return 1
}

# Build G3_PR: "-path a -o -path b ..." from the arguments (for -prune).
g3_prune_expr() {
  G3_PR=()
  local p
  for p in "$@"; do
    [ ${#G3_PR[@]} -gt 0 ] && G3_PR+=(-o)
    G3_PR+=(-path "$p")
  done
  [ ${#G3_PR[@]} -gt 0 ] || G3_PR=(-false)
}

# Run find with whatever is left of the deadline (in $SECONDS units).
# usage: g3_find <deadline> <find args...>; returns 124 if out of time.
g3_find() {
  local dl=$1 left
  shift
  left=$(( dl - SECONDS ))
  (( left < 1 )) && return 124
  timeout -k 2 "$left" find "$@" 2>/dev/null
}

g3_is_timeout() { [ "$1" -eq 124 ] || [ "$1" -eq 137 ]; }

# sshd -T, with a connection spec when Match blocks exist.
g3_sshd_T() {
  local cmd args=(-T)
  cmd=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
  [ -x "$cmd" ] || return 1
  grep -qiE '^[[:space:]]*Match[[:space:]]+(User|Group|Host|LocalAddress|LocalPort|Address)' \
    /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
    && args+=(-C "user=root,host=localhost,addr=127.0.0.1")
  timeout 10 "$cmd" "${args[@]}" 2>/dev/null
}

g3_have_sshd() { command -v sshd >/dev/null 2>&1 || [ -x /usr/sbin/sshd ]; }

# Host key permission check shared by 5.1.3 / 5.1.4.
# usage: g3_hostkeys <suffix> <maxmode>
g3_hostkeys() {
  local suf=$1 max=$2 out f r n=0 bad=()
  g3_have_sshd || { pass "openssh-server not installed"; return; }
  out=$(g3_sshd_T)
  [ -n "$out" ] || { fail "sshd -T produced no output"; return; }
  while read -r f; do
    f="$f$suf"
    [ -e "$f" ] || continue
    n=$((n + 1))
    r=$(perm_ok "$f" "$max" root root) || bad+=("$r")
  done < <(awk '$1=="hostkey"{print $2}' <<<"$out")
  if [ ${#bad[@]} -gt 0 ]; then fail "$(g3_list "${bad[@]}")"
  elif [ "$n" -eq 0 ] && [ -z "$suf" ]; then fail "no host key files found"
  else pass "$n host key file(s) ok"; fi
}

# umask value at least as restrictive as 027 (octal or symbolic form).
g3_umask_ok() {
  local v=$1 c who op perms
  if [[ $v =~ ^[0-7]{1,4}$ ]]; then
    (( (8#$v & 8#027) == 8#027 )); return
  fi
  local cl=()
  IFS=, read -ra cl <<<"$v"
  for c in "${cl[@]}"; do
    [[ $c =~ ^([ugoa]*)([=+-])([rwx]*)$ ]] || return 1
    who=${BASH_REMATCH[1]:-a}; op=${BASH_REMATCH[2]}; perms=${BASH_REMATCH[3]}
    [ "$op" = - ] && continue
    [[ $who == *[ao]* && -n $perms ]] && return 1
    [[ $who == *[ag]* && $perms == *w* ]] && return 1
  done
  return 0
}

# Print the umask arguments set on "umask ..." lines (not commented) of a file.
g3_umask_values() {
  awk 'tolower($1)=="umask" { for (i = 2; i <= NF; i++) { if ($i ~ /^#/) break
         if ($i !~ /^-/) { v = $i; sub(/;.*$/, "", v); print v; break } } }' "$1" 2>/dev/null
}

# Loaded audit rules (empty if auditctl is missing or fails).
g3_audit_loaded() { timeout 10 auditctl -l 2>/dev/null; }
g3_audit_disk() { cat /etc/audit/rules.d/*.rules 2>/dev/null; }

# True if the rule text watches <path> for write+attribute change, either as
# "-w <path> -p ..wa.." or "-a always,exit ... -F path=<path> -F perm=..wa..".
g3_audit_watches() {
  awk -v p="$2" '
    /^[[:space:]]*#/ { next }
    { path = ""; perm = ""; ok = 0
      for (i = 1; i <= NF; i++) {
        if ($i == "-w") { ok = 1; path = $(i + 1) }
        else if ($i == "-p") perm = $(i + 1)
        else if ($i == "-a" && ($(i + 1) == "always,exit" || $(i + 1) == "exit,always")) ok = 1
        else if ($i == "-F" && $(i + 1) ~ /^path=/) path = substr($(i + 1), 6)
        else if ($i == "-F" && $(i + 1) ~ /^perm=/) perm = substr($(i + 1), 6)
      }
      if (ok && path == p && perm ~ /w/ && perm ~ /a/) found = 1 }
    END { exit !found }' <<<"$1"
}

# All paths referenced by watch/path rules in the rule text, one per line.
g3_audit_paths() {
  awk '/^[[:space:]]*#/ { next }
    { for (i = 1; i <= NF; i++) {
        if ($i == "-w") print $(i + 1)
        else if ($i == "-F" && $(i + 1) ~ /^path=/) print substr($(i + 1), 6) } }' <<<"$1"
}

# rsyslog configuration as logical lines (comments stripped, multi-line
# action()/module() blocks joined).
g3_rsyslog_lines() {
  local f files=()
  for f in /etc/rsyslog.conf /etc/rsyslog.d/*.conf; do [ -f "$f" ] && files+=("$f"); done
  [ ${#files[@]} -gt 0 ] || return 0
  awk '{ sub(/[[:space:]]*#.*$/, "") }
       { buf = (buf == "" ? $0 : buf " " $0)
         o = gsub(/\(/, "(", buf); c = gsub(/\)/, ")", buf)
         if (o > c) next
         if (buf ~ /[^[:space:]]/) print buf
         buf = "" }
       END { if (buf ~ /[^[:space:]]/) print buf }' "${files[@]}" 2>/dev/null
}

g3_rsyslog_installed() {
  command -v rsyslogd >/dev/null 2>&1 || [ -x /usr/sbin/rsyslogd ] || [ -f /etc/rsyslog.conf ]
}

# "selector<TAB>file" for every local file target in the rsyslog config.
# Selector is "-" for RainerScript actions without a classic selector.
g3_rsyslog_targets() {
  g3_rsyslog_lines | awk '
    { sel = "-"
      if ($1 ~ /^[A-Za-z0-9*,;.=!]+$/ && $1 ~ /\./) sel = $1
      if (sel != "-" && $2 ~ /^-?\//) { f = $2; sub(/^-/, "", f); print sel "\t" f; next }
      line = $0
      while (match(line, /action\([^)]*\)/)) {
        a = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
        if (tolower(a) ~ /type="?omfile"?/ && match(a, /[[:space:](]file="[^"]+"/)) {
          f = substr(a, RSTART, RLENGTH); sub(/^.*file="/, "", f); sub(/"$/, "", f)
          print sel "\t" f
        }
      } }'
}

# Effective journald [Journal] value (last assignment wins).
g3_journald_get() {
  local cfg=$1 key=$2
  awk -v k="$key" '
    /^[[:space:]]*[#;]/ { next }
    /^[[:space:]]*\[/ { sec = $0; gsub(/[[:space:]]/, "", sec); next }
    sec == "[Journal]" && index($0, "=") {
      n = substr($0, 1, index($0, "=") - 1); v = substr($0, index($0, "=") + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", n); gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      if (n == k) { val = v; set = 1 } }
    END { if (set) print val }' <<<"$cfg"
}

g3_journald_conf() {
  local out=""
  if command -v systemd-analyze >/dev/null 2>&1; then
    out=$(timeout 10 systemd-analyze cat-config systemd/journald.conf 2>/dev/null)
  fi
  [ -n "$out" ] || out=$(cat /usr/lib/systemd/journald.conf /etc/systemd/journald.conf \
                           /usr/lib/systemd/journald.conf.d/*.conf /etc/systemd/journald.conf.d/*.conf 2>/dev/null)
  printf '%s\n' "$out"
}

# AIDE group definitions from the config tree (name = expression).
g3_aide_load_groups() {
  declare -gA G3_AIDE_GRP=()
  local f line
  for f in /etc/aide/aide.conf /etc/aide/aide.conf.d/*; do
    [ -f "$f" ] || continue
    while IFS= read -r line; do
      [[ $line =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^[:space:]#]+) ]] \
        && G3_AIDE_GRP[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
    done < "$f"
  done
  # built-in group: every compiled-in hash (sha512 is always compiled in)
  [ -n "${G3_AIDE_GRP[H]:-}" ] || G3_AIDE_GRP[H]=sha256+sha512
}

# Expand an AIDE attribute expression (a+b-c, groups resolved) to attributes.
g3_aide_expand() {
  local e=$1 d=${2:-0} tok sign name a sub
  declare -A acc=()
  e="+${e#+}"; e=${e//+/ +}; e=${e//-/ -}
  set -f
  for tok in $e; do
    sign=${tok:0:1}; name=${tok:1}
    [ -n "$name" ] || continue
    if [ -n "${G3_AIDE_GRP[$name]:-}" ] && (( d < 8 )); then
      sub=$(g3_aide_expand "${G3_AIDE_GRP[$name]}" $((d + 1)))
    else
      sub=$name
    fi
    for a in $sub; do
      if [ "$sign" = + ]; then acc[$a]=1; else unset "acc[$a]"; fi
    done
  done
  set +f
  [ ${#acc[@]} -gt 0 ] && printf '%s\n' "${!acc[@]}"
}

# ---------------------------------------------------------------- 5.1.x

# 5.1.3 private host keys: 0600 or stricter, root:root.
chk_5_1_3() { g3_hostkeys "" 0600; }

# 5.1.4 public host keys: 0644 or stricter, root:root.
chk_5_1_4() { g3_hostkeys ".pub" 0644; }

# 5.1.14 post-quantum hybrid KEX offered by sshd.
chk_5_1_14() {
  local cmd ver maj min kex miss=() a
  g3_have_sshd || { pass "openssh-server not installed"; return; }
  cmd=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
  ver=$(timeout 5 "$cmd" -V 2>&1 | grep -oiE 'openssh_[0-9]+\.[0-9]+' | head -n1 | cut -d_ -f2)
  [ -n "$ver" ] || ver=$(ssh -V 2>&1 | grep -oiE 'openssh_[0-9]+\.[0-9]+' | head -n1 | cut -d_ -f2)
  kex=$(g3_sshd_T | awk '$1=="kexalgorithms"{print $2; exit}')
  [ -n "$kex" ] || { fail "kexalgorithms not readable from sshd -T"; return; }
  [ -n "$ver" ] || { fail "OpenSSH version unknown"; return; }
  maj=${ver%%.*}; min=${ver#*.}
  local want=(sntrup761x25519-sha512)
  if (( maj > 9 || (maj == 9 && min >= 9) )); then want+=(mlkem768x25519-sha256); fi
  for a in "${want[@]}"; do
    [[ ",$kex," == *",$a,"* || ",$kex," == *",$a@openssh.com,"* ]] || miss+=("$a")
  done
  if [ ${#miss[@]} -eq 0 ]; then pass "OpenSSH $ver offers ${want[*]}"
  else fail "OpenSSH $ver kexalgorithms lack ${miss[*]}"; fi
}

# ---------------------------------------------------------------- 5.4.x

# 5.4.1.6 no password-change date in the future (shadow field 3, in days).
chk_5_4_1_6() {
  local u pw last today bad=()
  [ -r /etc/shadow ] || { fail "/etc/shadow not readable"; return; }
  today=$(( $(date +%s) / 86400 ))
  while IFS=: read -r u pw last _; do
    [[ $pw =~ ^\$.+\$ ]] || continue
    [[ $last =~ ^[0-9]+$ ]] || continue
    (( last > today )) && bad+=("$u")
  done < /etc/shadow
  if [ ${#bad[@]} -eq 0 ]; then pass "no future password change dates"
  else fail "future change date: $(g3_list "${bad[@]}")"; fi
}

# 5.4.2.5 root's login PATH: no empty/./relative entries, only root-owned
# directories without group/other write.
chk_5_4_2_5() {
  local p el st mode own bad=() a
  # A login shell without PAM: runuser/su would open a root session (auth log
  # line, audit event) on every scan. /etc/profile sets root's PATH on Debian.
  p=$(cd / && timeout 10 env -i HOME=/root USER=root LOGNAME=root SHELL=/bin/bash TERM=dumb \
        /bin/bash -l -c 'printf "%s\n" "$PATH"' </dev/null 2>/dev/null | tail -n1)
  [ -n "$p" ] || { fail "cannot determine root login PATH"; return; }
  [[ $p == *::* ]] && bad+=("empty entry (::)")
  [[ $p == :* ]] && bad+=("leading ':'")
  [[ $p =~ :[[:space:]]*$ ]] && bad+=("trailing ':'")
  [[ $p =~ (^[[:space:]]*|:)\.(:|[[:space:]]*$) ]] && bad+=("contains '.'")
  IFS=: read -ra a <<<"$p"
  for el in "${a[@]}"; do
    [ "$el" = . ] && continue
    if [ -z "$el" ]; then continue
    elif [[ $el != /* ]]; then bad+=("$el relative"); continue
    elif [ ! -d "$el" ]; then bad+=("$el not a directory"); continue
    fi
    st=$(stat -Lc '%a %U' "$el" 2>/dev/null) || { bad+=("$el stat failed"); continue; }
    read -r mode own <<<"$st"
    [ "$own" != root ] && bad+=("$el owner $own")
    (( (8#$mode) & 8#022 )) && bad+=("$el mode $mode")
  done
  if [ ${#bad[@]} -eq 0 ]; then pass "root PATH ok"
  else fail "root PATH: $(g3_list "${bad[@]}")"; fi
}

# 5.4.2.6 umask in root's .profile/.bashrc must not be weaker than 027.
chk_5_4_2_6() {
  local f v bad=()
  for f in /root/.profile /root/.bashrc; do
    [ -f "$f" ] || continue
    while IFS= read -r v; do
      [ -n "$v" ] || continue
      g3_umask_ok "$v" || bad+=("$f umask $v")
    done < <(g3_umask_values "$f")
  done
  if [ ${#bad[@]} -eq 0 ]; then pass "no weak umask for root"
  else fail "$(g3_list "${bad[@]}")"; fi
}

# 5.4.2.7 system accounts (uid < UID_MIN or 65534) have no login shell,
# except root/halt/sync/shutdown/nfsnobody.
chk_5_4_2_7() {
  local u uid sh min bad=()
  [ -r /etc/passwd ] || { fail "/etc/passwd not readable"; return; }
  min=$(g3_uid_min)
  g3_load_shells
  while IFS=: read -r u _ uid _ _ _ sh; do
    case "$u" in root|halt|sync|shutdown|nfsnobody) continue ;; esac
    [[ $uid =~ ^[0-9]+$ ]] || continue
    if (( uid < min || uid == 65534 )) && g3_shell_valid "$sh"; then bad+=("$u($sh)"); fi
  done < /etc/passwd
  if [ ${#bad[@]} -eq 0 ]; then pass "no system account with login shell"
  else fail "login shell on: $(g3_list "${bad[@]}")"; fi
}

# 5.4.2.8 non-root accounts without a valid shell are locked.
chk_5_4_2_8() {
  local u sh st bad=()
  declare -A sp=()
  [ -r /etc/passwd ] || { fail "/etc/passwd not readable"; return; }
  g3_load_shells
  if ! command -v passwd >/dev/null 2>&1; then
    while IFS=: read -r u st _; do [ -n "$u" ] && sp[$u]=$st; done 2>/dev/null < /etc/shadow
  fi
  while IFS=: read -r u _ _ _ _ _ sh; do
    [ -z "$u" ] || [ "$u" = root ] && continue
    g3_shell_valid "$sh" && continue
    if command -v passwd >/dev/null 2>&1; then
      st=$(passwd -S "$u" 2>/dev/null | awk '{print $2}')
      [ -n "$st" ] || continue
      [[ $st == L* ]] || bad+=("$u")
    else
      [ -n "${sp[$u]+x}" ] || continue
      [[ ${sp[$u]} == [\!*]* ]] || bad+=("$u")
    fi
  done < /etc/passwd
  if [ ${#bad[@]} -eq 0 ]; then pass "all no-shell accounts locked"
  else fail "not locked: $(g3_list "${bad[@]}")"; fi
}

# 5.4.3.2 TMOUT: every system-wide shell file that uses TMOUT sets it to
# 1..900, readonly and exported; at least one such file must exist.
chk_5_4_3_2() {
  local f v files=() bad=() good=()
  for f in /etc/*bashrc /etc/profile /etc/profile.d/*.sh; do
    [ -f "$f" ] || continue
    grep -qE '^[^#]*\bTMOUT\b' "$f" 2>/dev/null && files+=("$f")
  done
  [ ${#files[@]} -gt 0 ] || { fail "TMOUT not configured"; return; }
  for f in "${files[@]}"; do
    local vals
    vals=$(grep -oE '^[^#]*\bTMOUT=[0-9]+\b' "$f" | sed -E 's/.*TMOUT=([0-9]+)$/\1/')
    if [ -z "$vals" ]; then bad+=("$f no value"); else
      while read -r v; do
        if (( v < 1 || v > 900 )); then bad+=("$f TMOUT=$v"); else good+=("$f TMOUT=$v"); fi
      done <<<"$vals"
    fi
    grep -qE '^[[:space:]]*(typeset[[:space:]]+-xr[[:space:]]+TMOUT=[0-9]+|[^#]*\breadonly[[:space:]]+TMOUT\b)' "$f" \
      || bad+=("$f not readonly")
    grep -qE '^[[:space:]]*(typeset[[:space:]]+-xr[[:space:]]+TMOUT=[0-9]+|[^#]*\bexport\b([^#]+\b)?TMOUT\b)' "$f" \
      || bad+=("$f not exported")
  done
  if [ ${#bad[@]} -eq 0 ]; then pass "$(g3_list "${good[@]}")"
  else fail "$(g3_list "${bad[@]}")"; fi
}

# 5.4.3.3 system-wide umask 027 or stricter: no weaker umask in /etc/profile,
# /etc/profile.d/*.sh or login.defs UMASK, and at least one compliant setting.
chk_5_4_3_3() {
  local f v bad=() ok=0
  for f in /etc/profile /etc/profile.d/*.sh; do
    [ -f "$f" ] || continue
    while IFS= read -r v; do
      [ -n "$v" ] || continue
      if g3_umask_ok "$v"; then ok=1; else bad+=("$f umask $v"); fi
    done < <(g3_umask_values "$f")
  done
  if [ -f /etc/login.defs ]; then
    while read -r v; do
      [ -n "$v" ] || continue
      if g3_umask_ok "$v"; then ok=1; else bad+=("login.defs UMASK $v"); fi
    done < <(awk 'toupper($1)=="UMASK"{print $2}' /etc/login.defs)
  fi
  if [ ${#bad[@]} -gt 0 ]; then fail "$(g3_list "${bad[@]}")"
  elif [ "$ok" -eq 0 ]; then fail "no system-wide umask set"
  else pass "system-wide umask 027 or stricter"; fi
}

# ---------------------------------------------------------------- 6.1.x

# 6.1.1.1.4 (Manual) journal files: tmpfiles.d modes for *.journal entries and
# the actual journal files must be 0640 or stricter.
chk_6_1_1_1_4() {
  local cfg typ path perm f bad=() n=0
  cfg=/usr/lib/tmpfiles.d/systemd.conf
  [ -f /etc/tmpfiles.d/systemd.conf ] && cfg=/etc/tmpfiles.d/systemd.conf
  if [ -f "$cfg" ]; then
    while read -r typ path perm _; do
      [[ $typ == \#* || -z $typ ]] && continue
      [[ $path == */journal/* && ( $path == *.journal || $typ == [fF]* ) ]] || continue
      [[ $perm =~ ^[0-7]{3,4}$ ]] || continue
      (( (8#$perm) & 8#137 )) && bad+=("$cfg: $path $perm")
    done < "$cfg"
  fi
  while IFS= read -r -d '' f; do
    n=$((n + 1))
    perm=$(stat -c '%a' "$f" 2>/dev/null) || continue
    (( (8#$perm) & 8#137 )) && bad+=("$f $perm")
  done < <(timeout 15 find /var/log/journal /run/log/journal -xdev -type f \
             \( -name '*.journal' -o -name '*.journal~' \) -print0 2>/dev/null)
  if [ ${#bad[@]} -eq 0 ]; then pass "$n journal file(s) 0640 or stricter"
  else fail "$(g3_list "${bad[@]}")"; fi
}

# 6.1.1.1.5 (Manual) journald rotation limits explicitly set: a persistent
# size limit, a volatile size limit and a non-zero MaxFileSec.
chk_6_1_1_1_5() {
  local cfg k v miss=() got=()
  cfg=$(g3_journald_conf)
  local sys rt
  for k in SystemMaxUse SystemKeepFree; do
    v=$(g3_journald_get "$cfg" "$k"); [ -n "$v" ] && { sys=1; got+=("$k=$v"); }
  done
  for k in RuntimeMaxUse RuntimeKeepFree; do
    v=$(g3_journald_get "$cfg" "$k"); [ -n "$v" ] && { rt=1; got+=("$k=$v"); }
  done
  v=$(g3_journald_get "$cfg" MaxFileSec)
  if [ -z "$v" ] || [[ $v =~ ^0+[a-z]*$ ]]; then miss+=("MaxFileSec"); else got+=("MaxFileSec=$v"); fi
  [ -n "${sys:-}" ] || miss+=("SystemMaxUse/SystemKeepFree")
  [ -n "${rt:-}" ] || miss+=("RuntimeMaxUse/RuntimeKeepFree")
  if [ ${#miss[@]} -eq 0 ]; then pass "${got[*]}"
  else fail "not set: ${miss[*]}"; fi
}

# 6.1.2.4 (Manual) rsyslog writes local logs: service active, an auth/authpriv
# rule and a catch-all rule to files that exist and were written in 7 days.
chk_6_1_2_4() {
  local sel f part fac pri auth="" all="" bad=()
  g3_rsyslog_installed || { fail "rsyslog not installed"; return; }
  systemctl is-active rsyslog >/dev/null 2>&1 || bad+=("rsyslog not active")
  while IFS=$'\t' read -r sel f; do
    [ "$sel" = - ] && continue
    local parts=()
    IFS=';' read -ra parts <<<"$sel"
    for part in "${parts[@]}"; do
      fac=${part%%.*}; pri=${part#*.}
      [ "$pri" = none ] && continue
      [[ ",$fac," == *,auth,* || ",$fac," == *,authpriv,* ]] && [ -z "$auth" ] && auth=$f
      [ "$fac" = '*' ] && [ -z "$all" ] && all=$f
    done
  done < <(g3_rsyslog_targets)
  for f in auth all; do
    if [ -z "${!f}" ]; then bad+=("no $f rule to a file")
    elif [ ! -f "${!f}" ]; then bad+=("${!f} missing")
    elif [ -z "$(find "${!f}" -maxdepth 0 -mtime -7 2>/dev/null)" ]; then bad+=("${!f} stale")
    fi
  done
  if [ ${#bad[@]} -eq 0 ]; then pass "auth -> $auth, catch-all -> $all"
  else fail "$(g3_list "${bad[@]}")"; fi
}

# 6.1.2.5 (Manual) rsyslog forwards everything to a remote host
# (*.* @/@@host or an action() with target=).
chk_6_1_2_5() {
  local lines
  g3_rsyslog_installed || { fail "rsyslog not installed"; return; }
  lines=$(g3_rsyslog_lines)
  if grep -qE '^[[:space:]]*\*\.\*[[:space:]]+@{1,2}[^[:space:]]+' <<<"$lines"; then
    pass "*.* forwarded to remote host"
  elif grep -qiE 'action\([^)]*\btarget="?[^")[:space:]]+' <<<"$lines"; then
    pass "action() with remote target configured"
  else
    fail "no remote log forwarding in rsyslog"
  fi
}

# 6.1.2.6 rsyslog does not accept remote messages (imtcp/imudp).
chk_6_1_2_6() {
  local f hits=() files=()
  for f in /etc/rsyslog.conf /etc/rsyslog.d/*.conf; do [ -f "$f" ] && files+=("$f"); done
  [ ${#files[@]} -gt 0 ] || { pass "no rsyslog configuration"; return; }
  mapfile -t hits < <(grep -liE \
    -e '^[[:space:]]*module\([[:space:]]*load="?im(tcp|udp)\b' \
    -e '^[[:space:]]*input\([[:space:]]*type="?im(tcp|udp)\b' \
    -e '^[[:space:]]*\$ModLoad[[:space:]]+im(tcp|udp)\b' \
    -e '^[[:space:]]*\$(InputTCPServerRun|UDPServerRun|InputUDPServerRun)\b' \
    "${files[@]}" 2>/dev/null)
  if [ ${#hits[@]} -eq 0 ]; then pass "no network inputs in rsyslog"
  else fail "network input in: $(g3_list "${hits[@]}")"; fi
}

# 6.1.2.7 (Manual) logrotate: installed and scheduled, global frequency and
# rotate count in logrotate.conf, every rsyslog file covered by a rule.
chk_6_1_2_7() {
  local bad=() pats=() f t p cov
  command -v logrotate >/dev/null 2>&1 || [ -x /usr/sbin/logrotate ] || { fail "logrotate not installed"; return; }
  if ! systemctl is-enabled logrotate.timer 2>/dev/null | grep -qx enabled && [ ! -x /etc/cron.daily/logrotate ]; then
    bad+=("logrotate not scheduled")
  fi
  if [ -f /etc/logrotate.conf ]; then
    awk '/{/{d++} /}/{d--} d==0 && $1 ~ /^(daily|weekly|monthly|yearly)$/ {ok=1} END{exit !ok}' /etc/logrotate.conf \
      || bad+=("no global frequency")
    awk '/{/{d++} /}/{d--} d==0 && $1=="rotate" && $2 ~ /^[0-9]+$/ {ok=1} END{exit !ok}' /etc/logrotate.conf \
      || bad+=("no global rotate count")
  else
    bad+=("/etc/logrotate.conf missing")
  fi
  mapfile -t pats < <(cat /etc/logrotate.conf /etc/logrotate.d/* 2>/dev/null \
    | sed 's/#.*$//' | tr -s '[:space:]{' '\n' | tr -d '"'"'" | grep '^/')
  while IFS=$'\t' read -r _ t; do
    [ -n "$t" ] || continue
    [[ $t == /dev/* ]] && continue
    cov=0
    for p in "${pats[@]}"; do
      # shellcheck disable=SC2053
      [[ $t == $p ]] && { cov=1; break; }
    done
    [ "$cov" -eq 1 ] || bad+=("$t not rotated")
  done < <(g3_rsyslog_targets | sort -u -t$'\t' -k2,2)
  if [ ${#bad[@]} -eq 0 ]; then pass "logrotate scheduled and covers rsyslog files"
  else fail "$(g3_list "${bad[@]}")"; fi
}

# 6.1.3.1 /var/log file modes and ownership per file class.
chk_6_1_3_1() {
  local dl=$((SECONDS + G3_BUDGET)) res rc mode user group path base dir mask au ag bad=()
  declare -A shell_ok=() rawsh=()
  [ -d /var/log ] || { pass "/var/log absent"; return; }
  local s; while IFS= read -r s; do s="${s%"${s##*[![:space:]]}"}"; [[ $s == /* ]] && rawsh[$s]=1; done 2>/dev/null < /etc/shells
  local u sh; while IFS=: read -r u _ _ _ _ _ sh; do [ -n "$u" ] && { shell_ok[$u]=0; [ -n "$sh" ] && shell_ok[$u]=${rawsh[$sh]:-0}; }; done < /etc/passwd
  res=$(g3_find "$dl" -L /var/log -type f \( -perm /0137 -o ! -user root -o ! -group root \) \
          -printf '%m\t%u\t%g\t%p\0' | tr '\n\0' '?\n'; exit "${PIPESTATUS[0]}")
  rc=$?
  g3_is_timeout "$rc" && { fail "timeout"; return; }
  while IFS=$'\t' read -r mode user group path; do
    [ -n "$path" ] || continue
    base=${path##*/}; dir=${path%/*}
    if [[ $dir =~ /apt[[:space:]]*$ ]]; then mask=0133 au='root' ag='root|adm'
    else
      case "$base" in
        lastlog|lastlog.*|wtmp|wtmp.*|wtmp-*|btmp|btmp.*|btmp-*|README) mask=0113 au='root' ag='root|utmp' ;;
        cloud-init.log*|localmessages*|waagent.log*) mask=0133 au='root|syslog' ag='root|adm' ;;
        secure|secure*.*|secure.*|secure-*|auth.log|syslog|messages) mask=0137 au='root|syslog' ag='root|adm' ;;
        SSSD|sssd) mask=0117 au='root|SSSD' ag='root|SSSD' ;;
        gdm|gdm3) mask=0117 au='root' ag='root|gdm|gdm3' ;;
        *.journal|*.journal~) mask=0137 au='root' ag='root|systemd-journal' ;;
        *) mask=0137 au='root|syslog' ag='root|adm'
           # files of root or of accounts without a listed shell may keep
           # their own owner/group (service logs)
           if [ "$user" = root ] || [ "${shell_ok[$user]:-1}" != 1 ]; then
             au+="|$user"; ag+="|$group"
           fi ;;
      esac
    fi
    local why=""
    (( (8#$mode) & (8#$mask) )) && why+=" mode $mode"
    [[ $user =~ ^($au)$ ]] || why+=" owner $user"
    [[ $group =~ ^($ag)$ ]] || why+=" group $group"
    [ -n "$why" ] && bad+=("$path$why")
  done <<<"$res"
  if [ ${#bad[@]} -eq 0 ]; then pass "/var/log files ok"
  else fail "${#bad[@]} file(s): $(g3_list "${bad[@]}")"; fi
}

# ---------------------------------------------------------------- 6.2.x

# 6.2.3.6 /etc/issue and /etc/issue.net watched (wa) on disk and loaded.
chk_6_2_3_6() {
  local disk run p bad=()
  command -v auditctl >/dev/null 2>&1 || { fail "auditctl not available"; return; }
  disk=$(g3_audit_disk); run=$(g3_audit_loaded)
  for p in /etc/issue /etc/issue.net; do
    g3_audit_watches "$disk" "$p" || bad+=("$p not in rules.d")
    g3_audit_watches "$run" "$p" || bad+=("$p not loaded")
  done
  if [ ${#bad[@]} -eq 0 ]; then pass "issue files watched"
  else fail "$(g3_list "${bad[@]}")"; fi
}

# 6.2.3.10 every setuid/setgid binary on local exec/suid-capable filesystems
# has an audit rule on disk and in the loaded rules. ZFS is listed as nodev
# by the kernel but is the local root here, so it is included explicitly.
chk_6_2_3_10() {
  local dl=$((SECONDS + G3_BUDGET)) t fs opts m res rc f mounts=() nodir=() noload=()
  declare -A nodev=() dpaths=() rpaths=()
  command -v auditctl >/dev/null 2>&1 || { fail "auditctl not available"; return; }
  local run; run=$(g3_audit_loaded)
  [ -n "$run" ] && [ "$run" != "No rules" ] || { fail "no audit rules loaded"; return; }
  while read -r f; do [ -n "$f" ] && dpaths[$f]=1; done < <(g3_audit_paths "$(g3_audit_disk)")
  while read -r f; do [ -n "$f" ] && rpaths[$f]=1; done < <(g3_audit_paths "$run")
  while read -r fs; do [ -n "$fs" ] && nodev[$fs]=1; done < <(awk '$1=="nodev"{print $2}' /proc/filesystems 2>/dev/null)
  g3_guest_paths
  while read -r t fs opts; do
    t=$(printf '%b' "$t")
    [[ ",$opts," == *,noexec,* || ",$opts," == *,nosuid,* ]] && continue
    [ -n "$fs" ] && [ -n "${nodev[$fs]:-}" ] && [ "$fs" != zfs ] && continue
    g3_is_guest "$t" && continue
    mounts+=("$t")
  done < <(findmnt -rn -k -o TARGET,FSTYPE,OPTIONS 2>/dev/null)
  [ -n "${mounts[*]}" ] || mounts=(/)
  g3_prune_expr "${G3_GUEST[@]}"
  for m in "${mounts[@]}"; do
    res=$(g3_find "$dl" "$m" -xdev \( "${G3_PR[@]}" \) -prune -o -type f -perm /6000 -print0 \
            | tr '\n\0' '?\n'; exit "${PIPESTATUS[0]}")
    rc=$?
    g3_is_timeout "$rc" && { fail "timeout"; return; }
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      [ -n "${dpaths[$f]:-}" ] || nodir+=("$f")
      [ -n "${rpaths[$f]:-}" ] || noload+=("$f")
    done <<<"$res"
  done
  if [ ${#nodir[@]} -eq 0 ] && [ ${#noload[@]} -eq 0 ]; then
    pass "all privileged binaries audited (${mounts[*]})"
  else
    local r=""
    [ ${#nodir[@]} -gt 0 ] && r+="not in rules.d: $(g3_list "${nodir[@]}"); "
    [ ${#noload[@]} -gt 0 ] && r+="not loaded: $(g3_list "${noload[@]}")"
    fail "${r%; }"
  fi
}

# 6.2.3.34 last "-c" style line across rules.d is exactly "-c".
chk_6_2_3_34() {
  local last
  last=$(grep -hE '^[[:space:]]*-c\b' /etc/audit/rules.d/*.rules 2>/dev/null | tail -n1 \
           | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
  if [ "$last" = "-c" ]; then pass "-c set in rules.d"
  else fail "-c not set in rules.d${last:+ (last: $last)}"; fi
}

# ---------------------------------------------------------------- 6.3.x

# 6.3.3 AIDE rule for each audit tool includes p,i,n,u,g,s,b,acl,xattrs,sha512.
# Uses aide's own path check (winning rule incl. includes); falls back to the
# last matching line in /etc/aide config files if aide -p gives nothing.
chk_6_3_3() {
  local aide conf dir tool path out expr a items=(p i n u g s b acl xattrs sha512) bad=() ok=()
  aide=$(command -v aide 2>/dev/null || echo /usr/bin/aide)
  [ -x "$aide" ] || { fail "aide not installed"; return; }
  conf=/etc/aide/aide.conf
  [ -f "$conf" ] || conf=$(find -L /etc -maxdepth 3 -type f -name aide.conf 2>/dev/null | head -n1)
  [ -n "$conf" ] && [ -f "$conf" ] || { fail "aide.conf not found"; return; }
  g3_aide_load_groups
  declare -A have=()
  dir=$(readlink -f /sbin 2>/dev/null || echo /sbin)
  for tool in auditctl auditd ausearch aureport augenrules; do
    path="$dir/$tool"
    [ -f "$path" ] || continue
    out=$(timeout 5 "$aide" --config "$conf" -p "f:$path" 2>/dev/null)
    if [ -z "$out" ]; then
      out=$(cat /etc/aide/aide.conf /etc/aide/aide.conf.d/* 2>/dev/null | awk -v a="/sbin/$tool" -v b="/usr/sbin/$tool" \
              '/^[[:space:]]*#/{next} {f=$1; sub(/^=/,"",f); sub(/\$$/,"",f); if (f==a || f==b) l=$2} END{print l}')
    fi
    have=()
    for expr in $(tr -s "[:space:]'\"():,;[]" '\n' <<<"$out" | grep -E '^[A-Za-z0-9_+>-]+$'); do
      for a in $(g3_aide_expand "$expr"); do have[$a]=1; done
    done
    local miss=()
    for a in "${items[@]}"; do [ -n "${have[$a]:-}" ] || miss+=("$a"); done
    if [ ${#miss[@]} -eq 0 ]; then ok+=("$tool"); else bad+=("$tool lacks ${miss[*]}"); fi
  done
  if [ ${#bad[@]} -eq 0 ]; then pass "AIDE covers ${ok[*]:-no audit tools present}"
  else fail "$(g3_list "${bad[@]}")"; fi
}

# ---------------------------------------------------------------- 7.1.x

# Mounts the CIS 7.1.11/7.1.12 walks would visit (df-style list), minus
# virtual/network types, /run, /tmp, /var/tmp and guest data areas.
g3_cis_mounts() {
  local fs t
  while read -r fs t; do
    t=$(printf '%b' "$t")
    [[ $fs =~ ^(nfs|proc|cifs|smb|vfat|iso9660|efivarfs|selinuxfs|ncpfs|fuse|ceph|glusterfs|9p|virtiofs|afs|davfs) ]] && continue
    [[ $t =~ ^(/run|/tmp|/var/tmp)(/|$) ]] && continue
    g3_is_guest "$t" && continue
    printf '%s\n' "$t"
  done < <(findmnt -Dkerno fstype,target 2>/dev/null)
}

# Shared walker for 7.1.11 / 7.1.12. usage: g3_cis_walk <mode ww|own>
g3_cis_walk() {
  local mode=$1 dl=$((SECONDS + G3_BUDGET)) m res rc l mounts=() a=() b=() expr
  g3_guest_paths
  mapfile -t mounts < <(g3_cis_mounts)
  [ -n "${mounts[*]}" ] || mounts=(/)
  g3_prune_expr '*/containers/storage/*' '*/containerd/*' '*/kubelet/*' '/sys/*' '/snap/*' '/boot/efi/*' "${G3_GUEST[@]}"
  if [ "$mode" = ww ]; then
    expr=( \( -type f -perm -0002 -printf 'A %p\0' \) , \( -type d -perm -0002 ! -perm -1000 -printf 'B %p\0' \) )
  else
    expr=( \( -type f -o -type d \) \( -nouser -printf 'A %p\0' , -nogroup -printf 'B %p\0' \) )
  fi
  for m in "${mounts[@]}"; do
    res=$(g3_find "$dl" "$m" -xdev \( "${G3_PR[@]}" \) -prune -o \( "${expr[@]}" \) \
            | tr '\n\0' '?\n'; exit "${PIPESTATUS[0]}")
    rc=$?
    g3_is_timeout "$rc" && { fail "timeout"; return; }
    while IFS= read -r l; do
      case "$l" in "A "*) a+=("${l:2}") ;; "B "*) b+=("${l:2}") ;; esac
    done <<<"$res"
  done
  local r=""
  if [ "$mode" = ww ]; then
    [ ${#a[@]} -gt 0 ] && r+="${#a[@]} world-writable file(s): $(g3_list "${a[@]}"); "
    [ ${#b[@]} -gt 0 ] && r+="${#b[@]} world-writable dir(s) w/o sticky: $(g3_list "${b[@]}"); "
  else
    [ ${#a[@]} -gt 0 ] && r+="${#a[@]} unowned: $(g3_list "${a[@]}"); "
    [ ${#b[@]} -gt 0 ] && r+="${#b[@]} ungrouped: $(g3_list "${b[@]}"); "
  fi
  if [ -z "$r" ]; then pass "${#mounts[@]} local filesystem(s) clean"
  else fail "${r%; }"; fi
}

# 7.1.11 world-writable files / directories without sticky bit.
chk_7_1_11() { g3_cis_walk ww; }

# 7.1.12 files or directories without a known owner or group.
chk_7_1_12() { g3_cis_walk own; }

# ---------------------------------------------------------------- 7.2.x

# 7.2.3 every primary GID in /etc/passwd exists in /etc/group.
chk_7_2_3() {
  local u gid bad=()
  declare -A gids=()
  [ -r /etc/passwd ] && [ -r /etc/group ] || { fail "passwd/group not readable"; return; }
  while IFS=: read -r _ _ gid _; do [ -n "$gid" ] && gids[$gid]=1; done < /etc/group
  while IFS=: read -r u _ _ gid _; do
    [ -n "$u" ] || continue
    if [ -z "$gid" ] || [ -z "${gids[$gid]:-}" ]; then bad+=("$u($gid)"); fi
  done < /etc/passwd
  if [ ${#bad[@]} -eq 0 ]; then pass "all primary groups exist"
  else fail "missing group for: $(g3_list "${bad[@]}")"; fi
}

# 7.2.4 group "shadow" has no members and is nobody's primary group.
chk_7_2_4() {
  local line gid mem bad=()
  line=$(awk -F: '$1=="shadow"' /etc/group 2>/dev/null | head -n1)
  [ -n "$line" ] || { pass "no shadow group"; return; }
  gid=$(cut -d: -f3 <<<"$line"); mem=$(cut -d: -f4 <<<"$line" | tr -d '[:space:]')
  [ -n "$mem" ] && bad+=("members: $mem")
  [ -n "$gid" ] && mapfile -t -O "${#bad[@]}" bad < <(awk -F: -v g="$gid" '$4==g{print "primary: " $1}' /etc/passwd)
  if [ ${#bad[@]} -eq 0 ]; then pass "shadow group empty"
  else fail "$(g3_list "${bad[@]}")"; fi
}

# Duplicate values in a field of a colon file. usage: g3_dups <file> <field>
g3_dups() { cut -d: -f"$2" "$1" 2>/dev/null | sort | uniq -d; }

# 7.2.5 no duplicate UIDs.
chk_7_2_5() {
  local d=() x
  [ -r /etc/passwd ] || { fail "/etc/passwd not readable"; return; }
  while read -r x; do d+=("$x:$(awk -F: -v n="$x" '$3==n{printf "%s ", $1}' /etc/passwd | sed 's/ $//')"); done < <(g3_dups /etc/passwd 3)
  if [ ${#d[@]} -eq 0 ]; then pass "no duplicate UIDs"; else fail "duplicate UID $(g3_list "${d[@]}")"; fi
}

# 7.2.6 no duplicate GIDs.
chk_7_2_6() {
  local d=() x
  [ -r /etc/group ] || { fail "/etc/group not readable"; return; }
  while read -r x; do d+=("$x:$(awk -F: -v n="$x" '$3==n{printf "%s ", $1}' /etc/group | sed 's/ $//')"); done < <(g3_dups /etc/group 3)
  if [ ${#d[@]} -eq 0 ]; then pass "no duplicate GIDs"; else fail "duplicate GID $(g3_list "${d[@]}")"; fi
}

# 7.2.7 no duplicate user names.
chk_7_2_7() {
  local d=()
  [ -r /etc/passwd ] || { fail "/etc/passwd not readable"; return; }
  mapfile -t d < <(g3_dups /etc/passwd 1)
  if [ ${#d[@]} -eq 0 ]; then pass "no duplicate user names"; else fail "duplicate user $(g3_list "${d[@]}")"; fi
}

# 7.2.8 no duplicate group names.
chk_7_2_8() {
  local d=()
  [ -r /etc/group ] || { fail "/etc/group not readable"; return; }
  mapfile -t d < <(g3_dups /etc/group 1)
  if [ ${#d[@]} -eq 0 ]; then pass "no duplicate group names"; else fail "duplicate group $(g3_list "${d[@]}")"; fi
}

# 7.2.9 interactive users: home exists, owned by the user, 0750 or stricter.
chk_7_2_9() {
  local u h st own mode bad=() n=0
  while IFS=$'\t' read -r u h; do
    [ -n "$u" ] || continue
    n=$((n + 1))
    if [ ! -d "$h" ]; then bad+=("$u: $h missing"); continue; fi
    st=$(stat -Lc '%U %a' "$h" 2>/dev/null) || { bad+=("$u: stat failed"); continue; }
    read -r own mode <<<"$st"
    [ "$own" != "$u" ] && bad+=("$u: $h owner $own")
    (( (8#$mode) & 8#027 )) && bad+=("$u: $h mode $mode")
  done < <(g3_interactive_users)
  if [ ${#bad[@]} -eq 0 ]; then pass "$n interactive home dir(s) ok"
  else fail "$(g3_list "${bad[@]}")"; fi
}

# Walk dot entries (type f or d) of every interactive user's home.
# Calls the callback with: user group-alternatives path mode owner group.
# usage: g3_dot_walk <f|d> <callback>; sets G3_DOT_TIMEOUT=1 on timeout.
g3_dot_walk() {
  local typ=$1 cb=$2 dl=$((SECONDS + G3_BUDGET)) u h grp res rc mode own gown path
  G3_DOT_TIMEOUT=0
  while IFS=$'\t' read -r u h; do
    [ -n "$u" ] && [ -d "$h" ] || continue
    if [ "$h" = / ]; then G3_DOT_BAD+=("$u: home is /"); continue; fi
    g3_on_netfs "$h" && continue
    grp=$(id -gn "$u" 2>/dev/null)
    res=$(g3_find "$dl" "$h" -xdev -type "$typ" -name '.*' -printf '%m\t%u\t%g\t%p\0' \
            | tr '\n\0' '?\n'; exit "${PIPESTATUS[0]}")
    rc=$?
    g3_is_timeout "$rc" && { G3_DOT_TIMEOUT=1; return; }
    while IFS=$'\t' read -r mode own gown path; do
      [ -n "$path" ] && "$cb" "$u" "$grp" "$path" "$mode" "$own" "$gown"
    done <<<"$res"
  done < <(g3_interactive_users)
}

# Mode/owner/group test used by the dot-file callbacks. Appends to G3_DOT_BAD.
g3_dot_access() {
  local u=$1 g=$2 p=$3 mode=$4 own=$5 gown=$6 mask=$7 why=""
  (( (8#$mode) & (8#$mask) )) && why+=" mode $mode"
  [ "$own" = "$u" ] || why+=" owner $own"
  [ "$gown" = "$g" ] || why+=" group $gown"
  [ -n "$why" ] && G3_DOT_BAD+=("$p$why")
  [ -z "$why" ]
}

g3_dotfile_cb() {
  case "${3##*/}" in
    .forward|.rhosts) G3_DOT_BAD+=("$3 exists") ;;
    .netrc|.bash_history) g3_dot_access "$@" 0177 ;;
    *) g3_dot_access "$@" 0133 ;;
  esac
}

g3_dotdir_cb() {
  case "${3##*/}" in
    .ssh) g3_dot_access "$@" 0077 ;;
    *) g3_dot_access "$@" 0027 ;;
  esac
}

# 7.2.10 dot files: no .forward/.rhosts, .netrc/.bash_history 0600, others
# 0644 or stricter, owned by the user and the user's primary group.
chk_7_2_10() {
  G3_DOT_BAD=()
  g3_dot_walk f g3_dotfile_cb
  [ "$G3_DOT_TIMEOUT" = 1 ] && { fail "timeout"; return; }
  if [ ${#G3_DOT_BAD[@]} -eq 0 ]; then pass "dot files ok"
  else fail "$(g3_list "${G3_DOT_BAD[@]}")"; fi
}

# 7.2.11 dot directories: .ssh 0700, others 0750 or stricter, owned by the
# user and the user's primary group.
chk_7_2_11() {
  G3_DOT_BAD=()
  g3_dot_walk d g3_dotdir_cb
  [ "$G3_DOT_TIMEOUT" = 1 ] && { fail "timeout"; return; }
  if [ ${#G3_DOT_BAD[@]} -eq 0 ]; then pass "dot directories ok"
  else fail "$(g3_list "${G3_DOT_BAD[@]}")"; fi
}

# ---------------------------------------------------------------- ISMS

# Mounted EFI system partitions (vfat at /boot/efi, /efi, /boot, or with the
# ESP partition type GUID).
g3_esp_mounts() {
  local t fs src pt
  while read -r t fs src; do
    [ "$fs" = vfat ] || continue
    t=$(printf '%b' "$t")
    case "$t" in /boot/efi|/efi|/boot) printf '%s\n' "$t"; continue ;; esac
    pt=$(timeout 5 lsblk -dno PARTTYPE "$src" 2>/dev/null | head -n1)
    [ "${pt,,}" = c12a7328-f81f-11d2-ba4b-00a0c93ec93b ] && printf '%s\n' "$t"
  done < <(findmnt -rn -k -o TARGET,FSTYPE,SOURCE 2>/dev/null)
}

# hostfs-permissions: on the host root filesystem and any mounted ESP, no
# world-writable regular file, no world-writable directory without sticky
# bit, no file of any type with an unknown owner or group. Guest data areas
# are separate datasets (skipped by -xdev) and are pruned in addition.

# ---------------------------------------------------------------- items whose
# upstream rule cannot pass, or tests something else than the benchmark asks
# (docs/apps/proxmox-ansible.md, "Quirks of the Wazuh policy")

# Effective value of a "key = value" file set: last one wins, drop-ins last.
g4_conf() {
  local key="$1"; shift
  cat "$@" 2>/dev/null | sed 's/#.*//' | awk -F= -v k="$key" '
    { n = $1; gsub(/[[:space:]]/, "", n) }
    n == k { v = $2; gsub(/[[:space:]]/, "", v); if (NF == 1) v = "set"; r = v }
    END { print r }'
}
g4_pwq() { g4_conf "$1" /etc/security/pwquality.conf /etc/security/pwquality.conf.d/*.conf; }
# pam_pwquality must be in the stack, or its settings mean nothing; an argument
# in the PAM line would override the file.
g4_pwq_num() {
  local v line
  line=$(grep -E '^[^#]*pam_pwquality\.so' /etc/pam.d/common-password 2>/dev/null)
  [ -n "$line" ] || { fail "pam_pwquality not in common-password"; return; }
  grep -qE "[[:space:]]$1=" <<<"$line" && { fail "$1 overridden in common-password"; return; }
  v=$(g4_pwq "$1")
  [[ $v =~ ^[0-9]+$ ]] || { fail "$1 not set"; return; }
  if [ "$v" -ge "$2" ] && [ "$v" -le "$3" ]; then pass "$1 = $v"; else fail "$1 = $v"; fi
}
chk_5_3_3_2_1() { g4_pwq_num difok 2 99; }
chk_5_3_3_2_2() { g4_pwq_num minlen 14 999; }
chk_5_3_3_2_4() { g4_pwq_num maxrepeat 1 3; }
chk_5_3_3_2_5() { g4_pwq_num maxsequence 1 3; }

# 5.3.3.3.x: the settings may be in the PAM line or in pwhistory.conf.
g4_hist_line() { grep -E '^password[[:space:]].*pam_pwhistory\.so' /etc/pam.d/common-password 2>/dev/null | head -n1; }
chk_5_3_3_3_1() {
  local line v; line=$(g4_hist_line)
  [ -n "$line" ] || { fail "pam_pwhistory not in common-password"; return; }
  v=$(sed -nE 's/.*[[:space:]]remember=([0-9]+).*/\1/p' <<<"$line")
  [ -n "$v" ] || v=$(g4_conf remember /etc/security/pwhistory.conf)
  if [[ $v =~ ^[0-9]+$ ]] && [ "$v" -ge 24 ]; then pass "remember = $v"; else fail "remember = ${v:-not set}"; fi
}
chk_5_3_3_3_2() {
  local line; line=$(g4_hist_line)
  [ -n "$line" ] || { fail "pam_pwhistory not in common-password"; return; }
  if grep -qw enforce_for_root <<<"$line" || [ -n "$(g4_conf enforce_for_root /etc/security/pwhistory.conf)" ]; then
    pass "enforced for root"; else fail "enforce_for_root not set"; fi
}
chk_5_3_3_3_3() {
  local line; line=$(g4_hist_line)
  if grep -qw use_authtok <<<"$line"; then pass "use_authtok set"; else fail "pam_pwhistory without use_authtok"; fi
}

chk_5_4_1_4() {
  local v; v=$(awk 'toupper($1) == "ENCRYPT_METHOD" { r = toupper($2) } END { print r }' /etc/login.defs 2>/dev/null)
  case "$v" in YESCRYPT|SHA512) pass "ENCRYPT_METHOD $v" ;; *) fail "ENCRYPT_METHOD ${v:-not set}" ;; esac
}
# Root has a password or is locked; an empty one (NP) is not controlled access.
chk_5_4_2_4() {
  local v; v=$(passwd -S root 2>/dev/null | awk '{ print $2 }')
  case "$v" in P|PS) pass "root has a password" ;; L|LK) pass "root is locked" ;; *) fail "state of root: ${v:-unknown}" ;; esac
}

# 6.1.1.1.x: as journald reads it (main file, then drop-ins); must be explicit.
g4_journald() {
  local v; v=$(systemd-analyze cat-config systemd/journald.conf 2>/dev/null | sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\1/p" | tail -n1)
  if [ "${v,,}" = "$2" ]; then pass "$1=$v"; else fail "$1=${v:-not set}"; fi
}
chk_6_1_1_1_3() {
  systemctl is-active --quiet rsyslog 2>/dev/null || { fail "rsyslog not active"; return; }
  g4_journald ForwardToSyslog yes
}
chk_6_1_1_1_6() { g4_journald Storage persistent; }
chk_6_1_1_1_7() { g4_journald Compress yes; }

# Audit rules, compared token by token: auditctl prints a rule differently
# from how it was written (unset as -1, -k as -F key=, uid!=euid turned round).
# usage: g4_audit_has <rules> <b64|b32|-> <need> [<need>...]; a need is one of
# S:<syscall>, F:<field expression>, C:<field pair>, W:<watched path, wa>
g4_audit_has() {
  local rules="$1"; shift
  awk -v want="$*" '
    function norm(s) { sub(/=unset$/, "=-1", s); sub(/=4294967295$/, "=-1", s); return s }
    BEGIN { n = split(want, need, " ") }
    /^[[:space:]]*(#|$)/ { next }
    { delete have; path = ""; perm = ""; act = 0
      for (i = 1; i < NF; i++) {
        v = $(i + 1)
        if ($i == "-a" && (v == "always,exit" || v == "exit,always")) act = 1
        else if ($i == "-S") { m = split(v, s, ","); for (j = 1; j <= m; j++) have["S:" s[j]] = 1 }
        else if ($i == "-F") { have["F:" norm(v)] = 1
          if (v ~ /^(path|dir)=/) { path = v; sub(/^[a-z]+=/, "", path) }
          if (v ~ /^perm=/) perm = substr(v, 6) }
        else if ($i == "-C") { split(v, c, "!="); have["C:" c[1] "!=" c[2]] = 1; have["C:" c[2] "!=" c[1]] = 1 }
        else if ($i == "-w") { path = v; act = 1 }
        else if ($i == "-p") perm = v
      }
      if (path != "/") sub(/\/$/, "", path)
      if (path != "" && perm ~ /w/ && perm ~ /a/) have["W:" path] = 1
      ok = act
      for (i = 2; i <= n && ok; i++) if (!(need[i] in have)) ok = 0
      if (ok && need[1] != "-" && !(("F:arch=" need[1]) in have)) ok = 0
      if (ok) found = 1 }
    END { exit !found }' <<<"$rules"
}
# usage: g4_audit <label> <needs...> [-- <label> <needs...>]...
g4_audit() {
  local disk run bad=() label needs=()
  command -v auditctl >/dev/null 2>&1 || { fail "auditctl not available"; return; }
  disk=$(g3_audit_disk); run=$(g3_audit_loaded)
  while [ $# -gt 0 ]; do
    label="$1"; shift; needs=()
    while [ $# -gt 0 ] && [ "$1" != -- ]; do needs+=("$1"); shift; done
    [ "${1:-}" = -- ] && shift
    g4_audit_has "$disk" "${needs[@]}" || bad+=("$label not in rules.d")
    g4_audit_has "$run" "${needs[@]}" || bad+=("$label not loaded")
  done
  if [ ${#bad[@]} -eq 0 ]; then pass "rules on disk and loaded"; else fail "$(g3_list "${bad[@]}")"; fi
}
g4_exec() { g4_audit "$1" - "F:path=$1" F:perm=x 'F:auid>=1000' 'F:auid!=-1'; }
chk_6_2_3_2() { g4_audit b64 b64 S:execve 'C:euid!=uid' 'F:auid!=-1' -- b32 b32 S:execve 'C:euid!=uid' 'F:auid!=-1'; }
chk_6_2_3_5() { g4_audit b64 b64 S:sethostname S:setdomainname -- b32 b32 S:sethostname S:setdomainname; }
chk_6_2_3_7() { g4_audit hosts - W:/etc/hosts -- hostname - W:/etc/hostname; }
chk_6_2_3_8() { g4_audit network - W:/etc/network -- networks - W:/etc/networks -- netplan - W:/etc/netplan; }
chk_6_2_3_26() { g4_audit apparmor - W:/etc/apparmor -- apparmor.d - W:/etc/apparmor.d; }
chk_6_2_3_27() { g4_exec /usr/bin/chcon; }
chk_6_2_3_28() { g4_exec /usr/bin/setfacl; }
chk_6_2_3_29() { g4_exec /usr/bin/chacl; }
chk_6_2_3_30() { g4_exec /usr/sbin/usermod; }
chk_6_2_3_31() { g4_exec /usr/bin/kmod; }
chk_6_2_3_32() { g4_audit b64 b64 S:init_module S:finit_module -- b32 b32 S:init_module S:finit_module; }
chk_6_2_3_33() { g4_audit b64 b64 S:delete_module -- b32 b32 S:delete_module; }

# ---------------------------------------------------------------- servers only
# Checks where Wazuh's own cis_debian13 policy misjudges these hosts: it knows
# only one spelling of a rule, or groups several recommendations into one.

# 32-bit programs reach the kernel through their own calls, hence b32 as well.
# arm64 lacks the older 64-bit calls (open, chmod, rename, ...): there the
# modern ones are all that exists. usage: g5_sys <modern calls> <older calls> <fields...>
g5_sys() {
  local new="$1" old="$2" n b64=() b32=(); shift 2
  for n in $new; do b64+=("S:$n"); b32+=("S:$n"); done
  for n in $old; do b32+=("S:$n"); [ "$(uname -m)" = aarch64 ] || b64+=("S:$n"); done
  g4_audit b64 b64 "${b64[@]}" "$@" -- b32 b32 "${b32[@]}" "$@"
}
g5_user=('F:auid>=1000' 'F:auid!=-1')
# usage: g5_watch <path>...
g5_watch() {
  local p args=()
  for p in "$@"; do [ ${#args[@]} -gt 0 ] && args+=(--); args+=("$p" - "W:$p"); done
  g4_audit "${args[@]}"
}
chk_6_2_3_1()  { g5_watch /etc/sudoers /etc/sudoers.d; }
chk_6_2_3_3()  {
  local f; f=$(grep -rhoE '^[^#]*logfile="?[^",[:space:]]+' /etc/sudoers /etc/sudoers.d 2>/dev/null | sed -E 's/.*logfile="?//' | head -n1)
  [ -n "$f" ] || { fail "no sudo logfile configured"; return; }
  g5_watch "$f"
}
chk_6_2_3_4()  {
  local a; for a in b64 b32; do set -- "$@" ${1:+--} "$a" "$a" S:settimeofday S:adjtimex -- "$a-clock" "$a" S:clock_settime F:a0=0x0; done
  g4_audit "$@"
}
chk_6_2_3_11() {
  local e a new="S:openat S:truncate S:ftruncate" old="S:open S:creat" args=() need
  for e in EACCES EPERM; do for a in b64 b32; do
    need="$new"; { [ "$a" = b32 ] || [ "$(uname -m)" != aarch64 ]; } && need="$new $old"
    [ ${#args[@]} -gt 0 ] && args+=(--)
    # shellcheck disable=SC2206
    args+=("$a-$e" "$a" $need "F:exit=-$e" "${g5_user[@]}")
  done; done
  g4_audit "${args[@]}"
}
chk_6_2_3_12() { g5_watch /etc/group; }
chk_6_2_3_13() { g5_watch /etc/passwd; }
chk_6_2_3_14() { g5_watch /etc/shadow /etc/gshadow; }
chk_6_2_3_15() { g5_watch /etc/security/opasswd; }
chk_6_2_3_16() { g5_watch /etc/nsswitch.conf; }
chk_6_2_3_17() { g5_watch /etc/pam.conf /etc/pam.d; }
chk_6_2_3_18() { g5_sys "fchmod fchmodat" "chmod" "${g5_user[@]}"; }
chk_6_2_3_19() { g5_sys "fchown fchownat" "chown lchown" "${g5_user[@]}"; }
chk_6_2_3_20() { g5_sys "setxattr lsetxattr fsetxattr removexattr lremovexattr fremovexattr" "" "${g5_user[@]}"; }
chk_6_2_3_21() { g5_sys "mount" "" "${g5_user[@]}"; }
chk_6_2_3_22() { g5_watch /var/run/utmp /var/log/wtmp /var/log/btmp; }
chk_6_2_3_23() { g5_watch /var/log/lastlog /var/run/faillock; }
chk_6_2_3_24() { g5_sys "unlinkat" "unlink" "${g5_user[@]}"; }
chk_6_2_3_25() { g5_sys "renameat renameat2" "rename" "${g5_user[@]}"; }

# Kernel command line: running, and written down for the next start.
g5_cmdline() {
  local re="$1" where
  grep -Eq "(^| )$re( |$)" /proc/cmdline || { fail "not on the running command line"; return; }
  if [ -f /boot/firmware/cmdline.txt ]; then
    grep -Eq "(^| )$re( |$)" /boot/firmware/cmdline.txt || { fail "not in cmdline.txt"; return; }
    where=cmdline.txt
  else
    # Every normal entry of the menu, not only the first.
    [ -s /boot/grub/grub.cfg ] || { fail "no boot configuration found"; return; }
    if grep -E '^[[:space:]]*linux(efi)?[[:space:]]' /boot/grub/grub.cfg | grep -Evq "[[:space:]]$re([[:space:]]|$)"; then
      fail "an entry in grub.cfg lacks it"; return
    fi
    where=grub.cfg
  fi
  pass "running and in $where"
}
chk_6_2_1_3() { g5_cmdline 'audit=1'; }
chk_6_2_1_4() { g5_cmdline 'audit_backlog_limit=(819[2-9]|8[2-9][0-9]{2}|9[0-9]{3}|[1-9][0-9]{4,})'; }

chk_1_3_1_2() { g5_cmdline 'apparmor=1' | grep -v ^PASS || g5_cmdline 'security=apparmor'; }

# The Raspberry Pi has no boot menu that could ask for a password, which Wazuh
# calls "not applicable". It still is a gap, so it is a FAIL here.
chk_1_4_1() {
  [ -s /boot/grub/grub.cfg ] || { fail "no boot loader with a password"; return; }
  if grep -Eq '^[[:space:]]*set superusers=' /boot/grub/grub.cfg && grep -Eq '^[[:space:]]*password_pbkdf2 ' /boot/grub/grub.cfg; then
    pass "grub asks for a password"
  else
    fail "grub has no password"
  fi
}
chk_1_4_2() {
  local f bad='' files=(/boot/grub/grub.cfg)
  [ -d /boot/firmware ] && files=(/boot/firmware/cmdline.txt /boot/firmware/config.txt)
  for f in "${files[@]}"; do
    [ -f "$f" ] || { fail "$f missing"; return; }
    case "$(stat -c '%u:%g:%a' "$f")" in
      0:0:[0-7]00) ;;
      *) bad="$bad $f $(stat -c '%U:%G %a' "$f")" ;;
    esac
  done
  [ -z "$bad" ] && pass "only root reads the boot configuration" || fail "${bad# }"
}
chk_6_1_2_3() {
  dpkg-query -W -f '${Status}' rsyslog 2>/dev/null | grep -q '^install ok installed$' || { fail "rsyslog not installed"; return; }
  if grep -hEiq '^[[:space:]]*(\$FileCreateMode[[:space:]]+0[0-6][04]0|.*\bFileCreateMode="0[0-6][04]0")' /etc/rsyslog.conf /etc/rsyslog.d/*.conf 2>/dev/null; then
    pass "FileCreateMode 0640 or stricter"
  else
    fail "FileCreateMode not set"
  fi
}

# The message of the day names no system details (OS, release, kernel).
chk_1_6_1() {
  local id; id=$(. /etc/os-release && echo "$ID")
  [ -s /etc/motd ] || { fail "/etc/motd missing or empty"; return; }
  if grep -Eiq "(\\\\[mrsv]|\\b$id\\b)" /etc/motd; then fail "/etc/motd names the system"; else pass "banner without system details"; fi
}
chk_2_3_3_2() {
  local u; u=$(ps -C chronyd -o user= | sort -u | tr '\n' ' ')
  [ "$u" = "_chrony " ] && pass "chronyd runs as _chrony" || fail "chronyd runs as '${u% }'"
}
# pam_unix lines only: "remember" belongs to pam_pwhistory.
chk_5_3_3_4_2() {
  local bad; bad=$(grep -hE '^[^#]*pam_unix\.so[^#]*\bremember=' /etc/pam.d/* 2>/dev/null | wc -l)
  grep -qE '^[^#]*pam_unix\.so' /etc/pam.d/common-password || { fail "no pam_unix line in common-password"; return; }
  [ "$bad" -eq 0 ] && pass "no remember on pam_unix" || fail "$bad pam_unix line(s) with remember"
}

# ---------------------------------------------------------------- nginx
# CIS NGINX Benchmark v3.1.0 for the TLS proxy of n8n-sandbox (sandbox.yml),
# keys "nginx-<recommendation>". Passes where nginx is not installed; the ISMS
# reads these keys only for n8n-sandbox, where every check needs it.
ngx_conf() { nginx -T 2>/dev/null | sed -E 's/^[[:space:]]+//; /^#/d; /^$/d'; }
ngx_has() { ngx_conf | grep -Eq "$1"; }
ngx_none() {
  [ -d /etc/n8n-sandbox ] && return 1
  command -v nginx >/dev/null && return 1
  pass "nginx not installed"
}
# Value of a directive in seconds; the largest one if it is set more than once.
ngx_secs() { ngx_conf | awk -v d="$1" '$1==d {v=$2; sub(/;$/,"",v); n=v+0; if (v ~ /m$/) n*=60; if (v ~ /h$/) n*=3600; if (n>m) m=n; f=1} END {if (f) print m}'; }
# usage: ngx_time <max> <directive>...
ngx_time() {
  local max="$1" d v bad=(); shift
  for d in "$@"; do
    v=$(ngx_secs "$d")
    if [ -z "$v" ]; then bad+=("$d not set"); elif [ "$v" -eq 0 ] || [ "$v" -gt "$max" ]; then bad+=("$d ${v}s"); fi
  done
  if [ ${#bad[@]} -eq 0 ]; then pass "$* at most ${max}s"; else fail "${bad[*]}"; fi
}
chk_nginx_1_1_1() {
  ngx_none && return
  local v; v=$(nginx -v 2>&1 | grep -oE '[0-9]+(\.[0-9]+)+')
  [ -n "$v" ] || { fail "nginx not installed"; return; }
  dpkg --compare-versions "$v" ge 1.28.0 && pass "nginx $v" || fail "nginx $v < 1.28.0"
}
chk_nginx_1_2_1() {
  ngx_none && return
  local v src; v=$(dpkg-query -W -f '${Version}' nginx 2>/dev/null)
  src=$(apt-cache policy nginx | awk -v v="$v" '$0 ~ "^ (\\*\\*\\*|   ) " {i=($2==v)} i && $2 ~ /^https?:/ {print $2}' | grep -vE '^https?://[a-z0-9.-]*debian\.org/' | head -1)
  if [ -z "$v" ]; then fail "package nginx not installed"; elif [ -n "$src" ]; then fail "from $src"; else pass "nginx $v from Debian"; fi
}
chk_nginx_1_2_2() {
  ngx_none && return
  local u; u=$(apt-get -s -qq upgrade 2>/dev/null | awk '$1=="Inst" && $2 ~ /^(lib)?nginx/ {print $2}' | tr '\n' ' ')
  [ -z "$u" ] && pass "no newer package" || fail "newer: ${u% }"
}
chk_nginx_2_1_1() {
  ngx_none && return
  local m; m=$(ngx_conf | awk '$1=="load_module" {sub(/;$/,"",$2); sub(/.*\//,"",$2); print $2}' | tr '\n' ' ')
  [ -z "$m" ] && pass "no dynamic module" || fail "loaded: ${m% }"
}
chk_nginx_2_2_1() {
  ngx_none && return
  local u; u=$(ps -C nginx -o user=,args= | awk '/worker process/ {print $1}' | sort -u | tr '\n' ' ')
  case "${u% }" in "") fail "no worker process" ;; *root*) fail "worker runs as root" ;; *) pass "worker runs as ${u% }" ;; esac
}
chk_nginx_2_2_2() {
  ngx_none && return
  local s; s=$(passwd -S www-data | awk '{print $2}'); [ "$s" = L ] && pass "www-data locked" || fail "www-data status $s"
}
chk_nginx_2_2_3() {
  ngx_none && return
  local s; s=$(getent passwd www-data | cut -d: -f7)
  case "$s" in */nologin|*/false) pass "$s" ;; *) fail "shell $s" ;; esac
}
chk_nginx_2_3_1() {
  ngx_none && return
  local n; n=$(find /etc/nginx \( ! -user root -o ! -group root \) | wc -l)
  [ "$n" -eq 0 ] && pass "all root:root" || fail "$n not root:root"
}
chk_nginx_2_3_2() {
  ngx_none && return
  local n; n=$(find /etc/nginx \( -type d -perm /027 -o -type f -perm /137 \) | wc -l)
  [ "$n" -eq 0 ] && pass "directories 0750, files 0640 or stricter" || fail "$n more permissive"
}
chk_nginx_2_3_3() {
  ngx_none && return
  local p why; p=$(ngx_conf | awk '$1=="pid" {sub(/;$/,"",$2); print $2; exit}')
  why=$(perm_ok "${p:-/run/nginx.pid}" 644 root root) && pass "${p:-/run/nginx.pid}" || fail "$why"
}
chk_nginx_2_4_1() {
  ngx_none && return
  local l; l=$(ss -Hltnp | awk '/"nginx"/ {print $4}' | sort -u | tr '\n' ' ')
  if [[ "${l% }" =~ ^[0-9.]+:8443$ && "$l" != 0.0.0.0:* ]]; then pass "one address, port 8443"; else fail "listens on ${l:-nothing}"; fi
}
chk_nginx_2_4_2() {
  ngx_none && return
  ngx_conf | awk '/^server \{/ {d=0} /^listen .*default_server/ {d=1} d && /^(return 4[0-9][0-9];|ssl_reject_handshake on;)/ {f=1} END {exit !f}' \
    && pass "unknown names refused" || fail "no default server that refuses"
}
chk_nginx_2_4_3() { ngx_none || ngx_time 10 keepalive_timeout; }
chk_nginx_2_4_4() { ngx_none || ngx_time 10 send_timeout; }
chk_nginx_2_5_1() {
  ngx_none && return
  ngx_has '^server_tokens off;' && ! ngx_has '^server_tokens (on|build);' && pass "off" || fail "not off everywhere"
}
chk_nginx_2_5_2() {
  ngx_none && return
  ngx_has '^error_page .*404' && ngx_has '^error_page .*50' && pass "own error pages" || fail "default error pages"
}
chk_nginx_2_5_3() {
  ngx_none && return
  ngx_has '^(root|alias) ' && fail "serves files" || pass "serves no files, only forwards"
}
chk_nginx_2_5_4() {
  ngx_none && return
  ngx_has '^proxy_hide_header X-Powered-By;' && pass "X-Powered-By removed" || fail "X-Powered-By not removed"
}
# Without a log_format of its own, access_log uses "combined": time, address,
# user, request, status, referrer, user agent.
chk_nginx_3_1() {
  ngx_none && return
  ngx_has '^access_log /[^ ;]+( combined)?;' && pass "format combined" || fail "no access_log in format combined"
}
chk_nginx_3_2() {
  ngx_none && return
  ngx_has '^access_log /' && ! ngx_has '^access_log off' && pass "on" || fail "off or missing"
}
chk_nginx_3_3() {
  ngx_none && return
  ngx_has '^error_log /[^ ;]+ (info|debug);' && pass "level info" || fail "no error_log with level info"
}
chk_nginx_3_4() {
  ngx_none && return
  ngx_has '^proxy_set_header X-Forwarded-For \$(remote_addr|proxy_add_x_forwarded_for);' && ngx_has '^proxy_set_header X-Real-IP \$remote_addr;' \
    && pass "client address passed on" || fail "client address not passed on"
}
chk_nginx_4_1_1() {
  ngx_none && return
  local n; n=$(ngx_conf | awk '$1=="listen"' | grep -vc ' ssl')
  [ "$n" -eq 0 ] && pass "no listener without TLS" || fail "$n listener(s) without TLS"
}
chk_nginx_4_1_2() {
  ngx_none && return
  local d=/etc/n8n-sandbox/tls
  openssl verify -CAfile "$d/ca.crt" "$d/server.crt" >/dev/null 2>&1 || { fail "chain does not verify"; return; }
  openssl x509 -in "$d/server.crt" -noout -checkend 2592000 >/dev/null && pass "valid for 30 days or more" || fail "expires within 30 days"
}
chk_nginx_4_1_3() {
  ngx_none && return
  local k why=""; while read -r k; do why+=$(perm_ok "$k" 400 root root || true); done < <(ngx_conf | awk '$1=="ssl_certificate_key" {sub(/;$/,"",$2); print $2}')
  [ -z "$why" ] && pass "0400 root" || fail "$why"
}
# The TLS versions of every server block; "default" for one without a setting.
ngx_protocols() {
  ngx_conf | awk '/^server \{/ {if (s) print p; s=1; p="default"} s && $1=="ssl_protocols" {p=$0; sub(/^[^ ]+ +/,"",p); sub(/;$/,"",p)} END {if (s) print p}' | sort -u | tr '\n' ' '
}
chk_nginx_4_1_4() {
  ngx_none && return
  local p; p=$(ngx_protocols); [ "$p" = "TLSv1.3 " ] && pass "only TLS 1.3" || fail "protocols: ${p:-none}"
}
chk_nginx_4_1_5() {
  ngx_none && return
  local p; p=$(ngx_protocols); [ "$p" = "TLSv1.3 " ] && pass "only the ciphers of TLS 1.3" || fail "protocols: ${p:-none}"
}
chk_nginx_4_1_6() {
  ngx_none && return
  ngx_has '^ssl_dhparam ' && fail "ssl_dhparam set" || pass "no ssl_dhparam"
}
chk_nginx_4_1_8() {
  ngx_none && return
  local h a; h=$(ngx_conf | grep '^add_header Strict-Transport-Security ' | sort -u); a=$(sed -nE 's/.*max-age=([0-9]+).*/\1/p' <<<"$h" | sort -n | head -1)
  [ "${a:-0}" -ge 31536000 ] && ! grep -qv includeSubDomains <<<"$h" && pass "max-age $a, includeSubDomains" || fail "${h:-missing}"
}
chk_nginx_4_1_9() {
  ngx_none && return
  ngx_has '^proxy_ssl_certificate ' && pass "client certificate" || fail "no client certificate for the upstream"
}
chk_nginx_4_1_11() {
  ngx_none && return
  ngx_has '^ssl_session_tickets off;' && fail "session tickets are off" || pass "session tickets are on"
}
chk_nginx_5_1_2() {
  ngx_none && return
  ngx_has '^(if \(\$request_method|limit_except )' && pass "methods limited" || fail "every method"
}
chk_nginx_5_2_1() { ngx_none || ngx_time 20 client_header_timeout client_body_timeout send_timeout; }
chk_nginx_5_2_2() {
  ngx_none && return
  local s; s=$(ngx_conf | awk '$1=="client_max_body_size" {sub(/;$/,"",$2); print $2}' | sort -u | tr '\n' ' ')
  [ "${s% }" = 64m ] && pass "64m" || fail "client_max_body_size ${s:-not set}"
}
chk_nginx_5_2_3() {
  ngx_none && return
  local s; s=$(ngx_conf | awk '$1=="large_client_header_buffers" {print $2, $3}' | sort -u | tr -d ';')
  case "$s" in ""|"4 8k") pass "4 8k" ;; *) fail "$s" ;; esac
}
chk_nginx_5_3_1() {
  ngx_none && return
  ngx_has '^add_header X-Content-Type-Options "?nosniff"? always;' && pass "nosniff" || fail "header missing"
}

# ---------------------------------------------------------------- dispatcher
HELPER=/usr/local/lib/isms/isms_srv_sca.py
KEYS=(1.3.1.2 1.4.1 1.4.2 6.1.2.3 1.6.1 2.3.3.2 5.3.3.4.2 6.2.1.3 6.2.1.4 6.2.3.1 6.2.3.3 6.2.3.4 6.2.3.11 6.2.3.12 6.2.3.13 6.2.3.14 6.2.3.15 6.2.3.16 6.2.3.17 6.2.3.18 6.2.3.19 6.2.3.20 6.2.3.21 6.2.3.22 6.2.3.23 6.2.3.24 6.2.3.25 1.1.1.1 1.1.1.2 1.1.1.3 1.1.1.4 1.1.1.5 1.1.1.8 1.1.1.9 1.1.1.10 1.2.1.10 1.2.1.11 1.2.1.12 1.2.1.13 1.2.1.14 1.2.1.15 1.3.1.4 1.5.1 1.5.3 1.5.4 1.5.5 1.5.6 1.5.7 1.5.8 1.5.9 1.5.10 1.5.11 1.5.12 1.6.4 1.6.9 1.6.11 1.6.12 2.1.16 2.1.22 2.4.1.7 2.4.1.9 2.4.2.1 3.1.2 3.2.1 3.2.2 3.2.3 3.2.4 3.2.5 3.2.6 3.3.1.4 3.3.1.5 3.3.1.6 3.3.1.7 3.3.1.8 3.3.1.9 3.3.1.10 3.3.1.11 3.3.1.12 3.3.1.13 3.3.1.14 3.3.1.15 3.3.1.16 3.3.1.17 3.3.1.18 3.3.1.19 3.3.2.3 3.3.2.4 3.3.2.5 3.3.2.6 3.3.2.7 3.3.2.8 4.1.5 5.1.3 5.1.4 5.4.1.6 5.4.2.5 5.4.2.6 5.4.2.7 5.4.2.8 5.4.3.2 5.4.3.3 6.1.2.6 6.1.3.1 6.2.3.6 6.2.3.10 6.2.3.34 6.3.3 7.1.11 7.1.12 7.2.3 7.2.4 7.2.5 7.2.6 7.2.7 7.2.8 7.2.9 7.2.10 7.2.11 1.5.2 5.1.14 6.1.1.1.4 6.1.1.1.5 6.1.2.4 6.1.2.5 6.1.2.7 5.3.3.2.1 5.3.3.2.2 5.3.3.2.4 5.3.3.2.5 5.3.3.3.1 5.3.3.3.2 5.3.3.3.3 5.4.1.4 5.4.2.4 6.1.1.1.3 6.1.1.1.6 6.1.1.1.7 6.2.3.2 6.2.3.5 6.2.3.7 6.2.3.8 6.2.3.26 6.2.3.27 6.2.3.28 6.2.3.29 6.2.3.30 6.2.3.31 6.2.3.32 6.2.3.33 nginx-1.1.1 nginx-1.2.1 nginx-1.2.2 nginx-2.1.1 nginx-2.2.1 nginx-2.2.2 nginx-2.2.3 nginx-2.3.1 nginx-2.3.2 nginx-2.3.3 nginx-2.4.1 nginx-2.4.2 nginx-2.4.3 nginx-2.4.4 nginx-2.5.1 nginx-2.5.2 nginx-2.5.3 nginx-2.5.4 nginx-3.1 nginx-3.2 nginx-3.3 nginx-3.4 nginx-4.1.1 nginx-4.1.2 nginx-4.1.3 nginx-4.1.4 nginx-4.1.5 nginx-4.1.6 nginx-4.1.8 nginx-4.1.9 nginx-4.1.11 nginx-5.1.2 nginx-5.2.1 nginx-5.2.2 nginx-5.2.3 nginx-5.3.1)

run_one() {
  local fn="chk_${1//[.-]/_}" out
  if declare -F "$fn" >/dev/null; then
    out=$("$fn" 2>/dev/null | head -n1)
  else
    out=$(python3 -I "$HELPER" "$1" 2>/dev/null | head -n1)
  fi
  case "$out" in
    PASS*|FAIL*) echo "$out" ;;
    *) echo "FAIL: check $1 gave no verdict" ;;
  esac
}

case "${1:-}" in
  --all) for k in "${KEYS[@]}" $(python3 -I "$HELPER" --keys); do printf '%s %s\n' "$k" "$(run_one "$k")"; done ;;
  ""|-h|--help) echo "usage: srv-sca <key> | --all" >&2; exit 2 ;;
  *) run_one "$1" ;;
esac
