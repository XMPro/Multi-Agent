# Restores the Milvus data volumes (milvus-etcd-data, milvus-minio-data, milvus-standalone-data)
# from a backup in milvus-data\backups. Accepts backups made by backup.ps1 (volumes.tar.gz) and
# older folder backups (etcd\, minio\, milvus\ folders) made before the move to volumes.

# Change to parent directory (milvus folder)
Set-Location ..

# List available backups
Write-Host "`nAvailable backups:" -ForegroundColor Cyan
$backups = Get-ChildItem -Path "milvus-data\backups" -Directory | Sort-Object Name -Descending

if ($backups.Count -eq 0) {
    Write-Host "No backups found!" -ForegroundColor Red
    exit
}

for ($i = 0; $i -lt $backups.Count; $i++) {
    Write-Host "[$i] $($backups[$i].Name)" -ForegroundColor Yellow
}

# Get user selection
Write-Host "`nEnter the number of the backup to restore (or 'q' to quit): " -NoNewline -ForegroundColor Green
$selection = Read-Host

if ($selection -eq 'q') {
    Write-Host "Restore cancelled." -ForegroundColor Yellow
    exit
}

if ($selection -notmatch '^\d+$' -or [int]$selection -ge $backups.Count) {
    Write-Host "Invalid selection!" -ForegroundColor Red
    exit
}

$selectedBackup = $backups[[int]$selection]
$BACKUP_PATH = $selectedBackup.FullName

$HasArchive = Test-Path "$BACKUP_PATH\volumes.tar.gz"
$HasFolders = (Test-Path "$BACKUP_PATH\etcd") -and (Test-Path "$BACKUP_PATH\minio") -and (Test-Path "$BACKUP_PATH\milvus")
if (-not $HasArchive -and -not $HasFolders) {
    Write-Host "That backup has neither volumes.tar.gz nor etcd, minio and milvus folders." -ForegroundColor Red
    exit 1
}

# Show confirmation
Write-Host "`n============================================" -ForegroundColor Red
Write-Host "WARNING: This will OVERWRITE current data!" -ForegroundColor Red
Write-Host "============================================" -ForegroundColor Red
Write-Host "Restoring from: $($selectedBackup.Name)" -ForegroundColor Yellow
Write-Host "`nType 'yes' (full word) to continue: " -NoNewline -ForegroundColor Green
$confirmation = Read-Host

if ($confirmation -ne 'yes') {
    Write-Host "Restore cancelled. (You must type 'yes' exactly)" -ForegroundColor Yellow
    exit
}

# Stop services (containers only; the volumes are kept)
Write-Host "`nStopping services..." -ForegroundColor Cyan
docker-compose down
# Creates the containers and the named volumes if they don't exist yet (a restore onto a new machine)
docker-compose create

# One-off container of the standalone service (it has bash and tar) with all three volumes mounted
$VolumeArgs = @("-v", "milvus-etcd-data:/v/etcd", "-v", "milvus-minio-data:/v/minio", "-v", "milvus-standalone-data:/v/milvus")

