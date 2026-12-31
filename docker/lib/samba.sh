# Provisioning and configuring Samba AD: the first start makes the domain, every start brings its settings up to date.
# shellcheck shell=bash

SAMBA_INCLUDE=/etc/samba/ship-directory.conf

# /etc/samba and /var/lib/samba live on the volume, so the domain survives the container being replaced.
link_samba_dirs() {
    mkdir -p "$SAMBA_DATA/etc" "$SAMBA_DATA/lib"
    chmod 755 "$SAMBA_DATA" "$SAMBA_DATA/etc"
    local pair target source
    for pair in "/etc/samba:$SAMBA_DATA/etc" "/var/lib/samba:$SAMBA_DATA/lib"; do
        source="${pair%%:*}"
        target="${pair#*:}"
        if [ ! -L "$source" ]; then
            # The package's own files are only defaults; on a fresh volume keep the useful ones, never over what's there.
            if [ -z "$(ls -A "$target" 2>/dev/null)" ] && [ -d "$source" ]; then
                cp -a "$source/." "$target/" 2>/dev/null || true
            fi
            rm -rf "$source"
            ln -s "$target" "$source"
        fi
    done
    mkdir -p /run/samba /var/cache/samba
}

is_provisioned() { [ -s /var/lib/samba/private/sam.ldb ] && grep -q '^\[sysvol\]' /etc/samba/smb.conf 2>/dev/null; }

provision_domain() {
    local admin_password forwarder host_ip
    host_ip="$(detect_ip)"
    if [ -n "${SD_ADMIN_PASSWORD_FILE:-}" ]; then
        [ -r "$SD_ADMIN_PASSWORD_FILE" ] || die "SD_ADMIN_PASSWORD_FILE ($SD_ADMIN_PASSWORD_FILE) can't be read."
        admin_password="$(read_secret "$SD_ADMIN_PASSWORD_FILE")"
        [ -n "$admin_password" ] || die "SD_ADMIN_PASSWORD_FILE is empty."
    else
        admin_password="$(gen_password)"
    fi
    write_secret "$SECRETS_DIR/administrator.password" "$admin_password"
    forwarder="$(detect_forwarder)"

    log "First start: making the domain $REALM_UPPER (NetBIOS name $SD_DOMAIN). This takes a minute."
    # NT ACLs go in the user.NTACL extended attribute instead of security.NTACL, which a container without CAP_SYS_ADMIN may not write.
    # An unfinished earlier attempt would make samba-tool refuse: start clean (nothing in a failed first run is worth keeping).
    rm -f /etc/samba/smb.conf
    rm -rf /var/lib/samba/private /var/lib/samba/sysvol
    mkdir -p /var/lib/samba
    samba-tool domain provision \
        --realm="$REALM_UPPER" --domain="$SD_DOMAIN" --server-role=dc \
        --dns-backend=SAMBA_INTERNAL --option="dns forwarder = $forwarder" \
        --use-rfc2307 --option="acl_xattr:security_acl_name = user.NTACL" --host-name="$SD_HOSTNAME" ${host_ip:+--host-ip="$host_ip"} --adminpass="$admin_password" >/dev/null
    unset admin_password

    # Our own settings (certificate, LDAP binds) are kept in a file we rewrite on every start, included from the generated one.
    sed -i "0,/^\[sysvol\]/s||\tinclude = $SAMBA_INCLUDE\n\n[sysvol]|" /etc/samba/smb.conf
    grep -q "include = $SAMBA_INCLUDE" /etc/samba/smb.conf || die "Couldn't add the include line to smb.conf."
    log "The domain is made. The Administrator's password is in $SECRETS_DIR/administrator.password."
}

