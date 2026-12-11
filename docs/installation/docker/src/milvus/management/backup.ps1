# Backs up the Milvus data volumes (milvus-etcd-data, milvus-minio-data, milvus-standalone-data)
# to milvus-data\backups\<timestamp>\volumes.tar.gz, plus a copy of docker-compose.yml.
# The stack is stopped during the backup so etcd, MinIO and Milvus are consistent with each other.

# Change to parent directory (milvus folder)
Set-Location ..

$TIMESTAMP = Get-Date -Format "yyyyMMdd_HHmmss"
$BACKUP_DIR = "milvus-data\backups\$TIMESTAMP"
New-Item -ItemType Directory -Force -Path $BACKUP_DIR | Out-Null
$BackupHostPath = (Resolve-Path $BACKUP_DIR).Path

# Stop services (containers only; the volumes are kept)
docker-compose stop

Write-Host "Creating backup..." -ForegroundColor Cyan

# The volumes live inside Docker, so a one-off container of the standalone service (it has tar)
# archives them. Same layout as before the move to volumes: etcd/, minio/, milvus/ at the top.
docker-compose run --rm --no-deps -T `
    -v milvus-etcd-data:/v/etcd -v milvus-minio-data:/v/minio -v milvus-standalone-data:/v/milvus `
    -v "${BackupHostPath}:/backup" --entrypoint bash standalone `
    -c "tar -czf /backup/volumes.tar.gz -C /v etcd minio milvus"
$TarExit = $LASTEXITCODE

# Copy configuration files
Copy-Item -Path "docker-compose.yml" -Destination "$BACKUP_DIR\" -Force

# Restart
docker-compose up -d

# Return to management directory
Set-Location management

if ($TarExit -ne 0) {
    Write-Host "Backup FAILED (tar exit code $TarExit). Services were restarted." -ForegroundColor Red
    exit 1
}

Write-Host "Backup completed to $BACKUP_DIR\volumes.tar.gz" -ForegroundColor Green
Write-Host "Waiting for services to be healthy..." -ForegroundColor Yellow

# Wait a moment for services to start
Start-Sleep -Seconds 5

Write-Host "`nBackup Summary:" -ForegroundColor Cyan
Write-Host "- etcd metadata backed up" -ForegroundColor White
Write-Host "- MinIO vector data backed up" -ForegroundColor White
Write-Host "- Milvus state backed up" -ForegroundColor White
Write-Host "- Configuration files backed up" -ForegroundColor White