# Create rollback backup BEFORE restoring (unless already restoring from a rollback)
if ($selectedBackup.Name -notlike "*_ROLLBACK") {
    $ROLLBACK_TIMESTAMP = Get-Date -Format "yyyyMMdd_HHmmss"
    $ROLLBACK_DIR = "milvus-data\backups\${ROLLBACK_TIMESTAMP}_ROLLBACK"

    Write-Host "Creating rollback backup..." -ForegroundColor Cyan
    New-Item -ItemType Directory -Force -Path $ROLLBACK_DIR | Out-Null
    $RollbackHostPath = (Resolve-Path $ROLLBACK_DIR).Path

    docker-compose run --rm --no-deps -T @VolumeArgs -v "${RollbackHostPath}:/backup" --entrypoint bash standalone `
        -c "tar -czf /backup/volumes.tar.gz -C /v etcd minio milvus"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Rollback backup FAILED, nothing was restored. Starting services again." -ForegroundColor Red
        docker-compose up -d
        Set-Location management
        exit 1
    }
    Copy-Item -Path "docker-compose.yml" -Destination "$ROLLBACK_DIR\" -Force -ErrorAction SilentlyContinue

    Write-Host "Rollback backup saved to: $ROLLBACK_DIR" -ForegroundColor Magenta
} else {
    Write-Host "Restoring from a rollback - skipping rollback creation." -ForegroundColor Yellow
}

# Read the whole archive first so a damaged one changes nothing, then empty the volumes and fill
# them from the archive or the old-style folders.
# etcd wants its data directory to be 0700.
Write-Host "Removing current data and restoring..." -ForegroundColor Cyan
$RestoreScript = 'set -e; if [ -f /src/volumes.tar.gz ]; then tar -tzf /src/volumes.tar.gz > /dev/null || { echo Backup archive is damaged, nothing was changed; exit 1; }; fi; ' +
    'for d in etcd minio milvus; do find /v/$d -mindepth 1 -delete; done; ' +
    'if [ -f /src/volumes.tar.gz ]; then tar -xzf /src/volumes.tar.gz -C /v; ' +
    'else for d in etcd minio milvus; do cp -a /src/$d/. /v/$d/; done; fi; chmod 700 /v/etcd'
docker-compose run --rm --no-deps -T @VolumeArgs -v "${BACKUP_PATH}:/src:ro" --entrypoint bash standalone -c $RestoreScript
$RestoreExit = $LASTEXITCODE

# Optionally restore configuration files
# A docker-compose.yml from before the move to volumes points at the old milvus-data folders, so
# restoring it would start Milvus on those instead of the data just restored. Only offer newer ones.
$BackupCompose = "$BACKUP_PATH\docker-compose.yml"
if ($RestoreExit -eq 0 -and (Test-Path $BackupCompose) -and -not (Select-String -Path $BackupCompose -SimpleMatch "milvus-etcd-data" -Quiet)) {
    Write-Host "Not offering the backup's docker-compose.yml: it predates the move to Docker volumes." -ForegroundColor Yellow
} elseif ($RestoreExit -eq 0 -and (Test-Path $BackupCompose)) {
    Write-Host "Restore docker-compose.yml? (y/n): " -NoNewline -ForegroundColor Yellow
    $restoreConfig = Read-Host
    if ($restoreConfig -eq 'y') {
        Copy-Item -Path "$BACKUP_PATH\docker-compose.yml" -Destination "docker-compose.yml" -Force
        Write-Host "Configuration restored." -ForegroundColor Green
    }
}

# Restart services
Write-Host "`nStarting services..." -ForegroundColor Cyan
docker-compose up -d

# Return to management directory
Set-Location management

if ($RestoreExit -ne 0) {
    Write-Host "`nRestore FAILED (exit code $RestoreExit)." -ForegroundColor Red
    if ($selectedBackup.Name -notlike "*_ROLLBACK") {
        Write-Host "Your data before the restore is in: $ROLLBACK_DIR (restore it with this script)" -ForegroundColor Magenta
    }
    exit 1
}

Write-Host "`n============================================" -ForegroundColor Green
Write-Host "Restore completed successfully!" -ForegroundColor Green
Write-Host "============================================" -ForegroundColor Green
Write-Host "Restored from: $($selectedBackup.Name)" -ForegroundColor Green

if ($selectedBackup.Name -notlike "*_ROLLBACK") {
    Write-Host "Rollback saved to: $ROLLBACK_DIR" -ForegroundColor Magenta
    Write-Host "`nIf you need to undo this restore, use the rollback backup." -ForegroundColor Yellow
}

Write-Host "`nWaiting for services to be healthy..." -ForegroundColor Yellow
Start-Sleep -Seconds 10

Write-Host "`nRestore Summary:" -ForegroundColor Cyan
Write-Host "- etcd metadata restored" -ForegroundColor White
Write-Host "- MinIO vector data restored" -ForegroundColor White
Write-Host "- Milvus state restored" -ForegroundColor White
Write-Host "`nCheck Attu at http://localhost:8001 to verify collections." -ForegroundColor White
