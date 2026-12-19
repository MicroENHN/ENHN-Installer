# ENHN server orchestrator - prepares config, starts postgres/redis/api.
# Idempotent: safe to run repeatedly (tray menu, autostart, manual).
# PS 5.1 compatible.
param([string]$Root = (Split-Path $PSScriptRoot -Parent))

# Single orchestrator instance — PID-file lock that self-heals.
# (A hung/killed run must not block retries forever: stale or dead-PID
# locks are taken over automatically.)
$dataDirEarly = Join-Path (Split-Path $PSScriptRoot -Parent) 'data'
New-Item -ItemType Directory -Force -Path $dataDirEarly -ErrorAction SilentlyContinue | Out-Null
$lockFile = Join-Path $dataDirEarly 'server.lock'
try {
  if (Test-Path $lockFile) {
    $old = (Get-Content $lockFile -Raw -ErrorAction SilentlyContinue)
    $oldPid = 0; $oldTs = [datetime]::MinValue
    if ($old -match '(\d+)') { $oldPid = [int]$Matches[1] }
    if ($old -match '(\d{4}-\d{2}-\d{2}T[\d:.]+)') { try { $oldTs = [datetime]::Parse($Matches[1]) } catch {} }
    $alive = $oldPid -gt 0 -and [bool](Get-Process -Id $oldPid -ErrorAction SilentlyContinue)
    $fresh = $oldTs -ne [datetime]::MinValue -and ((Get-Date) - $oldTs).TotalMinutes -lt 30
    if ($alive -and $fresh) { exit 0 }   # live orchestrator owns the lock
  }
  "$PID $(Get-Date -Format o)" | Out-File $lockFile -Encoding ascii -Force
} catch {}

# First-run monitor: live progress bar + log window (only until bootstrap done).
$bootFlag = Join-Path $dataDirEarly 'bootstrapped.flag'
$consolePs1 = Join-Path $PSScriptRoot 'enh-console.ps1'
if ((-not (Test-Path $bootFlag)) -and (Test-Path $consolePs1)) {
  try {
    Start-Process powershell.exe -ArgumentList @(
      '-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$consolePs1`"",'-Root',"`"$Root`"")
  } catch {}
}

$ErrorActionPreference = 'Continue'
$Root = (Resolve-Path $Root).Path
$data  = Join-Path $Root 'data'
$logs  = Join-Path $data 'logs'
New-Item -ItemType Directory -Force -Path $logs | Out-Null
$logFile = Join-Path $logs 'server.log'
function Log($m) { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" | Out-File $logFile -Append -Encoding utf8 }
function Fail($m) { Log "ERROR: $m"; exit 1 }

# Spawn a hidden detached process via WMI and wait with timeout.
# Different code path from Start-Process/& — survives environments where
# those hang (AV/EDR blocking child-process creation from powershell).
# Returns exit code, -1 on spawn failure, -2 on timeout.
function Invoke-Hidden([string]$cmdline, [string]$workdir, [int]$timeoutSec) {
  try {
    Log "spawn via WMI: $($cmdline.Substring(0, [Math]::Min(90, $cmdline.Length)))..."
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
      CommandLine = $cmdline; CurrentDirectory = $workdir }
    Log "WMI Create returned=$($r.ReturnValue) pid=$($r.ProcessId)"
    if ($r.ReturnValue -ne 0 -or -not $r.ProcessId) { return -1 }
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
      $p = Get-Process -Id $r.ProcessId -ErrorAction SilentlyContinue
      if (-not $p) { Log "child $($r.ProcessId) exited"; return 0 }
      if ($p.HasExited) { Log "child $($r.ProcessId) exited rc=$($p.ExitCode)"; return $p.ExitCode }
      Start-Sleep -Milliseconds 500
    }
    try { Stop-Process -Id $r.ProcessId -Force -ErrorAction SilentlyContinue } catch {}
    Log "child $($r.ProcessId) timed out after ${timeoutSec}s - killed"
    return -2
  } catch { Log "Invoke-Hidden error: $_"; return -1 }
}

$cfgPath = Join-Path $data 'server.json'
if (-not (Test-Path $cfgPath)) {
  # Self-heal: write the same defaults the installer/tray use.
  $def = '{"mode":"full","port":8080,"bind":"127.0.0.1","publicUrl":"","redis":true,"db":{"type":"local","host":"127.0.0.1","port":55432,"name":"enh","user":"enh","password":""},"facility":"ENHN Healthcare","adminUser":"admin","adminPass":"","autostart":true}'
  try { [IO.File]::WriteAllText($cfgPath, $def, (New-Object System.Text.UTF8Encoding($false))) } catch {}
}
if (-not (Test-Path $cfgPath)) { Fail "server.json not found at $cfgPath" }
try { $cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json }
catch { Fail "server.json parse error: $_" }

