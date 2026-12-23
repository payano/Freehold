#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC1091,SC2016,SC2154,SC2329  # lib.sh sets failed; quoted commands expand on the VM; functions run through expect
# Bad desired state is stopped before any host is contacted; services are switched off and on (beta1 only).
. "$(dirname "$0")/lib.sh"
S=$I/customers/beta/state.yml
cp "$S" /work/beta-state.good
fetch_root
logins() { on beta1 'journalctl -q -t sshd-session -t sshd | grep -c "Accepted publickey"'; }
# refused NAME TEXT: site.yml must fail in validation, naming TEXT, without logging in on beta1
refused() {
  local out rc=0 before after; before=$(logins)
  out=$(play site.yml --limit customer_beta) || rc=$?
  after=$(logins)
  grep -m1 -oE "[^\"\\]*$2[^\"\\]*" <<<"$out" | sed 's/^/    /'
  # One login is this function's own second look.
  if [ "$rc" != 0 ] && grep -qF "$2" <<<"$out" && [ $((after - before)) = 1 ]; then echo "PASS refused, and beta1 was not contacted: $1"
  else echo "FAIL $1 (exit code $rc, logins $before -> $after)"; failed=1; fi
  cp /work/beta-state.good "$S"
}
sed -i 's/acme_email: .*/acme_email: "not an address"/' "$S"; refused "a setting that breaks its schema" "does not match"
sed -i 's/^  whoami:/  whoamii:/' "$S"; refused "an unknown service" "no such service definition"
printf '  openssh:\n    enabled: false\n' >>"$S"; refused "switching off a native base component" "cannot be switched off"
sed -i 's/hosts: \[beta1\]/hosts: [alfa1]/' "$S"; refused "another customer's host" "is not in group customer_beta"
echo "# a value that looks like a template is data"
cat >/work/template-line <<'Y'
    settings: {display_name: "{{ lookup('pipe', 'touch /work/pwned') }} %h $HOME 'q'"}
Y
sed -i '/^  whoami:/r /work/template-line' "$S"
expect ok "apply it" play site.yml --limit customer_beta
arrived() { https whoami.beta.lab.test / | tr -d '\r' | grep -xF "Name: {{ lookup('pipe', 'touch /work/pwned') }} %h \$HOME 'q'"; }
expect ok "the text arrives unchanged" arrived
expect fail "and was not executed" test -e /work/pwned
cp /work/beta-state.good "$S"
echo "# switch whoami off and on"
expect ok "it answers before" bash -c "$(declare -f https); https whoami.beta.lab.test / | grep Hostname"
before=$(svc beta1 podman inspect --format '{{.Id}}' proxy-caddy)
sed -i '/^  whoami:/,/hosts/ s/enabled: true/enabled: false/' "$S"
expect ok "off" play site.yml --limit customer_beta
expect fail "the route is gone" https whoami.beta.lab.test /
expect fail "the container is gone" svc beta1 podman container exists whoami-app
expect ok "a second run changes nothing" unchanged site.yml --limit customer_beta
cp /work/beta-state.good "$S"
expect ok "on again" play site.yml --limit customer_beta
expect ok "it answers" wait_for https whoami.beta.lab.test /
expect ok "the proxy was not restarted" test "$before" = "$(svc beta1 podman inspect --format '{{.Id}}' proxy-caddy)"
echo "# the proxy itself off and on (its sockets must be released)"
sed -i 's/enabled: true/enabled: false/' "$S"
expect ok "everything off" play site.yml --limit customer_beta
expect fail "nothing listens on the proxy's ports" on beta1 'ss -Hltn "sport = :8443" | grep .'
expect fail "the optional native component is stopped" on beta1 systemctl is-active prometheus-node-exporter
expect fail "and its firewall port closed" on beta1 'nft list ruleset | grep 9100'
expect ok "the proxy's volume is kept" svc beta1 podman volume exists proxy-data
cp /work/beta-state.good "$S"
expect ok "everything on" play site.yml --limit customer_beta
expect ok "it answers" wait_for https whoami.beta.lab.test /
expect ok "a second run changes nothing" unchanged site.yml --limit customer_beta
exit "$failed"
