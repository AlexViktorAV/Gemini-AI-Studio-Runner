<# :
@echo off
setlocal DisableDelayedExpansion
title Gemini AI Studio - Interactive Runner

:: 0. Lock working directory to the .bat folder and block System32
set "BAT_PATH=%~f0"
set "BAT_DIR=%~dp0"
cd /d "%BAT_DIR%"

if /i "%CD%"=="%SystemRoot%\System32" (
    echo [SECURITY BLOCK] Refusing to execute inside C:\Windows\System32. Move this .bat to a user folder.
    pause
    exit /b 1
)

:: 1. Launch embedded PowerShell in STA mode (Standard User mode allows native Explorer Drag & Drop!)
powershell.exe -NoProfile -Sta -ExecutionPolicy Bypass -Command "& ([ScriptBlock]::Create((Get-Content -LiteralPath $env:BAT_PATH -Raw)))" %*

:: Exit code 99 means relaunching after API key self-write
if %errorlevel% equ 99 exit /b 0

pause
exit /b
#>

# ==============================================================================
# POWERSHELL PROCESSOR (Single-File Embedded Architecture)
# ==============================================================================
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$DroppedPaths)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Remove-Item Env:GOOGLE_API_KEY -ErrorAction SilentlyContinue
Remove-Item Env:GEMINI_API_KEY -ErrorAction SilentlyContinue

# ================= CONFIGURATION & FREE TIER LIMITS =================
$ApiKey                 = ""
$DefaultModel           = "gemini-4-hydrogen"
$AllowedExts            = @(".cs", ".txt", ".json", ".xml", ".shader", ".md", ".py", ".js", ".ts", ".html", ".css", ".cpp", ".h", ".cginc", ".hlsl", ".bat", ".ps1")
$MaxFileLimit           = 10

# Unified Window & Free Tier Quota Constants
$UnifiedContextLimit    = 1048576  # 1M unified window (input + thinking + output)
$DefaultSyncOutputLimit = 65536    # Default synchronous/streaming output token limit
$FreeTierTpmLimit       = 250000   # Free Tier: 250,000 input tokens per minute
$FreeTierRpmLimit       = 5        # Free Tier: 5 requests per minute
$FreeTierRpdLimit       = 20       # Free Tier: 20 requests per day
$LongDecodeInputCutoff  = 65000    # Only extend output cap >65k when input >= 65,000 tokens
# ====================================================================

$Utf8NoBom   = New-Object System.Text.UTF8Encoding($false)
$BatPath     = $env:BAT_PATH
$WorkDir     = Split-Path -Parent $BatPath
$BatBaseName = [System.IO.Path]::GetFileNameWithoutExtension($BatPath)