# Settings that follow the container's environment, rewritten on every start.
write_samba_settings() {
    local strong=yes
    if [ "$SD_ALLOW_PLAIN_LDAP_BIND" = "true" ]; then
        strong=no
        warn "SD_ALLOW_PLAIN_LDAP_BIND is on: apps may sign in over plain LDAP on port 389, sending passwords unencrypted. Use it only on a network you trust."
    fi
    {
        printf '# Written by ship-directory on every start. Change the environment, not this file.\n'
        printf '\ttls enabled = yes\n'
        printf '\ttls keyfile = %s/key.pem\n' "$TLS_DIR"
        printf '\ttls certfile = %s/cert.pem\n' "$TLS_DIR"
        printf '\ttls cafile = %s/ca.pem\n' "$TLS_DIR"
        printf '\tldap server require strong auth = %s\n' "$strong"
        # The full domain controller profile needs an IP the clients can reach; samba picks the container's own.
        printf '\tdns forwarder = %s\n' "$(detect_forwarder)"
        printf '\tlog level = 1\n'
    } > "$SAMBA_INCLUDE"

    # Kerberos for the tools in this container.
    if [ -r /var/lib/samba/private/krb5.conf ]; then
        install -m 0644 /var/lib/samba/private/krb5.conf /etc/krb5.conf
    fi
}

# The OUs, groups and service account a home lab starts with. Safe to run again.
ensure_structure() {
    local marker="$SAMBA_DATA/structure-version"
    if [ "$(cat "$marker" 2>/dev/null || true)" = "$STRUCTURE_VERSION" ]; then
        return
    fi

    log "Setting up the home lab structure: People, Groups, SHIP Apps and Service Accounts, with the groups HomePort uses."
    ensure_ou "OU=People"
    ensure_ou "OU=Groups"
    ensure_ou "OU=SHIP Apps"
    ensure_ou "OU=Service Accounts"
    ensure_group "$ADMIN_GROUP" "People who can use SHIP's admin console"
    # The six levels HomePort can link to a group, as SHIP's Home mode suggests them.
    ensure_group "HomePort Admins" "Run HomePort: everything, including its settings and users."
    ensure_group "HomePort Co-Admins" "Help run HomePort, with less than an Admin."
    ensure_group "HomePort Super Users" "Trusted members of the household, with more than a Power User."
    ensure_group "HomePort Power Users" "Members who get more than everyday access."
    ensure_group "HomePort Users" "Everyday members of the household."
    ensure_group "HomePort Guests" "Visitors, with the least access."
    # The group SHIP's "Connect an app" page puts every read-only app account in. SHIP refuses to sign in anyone in it.
    ensure_group "$APPS_GROUP" "Every read-only app account SHIP made. Use it in an app's LDAP filter to limit who can bind." "OU=SHIP Apps"

    if ! user_exists "$BIND_USER"; then
        local password
        password="$(gen_password)"
        samba-tool user create "$BIND_USER" "$password" --userou="OU=Service Accounts" \
            --description="The SHIP broker's service account (managed by ship-directory)" >/dev/null
        samba-tool user setexpiry "$BIND_USER" --noexpiry >/dev/null
        write_secret "$BROKER_DIR/bind-password" "$password"
        unset password
        log "Created the service account $BIND_USER for the broker."
    fi
    delegate_to_broker
    printf '%s' "$STRUCTURE_VERSION" > "$marker"
}

