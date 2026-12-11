#!/bin/bash
set -euo pipefail
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; GRAY='\033[0;37m'; NC='\033[0m'
print_color() { echo -e "${1}${@:2}${NC}"; }

COMMAND="${1:-status}"
[ "$(basename "$(pwd)")" = "management" ] && cd ..

print_color "$CYAN" "=================================================================="
print_color "$CYAN" "Milvus SSL Management"
print_color "$CYAN" "=================================================================="

case "$COMMAND" in
    status)
        echo "Checking SSL certificates..."
        [ -f "tls/server.pem" ] && print_color "$GREEN" "SSL certificates found" || print_color "$YELLOW" "No certificates"
        grep -q "ENABLE_SSL=true" .env 2>/dev/null && print_color "$GREEN" "SSL enabled" || print_color "$GRAY" "SSL disabled"
        ;;
    enable)
        sed -i 's/ENABLE_SSL=false/ENABLE_SSL=true/' .env
        # Attu forces TLS when ATTU_ROOT_CERT_PATH is set; see the attu service in docker-compose.yml
        sed -i -e '/^ATTU_[A-Z_]*_PATH=/d' .env
        printf 'ATTU_ROOT_CERT_PATH=/app/tls/ca.pem\nATTU_PRIVATE_KEY_PATH=/app/tls/client.key\nATTU_CERT_CHAIN_PATH=/app/tls/client.pem\n' >> .env
        print_color "$GREEN" "SSL enabled. Apply: docker-compose restart && docker-compose up -d attu (recreates Attu so it reads the new ATTU_* paths)"
        ;;
    disable)
        sed -i 's/ENABLE_SSL=true/ENABLE_SSL=false/' .env
        sed -i -e 's#^\(ATTU_[A-Z_]*_PATH\)=.*#\1=#' .env
        print_color "$GREEN" "SSL disabled. Apply: docker-compose restart && docker-compose up -d attu (recreates Attu so it reads the new ATTU_* paths)"
        ;;
    *) echo "Usage: $0 {status|enable|disable}"; exit 1 ;;
esac