# Hard-block C:\Windows\System32 as a precaution
$Sys32Path = [System.Environment]::SystemDirectory.TrimEnd('\')
if ($WorkDir -ieq $Sys32Path -or $WorkDir.StartsWith($Sys32Path, [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Host "`n[SECURITY BLOCK] Execution inside '$Sys32Path' is strictly blocked!" -ForegroundColor Red
    Read-Host "Press Enter to exit"
    exit 1
}
if (Test-Path -LiteralPath $WorkDir) { Set-Location -LiteralPath $WorkDir }

# Dynamic Output Folder named after the .bat file + "_Output"
$OutputRoot       = Join-Path $WorkDir ($BatBaseName + "_Output")
$QuotaTrackerFile = Join-Path $OutputRoot "quota_tracker.json"
$TempKeyFile      = Join-Path $env:TEMP "GeminiPendingKey.txt"

# ------------------------------------------------------------------------------
# 0A. ELEVATED KEY-WRITER ROUTER (Only elevates when writing API key to disk)
# ------------------------------------------------------------------------------
if ($DroppedPaths -contains "--write-key") {
    if (Test-Path -LiteralPath $TempKeyFile) {
        $PendingKey = ([System.IO.File]::ReadAllText($TempKeyFile, $Utf8NoBom)).Trim()
        Remove-Item -LiteralPath $TempKeyFile -Force -ErrorAction SilentlyContinue
        if (-not [string]::IsNullOrWhiteSpace($PendingKey)) {
            $BatContent     = (Get-Content -LiteralPath $BatPath -Raw).TrimStart([char]0xFEFF)
            $UpdatedContent = $BatContent -replace '\$ApiKey\s*=\s*"[^"]*"', "`$ApiKey                 = `"$PendingKey`""
            [System.IO.File]::WriteAllText($BatPath, $UpdatedContent, $Utf8NoBom)
        }
    }
    [Environment]::Exit(99)
}

function Save-ApiKeyAndRelaunch([string]$NewKey) {
    $BatContent     = (Get-Content -LiteralPath $BatPath -Raw).TrimStart([char]0xFEFF)
    $UpdatedContent = $BatContent -replace '\$ApiKey\s*=\s*"[^"]*"', "`$ApiKey                 = `"$NewKey`""

    try {
        [System.IO.File]::WriteAllText($BatPath, $UpdatedContent, $Utf8NoBom)
    } catch {
        Write-Host "Requesting Administrator privileges to save API key into .bat..." -ForegroundColor Yellow
        [System.IO.File]::WriteAllText($TempKeyFile, $NewKey, $Utf8NoBom)
        $FSO = New-Object -ComObject Scripting.FileSystemObject
        $ShortPath = $FSO.GetFile($BatPath).ShortPath
        Start-Process -FilePath $ShortPath -ArgumentList "--write-key" -Verb RunAs -WorkingDirectory $WorkDir -Wait
    }

    Write-Host "API key saved! Quota counter switched to this key. Relaunching..." -ForegroundColor Green
    $ArgString = ""
    if ($DroppedPaths -and $DroppedPaths.Count -gt 0) {
        $ArgString = ($DroppedPaths | ForEach-Object { "`"$_`"" }) -join " "
    }
    Start-Process -FilePath "cmd.exe" -ArgumentList "/c `"`"$BatPath`" $ArgString`"" -WorkingDirectory $WorkDir
    [Environment]::Exit(99)
}

# ------------------------------------------------------------------------------
# 0B. CHECK IF API KEY NEEDS INITIAL SETUP
# ------------------------------------------------------------------------------
if ($ApiKey -eq "PASTE_YOUR_FREE_API_KEY_HERE" -or [string]::IsNullOrWhiteSpace($ApiKey)) {
    Write-Host "`n[SETUP] No API key configured yet." -ForegroundColor Yellow
    $NewKey = (Read-Host "Paste your Gemini API key (Right-click to paste; saves permanently into this .bat)").Trim()
    if ([string]::IsNullOrWhiteSpace($NewKey)) {
        Write-Host "No API key entered. Exiting." -ForegroundColor Red
        exit 1
    }
    Save-ApiKeyAndRelaunch -NewKey $NewKey
}

# ------------------------------------------------------------------------------
# 0C. PER-KEY QUOTA & RATE-LIMIT TRACKER (Only counts successful generations!)
# ------------------------------------------------------------------------------
function Get-ApiKeyFingerprint([string]$RawKey) {
    $Clean = $RawKey.Trim()
    $Sha   = [System.Security.Cryptography.SHA256]::Create()
    $Bytes = $Sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Clean))
    $Hash  = ([BitConverter]::ToString($Bytes) -replace '-', '').Substring(0, 12).ToLower()
    $Mask  = if ($Clean.Length -ge 12) {
        $Clean.Substring(0, 6) + "..." + $Clean.Substring($Clean.Length - 4)
    } else { "custom_key" }
    return [PSCustomObject]@{ Id = $Hash; Mask = $Mask }
}

function Get-QuotaState {
    $NowUtc   = [DateTime]::UtcNow
    $TodayStr = $NowUtc.ToString("yyyy-MM-dd")
    $KeyInfo  = Get-ApiKeyFingerprint -RawKey $ApiKey
    $AllKeys  = @{}
    $Events   = New-Object System.Collections.Generic.List[object]

    if (Test-Path -LiteralPath $QuotaTrackerFile) {
        try {
            $Raw = [System.IO.File]::ReadAllText($QuotaTrackerFile, $Utf8NoBom) | ConvertFrom-Json
            if ($Raw -and $Raw.date -eq $TodayStr -and $Raw.keys) {
                foreach ($Prop in $Raw.keys.PSObject.Properties) {
                    $KeyList = New-Object System.Collections.Generic.List[object]
                    foreach ($e in @($Prop.Value)) {
                        $KeyList.Add([PSCustomObject]@{
                            timestamp_utc = [string]$e.timestamp_utc
                            input_tokens  = [int]$e.input_tokens
                        })
                    }
                    $AllKeys[$Prop.Name] = $KeyList
                }
            }
        } catch {}
    }

    if ($AllKeys.ContainsKey($KeyInfo.Id)) {
        $Events = $AllKeys[$KeyInfo.Id]
    } else {
        $AllKeys[$KeyInfo.Id] = $Events
    }

    $OneMinAgo      = $NowUtc.AddSeconds(-60)
    $ReqsLastMin    = 0
    $TokensLastMin  = 0
    $OldestInMinUtc = $NowUtc

    foreach ($ev in $Events) {
        try {
            $dt = [DateTime]::Parse($ev.timestamp_utc).ToUniversalTime()
            if ($dt -ge $OneMinAgo) {
                $ReqsLastMin++
                $TokensLastMin += [int]$ev.input_tokens
                if ($dt -lt $OldestInMinUtc) { $OldestInMinUtc = $dt }
            }
        } catch {}
    }

    $SecUntilRpmSlot = if ($ReqsLastMin -ge $FreeTierRpmLimit) {
        [math]::Max(1, [int][math]::Ceiling(60 - ($NowUtc - $OldestInMinUtc).TotalSeconds))
    } else { 0 }

    return [PSCustomObject]@{
        Date            = $TodayStr
        KeyId           = $KeyInfo.Id
        KeyMask         = $KeyInfo.Mask
        DailyCount      = $Events.Count
        ReqsLastMin     = $ReqsLastMin
        TokensLastMin   = $TokensLastMin
        SecUntilRpmSlot = $SecUntilRpmSlot
        Events          = $Events
        AllKeys         = $AllKeys
    }
}

function Record-QuotaEvent([int]$InputTokens) {
    if (-not (Test-Path -LiteralPath $OutputRoot)) {
        [void](New-Item -ItemType Directory -Path $OutputRoot -Force)
    }
    $State = Get-QuotaState
    $State.Events.Add([PSCustomObject]@{
        timestamp_utc = [DateTime]::UtcNow.ToString("o")
        input_tokens  = $InputTokens
    })
    $State.AllKeys[$State.KeyId] = $State.Events

    $SaveObj = [ordered]@{
        date = $State.Date
        keys = $State.AllKeys
    }
    [System.IO.File]::WriteAllText($QuotaTrackerFile, ($SaveObj | ConvertTo-Json -Depth 6), $Utf8NoBom)
}

$InitialQuota = Get-QuotaState
Write-Host "`n+---------------- FREE TIER & AI STUDIO QUOTA MONITOR ----------------+" -ForegroundColor DarkCyan
Write-Host ("| Active API Key Tracked   : {0,-40} |" -f "$($InitialQuota.KeyMask) (ID: $($InitialQuota.KeyId))") -ForegroundColor Gray
Write-Host ("| Daily Requests Used Today: {0,2} / {1} RPD (Resets daily UTC)           |" -f $InitialQuota.DailyCount, $FreeTierRpdLimit) -ForegroundColor ($(if ($InitialQuota.DailyCount -ge $FreeTierRpdLimit) { "Red" } elseif ($InitialQuota.DailyCount -ge 15) { "Yellow" } else { "Cyan" }))
Write-Host ("| Rolling 60s Rate Usage   : {0,2} / {1}  RPM | {2,7} / {3} Input TPM |" -f $InitialQuota.ReqsLastMin, $FreeTierRpmLimit, $InitialQuota.TokensLastMin, $FreeTierTpmLimit) -ForegroundColor Cyan
Write-Host "| Unified Model Context    : 1,048,576 tokens (Sync output: 65,536)   |" -ForegroundColor Gray
Write-Host "+---------------------------------------------------------------------+" -ForegroundColor DarkCyan

if ($InitialQuota.DailyCount -ge $FreeTierRpdLimit) {
    Write-Host "[WARNING] Key $($InitialQuota.KeyMask) has reached the Free Tier limit of $FreeTierRpdLimit requests/day!" -ForegroundColor Red
    Write-Host "Press [K] at the menu below to switch to another project's API key and reset your active quota." -ForegroundColor Yellow
}

# ------------------------------------------------------------------------------
# 1. SCAN RECENT SESSION FOLDERS BY MODIFIED DATE
# ------------------------------------------------------------------------------
$PrevId            = $null
$PreviousTurns     = 0
$ChosenSessionDir  = $null
$RecentSessions    = @()

if (Test-Path -LiteralPath $OutputRoot) {
    $SessionDirs = Get-ChildItem -LiteralPath $OutputRoot -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 10
    foreach ($Dir in $SessionDirs) {
        $MetaFile = Join-Path $Dir.FullName "meta.json"
        if (Test-Path -LiteralPath $MetaFile) {
            try {
                $MetaObj = ([System.IO.File]::ReadAllText($MetaFile, $Utf8NoBom)) | ConvertFrom-Json
                $RecentSessions += [PSCustomObject]@{
                    Folder = $Dir.FullName
                    Meta   = $MetaObj
                }
            } catch {}
        }
    }
}

function Resolve-SessionFilePath([string]$SessionFolder, [string]$SubFolder, [string]$FileName) {
    $NewPath = Join-Path (Join-Path $SessionFolder $SubFolder) $FileName
    if (Test-Path -LiteralPath $NewPath) { return $NewPath }
    $LegacyPath = Join-Path $SessionFolder $FileName
    if (Test-Path -LiteralPath $LegacyPath) { return $LegacyPath }
    return $NewPath
}

if ($RecentSessions.Count -gt 0) {
    Write-Host "`n================ RECENT SESSIONS (Sorted by Modified Date) ================" -ForegroundColor Cyan
    for ($i = 0; $i -lt $RecentSessions.Count; $i++) {
        $m = $RecentSessions[$i].Meta
        Write-Host ("  [{0}] {1} | Model: {2} | Turns: {3} | {4}" -f ($i + 1), $m.timestamp, $m.model, $m.turns, $m.title) -ForegroundColor White
    }
    Write-Host "  [N] Start a NEW session (Default)" -ForegroundColor Yellow
    Write-Host "  [K] Replace saved API Key (Resets quota tracker for new key)" -ForegroundColor DarkGray
    Write-Host "===========================================================================" -ForegroundColor Cyan

    $ChatSel = (Read-Host "Select session [1-$($RecentSessions.Count)] to continue/inspect, [N] for New, or [K] for API Key").Trim()
    if ($ChatSel -match "^[Kk]$") {
        $NewKey = (Read-Host "Paste your new Gemini API key").Trim()
        if (-not [string]::IsNullOrWhiteSpace($NewKey)) { Save-ApiKeyAndRelaunch -NewKey $NewKey }
    }
    elseif ($ChatSel -match "^\d+$" -and [int]$ChatSel -ge 1 -and [int]$ChatSel -le $RecentSessions.Count) {
        $ChosenSession    = $RecentSessions[[int]$ChatSel - 1]
        $ChosenSessionDir = $ChosenSession.Folder
        $PrevId           = $ChosenSession.Meta.last_interaction_id
        $PreviousTurns    = [int]$ChosenSession.Meta.turns
        Write-Host "-> Continuing Session: $PrevId (Prior Turns: $PreviousTurns)" -ForegroundColor Green

        $ViewPrev = Read-Host "Display prompt.txt and response.txt from this session folder? [Y/N] (Default: Y)"
        if ($ViewPrev -notmatch "^[Nn]$") {
            $PFile = Resolve-SessionFilePath -SessionFolder $ChosenSession.Folder -SubFolder "Input"  -FileName "prompt.txt"
            $RFile = Resolve-SessionFilePath -SessionFolder $ChosenSession.Folder -SubFolder "Output" -FileName "response.txt"
            if (Test-Path -LiteralPath $PFile) {
                Write-Host "`n+===================================================================+" -ForegroundColor Blue
                Write-Host "| [EARLIER USER PROMPT] ($($ChosenSession.Meta.timestamp))" -ForegroundColor Cyan
                Write-Host "+===================================================================+" -ForegroundColor Blue
                Write-Host ([System.IO.File]::ReadAllText($PFile, $Utf8NoBom)) -ForegroundColor White
            }
            if (Test-Path -LiteralPath $RFile) {
                Write-Host "`n+===================================================================+" -ForegroundColor DarkGreen
                Write-Host "| [EARLIER GEMINI ANSWER] ($($ChosenSession.Meta.model))" -ForegroundColor Green
                Write-Host "+===================================================================+" -ForegroundColor DarkGreen
                Write-Host ([System.IO.File]::ReadAllText($RFile, $Utf8NoBom)) -ForegroundColor Gray
            }
        }
    }
}

# ------------------------------------------------------------------------------
# 2. SELECT GEMINI MODEL (DEFAULT: gemini-4-hydrogen)
# ------------------------------------------------------------------------------
$ModelCatalog = @(
    [PSCustomObject]@{ Id = "gemini-4-hydrogen";     Tier = "Free & Paid";  Desc = "Fast coding, agentic workflows & multimodal (DEFAULT)" },
    [PSCustomObject]@{ Id = "gemini-4-argon";        Tier = "Free & Paid";  Desc = "Frontier general-purpose model (1M context window)" },
    [PSCustomObject]@{ Id = "gemini-4-neon";         Tier = "Paid Only";    Desc = "Daily production coding, analytical reasoning & enterprise" },
    [PSCustomObject]@{ Id = "gemini-4-carbon";       Tier = "Paid Only";    Desc = "Heavy reasoning for complex software engineering & long-horizon tasks" },
	[PSCustomObject]@{ Id = "gemini-3.1-pro"; Tier = "Paid Only";    Desc = "Advanced reasoning, coding & multimodal tasks (1M context)" },
    [PSCustomObject]@{ Id = "gemini-3.5-flash-lite"; Tier = "Free & Paid";  Desc = "High-volume, low-cost 1M context model (replaces 2.5-flash)" },
    [PSCustomObject]@{ Id = "gemini-3.8-flash";      Tier = "Free & Paid";  Desc = "High-speed frontier-class model" },
    [PSCustomObject]@{ Id = "gemini-decision-1";     Tier = "Specialized";  Desc = "Routing and scoring decision model" },
    [PSCustomObject]@{ Id = "gemma-4-26b-a4b-it";    Tier = "Open Weights"; Desc = "Gemma 4 open-weights instruction-tuned variant" }
)

function Select-GeminiModel([string]$CurrentDefault) {
    Write-Host "`n================ SELECT GEMINI MODEL ================" -ForegroundColor Yellow
    for ($i = 0; $i -lt $ModelCatalog.Count; $i++) {
        $m = $ModelCatalog[$i]
        $TierColor = if ($m.Tier -eq "Paid Only") { "Magenta" } else { "Cyan" }
        Write-Host ("  [{0}] {1,-22} " -f ($i + 1), $m.Id) -NoNewline -ForegroundColor White
        Write-Host ("[{0,-12}] " -f $m.Tier) -NoNewline -ForegroundColor $TierColor
        Write-Host "- $($m.Desc)" -ForegroundColor Gray
    }
    Write-Host "  [K] Change saved API Key (Resets quota for new key)" -ForegroundColor DarkGray
    Write-Host "=====================================================" -ForegroundColor Yellow

    $Choice = (Read-Host "Select model [1-$($ModelCatalog.Count)] (Press Enter for $CurrentDefault)").Trim()
    if ($Choice -match "^[Kk]$") {
        $NewKey = (Read-Host "Paste your new Gemini API key").Trim()
        if (-not [string]::IsNullOrWhiteSpace($NewKey)) { Save-ApiKeyAndRelaunch -NewKey $NewKey }
    }
    if ($Choice -match "^\d+$" -and [int]$Choice -ge 1 -and [int]$Choice -le $ModelCatalog.Count) {
        return $ModelCatalog[[int]$Choice - 1].Id
    }
    return $CurrentDefault
}

$Model = Select-GeminiModel -CurrentDefault $DefaultModel
Write-Host "-> Active Model: $Model" -ForegroundColor Green

# ------------------------------------------------------------------------------
# 3. SELECT THINKING LEVEL (low / medium / high)
# ------------------------------------------------------------------------------
Write-Host "`nSelect Thinking Level:" -ForegroundColor Yellow
Write-Host "  1 = low    (Maximum code output, fastest)"
Write-Host "  2 = medium (Balanced reasoning & output)"
Write-Host "  3 = high   (Deep bug/edge-case analysis, uses more context window tokens)"
$ThinkChoice = Read-Host "Choice (1-3, Default: 1)"
switch ($ThinkChoice) {
    "2" { $ThinkingLevel = "medium"; $ThinkingReserve = 16384 }
    "3" { $ThinkingLevel = "high";   $ThinkingReserve = 32768 }
    default { $ThinkingLevel = "low"; $ThinkingReserve = 4096 }
}
Write-Host "-> Thinking Level: $ThinkingLevel" -ForegroundColor Green

# ------------------------------------------------------------------------------
# HELPER FUNCTIONS FOR FILE PARSING & LIVE SSE STREAMING
# ------------------------------------------------------------------------------
$Headers = @{
    "x-goog-api-key" = $ApiKey.Trim()
    "Content-Type"   = "application/json"
}

function Parse-DraggedInputPaths([string]$RawLine) {
    $Results = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($RawLine)) { return $Results }

    $TokenMatches = [regex]::Matches($RawLine, '"([^"]+)"|(\S+)')
    foreach ($m in $TokenMatches) {
        $Candidate = if ($m.Groups[1].Success) { $m.Groups[1].Value.Trim() } else { $m.Groups[2].Value.Trim() }
        if (-not [string]::IsNullOrWhiteSpace($Candidate)) {
            if (Test-Path -LiteralPath $Candidate) {
                $Results.Add($Candidate)
            }
        }
    }

    if ($Results.Count -eq 0 -and (Test-Path -LiteralPath $RawLine.Trim('"'))) {
        $Results.Add($RawLine.Trim('"'))
    }
    return $Results
}

# Determines whether a <file path="..."> block is a COMPLETE file vs. an inline snippet/fragment
function Test-IsCompleteFileContent([string]$RelPath, [string]$Content) {
    if ([string]::IsNullOrWhiteSpace($Content)) { return $false }
    $Trimmed = $Content.Trim()
    $Lines   = @($Trimmed -split "\r?\n")

    # Check for obvious snippet truncation placeholders
    if ($Trimmed -match '(?m)^\s*(//|/\*|#)\s*(\.\.\.|rest of|existing code|omitted|snip|unchanged)') {
        return $false
    }

    $Ext = [System.IO.Path]::GetExtension($RelPath).ToLower()
    if ($Ext -eq ".cs") {
        # A complete C# file typically has using directives, a namespace, or a class/struct/interface/enum declaration and balanced braces
        $HasTopStructure = ($Trimmed -match '\b(using\s+[\w\.]+;|namespace\s+[\w\.]+|class\s+\w+|struct\s+\w+|interface\s+\w+|enum\s+\w+)')
        $OpenBraces      = ([regex]::Matches($Trimmed, '\{')).Count
        $CloseBraces     = ([regex]::Matches($Trimmed, '\}')).Count
        if (-not $HasTopStructure -or $OpenBraces -eq 0 -or $OpenBraces -ne $CloseBraces -or $Lines.Count -lt 5) {
            return $false
        }
    }
    elseif ($Ext -in @(".shader", ".hlsl", ".cginc")) {
        if ($Lines.Count -lt 5) { return $false }
    }

    return $true
}

$script:EscNoticePrinted = $false
function Show-EscNoticeOnce {
    if (-not $script:EscNoticePrinted) {
        $script:EscNoticePrinted = $true
        Write-Host "`n  >>> Generation started. Abort at any time by pressing ESC to cancel the generation. <<<" -ForegroundColor Green
        Write-Host "  +------------------------- LIVE GENERATION STREAM -------------------------+" -ForegroundColor DarkGreen
    }
}

function Parse-HttpErrorTelemetry($ErrorRecord) {
    $ActualEx   = $ErrorRecord.Exception
    while ($ActualEx -and (-not ($ActualEx.PSObject.Properties.Match("Response").Count -gt 0 -and $ActualEx.Response)) -and $ActualEx.InnerException) {
        $ActualEx = $ActualEx.InnerException
    }
    $ServerMsg  = if ($ActualEx) { $ActualEx.Message } else { $ErrorRecord.Exception.Message }
    $HttpCode   = "Unknown"
    $StatusName = "UNKNOWN"
    $Reason     = ""
    $RetryAfter = 0
    $RawBody    = ""

    if ($ActualEx -and $ActualEx.PSObject.Properties.Match("Response").Count -gt 0 -and $ActualEx.Response) {
        $Resp = $ActualEx.Response
        try { $HttpCode = [int]$Resp.StatusCode } catch {}
        try {
            if ($Resp.Headers -and $Resp.Headers["Retry-After"]) {
                $RetryAfter = [int]$Resp.Headers["Retry-After"]
            }
        } catch {}
        try {
            $Stream = $Resp.GetResponseStream()
            if ($Stream) {
                if ($Stream.CanSeek) { $Stream.Position = 0 }
                $Reader  = New-Object System.IO.StreamReader($Stream, [System.Text.Encoding]::UTF8)
                $RawBody = $Reader.ReadToEnd()
                $Reader.Close()
            }
        } catch {}
    }
    if ([string]::IsNullOrWhiteSpace($RawBody) -and $ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        $RawBody = $ErrorRecord.ErrorDetails.Message
    }

    if (-not [string]::IsNullOrWhiteSpace($RawBody)) {
        try {
            $JsonErr = $RawBody | ConvertFrom-Json
            $ErrNode = if ($JsonErr -is [array]) { $JsonErr[0].error } else { $JsonErr.error }
            if ($ErrNode) {
                if ($ErrNode.code)    { $HttpCode   = $ErrNode.code }
                if ($ErrNode.status)  { $StatusName = $ErrNode.status }
                if ($ErrNode.message) { $ServerMsg  = $ErrNode.message }
                if ($ErrNode.details) {
                    foreach ($d in $ErrNode.details) {
                        if ($d.reason) { $Reason = $d.reason }
                    }
                }
            }
        } catch {}
    }

    return [PSCustomObject]@{
        HttpCode   = $HttpCode
        Status     = $StatusName
        Reason     = $Reason
        Message    = $ServerMsg
        RetryAfter = $RetryAfter
        RawBody    = $RawBody
    }
}

function Invoke-ServerCancelInteraction([string]$JobId) {
    if ([string]::IsNullOrWhiteSpace($JobId) -or $JobId -like "session_*" -or $JobId -like "sync_*" -or $JobId -like "stream_*") { return }
    Write-Host "`n  -> [CANCELLING ON SERVER] Sending cancellation signal for Job '$JobId'..." -ForegroundColor Yellow

    $CancelEndpoints = @(
        @{ Method = "Post";   Uri = "https://generativelanguage.googleapis.com/v1beta/interactions/$($JobId):cancel" },
        @{ Method = "Delete"; Uri = "https://generativelanguage.googleapis.com/v1beta/interactions/$JobId" }
    )
    foreach ($Ep in $CancelEndpoints) {
        try {
            $null = Invoke-RestMethod -Uri $Ep.Uri -Method $Ep.Method -Headers $Headers -TimeoutSec 15
            Write-Host "  -> [SERVER CONFIRMED] Generation of Job '$JobId' was halted on the server." -ForegroundColor Green
            return
        } catch {}
    }
    Write-Host "  -> [CANCEL SENT] Local stream aborted and server cancel requested." -ForegroundColor Cyan
}

function Wait-InteractivePoll([int]$WaitSeconds, [System.Diagnostics.Stopwatch]$Timer, [string]$BannerText, [string]$ActiveJobId, [string]$Color = "Yellow") {
    for ($rem = $WaitSeconds; $rem -gt 0; $rem--) {
        $ElapsedStr = $Timer.Elapsed.ToString("mm\:ss")
        Write-Host ("`r     {0} | Elapsed: {1} | Next retry: {2,2}s | [S] Switch Model   " -f $BannerText, $ElapsedStr, $rem) -NoNewline -ForegroundColor $Color

        for ($tick = 0; $tick -lt 4; $tick++) {
            Start-Sleep -Milliseconds 250
            if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                $KeyInfo = [Console]::ReadKey($true)
                if ($KeyInfo.Key -eq [ConsoleKey]::Escape) {
                    Write-Host ""
                    if (-not [string]::IsNullOrWhiteSpace($ActiveJobId)) {
                        Invoke-ServerCancelInteraction -JobId $ActiveJobId
                    }
                    Write-Host "  -> Operation cancelled by user via ESC (Quota not charged)." -ForegroundColor Red
                    exit 0
                }
                elseif ($KeyInfo.Key -eq [ConsoleKey]::S) {
                    Write-Host ""
                    if (-not [string]::IsNullOrWhiteSpace($ActiveJobId)) {
                        Invoke-ServerCancelInteraction -JobId $ActiveJobId
                    }
                    return "SWITCH_MODEL"
                }
            }
        }
    }
    return "CONTINUE"
}

function Invoke-SseStreamWithEsc([string]$Uri, [hashtable]$ReqHeaders, [byte[]]$BodyBytes, [int]$TimeoutSec = 600) {
    $Req = [System.Net.HttpWebRequest]::Create($Uri)
    $Req.Method = "POST"
    $Req.ContentType = "application/json"
    $Req.Accept = "text/event-stream"
    $Req.Timeout = $TimeoutSec * 1000
    $Req.ReadWriteTimeout = $TimeoutSec * 1000
    $Req.AllowReadStreamBuffering = $false

    foreach ($k in $ReqHeaders.Keys) {
        if ($k -ieq "Content-Type" -or $k -ieq "Accept") { continue }
        $Req.Headers.Add($k, $ReqHeaders[$k])
    }

    $Req.ContentLength = $BodyBytes.Length
    $ReqStream = $Req.GetRequestStream()
    $ReqStream.Write($BodyBytes, 0, $BodyBytes.Length)
    $ReqStream.Close()

    $AsyncResp = $Req.BeginGetResponse($null, $null)
    $WaitSw    = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $AsyncResp.IsCompleted) {
        if ($WaitSw.Elapsed.TotalSeconds -ge 120) {
            $Req.Abort()
            throw (New-Object System.TimeoutException("Timed out waiting for initial server stream response."))
        }
        if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
            $KeyInfo = [Console]::ReadKey($true)
            if ($KeyInfo.Key -eq [ConsoleKey]::Escape) {
                $Req.Abort()
                Write-Host "`n  -> Operation cancelled by user via ESC (Quota not charged)." -ForegroundColor Red
                exit 0
            }
        }
        Start-Sleep -Milliseconds 100
    }

    $Resp       = $Req.EndGetResponse($AsyncResp)
    $RespStream = $Resp.GetResponseStream()
    $Reader     = New-Object System.IO.StreamReader($RespStream, [System.Text.Encoding]::UTF8)

    $FullBuilder     = New-Object System.Text.StringBuilder
    $StreamJobId     = $null
    $ThoughtChars    = 0
    $PrintedAnyText  = $false
    $InThinkingLine  = $false
    $PendingTask     = $Reader.ReadLineAsync()
    $StreamSw        = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        while ($true) {
            while (-not $PendingTask.IsCompleted) {
                if ($StreamSw.Elapsed.TotalSeconds -ge $TimeoutSec) {
                    $Req.Abort()
                    throw (New-Object System.TimeoutException("Stream timed out after ${TimeoutSec}s."))
                }
                if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                    $KeyInfo = [Console]::ReadKey($true)
                    if ($KeyInfo.Key -eq [ConsoleKey]::Escape) {
                        $Req.Abort()
                        if ($StreamJobId) { Invoke-ServerCancelInteraction -JobId $StreamJobId }
                        Write-Host "`n  -> Generation aborted by user via ESC (Quota not charged)." -ForegroundColor Red
                        exit 0
                    }
                }
                Start-Sleep -Milliseconds 60
            }

            if ($PendingTask.IsFaulted) {
                throw $PendingTask.Exception.InnerException
            }

            $Line = $PendingTask.Result
            if ($null -eq $Line) { break }

            $PendingTask = $Reader.ReadLineAsync()
            $TrimLine    = $Line.Trim()

            if ([string]::IsNullOrWhiteSpace($TrimLine)) { continue }
            if ($TrimLine.StartsWith("event:")) { continue }

            $JsonPayload = $null
            if ($TrimLine.StartsWith("data:")) {
                $DataStr = $TrimLine.Substring(5).Trim()
                if ($DataStr -eq "[DONE]") { break }
                try { $JsonPayload = $DataStr | ConvertFrom-Json } catch {}
            } elseif ($TrimLine.StartsWith("{")) {
                try { $JsonPayload = $TrimLine | ConvertFrom-Json } catch {}
            }

            if (-not $JsonPayload) { continue }

            if ($JsonPayload.id -and -not $StreamJobId) { $StreamJobId = [string]$JsonPayload.id }
            if ($JsonPayload.interaction -and $JsonPayload.interaction.id -and -not $StreamJobId) {
                $StreamJobId = [string]$JsonPayload.interaction.id
            }

            if ($JsonPayload.error) {
                $ErrMsg = if ($JsonPayload.error.message) { $JsonPayload.error.message } else { ($JsonPayload.error | ConvertTo-Json -Compress) }
                throw (New-Object System.Exception("Server stream error: $ErrMsg"))
            }

            $TextChunk    = ""
            $ThoughtChunk = ""

            if ($JsonPayload.delta) {
                if ($JsonPayload.delta.type -eq "thought" -or $JsonPayload.delta.thought) {
                    $ThoughtChunk = if ($JsonPayload.delta.thought) { [string]$JsonPayload.delta.thought } elseif ($JsonPayload.delta.text) { [string]$JsonPayload.delta.text } else { "." }
                } elseif ($JsonPayload.delta.text) {
                    $TextChunk = [string]$JsonPayload.delta.text
                }
            }
            elseif ($JsonPayload.candidates -and $JsonPayload.candidates[0].content -and $JsonPayload.candidates[0].content.parts) {
                foreach ($part in $JsonPayload.candidates[0].content.parts) {
                    if ($part.thought) {
                        $ThoughtChunk += [string]$part.text
                    } elseif ($part.text) {
                        $TextChunk += [string]$part.text
                    }
                }
            }
            elseif ($JsonPayload.outputs) {
                foreach ($out in $JsonPayload.outputs) {
                    if ($out.type -eq "thought") {
                        $ThoughtChunk += [string]$out.text
                    } elseif ($out.text -and $FullBuilder.Length -eq 0) {
                        $TextChunk += [string]$out.text
                    }
                }
            }

            if (-not [string]::IsNullOrWhiteSpace($ThoughtChunk)) {
                Show-EscNoticeOnce
                $ThoughtChars += $ThoughtChunk.Length
                $EstThinkTok   = [math]::Max(1, [math]::Round($ThoughtChars / 4))
                $ElapStr       = $StreamSw.Elapsed.ToString("mm\:ss")
                Write-Host ("`r  [MODEL THINKING... ~{0} reasoning tokens generated | Elapsed: {1}]   " -f $EstThinkTok, $ElapStr) -NoNewline -ForegroundColor DarkCyan
                $InThinkingLine = $true
            }

            if (-not [string]::IsNullOrWhiteSpace($TextChunk)) {
                Show-EscNoticeOnce
                if ($InThinkingLine) {
                    Write-Host "`n"
                    $InThinkingLine = $false
                }
                $PrintedAnyText = $true
                [void]$FullBuilder.Append($TextChunk)
                Write-Host $TextChunk -NoNewline -ForegroundColor Gray
            }
        }
    } finally {
        try { $Reader.Close() } catch {}
        try { $Resp.Close() } catch {}
    }

    if ($PrintedAnyText) {
        Write-Host "`n  +--------------------------------------------------------------------------+" -ForegroundColor DarkGreen
    }

    $FinalId = if ($StreamJobId) { $StreamJobId } else { "stream_" + (Get-Date -Format "yyyyMMdd_HHmmss") }
    return [PSCustomObject]@{
        Id   = $FinalId
        Text = $FullBuilder.ToString()
    }
}