# What the broker's service account may do, and only that. Everything SHIP's console, "Connect an app", quick groups and
# self-registration do goes through this one account, so it needs exactly:
#   in OU=People, OU=Groups and OU=SHIP Apps: create and delete users and groups, reset passwords, change their attributes
#   (the profile, lockout and enabled state) and, on groups, their members;
#   in CN=Users: create groups (SHIP's "Quick group" makes them there), and nothing else.
# It can't touch the Administrator, Domain Admins, other groups there, or anything else. (Not Account Operators: Samba has no
# AdminSDHolder, so that group could reset the Administrator's password too.)
delegate_to_broker() {
    local sid ou rights
    local user_class=bf967aba-0de6-11d0-a285-00aa003049e2 group_class=bf967a9c-0de6-11d0-a285-00aa003049e2
    local reset_password=00299570-246d-11d0-a768-00aa006e0529
    sid="$(samba-tool user show "$BIND_USER" | awk '$1 == "objectSid:" { print $2; exit }')"
    [ -n "$sid" ] || die "Couldn't read the SID of $BIND_USER to delegate rights to it."
    rights="(OA;CI;CCDC;$user_class;;$sid)(OA;CI;CCDC;$group_class;;$sid)"
    rights="$rights(OA;CIIO;CR;$reset_password;$user_class;$sid)(OA;CIIO;WP;;$user_class;$sid)(OA;CIIO;WP;;$group_class;$sid)"
    for ou in "$PEOPLE_DN" "$GROUPS_DN" "$APPS_DN"; do
        samba-tool dsacl set --objectdn="$ou" --sddl="$rights" >/dev/null
    done
    samba-tool dsacl set --objectdn="CN=Users,$BASE_DN" --sddl="(OA;;CC;$group_class;;$sid)" >/dev/null
    log "Delegated to $BIND_USER: users and groups in People, Groups and SHIP Apps, and new groups in CN=Users. Nothing else."
}

# A person with the home lab's groups. Used for the first user and by `ship-directory add-user`.
create_person() {
    local name="$1" admin="$2" password
    user_exists "$name" && die "There's already an account called $name."
    password="$(gen_password)"
    samba-tool user create "$name" "$password" --userou="OU=People" --must-change-at-next-login >/dev/null
    samba-tool group addmembers "HomePort Users" "$name" >/dev/null
    if [ "$admin" = "yes" ]; then
        samba-tool group addmembers "$ADMIN_GROUP" "$name" >/dev/null
        samba-tool group addmembers "HomePort Admins" "$name" >/dev/null
    fi
    write_secret "$SECRETS_DIR/users/$name.password" "$password"
    unset password
}

first_user() {
    [ -n "${SD_FIRST_USER:-}" ] || return 0
    local marker="$SAMBA_DATA/first-user-done"
    [ -e "$marker" ] && return 0
    if ! printf '%s' "$SD_FIRST_USER" | grep -Eq '^[a-z][a-z0-9._-]{0,19}$'; then
        die "SD_FIRST_USER must be a lower case name of up to 20 letters, digits, dots and dashes, like alice (got '$SD_FIRST_USER')."
    fi
    if user_exists "$SD_FIRST_USER"; then
        log "The account $SD_FIRST_USER already exists, so it's left as it is."
    else
        create_person "$SD_FIRST_USER" yes
        log "Created $SD_FIRST_USER (SHIP admin). Their first password is in $SECRETS_DIR/users/$SD_FIRST_USER.password and must be changed at first sign-in."
    fi
    touch "$marker"
}

# One attribute of one object, straight from the database; nothing when the object isn't there.
object_attribute() {
    ldbsearch -H /var/lib/samba/private/sam.ldb -s base -b "$1" "$2" 2>/dev/null | awk -v name="$2:" '$1 == name && !found { print $2; found = 1 }' || true
}

# An LDAP time such as 20260101120000.0Z, as seconds.
ldap_time_seconds() { date -u -d "${1:0:4}-${1:4:2}-${1:6:2} ${1:8:2}:${1:10:2}:${1:12:2}" +%s; }

# The objectGUIDs of the SHIP Apps OU and the readers group, as JSON, but only when they are the ones this container made. Names
# alone would take whatever someone made under them later. So the OU must carry the rights delegate_to_broker put on it (an
# OU made again doesn't), and the group must have been made with it, in the same first setup (a group made again wasn't).
app_accounts_section() {
    local group_dn="CN=$APPS_GROUP,$APPS_DN" sid rights ou group ou_made group_made gap
    sid="$(samba-tool user show "$BIND_USER" 2>/dev/null | awk '$1 == "objectSid:" && !found { print $2; found = 1 }')" || return 1
    rights="$(samba-tool dsacl get --objectdn="$APPS_DN" 2>/dev/null)" || return 1
    [ -n "$sid" ] && grep -qiF "(OA;CI;CCDC;bf967aba-0de6-11d0-a285-00aa003049e2;;$sid)" <<<"$rights" || return 1
    ou="$(object_attribute "$APPS_DN" objectGUID)"
    group="$(object_attribute "$group_dn" objectGUID)"
    ou_made="$(object_attribute "$APPS_DN" whenCreated)"
    group_made="$(object_attribute "$group_dn" whenCreated)"
    [ -n "$ou" ] && [ -n "$group" ] && [ -n "$ou_made" ] && [ -n "$group_made" ] || return 1
    gap=$(($(ldap_time_seconds "$group_made") - $(ldap_time_seconds "$ou_made")))
    [ "${gap#-}" -le 300 ] || return 1
    printf '{ "Ou": "%s", "Group": "%s" }' "$ou" "$group"
}

