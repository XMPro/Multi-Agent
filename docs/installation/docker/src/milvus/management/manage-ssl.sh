#!/bin/bash
# =================================================================
# Milvus SSL Certificate Management Script (Linux)
#
# Works on the layout install.sh creates:
#   tls/         ca.pem, ca.key, server.pem, server.key, client.pem, client.key
#                (mounted into Milvus at /milvus/tls, nginx at /etc/nginx/ssl, Attu at /app/tls)
#   user.yaml    Milvus TLS: common.security.tlsMode and the tls: block
#   nginx.conf   generated from management/templates/nginx-http.conf or nginx-https.conf
#   .env         ENABLE_SSL, SSL_DOMAIN and Attu's ATTU_*_PATH cert paths
#
# Usage: ./manage-ssl.sh {generate|install-ca|enable|disable|status|renew} [options]
#   --domain NAME      certificate domain (default: SSL_DOMAIN in .env, else localhost)
#   --days N           server and client certificate validity (default: 365)
#   --ca FILE --cert FILE --key FILE    for install-ca (all required)
#   --force            replace existing certificates (they are backed up first)
# =================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; GRAY='\033[0;37m'; NC='\033[0m'
print_color() { echo -e "${1}${@:2}${NC}"; }

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
TLS_DIR="$ROOT/tls"; ENV_FILE="$ROOT/.env"; USER_YAML="$ROOT/user.yaml"; NGINX_CONF="$ROOT/nginx.conf"
TEMPLATE_DIR="$SCRIPT_DIR/templates"
cd "$ROOT"

COMMAND="${1:-}"; [ $# -gt 0 ] && shift
DOMAIN=""; DAYS=365; CA_FILE=""; CERT_FILE=""; KEY_FILE=""; FORCE=false
while [ $# -gt 0 ]; do
    case "$1" in
        --domain) DOMAIN="$2"; shift 2 ;;
        --days) DAYS="$2"; shift 2 ;;
        --ca) CA_FILE="$2"; shift 2 ;;
        --cert) CERT_FILE="$2"; shift 2 ;;
        --key) KEY_FILE="$2"; shift 2 ;;
        --force) FORCE=true; shift ;;
        *) print_color "$RED" "Unknown option: $1"; exit 1 ;;
    esac
done

get_env() { [ -f "$ENV_FILE" ] && sed -n "s/^$1=//p" "$ENV_FILE" | tail -1 | tr -d '\r' || true; }
# Sets KEY=value in .env, replacing the line or appending it
set_env() {
    if grep -q "^$1=" "$ENV_FILE"; then
        sed -i "s#^$1=.*#$1=$2#" "$ENV_FILE"
    else
        # Start on a new line even if the file's last line has no newline
        [ -z "$(tail -c1 "$ENV_FILE")" ] || echo >> "$ENV_FILE"
        printf '%s=%s\n' "$1" "$2" >> "$ENV_FILE"
    fi
}

# Runs openssl in the alpine/openssl image (the same image install.sh uses), working in tls/
openssl_run() { docker run --rm -v "$TLS_DIR:/tls" -w /tls alpine/openssl "$@"; }