function Invoke-DirectStreamGenerateContent([string]$TargetModel, [int]$MaxTokens, [bool]$UseThinking = $true) {
    $EffectivePrompt = $script:FullPrompt
    if ($script:PrevId -and $script:ChosenSessionDir) {
        $PrevP = Resolve-SessionFilePath -SessionFolder $script:ChosenSessionDir -SubFolder "Input"  -FileName "prompt.txt"
        $PrevR = Resolve-SessionFilePath -SessionFolder $script:ChosenSessionDir -SubFolder "Output" -FileName "response.txt"
        $CtxParts = New-Object System.Collections.Generic.List[string]
        if (Test-Path -LiteralPath $PrevP) { $CtxParts.Add("PREVIOUS USER PROMPT:`n" + ([System.IO.File]::ReadAllText($PrevP, $Utf8NoBom))) }
        if (Test-Path -LiteralPath $PrevR) { $CtxParts.Add("PREVIOUS ASSISTANT RESPONSE:`n" + ([System.IO.File]::ReadAllText($PrevR, $Utf8NoBom))) }
        if ($CtxParts.Count -gt 0) {
            $EffectivePrompt = ($CtxParts -join "`n`n") + "`n`nNEW REQUEST:`n" + $script:FullPrompt
        }
    }

    $SafeTokens = [math]::Min($MaxTokens, $DefaultSyncOutputLimit)
    $GenCfg = @{ maxOutputTokens = [int]$SafeTokens }
    if ($UseThinking -and ($TargetModel -notmatch "^(gemma-|gemini-decision-)")) {
        $GenCfg["thinkingConfig"] = @{
            thinkingLevel   = $ThinkingLevel.ToUpper()
            includeThoughts = $true
        }
    }

    $Payload = @{
        contents = @(
            @{
                role  = "user"
                parts = @( @{ text = $EffectivePrompt } )
            }
        )
        generationConfig = $GenCfg
    }
    $Bytes = [System.Text.Encoding]::UTF8.GetBytes(($Payload | ConvertTo-Json -Depth 8))
    $Uri   = "https://generativelanguage.googleapis.com/v1beta/models/$($TargetModel):streamGenerateContent?alt=sse"

    Write-Host "  -> Connecting live SSE stream (:streamGenerateContent) to '$TargetModel'..." -ForegroundColor Cyan
    $StreamRes = Invoke-SseStreamWithEsc -Uri $Uri -ReqHeaders $Headers -BodyBytes $Bytes -TimeoutSec 600
    return [PSCustomObject]@{ Id = $StreamRes.Id; Model = $TargetModel; Text = $StreamRes.Text }
}