# SHIP refuses to sign in app accounts by the objectGUIDs in policy.json's AppAccounts section, never by name, so the container
# writes them for the OU and group it made. A section that is already there is left alone.
record_app_accounts() {
    local policy="$BROKER_DIR/policy.json" section
    if jq -e 'keys | map(ascii_downcase) | index("appaccounts")' "$policy" >/dev/null 2>&1; then
        return 0
    fi
    if ! section="$(app_accounts_section)"; then
        warn "Didn't record which OU and group hold the app accounts: OU=SHIP Apps and '$APPS_GROUP' aren't the ones this container made. SHIP won't refuse app accounts at sign-in until their objectGUIDs are in the AppAccounts section of $policy."
        return 0
    fi
    if jq --argjson accounts "$section" '. + { AppAccounts: $accounts }' "$policy" > "$policy.new"; then
        mv "$policy.new" "$policy"
        log "Recorded the SHIP Apps OU and '$APPS_GROUP' in policy.json, so SHIP refuses to sign app accounts in."
    else
        rm -f "$policy.new"
        warn "Couldn't add the AppAccounts section to $policy (is it valid JSON?). SHIP won't refuse app accounts at sign-in until it's there."
    fi
}

# The broker's connection settings, rewritten on every start (they follow the names above); its policy is only seeded once.
write_broker_settings() {
    mkdir -p "$BROKER_DIR"
    cat > "$BROKER_DIR/ldap.json" <<JSON
{
  "flavor": "Samba",
  "server": "$FQDN",
  "security": "Ldaps",
  "baseDn": "$BASE_DN",
  "bindDn": "$BIND_DN",
  "caCertificateFile": "$TLS_DIR/ca.pem"
}
JSON
    if [ ! -e "$BROKER_DIR/policy.json" ]; then
        local issuer=""
        if [ -n "${SD_SHIP_PUBLIC_URL:-}" ]; then
            issuer=$(printf ',\n  "OidcClients": { "Issuer": "%s" }' "${SD_SHIP_PUBLIC_URL%/}")
        fi
        cat > "$BROKER_DIR/policy.json" <<JSON
{
  "Admin": { "Group": "$ADMIN_GROUP" },
  "DirectLdap": {
    "AdminOus": [ "$PEOPLE_DN", "$GROUPS_DN", "$APPS_DN" ],
    "ProtectedGroups": [ "Domain Admins" ]
  }$issuer
}
JSON
        log "Wrote a first policy.json: members of '$ADMIN_GROUP' are SHIP admins, and the console can change accounts and groups in People, Groups and SHIP Apps."
    fi
    record_app_accounts
    # The broker runs as its own user; the folder and everything in it are only its own.
    chown -R ship-broker:ship-broker "$BROKER_DIR"
    chmod 700 "$BROKER_DIR"
    find "$BROKER_DIR" -type f -exec chmod 600 {} +
}

wait_for_ldap() {
    local out
    for _ in $(seq 1 90); do
        out="$(ldapsearch -x -H ldap://127.0.0.1:389 -s base -b "" namingContexts 2>/dev/null || true)"
        if [[ "$out" == *"namingContexts:"* ]]; then
            return 0
        fi
        sleep 1
    done
    return 1
}
