# Certificates for LDAPS (and the broker): provided by you, or made here and kept in /data/tls.
# shellcheck shell=bash

# Names the certificate must be valid for: the directory's own name, localhost, and whatever SD_LDAPS_NAMES adds
# (the address apps use to reach it, such as nas.lan or 192.168.1.10), comma separated.
certificate_names() {
    local names="$FQDN,$SD_HOSTNAME,localhost,${SD_LDAPS_NAMES:-}" name out="" seen=","
    local IFS=','
    for name in $names; do
        name="$(printf '%s' "$name" | tr -d '[:space:]')"
        [ -z "$name" ] && continue
        case "$seen" in *",$name,"*) continue ;; esac
        seen="$seen$name,"
        out="$out$name,"
    done
    printf '%s' "${out%,}"
}

# subjectAltName entries for those names: IP addresses as IP:, everything else as DNS:.
alt_names() {
    local name out="" index=0
    local IFS=','
    for name in $1; do
        if printf '%s' "$name" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$|^[0-9A-Fa-f:]+:[0-9A-Fa-f:]*$'; then
            out="$out,IP:$name"
        else
            out="$out,DNS:$name"
        fi
        index=$((index + 1))
    done
    printf '%s' "${out#,}"
}

setup_tls() {
    mkdir -p "$TLS_DIR"
    chmod 755 "$TLS_DIR"

    # Your own certificate: used as it is, never replaced. The CA file is what apps and the broker trust.
    if [ -n "${SD_TLS_CERT_FILE:-}" ] || [ -n "${SD_TLS_KEY_FILE:-}" ] || [ -n "${SD_TLS_CA_FILE:-}" ]; then
        [ -r "${SD_TLS_CERT_FILE:-}" ] && [ -r "${SD_TLS_KEY_FILE:-}" ] && [ -r "${SD_TLS_CA_FILE:-}" ] \
            || die "To use your own certificate set all three of SD_TLS_CERT_FILE, SD_TLS_KEY_FILE and SD_TLS_CA_FILE to readable files."
        openssl x509 -in "$SD_TLS_CERT_FILE" -noout -checkend 0 >/dev/null || die "The certificate in SD_TLS_CERT_FILE has expired."
        install -m 0644 "$SD_TLS_CERT_FILE" "$TLS_DIR/cert.pem"
        install -m 0600 "$SD_TLS_KEY_FILE" "$TLS_DIR/key.pem"
        install -m 0644 "$SD_TLS_CA_FILE" "$TLS_DIR/ca.pem"
        log "Using the certificate you provided ($(openssl x509 -in "$TLS_DIR/cert.pem" -noout -subject | sed 's/^subject= *//'))."
        return
    fi

    local names wanted
    names="$(certificate_names)"
    wanted="$names"

    # A CA of our own, made once and kept, so apps that trusted it keep trusting every certificate it signs later.
    if [ ! -s "$TLS_DIR/ca.pem" ] || [ ! -s "$TLS_DIR/ca.key" ]; then
        log "Making a certificate authority for this directory (valid ten years)."
        (
            umask 077
            openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
                -subj "/O=SHIP Directory/CN=SHIP Directory CA ($SD_REALM)" \
                -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
                -addext "keyUsage=critical,keyCertSign,cRLSign" \
                -keyout "$TLS_DIR/ca.key" -out "$TLS_DIR/ca.pem" 2>/dev/null
        )
        chmod 644 "$TLS_DIR/ca.pem"
        chmod 600 "$TLS_DIR/ca.key"
        rm -f "$TLS_DIR/cert.pem" "$TLS_DIR/key.pem" "$TLS_DIR/names"
    fi

    # A server certificate for the names above, made again when the names change or it is about to expire.
    if [ -s "$TLS_DIR/cert.pem" ] && [ -s "$TLS_DIR/key.pem" ] && [ "$(cat "$TLS_DIR/names" 2>/dev/null)" = "$wanted" ] \
        && openssl x509 -in "$TLS_DIR/cert.pem" -noout -checkend $((30 * 86400)) >/dev/null 2>&1; then
        return
    fi

    log "Making the LDAPS certificate for: $wanted"
    local work
    work="$(mktemp -d)"
    (
        umask 077
        openssl req -new -newkey rsa:3072 -nodes -sha256 -subj "/O=SHIP Directory/CN=$FQDN" \
            -keyout "$work/key.pem" -out "$work/cert.csr" 2>/dev/null
        printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=%s\n' \
            "$(alt_names "$wanted")" > "$work/ext.cnf"
        openssl x509 -req -sha256 -days 825 -in "$work/cert.csr" -CA "$TLS_DIR/ca.pem" -CAkey "$TLS_DIR/ca.key" \
            -CAcreateserial -CAserial "$work/ca.srl" -extfile "$work/ext.cnf" -out "$work/cert.pem" 2>/dev/null
    )
    install -m 0600 "$work/key.pem" "$TLS_DIR/key.pem"
    install -m 0644 "$work/cert.pem" "$TLS_DIR/cert.pem"
    printf '%s' "$wanted" > "$TLS_DIR/names"
    rm -rf "$work"
}