# Issues server.pem/server.key and client.pem/client.key from tls/ca.pem and tls/ca.key.
# The server certificate covers the domain, localhost, 127.0.0.1 and "standalone" (the name nginx
# and Attu use to reach Milvus inside the Docker network).
new_leaf_certs() {
    printf '[v3_req]\nbasicConstraints = CA:FALSE\nkeyUsage = nonRepudiation, digitalSignature, keyEncipherment\nextendedKeyUsage = serverAuth\nsubjectAltName = @alt_names\n[alt_names]\nDNS.1 = %s\nDNS.2 = localhost\nDNS.3 = standalone\nIP.1 = 127.0.0.1\n' "$1" > "$TLS_DIR/server-ext.cnf"
    printf '[v3_req_client]\nbasicConstraints = CA:FALSE\nkeyUsage = digitalSignature, keyEncipherment\nextendedKeyUsage = clientAuth\n' > "$TLS_DIR/client-ext.cnf"
    local status=0
    {
        openssl_run genrsa -out server.key 2048 &&
        openssl_run req -new -key server.key -subj "/O=Milvus/CN=$1" -out server.csr &&
        openssl_run x509 -req -days "$2" -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out server.pem -extfile server-ext.cnf -extensions v3_req &&
        openssl_run genrsa -out client.key 2048 &&
        openssl_run req -new -key client.key -subj "/O=Milvus/CN=attu" -out client.csr &&
        openssl_run x509 -req -days "$2" -in client.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out client.pem -extfile client-ext.cnf -extensions v3_req_client
    } || status=$?
    rm -f "$TLS_DIR"/*.csr "$TLS_DIR"/*.srl "$TLS_DIR"/*.cnf
    return $status
}

# Copies tls/ to tls/backup-<timestamp>/ before certificates are replaced
backup_certs() {
    ls "$TLS_DIR"/*.pem "$TLS_DIR"/*.key >/dev/null 2>&1 || return 0
    local dir="$TLS_DIR/backup-$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$dir"
    cp -p "$TLS_DIR"/*.pem "$TLS_DIR"/*.key "$dir"/ 2>/dev/null || true
    print_color "$GREEN" "Existing certificates backed up to: $dir"
}

# Milvus TLS lives in user.yaml, in the same form install.sh writes with SSL on:
#   common: / security: / tlsMode: 1   (one-way TLS: clients verify the server)
#   tls: serverPemPath / serverKeyPath / caPemPath under /milvus/tls
# https://milvus.io/docs/tls.md
# Only common.security.tlsMode and the top-level tls: block are touched; any other keys under
# common: or common.security: (for example authorizationEnabled) are left as they are.
set_milvus_tls() {
    local tmp="$USER_YAML.tmp"
    tr -d '\r' < "$USER_YAML" | awk -v on="$1" '
        /^[^ ]/ { section = $0; sub(/:.*/, "", section); insec = 0; intls = ($0 ~ /^tls:[ ]*$/) }
        section == "common" && /^  [^ ]/ { insec = ($0 ~ /^  security:[ ]*$/) }
        intls { next }
        insec && /^    tlsMode:/ { next }
        { line[++n] = $0 }
        END {
            # Drop a "  security:" left with no children
            m = 0
            for (i = 1; i <= n; i++) {
                if (line[i] ~ /^  security:[ ]*$/ && (i == n || line[i+1] !~ /^    /)) continue
                out[++m] = line[i]
            }
            common = 0; sec = 0
            for (i = 1; i <= m; i++) if (out[i] == "common:") { common = i; break }
            if (common) for (j = common + 1; j <= m && out[j] !~ /^[^ ]/; j++) if (out[j] ~ /^  security:[ ]*$/) { sec = j; break }
            for (i = 1; i <= m; i++) {
                print out[i]
                if (on != "on") continue
                if (sec && i == sec) print "    tlsMode: 1"
                else if (!sec && common && i == common) { print "  security:"; print "    tlsMode: 1" }
            }
            if (on == "on") {
                if (!common) { print "common:"; print "  security:"; print "    tlsMode: 1" }
                print "tls:"; print "  serverPemPath: /milvus/tls/server.pem"; print "  serverKeyPath: /milvus/tls/server.key"; print "  caPemPath: /milvus/tls/ca.pem"
            }
        }' > "$tmp"
    mv "$tmp" "$USER_YAML"
}

write_nginx() { sed "s/__SSL_DOMAIN__/$2/g" "$TEMPLATE_DIR/nginx-$1.conf" > "$NGINX_CONF"; }

# Applies the change. user.yaml and nginx.conf are mounted files, so Milvus and nginx are restarted
# to re-read them; Attu's ATTU_* paths are environment variables, which "docker-compose restart"
# keeps from before, so Attu is recreated with "up -d".
apply_changes() {
    print_color "$YELLOW" "Applying: restarting Milvus, then recreating Attu and restarting nginx..."
    docker-compose restart standalone
    local health=""
    for _ in $(seq 1 36); do
        health=$(docker inspect --format '{{.State.Health.Status}}' milvus-standalone 2>/dev/null || true)
        [ "$health" = healthy ] && break
        sleep 5
    done
    if [ "$health" != healthy ]; then
        print_color "$RED" "Milvus is not healthy after 3 minutes (status: $health). Check: docker-compose logs standalone"
        exit 1
    fi
    docker-compose up -d
    docker-compose restart attu-nginx
}

need_install() {
    [ -f "$ENV_FILE" ] && [ -f "$USER_YAML" ] || { print_color "$RED" ".env or user.yaml not found in $ROOT. Run install.sh first."; exit 1; }
}

[ -n "$DOMAIN" ] || DOMAIN=$(get_env SSL_DOMAIN)
[ -n "$DOMAIN" ] || DOMAIN=localhost

