# Milvus Vector Database Setup

## Quick Start

Run the installation script which will guide you through configuration options:

```powershell
cd docs/installation/docker/src/milvus
powershell -ExecutionPolicy Bypass -File .\management\install.ps1
```

The installer will ask you about:
1. **GPU Support** - Enable if you have NVIDIA GPU
2. **SSL/TLS** - Enable for encrypted connections
3. **Passwords** - Auto-generate or provide your own

---

## Installation Options

### Standard Installation (CPU, No SSL)
```powershell
.\management\install.ps1
# Answer 'n' to GPU and SSL prompts
```

### GPU-Enabled Installation (NVIDIA GPUs Only)
```powershell
.\management\install.ps1
# Script will detect your GPU vendor (AMD/NVIDIA/Intel)
# GPU option only shown if NVIDIA GPU is detected and available
# Specify GPU device IDs (e.g., "0" or "0,1")
```

**GPU Requirements:**
- NVIDIA GPU with CUDA support (AMD and Intel GPUs are NOT supported)
- Latest NVIDIA drivers installed
- Docker Desktop with WSL2 backend
- NVIDIA Container Toolkit installed in WSL2

**Note:** The installer automatically detects your GPU vendor and only offers GPU support if an NVIDIA GPU is available.

### SSL-Enabled Installation
```powershell
.\management\install.ps1
# Answer 'y' to SSL prompt
# Choose self-signed or CA-provided certificates
```

### Full Installation (GPU + SSL)
```powershell
.\management\install.ps1
# Answer 'y' to both GPU and SSL prompts
```

---

## What Gets Configured

The installation script automatically:
- ✅ Generates secure random MinIO credentials (no more default password warnings)
- ✅ Configures GPU support if requested (modifies docker-compose.yml and milvus.yaml)
- ✅ Sets up SSL/TLS if requested (generates certificates, updates configuration)
- ✅ Creates all necessary directories and configuration files
- ✅ Validates Docker Compose configuration before starting

---

## SSL/TLS Security

### Automatic SSL Configuration

When you enable SSL during installation, the script:
1. Generates a self-signed CA plus server and client certificates in `tls/` (`ca.pem`, `ca.key`, `server.pem`, `server.key`, `client.pem`, `client.key`)
2. Turns on one-way TLS for Milvus in `user.yaml` (`common.security.tlsMode: 1` and a `tls:` block pointing at `/milvus/tls`)
3. Writes `nginx.conf` from `management/templates/nginx-https.conf` (Attu and the CORS proxy over HTTPS)
4. Sets `ENABLE_SSL=true` and Attu's `ATTU_ROOT_CERT_PATH`, `ATTU_PRIVATE_KEY_PATH`, `ATTU_CERT_CHAIN_PATH` in `.env`, so Attu connects to Milvus over TLS

etcd and MinIO stay on plain connections inside the Docker network. `tls/` is always mounted into Milvus (`/milvus/tls`), nginx (`/etc/nginx/ssl`) and Attu (`/app/tls`).

### Changing SSL after installation

Use `management/manage-ssl.ps1` (Windows PowerShell 5.1 or PowerShell 7) or `management/manage-ssl.sh`:

| Action | PowerShell | Bash |
|---|---|---|
| Make a self-signed CA and certificates | `.\manage-ssl.ps1 generate [-Domain name] [-ValidDays 365] [-Force]` | `./manage-ssl.sh generate [--domain name] [--days 365] [--force]` |
| Use certificates you already have | `.\manage-ssl.ps1 install-ca -CACertPath ca.crt -ServerCertPath server.crt -ServerKeyPath server.key` | `./manage-ssl.sh install-ca --ca ca.crt --cert server.crt --key server.key` |
| Switch SSL on and apply it | `.\manage-ssl.ps1 enable` | `./manage-ssl.sh enable` |
| Switch SSL off and apply it | `.\manage-ssl.ps1 disable` | `./manage-ssl.sh disable` |
| Show certificates and what is on | `.\manage-ssl.ps1 status` | `./manage-ssl.sh status` |
| Re-issue server and client certificates from the same CA | `.\manage-ssl.ps1 renew` | `./manage-ssl.sh renew` |

- The domain defaults to `SSL_DOMAIN` in `.env`, else `localhost`. The server certificate also covers `localhost`, `127.0.0.1` and `standalone`.
- `generate`, `install-ca` and `renew` copy the current certificates to `tls/backup-<timestamp>/` first.
- `install-ca` needs the CA certificate as well (Attu verifies Milvus against it). It sets no client certificate, which one-way TLS doesn't need.
- `enable` and `disable` edit `.env`, `user.yaml` and `nginx.conf`, restart Milvus and wait until it is healthy, recreate Attu (a plain restart would keep its old environment) and restart nginx. `disable` keeps the certificates.
- Certificates are made with the `alpine/openssl` image, like the installer.

