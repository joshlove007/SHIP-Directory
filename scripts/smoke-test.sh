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
# A release build says which SHIP release it is (SHIP_VERSION, for example 1.6.0), followed by the commit.
if [ -n "${SHIP_VERSION:-}" ]; then
    expect "ship-broker reports version $SHIP_VERSION" "^${SHIP_VERSION//./\\.}([+]|\$)" dx ship-broker version
fi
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

# What SHIP's console, "Connect an app", quick groups and registration do, as the broker's service account.
as_svc() { dsh_i "ldapmodify -H ldaps://$FQDN:636 -D '$SVC' -w \"\$(cat /data/broker/bind-password)\" 2>&1"; }
svc_ok() { local what="$1" out; out="$(as_svc)" || fail "$what: $out"; pass "$what"; }
svc_denied() { local what="$1" out; if out="$(as_svc)"; then fail "$what: the service account was allowed to"; fi; pass "$what"; }

for group in "SHIP Admins" "HomePort Admins" "HomePort Co-Admins" "HomePort Super Users" "HomePort Power Users" "HomePort Users" "HomePort Guests" "SHIP App Readers"; do
    dx samba-tool group show "$group" >/dev/null 2>&1 || fail "the starting group '$group' doesn't exist"
done
pass "the starting groups exist: SHIP Admins and the six HomePort levels"
expect "SHIP App Readers is in OU=SHIP Apps" "^dn: CN=SHIP App Readers,OU=SHIP Apps,$BASE" dx samba-tool group show "SHIP App Readers"
expect "the SHIP Apps OU is at the top of the domain" "^OU=SHIP Apps,$BASE\$" dx samba-tool ou list --full-dn

# A quick group, where SHIP's Quick group box makes it (the Users container).
cat <<LDIF | svc_ok "a quick group can be made in CN=Users"
dn: CN=Book Club,CN=Users,$BASE
changetype: add
objectClass: group
sAMAccountName: Book Club
groupType: -2147483646
LDIF
# ...and groups in OU=Groups, with members, which can be deleted again.
cat <<LDIF | svc_ok "a group can be made in OU=Groups"
dn: CN=Movie Night,OU=Groups,$BASE
changetype: add
objectClass: group
sAMAccountName: Movie Night
groupType: -2147483646
LDIF
cat <<LDIF | svc_ok "members can be added to a group in OU=Groups"
dn: CN=Movie Night,OU=Groups,$BASE
changetype: modify
add: member
member: CN=alice,OU=People,$BASE
LDIF
cat <<LDIF | svc_ok "members can be added to a HomePort group"
dn: CN=HomePort Guests,OU=Groups,$BASE
changetype: modify
add: member
member: CN=alice,OU=People,$BASE
LDIF
cat <<LDIF | svc_ok "a group in OU=Groups can be deleted"
dn: CN=Movie Night,OU=Groups,$BASE
changetype: delete
LDIF

# "Connect an app": a read-only account in SHIP Apps, with a password, enabled, in the readers group.
cat <<LDIF | svc_ok "an app account can be made in OU=SHIP Apps"
dn: CN=App: Test,OU=SHIP Apps,$BASE
changetype: add
objectClass: user
sAMAccountName: app-test
userPrincipalName: app-test@$REALM
displayName: App: Test
userAccountControl: 514
LDIF
unicodepwd_ldif "CN=App: Test,OU=SHIP Apps,$BASE" 'App-Test-Pass-1234!' | svc_ok "the app account gets a password"
cat <<LDIF | svc_ok "the app account is enabled and never expires"
dn: CN=App: Test,OU=SHIP Apps,$BASE
changetype: modify
replace: userAccountControl
userAccountControl: 66048
LDIF
cat <<LDIF | svc_ok "the app account is put in SHIP App Readers"
dn: CN=SHIP App Readers,OU=SHIP Apps,$BASE
changetype: modify
add: member
member: CN=App: Test,OU=SHIP Apps,$BASE
LDIF
dsh "ldapsearch -x -H ldaps://$FQDN:636 -D 'CN=App: Test,OU=SHIP Apps,$BASE' -w 'App-Test-Pass-1234!' -b '$BASE' -s base dn >/dev/null"
pass "the app account can bind"

# Registration: a person made in OU=People, disabled, given a password and then enabled.
cat <<LDIF | svc_ok "a registered person can be made in OU=People"
dn: CN=Reggie Test,OU=People,$BASE
changetype: add
objectClass: user
sAMAccountName: reggie
userPrincipalName: reggie@$REALM
userAccountControl: 514
LDIF
unicodepwd_ldif "CN=Reggie Test,OU=People,$BASE" 'Reggie-Pass-1234!' | svc_ok "the registered person gets a password"
cat <<LDIF | svc_ok "the registered person is enabled"
dn: CN=Reggie Test,OU=People,$BASE
changetype: modify
replace: userAccountControl
userAccountControl: 512
LDIF
dsh "ldapsearch -x -H ldaps://$FQDN:636 -D 'CN=Reggie Test,OU=People,$BASE' -w 'Reggie-Pass-1234!' -b '$BASE' -s base dn >/dev/null"
pass "the registered person can sign in"
cat <<LDIF | svc_ok "a person in OU=People can be deleted"
dn: CN=Reggie Test,OU=People,$BASE
changetype: delete
LDIF