function Invoke-GeminiStreamingSession([string]$InitialModel, [int]$MaxTokens) {
    $ActiveModel     = $InitialModel
    $QueueTimer      = [System.Diagnostics.Stopwatch]::StartNew()
    $Attempt         = 0
    $MaxRetries      = 3
    $IncludeThinking = ($ActiveModel -notmatch "^(gemma-|gemini-decision-)")
    $EffectiveMaxTok = $MaxTokens
    $Rng             = New-Object System.Random

    while ($true) {
        $Attempt++
        $ElapsedStr = $QueueTimer.Elapsed.ToString("mm\:ss")

        $QState = Get-QuotaState
        if ($QState.SecUntilRpmSlot -gt 0) {
            Write-Host "  -> [5 RPM Rate Limit Guard] Pausing $($QState.SecUntilRpmSlot)s before attempt #$Attempt..." -ForegroundColor Yellow
            Start-Sleep -Seconds $QState.SecUntilRpmSlot
        }

        Write-Host "`n  -> [Attempt #$Attempt/$MaxRetries | Key RPD Used Today: $($QState.DailyCount)/$FreeTierRpdLimit | Elapsed: $ElapsedStr] Opening live stream to '$ActiveModel'..." -ForegroundColor Cyan

        $GenConfig = @{ max_output_tokens = [int]$EffectiveMaxTok }
        if ($IncludeThinking -and ($ActiveModel -notmatch "^(gemma-|gemini-decision-)")) {
            $GenConfig["thinking_level"] = $ThinkingLevel.ToLower()
        }
        $InteractionsPayload = @{
            model             = $ActiveModel
            input             = $script:FullPrompt
            store             = $true
            stream            = $true
            generation_config = $GenConfig
        }
        if ($script:PrevId -and $script:PrevId -notlike "sync_*" -and $script:PrevId -notlike "stream_*") {
            $InteractionsPayload["previous_interaction_id"] = $script:PrevId
        }
        $InteractionsBytes = [System.Text.Encoding]::UTF8.GetBytes(($InteractionsPayload | ConvertTo-Json -Depth 6))

        try {
            $StreamUri = "https://generativelanguage.googleapis.com/v1beta/interactions?alt=sse"
            $StreamRes = Invoke-SseStreamWithEsc -Uri $StreamUri -ReqHeaders $Headers -BodyBytes $InteractionsBytes -TimeoutSec 600
            if (-not [string]::IsNullOrWhiteSpace($StreamRes.Text)) {
                # Only count against Daily Request & Token Quota when a valid response is actually received!
                Record-QuotaEvent -InputTokens $script:TotalEstimatedInputTokens
                return [PSCustomObject]@{ Id = $StreamRes.Id; Model = $ActiveModel; Text = $StreamRes.Text }
            }
            Write-Host "  -> /interactions stream returned empty payload; switching to :streamGenerateContent?alt=sse..." -ForegroundColor Yellow
            $FallbackRes = Invoke-DirectStreamGenerateContent -TargetModel $ActiveModel -MaxTokens $EffectiveMaxTok -UseThinking $IncludeThinking
            if (-not [string]::IsNullOrWhiteSpace($FallbackRes.Text)) {
                Record-QuotaEvent -InputTokens $script:TotalEstimatedInputTokens
            }
            return $FallbackRes
        } catch {
            $Telemetry = Parse-HttpErrorTelemetry $_
            Write-Host "`n     +------------------- API ERROR TELEMETRY (Quota Not Charged) -------------------+" -ForegroundColor DarkYellow
            Write-Host "     | HTTP Status : $($Telemetry.HttpCode) ($($Telemetry.Status))" -ForegroundColor Yellow
            if ($Telemetry.Reason) {
                Write-Host "     | RPC Reason  : $($Telemetry.Reason)" -ForegroundColor Yellow
            }
            Write-Host "     | Server Msg  : $($Telemetry.Message)" -ForegroundColor White
            Write-Host "     +-------------------------------------------------------------------------------+" -ForegroundColor DarkYellow

            if ($Telemetry.HttpCode -in @(400, 404, 500, 501)) {
                Write-Host "  -> Falling back to direct :streamGenerateContent live stream for '$ActiveModel'..." -ForegroundColor Yellow
                try {
                    $FallbackRes = Invoke-DirectStreamGenerateContent -TargetModel $ActiveModel -MaxTokens $EffectiveMaxTok -UseThinking $IncludeThinking
                    if (-not [string]::IsNullOrWhiteSpace($FallbackRes.Text)) {
                        Record-QuotaEvent -InputTokens $script:TotalEstimatedInputTokens
                    }
                    return $FallbackRes
                } catch {
                    $FbTel = Parse-HttpErrorTelemetry $_
                    if ($FbTel.HttpCode -eq 400 -and $IncludeThinking) {
                        try {
                            $FallbackRes = Invoke-DirectStreamGenerateContent -TargetModel $ActiveModel -MaxTokens $EffectiveMaxTok -UseThinking $false
                            if (-not [string]::IsNullOrWhiteSpace($FallbackRes.Text)) {
                                Record-QuotaEvent -InputTokens $script:TotalEstimatedInputTokens
                            }
                            return $FallbackRes
                        } catch {
                            $FbTel = Parse-HttpErrorTelemetry $_
                        }
                    }
                    $Telemetry = $FbTel
                    Write-Host "     [Fallback Stream Telemetry (Quota Not Charged)] HTTP $($Telemetry.HttpCode): $($Telemetry.Message)" -ForegroundColor Red
                }
            }

            $IsTransient = ($Telemetry.HttpCode -in @(429, 502, 503, 504)) -or ($Telemetry.Status -match "UNAVAILABLE|RESOURCE_EXHAUSTED") -or ($Telemetry.Message -match "high demand|overloaded|try again later")
            if ($IsTransient -and $Attempt -lt $MaxRetries) {
                $BaseWait = [math]::Min(30, [math]::Max(13, [int](12 * $Attempt)))
                $Jitter   = $Rng.Next(1, 5)
                $WaitSec  = if ($Telemetry.RetryAfter -gt 0) { [math]::Max(13, $Telemetry.RetryAfter) } else { $BaseWait + $Jitter }

                $Action = Wait-InteractivePoll -WaitSeconds $WaitSec -Timer $QueueTimer -BannerText "[QUEUE BACKOFF ($Attempt/$MaxRetries) - Quota Not Charged]" -ActiveJobId "" -Color "Yellow"
                Write-Host ""
                if ($Action -eq "SWITCH_MODEL") {
                    $ActiveModel     = Select-GeminiModel -CurrentDefault $ActiveModel
                    $Attempt         = 0
                    $IncludeThinking = ($ActiveModel -notmatch "^(gemma-|gemini-decision-)")
                    $EffectiveMaxTok = $MaxTokens
                }
                continue
            }

            $NextAct = (Read-Host "`nChoose: [S] Switch Model, [K] Change API Key, [R] Retry '$ActiveModel', or [Q] Quit (Default: Q)").Trim()
            if ($NextAct -match "^[Kk]$") {
                $NewKey = (Read-Host "Paste your new Gemini API key").Trim()
                if (-not [string]::IsNullOrWhiteSpace($NewKey)) { Save-ApiKeyAndRelaunch -NewKey $NewKey }
            }
            elseif ($NextAct -match "^[Ss]$") {
                $ActiveModel     = Select-GeminiModel -CurrentDefault $ActiveModel
                $Attempt         = 0
                $IncludeThinking = ($ActiveModel -notmatch "^(gemma-|gemini-decision-)")
                $EffectiveMaxTok = $MaxTokens
                continue
            }
            elseif ($NextAct -match "^[Rr]$") {
                $Attempt = 0
                continue
            }
            exit 1
        }
    }
}

