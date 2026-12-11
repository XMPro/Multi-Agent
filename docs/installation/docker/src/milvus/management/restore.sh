#!/bin/bash
# Restores the Milvus data volumes (milvus-etcd-data, milvus-minio-data, milvus-standalone-data)
# from a backup made by backup.sh (a .tar.gz with etcd/, minio/, milvus/ at the top).
set -euo pipefail
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
print_color() { echo -e "${1}${@:2}${NC}"; }

BACKUP_FILE="${1:-}"
[ "$(basename "$(pwd)")" = "management" ] && cd ..

print_color "$CYAN" "=================================================================="
print_color "$CYAN" "Milvus Restore Script"
print_color "$CYAN" "=================================================================="

[ -z "$BACKUP_FILE" ] && { echo "Available backups:"; ls -1 milvus-data/backups/*.tar.gz 2>/dev/null || echo "None"; read -p "Enter backup file: " BACKUP_FILE; }
[ ! -f "$BACKUP_FILE" ] && { print_color "$RED" "Backup not found!"; exit 1; }
BACKUP_DIR=$(cd "$(dirname "$BACKUP_FILE")" && pwd)
BACKUP_BASE=$(basename "$BACKUP_FILE")

print_color "$YELLOW" "Stopping Milvus..."
docker-compose down
# Creates the containers and the named volumes if they don't exist yet (a restore onto a new machine)
docker-compose create
echo "Restoring from: $BACKUP_FILE"
# One-off container of the standalone service (it has bash and tar): read the whole archive first so a
# damaged one changes nothing, then empty the volumes and extract into them. etcd wants 0700.
docker-compose run --rm --no-deps -T \
    -v milvus-etcd-data:/v/etcd -v milvus-minio-data:/v/minio -v milvus-standalone-data:/v/milvus \
    -v "$BACKUP_DIR:/src:ro" --entrypoint bash standalone \
    -c "set -e; tar -tzf '/src/$BACKUP_BASE' > /dev/null || { echo Backup archive is damaged, nothing was changed; exit 1; }; for d in etcd minio milvus; do find /v/\$d -mindepth 1 -delete; done; tar -xzf '/src/$BACKUP_BASE' -C /v; chmod 700 /v/etcd"
print_color "$GREEN" "Restore completed! Start with: docker-compose up -d"
