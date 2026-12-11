#!/bin/bash
# =================================================================
# One-time move of an existing install's data from the old folder bind mounts
# (milvus-data/etcd, milvus-data/minio, milvus-data/milvus) onto the Docker named
# volumes the current docker-compose.yml uses. Run it once after updating
# docker-compose.yml, before the first "docker-compose up". It refuses to run if
# any volume already holds data, and checks every file's md5 after copying.
# The old folders are left in place; delete them once Milvus is verified.
# =================================================================
set -euo pipefail
RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; NC='\033[0m'
print_color() { echo -e "${1}${@:2}${NC}"; }

[ "$(basename "$(pwd)")" = "management" ] && cd ..

for d in etcd minio milvus; do
    [ -d "milvus-data/$d" ] || { print_color "$RED" "milvus-data/$d not found, nothing to migrate."; exit 1; }
done

print_color "$CYAN" "Stopping Milvus..."
docker-compose stop
# Creates the containers and the named volumes if they don't exist yet
docker-compose create

print_color "$CYAN" "Copying milvus-data/etcd, minio and milvus into the volumes..."
# One-off container of the standalone service (it has find, md5sum and cmp; the MinIO image doesn't)
docker-compose run --rm --no-deps -T \
    -v "$(pwd)/milvus-data:/old:ro" \
    -v milvus-etcd-data:/v/etcd -v milvus-minio-data:/v/minio -v milvus-standalone-data:/v/milvus \
    --entrypoint bash standalone -c '
for d in etcd minio milvus; do
  [ $(ls -A /v/$d | wc -l) -eq 0 ] || { echo REFUSING: the volume for $d already has data, nothing was changed; exit 1; }
done
copy_all() {
  for d in etcd minio milvus; do
    cp -a /old/$d/. /v/$d/ || return 1
    (cd /old/$d && find . -type f -exec md5sum {} + | sort -k2) > /tmp/a
    (cd /v/$d && find . -type f -exec md5sum {} + | sort -k2) > /tmp/b
    cmp -s /tmp/a /tmp/b || { echo CHECKSUM MISMATCH in $d; return 1; }
    echo $d: $(wc -l < /tmp/b) files copied, md5 match
  done
  chmod 700 /v/etcd
}
# The volumes were empty before, so on failure empty them again: a half-copied volume would make
# the next attempt refuse, and starting Milvus on it would show partial data.
copy_all || { echo Copy failed, emptying the volumes again so the migration can be retried; for d in etcd minio milvus; do find /v/$d -mindepth 1 -delete; done; exit 1; }' || { print_color "$RED" "Migration FAILED. The old folders are untouched and the stack was left stopped."; exit 1; }

docker-compose up -d
print_color "$GREEN" "Migration done. Check Milvus and Attu, then delete milvus-data/etcd, minio and milvus."
