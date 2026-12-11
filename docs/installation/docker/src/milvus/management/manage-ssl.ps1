# =================================================================
# Milvus SSL Certificate Management Script
#
# Works on the layout install.ps1 creates:
#   tls\               ca.pem, ca.key, server.pem, server.key, client.pem, client.key
#                      (mounted into Milvus at /milvus/tls, nginx at /etc/nginx/ssl, Attu at /app/tls)
#   user.yaml          Milvus TLS: common.security.tlsMode and the tls: block
#   nginx.conf         generated from management\templates\nginx-http.conf or nginx-https.conf
#   .env               ENABLE_SSL, SSL_DOMAIN and Attu's ATTU_*_PATH cert paths
# Runs on Windows PowerShell 5.1 and PowerShell 7.
# =================================================================

param(
    [ValidateSet("generate", "install-ca", "enable", "disable", "status", "renew")]
    [string]$Action = "",

    [string]$Domain = "",
    [int]$ValidDays = 365,
    [string]$CACertPath = "",
    [string]$ServerCertPath = "",
    [string]$ServerKeyPath = "",
    [switch]$Force = $false
)

Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host "Milvus SSL Certificate Management Script" -ForegroundColor Cyan
Write-Host "==================================================================" -ForegroundColor Cyan

# Show help if no action provided
if (-not $Action) {
    Write-Host "Usage: .\manage-ssl.ps1 <action> [options]" -ForegroundColor White
    Write-Host ""
    Write-Host "Actions:" -ForegroundColor Cyan
    Write-Host "  generate      Generate a self-signed CA plus server and client certificates in tls\" -ForegroundColor White
    Write-Host "  install-ca    Install certificates you already have into tls\" -ForegroundColor White
    Write-Host "  enable        Turn SSL on (Milvus TLS, nginx HTTPS, Attu TLS) and apply it" -ForegroundColor White
    Write-Host "  disable       Turn SSL off and apply it (certificates are kept)" -ForegroundColor White
    Write-Host "  status        Show certificates, expiry and what is switched on" -ForegroundColor White
    Write-Host "  renew         Re-issue server and client certificates from the existing CA" -ForegroundColor White
    Write-Host ""
    Write-Host "Parameters:" -ForegroundColor Cyan
    Write-Host "  -Domain         Certificate domain name (default: SSL_DOMAIN in .env, else localhost)" -ForegroundColor White
    Write-Host "  -ValidDays      Server and client certificate validity in days (default: 365)" -ForegroundColor White
    Write-Host "  -CACertPath     CA certificate that signed the server certificate (install-ca, required)" -ForegroundColor White
    Write-Host "  -ServerCertPath Server certificate, PEM (install-ca, required)" -ForegroundColor White
    Write-Host "  -ServerKeyPath  Server private key, PEM (install-ca, required)" -ForegroundColor White
    Write-Host "  -Force          Overwrite existing certificates" -ForegroundColor White
    Write-Host ""
    Write-Host "Examples:" -ForegroundColor Cyan
    Write-Host "  .\manage-ssl.ps1 generate -Domain 'milvus.company.com' -ValidDays 730" -ForegroundColor Gray
    Write-Host "  .\manage-ssl.ps1 install-ca -CACertPath 'C:\certs\ca.crt' -ServerCertPath 'C:\certs\server.crt' -ServerKeyPath 'C:\certs\server.key'" -ForegroundColor Gray
    Write-Host "  .\manage-ssl.ps1 enable" -ForegroundColor Gray
    Write-Host "  .\manage-ssl.ps1 status" -ForegroundColor Gray
    Write-Host ""
    Write-Host "==================================================================" -ForegroundColor Cyan
    exit 0
}

# Work in the milvus folder (the parent of management\) whatever the current directory is
$Root = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$TlsDir = Join-Path $Root "tls"
$EnvFile = Join-Path $Root ".env"
$UserYaml = Join-Path $Root "user.yaml"
$NginxConf = Join-Path $Root "nginx.conf"
$TemplateDir = Join-Path $PSScriptRoot "templates"
Push-Location $Root

# .NET file calls resolve relative paths against the process directory, not the PowerShell location,
# so every path above is absolute. Files are written as UTF-8 without a BOM (docker compose and nginx
# read them; Windows PowerShell 5.1's Set-Content would write ANSI and Out-File a BOM).
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false
function Read-Text([string]$Path) { return [System.IO.File]::ReadAllText($Path) }
function Write-Text([string]$Path, [string]$Text) { [System.IO.File]::WriteAllText($Path, $Text, $Utf8NoBom) }

