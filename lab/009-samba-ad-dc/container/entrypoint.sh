#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Provision on first start, then run the DC in the foreground.
set -eu
if [ ! -e /var/lib/samba/private/sam.ldb ]; then
  mkdir -p /var/lib/samba/private
  rm -f /etc/samba/smb.conf
  # shellcheck disable=SC2086
  samba-tool domain provision --realm="$REALM" --domain="$WORKGROUP" --server-role=dc \
    --dns-backend=SAMBA_INTERNAL --adminpass="$(cat /run/secrets/adminpass)" \
    --option="dns forwarder = $FORWARDER" \
    ${RPC_PORTS:+--option="rpc server dynamic port range = $RPC_PORTS"} ${PROVISION_ARGS:-}
fi
cp /var/lib/samba/private/krb5.conf /etc/krb5.conf
exec samba --foreground --no-process-group --debug-stdout
