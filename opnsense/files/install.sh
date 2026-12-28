#!/bin/sh
# Runs as root on the firewall, started by isms.yml: install.sh check|install
# Compares or installs the files next to it, then writes a summary.
set -eu
PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin
mode=$1

# isms.yml shows only marked lines. The inner run does the work.
if [ "${2-}" != inner ]; then
    { if /bin/sh "$0" "$mode" inner; then echo "done"; else echo "failed with exit code $?"; fi; } 2>&1 | sed 's/^/isms> /'
    exit 0
fi
cd "$(dirname "$0")"

root=/usr/local/opnsense
python=/usr/local/bin/python3
log=/var/log/isms/summary.log
script=$root/scripts/isms/isms_opn_summary.py
action=$root/service/conf/actions.d/actions_isms.conf
templates=$root/service/templates/OPNsense/Auth
ssh=/usr/local/etc/ssh

[ -e "$root/version/core" ] || { echo "this is not an OPNsense" >&2; exit 1; }
"$python" -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' isms_opn_summary.py

# put <source> <target> <mode>: true if the target was (or would be) changed
put() {
    if cmp -s "$1" "$2"; then
        echo "unchanged: $2"
        [ "$mode" = check ] || { chown root:wheel "$2"; chmod "$3" "$2"; }
        return 1
    fi
    echo "changed: $2"
    if [ "$mode" = check ]; then
        diff -u "$2" "$1" || true
    else
        install -m "$3" -o root -g wheel "$1" "$2" || exit 1 # set -e is off inside "if put"
    fi
}

[ "$mode" = check ] || install -d -m 0755 -o root -g wheel "${script%/*}" "$templates/+TARGETS.D"
run=no
if put isms_opn_summary.py "$script" 0750; then run=yes; fi
if put actions_isms.conf "$action" 0644; then
    [ "$mode" = check ] || /usr/sbin/service configd restart
fi

# SSH warning banner. A broken configuration would lock everyone out, so it is
# checked first. SIGHUP keeps open sessions.
reload=no
if put ssh-banner.txt "$ssh/isms-banner.txt" 0644; then reload=yes; fi
if put ssh-banner.conf "$ssh/sshd_config.d/isms-banner.conf" 0644; then reload=yes; fi
if [ "$mode" = install ] && [ "$reload" = yes ]; then
    if ! /usr/local/sbin/sshd -t; then
        rm -f "$ssh/sshd_config.d/isms-banner.conf"
        echo "sshd rejects the banner, removed it again" >&2
        exit 1
    fi
    kill -HUP "$(cat /var/run/sshd.pid)"
fi

# Message after the login: an overlay of OPNsense's own template, which would
# otherwise write its default text at every boot.
reload=no
if put motd.isms "$templates/motd.isms" 0644; then reload=yes; fi
if put isms.TARGET "$templates/+TARGETS.D/isms.TARGET" 0644; then reload=yes; fi
if [ "$mode" = install ]; then
    if [ "$reload" = yes ]; then /usr/local/sbin/configctl template reload OPNsense/Auth; fi
    grep -qF "$(head -n 1 motd.isms)" /var/run/motd || { echo "/var/run/motd does not show the message" >&2; exit 1; }
fi

# Directly, not through configd: a failure then shows its message.
if [ "$mode" = install ] && [ "$run" = yes ]; then "$script"; fi
if [ -s "$log" ]; then
    echo "last summary: $(tail -n 1 "$log" | grep -oE '"(script_version|generated_at)": ?[^,}]+' | tr '\n' ' ')"
elif [ "$mode" = install ]; then
    echo "no summary in $log" >&2
    exit 1
fi
