#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# On the client: test every protocol a domain member needs against one DC.
# shellcheck disable=SC2016,SC2086
#   check-dc.sh DC_IP REALM WORKGROUP   (administrator password on stdin)
set -uo pipefail
IP=$1 REALM=${2,,} WG=$3
read -r PASS
T=$(mktemp -d); trap 'rm -rf "$T"; rm -f /tmp/ntp_pass' EXIT
export KRB5CCNAME=FILE:$T/cc KRB5_CONFIG=$T/krb5.conf
fails=0
ok() { printf '  ok    %-34s %s\n' "$1" "$2"; }
t() { # name, expected regex, command
  local name=$1 want=$2 out; shift 2
  out=$(timeout 40 bash -c "$*" 2>&1); local hit; hit=$(grep -Em1 -- "$want" <<<"$out")
  if [ -n "$hit" ]; then ok "$name" "$(cut -c1-110 <<<"$hit" | sed 's/^[[:space:]]*//')"
  else hit=$(grep -Em1 'ERROR|NT_STATUS|Denied|failed|refused' <<<"$out" || tail -1 <<<"$out")
    printf '  FAIL  %-34s %s\n' "$name" "$(cut -c1-160 <<<"$hit")"; fails=$((fails+1)); fi
}
printf 'nameserver %s\nsearch %s\n' "$IP" "$REALM" >/etc/resolv.conf
cat >"$T/krb5.conf" <<K
[libdefaults]
  default_realm = ${REALM^^}
  dns_lookup_kdc = true
  dns_lookup_realm = false
  rdns = false
K
printf '[global]\n  realm = %s\n  workgroup = %s\n  security = ads\n  private dir = %s\n  lock directory = %s\n  state directory = %s\n  cache directory = %s\n  netbios name = LABPC\n' \
  "${REALM^^}" "$WG" "$T" "$T" "$T" "$T" >"$T/smb.conf"
# $K and $S stay unquoted on purpose: word lists of options.
export K="--use-kerberos=required --use-krb5-ccache=$T/cc"
export REALM IP PASS T S="--configfile=$T/smb.conf"
echo "== $REALM at $IP"
DC=$(dig +short +time=3 +tries=1 "_ldap._tcp.dc._msdcs.$REALM" SRV | awk '{print $4}' | sed 's/\.$//'); export DC
t "DNS SRV (udp 53)" "389 .*$REALM" 'dig +short _ldap._tcp.dc._msdcs.$REALM SRV'
t "DNS SRV (tcp 53)" "88 .*$REALM" 'dig +tcp +short _kerberos._tcp.$REALM SRV'
t "DNS: DC's address is reachable" "^${IP//./\\.}\$" 'dig +short $DC A'
t "DNS forwarding" '^[0-9.]+$' 'dig +short deb.debian.org A'
t "Kerberos AS (udp 88)" 'Default principal' 'echo "$PASS" | kinit Administrator && klist'
sed 's/^\[libdefaults\]/&\n  udp_preference_limit = 1/' "$T/krb5.conf" >"$T/krb5-tcp.conf"
t "Kerberos AS+TGS (tcp 88)" 'kvno = ' 'export KRB5_CONFIG=$T/krb5-tcp.conf; echo "$PASS" | kinit Administrator && kvno cifs/$DC'
t "LDAP (389, Kerberos sealed)" '^dn: CN=Administrator' 'ldapsearch -LLL -Q -N -Y GSSAPI -H ldap://$DC -b "DC=${REALM//./,DC=}" sAMAccountName=Administrator dn'
t "LDAP plain bind refused" 'Strong\(er\) auth' 'ldapwhoami -x -H ldap://$DC -D Administrator@$REALM -w "$PASS"'
t "LDAPS (636)" '^u:.*Administrator' 'LDAPTLS_CACERT=/root/dc-ca.pem ldapwhoami -x -H ldaps://$DC -D Administrator@$REALM -w "$PASS"'
t "Global Catalog (3268)" '^dn: CN=Administrator' 'ldapsearch -LLL -Q -N -Y GSSAPI -H ldap://$DC:3268 -b "" sAMAccountName=Administrator dn'
t "Global Catalog TLS (3269)" '^u:.*Administrator' 'LDAPTLS_CACERT=/root/dc-ca.pem ldapwhoami -x -H ldaps://$DC:3269 -D Administrator@$REALM -w "$PASS"'
t "CLDAP DC locator (udp 389)" 'Is a GC of the forest: *yes|Is the closest DC: *yes' 'net ads lookup -S $DC $S'
t "SMB SYSVOL (445, Kerberos)" 'Policies' 'smbclient $K //$DC/sysvol -c "cd $REALM; ls" $S'
t "SMB SYSVOL ACL" 'Domain Admins|Administrators' 'smbcacls $K //$DC/sysvol $REALM/Policies $S'
t "RPC endpoint mapper (135)" '^4[0-9]{4}|^5[0-9]{4}|^6[0-9]{4}' 'python3 /root/tests/epm.py $DC'
t "RPC DRSUAPI on dynamic port" 'DSA object GUID' 'samba-tool drs showrepl $DC $K $S'
t "Join a computer" 'Joined .LABPC' 'net ads join $K -S $DC $S'
t "Machine account works" 'Join is OK' 'net ads testjoin -S $DC $S'
t "Secure dynamic DNS update" '10.78.0.77' 'printf "server %s\nupdate delete labpc.%s A\nupdate add labpc.%s 300 A 10.78.0.77\nsend\n" $DC $REALM $REALM | nsupdate -g; dig +short labpc.$REALM A'
t "Create a GPO (writes SYSVOL)" "GPO 'lab-[0-9]+' created" 'samba-tool gpo create lab-$RANDOM -H ldap://$DC $K $S'
U=u$RANDOM; export U
t "Create a user" 'created successfully|added successfully' 'samba-tool user create $U "First-$PASS" -H ldap://$DC $K $S; samba-tool domain passwordsettings set --min-pwd-age=0 -H ldap://$DC $K $S >/dev/null'
t "Password change (kpasswd 464)" 'Password changed' 'printf "%s\n%s\n%s\n" "First-$PASS" "Second-$PASS" "Second-$PASS" | kpasswd $U'
timeout 40 samba-tool computer create LABNTP -H "ldap://$DC" $K "$S" >/dev/null 2>&1
timeout 40 samba-tool user setpassword 'LABNTP$' --newpassword="Ntp-$PASS" -H "ldap://$DC" $K "$S" >/dev/null 2>&1
RID=$(timeout 40 ldapsearch -LLL -Q -N -Y GSSAPI -H "ldap://$DC" -b "DC=${REALM//./,DC=}" 'sAMAccountName=LABNTP$' objectSid 2>/dev/null | awk '/^objectSid::/{print $2}' | base64 -d | tail -c4 | od -An -tu4 | tr -d ' '); export RID
t "Signed NTP (udp 123, MS-SNTP)" 'signature verified' 'echo "Ntp-$PASS" | python3 /root/tests/ntp_signed.py $IP $RID'
timeout 40 net ads leave $K -S "$DC" "$S" >/dev/null 2>&1
echo "== $REALM: $fails failed"