# ==============================================================================
# CONTINUOUS CHAT LOOP (Steps 4 - 8 repeat seamlessly when continuing chat)
# ==============================================================================
$ChatLoopActive = $true
$IsFirstTurn    = $true

while ($ChatLoopActive) {
    $script:EscNoticePrinted = $false

    # --------------------------------------------------------------------------
    # 4. ATTACH FILES (Header prints ONCE; only the prompt line repeats)
    # --------------------------------------------------------------------------
    $SelectedPaths = New-Object System.Collections.Generic.List[string]
    if ($IsFirstTurn -and $DroppedPaths -and $DroppedPaths.Count -gt 0) {
        foreach ($dp in $DroppedPaths) {
            if (-not $SelectedPaths.Contains($dp)) { $SelectedPaths.Add($dp) }
        }
    }
    $IsFirstTurn = $false

    Write-Host "`n================ ATTACH FILES (MAX $MaxFileLimit RECOMMENDED) ================" -ForegroundColor Cyan
    Write-Host "  1. Add Multiple Files (Windows File Picker)"
    Write-Host "  2. Done / Proceed to Prompt (Default: Press Enter)" -ForegroundColor Green
    Write-Host "  * Or drag and drop files/folders directly onto this console line and press Enter" -ForegroundColor DarkCyan
    Write-Host "===================================================================" -ForegroundColor Cyan

    $SelectingFiles = $true
    while ($SelectingFiles) {
        $FChoice = (Read-Host "Select (1-2), press Enter to proceed, or Drag & Drop file(s) here").Trim()

        if ([string]::IsNullOrWhiteSpace($FChoice) -or $FChoice -eq "2") {
            $SelectingFiles = $false
        }
        elseif ($FChoice -eq "1") {
            $FileBrowser = New-Object System.Windows.Forms.OpenFileDialog
            $FileBrowser.InitialDirectory = $WorkDir
            $FileBrowser.Multiselect = $true
            $FileBrowser.Title = "Select code/text files to attach"
            $FileBrowser.Filter = "Code & Text Files (*.cs;*.txt;*.json;*.xml;*.shader;*.md;*.py;*.js;*.ts;*.html;*.css;*.cpp;*.h;*.cginc;*.hlsl;*.bat;*.ps1)|*.cs;*.txt;*.json;*.xml;*.shader;*.md;*.py;*.js;*.ts;*.html;*.css;*.cpp;*.h;*.cginc;*.hlsl;*.bat;*.ps1|All Files (*.*)|*.*"
            if ($FileBrowser.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                foreach ($f in $FileBrowser.FileNames) {
                    if (-not $SelectedPaths.Contains($f)) { $SelectedPaths.Add($f) }
                }
            }
        }
        else {
            $DraggedList = Parse-DraggedInputPaths -RawLine $FChoice
            if ($DraggedList.Count -gt 0) {
                foreach ($dp in $DraggedList) {
                    if ([System.IO.Path]::GetFullPath($dp) -ieq [System.IO.Path]::GetFullPath($BatPath)) {
                        Write-Host "  -> [Safety Skip] Skipped '$dp' (this active runner .bat contains your API key)." -ForegroundColor Yellow
                        continue
                    }
                    if (-not $SelectedPaths.Contains($dp)) {
                        $SelectedPaths.Add($dp)
                    }
                }
            } else {
                Write-Host "  [Notice] Could not resolve path(s) from '$FChoice'. Drag & drop valid files/folders or choose 1 or 2." -ForegroundColor DarkYellow
            }
        }
    }

    # Expand folders & validate allowed extensions
    $CandidateFiles = @()
    foreach ($Path in $SelectedPaths) {
        $CleanPath = $Path.Trim('"').Trim("'")
        if ([string]::IsNullOrWhiteSpace($CleanPath)) { continue }

        if ($CleanPath.StartsWith($Sys32Path, [System.StringComparison]::OrdinalIgnoreCase)) {
            Write-Host "Warning: Skipping blocked System32 path '$CleanPath'" -ForegroundColor Red
            continue
        }
        if ([System.IO.Path]::GetFullPath($CleanPath) -ieq [System.IO.Path]::GetFullPath($BatPath)) {
            continue
        }

        if (Test-Path -LiteralPath $CleanPath -PathType Container) {
            $SubFiles = Get-ChildItem -LiteralPath $CleanPath -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension.ToLower() -in $AllowedExts -and $_.FullName -ine $BatPath }
            foreach ($f in $SubFiles) {
                $CandidateFiles += [PSCustomObject]@{
                    FullName = $f.FullName
                    RelPath  = $f.FullName.Substring($CleanPath.Length).TrimStart('\')
                }
            }
        }
        elseif (Test-Path -LiteralPath $CleanPath -PathType Leaf) {
            $Ext = [System.IO.Path]::GetExtension($CleanPath).ToLower()
            if ($Ext -notin $AllowedExts) {
                Write-Host "Warning: Skipping unsupported file '$CleanPath' (Allowed: $($AllowedExts -join ', '))" -ForegroundColor DarkYellow
            } else {
                $CandidateFiles += [PSCustomObject]@{
                    FullName = $CleanPath
                    RelPath  = [System.IO.Path]::GetFileName($CleanPath)
                }
            }
        }
    }

    # Warn if more than 10 files were selected
    if ($CandidateFiles.Count -gt $MaxFileLimit) {
        Write-Host "`n[WARNING] You selected $($CandidateFiles.Count) valid files, which exceeds the recommended limit of $MaxFileLimit files!" -ForegroundColor Red
        $LimitChoice = Read-Host "Choose: [T] Trim to first $MaxFileLimit files, [A] Include ALL $($CandidateFiles.Count) files anyway, or [C] Cancel (Default: T)"
        if ($LimitChoice -match "^[Cc]$") {
            Write-Host "Operation cancelled by user." -ForegroundColor Yellow
            exit 0
        }
        elseif ($LimitChoice -notmatch "^[Aa]$") {
            $CandidateFiles = $CandidateFiles | Select-Object -First $MaxFileLimit
            Write-Host "-> Trimmed selection to the first $MaxFileLimit files." -ForegroundColor Yellow
        } else {
            Write-Host "-> Proceeding with all $($CandidateFiles.Count) files." -ForegroundColor Yellow
        }
    }

    $PackedCode = New-Object System.Text.StringBuilder
    $FileCount  = 0
    foreach ($Item in $CandidateFiles) {
        [void]$PackedCode.AppendLine("<file path=`"$($Item.RelPath)`">")
        [void]$PackedCode.AppendLine([System.IO.File]::ReadAllText($Item.FullName))
        [void]$PackedCode.AppendLine("</file>`n")
        $FileCount++
    }

    $EstimatedFileTokens = [math]::Round($PackedCode.Length / 4)
    if ($FileCount -gt 0) {
        Write-Host "-> Packed $FileCount file(s) (~$EstimatedFileTokens estimated tokens)." -ForegroundColor Cyan
    } else {
        Write-Host "-> No files attached for this turn." -ForegroundColor DarkGray
    }

    # --------------------------------------------------------------------------
    # 5. ENTER MULTILINE PROMPT (Preserves Empty Lines Inside Pastes!)
    # --------------------------------------------------------------------------
    $PromptFile = Join-Path $WorkDir "prompt.txt"
    $UserTask   = ""

    if (Test-Path -LiteralPath $PromptFile) {
        $UseFileChoice = Read-Host "`nprompt.txt detected in root folder! Load prompt from prompt.txt? [Y/N] (Default: Y)"
        if ($UseFileChoice -notmatch "^[Nn]$") {
            $UserTask = [System.IO.File]::ReadAllText($PromptFile).Trim()
            Write-Host "-> Loaded instructions from prompt.txt" -ForegroundColor Green
        }
    }

    if ([string]::IsNullOrWhiteSpace($UserTask)) {
        Write-Host "`n+===================================================================+" -ForegroundColor Blue
        Write-Host "| [USER PROMPT - MULTILINE] Type or paste below (blank lines kept). |" -ForegroundColor Cyan
        Write-Host "| Type END on its own line + Enter to submit.                       |" -ForegroundColor Cyan
        Write-Host "+===================================================================+" -ForegroundColor Blue
        $PromptLines = New-Object System.Collections.Generic.List[string]
        while ($true) {
            $Line = Read-Host
            if ($null -eq $Line) { break }
            if ($Line.Trim() -eq "END") { break }
            $PromptLines.Add($Line)
        }
        $UserTask = ($PromptLines -join "`n").Trim()
        Write-Host "+===================================================================+" -ForegroundColor Blue
    }

    if ([string]::IsNullOrWhiteSpace($UserTask)) {
        Write-Host "No prompt entered. Exiting." -ForegroundColor Red
        exit 1
    }

    if ($FileCount -gt 0) {
        $script:FullPrompt = @"
You are a senior software engineer.
Modify or expand the codebase below according to these requirements:
$UserTask

CRITICAL OUTPUT RULES:
- If you show small code snippets or explanations in your discussion, use standard Markdown code blocks (```csharp ... ```) and NEVER wrap partial snippets in <file> tags.
- At the tail/end of your response, output every modified and new complete file in full inside <file path="relative/path.ext">...</file> tags.
- Never truncate, summarize, or use '// ...' placeholders inside <file> tags.

CODEBASE:
$($PackedCode.ToString())
"@
    } else {
        $script:FullPrompt = @"
$UserTask

CRITICAL OUTPUT RULES:
- For small code snippets or examples in your explanation, use standard Markdown code blocks (``` ... ```) and do NOT wrap partial snippets in <file> tags.
- Only if outputting complete, standalone files meant to be saved to disk, place each full file at the end of your response inside <file path="relative/path.ext">...</file> tags without '// ...' placeholders.
"@
    }

    # --------------------------------------------------------------------------
    # 6. UNIFIED 1M WINDOW & FREE TIER RATE-LIMIT / QUOTA VALIDATION
    # --------------------------------------------------------------------------
    $script:TotalEstimatedInputTokens = [math]::Round($script:FullPrompt.Length / 4)
    $RemainingContextWindow           = $UnifiedContextLimit - $script:TotalEstimatedInputTokens - $ThinkingReserve

    if ($RemainingContextWindow -le 1024) {
        Write-Host "`n[CONTEXT WINDOW ERROR] Estimated input (~$($script:TotalEstimatedInputTokens) tokens) + thinking reserve ($ThinkingReserve tokens) exceeds the 1,048,576 unified token window!" -ForegroundColor Red
        exit 1
    }

    $LiveQuota = Get-QuotaState
    if ($script:TotalEstimatedInputTokens -gt $FreeTierTpmLimit) {
        Write-Host "`n[RATE LIMIT WARNING] Your input (~$($script:TotalEstimatedInputTokens) tokens) exceeds the Free Tier limit of $FreeTierTpmLimit input tokens per minute!" -ForegroundColor Red
        $ContTpm = Read-Host "Proceed anyway (requires Paid Billing Tier)? [Y/N] (Default: N)"
        if ($ContTpm -notmatch "^[Yy]$") { exit 0 }
    } elseif (($LiveQuota.TokensLastMin + $script:TotalEstimatedInputTokens) -gt $FreeTierTpmLimit) {
        Write-Host "`n[TPM RATE WARNING] Sending ~$($script:TotalEstimatedInputTokens) tokens now brings key $($LiveQuota.KeyMask)'s 60s rolling total to $($LiveQuota.TokensLastMin + $script:TotalEstimatedInputTokens) / $FreeTierTpmLimit TPM." -ForegroundColor Yellow
        Write-Host "Pausing 15 seconds to let your rolling 1-minute token bucket clear..." -ForegroundColor Cyan
        Start-Sleep -Seconds 15
    }

    if ($LiveQuota.SecUntilRpmSlot -gt 0) {
        Write-Host "`n[RPM RATE GUARD] Key $($LiveQuota.KeyMask) has used $($LiveQuota.ReqsLastMin)/$FreeTierRpmLimit successful requests in the last 60s. Auto-waiting $($LiveQuota.SecUntilRpmSlot)s to respect the 5 RPM limit..." -ForegroundColor Yellow
        Start-Sleep -Seconds $LiveQuota.SecUntilRpmSlot
    }

    if ($script:TotalEstimatedInputTokens -ge $LongDecodeInputCutoff) {
        $MaxOutputTokens = [math]::Min($RemainingContextWindow, 524288)
        Write-Host "-> Auto Mode: LONG DECODE STREAMING (~$($script:TotalEstimatedInputTokens) input tokens; output cap extended to $MaxOutputTokens tokens)" -ForegroundColor Cyan
    } else {
        $MaxOutputTokens = [math]::Min($DefaultSyncOutputLimit, $RemainingContextWindow)
        Write-Host "-> Auto Mode: LIVE STREAMING (~$($script:TotalEstimatedInputTokens) input tokens; $MaxOutputTokens max output tokens)" -ForegroundColor DarkCyan
    }

    # --------------------------------------------------------------------------
    # 7. EXECUTE STREAMING REQUEST
    # --------------------------------------------------------------------------
    $Result        = Invoke-GeminiStreamingSession -InitialModel $Model -MaxTokens $MaxOutputTokens
    $InteractionId = $Result.Id
    $Model         = $Result.Model
    $FinalText     = $Result.Text

    # --------------------------------------------------------------------------
    # 8. SAVE TO <SessionId>\meta.json, <SessionId>\Input\, AND <SessionId>\Output\
    # --------------------------------------------------------------------------
    $SessionOutDir = Join-Path $OutputRoot $InteractionId
    $InputDir      = Join-Path $SessionOutDir "Input"
    $OutputDir     = Join-Path $SessionOutDir "Output"

    foreach ($dirToMake in @($SessionOutDir, $InputDir, $OutputDir)) {
        if (-not (Test-Path -LiteralPath $dirToMake)) {
            [void](New-Item -ItemType Directory -Path $dirToMake -Force)
        }
    }

    # 8a. Save Input\prompt.txt & copy all attached input files into Input\
    $PromptOutFile = Join-Path $InputDir "prompt.txt"
    $PromptLog     = $UserTask
    $CopiedInputs  = New-Object System.Collections.Generic.List[string]

    if ($CandidateFiles.Count -gt 0) {
        $AttachedNames = ($CandidateFiles | ForEach-Object { $_.RelPath }) -join ", "
        $PromptLog    += "`r`n`r`n[Attached Files ($($CandidateFiles.Count)): $AttachedNames]"

        foreach ($InItem in $CandidateFiles) {
            $RelInPath = $InItem.RelPath.TrimStart('\', '/') -replace '/', '\'
            # Avoid overwriting Input\prompt.txt if user attached a file also named prompt.txt
            if ($RelInPath -ieq "prompt.txt") { $RelInPath = "attached_prompt.txt" }
            $DestInPath = Join-Path $InputDir $RelInPath
            $FullInDest = [System.IO.Path]::GetFullPath($DestInPath)

            if ($FullInDest.StartsWith($InputDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                $DestInParent = [System.IO.Path]::GetDirectoryName($FullInDest)
                if (-not (Test-Path -LiteralPath $DestInParent)) {
                    [void](New-Item -ItemType Directory -Path $DestInParent -Force)
                }
                Copy-Item -LiteralPath $InItem.FullName -Destination $FullInDest -Force
                $CopiedInputs.Add($FullInDest)
            }
        }
    }
    [System.IO.File]::WriteAllText($PromptOutFile, $PromptLog, $Utf8NoBom)

    # 8b. Extract ONLY complete files into Output\ (keep partial code snippets inline in Output\response.txt!)
    $FilePattern    = '(?s)<file\s+path="([^"]+)">\r?\n?(.*?)\r?\n?</file>'
    $ExtractedFiles = New-Object System.Collections.Generic.List[string]

    $ResponseFormatted = [regex]::Replace($FinalText, $FilePattern, {
        param($Match)
        $RawRelPath  = $Match.Groups[1].Value.Trim()
        $RelFilePath = $RawRelPath.TrimStart('\', '/') -replace '/', '\'
        $FileContent = $Match.Groups[2].Value

        # If this block is just a partial snippet/fragment, keep it inline inside response.txt!
        if (-not (Test-IsCompleteFileContent -RelPath $RelFilePath -Content $FileContent)) {
            $ExtLabel = [System.IO.Path]::GetExtension($RelFilePath).TrimStart('.')
            return "`r`n[Inline Code Snippet: $RelFilePath]`r`n``````$ExtLabel`r`n$FileContent`r`n```````r`n"
        }

        # Avoid colliding with Output\response.txt
        $SafeRelPath = if ($RelFilePath -ieq "response.txt") { "generated_response.txt" } else { $RelFilePath }
        $TargetPath  = Join-Path $OutputDir $SafeRelPath
        $FullTarget  = [System.IO.Path]::GetFullPath($TargetPath)

        if (-not $FullTarget.StartsWith($OutputDir, [System.StringComparison]::OrdinalIgnoreCase)) {
            Write-Host "  [SECURITY SKIP] Blocked unsafe output path: $RelFilePath" -ForegroundColor Red
            return $Match.Value
        }

        $TargetDir = [System.IO.Path]::GetDirectoryName($FullTarget)
        if (-not (Test-Path -LiteralPath $TargetDir)) {
            [void](New-Item -ItemType Directory -Path $TargetDir -Force)
        }
        [System.IO.File]::WriteAllText($FullTarget, $FileContent, $Utf8NoBom)
        $ExtractedFiles.Add($FullTarget)

        return "`r`n+-------------------------------------------------------------------+`r`n| [FILE STAMP] Extracted Full File -> Output\$SafeRelPath`r`n+-------------------------------------------------------------------+`r`n"
    })

    $ResponseOutFile = Join-Path $OutputDir "response.txt"
    [System.IO.File]::WriteAllText($ResponseOutFile, $ResponseFormatted.Trim(), $Utf8NoBom)

    # 8c. Save meta.json at the root of the session folder
    $PreviewTitle = if ($UserTask.Length -gt 45) { $UserTask.Substring(0, 45) + "..." } else { $UserTask }
    $PreviewTitle = ($PreviewTitle -replace "[\r\n]+", " ").Trim()
    $CurrentTurnCount = $PreviousTurns + 1

    $MetaObj = [ordered]@{
        chat_id             = $InteractionId
        last_interaction_id = $InteractionId
        timestamp           = (Get-Date -Format "yyyy-MM-dd HH:mm")
        model               = $Model
        title               = $PreviewTitle
        turns               = $CurrentTurnCount
    }
    $MetaOutFile = Join-Path $SessionOutDir "meta.json"
    [System.IO.File]::WriteAllText($MetaOutFile, ($MetaObj | ConvertTo-Json -Depth 5), $Utf8NoBom)

    Write-Host "`n+===================================================================+" -ForegroundColor DarkGreen
    Write-Host "| [GEMINI AI SUMMARY ($Model)]" -ForegroundColor Green
    Write-Host "+===================================================================+" -ForegroundColor DarkGreen
    Write-Host $ResponseFormatted.Trim() -ForegroundColor Gray
    Write-Host "+===================================================================+" -ForegroundColor DarkGreen

    foreach ($ef in $ExtractedFiles) {
        Write-Host "  [EXTRACTED FULL FILE] -> $ef" -ForegroundColor Cyan
    }

    $FinalQuota = Get-QuotaState
    Write-Host "`nSUCCESS! Session saved to: $SessionOutDir" -ForegroundColor Green
    Write-Host "  -> Metadata saved to : $MetaOutFile (Turns: $CurrentTurnCount)" -ForegroundColor Gray
    Write-Host "  -> Input folder      : $InputDir (prompt.txt + $($CopiedInputs.Count) copied input file(s))" -ForegroundColor Gray
    Write-Host "  -> Output folder     : $OutputDir (response.txt + $($ExtractedFiles.Count) extracted full file(s))" -ForegroundColor Cyan
    Write-Host "  -> Key Quota Today   : $($FinalQuota.DailyCount) / $FreeTierRpdLimit successful RPD used on key $($FinalQuota.KeyMask)." -ForegroundColor Cyan

    # --------------------------------------------------------------------------
    # 9. DIRECTLY CONTINUE CHAT OR EXIT
    # --------------------------------------------------------------------------
    $script:PrevId           = $InteractionId
    $script:ChosenSessionDir = $SessionOutDir
    $PreviousTurns           = $CurrentTurnCount

    $ContChat = (Read-Host "`nContinue this chat session (Turn #$($CurrentTurnCount + 1))? [Y/N] (Default: Y)").Trim()
    if ($ContChat -match "^[Nn]$") {
        $ChatLoopActive = $false
        Write-Host "Exiting session. Goodbye!" -ForegroundColor Cyan
    } else {
        Write-Host "`n-> Continuing chat session '$InteractionId' (Turn #$($CurrentTurnCount + 1))..." -ForegroundColor Green
    }
}