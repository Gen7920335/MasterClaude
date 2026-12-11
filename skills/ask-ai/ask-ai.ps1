<#
ask-ai.ps1 - let Claude delegate a task to other AI CLIs (Codex, Antigravity, Grok, local llama.cpp)
and collect their final answers. Windows PowerShell 5.1.

Design borrowed from ai-cli-mcp (per-run folders with logs + exit status), PAL clink (role presets as
files, per-CLI JSON adapters), claw-orchestrator (read-only by default per engine, an acceptance -Check
command the agent cannot change, run ledger) and grok-subagent-mcp (scope contract on each task).

Examples
  .\ask-ai.ps1 -To codex -Prompt "Explain this bug" -Files .\a.ps1
  .\ask-ai.ps1 -To all -Role reviewer -Files .\gpu-log.ps1 -Prompt "Review this script"
  .\ask-ai.ps1 -To codex -Write -Cwd D:\proj -Prompt "Fix the failing test" -Check "npm test"
  .\ask-ai.ps1 -List            # providers and whether each is available
  .\ask-ai.ps1 -Show <runId>    # print the results of an earlier run again
#>
[CmdletBinding(DefaultParameterSetName = 'Ask')]
param(
    [Parameter(ParameterSetName = 'Ask')] [string[]]$To = @('codex'),
    [Parameter(ParameterSetName = 'Ask')] [string]$Prompt,
    [Parameter(ParameterSetName = 'Ask')] [string]$PromptFile,
    [Parameter(ParameterSetName = 'Ask')] [string]$Role = 'default',
    [Parameter(ParameterSetName = 'Ask')] [string[]]$Files = @(),
    [Parameter(ParameterSetName = 'Ask')] [switch]$NoInline,
    [Parameter(ParameterSetName = 'Ask')] [string]$Cwd = (Get-Location).Path,
    [Parameter(ParameterSetName = 'Ask')] [switch]$Write,
    [Parameter(ParameterSetName = 'Ask')] [string]$Check,
    [Parameter(ParameterSetName = 'Ask')] [ValidateRange(10, 7200)] [int]$TimeoutSec = 600,
    # "codex=gpt-6.2-sol,grok=grok-4.6" per provider, or a bare value when only one provider is asked.
    [Parameter(ParameterSetName = 'Ask')] [string[]]$Model = @(),
    [Parameter(ParameterSetName = 'Ask')] [string[]]$Effort = @(),
    # Background: start the run as its own hidden process and print {"runId": ...} at once (used by the MasterClaude pane).
    [Parameter(ParameterSetName = 'Ask')] [switch]$Background,
    # Raw: send the prompt exactly as given, with no role text, scope notes, file list or file contents.
    # The sandbox is unchanged: read-only and write mode are set by each CLI's own arguments.
    [Parameter(ParameterSetName = 'Ask')] [switch]$Raw,
    [Parameter(ParameterSetName = 'Ask')] [string]$RunId,
    [Parameter(ParameterSetName = 'List')] [switch]$List,
    [Parameter(ParameterSetName = 'Models')] [switch]$Models,
    [Parameter(ParameterSetName = 'Catalog')] [switch]$Catalog,
    [Parameter(ParameterSetName = 'Cancel')] [string]$Cancel,
    # Account usage limits of one provider as JSON (codex, agy; grok and local report none).
    [Parameter(ParameterSetName = 'Usage')] [ValidateSet('codex', 'agy', 'grok', 'local')] [string]$Usage,
    [Parameter(ParameterSetName = 'Show')] [string]$Show
)

$ErrorActionPreference = 'Stop'
# The hidden worker of a -Background run (-RunId) that fails before its main try/finally (a bad
# argument, a file gone since the parent checked it) still ends the run: run.json gets done = true
# and the error, so the pane stops waiting. Once the worker has written task.md, its finally does that.
trap {
    if ($RunId -and $RunId -match '^\d{8}-\d{6}-[0-9a-f]{6}$') {
        try {
            $rd = Join-Path (Join-Path $env:USERPROFILE '.claude\ask-ai\runs') $RunId
            $rj = Join-Path $rd 'run.json'
            if ((Test-Path -LiteralPath $rj) -and -not (Test-Path -LiteralPath (Join-Path $rd 'task.md'))) {
                $r = Get-Content -Raw -Encoding UTF8 -LiteralPath $rj | ConvertFrom-Json
                if (-not $r.done) {
                    $r.done = $true
                    $r | Add-Member -Force -NotePropertyName error -NotePropertyValue "$($_.Exception.Message)"
                    [IO.File]::WriteAllText($rj, ($r | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))
                }
            }
        } catch {}
    }
    break
}
# Callers such as the pane read stdout as UTF-8; the console default (e.g. CP949) would garble Korean text.
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
$Root    = $PSScriptRoot
$RunsDir = Join-Path $env:USERPROFILE '.claude\ask-ai\runs'
$Utf8    = New-Object System.Text.UTF8Encoding($false)
$Config  = Get-Content -Raw -Encoding UTF8 (Join-Path $Root 'providers.json') | ConvertFrom-Json
$AllCli  = @('codex', 'agy', 'grok')

# ---------- helpers ----------
# Only real .exe files: .cmd/.bat wrappers are parsed by cmd.exe, which breaks multi-line prompts
# and treats & | > in them as command syntax.
# A candidate may hold a * (an app folder whose name changes with each update).
# -Newest: try every candidate and return the one whose `--version` is highest (the Codex server
# offers newer models only to newer clients), instead of the first that exists.
function Find-ExeCandidates($c) {
    $x = [Environment]::ExpandEnvironmentVariables($c)
    if ($x -notmatch '[\\/]') {
        Get-Command $x -CommandType Application -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -match '\.exe$' } | ForEach-Object Source
    }
    elseif ($x -match '\*') { Get-ChildItem -Path $x -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '\.exe$' } | ForEach-Object FullName }
    elseif ($x -match '\.exe$' -and (Test-Path -LiteralPath $x)) { $x }
}
function Get-ExeVersion([string]$exe) {
    try { $r = Invoke-ExeText $exe @('--version') 10; $v = "$($r.out) $($r.err)" } catch { $v = '' }
    if ($v -match '(\d+)\.(\d+)\.(\d+)') { return [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" }
    return [version]'0.0.0'
}
function Resolve-Exe($candidates, [switch]$Newest) {
    $found = @(foreach ($c in $candidates) { Find-ExeCandidates $c })
    if (-not $found.Count) { return $null }
    if (-not $Newest -or $found.Count -eq 1) { return $found[0] }
    if (-not $script:NewestCache) { $script:NewestCache = @{} }
    $key = $found -join '|'
    if (-not $script:NewestCache.ContainsKey($key)) {
        $script:NewestCache[$key] = ($found | Sort-Object -Property @{ Expression = { Get-ExeVersion $_ }; Descending = $true } | Select-Object -First 1)
    }
    return $script:NewestCache[$key]
}
function Resolve-ProviderExe($name) { Resolve-Exe $Config.$name.exe -Newest:([bool]$Config.$name.exe_newest) }

function Stop-Tree([int]$procId) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & taskkill.exe /PID $procId /T /F 2>&1 | Out-Null } finally { $ErrorActionPreference = $old }
}

# Quote one argument per the MSVC/CommandLineToArgvW rules, so quotes, backslashes and newlines
# reach the child intact (PowerShell 5.1's own native-arg passing strips embedded double quotes).
function ConvertTo-WinArg([string]$s) {
    if ($s -and $s -notmatch '[\s"]') { return $s }
    return '"' + (([regex]::Replace($s, '(\\*)"', '$1$1\"')) -replace '(\\+)$', '$1$1') + '"'
}