# ...and still nothing beyond those OUs.
cat <<LDIF | svc_denied "the service account can't add anyone to Domain Admins"
dn: CN=Domain Admins,CN=Users,$BASE
changetype: modify
add: member
member: CN=alice,OU=People,$BASE
LDIF
cat <<LDIF | svc_denied "the service account can't delete Domain Admins"
dn: CN=Domain Admins,CN=Users,$BASE
changetype: delete
LDIF
cat <<LDIF | svc_denied "the service account can't make a user in CN=Users"
dn: CN=Sneaky,CN=Users,$BASE
changetype: add
objectClass: user
sAMAccountName: sneaky
LDIF
cat <<LDIF | svc_denied "the service account can't make an OU at the top of the domain"
dn: OU=Elsewhere,$BASE
changetype: add
objectClass: organizationalUnit
LDIF
cat <<LDIF | svc_denied "the service account can't change its own account"
dn: $SVC
changetype: modify
replace: description
description: changed by itself
LDIF
cat <<LDIF | svc_ok "an app account can be deleted"
dn: CN=App: Test,OU=SHIP Apps,$BASE
changetype: delete
LDIF

# People, admins and app accounts.
dx ship-directory add-user bob --admin >/dev/null
expect "add-user --admin puts someone in SHIP Admins" '^bob$' dx samba-tool group listmembers "SHIP Admins"
expect "add-user puts someone in HomePort Users" '^bob$' dx samba-tool group listmembers "HomePort Users"
dx ship-directory add-app-account jellyfin >/dev/null
APP='CN=app-jellyfin,OU=SHIP Apps,'"$BASE"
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

# SHIP refuses to sign in an account inside the OU, or in the group, whose objectGUIDs the broker's policy records. A sign-in
# needs a paired SHIP portal, so this checks what the broker decides by: the record, and that the app account is covered by it.
guid_of() { dx ldbsearch -H /var/lib/samba/private/sam.ldb -s base -b "$1" objectGUID | awk '$1 == "objectGUID:" { print $2 }'; }
recorded() { dx jq -r ".AppAccounts.$1 // empty" /data/broker/policy.json; }
forget_recorded() { dsh "jq 'del(.AppAccounts)' /data/broker/policy.json > /tmp/policy && cat /tmp/policy > /data/broker/policy.json"; }
OU_ID="$(guid_of "OU=SHIP Apps,$BASE")"
GROUP_ID="$(guid_of "CN=SHIP App Readers,OU=SHIP Apps,$BASE")"
[ -n "$OU_ID" ] && [ -n "$GROUP_ID" ] || fail "couldn't read the objectGUIDs of the SHIP Apps OU and group"
[ "$(recorded Ou)" = "$OU_ID" ] && [ "$(recorded Group)" = "$GROUP_ID" ] || fail "policy.json doesn't record the SHIP Apps OU and group: $(dx cat /data/broker/policy.json)"
pass "the first policy.json records the SHIP Apps OU and group by objectGUID"
expect "the app account is in the recorded readers group" '^app-jellyfin$' dx samba-tool group listmembers "SHIP App Readers"

# Samba's other services run inside, but only 389 and 636 are published in this profile.
[ "$(docker port "$NAME" | cut -d' ' -f1 | sort -u | wc -l)" = "2" ] || fail "more or fewer than two ports are published"
pass "only two ports are published"

# A restart keeps everything, including the certificate authority.
fingerprint() { dx openssl x509 -in /data/tls/ca.pem -noout -fingerprint -sha256; }
before="$(fingerprint)"
forget_recorded # A volume from before the section was written gets it on the next start.
docker restart "$NAME" >/dev/null
wait_healthy "$NAME"
[ "$(fingerprint)" = "$before" ] || fail "the certificate authority changed across a restart"
pass "the certificate authority survives a restart"
dx samba-tool user show alice >/dev/null || fail "alice is gone after a restart"
dx samba-tool user show bob >/dev/null || fail "bob is gone after a restart"
pass "the accounts survive a restart"
[ "$(recorded Ou)" = "$OU_ID" ] && [ "$(recorded Group)" = "$GROUP_ID" ] || fail "a policy.json without AppAccounts didn't get it back on start"
pass "an existing policy.json gets the AppAccounts section added"
made="$(docker logs "$NAME" 2>&1 | grep -c 'First start: making the domain' || true)"
[ "$made" = "1" ] || fail "the domain was made $made times, not once"
pass "the domain was only made once"

# The same names, made again by someone else, are not the container's, so they aren't recorded.
dx samba-tool ou delete "OU=SHIP Apps,$BASE" --force-subtree-delete >/dev/null
dx samba-tool ou create "OU=SHIP Apps,$BASE" >/dev/null
dx samba-tool group add "SHIP App Readers" --groupou="OU=SHIP Apps" >/dev/null
forget_recorded
docker restart "$NAME" >/dev/null
wait_healthy "$NAME"
[ -z "$(recorded Ou)" ] && [ -z "$(recorded Group)" ] || fail "an OU and group made again by hand were recorded"
docker logs "$NAME" 2>&1 | grep "Didn't record which OU and group" >/dev/null || fail "no warning that the OU and group weren't recorded"
pass "an OU and group recreated by name are not recorded"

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