### SSL Ports and Access
Host ports as published in `docker-compose.yml`:
- **Milvus gRPC API**: localhost:19530 (TLS when SSL is on)
- **Milvus HTTP API**: localhost:9080 (HTTPS when SSL is on)
- **Attu Web UI**: https://localhost:8001 when SSL is on, http://localhost:8002 when it is off
- **Milvus HTTP API through the CORS proxy**: localhost:19531 (HTTPS when SSL is on)
- **MinIO Console**: http://localhost:9001 (MinIO is not switched to TLS)

With SSL on, nginx answers plain HTTP on port 80 (8002) with a redirect to `https://<host>/` without a port, so use the 8001 address directly unless you publish 443 as 443.

### Client Certificate Distribution

**CA Certificate Location**: `tls/ca.pem`

**Install on Client Machines:**
```powershell
# Install CA certificate to Windows trusted root store
Import-Certificate -FilePath "tls\ca.pem" -CertStoreLocation Cert:\LocalMachine\Root
```

**Milvus Client Configuration:**
```python
# Python pymilvus with SSL
from pymilvus import MilvusClient

client = MilvusClient(
    uri="https://localhost:19530",
    secure=True,
    server_pem_path="path/to/ca.pem",
    server_name="localhost"
)
```

---

## GPU Support

### Prerequisites
- NVIDIA GPU with CUDA support
- NVIDIA Docker runtime installed
- Docker Compose v1.28.0 or later

### What Gets Configured

When you enable GPU during installation:
1. Docker image changes to `milvusdb/milvus:v2.6.3-gpu`
2. GPU devices are configured in docker-compose.yml
3. GPU memory pool settings added to milvus.yaml
4. NVIDIA Docker runtime configured

### GPU Memory Configuration

Default settings in `milvus.yaml`:
```yaml
gpu:
  initMemSize: 1024  # Initial GPU memory pool (MB)
  maxMemSize: 2048   # Maximum GPU memory pool (MB)
```

To adjust after installation, edit `milvus.yaml` and restart:
```powershell
docker-compose restart milvus-standalone
```

### Verify GPU Usage
```powershell
# Check GPU is detected
docker exec milvus-standalone nvidia-smi
```

---

# Milvus Vector Database Setup

## Overview
This Docker Compose setup runs a complete Milvus vector database stack on a single Windows machine. Milvus is used for storing and searching vector embeddings (for AI/ML applications like RAG, semantic search, recommendation systems, image similarity, etc.).

## Architecture

```
┌─────────────────────────────────────────────────┐
│                    Attu                         │
│            (Web UI - Port 8001)                 │
└─────────────────┬───────────────────────────────┘
                  │
┌─────────────────▼───────────────────────────────┐
│              Milvus Standalone                  │
│         (Vector Database - Port 19530)          │
└──────────┬──────────────────────┬────────────────┘
           │                      │
     ┌─────▼──────┐        ┌─────▼──────┐
     │    etcd    │        │   MinIO    │
     │ (Metadata) │        │  (Storage) │
     └────────────┘        └────────────┘
```

## Components

### 1. **etcd** (Port: Internal only)
**What it does:** Distributed key-value store for metadata  
**Why we need it:** 
- Stores Milvus configuration, collection schemas, and index metadata
- Handles cluster coordination (tracks system state)
- Keeps track of all your collections, fields, and indexes
- Without it: Milvus can't remember what collections you created

**Data stored:** Collection definitions, user permissions, system state  
**Version:** v3.6.5 (Latest stable - better memory usage than v3.5)  
**Resources:** 1 CPU, 2GB RAM limit  
**Data location:** Docker volume `milvus-etcd-data`

---

### 2. **MinIO** (Port: 9001)
**What it does:** S3-compatible object storage  
**Why we need it:** 
- Stores the actual vector data, logs, and index files
- Acts like AWS S3 but runs locally on your machine
- Handles all the heavy data storage (vectors can be huge!)
- Without it: Your vectors have nowhere to live

**Data stored:** Vector embeddings, index files, write-ahead logs  
**Version:** latest (stable and well-maintained)  
**Resources:** 1 CPU, 2GB RAM limit  
**Data location:** Docker volume `milvus-minio-data`  
**Credentials:** Auto-generated during installation (saved in .env and CREDENTIALS.txt)

---

### 3. **Milvus Standalone** (Ports: 19530, 9091)
**What it does:** The main vector database engine  
**Why we need it:** 
- Handles all vector operations (insert, search, query)
- Performs similarity searches using various algorithms (HNSW, IVF, etc.)
- Manages indexes and query optimization
- This is the actual database you connect to from your applications