# Write a whole file at once: a reader (the pane polls every 2 s) sees the old or the new text, never
# a half-written one. Retries briefly when a scanner or reader holds the file.
function Write-FileAtomic([string]$path, [string]$text) {
    $tmp = "$path.$PID.tmp"
    for ($i = 0; ; $i++) {
        try {
            [IO.File]::WriteAllText($tmp, $text, $Utf8)
            # [NullString]: PowerShell would pass $null as "" (an invalid backup path).
            if ([IO.File]::Exists($path)) { [IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [IO.File]::Move($tmp, $path) }
            return
        } catch {
            if ($i -ge 4) {
                # Last resort: a plain overwrite still records the state.
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                [IO.File]::WriteAllText($path, $text, $Utf8); return
            }
            Start-Sleep -Milliseconds 100
        }
    }
}

# A command's output file: UTF-8 when it is valid UTF-8, else the system code page (cmd and many
# Windows tools write CP949 on a Korean system). '' when the file is missing.
function Read-TextAuto([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $b = [IO.File]::ReadAllBytes($path)
    try { return (New-Object Text.UTF8Encoding($false, $true)).GetString($b).TrimStart([char]0xFEFF) }
    catch { return [Text.Encoding]::Default.GetString($b) }
}

# Run a program and return its stdout and stderr as text; stops it after $timeoutSec.
# Start-ExeText + Complete-ExeText run several at once (the catalog asks agy and grok together).
function Start-ExeText([string]$exe, [string[]]$a) {
    $psi = New-Object Diagnostics.ProcessStartInfo $exe
    $psi.Arguments = (@($a) | ForEach-Object { ConvertTo-WinArg $_ }) -join ' '
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    return @{ p = $p; o = $p.StandardOutput.ReadToEndAsync(); e = $p.StandardError.ReadToEndAsync(); what = "$(Split-Path -Leaf $exe) $($a -join ' ')" }
}
function Complete-ExeText($h, [int]$timeoutSec) {
    if (-not $h.p.WaitForExit([Math]::Max(0, $timeoutSec) * 1000)) { Stop-Tree $h.p.Id; throw "$($h.what) did not finish in time" }
    # A child it left behind may keep the pipes open: take what has arrived, never wait on .Result.
    $out = if ($h.o.Wait(5000)) { $h.o.Result } else { '' }
    $err = if ($h.e.Wait(2000)) { $h.e.Result } else { '' }
    return @{ out = $out; err = $err; exit = $h.p.ExitCode }
}
function Invoke-ExeText([string]$exe, [string[]]$a, [int]$timeoutSec) { Complete-ExeText (Start-ExeText $exe $a) $timeoutSec }

function Test-LocalUp {
    try { return ((Invoke-RestMethod $Config.local.health -TimeoutSec 2).status -eq 'ok') } catch { return $false }
}

# llama-server started on demand (providers.json local.server): exe, args, start_timeout_sec.
# Several runs may use it at once, so it is shared: each run that uses it leaves a file named after
# its runId (holding the ask-ai process id) in local-server\users, and the run that ends last stops
# the server, but only one that ask-ai started itself (local-server\owner.json: pid + start time,
# so a reused process id is never mistaken for it). A server started some other way is left on.
$LocalDir = Join-Path (Split-Path $RunsDir) 'local-server'
function Get-LocalServerExe { if ($Config.local.server) { Resolve-Exe @($Config.local.server.exe) } }
function Get-LocalServerModel {
    if (-not $Config.local.server) { return $null }
    $a = @($Config.local.server.args); $i = [array]::IndexOf($a, '-m')
    if ($i -ge 0 -and $i + 1 -lt $a.Count) { return (Split-Path -Leaf ([Environment]::ExpandEnvironmentVariables($a[$i + 1]))) }
}
function Invoke-LocalLock([scriptblock]$body) {
    $m = New-Object Threading.Mutex($false, 'Global\ask-ai-local-server')
    $held = $false
    try { $held = $m.WaitOne(60000) } catch [Threading.AbandonedMutexException] { $held = $true }   # a holder that died still hands it over
    try {
        if (-not $held) { throw 'Another ask-ai run has held the local-server lock for 60 s; try again.' }
        & $body
    } finally { if ($held) { try { $m.ReleaseMutex() } catch {} }; $m.Dispose() }
}
# A process id plus its start time, so a process id the system has reused is never taken for it.
function Test-SameProcess($procId, $ticks) {
    $n = 0
    if (-not [int]::TryParse("$procId", [ref]$n) -or $n -le 0) { return $null }
    # A process id reused by a protected process (StartTime: access denied) or one that just ended is
    # simply not ours.
    try {
        $p = Get-Process -Id $n -ErrorAction SilentlyContinue
        if ($p -and "$($p.StartTime.Ticks)" -eq "$ticks") { return $p }
    } catch {}
    return $null
}
# The server ask-ai started, or $null. -Clean (only inside the lock) removes a stale record.
function Get-OwnedServer([switch]$Clean) {
    $f = Join-Path $LocalDir 'owner.json'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try { $o = Get-Content -Raw -LiteralPath $f | ConvertFrom-Json } catch { return $null }
    $p = Test-SameProcess $o.pid $o.ticks
    if ($p) { return $p }
    if ($Clean) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    return $null
}
# Registers this run as a user of the server and starts the server when needed.
# Returns 'ready', 'starting' (poll Test-LocalUp) or 'none' (no server and none configured).
function Enter-LocalServer([string]$id) {
    Invoke-LocalLock {
        New-Item -ItemType Directory -Force -Path (Join-Path $LocalDir 'users') | Out-Null
        $me = Get-Process -Id $PID
        $userFile = Join-Path $LocalDir "users\$id"
        Write-FileAtomic $userFile "$PID $($me.StartTime.Ticks)"
        try {
            if (Test-LocalUp) { return 'ready' }
            if (Get-OwnedServer -Clean) { return 'starting' }   # another run is starting it
            if (-not $Config.local.server) { Remove-Item -LiteralPath $userFile -Force -ErrorAction SilentlyContinue; return 'none' }
            $exe = Get-LocalServerExe
            if (-not $exe) { throw "llama-server not found ($($Config.local.server.exe))." }
            $argLine = @($Config.local.server.args | ForEach-Object { ConvertTo-WinArg ([Environment]::ExpandEnvironmentVariables($_)) }) -join ' '
            $p = Start-Process -FilePath $exe -ArgumentList $argLine -WorkingDirectory (Split-Path $exe) -WindowStyle Hidden -PassThru `
                -RedirectStandardOutput (Join-Path $LocalDir 'server-stdout.log') -RedirectStandardError (Join-Path $LocalDir 'server.log')
            Write-FileAtomic (Join-Path $LocalDir 'owner.json') (@{ pid = $p.Id; ticks = $p.StartTime.Ticks } | ConvertTo-Json -Compress)
            return 'starting'
        } catch {
            # This run never got to use the server: do not leave it counted as a user.
            Remove-Item -LiteralPath $userFile -Force -ErrorAction SilentlyContinue
            throw
        }
    }
}
# Unregisters this run; when no live run uses the server any more, stops the one ask-ai started.
# Returns $true when it stopped the server.
function Exit-LocalServer([string]$id) {
    Invoke-LocalLock {
        $users = Join-Path $LocalDir 'users'
        Remove-Item -LiteralPath (Join-Path $users $id) -Force -ErrorAction SilentlyContinue
        $alive = @(Get-ChildItem -LiteralPath $users -File -ErrorAction SilentlyContinue | Where-Object {
            # "<pid> <start ticks>"; an empty, unreadable or old-style file counts as a run that died.
            $parts = @(("" + (Get-Content -Raw -LiteralPath $_.FullName -ErrorAction SilentlyContinue)).Trim() -split '\s+')
            $p = if ($parts.Count -eq 2) { Test-SameProcess $parts[0] $parts[1] } else { $null }
            if ($p) { $true } else { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue; $false }   # its run died
        })
        if ($alive.Count) { return $false }
        $s = Get-OwnedServer -Clean
        if (-not $s) { return $false }
        Stop-Tree $s.Id
        $gone = $false; try { $gone = $s.WaitForExit(15000) } catch { $gone = $s.HasExited }
        # Still running: keep owner.json, so the server stays ours and the next run's end stops it.
        if (-not $gone) { throw "llama-server (pid $($s.Id)) did not stop within 15 s; it is still running." }
        Remove-Item -LiteralPath (Join-Path $LocalDir 'owner.json') -Force -ErrorAction SilentlyContinue
        return $true
    }
}

# ---------- account usage (for the pane) ----------
function Format-Window([int]$mins) {
    if ($mins -eq 10080) { return '주간' }
    if ($mins -gt 0 -and $mins % 1440 -eq 0) { return "$($mins / 1440)일" }
    if ($mins -gt 0 -and $mins % 60 -eq 0) { return "$($mins / 60)시간" }
    return "$($mins)분"   # "$mins분" would read as one variable named mins분
}
# Codex: ask its app-server (JSON-RPC over stdio) for the live rate limits of the signed-in account.
function Get-CodexUsage {
    $exe = Resolve-ProviderExe codex
    if (-not $exe) { throw 'codex not found' }
    $psi = New-Object Diagnostics.ProcessStartInfo $exe
    $psi.Arguments = 'app-server'; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $errTask = $p.StandardError.ReadToEndAsync()
        $w = $p.StandardInput; $w.NewLine = "`n"
        # PowerShell's stdin writer may start with a UTF-8 BOM; an empty first line takes it, so the
        # server rejects only that line and reads the rest.
        $w.WriteLine('')
        $w.WriteLine('{"id":1,"method":"initialize","params":{"clientInfo":{"name":"ask_ai","title":"ask-ai","version":"1.0.0"},"capabilities":{}}}')
        $sw = [Diagnostics.Stopwatch]::StartNew(); $t = $p.StandardOutput.ReadLineAsync()
        while ($sw.Elapsed.TotalSeconds -lt 20) {
            if (-not $t.Wait(250)) { continue }
            $l = $t.Result
            if ($null -eq $l) {
                # The server quit before answering: report what it said, not a timeout.
                [void]$p.WaitForExit(3000); $why = if ($errTask.Wait(2000)) { ("" + $errTask.Result).Trim() } else { '' }
                throw "codex app-server exited without an answer$(if ($why) { ': ' + ($why -split "`r?`n" | Select-Object -Last 3) -join ' ' })"
            }
            # Messages are matched by their id field, whatever the key order or spacing.
            $r = $null; try { $r = $l | ConvertFrom-Json } catch {}
            if (-not $r -or $null -eq $r.PSObject.Properties['id']) { $t = $p.StandardOutput.ReadLineAsync(); continue }
            if ("$($r.id)" -eq '1') { $w.WriteLine('{"method":"initialized"}'); $w.WriteLine('{"id":2,"method":"account/rateLimits/read"}') }
            elseif ("$($r.id)" -eq '2') {
                if ($r.error) { throw $r.error.message }
                $rl = $r.result.rateLimits
                $lines = @(foreach ($b in @($rl.primary, $rl.secondary)) { if ($b) {
                    [ordered]@{ label = (Format-Window $b.windowDurationMins); remaining = [math]::Max(0, 100 - [double]$b.usedPercent)
                                resets = $(if ($b.resetsAt) { [DateTimeOffset]::FromUnixTimeSeconds([long]$b.resetsAt).ToString('o') } else { $null }) }
                } })
                $info = @()
                if ($rl.planType) { $info += "플랜 $($rl.planType)" }
                if ($rl.credits -and ($rl.credits.hasCredits -or $rl.credits.unlimited)) { $info += $(if ($rl.credits.unlimited) { '크레딧 무제한' } else { "크레딧 $($rl.credits.balance)" }) }
                $rc = $r.result.rateLimitResetCredits
                if ($rc -and $rc.availableCount -gt 0) { $info += "무료 한도 초기화 $($rc.availableCount)회 남음" }
                if ($rl.rateLimitReachedType) { $info += "한도 도달: $($rl.rateLimitReachedType)" }
                return [ordered]@{ lines = $lines; info = $info }
            }
            $t = $p.StandardOutput.ReadLineAsync()
        }
        throw 'codex app-server did not answer in 20 s'
    } finally { try { Stop-Tree $p.Id } catch {} }
}
# agy: `agy usage --json` lists each model group's weekly and 5-hour buckets.
function Get-AgyUsage {
    $exe = Resolve-ProviderExe agy
    if (-not $exe) { throw 'agy not found' }
    $r = Invoke-ExeText $exe @('usage', '--json') 30
    $raw = "" + $r.out
    $i = $raw.IndexOf('{')
    if ($i -lt 0) {
        $why = (("" + $r.err + " " + $raw).Trim() -replace '\s+', ' ')
        if ($why.Length -gt 300) { $why = $why.Substring(0, 300) }
        throw "agy usage gave no JSON: $why"
    }
    $j = $raw.Substring($i) | ConvertFrom-Json
    $errText = ('' + $r.err).Trim()
    $why = if ($j.error) { if ($j.error.message) { '' + $j.error.message } else { '' + $j.error } } elseif ($r.exit -ne 0) { "exit $($r.exit): $errText" } else { '' }
    # Only real buckets: a missing list must not turn into an empty "0%" bar.
    $lines = @(foreach ($g in @($j.command.data.groups | Where-Object { $_ })) {
        $gname = ($g.name -replace '(?i)\s*models?$', '') -replace '\s+and\s+', '·'
        foreach ($b in @($g.buckets | Where-Object { $_ -and $null -ne $_.remaining_fraction })) {
            $win = switch ($b.window) { 'weekly' { '주간' } '5h' { '5시간' } default { $b.window } }
            [ordered]@{ label = "$gname $win".Trim(); remaining = [math]::Round(100 * [double]$b.remaining_fraction, 1)
                        resets = $(if ($b.reset_time -and $b.reset_time -notmatch '^1970') { $b.reset_time } else { $null }) }
        }
    })
    if (-not $lines.Count) { throw "agy usage listed no limits$(if ($why) { ": $why" })" }
    return [ordered]@{ lines = $lines; info = @() }
}

function Get-Providers {
    foreach ($n in $AllCli) {
        $exe = Resolve-ProviderExe $n
        [pscustomobject]@{ name = $n; label = $Config.$n.label; available = [bool]$exe; detail = $(if ($exe) { $exe } else { 'not found' }) }
    }
    $up = Test-LocalUp
    $srv = if (-not $up) { Get-LocalServerExe }
    [pscustomobject]@{ name = 'local'; label = $Config.local.label; available = ($up -or [bool]$srv)
        detail = $(if ($up) { $Config.local.http } elseif ($srv) { "starts on demand: $srv" } else { 'llama-server not running' }) }
}

function Show-Run($dir) {
    foreach ($p in Get-ChildItem -LiteralPath $dir -Directory | Sort-Object Name) {
        $mf = Join-Path $p.FullName 'meta.json'
        # An agent folder made just before a failure (or still starting) may have no meta.json yet.
        if (-not (Test-Path -LiteralPath $mf)) { Write-Output "===== $($p.Name) | not started =====`n"; continue }
        $meta = Get-Content -Raw -Encoding UTF8 -LiteralPath $mf | ConvertFrom-Json
        $res  = Join-Path $p.FullName 'result.md'
        Write-Output ("===== {0} ({1}) | {2} {3} | {4} | {5}s{6} =====" -f $meta.provider, $meta.label, $meta.model, $meta.effort, $meta.status, $meta.seconds, $(if ($meta.exit -ne $null) { " | exit $($meta.exit)" } else { '' }))
        # Whoever checks the answer must know which files the agent did not get in full.
        if ($meta.warning) { Write-Output "WARNING: files did not fit the prompt - $($meta.warning)" }
        if (Test-Path -LiteralPath $res) { Write-Output ("" + (Get-Content -Raw -Encoding UTF8 -LiteralPath $res)).Trim() }
        if ($meta.status -ne 'ok') {
            $err = Join-Path $p.FullName 'stderr.log'
            if (Test-Path -LiteralPath $err) { Write-Output '--- stderr (tail) ---'; Get-Content -Encoding UTF8 -LiteralPath $err -Tail 8 }
        }
        Write-Output ''
    }
    $chk = Join-Path $dir 'check.json'
    if (Test-Path -LiteralPath $chk) {
        $c = Get-Content -Raw -Encoding UTF8 -LiteralPath $chk | ConvertFrom-Json
        Write-Output ("===== check: {0} -> {1} (exit {2}) =====" -f $c.command, $c.verdict, $c.exit)
        Write-Output $c.tail
    }
    $rj = Join-Path $dir 'run.json'
    if (Test-Path -LiteralPath $rj) { $re = (Get-Content -Raw -Encoding UTF8 -LiteralPath $rj | ConvertFrom-Json).error; if ($re) { Write-Output "===== run error: $re =====" } }
    Write-Output "[run folder] $dir"
}


function Show-Models {
    $info = Get-ModelInfo
    foreach ($n in ($AllCli + 'local')) {
        $note = switch ($n) { 'codex' { '; default model from ~/.codex/config.toml' } 'local' { ' = thinking mode' } default { '' } }
        Write-Output "== $n$note"
        if (-not $info.models[$n].Count) { Write-Output $(if ($n -eq 'local') { '  (llama-server not configured)' } else { '  (no models found)' }); Write-Output ''; continue }
        foreach ($id in $info.models[$n]) {
            $e = @($info.modelEfforts[$n][$id]); $d = $info.defaultEffort[$n][$id]
            Write-Output ("  {0,-34} efforts: {1}{2}" -f $id, $(if ($e.Count) { $e -join ', ' } else { '(none)' }), $(if ($d) { "  (default $d)" } else { '' }))
        }
        Write-Output ''
    }
    $cfg = Join-Path $env:USERPROFILE '.codex\config.toml'
    if (Test-Path $cfg) { Get-Content $cfg | Where-Object { $_ -match '^(model|model_reasoning_effort)\s*=' } | ForEach-Object { "codex config: $_" } }
}
# Parse "codex=x,grok=y" (or a bare "x" when exactly one provider is asked) into a hashtable.
function ConvertTo-PerProvider([string[]]$items, [string[]]$targets, [string]$what) {
    $h = @{}
    foreach ($i in $items) { foreach ($p in ($i -split ',')) {
        $p = $p.Trim(); if (-not $p) { continue }
        if ($p -match '^([a-z]+)=(.+)$') {
            if ($Matches[1] -notin $targets) { throw "-$what names '$($Matches[1])', which is not in -To ($($targets -join ', '))." }
            $h[$Matches[1]] = $Matches[2].Trim()
        }
        elseif ($targets.Count -eq 1) { $h[$targets[0]] = $p }
        else { throw "-$what '$p' is ambiguous with several providers; write it as provider=value, e.g. codex=$p." }
    } }
    return $h
}

# ---------- models and the efforts each one has ----------
# Read from what each CLI reports, so a refresh follows new models and efforts without code changes:
# codex from its model cache (supported_reasoning_levels per model), agy from `agy models` (ids end
# in the effort: gemini-4-neon-xhigh), grok and local have one list for every model (providers.json).
# Returns @{ models = @{provider = ids}; modelEfforts = @{provider = @{id = efforts}}; defaultEffort = @{provider = @{id = effort}} }.
function Get-ModelInfo {
    $models = [ordered]@{ codex = @(); agy = @(); grok = @(); local = @() }
    $me = [ordered]@{ codex = [ordered]@{}; agy = [ordered]@{}; grok = [ordered]@{}; local = [ordered]@{} }
    $de = [ordered]@{ codex = [ordered]@{}; agy = [ordered]@{}; grok = [ordered]@{}; local = [ordered]@{} }

    $cache = Join-Path $env:USERPROFILE '.codex\models_cache.json'
    if (Test-Path $cache) {
        try {
            # ConvertFrom-Json in PS 5.1 fails on this file, so use the .NET serializer.
            Add-Type -AssemblyName System.Web.Extensions
            $ser = New-Object Web.Script.Serialization.JavaScriptSerializer; $ser.MaxJsonLength = [int]::MaxValue
            $j = $ser.DeserializeObject((Get-Content -Raw -Encoding UTF8 $cache))
            foreach ($m in @($j['models'])) {
                # One odd entry (no list of efforts, not an object) is skipped, never the rest.
                try {
                    if (-not $m -or $m['visibility'] -ne 'list' -or -not $m['slug']) { continue }
                    $id = $m['slug']
                    $lv = @(@($m['supported_reasoning_levels']) | Where-Object { $_ } | ForEach-Object { try { $_['effort'] } catch {} } | Where-Object { $_ })
                    $models.codex += $id; $me.codex[$id] = $lv
                    if ($m['default_reasoning_level']) { $de.codex[$id] = $m['default_reasoning_level'] }
                } catch {}
            }
        } catch {}
    }

    # agy and grok are asked at the same time, 40 s in all: one stuck CLI costs that, not twice.
    $started = @{}
    foreach ($n in 'agy', 'grok') { $x = Resolve-ProviderExe $n; if ($x) { try { $started[$n] = Start-ExeText $x @('models') } catch {} } }
    $deadline = (Get-Date).AddSeconds(40)
    $linesOf = @{}
    foreach ($n in $started.Keys) {
        try { $r = Complete-ExeText $started[$n] ([int]($deadline - (Get-Date)).TotalSeconds); $linesOf[$n] = ("" + $r.out + "`n" + $r.err) -split "`r?`n" } catch { $linesOf[$n] = @() }
    }

    if ($started.agy) {
        $order = @('low', 'medium', 'high', 'xhigh', 'max', 'ultra')
        foreach ($line in $linesOf.agy) {
            if ($line -notmatch '^([a-z0-9][\w.-]+)\t') { continue }
            $id = $Matches[1]
            if ($id -match '^(.+)-(low|medium|high|xhigh|max|ultra)$') { $base = $Matches[1]; $e = $Matches[2] } else { $base = $id; $e = $null }
            if (-not $me.agy.Contains($base)) { $me.agy[$base] = @(); $models.agy += $base }
            if ($e) { $me.agy[$base] = @(@($me.agy[$base]) + $e | Sort-Object { $order.IndexOf($_) }) }
        }
    }

    if ($started.grok) { $models.grok = @($linesOf.grok | ForEach-Object { if ($_ -match '^\s+[*-]\s+([\w.-]+)') { $Matches[1] } }) }
    foreach ($id in $models.grok) { $me.grok[$id] = @($Config.grok.efforts) }

    try { $models.local = @((Invoke-RestMethod $Config.local.models_url -TimeoutSec 3).data | ForEach-Object { Split-Path -Leaf $_.id }) }
    catch { $m = Get-LocalServerModel; if ($m) { $models.local = @($m) } }
    foreach ($id in $models.local) { $me.local[$id] = @($Config.local.efforts) }

    return @{ models = $models; modelEfforts = $me; defaultEffort = $de }
}

# The efforts a model takes, from the list the last -Catalog saved; $null when unknown.
function Get-KnownEfforts([string]$provider, [string]$model) {
    $f = Join-Path (Split-Path $RunsDir) 'model-efforts.json'
    if (-not $model -or -not (Test-Path -LiteralPath $f)) { return $null }
    try { $all = Get-Content -Raw -Encoding UTF8 -LiteralPath $f | ConvertFrom-Json } catch { return $null }
    $p = $all.$provider; if (-not $p) { return $null }
    $prop = $p.PSObject.Properties[$model]
    if (-not $prop) { return $null }
    return ,@($prop.Value)
}

# Machine-readable catalog for the MasterClaude pane: availability, models, efforts per model, defaults.
function Get-Catalog {
    $info = Get-ModelInfo
    # Saved for the checks before a run (Get-KnownEfforts). The folder does not exist before the first run.
    New-Item -ItemType Directory -Force -Path (Split-Path $RunsDir) | Out-Null
    try { Write-FileAtomic (Join-Path (Split-Path $RunsDir) 'model-efforts.json') ($info.modelEfforts | ConvertTo-Json -Depth 5 -Compress) } catch {}
    $efforts = [ordered]@{}; $defaults = [ordered]@{}
    foreach ($n in ($AllCli + 'local')) {
        $efforts[$n] = @($Config.$n.efforts)
        $defaults[$n] = [ordered]@{ model = $Config.$n.defaults.model; effort = $Config.$n.defaults.effort }
    }
    $roles = @(Get-ChildItem (Join-Path $Root 'roles') -Filter *.md | ForEach-Object BaseName)
    [ordered]@{
        providers = @(Get-Providers | ForEach-Object { [ordered]@{ name = $_.name; label = $_.label; available = $_.available; detail = $_.detail } })
        models = $info.models; efforts = $efforts; modelEfforts = $info.modelEfforts; defaultEffort = $info.defaultEffort
        defaults = $defaults; roles = $roles; runsDir = $RunsDir
    }
}
# ---------- non-ask modes ----------
if ($List) { Get-Providers | Format-Table name, available, label, detail -AutoSize | Out-String -Width 250; return }
if ($Models) { Show-Models; return }
if ($Catalog) {
    $json = Get-Catalog | ConvertTo-Json -Depth 6 -Compress
    # Cache for the "모델교체" card flow, which reads it instead of calling the CLIs before each card.
    try { Write-FileAtomic (Join-Path (Split-Path $RunsDir) 'catalog-cache.json') $json } catch {}
    $json; return
}
# A run id is only ever "yyyyMMdd-HHmmss-xxxxxx": anything else (..\.., a path) is refused.
$RunIdPattern = '^\d{8}-\d{6}-[0-9a-f]{6}$'
if ($Cancel) {
    if ($Cancel -notmatch $RunIdPattern) { throw "'$Cancel' is not a run id." }
    $d = Join-Path $RunsDir $Cancel; if (-not (Test-Path -LiteralPath (Join-Path $d 'run.json'))) { throw "No run '$Cancel'" }
    # The run's own loop sees this file, stops its agents (and the local request) and frees the server.
    [IO.File]::WriteAllText((Join-Path $d 'cancel'), 'cancel', $Utf8)
    # A worker that is gone (killed, PC restarted) never reads it: close the run here instead, so the
    # pane stops waiting.
    $rj = Join-Path $d 'run.json'; $wj = Join-Path $d 'worker.json'
    $r = Get-Content -Raw -Encoding UTF8 -LiteralPath $rj | ConvertFrom-Json
    if (-not $r.done -and (Test-Path -LiteralPath $wj)) {
        $w = Get-Content -Raw -Encoding UTF8 -LiteralPath $wj | ConvertFrom-Json
        if (-not (Test-SameProcess $w.pid $w.ticks)) {
            # Its agents may still be running (a write agent still editing): stop them first.
            foreach ($mf in Get-ChildItem -LiteralPath $d -Directory | ForEach-Object { Join-Path $_.FullName 'meta.json' } | Where-Object { Test-Path -LiteralPath $_ }) {
                try {
                    $m = Get-Content -Raw -Encoding UTF8 -LiteralPath $mf | ConvertFrom-Json
                    if ($m.status -notin 'running', 'waiting') { continue }
                    if ($m.pid -and (Test-SameProcess $m.pid $m.ticks)) { Stop-Tree $m.pid }
                    # The local model: its run was a user of llama-server; let the server go when no one else uses it.
                    if ($m.provider -eq 'local') {
                        try { if (Exit-LocalServer $Cancel) { $m.server = "$($m.server), stopped after use" } } catch { $m.server = "$($m.server), not released: $($_.Exception.Message)" }
                    }
                    $m.status = 'cancelled'; Write-FileAtomic $mf ($m | ConvertTo-Json)
                } catch {}
            }
            $r.done = $true; $r.cancelled = $true
            $r | Add-Member -Force -NotePropertyName error -NotePropertyValue 'The run''s worker process had stopped; closed on cancel.'
            Write-FileAtomic $rj ($r | ConvertTo-Json -Depth 4)
            Write-Output "worker was gone; run $Cancel closed"; return
        }
    }
    Write-Output "cancel requested for $Cancel"; return
}
if ($Usage) {
    $u = [ordered]@{ provider = $Usage; at = (Get-Date).ToString('o'); lines = @(); info = @(); note = ''; error = '' }
    try {
        switch ($Usage) {
            'codex' { $r = Get-CodexUsage; $u.lines = $r.lines; $u.info = $r.info }
            'agy'   { $r = Get-AgyUsage;   $u.lines = $r.lines; $u.info = $r.info }
            'grok'  { $u.note = 'Grok CLI는 계정 사용량을 알려주지 않아요.' }
            'local' { $u.note = '로컬 모델: 사용량 제한 없음' }
        }
    } catch { $u.error = "$($_.Exception.Message)" }
    $u | ConvertTo-Json -Depth 5 -Compress; return
}
if ($Show) { if ($Show -notmatch $RunIdPattern) { throw "'$Show' is not a run id." }; $d = Join-Path $RunsDir $Show; if (-not (Test-Path -LiteralPath $d)) { throw "No run '$Show' in $RunsDir" }; Show-Run $d; return }

# ---------- guard rails ----------
# Recursion guard: a delegated agent must not delegate again (none of the reference projects had one).
if ([int]("0" + $env:ASK_AI_DEPTH) -ge 1) { throw "ask-ai: refusing nested delegation (ASK_AI_DEPTH=$env:ASK_AI_DEPTH)." }
if (-not $Prompt -and -not $PromptFile) { throw "Give -Prompt or -PromptFile." }
if ($PromptFile) {
    if (-not (Test-Path -LiteralPath $PromptFile -PathType Leaf)) { throw "-PromptFile: '$PromptFile' does not exist." }
    $Prompt = "" + (Get-Content -Raw -Encoding UTF8 -LiteralPath $PromptFile)
}
if (-not $Prompt.Trim()) { throw "The task is empty." }
if ($Raw -and $Files.Count) { throw "-Raw sends the prompt alone; name the files in the prompt instead of -Files." }
if ($Raw) { $Role = 'default' }   # not used for the text; keeps run.json valid

$targets = @()
foreach ($t in $To) { foreach ($x in ($t -split ',')) { $x = $x.Trim().ToLower(); if ($x -eq 'all') { $targets += $AllCli } elseif ($x) { $targets += $x } } }
$targets = @($targets | Select-Object -Unique)
if (-not $targets.Count) { throw "-To names no provider. Use: $($AllCli -join ', '), local, all" }
foreach ($t in $targets) { if ($t -notin ($AllCli + 'local')) { throw "Unknown provider '$t'. Use: $($AllCli -join ', '), local, all" } }
if ($Write -and $targets.Count -gt 1) { throw "-Write works with one provider at a time (two writers must not edit the same files)." }
if ($Write -and 'local' -in $targets) { throw "The local model has no file tools; -Write is not supported for it." }

$modelFor  = ConvertTo-PerProvider $Model  $targets 'Model'
$effortFor = ConvertTo-PerProvider $Effort $targets 'Effort'
if ($modelFor.ContainsKey('local')) { throw "The local model is whatever llama-server was started with; restart the server with another .gguf to change it." }
foreach ($t in $targets) {
    if (-not $modelFor.ContainsKey($t)  -and $Config.$t.defaults.model)  { $modelFor[$t]  = $Config.$t.defaults.model }
    # A default effort the chosen model does not take is left out (an explicit -Effort is still checked below).
    if (-not $effortFor.ContainsKey($t) -and $Config.$t.defaults.effort) {
        $d = $Config.$t.defaults.effort
        $m = if ($Config.$t.model_effort_suffix -and $modelFor[$t]) { $modelFor[$t] -replace '-(low|medium|high|xhigh|max|ultra)$', '' } else { $modelFor[$t] }
        $known = Get-KnownEfforts $t $m
        $ok = if ($null -ne $known) { $d -in @($known) } else { $d -in @($Config.$t.efforts) }
        if ($ok) { $effortFor[$t] = $d }
    }
    # agy ids carry the effort ("gemini-4-neon-high"); with an explicit -Effort, drop the suffix so the two don't conflict.
    if ($Config.$t.model_effort_suffix -and $modelFor[$t] -and $effortFor[$t]) {
        $modelFor[$t] = $modelFor[$t] -replace '-(low|medium|high|xhigh|max|ultra)$', ''
    }
    # Efforts differ per model (gemini-4-neon has no max, gpt-6.2-sol has ultra): check against what the
    # last -Catalog read for this model, else the provider's list, so a bad pick fails here with the choices.
    if ($effortFor.ContainsKey($t)) {
        $known = Get-KnownEfforts $t $modelFor[$t]
        $allowed = if ($null -ne $known) { $known } else { @($Config.$t.efforts) }
        $who = if ($null -ne $known) { "$t model $($modelFor[$t])" } else { $t }
        if (-not @($allowed).Count) { throw "$who has no effort setting; leave out -Effort for $t." }
        if ($effortFor[$t] -notin $allowed) { throw "Effort '$($effortFor[$t])' is not available for $who. Use: $(@($allowed) -join ', ')" }
    }
}

$roleFile = Join-Path $Root "roles\$Role.md"
if ($Role -notmatch '^[\w-]+$' -or -not (Test-Path -LiteralPath $roleFile)) { throw "Unknown role '$Role'. Roles: " + ((Get-ChildItem -LiteralPath (Join-Path $Root 'roles') -Filter *.md | ForEach-Object BaseName) -join ', ') }
$Cwd   = (Resolve-Path -LiteralPath $Cwd).Path
# Several paths may be given as one string separated by | , or ; (| cannot occur in a Windows path).
# A path that itself holds , or ; is kept whole: pieces are joined back while they do not name an
# existing path on their own ("D:\a,b\c.txt" stays one path, "x.ps1,y.ps1" becomes two).
function Split-PathList([string]$s) {
    # A joined candidate may hold quotes ("a.ps1", "b.ps1"), which .NET refuses as a path: not a path.
    $exists = { param($p) $p = $p.Trim().Trim('"').Trim(); try { $p -and (Test-Path -LiteralPath $(if ([IO.Path]::IsPathRooted($p)) { $p } else { Join-Path $Cwd $p })) } catch { $false } }
    foreach ($part in ($s -split '\|')) {
        $tok = [regex]::Split($part, '([,;])')   # pieces at even indexes, separators at odd ones
        $i = 0
        while ($i -lt $tok.Count) {
            # The longest run of pieces that names an existing path wins ("report,final.txt" over
            # "report" when both exist); none: the piece itself is reported (and fails as missing).
            $cur = $tok[$i]; $next = $i + 2
            for ($j = $tok.Count - 1; $j -gt $i; $j -= 2) {
                $try = -join $tok[$i..$j]
                if (& $exists $try) { $cur = $try; $next = $j + 2; break }
            }
            $i = $next
            $x = $cur.Trim().Trim('"').Trim(); if ($x) { $x }
        }
    }
}
$Files = @($Files | ForEach-Object { Split-PathList $_ } |
          ForEach-Object { if ([IO.Path]::IsPathRooted($_)) { $_ } else { Join-Path $Cwd $_ } } |
          ForEach-Object { if (-not (Test-Path -LiteralPath $_)) { throw "-Files: '$_' does not exist." }; (Resolve-Path -LiteralPath $_).Path } |
          # "D:\proj\" and "D:\proj" are the same folder; a drive root keeps its "D:\".
          ForEach-Object { if ($_.Length -gt 3) { $_.TrimEnd('\') } else { $_ } } | Select-Object -Unique)
# A folder in -Files stands for the text files under it (skipping .git, node_modules, build output and
# the like, binaries and files over 1 MB), so a whole project can be handed over. Up to 300 files.
# Skipped folders are never entered, so a big node_modules costs nothing.
$SkipDirNames = '^(\.git|\.hg|\.svn|node_modules|\.venv|venv|__pycache__|bin|obj|dist|build|out|target|\.next|\.cache|runs)$'
function Test-TextFile([string]$path) {
    try {
        $fs = [IO.File]::OpenRead($path)
        try { $buf = New-Object byte[] 4096; $n = $fs.Read($buf, 0, 4096) } finally { $fs.Dispose() }
        # UTF-16 text (PowerShell 5.1's > writes it) is full of zero bytes; its BOM says it is text.
        if ($n -ge 2 -and (($buf[0] -eq 0xFF -and $buf[1] -eq 0xFE) -or ($buf[0] -eq 0xFE -and $buf[1] -eq 0xFF))) { return $true }
        return -not ([Array]::IndexOf($buf, [byte]0, 0, $n) -ge 0)
    } catch { return $false }
}
# Files that usually hold keys or passwords are never taken from a folder (a file named on its own is
# still sent); the prompt names them so the agent knows they were left out.
$SecretNames = '^(\.env(\..*)?|\.npmrc|\.pypirc|\.netrc|\.git-credentials|credentials(\..*)?|secrets?(\..*)?|id_(rsa|dsa|ecdsa|ed25519)(\.pub)?|.*\.(pem|key|pfx|p12|jks|keystore|kdbx|ppk))$'
$SkippedSecrets = New-Object Collections.Generic.List[string]
# Up to $max files, in path order within each folder (for content: text files, secrets left out); the walk stops there, so a folder with
# hundreds of thousands of files costs no more than the limit. A cancel ends it early.
function Get-FolderFiles([string]$root, [int]$max, [string]$cancelPath, [bool]$forContent = $true) {
    $stack = New-Object Collections.Stack; $stack.Push($root); $n = 0; $seen = 0
    while ($stack.Count -and $n -lt $max) {
        $d = $stack.Pop()
        try { $subs = [IO.Directory]::GetDirectories($d); $files = [IO.Directory]::GetFiles($d) } catch { continue }
        [Array]::Sort($subs, [StringComparer]::OrdinalIgnoreCase); [Array]::Sort($files, [StringComparer]::OrdinalIgnoreCase)
        for ($k = $subs.Count - 1; $k -ge 0; $k--) {   # pushed in reverse so they are popped in order
            $s = $subs[$k]
            if ((Split-Path -Leaf $s) -match $SkipDirNames) { continue }
            try { if ([IO.File]::GetAttributes($s) -band [IO.FileAttributes]::ReparsePoint) { continue } } catch { continue }   # no junction loops
            $stack.Push($s)
        }
        foreach ($f in $files) {
            if ($cancelPath -and (++$seen % 200 -eq 0) -and (Test-Path -LiteralPath $cancelPath)) { return }
            # A broken link or a file deleted meanwhile is skipped, not fatal.
            try {
                $i = New-Object IO.FileInfo $f
                if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                if ($i.Length -le 0 -or $i.Length -gt 1MB) { continue }
                if ($forContent) {
                    if ($i.Name -match $SecretNames) { $SkippedSecrets.Add($f); continue }
                    if (-not (Test-TextFile $f)) { continue }
                }
                $f; if (++$n -ge $max) { break }
            } catch {}
        }
    }
}
# Up to 300 files in all. Past that, files named one by one are listed in $OverLimit, and $DirsCut says
# a folder had more text files than were taken.
$InlineFiles = @(); $OverLimit = @(); $DirsCut = $false
# A -Background parent only checks the arguments and hands them on; its worker reads the folders.
# With -NoInline only the local model gets file text, so the folders are read only for it.
if (-not $Background -and (-not $NoInline -or 'local' -in $targets)) {
    $scanCancel = if ($RunId) { Join-Path $RunsDir "$RunId\cancel" } else { '' }
    # Not $list: PowerShell names are case-blind, and that is the -List switch.
    $picked = New-Object Collections.Generic.List[string]
    $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)   # D:\SRC\a.ts = d:\src\a.ts
    foreach ($p in $Files) {
        if (Test-Path -LiteralPath $p -PathType Container) {
            if ($picked.Count -ge 300) { $DirsCut = $true; continue }
            # One more than fits, to tell "all of it fit" from "some was left".
            # Asked for one more than is free: getting that many means the folder had more, even when
            # some of them were already taken.
            $free = 300 - $picked.Count
            $got = @(Get-FolderFiles $p ($free + 1) $scanCancel)
            if ($got.Count -gt $free) { $DirsCut = $true }
            foreach ($f in $got) { if ($picked.Count -lt 300 -and $seen.Add($f)) { $picked.Add($f) } }
        } elseif ($seen.Contains($p)) { continue }
        elseif ($picked.Count -ge 300) { $OverLimit += $p }
        else { [void]$seen.Add($p); $picked.Add($p) }
    }
    $InlineFiles = @($picked)
}
# Folders of -Files that lie outside -Cwd: agy run headless may read only inside its workspace, so they
# are added to it (providers.json dir_args); a CLI reading the rest of a cut-off file needs them too.
$ExtraDirs = @(foreach ($p in $Files) {
    $d = if (Test-Path -LiteralPath $p -PathType Container) { $p } else { Split-Path -Parent $p }
    if (-not ($d.TrimEnd('\') + '\').StartsWith($Cwd.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { $d }
}) | Select-Object -Unique
# Never in write mode: an added folder becomes part of what the agent may edit, and the write scope is
# the working directory only.
# The agent can read the files past its inline limit itself only when it may reach them: in write mode
# a file outside the working folder is out of its reach.
$CanReadRest = -not ($Write -and $ExtraDirs.Count)
if ($Write) { $ExtraDirs = @() }

# ---------- build the task text (scope contract, after grok-subagent-mcp) ----------
$mode = if ($Write) { 'write' } else { 'read' }
$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine((Get-Content -Raw -Encoding UTF8 -LiteralPath $roleFile).Trim()).AppendLine()
[void]$sb.AppendLine("## Scope")
[void]$sb.AppendLine("- Working directory: $Cwd")
$readOnlyLine = "- READ-ONLY: do not create, modify or delete any file, and do not run commands that change state."
if (-not $Write) { [void]$sb.AppendLine($readOnlyLine) }
if ($Write) { [void]$sb.AppendLine("- You MAY edit files, but only inside the working directory. Do not commit, push, delete unrelated files or install software.") }

if ($Check) { [void]$sb.AppendLine("- Acceptance: the caller will run ``$Check`` afterwards; the task is done only if it passes. Do not edit the check itself.") }
if ($Files.Count -and $NoInline) {
    [void]$sb.AppendLine("- Relevant files (read them yourself):"); foreach ($f in $Files) { [void]$sb.AppendLine("  - $f") }
}
[void]$sb.AppendLine().AppendLine("## Task").AppendLine($Prompt.Trim())
$head = $sb.ToString()

# Inline file contents by default: headless read-only CLIs on Windows often cannot use their file tools
# (agy plan mode auto-denies read_file, Codex's read-only sandbox failed to spawn its shell), so give
# them the text directly. Each provider has its own budget (providers.json inline_files_max_chars):
# agy takes the prompt as a command-line argument (Windows caps a command line at 32,767 chars), codex
# reads it from stdin and grok from a file, and the local model has a small context.
# Returns the task text and a warning naming every file that was cut or left out ('' when none).
function Get-InlineBudget([string]$t) {
    $v = $Config.$t.inline_files_max_chars
    if ($v) { [int]$v } else { 24000 }
}
function Add-FileContents([string]$text, [int]$budget, [bool]$canRead) {
    if (-not $InlineFiles.Count -and -not $OverLimit.Count -and -not $SkippedSecrets.Count) { return @{ text = $text; warning = '' } }
    $cut = @(); $left = @()
    $body = New-Object System.Text.StringBuilder
    foreach ($f in $InlineFiles) {
        # Files past the limit are only listed (in the header below), not read or repeated in the body.
        if ($budget -le 0) { $left += $f; continue }
        # Only budget+1 chars are read, so a huge file named on its own is not loaded whole.
        $r = New-Object IO.StreamReader($f, [Text.Encoding]::UTF8, $true)
        try {
            $buf = New-Object char[] ($budget + 1); $n = 0
            while ($n -lt $buf.Length) { $k = $r.Read($buf, $n, $buf.Length - $n); if ($k -le 0) { break }; $n += $k }
        } finally { $r.Dispose() }
        if ($n -gt $budget) {
            $size = (New-Object IO.FileInfo $f).Length
            $cut += "$f (first $budget chars of a $size-byte file)"; $c = (New-Object string($buf, 0, $budget)) + "`n...[truncated here]"; $budget = 0
        } else { $c = New-Object string($buf, 0, $n); $budget -= $n }
        [void]$body.AppendLine("### $f").AppendLine('```').AppendLine($c).AppendLine('```')
    }
    $folders = @($Files | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
    # A whole folder can leave many files out: name the first ten and count the rest. Files given one by
    # one are all named, including those past the 300-file limit.
    $more = 0
    if ($folders.Count -and $left.Count -gt 10) { $more = $left.Count - 10; $left = @($left | Select-Object -First 10) }
    $left += $OverLimit
    if ($more -or $DirsCut) {
        $count = if ($DirsCut) { 'more' } else { "$more more" }
        $left += "...and $count text files under: $($folders -join ', ')$(if ($DirsCut) { ' (only the first 300 files in all are taken)' })"
    }
    $b = New-Object System.Text.StringBuilder
    [void]$b.Append($text).AppendLine().AppendLine("## File contents")
    if ($cut.Count -or $left.Count) {
        if ($canRead) { [void]$b.AppendLine("Not every file fits below. Read the files and parts listed here yourself with your file tools (read-only) before answering; do not guess their contents.") }
        else { [void]$b.AppendLine("WARNING: not every file fits. Do not guess what is missing; say in your answer which files or parts you could not see.") }
        foreach ($x in $cut)  { [void]$b.AppendLine("- truncated: $x") }
        foreach ($x in $left) { [void]$b.AppendLine("- omitted: $x") }
    } else {
        [void]$b.AppendLine("The full contents of every relevant file are below; you do not need tools to read them.")
    }
    if ($SkippedSecrets.Count) {
        [void]$b.AppendLine("Left out because they may hold keys or passwords (do not read them): " + ($SkippedSecrets -join ', '))
    }
    [void]$b.Append($body.ToString())
    $w = @(); if ($cut.Count) { $w += "truncated: " + ($cut -join '; ') }; if ($left.Count) { $w += "omitted: " + ($left -join '; ') }
    if ($SkippedSecrets.Count) { $w += "not sent (may hold secrets): " + ($SkippedSecrets -join '; ') }
    return @{ text = $b.ToString(); warning = ($w -join ' | ') }
}
$inlineFor = @{}; $headFor = @{}
if (-not $Background) {
    foreach ($t in $targets) {
        if ($Raw) { $inlineFor[$t] = @{ text = $Prompt.TrimEnd("`r", "`n"); warning = '' }; continue }
        # read_note: a provider's own read-mode rule, after the READ-ONLY line (agy: headless plan mode denies
        # shell commands, and one denied command ends its run with no answer even after it read the files).
        $h = $head
        if (-not $Write -and $Config.$t.read_note) { $h = $h.Replace($readOnlyLine, $readOnlyLine + "`r`n- " + $Config.$t.read_note) }
        # list_files_chars: agy has no directory-listing tool, so it guesses paths (and a guess into a
        # blocked place ends its run). Give it the file names under the working folder.
        if ($Config.$t.list_files_chars) {
            if ($null -eq $script:cwdList) {
                $limit = [int]$Config.$t.list_files_chars
                $names = @(Get-FolderFiles $Cwd 2000 $(if ($RunId) { Join-Path $RunsDir "$RunId\cancel" } else { '' }) $false | Sort-Object | ForEach-Object { $_.Substring($Cwd.TrimEnd('\').Length).TrimStart('\') })
                $lb = New-Object Text.StringBuilder; $shown = 0
                foreach ($nm in $names) { if ($lb.Length + $nm.Length + 3 -gt $limit) { break }; [void]$lb.AppendLine("- $nm"); $shown++ }
                if ($shown -lt $names.Count) { [void]$lb.AppendLine("- ...and $($names.Count - $shown)$(if ($names.Count -ge 2000) { '+' }) more") }
                $script:cwdList = $lb.ToString()
            }
            if ($script:cwdList) { $h = $h.TrimEnd() + "`r`n`r`n## Files under the working directory (relative paths; build output, .git and the like left out)`r`n" + $script:cwdList }
        }
        $headFor[$t] = $h
        $inlineFor[$t] = if ($NoInline -and $t -ne 'local') { @{ text = $h; warning = '' } } else { Add-FileContents $h (Get-InlineBudget $t) ([bool]$Config.$t.reads_files -and $CanReadRest) }
        if ($inlineFor[$t].warning) { Write-Warning "${t}: files did not fit its inline limit ($(Get-InlineBudget $t) chars) - $($inlineFor[$t].warning)" }
    }
    $taskText = ($inlineFor.Values | Sort-Object { $_.text.Length } -Descending | Select-Object -First 1).text
}

# ---------- run folder ----------
# -RunId is meant only for the hidden child of a -Background run, which takes over the folder its parent made.
if ($RunId -and ($RunId -notmatch '^\d{8}-\d{6}-[0-9a-f]{6}$' -or -not (Test-Path -LiteralPath (Join-Path $RunsDir "$RunId\run.json")) -or (Test-Path -LiteralPath (Join-Path $RunsDir "$RunId\task.md")))) {
    throw "-RunId '$RunId' is not a run started with -Background that is waiting for its worker."
}
$runId  = if ($RunId) { $RunId } else { (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 6)) }
$runDir = Join-Path $RunsDir $runId
New-Item -ItemType Directory -Force -Path $runDir | Out-Null

function New-LiveLog($reader, $path) {
    $fs = New-Object IO.FileStream($path, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    [pscustomobject]@{ reader = $reader; task = $reader.ReadLineAsync(); fs = $fs; path = $path; eof = $false }
}
# Append every line that has arrived; returns without blocking. Lines are flushed as they come.
# At most 500 lines per call: an agent that prints without pause must not keep the loop from checking
# the time limit, a cancel and the other agents.
function Update-LiveLog($log) {
    $n = 0
    while (-not $log.eof -and $log.task.IsCompleted -and $n++ -lt 500) {
        $line = $log.task.Result
        if ($null -eq $line) { $log.eof = $true; $log.fs.Dispose(); break }
        $b = $Utf8.GetBytes($line + "`n"); $log.fs.Write($b, 0, $b.Length); $log.fs.Flush()
        $log.task = $log.reader.ReadLineAsync()
    }
}
function Close-LiveLog($log, [int]$waitMs) {
    $deadline = (Get-Date).AddMilliseconds($waitMs)
    while (-not $log.eof -and (Get-Date) -lt $deadline) { Update-LiveLog $log; if (-not $log.eof) { Start-Sleep -Milliseconds 50 } }
    if (-not $log.eof) { $log.eof = $true; $log.fs.Dispose() }
}
function Save-Meta($dir, $h) { Write-FileAtomic (Join-Path $dir 'meta.json') ($h | ConvertTo-Json) }
# Elapsed-time updates while an agent runs: a failed one only waits for the next, it never stops the run.
function Save-MetaSoft($dir, $h) { try { Save-Meta $dir $h } catch {} }
function Save-Run([bool]$done) {
    $r = [ordered]@{ runId = $runId; targets = $targets; role = $(if ($Raw) { 'raw' } else { $Role }); mode = $mode; cwd = $Cwd; prompt = $Prompt.Trim(); files = $Files
                     model = $modelFor; effort = $effortFor; started = $script:startedAt; timeout = $TimeoutSec; done = $done; cancelled = (Test-Path -LiteralPath (Join-Path $runDir 'cancel'))
                     error = $script:runError }
    Write-FileAtomic (Join-Path $runDir 'run.json') ($r | ConvertTo-Json -Depth 4)
}
$script:startedAt = (Get-Date).ToString('o')
$script:runError = ''

# Background: hand the same run to a hidden child process and return the id at once.
if ($Background) {
    $pf = Join-Path $runDir 'prompt-input.md'; [IO.File]::WriteAllText($pf, $Prompt, $Utf8)
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-RunId', $runId, '-PromptFile', $pf,
           '-To', ($targets -join ','), '-Role', $Role, '-Cwd', $Cwd, '-TimeoutSec', "$TimeoutSec")
    if ($Files.Count) { $a += '-Files'; $a += ($Files -join '|') }   # | cannot occur in a path; , and ; can
    if ($NoInline) { $a += '-NoInline' }
    if ($Raw) { $a += '-Raw' }
    if ($modelFor.Count)  { $a += '-Model';  $a += (($modelFor.GetEnumerator()  | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ',') }
    if ($effortFor.Count) { $a += '-Effort'; $a += (($effortFor.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ',') }
    if ($Write) { $a += '-Write' }
    if ($Check) { $a += '-Check'; $a += $Check }
    Save-Run $false
    # The child's own output goes to files, so a crash before it writes its error is still on record.
    try {
        $wp = Start-Process -PassThru -FilePath 'powershell.exe' -ArgumentList ((@($a) | ForEach-Object { ConvertTo-WinArg $_ }) -join ' ') -WindowStyle Hidden `
            -RedirectStandardOutput (Join-Path $runDir 'worker-stdout.log') -RedirectStandardError (Join-Path $runDir 'worker-stderr.log')
        # Who the worker is (process id + start time), so -Cancel can tell when it is gone.
        try { Write-FileAtomic (Join-Path $runDir 'worker.json') (@{ pid = $wp.Id; ticks = $wp.StartTime.Ticks } | ConvertTo-Json -Compress) } catch {}
    } catch { $script:runError = "Could not start the worker: $($_.Exception.Message)"; Save-Run $true; throw }
    Write-Output (@{ runId = $runId; runDir = $runDir } | ConvertTo-Json -Compress)
    return
}

# Everything below runs inside try/finally, so run.json always ends with done = true (and the error,
# if any), the local server is always released, and the pane never polls a dead run forever.
$jobs = @(); $local = $null
$cancelFile = Join-Path $runDir 'cancel'
try {
[IO.File]::WriteAllText((Join-Path $runDir 'task.md'), $taskText, $Utf8)
# A run started without -Background is its own worker: -Cancel then also closes it after it dies.
if (-not (Test-Path -LiteralPath (Join-Path $runDir 'worker.json'))) {
    try { Write-FileAtomic (Join-Path $runDir 'worker.json') (@{ pid = $PID; ticks = (Get-Process -Id $PID).StartTime.Ticks } | ConvertTo-Json -Compress) } catch {}
}
Save-Run $false

# ---------- launch CLI providers in parallel ----------
foreach ($t in $targets | Where-Object { $_ -ne 'local' }) {
    $pdir = Join-Path $runDir $t; New-Item -ItemType Directory -Force -Path $pdir | Out-Null
    $cfg  = $Config.$t
    $exe  = Resolve-ProviderExe $t
    $meta = [ordered]@{ provider = $t; label = $cfg.label; model = $(if ($modelFor[$t]) { $modelFor[$t] } else { '(cli default)' }); effort = $(if ($effortFor[$t]) { $effortFor[$t] } else { '(cli default)' }); mode = $mode; role = $Role; cwd = $Cwd; status = 'running'; exit = $null; seconds = 0; timeout = $TimeoutSec; started = (Get-Date).ToString('o'); exe = $exe; warning = $inlineFor[$t].warning }
    if (-not $exe) { $meta.status = 'unavailable'; Save-Meta $pdir $meta; continue }
    # Stopped while the worker was still reading the files: start nothing.
    if (Test-Path -LiteralPath $cancelFile) { $meta.status = 'cancelled'; Save-Meta $pdir $meta; continue }

    $promptFile = Join-Path $pdir 'prompt.md'
    $outFile    = Join-Path $pdir 'result.md'
    $extra = @()
    if ($modelFor[$t])  { $extra += foreach ($a in $cfg.model_args)  { $a.Replace('{MODEL}',  $modelFor[$t]) } }
    if ($effortFor[$t]) { $extra += foreach ($a in $cfg.effort_args) { $a.Replace('{EFFORT}', $effortFor[$t]) } }
    $psi = New-Object System.Diagnostics.ProcessStartInfo $exe
    # A prompt passed on the command line (agy) must fit Windows' 32,767-char limit, quoting included.
    # When it does not, put less file text in it (the agent reads the rest itself) and try again.
    $budget = Get-InlineBudget $t
    for ($try = 0; ; $try++) {
        $ptext = $inlineFor[$t].text
        # Single-pass substitution, so placeholder-looking text inside the prompt itself is never rewritten.
        $vals = @{ '{PROMPT}' = $ptext; '{PROMPT_FILE}' = $promptFile; '{OUT_FILE}' = $outFile }
        $argv = foreach ($a in $cfg.$mode) {
            if ($a -eq '{EXTRA}') { $extra }
            elseif ($a -eq '{DIRS}') { foreach ($d in $ExtraDirs) { foreach ($x in $cfg.dir_args) { $x.Replace('{DIR}', $d) } } }
            else { [regex]::Replace($a, '\{(PROMPT|PROMPT_FILE|OUT_FILE)\}', { param($m) $vals[$m.Value] }) }
        }
        $psi.Arguments = (@($argv) | ForEach-Object { ConvertTo-WinArg $_ }) -join ' '
        $over = $psi.Arguments.Length + $exe.Length + 3 - 32000
        if ($over -le 0) { break }
        if ($try -ge 4 -or $NoInline -or -not $InlineFiles.Count -or -not $cfg.reads_files -or $budget -le 0) { break }
        $budget = [Math]::Max(0, $budget - $over - 1000)
        $inlineFor[$t] = Add-FileContents $headFor[$t] $budget $CanReadRest
        $meta.warning = $inlineFor[$t].warning
    }
    [IO.File]::WriteAllText($promptFile, $ptext, $Utf8)
    if ($over -gt 0) {
        $meta.status = 'error'; Save-Meta $pdir $meta
        [IO.File]::WriteAllText((Join-Path $pdir 'stderr.log'), "Prompt too long for $t's command line (Windows limit 32,767 chars): the task itself is too long. Shorten it or use -PromptFile with fewer -Files.", $Utf8)
        continue
    }
    $psi.WorkingDirectory = $Cwd
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $psi.EnvironmentVariables['ASK_AI_DEPTH'] = '1'
    $psi.EnvironmentVariables['NO_COLOR'] = '1'

    $p = $null; $so = $null; $se = $null; $wr = $null   # never the previous agent's
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        # Read both streams line by line and append each line to its log at once, so the pane can show live progress.
        $so = New-LiveLog $p.StandardOutput (Join-Path $pdir 'stdout.log')
        $se = New-LiveLog $p.StandardError  (Join-Path $pdir 'stderr.log')
        # Write stdin asynchronously so a child that never reads it cannot block the timeout loop.
        $wr = $null
        if ($cfg.stdin) { $bytes = $Utf8.GetBytes($ptext); $wr = $p.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length) } else { $p.StandardInput.Close() }
    } catch {
        # Started but its logs could not be opened: do not leave it running unwatched, and close what was
        # opened (stderr.log stays locked while its stream is open).
        if ($p) { try { if (-not $p.HasExited) { Stop-Tree $p.Id } } catch {} }
        foreach ($x in @($so, $se)) { try { if ($x -and -not $x.eof) { $x.eof = $true; $x.fs.Dispose() } } catch {} }
        $meta.status = 'error'; Save-Meta $pdir $meta
        [IO.File]::WriteAllText((Join-Path $pdir 'stderr.log'), "Failed to start ${t}: $($_.Exception.Message)", $Utf8)
        continue
    }
    # Who the agent is, so -Cancel can stop it when this worker has died.
    try { $meta.pid = $p.Id; $meta.ticks = $p.StartTime.Ticks } catch {}
    $jobs += [pscustomobject]@{ name = $t; cfg = $cfg; proc = $p; so = $so; se = $se; wr = $wr; dir = $pdir; out = $outFile; meta = $meta; sw = [Diagnostics.Stopwatch]::StartNew(); saved = 0.0; done = $false }
    Save-Meta $pdir $meta
}

# ---------- local model (async HTTP, stepped by the same loop that watches the CLIs) ----------
# States: start -> waiting (llama-server loading) -> asking (request sent) -> done.
function Close-Local($l, [string]$status, [string]$message) {
    if ($message) { [IO.File]::WriteAllText((Join-Path $l.dir 'stderr.log'), $message, $Utf8) }
    if ($l.cts) { try { $l.cts.Cancel() } catch {} }
    if ($l.client) { try { $l.client.Dispose() } catch {} }
    if ($l.entered) {
        $l.entered = $false
        # Releasing the server must not turn a finished answer into an error.
        try { if (Exit-LocalServer $runId) { $l.meta.server += ', stopped after use' } } catch { $l.meta.server += ", not released: $($_.Exception.Message)" }
    }
    $l.meta.status = $status; $l.meta.seconds = [math]::Round($l.sw.Elapsed.TotalSeconds, 1)
    Save-Meta $l.dir $l.meta
    $l.state = 'done'
}
function Send-Local($l) {
    Add-Type -AssemblyName System.Net.Http
    $body = @{ messages = @(@{ role = 'user'; content = $inlineFor['local'].text }); max_tokens = [int]$Config.local.max_tokens; temperature = 0.2; chat_template_kwargs = @{ enable_thinking = $l.think } } | ConvertTo-Json -Depth 6
    $l.client = New-Object Net.Http.HttpClient
    $l.client.Timeout = [Threading.Timeout]::InfiniteTimeSpan   # the loop enforces -TimeoutSec
    $l.cts = New-Object Threading.CancellationTokenSource
    $content = New-Object Net.Http.StringContent($body, $Utf8, 'application/json')
    $l.task = $l.client.PostAsync($Config.local.http, $content, $l.cts.Token)
    # The model the server actually serves (a server started by hand may not be the configured one).
    try { $m = @((Invoke-RestMethod $Config.local.models_url -TimeoutSec 3).data)[0].id; if ($m) { $l.meta.model = Split-Path -Leaf $m } } catch {}
    $l.state = 'asking'; Save-Meta $l.dir $l.meta
}
function Step-Local($l, [bool]$cancelled) {
    if ($cancelled) { Close-Local $l 'cancelled' ''; return }
    if ($l.sw.Elapsed.TotalSeconds -ge $TimeoutSec) { Close-Local $l 'timeout' "No answer within $TimeoutSec s (state: $($l.state))."; return }
    switch ($l.state) {
        'start' {
            try { $s = Enter-LocalServer $runId; $l.entered = $true }
            catch { Close-Local $l 'error' "$($_.Exception.Message)"; return }
            if ($s -eq 'none') { Close-Local $l 'unavailable' "llama-server is not running on $($Config.local.http), and providers.json has no local.server to start it."; return }
            $l.meta.server = $(if ($s -eq 'ready') { 'already running' } else { 'started on demand' })
            if ($s -eq 'ready') { Send-Local $l } else { $l.state = 'waiting'; Save-Meta $l.dir $l.meta }
        }
        'waiting' {
            $limit = if ($Config.local.server.start_timeout_sec) { [int]$Config.local.server.start_timeout_sec } else { 180 }
            if (Test-LocalUp) { Send-Local $l }
            elseif (-not (Get-OwnedServer)) { Close-Local $l 'error' "llama-server stopped while loading; see $(Join-Path $LocalDir 'server.log')." }
            elseif ($l.sw.Elapsed.TotalSeconds -ge $limit) { Close-Local $l 'error' "llama-server did not become ready within $limit s." }
        }
        'asking' {
            if (-not $l.task.IsCompleted) { return }
            if ($l.task.IsCanceled) { Close-Local $l 'cancelled' ''; return }
            if ($l.task.IsFaulted) { Close-Local $l 'error' ("" + $l.task.Exception.GetBaseException().Message); return }
            $resp = $l.task.Result
            $raw = $resp.Content.ReadAsStringAsync().Result
            if (-not $resp.IsSuccessStatusCode) {
                $msg = "HTTP $([int]$resp.StatusCode) $($resp.ReasonPhrase)`n$raw"
                if ($msg -match 'exceed|context') { $msg += "`nHint: the prompt is larger than the server's context (-c in local.server.args). Send less text or start llama-server with a larger -c." }
                Close-Local $l 'error' $msg; return
            }
            $r = $raw | ConvertFrom-Json
            $text = ("" + $r.choices[0].message.content -replace '(?s)^\s*<think>.*?</think>\s*', '').Trim()
            [IO.File]::WriteAllText((Join-Path $l.dir 'result.md'), $text, $Utf8)
            $l.meta.tokens = $r.usage.completion_tokens
            if ($text) { Close-Local $l 'ok' '' } else { Close-Local $l 'error' 'The local model returned an empty answer.' }
        }
    }
}
if ('local' -in $targets) {
    $pdir = Join-Path $runDir 'local'; New-Item -ItemType Directory -Force -Path $pdir | Out-Null
    $think = ($effortFor['local'] -eq 'on')
    $meta = [ordered]@{ provider = 'local'; label = $Config.local.label; model = $(if ($m = Get-LocalServerModel) { $m } else { '(llama-server)' }); effort = $(if ($think) { 'thinking on' } else { 'thinking off' }); mode = 'read'; role = $Role; cwd = $Cwd; status = 'running'; exit = $null; seconds = 0; timeout = $TimeoutSec; started = (Get-Date).ToString('o'); warning = $inlineFor['local'].warning; server = '' }
    Save-Meta $pdir $meta
    [IO.File]::WriteAllText((Join-Path $pdir 'prompt.md'), $inlineFor['local'].text, $Utf8)
    $local = [pscustomobject]@{ dir = $pdir; meta = $meta; think = $think; sw = [Diagnostics.Stopwatch]::StartNew(); state = 'start'; entered = $false; client = $null; cts = $null; task = $null; saved = 0.0 }
}

# ---------- wait for every agent, enforce timeout (kills the whole process tree) ----------
while (($jobs | Where-Object { -not $_.done }) -or ($local -and $local.state -ne 'done')) {
    $cancelled = Test-Path -LiteralPath $cancelFile
    # Each agent is handled on its own: an error in one (a dropped connection to llama-server, a broken
    # log stream) ends that agent only, never the others still working.
    if ($local -and $local.state -ne 'done') {
        try { Step-Local $local $cancelled }
        catch { try { Close-Local $local 'error' "$($_.Exception.Message)" } catch { $local.state = 'done' } }
        if ($local.state -ne 'done' -and ($local.sw.Elapsed.TotalSeconds - $local.saved) -ge 3) {
            $local.saved = $local.sw.Elapsed.TotalSeconds; $local.meta.seconds = [math]::Round($local.saved, 0); Save-MetaSoft $local.dir $local.meta
        }
    }
    foreach ($j in $jobs | Where-Object { -not $_.done }) {
      try {
        Update-LiveLog $j.so; Update-LiveLog $j.se
        if ($j.wr -and $j.wr.IsCompleted) { try { $j.proc.StandardInput.Close() } catch {}; $j.wr = $null }
        $timedOut = $j.sw.Elapsed.TotalSeconds -ge $TimeoutSec
        if (-not $j.proc.HasExited -and ($j.sw.Elapsed.TotalSeconds - $j.saved) -ge 3) {
            $j.saved = $j.sw.Elapsed.TotalSeconds
            $j.meta.seconds = [math]::Round($j.saved, 0); Save-MetaSoft $j.dir $j.meta   # live elapsed time for the pane
        }
        if ($j.proc.HasExited -or $timedOut -or $cancelled) {
            if (-not $j.proc.HasExited) { Stop-Tree $j.proc.Id; $j.meta.status = $(if ($cancelled) { 'cancelled' } else { 'timeout' }) }
            [void]$j.proc.WaitForExit(5000)
            # The output is kept only in its log file (not in memory as well), and read back once here.
            Close-LiveLog $j.so 5000; Close-LiveLog $j.se 5000
            $ansi = "\x1B\[[0-9;?]*[ -/]*[@-~]"
            if ($j.cfg.result -ne 'out_file' -or -not (Test-Path -LiteralPath $j.out) -or -not (Get-Content -Raw -LiteralPath $j.out)) {
                $stdout = [IO.File]::ReadAllText($j.so.path, $Utf8)
                [IO.File]::WriteAllText($j.out, ([regex]::Replace($stdout, $ansi, '')).Trim(), $Utf8)
            }
            if ($j.meta.status -notin 'timeout', 'cancelled') {
                $j.meta.exit = $j.proc.ExitCode
                $j.meta.status = if ($j.proc.ExitCode -eq 0 -and (Get-Content -Raw -LiteralPath $j.out)) { 'ok' } else { 'error' }
            }
            $j.meta.seconds = [math]::Round($j.sw.Elapsed.TotalSeconds, 1)
            Save-Meta $j.dir $j.meta
            $j.done = $true
        }
      } catch {
        $why = "$($_.Exception.Message)"
        try { if (-not $j.proc.HasExited) { Stop-Tree $j.proc.Id } } catch {}
        foreach ($x in @($j.so, $j.se)) { try { if (-not $x.eof) { $x.eof = $true; $x.fs.Dispose() } } catch {} }
        try { [IO.File]::AppendAllText((Join-Path $j.dir 'stderr.log'), "`n[ask-ai] stopped watching $($j.name): $why", $Utf8) } catch {}
        $j.meta.status = 'error'; $j.meta.seconds = [math]::Round($j.sw.Elapsed.TotalSeconds, 1); Save-MetaSoft $j.dir $j.meta
        $j.done = $true
      }
    }
    Start-Sleep -Milliseconds 300
}

# ---------- acceptance check (after claw-orchestrator) ----------
# The agent cannot change the command, but it can change files the command runs (package.json, test
# files): treat a pass as evidence, not proof, and review the diff. Skipped after a cancel; it gets
# the same time limit as the agents.
# Run only when the agent finished: a pass after a timeout or error would say nothing about its work.
# Every agent counts, also one that never started (not found, prompt too long) and the local model.
$notOk = @(foreach ($t in $targets) {
    $mf = Join-Path (Join-Path $runDir $t) 'meta.json'
    $st = if (Test-Path -LiteralPath $mf) { (Get-Content -Raw -Encoding UTF8 -LiteralPath $mf | ConvertFrom-Json).status } else { 'not started' }
    if ($st -ne 'ok') { "$t $st" }
})
if ($Check -and -not (Test-Path -LiteralPath $cancelFile) -and $notOk.Count) {
    $c = [ordered]@{ command = $Check; exit = $null; verdict = 'skipped'; tail = "Not run: the agent did not finish ($($notOk -join ', '))." }
    [IO.File]::WriteAllText((Join-Path $runDir 'check.json'), ($c | ConvertTo-Json), $Utf8)
}
elseif ($Check -and -not (Test-Path -LiteralPath $cancelFile)) {
    $cout = Join-Path $runDir 'check-stdout.log'; $cerr = Join-Path $runDir 'check-stderr.log'
    # /s with outer quotes: cmd strips only those, so a command that starts and ends with a quote
    # ("C:\Program Files\x.cmd" test "unit") reaches cmd intact.
    $cp = Start-Process -FilePath 'cmd.exe' -ArgumentList ('/d /s /c "' + $Check + '"') -WorkingDirectory $Cwd -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $cout -RedirectStandardError $cerr
    $null = $cp.Handle   # PS 5.1 needs the handle opened early, or ExitCode stays empty
    # Wait in steps so a cancel stops the check too.
    $csw = [Diagnostics.Stopwatch]::StartNew(); $finished = $false; $stopped = $false
    while (-not ($finished = $cp.WaitForExit(500))) {
        if (Test-Path -LiteralPath $cancelFile) { $stopped = $true; break }
        if ($csw.Elapsed.TotalSeconds -ge $TimeoutSec) { break }
    }
    if (-not $finished) { Stop-Tree $cp.Id; [void]$cp.WaitForExit(5000) }
    $out = (Read-TextAuto $cout) + "`n" + (Read-TextAuto $cerr)
    $code = if ($finished) { $cp.ExitCode } else { $null }
    $tail = (($out.Trim() -split "`r?`n") | Select-Object -Last 25) -join "`n"
    $verdict = if ($stopped) { 'cancelled' } elseif (-not $finished) { 'timeout' } elseif ($code -eq 0) { 'verified' } else { 'refuted' }
    $c = [ordered]@{ command = $Check; exit = $code; verdict = $verdict; tail = $tail }
    [IO.File]::WriteAllText((Join-Path $runDir 'check.json'), ($c | ConvertTo-Json), $Utf8)
}
}
catch {
    $script:runError = "$($_.Exception.Message)"
    [IO.File]::WriteAllText((Join-Path $runDir 'error.log'), ($_ | Out-String), $Utf8)
}
finally {
    # Whatever happened, stop what is still running and record the end of the run.
    foreach ($j in $jobs | Where-Object { -not $_.done }) {
        try { if (-not $j.proc.HasExited) { Stop-Tree $j.proc.Id }; $j.meta.status = 'error'; Save-Meta $j.dir $j.meta } catch {}
    }
    # Release the log files and process handles.
    foreach ($j in $jobs) { foreach ($x in @($j.so, $j.se)) { try { if ($x -and -not $x.eof) { $x.eof = $true; $x.fs.Dispose() } } catch {} }; try { $j.proc.Dispose() } catch {} }
    if ($local -and $local.state -ne 'done') { try { Close-Local $local 'error' "Run stopped: $script:runError" } catch {} }
    try { Save-Run $true } catch { Start-Sleep -Milliseconds 500; Save-Run $true }
}

Show-Run $runDir
