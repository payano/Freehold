#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run the protocol tests from the client:  check.sh native|host|macvlan|bridge
set -euo pipefail
cd "$(dirname "$0")"
case ${1:?usage: check.sh native|host|macvlan|bridge} in
  native) a=(10.78.0.11 native.lab.test NATIVE) h=dc-native ca=/var/lib/samba/private/tls/ca.pem ;;
  host|bridge) a=(10.78.0.12 ct.lab.test CT) h=dc-ct ca=/srv/samba-dc-$1/lib/private/tls/ca.pem ;;
  macvlan) a=(10.78.0.13 ct.lab.test CT) h=dc-ct ca=/srv/samba-dc-macvlan/lib/private/tls/ca.pem ;;
esac
# LDAPS and GC TLS are verified against the CA Samba generated at provisioning.
./lab.sh ssh "$h" "cat $ca" | ./lab.sh ssh client 'cat >/root/dc-ca.pem'
docker exec freehold-lab-009 cat /work/adminpass | ./lab.sh ssh client /root/tests/check-dc.sh "${a[@]}"
