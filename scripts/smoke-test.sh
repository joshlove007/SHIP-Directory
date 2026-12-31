#!/usr/bin/env bash
# Starts the image for real and checks what the README promises. Usage: scripts/smoke-test.sh <image>
set -Eeuo pipefail

IMAGE="${1:?Usage: smoke-test.sh <image>}"
NAME=ship-directory-smoke
NAME2=ship-directory-smoke-dc
VOL=ship-directory-smoke-data
REALM=smoke.lan
BASE="DC=smoke,DC=lan"
FQDN="dc1.$REALM"

cleanup() {
    docker rm -f "$NAME" "$NAME2" >/dev/null 2>&1 || true
    docker volume rm "$VOL" >/dev/null 2>&1 || true
}
on_exit() {
    local status=$?
    if [ "$status" -ne 0 ]; then
        echo "::group::container log ($NAME)"
        docker logs "$NAME" 2>&1 | tail -n 200 || true
        echo "::endgroup::"
        echo "::group::container log ($NAME2)"
        docker logs "$NAME2" 2>&1 | tail -n 100 || true
        echo "::endgroup::"
    fi
    cleanup
    exit "$status"
}
trap on_exit EXIT
cleanup

pass() { echo "ok - $*"; }
fail() { echo "NOT OK - $*" >&2; exit 1; }
# expect "what" "extended regex the output must match" command...   (a command that fails, or output without a match, fails the run)
expect() {
    local what="$1" pattern="$2" out
    shift 2
    out="$("$@" 2>&1)" || fail "$what: the command failed: $out"
    grep -qE -- "$pattern" <<<"$out" || fail "$what: expected /$pattern/ in: $out"
    pass "$what"
}
dx() { docker exec -e LDAPTLS_CACERT=/data/tls/ca.pem -e LDAPTLS_REQCERT=demand "$NAME" "$@"; }
# Runs a shell snippet in the container (so passwords stay inside it).
dsh() { docker exec -e LDAPTLS_CACERT=/data/tls/ca.pem -e LDAPTLS_REQCERT=demand "$NAME" bash -c "$1"; }

dsh_i() { docker exec -i -e LDAPTLS_CACERT=/data/tls/ca.pem -e LDAPTLS_REQCERT=demand "$NAME" bash -c "$1"; }

# An LDIF that sets a password the way SHIP does: unicodePwd, in quotes, as UTF-16LE.
unicodepwd_ldif() {
    printf 'dn: %s
changetype: modify
replace: unicodePwd
unicodePwd:: %s
' "$1" "$(printf '"%s"' "$2" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)"
}

wait_healthy() {
    local name="$1" limit="${2:-300}" i status
    for ((i = 0; i < limit; i += 3)); do
        status="$(docker inspect -f '{{.State.Health.Status}}' "$name" 2>/dev/null || echo missing)"
        [ "$status" = "healthy" ] && return 0
        [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null || echo false)" = "true" ] || fail "$name stopped before it was healthy"
        sleep 3
    done
    fail "$name wasn't healthy within ${limit}s (last status: $status)"
}

echo "== Directory for apps (default profile)"
docker run -d --name "$NAME" --hostname dc1 -e SD_REALM="$REALM" -e SD_FIRST_USER=alice -e SD_LDAPS_NAMES=localhost \
    -p 18389:389 -p 18636:636 -v "$VOL:/data" "$IMAGE" >/dev/null
wait_healthy "$NAME"
pass "healthy after first start"

# The broker and the tools are the ones in the image.
expect "ship-broker runs" '.' dx ship-broker version
expect "ship-broker check signs in to the directory over LDAPS" '^OK:' dx ship-broker check

# LDAPS with the CA we made, by the name apps will use.
expect "LDAPS answers with a certificate its CA vouches for" "namingContexts: $BASE" dx ldapsearch -x -H "ldaps://$FQDN:636" -s base -b "" namingContexts
expect "StartTLS on 389 works" "namingContexts: $BASE" dx ldapsearch -x -ZZ -H "ldap://$FQDN:389" -s base -b "" namingContexts
if dsh "ldapsearch -x -H ldap://$FQDN:389 -D 'CN=svc-ship,OU=Service Accounts,$BASE' -w \"\$(cat /data/broker/bind-password)\" -b '$BASE' -s base dn" >/dev/null 2>&1; then
    fail "a simple bind over plain LDAP was accepted"
fi
pass "a simple bind over plain LDAP is refused"

# The broker's service account, and what SHIP reads about a person.
SVC='CN=svc-ship,OU=Service Accounts,'"$BASE"
dsh "ldapsearch -x -H ldaps://$FQDN:636 -D '$SVC' -w \"\$(cat /data/broker/bind-password)\" -b '$BASE' '(sAMAccountName=alice)' \
    objectGUID objectSid userAccountControl pwdLastSet accountExpires msDS-User-Account-Control-Computed memberOf lockoutTime" > /tmp/alice.ldif 2>/tmp/alice.err     || { cat /tmp/alice.ldif /tmp/alice.err; fail "the service account couldn't search for a person"; }
for attribute in objectGUID objectSid userAccountControl pwdLastSet accountExpires 'msDS-User-Account-Control-Computed' memberOf; do
    grep -qi "^$attribute::\? " /tmp/alice.ldif || { cat /tmp/alice.ldif; fail "the service account can't read $attribute of a person"; }
