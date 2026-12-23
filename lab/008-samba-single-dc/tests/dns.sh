#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2034
# On a DC: behaviour of the DNS server behind it.   dns.sh LABEL
set -uo pipefail
R=$(testparm -s --parameter-name=realm 2>/dev/null); R=${R,,} ME=$(hostname -s).$R
q() { dig +time=3 +tries=1 @127.0.0.1 "$@"; }
st() { q "$@" | grep -oE 'status: [A-Z]+|timed out' | head -1 | sed 's/status: //'; }
row() { printf '  %-58s %s\n' "$1" "$2"; }
latency() { python3 - "$1" "$2" <<'P'
import socket, statistics, struct, sys, time
name, n = sys.argv[1], int(sys.argv[2])
q = b"".join(bytes([len(x)]) + x.encode() for x in name.split(".")) + b"\0" + struct.pack(">HH", 1, 1)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3); s.connect(("127.0.0.1", 53)); t = []
for i in range(n):
    a = time.perf_counter(); s.send(struct.pack(">HHHHHH", i, 256, 1, 0, 0, 0) + q); s.recv(4096); t.append(time.perf_counter() - a)
print(f"median {statistics.median(t) * 1000:.2f} ms, slowest {max(t) * 1000:.1f} ms")
P
}
echo "== $1"
row "a domain name" "$(st "$ME" A)"
row "SRV record of the domain" "$(st "_ldap._tcp.dc._msdcs.$R" SRV)"
row "a name that does not exist, in the domain" "$(st "nope.$R" A)"
row "a name that does not exist, on the internet" "$(st nope.debian.org A)"
row "the same, asked directly at the forwarder" "$(dig +time=3 +tries=1 @10.80.0.1 nope.debian.org A | grep -oE 'status: [A-Z]+' | sed 's/status: //')"
row "a large answer over TCP" "$(q +tcp org DNSKEY +dnssec | grep -oE 'status: [A-Z]+|timed out' | head -1), $(q +tcp org DNSKEY +dnssec +short | wc -l) records"
row "a bad DNSSEC signature (dnssec-failed.org)" "$(st dnssec-failed.org A)"
row "lookup of a domain name, 1000 times" "$(latency "$ME" 1000)"
q deb.debian.org A >/dev/null
row "the same internet name, 200 times" "$(latency deb.debian.org 200)"
kinit -k -t /var/lib/samba/private/secrets.keytab "$(hostname -s | tr '[:lower:]' '[:upper:]')\$" 2>/dev/null
printf 'server 127.0.0.1\nupdate delete lab-%s.%s A\nupdate add lab-%s.%s 300 A 10.80.0.99\nsend\n' "$1" "$R" "$1" "$R" >/tmp/u
row "unsigned dynamic update" "$(nsupdate /tmp/u 2>&1 | tail -1)"
sed -i "s/127.0.0.1/$ME/" /tmp/u
row "signed dynamic update (Kerberos)" "$(nsupdate -g /tmp/u 2>&1 | tail -1 | grep . || q +short "lab-$1.$R" A)"
row "zone transfer to anyone" "$(q "$R" AXFR | grep -oE 'Transfer failed|XFR size.*' | head -1)"
s=$(date +%s%N); systemctl restart samba-ad-dc; for _ in $(seq 200); do [ "$(dig +short +time=1 +tries=1 @127.0.0.1 "$ME" A 2>/dev/null)" ] && break; sleep 0.1; done
row "DNS away while Samba restarts" "$(awk -v a="$s" -v b="$(date +%s%N)" 'BEGIN{printf "%.1f s", (b-a)/1e9}')"
row "memory of the DNS server" "$(for p in $(ss -Hlunp 'sport = :53' | grep -oE 'pid=[0-9]+' | sort -u | cut -d= -f2); do awk '/^Pss:/{s+=$2} END{print s}' "/proc/$p/smaps_rollup"; done | awk '{s+=$1} END{printf "%d MB", s/1024}')"
row "listening on port 53" "$(ss -Hlunp 'sport = :53' | grep -oE '\("[^"]*' | sort -u | tr -d '("' | tr '\n' ' ')"
# Leave the DC ready: LDAP comes up after DNS.
for _ in $(seq 100); do [ -n "$(ss -Hltn 'sport = :3269')" ] && break; sleep 0.2; done
