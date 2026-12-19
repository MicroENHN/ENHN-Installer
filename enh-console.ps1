# ENHN Server Console - live startup progress + log monitor.
# Launched automatically by enh-server.ps1 on first run; can also be opened
# manually any time. Closing the window does NOT stop the server.
param([string]$Root = "")

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

if (-not $Root) {
  $Root = Split-Path -Parent $PSScriptRoot
  if ((Split-Path -Leaf $Root) -eq 'scripts') {
    $Root = Split-Path -Parent $Root
  }
}
$logs = Join-Path $Root 'data\logs'
$serverLog = Join-Path $logs 'server.log'
$bootLog = Join-Path $logs 'bootstrap.log'

$stages = @(
  @{ pat = 'env written';                    pct = 5  },
  @{ pat = 'initdb done';                    pct = 20 },
  @{ pat = 'postgres started';               pct = 35 },
  @{ pat = 'database ready';                 pct = 50 },
  @{ pat = 'starting redis';                 pct = 58 },
  @{ pat = 'running migrations';             pct = 68 },
  @{ pat = 'bootstrap complete';             pct = 85 },
  @{ pat = 'api process launched';           pct = 95 },
  @{ pat = 'worker process launched';        pct = 98 },
  @{ pat = 'enh-server.ps1 done';            pct = 100 }
)

$form = New-Object System.Windows.Forms.Form
$form.Text = 'ENHN Server - مراقبة التشغيل'
$form.Size = New-Object System.Drawing.Size(640, 480)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.RightToLeft = 'Yes'
$form.RightToLeftLayout = $true
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Dock = 'Top'
$lblStatus.Height = 26
$lblStatus.TextAlign = 'MiddleCenter'
$lblStatus.Text = 'جاري تشغيل الخادم...'
$lblStatus.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
$form.Controls.Add($lblStatus)

$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Dock = 'Top'
$bar.Height = 18
$bar.Style = 'Continuous'
$bar.Minimum = 0
$bar.Maximum = 100
$form.Controls.Add($bar)

$txt = New-Object System.Windows.Forms.RichTextBox
$txt.Dock = 'Fill'
$txt.ReadOnly = $true
$txt.BackColor = [System.Drawing.Color]::FromArgb(18, 24, 32)
$txt.ForeColor = [System.Drawing.Color]::FromArgb(220, 228, 235)
$txt.Font = New-Object System.Drawing.Font('Consolas', 8.5)
$txt.WordWrap = $false
$form.Controls.Add($txt)

$pnl = New-Object System.Windows.Forms.Panel
$pnl.Dock = 'Bottom'
$pnl.Height = 42
$form.Controls.Add($pnl)

$btnOpen = New-Object System.Windows.Forms.Button
$btnOpen.Text = 'فتح ENHN'
$btnOpen.Size = New-Object System.Drawing.Size(110, 28)
$btnOpen.Location = New-Object System.Drawing.Point(16, 7)
$btnOpen.Add_Click({ Start-Process 'http://localhost:8080' })
$pnl.Controls.Add($btnOpen)

$btnClose = New-Object System.Windows.Forms.Button
$btnClose.Text = 'إغلاق (الخادم يستمر)'
$btnClose.Size = New-Object System.Drawing.Size(160, 28)
$btnClose.Location = New-Object System.Drawing.Point(140, 7)
$btnClose.Add_Click({ $form.Close() })
$pnl.Controls.Add($btnClose)

$script:lastLen = 0
$script:lastBootLen = 0
$script:done = $false

function Read-Tail($path, $maxLines) {
  if (-not (Test-Path $path)) { return @() }
  try {
    $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    $sr = New-Object System.IO.StreamReader($fs)
    $all = $sr.ReadToEnd()
    $sr.Close(); $fs.Close()
    $lines = $all -split "`r?`n"
    if ($lines.Count -gt $maxLines) {
      $lines = $lines[($lines.Count - $maxLines)..($lines.Count - 1)]
    }
    return $lines
  } catch { return @() }
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
  try {
    $sl = Read-Tail $serverLog 400
    $bl = Read-Tail $bootLog 60
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($l in $sl) {
      if ($l -match 'ERROR:') { $out.Add([string]::Format('{0}{1}', [char]0x25CF + ' ', $l)) }
      else { $out.Add($l) }
    }
    if ($bl.Count -gt 0) {
      $out.Add('')
      $out.Add('--- bootstrap.log ---')
      foreach ($l in $bl) { $out.Add($l) }
    }
    $text = ($out -join "`r`n")
    if ($txt.Text -ne $text) {
      $txt.Text = $text
      $txt.SelectionStart = $txt.TextLength
      $txt.ScrollToCaret()
    }
    # stage detection on last server.log lines
    if (-not $script:done) {
      $tail = ($sl | Select-Object -Last 30) -join "`n"
      $pct = 0
      foreach ($s in $stages) {
        if ($tail -match [regex]::Escape($s.pat)) { if ($s.pct -gt $pct) { $pct = $s.pct } }
      }
      if ($pct -gt 0) { $bar.Value = [Math]::Min(100, $pct) }
      if ($pct -ge 100) {
        $script:done = $true
        $lblStatus.Text = 'الخادم جاهز — افتح http://localhost:8080'
        $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(30, 140, 70)
        $form.Text = 'ENHN Server - جاهز'
        try { Start-Process 'http://localhost:8080' } catch {}
      } elseif ($tail -match 'ERROR:') {
        $lblStatus.Text = 'حدث خطأ — راجع السجل بالأسفل'
        $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(200, 60, 60)
      }
    }
  } catch {}
})
$timer.Start()

[void]$form.ShowDialog()
