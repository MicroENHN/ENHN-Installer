# ENHN server orchestrator - prepares config, starts postgres/redis/api.
# Idempotent: safe to run repeatedly (tray menu, autostart, manual).
# PS 5.1 compatible.
param([string]$Root = (Split-Path $PSScriptRoot -Parent))

# Single orchestrator instance — prevents concurrent initdb/alembic races
# when the tray, autostart and a manual run overlap.
$orchMutex = New-Object System.Threading.Mutex($false, 'Local\ENHN_ServerOrchestrator')
if (-not $orchMutex.WaitOne(0)) { exit 0 }

$ErrorActionPreference = 'Continue'
$Root = (Resolve-Path $Root).Path
$data  = Join-Path $Root 'data'
$logs  = Join-Path $data 'logs'
New-Item -ItemType Directory -Force -Path $logs | Out-Null
$logFile = Join-Path $logs 'server.log'
function Log($m) { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" | Out-File $logFile -Append -Encoding utf8 }
function Fail($m) { Log "ERROR: $m"; exit 1 }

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
  # ensure database exists — run via cmd /c redirection: avoids PS5.1
  # Start-Process stream-redirect quirks that can stall on some machines.
  $env:PGPASSWORD = $dbPass
  $cdb = Join-Path $pgb 'createdb.exe'
  $cOut = Join-Path $logs 'createdb.out.log'
  $cErr = Join-Path $logs 'createdb.err.log'
  $created = $false
  foreach ($try in 1..2) {
    try {
      $inner = '"' + $cdb + '" -h ' + $dbHost + ' -p ' + $dbPort + ' -U ' + $dbUser + ' ' + $dbName +
               ' >"' + $cOut + '" 2>"' + $cErr + '"'
      $cp = Start-Process -FilePath 'cmd.exe' -WindowStyle Hidden -PassThru `
            -ArgumentList ('/d /c "' + $inner + '"')
      if ($cp.WaitForExit(30000)) {
        if ($cp.ExitCode -eq 0) { $created = $true; break }
        # non-zero: db may already exist — verify by connecting
        & (Join-Path $pgb 'psql.exe') -h $dbHost -p $dbPort -U $dbUser -d $dbName -tAc 'select 1' 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $created = $true; break }
      } else {
        try { $cp.Kill() } catch {}
        Log "createdb timed out (attempt $try) - retrying"
        Start-Sleep -Seconds 3
      }
    } catch { Log "createdb attempt $try error: $_" }
  }
  if ($created) { Log 'database ready' } else { Log 'createdb failed - see createdb.err.log' }
  Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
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
  $blog = Join-Path $logs 'bootstrap.log'
  Log 'running alembic upgrade head ...'
  Push-Location (Join-Path $Root 'backend')
  try {
    # cmd /c redirection — avoids PS5.1 native-pipe stalls on some machines
    $pyQ = '"' + $py + '"'
    $blogQ = '"' + $blog + '"'
    $cp = Start-Process -FilePath 'cmd.exe' -WindowStyle Hidden -PassThru `
          -ArgumentList ('/d /c ' + $pyQ + ' -m alembic upgrade head >> ' + $blogQ + ' 2>&1')
    if (-not $cp.WaitForExit(240000)) {
      try { $cp.Kill() } catch {}
      Log 'alembic timed out after 240s - see bootstrap.log'
    }
    $alembicRc = $cp.ExitCode
    if ($alembicRc -eq 0) {
      $au = if ($cfg.adminUser) { [string]$cfg.adminUser } else { 'admin' }
      $ap = if ($cfg.adminPass) { [string]$cfg.adminPass } else { '' }
      $fac = if ($cfg.facility) { [string]$cfg.facility } else { 'ENHN Facility' }
      if (-not $ap) {
        $chars = 'abcdefghjkmnpqrstuvwxyzABCDEFGHJKMNPQRSTUVWXYZ23456789'
        $ap = -join (1..16 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
        $ap | Set-Content (Join-Path $data 'admin-credentials.txt') -Encoding UTF8
        Log 'admin password generated -> data\admin-credentials.txt'
      }
      Log "bootstrapping admin user '$au' ..."
      $ba = '"' + $py + '" "' + (Join-Path $Root 'backend\scripts\bootstrap_admin.py') + '"' +
            ' --username "' + $au + '" --password "' + $ap + '" --facility "' + $fac + '"'
      $cp2 = Start-Process -FilePath 'cmd.exe' -WindowStyle Hidden -PassThru `
             -ArgumentList ('/d /c ' + $ba + ' >> ' + $blogQ + ' 2>&1')
      if (-not $cp2.WaitForExit(120000)) { try { $cp2.Kill() } catch {} }
      $brc = $cp2.ExitCode
      if ($brc -eq 0) { 'ok' | Set-Content $flag -Encoding ASCII; Log 'bootstrap complete' }
      else { Log "bootstrap_admin failed rc=$brc - see bootstrap.log" }
    } else { Log "alembic failed rc=$alembicRc - see bootstrap.log" }
  } finally { Pop-Location }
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

Log 'enh-server.ps1 done'
exit 0