function Exit-Script([int]$Code) {
    Pop-Location
    exit $Code
}

function Test-Docker {
    docker version *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Docker is not available! Please ensure Docker Desktop is running." -ForegroundColor Red
        return $false
    }
    return $true
}

# Reads KEY=value from .env, or "" when the key is missing
function Get-EnvValue([string]$Key) {
    if (-not (Test-Path $EnvFile)) { return "" }
    $m = [regex]::Match((Read-Text $EnvFile), "(?m)^$Key=([^\r\n]*)")
    if ($m.Success) { return $m.Groups[1].Value }
    return ""
}

# Sets KEY=value in .env, replacing the line or appending it, keeping the file's line endings
function Set-EnvValue([string]$Key, [string]$Value) {
    $Text = Read-Text $EnvFile
    $NL = "`n"
    if ($Text -match "`r`n") { $NL = "`r`n" }
    if ([regex]::IsMatch($Text, "(?m)^$Key=")) {
        # A match evaluator, so a value containing $ is never read as a regex substitution
        $Text = [regex]::Replace($Text, "(?m)^$Key=[^\r\n]*", { param($m) "$Key=$Value" })
    } else {
        $Text = $Text.TrimEnd("`r", "`n") + $NL + "$Key=$Value" + $NL
    }
    Write-Text $EnvFile $Text
}

# Runs openssl in the alpine/openssl image (the same image install.ps1 uses), working in tls\
function Invoke-OpenSSL {
    docker run --rm -v "${TlsDir}:/tls" -w /tls alpine/openssl @args
    if ($LASTEXITCODE -ne 0) { throw "openssl $($args[0]) failed (exit code $LASTEXITCODE)" }
}

# Issues server.pem/server.key and client.pem/client.key from tls\ca.pem and tls\ca.key.
# Same extensions as install.ps1: the server certificate covers $Domain, localhost, 127.0.0.1 and
# "standalone" (the name nginx and Attu use to reach Milvus inside the Docker network).
function New-LeafCertificates([string]$CertDomain, [int]$Days) {
    $ServerExt = "[v3_req]`nbasicConstraints = CA:FALSE`nkeyUsage = nonRepudiation, digitalSignature, keyEncipherment`nextendedKeyUsage = serverAuth`nsubjectAltName = @alt_names`n[alt_names]`nDNS.1 = $CertDomain`nDNS.2 = localhost`nDNS.3 = standalone`nIP.1 = 127.0.0.1`n"
    $ClientExt = "[v3_req_client]`nbasicConstraints = CA:FALSE`nkeyUsage = digitalSignature, keyEncipherment`nextendedKeyUsage = clientAuth`n"
    Write-Text (Join-Path $TlsDir "server-ext.cnf") $ServerExt
    Write-Text (Join-Path $TlsDir "client-ext.cnf") $ClientExt
    try {
        Invoke-OpenSSL genrsa -out server.key 2048
        Invoke-OpenSSL req -new -key server.key -subj "/O=Milvus/CN=$CertDomain" -out server.csr
        Invoke-OpenSSL x509 -req -days $Days -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out server.pem -extfile server-ext.cnf -extensions v3_req
        Invoke-OpenSSL genrsa -out client.key 2048
        Invoke-OpenSSL req -new -key client.key -subj "/O=Milvus/CN=attu" -out client.csr
        Invoke-OpenSSL x509 -req -days $Days -in client.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out client.pem -extfile client-ext.cnf -extensions v3_req_client
    } finally {
        Remove-Item (Join-Path $TlsDir "*.csr"), (Join-Path $TlsDir "*.srl"), (Join-Path $TlsDir "*.cnf") -ErrorAction SilentlyContinue
    }
}

# Copies tls\ to tls\backup-<timestamp>\ before certificates are replaced
function Backup-Certificates {
    $Existing = Get-ChildItem -Path $TlsDir -File -ErrorAction SilentlyContinue
    if (-not $Existing) { return }
    $BackupDir = Join-Path $TlsDir "backup-$(Get-Date -Format 'yyyyMMdd_HHmmss')"
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    $Existing | Copy-Item -Destination $BackupDir
    Write-Host "Existing certificates backed up to: $BackupDir" -ForegroundColor Green
}

