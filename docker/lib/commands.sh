# The container's main loop and the commands for people. Sourced by ship-directory.
# shellcheck shell=bash

usage() {
    cat <<'TEXT'
ship-directory: the SHIP Directory container.

Use these with:  docker exec ship-directory ship-directory <command>

  info                          Where the directory is and what apps need to connect to it
  add-user <name> [--admin]     Make a person (--admin: they can use SHIP's admin console too)
  add-app-account <name>        Make a read-only account an app uses to look people up
  set-password <name>           Give an account a new random password (they must change it at next sign-in)
  health                        What the container's health check runs

To pair with SHIP, use the command from SHIP's setup page:
  docker exec ship-directory ship-broker enroll <token>
TEXT
}

# ---------------------------------------------------------------------------------------------------------------------
# The main loop

check_realm_matches() {
    local existing
    existing="$(awk -F= '$1 ~ /^[[:space:]]*realm[[:space:]]*$/ { gsub(/[[:space:]]/, "", $2); print toupper($2); exit }' /etc/samba/smb.conf)"
    if [ -n "$existing" ] && [ "$existing" != "$REALM_UPPER" ]; then
        die "This volume holds the domain $existing, but SD_REALM says $REALM_UPPER. A domain's name can't change: set SD_REALM back to $(lower "$existing"), or use a new volume for a new domain."
    fi
}

hosts_entry() {
    local ip
    ip="$(detect_ip)"
    ip="${ip:-127.0.0.1}"
    if ! grep -qF " $FQDN" /etc/hosts; then
        printf '%s %s %s\n' "$ip" "$FQDN" "$SD_HOSTNAME" >> /etc/hosts
    fi
}

describe_profile() {
    if [ "$SD_PROFILE" = "dc" ]; then
        log "Profile: full domain controller. DNS, Kerberos, SMB and the rest are served on $(detect_ip). Windows PCs can join $REALM_UPPER once they use this address for DNS."
        if [ -z "${SD_HOST_IP:-}" ] && [ "$(detect_ip)" = "" ]; then
            warn "No IP address found for this container; the full domain controller needs one of its own (see compose.full-dc.yaml)."
        fi
    else
        log "Profile: directory for apps. Publish only 389 and 636; there's no DNS, Kerberos or SMB for the outside, and no domain join."
    fi
}

run_main() {
    load_settings
    [ "$(id -u)" = "0" ] || die "The container must start as root; it runs Samba as root and the SHIP broker as its own user."
    log "SHIP Directory $(cat "$SHARE_DIR/version" 2>/dev/null || echo dev), broker from SHIP $(head -c 12 "$SHARE_DIR/ship-commit.txt" 2>/dev/null || echo unknown)."
    mkdir -p "$DATA" "$SECRETS_DIR" "$BROKER_DIR"
    chmod 700 "$SECRETS_DIR"

    link_samba_dirs
    hosts_entry
    setup_tls
    if is_provisioned; then
        check_realm_matches
    else
        provision_domain
    fi
    write_samba_settings
    ensure_structure
    first_user
    write_broker_settings
    describe_profile

    local samba_pid broker_pid
    log "Starting Samba."
    samba -i &
    samba_pid=$!
    trap 'log "Stopping."; kill "$samba_pid" ${broker_pid:+"$broker_pid"} 2>/dev/null || true; wait; exit 0' TERM INT

    if ! wait_for_ldap; then
        die "Samba's LDAP didn't answer within 90 seconds. Look above for why."
    fi
    log "The directory is up: ldaps://$FQDN:636 (base $BASE_DN)."
    if [ ! -s "$BROKER_DIR/broker.json" ]; then
        log "Not paired with SHIP yet: take the command from SHIP's setup page and run:  docker exec ship-directory ship-broker enroll <token>"
    fi

    log "Starting the SHIP broker."
    ship-broker run &
    broker_pid=$!

    local status=0
    wait -n "$samba_pid" "$broker_pid" || status=$?
    if ! kill -0 "$samba_pid" 2>/dev/null; then
        log "Samba stopped (status $status), so the container stops."
    else
        log "The SHIP broker stopped (status $status), so the container stops and restarts."
    fi
    kill "$samba_pid" "$broker_pid" 2>/dev/null || true
    wait || true
    # Even a clean stop of either one means the directory isn't whole, so the container must not look like it finished.
    [ "$status" -ne 0 ] || status=1
    exit "$status"
}

# ---------------------------------------------------------------------------------------------------------------------
# The health check: Samba answers LDAP, LDAPS has a certificate clients will accept, and the broker is running.

health_check() {
    load_settings
    local out
    out="$(ldapsearch -x -H ldap://127.0.0.1:389 -s base -b "" namingContexts 2>/dev/null || true)"
    [[ "$out" == *"namingContexts:"* ]] || { echo "Samba's LDAP isn't answering on 389."; exit 1; }
    out="$(timeout 10 openssl s_client -connect 127.0.0.1:636 -servername "$FQDN" -CAfile "$TLS_DIR/ca.pem" -verify_return_error </dev/null 2>/dev/null || true)"
    [[ "$out" == *"Verify return code: 0"* ]] || { echo "LDAPS on 636 doesn't present a certificate that $TLS_DIR/ca.pem trusts."; exit 1; }
    pgrep -f '/opt/ship-broker/ship-broker' >/dev/null || { echo "The SHIP broker isn't running."; exit 1; }
    echo "healthy"
}

# ---------------------------------------------------------------------------------------------------------------------
# Commands for people

need_running_domain() {
    is_provisioned || die "The directory isn't set up yet. Wait for the container to finish starting."
}

show_info() {
    load_settings
    need_running_domain
    cat <<TEXT
Directory:   $REALM_UPPER ($SD_DOMAIN), profile: $SD_PROFILE
Server:      $FQDN  (LDAPS port 636; LDAP with StartTLS on port 389)
Base DN:     $BASE_DN
People:      $PEOPLE_DN
Groups:      $ADMIN_GROUP and the six HomePort groups (Admins, Co-Admins, Super Users, Power Users, Users, Guests)
App accounts: $APPS_DN
CA to trust: $TLS_DIR/ca.pem   (copy it out with: docker cp ship-directory:$TLS_DIR/ca.pem .)

An app's settings:
  LDAP URL:    ldaps://<this server's address>:636   (the address must be one of the certificate's names: SD_LDAPS_NAMES)
  Base DN:     $BASE_DN
  Bind DN:     the one add-app-account prints
  User filter: (&(objectClass=user)(sAMAccountName=%s))
  Group filter: (&(objectClass=group)(member=%s))
TEXT
}

check_name() {
    printf '%s' "$1" | grep -Eq '^[a-z][a-z0-9._-]{0,19}$' || die "A name is up to 20 lower case letters, digits, dots and dashes, starting with a letter (like alice or jellyfin)."
}

add_user_command() {
    load_settings
    need_running_domain
    local name="${1:-}" admin=no
    [ -n "$name" ] || die "Usage: ship-directory add-user <name> [--admin]"
    shift
    [ "${1:-}" = "--admin" ] && admin=yes
    check_name "$name"
    create_person "$name" "$admin"
    log "Created $name$([ "$admin" = yes ] && echo ' (SHIP admin)'). Their first password is in $SECRETS_DIR/users/$name.password:"
    log "  docker exec ship-directory cat $SECRETS_DIR/users/$name.password"
    log "They must change it the first time they sign in."
}

add_app_account_command() {
    load_settings
    need_running_domain
    local app="${1:-}" account password
    [ -n "$app" ] || die "Usage: ship-directory add-app-account <app name>, for example: add-app-account jellyfin"
    check_name "$app"
    account="app-$app"
    user_exists "$account" && die "There's already an account called $account."
    password="$(gen_password)"
    samba-tool user create "$account" "$password" --userou="OU=SHIP Apps" \
        --description="Read-only account for $app (managed by ship-directory)" >/dev/null
    samba-tool user setexpiry "$account" --noexpiry >/dev/null
    samba-tool group addmembers "$APPS_GROUP" "$account" >/dev/null
    write_secret "$SECRETS_DIR/apps/$app.password" "$password"
    unset password
    cat <<TEXT
Created the read-only account for $app.

  Bind DN:   CN=$account,$APPS_DN
  Password:  in $SECRETS_DIR/apps/$app.password   (docker exec ship-directory cat $SECRETS_DIR/apps/$app.password)
  Base DN:   $BASE_DN
  URL:       ldaps://<this server's address>:636

It can read the directory like any signed-in person can and can't change anyone else's account. It never expires and can't use SHIP.
TEXT
}

set_password_command() {
    load_settings
    need_running_domain
    local name="${1:-}" password
    [ -n "$name" ] || die "Usage: ship-directory set-password <name>"
    check_name "$name"
    user_exists "$name" || die "There's no account called $name."
    [ "$name" = "$BIND_USER" ] && die "The broker's own account is managed by the container."
    password="$(gen_password)"
    samba-tool user setpassword "$name" --newpassword="$password" --must-change-at-next-login >/dev/null
    write_secret "$SECRETS_DIR/users/$name.password" "$password"
    unset password
    log "$name has a new password in $SECRETS_DIR/users/$name.password; they must change it at next sign-in."
}
