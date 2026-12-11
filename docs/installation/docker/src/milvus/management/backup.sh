#!/bin/bash
# =================================================================
# Milvus Backup Script (Linux)
# Backs up the Milvus data volumes (milvus-etcd-data, milvus-minio-data,
# milvus-standalone-data) to milvus-data/backups/<name>.tar.gz.
# The stack is stopped during the backup so etcd, MinIO and Milvus match.
# =================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; NC='\033[0m'

print_color() { echo -e "${1}${@:2}${NC}"; }

BACKUP_NAME="${1:-milvus-backup-$(date +%Y%m%d-%H%M%S)}"
BACKUP_PATH="./milvus-data/backups"

[ "$(basename "$(pwd)")" = "management" ] && cd ..

print_color "$CYAN" "=================================================================="
print_color "$CYAN" "Milvus Backup Script"
print_color "$CYAN" "=================================================================="

mkdir -p "$BACKUP_PATH"

print_color "$YELLOW" "Stopping Milvus for a consistent backup..."
docker-compose stop

echo "Creating backup: $BACKUP_NAME"
# The volumes live inside Docker, so a one-off container of the standalone service (it has tar)
# archives them. Same layout as before the move to volumes: etcd/, minio/, milvus/ at the top.
status=0
docker-compose run --rm --no-deps -T \
    -v milvus-etcd-data:/v/etcd -v milvus-minio-data:/v/minio -v milvus-standalone-data:/v/milvus \
    -v "$(pwd)/milvus-data/backups:/backup" --entrypoint bash standalone \
    -c "tar -czf '/backup/$BACKUP_NAME.tar.gz' -C /v etcd minio milvus" || status=$?

docker-compose up -d

if [ "$status" -ne 0 ]; then
    print_color "$RED" "Backup FAILED (tar exit code $status). Services were restarted."
    exit 1
fi

SIZE=$(du -h "$BACKUP_PATH/$BACKUP_NAME.tar.gz" | cut -f1)
print_color "$GREEN" "Backup created: $BACKUP_PATH/$BACKUP_NAME.tar.gz ($SIZE)"
print_color "$GREEN" "Backup completed!"