# Milvus TLS lives in user.yaml, in the same form install.ps1 writes with SSL on:
#   common:
#     security:
#       tlsMode: 1          (one-way TLS: clients verify the server, no client certificate needed)
#   tls:
#     serverPemPath / serverKeyPath / caPemPath under /milvus/tls
# https://milvus.io/docs/tls.md
# Only common.security.tlsMode and the top-level tls: block are touched; any other keys under
# common: or common.security: (for example authorizationEnabled) are left as they are.
function Set-MilvusTls([bool]$On) {
    $Lines = New-Object System.Collections.Generic.List[string]
    $Section = ""; $InSecurity = $false; $InTls = $false
    foreach ($Line in ((Read-Text $UserYaml) -replace "`r`n", "`n").TrimEnd("`n").Split("`n")) {
        if ($Line -match "^\S") { $Section = ($Line -split ":", 2)[0]; $InSecurity = $false; $InTls = ($Line -match "^tls:\s*$") }
        elseif ($Section -eq "common" -and $Line -match "^  \S") { $InSecurity = ($Line -match "^  security:\s*$") }
        if ($InTls) { continue }
        if ($InSecurity -and $Line -match "^    tlsMode:") { continue }
        $Lines.Add($Line)
    }
    # Drop a "  security:" left with no children
    for ($i = $Lines.Count - 1; $i -ge 0; $i--) {
        if ($Lines[$i] -match "^  security:\s*$" -and ($i -eq $Lines.Count - 1 -or $Lines[$i + 1] -notmatch "^    ")) { $Lines.RemoveAt($i) }
    }
    if ($On) {
        $Common = $Lines.IndexOf("common:")
        if ($Common -lt 0) { $Lines.Add("common:"); $Common = $Lines.Count - 1 }
        $Security = -1
        for ($i = $Common + 1; $i -lt $Lines.Count -and $Lines[$i] -notmatch "^\S"; $i++) {
            if ($Lines[$i] -match "^  security:\s*$") { $Security = $i; break }
        }
        if ($Security -ge 0) {
            $Lines.Insert($Security + 1, "    tlsMode: 1")
        } else {
            $Lines.Insert($Common + 1, "    tlsMode: 1")
            $Lines.Insert($Common + 1, "  security:")
        }
        foreach ($l in "tls:", "  serverPemPath: /milvus/tls/server.pem", "  serverKeyPath: /milvus/tls/server.key", "  caPemPath: /milvus/tls/ca.pem") { $Lines.Add($l) }
    }
    Write-Text $UserYaml (($Lines -join "`n") + "`n")
}

function Write-NginxConfig([bool]$Https, [string]$ServerName) {
    $Template = "nginx-http.conf"
    if ($Https) { $Template = "nginx-https.conf" }
    $Text = (Read-Text (Join-Path $TemplateDir $Template)).Replace("__SSL_DOMAIN__", $ServerName)
    Write-Text $NginxConf $Text
}

# Applies the change. user.yaml and nginx.conf are mounted files, so Milvus and nginx are restarted
# to re-read them; Attu's ATTU_* paths are environment variables, which "docker-compose restart"
# keeps from before, so Attu is recreated with "up -d".
function Apply-Changes {
    Write-Host "Applying: restarting Milvus, then recreating Attu and restarting nginx..." -ForegroundColor Yellow
    # Out-Host keeps compose's output out of this function's return value
    docker-compose restart standalone | Out-Host
    if ($LASTEXITCODE -ne 0) { Write-Host "docker-compose restart standalone failed" -ForegroundColor Red; return $false }
    for ($i = 0; $i -lt 36; $i++) {
        $Health = docker inspect --format "{{.State.Health.Status}}" milvus-standalone 2>$null
        if ($Health -eq "healthy") { break }
        Start-Sleep -Seconds 5
    }
    if ($Health -ne "healthy") {
        Write-Host "Milvus is not healthy after 3 minutes (status: $Health). Check: docker-compose logs standalone" -ForegroundColor Red
        return $false
    }
    docker-compose up -d | Out-Host
    if ($LASTEXITCODE -ne 0) { Write-Host "docker-compose up -d failed, so Attu may still have its old TLS settings" -ForegroundColor Red; return $false }
    docker-compose restart attu-nginx | Out-Host
    if ($LASTEXITCODE -ne 0) { Write-Host "docker-compose restart attu-nginx failed" -ForegroundColor Red; return $false }
    return $true
}

function Test-CertFiles {
    foreach ($f in "ca.pem", "server.pem", "server.key") {
        if (-not (Test-Path (Join-Path $TlsDir $f))) { return $false }
    }
    return $true
}

if (-not $Domain) { $Domain = Get-EnvValue "SSL_DOMAIN" }
if (-not $Domain) { $Domain = "localhost" }