**Ports:**
- `19530` - Main API endpoint (connect your Python/Node/Java apps here)
- `9091` - Metrics endpoint (for monitoring)

**Version:** v2.6.3 (Latest stable with Storage Format V2, JSON improvements)  
**Resources:** 4 CPU, 8GB RAM limit (this is the workhorse)  
**Data location:** Docker volume `milvus-standalone-data`

---

### 4. **Attu** (Port: 8001)
**What it does:** Web-based GUI for Milvus management  
**Why we need it:** 
- Provides visual interface to browse collections
- Easy data inspection without writing code
- Perform searches and queries through web UI
- Useful for debugging and quick data checks
- **Note:** Now closed-source as of v2.6 (still free to use)

**Access:** http://localhost:8001  
**Version:** v2.6  
**No persistent storage needed** (just a UI layer)

---

## File Structure

```
C:\Docker\milvus\
├── docker-compose.yml          # Main configuration file
├── .env              			# Environment variables for secrets
├── backup.ps1                  # Backup script
├── restore.ps1                 # Restore script
└── milvus-data\
    └── backups\                # Your backup storage
```

etcd, MinIO and Milvus data live on Docker named volumes (`milvus-etcd-data`, `milvus-minio-data`, `milvus-standalone-data`), not in folders: Windows folder mounts are slow and etcd is sensitive to disk write latency. `docker-compose down` keeps them; `docker-compose down -v` deletes them.

**Upgrading an install that still has `milvus-data\etcd`, `minio` and `milvus` folders:** after updating `docker-compose.yml`, run `management\migrate-to-volumes.ps1` (or `.sh`) once. It stops the stack, copies each folder into its volume, checks every file's md5, refuses if a volume already has data, and starts the stack again. The old folders are left for you to delete once Milvus is verified.

---

## Backup & Restore

### Manual Offline Backup (Recommended)
```powershell
powershell -ExecutionPolicy Bypass -File .\backup.ps1
```

**What it does:**
1. Stops all Milvus services (ensures data consistency)
2. Creates timestamped backup: `milvus-data\backups\yyyyMMdd_HHmmss\volumes.tar.gz`, archived from the three volumes by a one-off `standalone` container, with these inside:
   - `etcd/` - All collection schemas and metadata
   - `minio/` - All vector data and indexes
   - `milvus/` - Milvus internal state
   - plus `docker-compose.yml` - Configuration
4. Restarts services

**Expected downtime:** Depends on data size (typically 30 seconds to 5 minutes)

---

### Restore from Backup
```powershell
powershell -ExecutionPolicy Bypass -File .\restore.ps1
```

**What it does:**
1. Shows list of available backups
2. Requires typing "yes" for safety
3. Creates automatic rollback backup (named `timestamp_ROLLBACK`)
4. Stops services
5. Empties the three volumes and restores them from the selected backup (`volumes.tar.gz`, or the `etcd`, `minio` and `milvus` folders of a backup made before the move to volumes)
6. Optionally restores configuration files
7. Restarts services

**Features:**
- ✅ Automatic rollback protection
- ✅ No rollback created when restoring from a rollback (prevents chains)
- ✅ Interactive selection of backup to restore
- ✅ Optional restoration of docker-compose.yml

### Backup Strategy Recommendations

**Development Environment:**
- Backup before major changes
- Keep last 5-10 backups

**Production Environment:**
- Daily automated backups (use Task Scheduler)
- Keep 7 daily + 4 weekly + 3 monthly backups
- Test restores regularly!

**Before Updates:**
```powershell
# Always backup before upgrading Milvus versions
powershell -ExecutionPolicy Bypass -File .\backup.ps1
```

---

### Automated Backups (Windows Task Scheduler)

Create a scheduled task to run backups automatically:

1. Open Task Scheduler
2. Create Basic Task
3. Name: "Milvus Daily Backup"
4. Trigger: Daily at 2:30 AM
5. Action: Start a program
   - Program: `powershell.exe`
   - Arguments: `-ExecutionPolicy Bypass -File "C:\Docker\milvus\backup.ps1"`
   - Start in: `C:\Docker\milvus`

---

## Key Features Enabled

### Health Checks
- Containers wait for dependencies to be healthy before starting
- Prevents startup race conditions
- Auto-restarts on failure with `restart: unless-stopped` (Milvus too: it exits by design when it loses etcd, and it now keeps retrying until etcd is back, also after Docker restarts)
- MinIO's healthcheck probes its liveness endpoint `/minio/health/live`, so Milvus waits for a MinIO that is really serving
- The Attu nginx proxy resolves `attu` and `standalone` per request, so it stays up and returns 502 while Milvus or Attu is down, and recovers on its own once they are back