$mode  = if ($cfg.mode)  { [string]$cfg.mode }  else { 'full' }
if ($mode -eq 'client') { Log 'client mode - nothing to start'; exit 0 }

$port  = if ($cfg.port)  { [int]$cfg.port }    else { 8080 }
$bind  = if ($cfg.bind)  { [string]$cfg.bind } else { '0.0.0.0' }
$redisOn = ($cfg.redis -ne $false)
$db = $cfg.db
if (-not $db) { $db = [pscustomobject]@{ type='local'; host='127.0.0.1'; port=5432; name='enh'; user='enh'; password='' } }
$dbType = if ($db.type) { [string]$db.type } else { 'local' }
$dbHost = if ($db.host) { [string]$db.host } else { '127.0.0.1' }
$dbPort = if ($db.port) { [int]$db.port } else { if ($dbType -eq 'local') { 55432 } else { 5432 } }
$dbName = if ($db.name) { [string]$db.name } else { 'enh' }
$dbUser = if ($db.user) { [string]$db.user } else { 'enh' }

# ---------- persistent secrets ----------
$secPath = Join-Path $data 'secrets.json'
$sec = $null
if (Test-Path $secPath) {
  try { $sec = Get-Content $secPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
}
if (-not $sec) {
  $chars = 'abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'
  $rnd = { -join (1..48 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] }) }
  $sec = [pscustomobject]@{
    jwt_secret  = & $rnd
    data_key    = & $rnd
    db_password = & $rnd
  }
  $sec | ConvertTo-Json | Set-Content $secPath -Encoding UTF8
}
$dbPass = if ($dbType -eq 'local') { [string]$sec.db_password } else { [string]$db.password }
if (-not $dbPass) { Fail 'database password missing (remote db.password or secrets.db_password)' }

# ---------- CORS origins ----------
$origins = @("http://localhost:$port", "http://127.0.0.1:$port")
try {
  Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254*' -and $_.PrefixOrigin -ne 'WellKnown' } |
    ForEach-Object { $origins += "http://$($_.IPAddress):$port" }
} catch {}
if ($cfg.publicUrl) { $origins += ([string]$cfg.publicUrl).TrimEnd('/') }
$cors = (($origins | Select-Object -Unique) -join ',')

# ---------- write backend/.env ----------
$databaseUrl = "postgresql+asyncpg://$dbUser`:$dbPass@$dbHost`:$dbPort/$dbName"
$envLines = @(
  "DATABASE_URL=`"$databaseUrl`"",
  "REDIS_URL=`"redis://127.0.0.1:6379/0`"",
  "JWT_SECRET=`"$($sec.jwt_secret)`"",
  "DATA_KEY=`"$($sec.data_key)`"",
  "ENVIRONMENT=`"prod`"",
  "CORS_ORIGINS=`"$cors`"",
  "WEB_DIR=`"$(Join-Path $Root 'web')`""
)
$envPath = Join-Path $Root 'backend\.env'
$envLines | Set-Content $envPath -Encoding UTF8
Log "env written -> $envPath (db=$dbType $dbHost`:$dbPort/$dbName port=$port bind=$bind)"

# ---------- helpers ----------
function Test-Port([int]$p) {
  try {
    $c = New-Object System.Net.Sockets.TcpClient
    $iar = $c.BeginConnect('127.0.0.1', $p, $null, $null)
    $ok = $iar.AsyncWaitHandle.WaitOne(400)
    if ($ok -and $c.Connected) { $c.EndConnect($iar); $c.Close(); return $true }
    $c.Close(); return $false
  } catch { return $false }
}

$py  = Join-Path $Root 'runtime\python\python.exe'
$pgb = Join-Path $Root 'runtime\postgres\bin'
$pgdata = Join-Path $data 'pg'
$redisExe = Join-Path $Root 'runtime\redis\redis-server.exe'

# ---------- db_init helpers (used by local + remote paths) ----------
$blog   = Join-Path $logs 'bootstrap.log'
$pyQ    = '"' + $py + '"'
$di     = '"' + (Join-Path $Root 'backend\scripts\db_init.py') + '"'
$diRaw  = Join-Path $Root 'backend\scripts\db_init.py'
$blogQ  = '"' + $blog + '"'
$beDir  = Join-Path $Root 'backend'