switch ($Action) {
    "generate" {
        if (-not (Test-Docker)) { Exit-Script 1 }
        if ((Test-Path (Join-Path $TlsDir "server.pem")) -and -not $Force) {
            Write-Host "SSL certificates already exist in tls\. Use -Force to replace them (they are backed up first)." -ForegroundColor Red
            Exit-Script 1
        }
        New-Item -ItemType Directory -Force -Path $TlsDir | Out-Null
        Backup-Certificates
        try {
            Write-Host "Generating CA and certificates for $Domain ($ValidDays days)..." -ForegroundColor White
            # The CA gets 10 years like install.ps1, so renew can re-issue leaf certificates under it
            Invoke-OpenSSL genrsa -out ca.key 2048
            Invoke-OpenSSL req -x509 -new -key ca.key -sha256 -days 3650 -out ca.pem -subj "/O=Milvus/CN=Milvus CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=keyCertSign,cRLSign"
            New-LeafCertificates $Domain $ValidDays
        } catch {
            Write-Host "Certificate generation failed: $($_.Exception.Message)" -ForegroundColor Red
            Exit-Script 1
        }
        Write-Host "Certificates generated in tls\. Run '.\manage-ssl.ps1 enable' to switch SSL on." -ForegroundColor Green
    }

    "install-ca" {
        if (-not $CACertPath -or -not $ServerCertPath -or -not $ServerKeyPath) {
            Write-Host "-CACertPath, -ServerCertPath and -ServerKeyPath are all required." -ForegroundColor Red
            Write-Host "Attu verifies Milvus against the CA certificate, so it is needed even for a public CA." -ForegroundColor Yellow
            Exit-Script 1
        }
        foreach ($p in $CACertPath, $ServerCertPath, $ServerKeyPath) {
            if (-not (Test-Path $p)) { Write-Host "File not found: $p" -ForegroundColor Red; Exit-Script 1 }
        }
        New-Item -ItemType Directory -Force -Path $TlsDir | Out-Null
        Backup-Certificates
        try {
            Copy-Item -Path $CACertPath -Destination (Join-Path $TlsDir "ca.pem") -Force -ErrorAction Stop
            Copy-Item -Path $ServerCertPath -Destination (Join-Path $TlsDir "server.pem") -Force -ErrorAction Stop
            Copy-Item -Path $ServerKeyPath -Destination (Join-Path $TlsDir "server.key") -Force -ErrorAction Stop
        } catch {
            Write-Host "Copying the certificates failed: $($_.Exception.Message). The previous ones are in the backup folder above." -ForegroundColor Red
            Exit-Script 1
        }
        # No client certificate comes with CA-issued certificates: Milvus runs one-way TLS (tlsMode 1),
        # so Attu needs only the CA. Old self-signed client files would not match the new CA.
        Remove-Item (Join-Path $TlsDir "client.pem"), (Join-Path $TlsDir "client.key"), (Join-Path $TlsDir "ca.key") -ErrorAction SilentlyContinue
        Write-Host "Certificates installed in tls\. Run '.\manage-ssl.ps1 enable' to switch SSL on." -ForegroundColor Green
    }

    "enable" {
        if (-not (Test-CertFiles)) {
            Write-Host "tls\ca.pem, tls\server.pem and tls\server.key are needed. Run 'generate' or 'install-ca' first." -ForegroundColor Red
            Exit-Script 1
        }
        if (-not (Test-Path $EnvFile) -or -not (Test-Path $UserYaml)) {
            Write-Host ".env or user.yaml not found in $Root. Run install.ps1 first." -ForegroundColor Red
            Exit-Script 1
        }
        Set-EnvValue "ENABLE_SSL" "true"
        # Attu turns TLS on when ATTU_ROOT_CERT_PATH is set (see the attu service in docker-compose.yml).
        # The client pair is only passed when it exists (generate makes one, install-ca doesn't).
        Set-EnvValue "ATTU_ROOT_CERT_PATH" "/app/tls/ca.pem"
        $ClientKey = ""; $ClientChain = ""
        if ((Test-Path (Join-Path $TlsDir "client.pem")) -and (Test-Path (Join-Path $TlsDir "client.key"))) {
            $ClientKey = "/app/tls/client.key"; $ClientChain = "/app/tls/client.pem"
        }
        Set-EnvValue "ATTU_PRIVATE_KEY_PATH" $ClientKey
        Set-EnvValue "ATTU_CERT_CHAIN_PATH" $ClientChain
        Set-MilvusTls $true
        Write-NginxConfig $true $Domain
        Write-Host "Updated .env, user.yaml and nginx.conf for SSL" -ForegroundColor Green
        if (-not (Apply-Changes)) { Exit-Script 1 }
        Write-Host ""
        Write-Host "SSL enabled." -ForegroundColor Green
        Write-Host "Attu: https on the port mapped to 443 in docker-compose.yml" -ForegroundColor White
        Write-Host "Milvus gRPC on 19530 now needs TLS; clients verify it with tls\ca.pem (server name $Domain)." -ForegroundColor White
    }

    "disable" {
        if (-not (Test-Path $EnvFile) -or -not (Test-Path $UserYaml)) {
            Write-Host ".env or user.yaml not found in $Root. Run install.ps1 first." -ForegroundColor Red
            Exit-Script 1
        }
        Set-EnvValue "ENABLE_SSL" "false"
        foreach ($k in "ATTU_ROOT_CERT_PATH", "ATTU_PRIVATE_KEY_PATH", "ATTU_CERT_CHAIN_PATH") { Set-EnvValue $k "" }
        Set-MilvusTls $false
        Write-NginxConfig $false $Domain
        Write-Host "Updated .env, user.yaml and nginx.conf for plain HTTP (certificates in tls\ are kept)" -ForegroundColor Green
        if (-not (Apply-Changes)) { Exit-Script 1 }
        Write-Host ""
        Write-Host "SSL disabled. Attu: http on the port mapped to 80; Milvus gRPC on 19530 without TLS." -ForegroundColor Green
    }

    "status" {
        Write-Host "Certificates in tls\:" -ForegroundColor White
        foreach ($f in "ca.pem", "ca.key", "server.pem", "server.key", "client.pem", "client.key") {
            $p = Join-Path $TlsDir $f
            if (Test-Path $p) {
                Write-Host "  $f  $((Get-Item $p).Length) bytes" -ForegroundColor Green
            } else {
                Write-Host "  $f  missing" -ForegroundColor Gray
            }
        }
        if ((Test-Path (Join-Path $TlsDir "server.pem")) -and (Test-Docker)) {
            $End = docker run --rm -v "${TlsDir}:/tls" -w /tls alpine/openssl x509 -in server.pem -noout -enddate
            Write-Host "  server.pem expires: $(($End -split '=', 2)[1])" -ForegroundColor White
        }
        Write-Host ""
        Write-Host "Configuration:" -ForegroundColor White
        Write-Host "  .env ENABLE_SSL:           $(Get-EnvValue 'ENABLE_SSL')" -ForegroundColor White
        Write-Host "  .env ATTU_ROOT_CERT_PATH:  $(Get-EnvValue 'ATTU_ROOT_CERT_PATH')" -ForegroundColor White
        $MilvusTls = "off"
        if ((Test-Path $UserYaml) -and ((Read-Text $UserYaml) -match "(?m)^\s+tlsMode:\s*[12]")) { $MilvusTls = "on" }
        Write-Host "  user.yaml Milvus TLS:      $MilvusTls" -ForegroundColor White
        $NginxTls = "off"
        if ((Test-Path $NginxConf) -and ((Read-Text $NginxConf) -match "listen 443 ssl")) { $NginxTls = "on" }
        Write-Host "  nginx.conf HTTPS:          $NginxTls" -ForegroundColor White
    }

    "renew" {
        if (-not (Test-Docker)) { Exit-Script 1 }
        if (-not (Test-Path (Join-Path $TlsDir "ca.key")) -or -not (Test-Path (Join-Path $TlsDir "ca.pem"))) {
            Write-Host "No self-signed CA in tls\ (ca.pem and ca.key) to renew from." -ForegroundColor Red
            Write-Host "Run 'generate -Force' for a new CA, or 'install-ca' with new CA-issued certificates." -ForegroundColor Yellow
            Exit-Script 1
        }
        Backup-Certificates
        try {
            Write-Host "Re-issuing server and client certificates for $Domain ($ValidDays days)..." -ForegroundColor White
            New-LeafCertificates $Domain $ValidDays
        } catch {
            Write-Host "Renewal failed: $($_.Exception.Message)" -ForegroundColor Red
            Exit-Script 1
        }
        if ((Get-EnvValue "ENABLE_SSL") -eq "true") {
            if (-not (Apply-Changes)) { Exit-Script 1 }
        }
        Write-Host "Certificates renewed. The CA is unchanged, so clients that trust tls\ca.pem keep working." -ForegroundColor Green
    }
}

Write-Host ""
Write-Host "SSL management completed!" -ForegroundColor Green
Write-Host "==================================================================" -ForegroundColor Cyan

Pop-Location