### Resource Limits
- Prevents any single container from eating all system resources
- Milvus gets more resources (4 CPU, 8GB) as it does the heavy lifting
- etcd and MinIO get 1 CPU, 2GB each

### Log Rotation
- Logs limited to 100MB per file, max 3 files
- Prevents disk space exhaustion from runaway logging

---

## Access Points

| Service | URL | Purpose |
|---------|-----|---------|
| Milvus gRPC API | `localhost:19530` | Connect gRPC clients here |
| Milvus HTTP API (CORS) | `https://localhost:19531` | **NEW:** CORS-enabled HTTP API for web applications |
| Attu Web UI | http://localhost:8001 | Browse/manage data visually |
| MinIO API | `localhost:9001` | Direct storage access (rarely needed) |
| Metrics | http://localhost:9091 | Prometheus metrics for monitoring |

### CORS-Enabled HTTP API (Port 19531)

**New Feature:** The installation now includes a CORS-enabled reverse proxy for Milvus's HTTP API, allowing web applications to access Milvus directly from the browser.

**Key Features:**
- ✅ Dynamic CORS support - accepts requests from any origin
- ✅ Handles preflight OPTIONS requests automatically
- ✅ Passes through authentication headers
- ✅ Available on both HTTP (non-SSL) and HTTPS (SSL) installations
- ✅ Eliminates duplicate CORS header issues

**Usage Example:**
```javascript
// From your web application (e.g., XMPro, React, Angular, etc.)
fetch('https://your-server:19531/v2/vectordb/collections/list', {
  method: 'POST',
  headers: {
    'Content-Type': 'application/json',
    'Authorization': 'Bearer your-milvus-token'
  }
})
```

**Ports:**
- **19530** - Milvus gRPC API (for backend services, Python/Node/Java clients)
- **19531** - Milvus HTTP API with CORS (for web browsers, frontend applications)
- **8080** - Milvus HTTP API without CORS (internal, not exposed)

---

## Important Notes

### Production Readiness
- ✅ Good for single-machine production workloads
- ✅ Data persists across container restarts
- ✅ Automated backup scripts included
- ❌ No high availability (single point of failure)
- ❌ Cannot scale horizontally (need Milvus Cluster for that)

### Security
- **MinIO credentials**: Auto-generated secure random strings during installation
- **Milvus authentication**: Username is always `root`, password is auto-generated
- All credentials saved in `.env` file and `CREDENTIALS.txt`
- To change passwords: Edit `.env` file and restart services

### Versions Used
- **Milvus:** v2.6.3 (Oct 2025) - Latest stable
- **etcd:** v3.6.5 - Latest with 72% memory reduction
- **MinIO:** latest - Stable and widely used
- **Attu:** v2.6 - Now proprietary but free to use

---

## Troubleshooting

### Containers won't start
```cmd
# Check logs
docker-compose logs

# Restart fresh
docker-compose down
docker-compose up -d
```

### Out of memory
- Reduce resource limits in docker-compose.yml
- Close other applications
- Increase Docker Desktop memory allocation

### Can't connect to Milvus
- Verify containers are running: `docker-compose ps`
- Check health: `docker-compose exec standalone curl http://localhost:9091/healthz`
- Review logs: `docker-compose logs milvus-standalone`

### Attu won't connect
- Ensure Milvus is healthy first
- Check connection string in Attu UI matches `milvus-standalone:19530`
- `ENOENT: no such file or directory, open '/app/tls/ca.pem'`: Attu is set to use TLS but the certificates don't exist. Attu uses TLS whenever `ATTU_ROOT_CERT_PATH` is set in `.env`; it should be empty when `ENABLE_SSL=false` (the install and manage-ssl scripts set it), then run `docker compose up -d attu`

### Restore failed
- Check if backup directory exists and contains all folders
- Ensure services are fully stopped before restore
- Check available disk space
- Try restoring from rollback backup if recent restore caused issues

---

## When to Scale Up

Move to Milvus Cluster (distributed) when you need:
- More than 10 million vectors
- High availability (no downtime)
- Horizontal scaling (add more machines)
- Multiple query nodes for better throughput

For now, this standalone setup handles most single-machine use cases efficiently.

---

## Useful Commands

```cmd
# View resource usage
docker stats

# Enter a container
docker-compose exec standalone bash
docker-compose exec minio bash

# Restart single service
docker-compose restart milvus-standalone

# View specific service logs
docker-compose logs -f attu

# Remove everything and start fresh
docker-compose down -v
docker-compose up -d

```

---

**Last Updated:** October 24, 2025  
**Maintained by:** Gavin Green