case "$COMMAND" in
    generate)
        if [ -f "$TLS_DIR/server.pem" ] && [ "$FORCE" != true ]; then
            print_color "$RED" "SSL certificates already exist in tls/. Use --force to replace them (they are backed up first)."; exit 1
        fi
        mkdir -p "$TLS_DIR"
        backup_certs
        echo "Generating CA and certificates for $DOMAIN ($DAYS days)..."
        # The CA gets 10 years like install.sh, so renew can re-issue leaf certificates under it
        openssl_run genrsa -out ca.key 2048
        openssl_run req -x509 -new -key ca.key -sha256 -days 3650 -out ca.pem -subj "/O=Milvus/CN=Milvus CA" \
            -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=keyCertSign,cRLSign"
        new_leaf_certs "$DOMAIN" "$DAYS" || { print_color "$RED" "Certificate generation failed"; exit 1; }
        print_color "$GREEN" "Certificates generated in tls/. Run './manage-ssl.sh enable' to switch SSL on."
        ;;
    install-ca)
        [ -n "$CA_FILE" ] && [ -n "$CERT_FILE" ] && [ -n "$KEY_FILE" ] || {
            print_color "$RED" "--ca, --cert and --key are all required (Attu verifies Milvus against the CA certificate)."; exit 1; }
        for f in "$CA_FILE" "$CERT_FILE" "$KEY_FILE"; do [ -f "$f" ] || { print_color "$RED" "File not found: $f"; exit 1; }; done
        mkdir -p "$TLS_DIR"
        backup_certs
        cp "$CA_FILE" "$TLS_DIR/ca.pem"; cp "$CERT_FILE" "$TLS_DIR/server.pem"; cp "$KEY_FILE" "$TLS_DIR/server.key"
        # No client certificate comes with CA-issued certificates: Milvus runs one-way TLS (tlsMode 1),
        # so Attu needs only the CA. Old self-signed client files would not match the new CA.
        rm -f "$TLS_DIR/client.pem" "$TLS_DIR/client.key" "$TLS_DIR/ca.key"
        print_color "$GREEN" "Certificates installed in tls/. Run './manage-ssl.sh enable' to switch SSL on."
        ;;
    enable)
        for f in ca.pem server.pem server.key; do
            [ -f "$TLS_DIR/$f" ] || { print_color "$RED" "tls/$f is missing. Run 'generate' or 'install-ca' first."; exit 1; }
        done
        need_install
        set_env ENABLE_SSL true
        # Attu turns TLS on when ATTU_ROOT_CERT_PATH is set (see the attu service in docker-compose.yml).
        # The client pair is only passed when it exists (generate makes one, install-ca doesn't).
        set_env ATTU_ROOT_CERT_PATH /app/tls/ca.pem
        if [ -f "$TLS_DIR/client.pem" ] && [ -f "$TLS_DIR/client.key" ]; then
            set_env ATTU_PRIVATE_KEY_PATH /app/tls/client.key; set_env ATTU_CERT_CHAIN_PATH /app/tls/client.pem
        else
            set_env ATTU_PRIVATE_KEY_PATH ""; set_env ATTU_CERT_CHAIN_PATH ""
        fi
        set_milvus_tls on
        write_nginx https "$DOMAIN"
        print_color "$GREEN" "Updated .env, user.yaml and nginx.conf for SSL"
        apply_changes
        print_color "$GREEN" "SSL enabled. Attu: https on the port mapped to 443. Milvus gRPC on 19530 needs TLS (verify with tls/ca.pem, server name $DOMAIN)."
        ;;
    disable)
        need_install
        set_env ENABLE_SSL false
        for k in ATTU_ROOT_CERT_PATH ATTU_PRIVATE_KEY_PATH ATTU_CERT_CHAIN_PATH; do set_env "$k" ""; done
        set_milvus_tls off
        write_nginx http "$DOMAIN"
        print_color "$GREEN" "Updated .env, user.yaml and nginx.conf for plain HTTP (certificates in tls/ are kept)"
        apply_changes
        print_color "$GREEN" "SSL disabled. Attu: http on the port mapped to 80; Milvus gRPC on 19530 without TLS."
        ;;
    status)
        echo "Certificates in tls/:"
        for f in ca.pem ca.key server.pem server.key client.pem client.key; do
            if [ -f "$TLS_DIR/$f" ]; then print_color "$GREEN" "  $f  $(wc -c < "$TLS_DIR/$f") bytes"; else print_color "$GRAY" "  $f  missing"; fi
        done
        if [ -f "$TLS_DIR/server.pem" ]; then
            echo "  server.pem expires: $(openssl_run x509 -in server.pem -noout -enddate | cut -d= -f2)"
        fi
        echo ""
        echo "Configuration:"
        echo "  .env ENABLE_SSL:           $(get_env ENABLE_SSL)"
        echo "  .env ATTU_ROOT_CERT_PATH:  $(get_env ATTU_ROOT_CERT_PATH)"
        if grep -Eq '^\s+tlsMode:\s*[12]' "$USER_YAML" 2>/dev/null; then echo "  user.yaml Milvus TLS:      on"; else echo "  user.yaml Milvus TLS:      off"; fi
        if grep -q 'listen 443 ssl' "$NGINX_CONF" 2>/dev/null; then echo "  nginx.conf HTTPS:          on"; else echo "  nginx.conf HTTPS:          off"; fi
        ;;
    renew)
        [ -f "$TLS_DIR/ca.key" ] && [ -f "$TLS_DIR/ca.pem" ] || {
            print_color "$RED" "No self-signed CA in tls/ (ca.pem and ca.key) to renew from. Use 'generate --force' or 'install-ca'."; exit 1; }
        backup_certs
        echo "Re-issuing server and client certificates for $DOMAIN ($DAYS days)..."
        new_leaf_certs "$DOMAIN" "$DAYS" || { print_color "$RED" "Renewal failed"; exit 1; }
        [ "$(get_env ENABLE_SSL)" = true ] && apply_changes
        print_color "$GREEN" "Certificates renewed. The CA is unchanged, so clients that trust tls/ca.pem keep working."
        ;;
    *)
        echo "Usage: $0 {generate|install-ca|enable|disable|status|renew} [--domain NAME] [--days N] [--ca FILE --cert FILE --key FILE] [--force]"
        exit 1
        ;;
esac