# ---------- local postgres ----------
if ($dbType -eq 'local') {
  if (-not (Test-Path (Join-Path $pgdata 'PG_VERSION'))) {
    Log 'initializing postgres data dir...'
    $pwfile = Join-Path $data 'pgpass.txt'
    [IO.File]::WriteAllText($pwfile, [string]$sec.db_password + "`n", [Text.Encoding]::ASCII)
    & (Join-Path $pgb 'initdb.exe') -D $pgdata -U $dbUser -E UTF8 --locale=C `
        --auth-local=scram-sha-256 --auth-host=scram-sha-256 --pwfile=$pwfile 2>&1 |
        Out-File $logFile -Append -Encoding utf8
    if ($LASTEXITCODE -ne 0) { Fail 'initdb failed - see server.log' }
    Log 'initdb done'
  }
  if (-not (Test-Port $dbPort)) {
    Log "starting postgres on :$dbPort ..."
    & (Join-Path $pgb 'pg_ctl.exe') -D $pgdata -l (Join-Path $logs 'postgres.log') `
        -o "-p $dbPort" -w -t 60 start 2>&1 |
        Out-File $logFile -Append -Encoding utf8
    if ($LASTEXITCODE -ne 0) { Fail 'pg_ctl start failed - see logs\postgres.log' }
    Log 'postgres started'
  }
  # ---------- database init — single python process ----------
  # db_init.py does CREATE DATABASE (asyncpg) + alembic + admin bootstrap
  # in-process. Spawned via WMI (detached, self-logging) — immune to the
  # Start-Process/&/pipe hangs seen on some client machines.
  Log 'stage: db-init ensure'
  $pyCli = '"' + $py + '" "' + $diRaw + '" --create-only --log "' + $blog + '"'
  $cpRc = Invoke-Hidden $pyCli $beDir 180
  Log "stage: db-init ensure rc=$cpRc"
  if ($cpRc -eq 0) {
    Log 'database ready'
  } else {
    Log "db-init ensure failed rc=$cpRc - see bootstrap.log (continuing)"
  }
} else {
  Log "remote database $dbHost`:$dbPort/$dbName - skipping local postgres"
}

# ---------- redis (optional) ----------
if ($redisOn -and (Test-Path $redisExe) -and -not (Test-Port 6379)) {
  Log 'starting redis on :6379 ...'
  Start-Process -FilePath $redisExe -WindowStyle Hidden -ArgumentList (
    '--port 6379 --bind 127.0.0.1 --dir "' + $data + '" --logfile "' + (Join-Path $logs 'redis.log') + '" --save "" --appendonly no')
}

# ---------- first-run schema + admin bootstrap ----------
$flag = Join-Path $data 'bootstrapped.flag'
if (-not (Test-Path $flag)) {
  $au = if ($cfg.adminUser) { [string]$cfg.adminUser } else { 'admin' }
  $ap = if ($cfg.adminPass) { [string]$cfg.adminPass } else { '' }
  $fac = if ($cfg.facility) { [string]$cfg.facility } else { 'ENHN Facility' }
  if (-not $ap) {
    $chars = 'abcdefghjkmnpqrstuvwxyzABCDEFGHJKMNPQRSTUVWXYZ23456789'
    $ap = -join (1..16 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
    $ap | Set-Content (Join-Path $data 'admin-credentials.txt') -Encoding UTF8
    Log 'admin password generated -> data\admin-credentials.txt'
  }
  Log 'running migrations + admin bootstrap ...'
  Log 'stage: migrations + bootstrap'
  $miCli = '"' + $py + '" "' + $diRaw + '" --migrate --bootstrap --username "' + $au +
        '" --password "' + $ap + '" --facility "' + $fac + '" --log "' + $blog + '"'
  $cp2Rc = Invoke-Hidden $miCli $beDir 900
  Log "stage: migrations + bootstrap rc=$cp2Rc"
  if ($cp2Rc -eq 0) {
    'ok' | Set-Content $flag -Encoding ASCII
    Log 'bootstrap complete'
  } else {
    Log "db-init failed rc=$cp2Rc - see bootstrap.log"
  }
}

# ---------- api server ----------
if (-not (Test-Port $port)) {
  Log "starting api on ${bind}:$port ..."
  Start-Process -FilePath $py -WindowStyle Hidden -WorkingDirectory (Join-Path $Root 'backend') `
    -ArgumentList @('-m','uvicorn','app.main:app','--host',$bind,'--port',"$port") `
    -RedirectStandardOutput (Join-Path $logs 'api.out.log') `
    -RedirectStandardError  (Join-Path $logs 'api.err.log')
  Log 'api process launched'
} else {
  Log "api already listening on :$port"
}

# ---------- background worker (arq — scheduled jobs: retention,
# national sync, AI campaigns; needs redis) ----------
$workerUp = Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue |
  Where-Object { $_.CommandLine -match 'arq' -and $_.CommandLine -like "*$Root*" }
if ($redisOn -and -not $workerUp) {
  Log 'starting arq worker ...'
  Start-Process -FilePath $py -WindowStyle Hidden -WorkingDirectory (Join-Path $Root 'backend') `
    -ArgumentList @('-m','arq','app.worker.WorkerSettings') `
    -RedirectStandardOutput (Join-Path $logs 'worker.out.log') `
    -RedirectStandardError  (Join-Path $logs 'worker.err.log')
  Log 'worker process launched'
}

Log 'enh-server.ps1 done'
try { Remove-Item $lockFile -Force -ErrorAction SilentlyContinue } catch {}
exit 0