done
pass "the service account reads the attributes SHIP needs (objectGUID, objectSid, userAccountControl, pwdLastSet, accountExpires, computed flags, memberOf)"
grep -q 'memberOf: CN=SHIP Admins' /tmp/alice.ldif || fail "the first user isn't in SHIP Admins"
pass "the first user is in SHIP Admins"
rm -f /tmp/alice.ldif
# tokenGroups is only answered for one entry at a time (a base search); without the Windows Authorization Access Group SHIP asks
# for nested groups with a search instead, so this is informational.
groups_out="$(dsh "ldapsearch -x -H ldaps://$FQDN:636 -D '$SVC' -w \"\$(cat /data/broker/bind-password)\" -b 'CN=alice,OU=People,$BASE' -s base tokenGroups" 2>&1 || true)"
if grep -q '^tokenGroups' <<<"$groups_out"; then
    echo "info - the service account can read tokenGroups"
else
    echo "info - the service account can't read tokenGroups (SHIP uses a nested-group search instead)"
fi

# Set a password the way SHIP does, with unicodePwd over LDAPS, as the service account.
if ! unicodepwd_ldif "CN=alice,OU=People,$BASE" 'Reset-Pass-1234!' | dsh_i "ldapmodify -H ldaps://$FQDN:636 -D '$SVC' -w \"\$(cat /data/broker/bind-password)\" 2>&1"; then
    echo "--- the rights on OU=People:"
    dx samba-tool dsacl get --objectdn="OU=People,$BASE" || true
    echo "--- the rights on alice:"
    dx samba-tool dsacl get --objectdn="CN=alice,OU=People,$BASE" || true
    fail "the service account couldn't set a password"
fi
pass "the service account sets a password through unicodePwd over LDAPS"
dsh "ldapsearch -x -H ldaps://$FQDN:636 -D 'CN=alice,OU=People,$BASE' -w 'Reset-Pass-1234!' -b '$BASE' -s base dn >/dev/null"
pass "the person can sign in with it"

# ...and nothing beyond ordinary people.
if unicodepwd_ldif "CN=Administrator,CN=Users,$BASE" 'Hijacked-Pass-1!' | dsh_i "ldapmodify -H ldaps://$FQDN:636 -D '$SVC' -w \"\$(cat /data/broker/bind-password)\" >/dev/null 2>&1"; then
    fail "the broker's service account could reset the Administrator's password"
fi
pass "the service account can't reset the Administrator's password"

# People, admins and app accounts.
dx ship-directory add-user bob --admin >/dev/null
expect "add-user --admin puts someone in SHIP Admins" '^bob$' dx samba-tool group listmembers "SHIP Admins"
expect "add-user puts someone in HomePort Users" '^bob$' dx samba-tool group listmembers "HomePort Users"
dx ship-directory add-app-account jellyfin >/dev/null
APP='CN=app-jellyfin,OU=Service Accounts,'"$BASE"
dsh "ldapsearch -x -H ldaps://$FQDN:636 -D '$APP' -w \"\$(cat /data/secrets/apps/jellyfin.password)\" -b '$BASE' '(sAMAccountName=bob)' mail sAMAccountName | grep -q 'sAMAccountName: bob'"
pass "an app account can read people"
if printf 'dn: CN=bob,OU=People,%s
changetype: modify
replace: description
description: changed by an app
' "$BASE"     | dsh_i "ldapmodify -H ldaps://$FQDN:636 -D '$APP' -w \"\$(cat /data/secrets/apps/jellyfin.password)\" >/dev/null 2>&1"; then
    fail "an app account could change someone else's account"
fi
pass "an app account can't change anyone else's account"

# Samba's other services run inside, but only 389 and 636 are published in this profile.
[ "$(docker port "$NAME" | cut -d' ' -f1 | sort -u | wc -l)" = "2" ] || fail "more or fewer than two ports are published"
pass "only two ports are published"

# A restart keeps everything, including the certificate authority.
fingerprint() { dx openssl x509 -in /data/tls/ca.pem -noout -fingerprint -sha256; }
before="$(fingerprint)"
docker restart "$NAME" >/dev/null
wait_healthy "$NAME"
[ "$(fingerprint)" = "$before" ] || fail "the certificate authority changed across a restart"
pass "the certificate authority survives a restart"
dx samba-tool user show alice >/dev/null || fail "alice is gone after a restart"
dx samba-tool user show bob >/dev/null || fail "bob is gone after a restart"
pass "the accounts survive a restart"
made="$(docker logs "$NAME" 2>&1 | grep -c 'First start: making the domain' || true)"
[ "$made" = "1" ] || fail "the domain was made $made times, not once"
pass "the domain was only made once"

# A domain's name can't change under it.
docker stop "$NAME" >/dev/null
if output="$(docker run --rm -v "$VOL:/data" -e SD_REALM=other.lan "$IMAGE" 2>&1)"; then
    fail "the container started with a different realm on the same volume"
fi
expect "a different realm on the same volume is refused with a reason" "name can't change" echo "$output"
docker rm -f "$NAME" >/dev/null

echo "== Full domain controller profile (without a macvlan network, only to see its services answer)"
docker run -d --name "$NAME2" --hostname dc1 -e SD_REALM=smoke2.lan -e SD_PROFILE=dc "$IMAGE" >/dev/null
wait_healthy "$NAME2"
expect "DNS answers for the domain's SRV records" 'dc1.smoke2.lan' docker exec "$NAME2" dig @127.0.0.1 -t SRV _ldap._tcp.smoke2.lan +short
expect "SMB shares SYSVOL" 'sysvol' docker exec "$NAME2" smbclient -L 127.0.0.1 -N
expect "Kerberos and the global catalog listen" ':88 ' docker exec "$NAME2" ss -ltn
expect "the global catalog listens on 3268" ':3268 ' docker exec "$NAME2" ss -ltn

echo "All checks passed."
