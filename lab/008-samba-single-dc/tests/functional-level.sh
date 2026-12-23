#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# On a DC built by the role: raise the domain from the default level (2008 R2) to 2016.
set -euo pipefail
level() { samba-tool domain level show | sed -n 's/^\(Domain\|Lowest\) function level.*: /  \1: /p'; }
echo "before:"; level
samba-tool domain level raise --domain-level=2016 --forest-level=2016 2>&1 | tail -1 || true
sed -i '/^\[global\]/a\	ad dc functional level = 2016' /etc/samba/smb.conf
freehold-dc restart
echo "schema: $(ldbsearch -H /var/lib/samba/private/sam.ldb -b "CN=Schema,CN=Configuration,$(ldbsearch -H /var/lib/samba/private/sam.ldb -s base -b '' '(objectClass=*)' rootDomainNamingContext | sed -n 's/^rootDomainNamingContext: //p')" -s base objectVersion | grep objectVersion)"
samba-tool domain functionalprep --function-level=2016 2>&1 | tail -2
samba-tool domain level raise --domain-level=2016 --forest-level=2016 2>&1 | tail -2
echo "after:"; level
samba-tool dbcheck --cross-ncs | tail -1
