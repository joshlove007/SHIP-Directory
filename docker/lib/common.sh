# Shared by every ship-directory command: logging, settings from the environment, and the names derived from them.
# shellcheck shell=bash disable=SC2034

DATA=/data
SAMBA_DATA="$DATA/samba"
TLS_DIR="$DATA/tls"
SECRETS_DIR="$DATA/secrets"
BROKER_DIR="$DATA/broker"
SHARE_DIR=/usr/share/ship-directory
STRUCTURE_VERSION=2

log() { printf '%s [ship-directory] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
warn() { log "WARNING: $*" >&2; }
die() { log "ERROR: $*" >&2; exit 1; }

# A password with upper and lower case letters, digits and a symbol, so Samba's complexity rule always accepts it.
gen_password() { printf '%sAa1-' "$(openssl rand -hex 14)"; }

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

# The settings, with their defaults. Everything is optional: start the container and it works.
load_settings() {
    SD_PROFILE="$(lower "${SD_PROFILE:-apps}")"
    case "$SD_PROFILE" in
        apps | dc) ;;
        *) die "SD_PROFILE must be 'apps' (directory for apps, the default) or 'dc' (full domain controller), not '$SD_PROFILE'." ;;
    esac

    SD_REALM="$(lower "${SD_REALM:-home.lan}")"
    if ! printf '%s' "$SD_REALM" | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'; then
        die "SD_REALM must be a DNS name with at least two parts, like home.lan or ad.example.com (got '$SD_REALM')."
    fi

    SD_HOSTNAME="$(lower "${SD_HOSTNAME:-dc1}")"
    if ! printf '%s' "$SD_HOSTNAME" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,13}[a-z0-9])?$'; then
        die "SD_HOSTNAME must be a short computer name of up to 15 letters, digits and dashes (got '$SD_HOSTNAME')."
    fi

    if [ -z "${SD_DOMAIN:-}" ]; then
        SD_DOMAIN="$(printf '%s' "${SD_REALM%%.*}" | tr -cd '[:alnum:]' | cut -c1-15)"
    fi
    SD_DOMAIN="$(upper "$SD_DOMAIN")"
    if ! printf '%s' "$SD_DOMAIN" | grep -Eq '^[A-Z0-9][A-Z0-9-]{0,14}$'; then
        die "SD_DOMAIN (the short, NetBIOS name) must be up to 15 letters and digits (got '$SD_DOMAIN')."
    fi
    if [ "$SD_DOMAIN" = "$(upper "$SD_HOSTNAME")" ]; then
        die "SD_DOMAIN and SD_HOSTNAME can't be the same name ($SD_DOMAIN). Set SD_DOMAIN to something else."
    fi

    REALM_UPPER="$(upper "$SD_REALM")"
    FQDN="$SD_HOSTNAME.$SD_REALM"
    BASE_DN="$(printf '%s' "$SD_REALM" | awk -F. '{ for (i = 1; i <= NF; i++) printf "%sDC=%s", (i > 1 ? "," : ""), $i }')"
    PEOPLE_DN="OU=People,$BASE_DN"
    GROUPS_DN="OU=Groups,$BASE_DN"
    SERVICES_DN="OU=Service Accounts,$BASE_DN"
    # Where SHIP's "Connect an app" page puts read-only app accounts, and their group. SHIP refuses to sign anyone in from here.
    APPS_DN="OU=SHIP Apps,$BASE_DN"
    APPS_GROUP="SHIP App Readers"
    BIND_USER="svc-ship"
    BIND_DN="CN=$BIND_USER,$SERVICES_DN"
    ADMIN_GROUP="${SD_SHIP_ADMIN_GROUP:-SHIP Admins}"
    SD_ALLOW_PLAIN_LDAP_BIND="$(lower "${SD_ALLOW_PLAIN_LDAP_BIND:-false}")"
}

# The container's own address, for the full domain controller profile (and for the log).
detect_ip() {
    if [ -n "${SD_HOST_IP:-}" ]; then
        printf '%s' "$SD_HOST_IP"
        return
    fi
    ip -4 -o addr show scope global 2>/dev/null | awk '{ sub("/.*", "", $4); print $4; exit }'
}

# Where Samba's DNS sends names it doesn't own (the internet): the setting, else the container's resolver, else Cloudflare.
detect_forwarder() {
    if [ -n "${SD_DNS_FORWARDER:-}" ]; then
        printf '%s' "$SD_DNS_FORWARDER"
        return
    fi
    local first
    first="$(awk '$1 == "nameserver" { print $2; exit }' /etc/resolv.conf 2>/dev/null || true)"
    printf '%s' "${first:-1.1.1.1}"
}

# samba-tool and the LDAP tools talk to the database on disk and to this server; both need the names and the CA.
use_tls_env() {
    export LDAPTLS_CACERT="$TLS_DIR/ca.pem"
    export LDAPTLS_REQCERT=demand
}

in_samba_tool() { samba-tool "$@" --configfile=/etc/samba/smb.conf; }

group_exists() { samba-tool group show "$1" >/dev/null 2>&1; }
user_exists() { samba-tool user show "$1" >/dev/null 2>&1; }
ou_exists() { ldbsearch -H /var/lib/samba/private/sam.ldb -s base -b "$1" dn 2>/dev/null | grep -q '^dn:'; }

ensure_ou() {
    local relative="$1"
    if ! ou_exists "$relative,$BASE_DN"; then
        samba-tool ou create "$relative,$BASE_DN" >/dev/null
        log "Created $relative"
    fi
}

ensure_group() {
    local name="$1" description="$2" ou="${3:-OU=Groups}"
    if ! group_exists "$name"; then
        samba-tool group add "$name" --groupou="$ou" --description="$description" >/dev/null
        log "Created the group $name"
    fi
}

# Writes a secret to a file only root can read, without ever putting it on a command line of its own.
write_secret() {
    local path="$1" value="$2"
    mkdir -p "$(dirname "$path")"
    (umask 077 && printf '%s\n' "$value" > "$path")
    chmod 600 "$path"
}

read_secret() { head -n 1 "$1" | tr -d '\r\n'; }
