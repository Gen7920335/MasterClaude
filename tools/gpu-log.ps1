# Logs GPU power/temp/util/mem/clock to CSV every N seconds. Each line is flushed to the physical
# disk immediately so the data survives a sudden power loss.
# Usage: .\gpu-log.ps1 [-Out path] [-IntervalSec 2] [-Count 0]   (Count 0 = run until stopped)
param(
    [string]$Out = ".\gpu-log.csv",
    [ValidateRange(1, 3600)] [int]$IntervalSec = 2,
    [ValidateRange(0, [int]::MaxValue)] [int]$Count = 0
)

if (-not (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) { throw "nvidia-smi not found in PATH." }

# .NET file APIs resolve relative paths against the process directory, not PowerShell's location.
$Out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)
$dir = Split-Path -Parent $Out
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

$header = "index,timestamp,power_w,temp_c,util_pct,mem_mib,clock_mhz"
$query  = "index,timestamp,power.draw,temperature.gpu,utilization.gpu,memory.used,clocks.gr"

# WriteThrough + Flush($true): bypass the OS write cache so lines are on disk before the next sample.
# -ErrorAction Stop: a log that cannot be opened (locked by Excel, say) ends the script here instead of
# looping on a null stream. Not script-wide: nvidia-smi's stderr (2>&1) would then stop it too.
$fs = New-Object System.IO.FileStream($Out, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write,
    [System.IO.FileShare]::ReadWrite, 4096, [System.IO.FileOptions]::WriteThrough) -ErrorAction Stop
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-Line([string]$text) {
    $bytes = $utf8.GetBytes($text + "`r`n")
    $fs.Write($bytes, 0, $bytes.Length)
    $fs.Flush($true)
}

try {
    if ($fs.Length -eq 0) { Write-Line $header }

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $counter = 0
    while ($true) {
        $result = & nvidia-smi "--query-gpu=$query" --format=csv,noheader,nounits 2>&1
        if ($LASTEXITCODE -ne 0 -or -not $result) {
            Write-Warning ("nvidia-smi failed (exit {0}): {1}" -f $LASTEXITCODE, ($result -join ' '))
        } else {
            foreach ($line in @($result)) { if ("$line".Trim()) { Write-Line "$line".Trim() } }
        }

        $counter++
        if ($Count -gt 0 -and $counter -ge $Count) { break }

        # Sleep to the next tick of the fixed grid. After falling behind (sleep mode, a stalled
        # nvidia-smi) this is simply the next tick to come: missed ticks are skipped, not caught up
        # with samples back to back.
        $tick = [long]$IntervalSec * 1000
        $waitMs = $tick - ($clock.ElapsedMilliseconds % $tick)
        Start-Sleep -Milliseconds $waitMs
    }
}
finally {
    if ($fs) { $fs.Dispose() }
}
