[CmdletBinding()]
param(
    [string]$ConfigPath         = "",
    [string]$CookiesPath        = "",
    [string]$CookiesFromBrowser = "",
    [switch]$DryRun,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$ScriptDir = if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) {
    Split-Path -Path $PSCommandPath -Parent
}
elseif ($MyInvocation.MyCommand.Path) {
    Split-Path -Path $MyInvocation.MyCommand.Path -Parent
}
elseif ($PSScriptRoot) {
    $PSScriptRoot
}
else {
    [System.AppDomain]::CurrentDomain.BaseDirectory.TrimEnd('\', '/')
}

$LogDir  = $ScriptDir
$LogFile = Join-Path $LogDir "popcorn.log"

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $ScriptDir "config.psd1"
}
if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    Write-Error "Configuration file not found: $ConfigPath"
    exit 1
}

$Config = Import-PowerShellDataFile -Path $ConfigPath

function Get-ConfigValue {
    param(
        [hashtable]$Data,
        [string]$Key,
        $Default = $null
    )
    if ($null -ne $Data -and $Data.ContainsKey($Key)) {
        return $Data[$Key]
    }
    return $Default
}

$JellyfinUrl               = [string](Get-ConfigValue $Config "JellyfinUrl" "")
$ApiKey                    = [string](Get-ConfigValue $Config "ApiKey" "")
$LibraryNames              = @(Get-ConfigValue $Config "LibraryNames" @())
$PathMapsRaw               = Get-ConfigValue $Config "PathMaps" @{}
$PathMaps                  = @{}
if ($PathMapsRaw -is [hashtable]) {
    $PathMaps = $PathMapsRaw
}

$YtDlpPath                 = [string](Get-ConfigValue $Config "YtDlpPath" "yt-dlp")
$PythonPath                = [string](Get-ConfigValue $Config "PythonPath" "python")
$FfmpegPath                = [string](Get-ConfigValue $Config "FfmpegPath" "ffmpeg")
$FfprobePath               = [string](Get-ConfigValue $Config "FfprobePath" "ffprobe")
$DefaultCookiesPath        = [string](Get-ConfigValue $Config "DefaultCookiesPath" "")
$DefaultCookiesFromBrowser = [string](Get-ConfigValue $Config "DefaultCookiesFromBrowser" "")
$MaxHeight                 = [int](Get-ConfigValue $Config "MaxHeight" 1080)
$TrailerFormat             = [string](Get-ConfigValue $Config "TrailerFormat" "mp4")
$CooldownSeconds           = [int](Get-ConfigValue $Config "CooldownSeconds" 1367)
$MaxCooldownSeconds        = [int](Get-ConfigValue $Config "MaxCooldownSeconds" 60)
$UseRemoteEjs              = [bool](Get-ConfigValue $Config "UseRemoteEjs" $true)

$DefaultDryRun             = [bool](Get-ConfigValue $Config "DefaultDryRun" $false)
$DefaultForce              = [bool](Get-ConfigValue $Config "DefaultForce" $false)
$RefreshAfterDownload      = [bool](Get-ConfigValue $Config "RefreshAfterDownload" $true)
$PageSize                  = [int](Get-ConfigValue $Config "PageSize" 500)

$IsRadarrHook = (-not [string]::IsNullOrWhiteSpace($env:radarr_movie_path)) -or (-not [string]::IsNullOrWhiteSpace($env:radarr_eventtype))
if ([string]::IsNullOrWhiteSpace($CookiesPath)) { $CookiesPath = $DefaultCookiesPath }
if ([string]::IsNullOrWhiteSpace($CookiesFromBrowser) -and -not $IsRadarrHook) {
    $CookiesFromBrowser = $DefaultCookiesFromBrowser
}
$UseDryRun = ($DryRun.IsPresent -or $DefaultDryRun)
$UseForce  = ($Force.IsPresent -or $DefaultForce)

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = "INFO"
    )
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "[$ts] [$Level] $Message"

    switch ($Level) {
        "ERROR" { Write-Host $line -ForegroundColor Red }
        "WARN"  { Write-Host $line -ForegroundColor Yellow }
        "OK"    { Write-Host $line -ForegroundColor Green }
        default { Write-Host $line -ForegroundColor Gray }
    }

    if (-not [string]::IsNullOrWhiteSpace($LogFile)) {
        try {
            $logDir = Split-Path -Path $LogFile -Parent
            if (-not [string]::IsNullOrWhiteSpace($logDir) -and -not (Test-Path -LiteralPath $logDir)) {
                New-Item -Path $logDir -ItemType Directory -Force | Out-Null
            }
            Add-Content -LiteralPath $LogFile -Value $line -Encoding ASCII
        }
        catch {
        }
    }
}

function Invoke-BoundedSleep {
    param(
        [int]$Seconds,
        [int]$CapSeconds = $MaxCooldownSeconds,
        [switch]$DidNetworkCall
    )
    if (-not $DidNetworkCall) { return }
    $clamped = [Math]::Min([Math]::Max($Seconds, 0), [Math]::Max($CapSeconds, 0))
    if ($clamped -gt 0) {
        Start-Sleep -Seconds $clamped
    }
}

function Get-TrailerTargetInfo {
    param(
        [string]$MovieFilePath,
        [string]$Title,
        [string]$Year
    )
    $folder = Split-Path -Path $MovieFilePath -Parent
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($MovieFilePath)

    $cleanTitle = $Title
    $cleanYear  = $Year
    if ([string]::IsNullOrWhiteSpace($cleanTitle)) {
        if ($baseName -match '^(.*?)\s*\((\d{4})\)') {
            $cleanTitle = $Matches[1].Trim()
            if ([string]::IsNullOrWhiteSpace($cleanYear)) { $cleanYear = $Matches[2] }
        }
        else {
            $cleanTitle = $baseName
        }
    }

    $safeName = $cleanTitle.ToLowerInvariant()
    $safeName = $safeName -replace '[\\/:*?"<>|]', ''
    $safeName = ($safeName -replace '\s+', ' ').Trim()

    if (-not [string]::IsNullOrWhiteSpace($cleanYear)) {
        $trailerFile = "$safeName ($cleanYear)-trailer.$TrailerFormat"
    }
    else {
        $trailerFile = "$safeName-trailer.$TrailerFormat"
    }

    return [PSCustomObject]@{
        Folder      = $folder
        Title       = $cleanTitle
        Year        = $cleanYear
        TrailerFile = $trailerFile
        TrailerPath = (Join-Path $folder $trailerFile)
    }
}

function Test-TrailerExists {
    param([string]$Folder)
    if ([string]::IsNullOrWhiteSpace($Folder) -or -not (Test-Path -LiteralPath $Folder -PathType Container)) {
        return $false
    }
    $existing = @(
        Get-ChildItem -LiteralPath $Folder -File -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name -match '-trailer(\s*\(\d{4}\))?\.(mp4|mkv|webm|mov|avi)$'
            }
    )
    return ($existing.Count -gt 0)
}

function Convert-JellyfinPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or $null -eq $PathMaps -or $PathMaps.Count -eq 0) {
        return $Path
    }
    $sortedKeys = @($PathMaps.Keys | Sort-Object { $_.Length } -Descending)
    foreach ($from in $sortedKeys) {
        if ([string]::IsNullOrWhiteSpace($from)) { continue }
        $f = $from.Trim().TrimEnd('\', '/')
        $t = ([string]$PathMaps[$from]).Trim().TrimEnd('\', '/')
        if ($Path.Equals($f, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $t
        }
        $prefix = if ($f.Contains('/')) { "$f/" } else { "$f\" }
        if ($Path.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $sep = if ($t.Contains('/')) { "/" } else { "\" }
            return ($t + $sep + $Path.Substring($prefix.Length))
        }
    }
    return $Path
}

function Test-InDiscoveredDirs {
    param(
        [string]$ItemPath,
        [System.Collections.Generic.HashSet[string]]$AllowedDirs
    )
    if ($null -eq $AllowedDirs -or $AllowedDirs.Count -eq 0) { return $true }
    if ([string]::IsNullOrWhiteSpace($ItemPath)) { return $false }
    foreach ($dir in $AllowedDirs) {
        $d = $dir.Trim().TrimEnd('\', '/')
        $prefix = if ($d.Contains('/')) { "$d/" } else { "$d\" }
        if ($ItemPath.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -or
            $ItemPath.Equals($d, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Resolve-YtDlpRunner {
    if (Get-Command -Name $YtDlpPath -ErrorAction SilentlyContinue) {
        return [PSCustomObject]@{ Exe = $YtDlpPath; PrefixArgs = @() }
    }
    if (Test-Path -LiteralPath $YtDlpPath -PathType Leaf) {
        return [PSCustomObject]@{ Exe = $YtDlpPath; PrefixArgs = @() }
    }
    if (Get-Command -Name $PythonPath -ErrorAction SilentlyContinue) {
        Write-Log "yt-dlp executable '$YtDlpPath' not found; falling back to '$PythonPath -m yt_dlp'." "WARN"
        return [PSCustomObject]@{ Exe = $PythonPath; PrefixArgs = @("-m", "yt_dlp") }
    }
    throw "Neither '$YtDlpPath' nor '$PythonPath' was found. Install yt-dlp or update `$YtDlpPath."
}

function Invoke-YtDlpWithProgress {
    param(
        [string]$ExePath,
        [string[]]$Arguments
    )
    $captured = New-Object System.Collections.Generic.List[string]
    $inBar = $false

    & $ExePath @Arguments 2>&1 | ForEach-Object {
        $lineStr = $_.ToString()
        if ($lineStr.Length -eq 0) { return }
        $captured.Add($lineStr)

        if ($lineStr -match '^\[download\]\s+(\d+(?:\.\d+)?)%(.*)$') {
            $pctVal = [double]$Matches[1]
            $tail = ($Matches[2] -replace '\s+', ' ').Trim()
            $barWidth = 30
            $filled = [Math]::Min($barWidth, [Math]::Max(0, [Math]::Floor(($pctVal / 100) * $barWidth)))
            $empty = $barWidth - $filled
            $bar = ('#' * $filled) + ('-' * $empty)
            $displayTail = if ($tail.Length -gt 48) { $tail.Substring(0, 48) } else { $tail }
            Write-Host -NoNewline ("`r  [{0}] {1,5:N1}%  {2}   " -f $bar, $pctVal, $displayTail) -ForegroundColor Cyan
            $inBar = $true
        }
        else {
            if ($inBar) {
                Write-Host ""
                $inBar = $false
            }
            Write-Host "  $lineStr" -ForegroundColor DarkGray
        }
    }

    if ($inBar) {
        Write-Host ""
    }

    return [PSCustomObject]@{
        Output   = $captured.ToArray()
        ExitCode = $LASTEXITCODE
    }
}

function Resolve-MediaTool {
    param(
        [string]$ToolPath,
        [string]$FallbackDir = ""
    )
    if (-not [string]::IsNullOrWhiteSpace($ToolPath)) {
        if (Test-Path -LiteralPath $ToolPath -PathType Leaf) {
            return $ToolPath
        }
        $cmd = Get-Command -Name $ToolPath -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    if (-not [string]::IsNullOrWhiteSpace($FallbackDir)) {
        $leaf = [System.IO.Path]::GetFileName($ToolPath)
        if (-not [string]::IsNullOrWhiteSpace($leaf)) {
            if ($leaf -notmatch '\.exe$') { $leaf = "$leaf.exe" }
            $sibling = Join-Path $FallbackDir $leaf
            if (Test-Path -LiteralPath $sibling -PathType Leaf) {
                return $sibling
            }
        }
    }
    return $null
}

function Invoke-FFmpegMergeWithProgress {
    param(
        [Parameter(Mandatory = $true)][string[]]$InputPaths,
        [Parameter(Mandatory = $true)][string]$OutputPath,
        [Parameter(Mandatory = $true)][string]$FfmpegExe,
        [string]$FfprobeExe = ""
    )

    $totalSec = 0.0
    if (-not [string]::IsNullOrWhiteSpace($FfprobeExe)) {
        foreach ($inp in $InputPaths) {
            $durRaw = & $FfprobeExe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 -- $inp 2>$null
            $parsed = 0.0
            if ([double]::TryParse("$durRaw".Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
                if ($parsed -gt $totalSec) { $totalSec = $parsed }
            }
        }
    }

    $progressFile = Join-Path $env:TEMP ("popcorn_merge_" + [Guid]::NewGuid().ToString("N") + ".txt")
    $errFile      = Join-Path $env:TEMP ("popcorn_merge_err_" + [Guid]::NewGuid().ToString("N") + ".txt")

    $argList = New-Object System.Collections.Generic.List[string]
    $argList.Add("-y")
    $argList.Add("-hide_banner")
    $argList.Add("-loglevel")
    $argList.Add("error")
    $argList.Add("-nostats")
    $argList.Add("-progress")
    $argList.Add($progressFile)
    foreach ($inp in $InputPaths) {
        $argList.Add("-i")
        $argList.Add($inp)
    }
    $argList.Add("-c")
    $argList.Add("copy")
    if ($OutputPath -match '\.mp4$') {
        $argList.Add("-movflags")
        $argList.Add("+faststart")
    }
    $argList.Add($OutputPath)

    $barWidth = 30
    $tick = 0
    $actionLabel = if ($InputPaths.Count -gt 1) { "Merging" } else { "Remuxing" }

    try {
        $quotedArgs = ($argList | ForEach-Object {
            if ($_ -match '\s') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
        }) -join ' '

        $proc = Start-Process -FilePath $FfmpegExe -ArgumentList $quotedArgs -NoNewWindow -PassThru -RedirectStandardError $errFile

        while (-not $proc.HasExited) {
            $curSec = 0.0
            $haveTime = $false
            if (Test-Path -LiteralPath $progressFile) {
                $lines = Get-Content -LiteralPath $progressFile -Tail 20 -ErrorAction SilentlyContinue
                $timeLine = $lines | Where-Object { $_ -match "^out_time_us=(\d+)$" } | Select-Object -Last 1
                if ($timeLine -match "^out_time_us=(\d+)$") {
                    $curSec = [double]$Matches[1] / 1000000.0
                    $haveTime = $true
                }
            }

            if ($totalSec -gt 0 -and $haveTime) {
                $pct = [Math]::Min(100.0, [Math]::Max(0.0, ($curSec / $totalSec) * 100.0))
                $filled = [Math]::Min($barWidth, [Math]::Max(0, [Math]::Floor(($pct / 100.0) * $barWidth)))
                $empty = $barWidth - $filled
                $bar = ('#' * $filled) + ('-' * $empty)
                Write-Host -NoNewline ("`r  [{0}] {1,5:N1}%  {2} {3:N1}s / {4:N1}s   " -f $bar, $pct, $actionLabel, $curSec, $totalSec) -ForegroundColor Cyan
            }
            else {
                $pos = $tick % ($barWidth - 4)
                $bar = ('-' * $pos) + '####' + ('-' * ($barWidth - $pos - 4))
                $suffix = if ($haveTime) { "{0:N1}s" -f $curSec } else { "working..." }
                Write-Host -NoNewline ("`r  [{0}]         {1} {2}   " -f $bar, $actionLabel, $suffix) -ForegroundColor Cyan
                $tick++
            }
            Start-Sleep -Milliseconds 120
        }

        $proc.WaitForExit()

        if ($proc.ExitCode -ne 0) {
            Write-Host ""
            $errText = if (Test-Path -LiteralPath $errFile) { (Get-Content -LiteralPath $errFile -Raw).Trim() } else { "Unknown error" }
            throw "FFmpeg $actionLabel failed (exit code $($proc.ExitCode)): $errText"
        }

        $doneBar = '#' * $barWidth
        if ($totalSec -gt 0) {
            Write-Host ("`r  [{0}] 100.0%  {1} complete ({2:N1}s)   " -f $doneBar, $actionLabel, $totalSec) -ForegroundColor Cyan
        }
        else {
            Write-Host ("`r  [{0}] 100.0%  {1} complete             " -f $doneBar, $actionLabel) -ForegroundColor Cyan
        }
    }
    finally {
        if (Test-Path -LiteralPath $progressFile) { Remove-Item -LiteralPath $progressFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $errFile)      { Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-TrailerDownload {
    param(
        [PSCustomObject]$Target,
        [PSCustomObject]$Runner
    )

    if (-not (Test-Path -LiteralPath $Target.Folder -PathType Container)) {
        Write-Log "Folder not accessible on disk: $($Target.Folder)" "WARN"
        return "SKIPPED"
    }

    if (-not $UseForce -and (Test-TrailerExists -Folder $Target.Folder)) {
        Write-Log "Trailer already exists in '$($Target.Folder)' - skipping." "INFO"
        return "EXISTS"
    }

    $searchQuery = if (-not [string]::IsNullOrWhiteSpace($Target.Year)) {
        "ytsearch1:$($Target.Title) $($Target.Year) official trailer"
    }
    else {
        "ytsearch1:$($Target.Title) official trailer"
    }

    if ($UseDryRun) {
        Write-Log "[DRY RUN] Would download '$searchQuery' -> '$($Target.TrailerPath)'" "OK"
        return "DRYRUN"
    }

    $ffmpegDir  = if (-not [string]::IsNullOrWhiteSpace($FfmpegPath) -and (Test-Path -LiteralPath $FfmpegPath -PathType Leaf)) { Split-Path -Path $FfmpegPath -Parent } else { "" }
    $ffmpegExe  = Resolve-MediaTool -ToolPath $FfmpegPath -FallbackDir $ffmpegDir
    $ffprobeDir = if ($ffmpegExe) { Split-Path -Path $ffmpegExe -Parent } else { $ffmpegDir }
    $ffprobeExe = Resolve-MediaTool -ToolPath $FfprobePath -FallbackDir $ffprobeDir

    $useCustomMerge = ($null -ne $ffmpegExe)
    $tmpDir = $null
    if ($useCustomMerge) {
        $tmpDir = Join-Path $env:TEMP ("popcorn_dl_" + [Guid]::NewGuid().ToString("N"))
        New-Item -Path $tmpDir -ItemType Directory -Force | Out-Null
        $outputTemplate = Join-Path $tmpDir "stream.%(format_id)s.%(ext)s"
        $formatSpec = "bv*[height<=$MaxHeight][ext=mp4]/bv*[height<=$MaxHeight],ba[ext=m4a]/ba"
    }
    else {
        Write-Log "ffmpeg not found for custom merge progress bar; falling back to yt-dlp default merge." "WARN"
        $outputTemplate = Join-Path $Target.Folder ([System.IO.Path]::GetFileNameWithoutExtension($Target.TrailerFile) + ".%(ext)s")
        $formatSpec = "bv*[height<=$MaxHeight][ext=mp4]+ba[ext=m4a]/bv*[height<=$MaxHeight]+ba/b[height<=$MaxHeight]/bv*+ba/b"
    }

    $argsList = New-Object System.Collections.Generic.List[string]
    foreach ($a in $Runner.PrefixArgs) { $argsList.Add($a) }

    $argsList.Add("--no-playlist")
    $argsList.Add("--newline")
    if ($UseRemoteEjs) {
        $argsList.Add("--remote-components")
        $argsList.Add("ejs:github")
    }
    $argsList.Add("--format")
    $argsList.Add($formatSpec)
    if (-not $useCustomMerge) {
        $argsList.Add("--merge-output-format")
        $argsList.Add($TrailerFormat)
    }
    $argsList.Add("--output")
    $argsList.Add($outputTemplate)

    if (-not [string]::IsNullOrWhiteSpace($ffmpegDir)) {
        $argsList.Add("--ffmpeg-location")
        $argsList.Add($ffmpegDir)
    }

    if (-not [string]::IsNullOrWhiteSpace($CookiesFromBrowser)) {
        $argsList.Add("--cookies-from-browser")
        $argsList.Add($CookiesFromBrowser)
    }
    elseif (-not [string]::IsNullOrWhiteSpace($CookiesPath)) {
        if (Test-Path -LiteralPath $CookiesPath -PathType Leaf) {
            $argsList.Add("--cookies")
            $argsList.Add($CookiesPath)
        }
        else {
            Write-Log "Cookies file not found at '$CookiesPath' - continuing without cookies." "WARN"
        }
    }

    $argsList.Add($searchQuery)

    Write-Log "Downloading trailer for '$($Target.Title)' ($($Target.Year)) | Query: $searchQuery" "INFO"

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $output = @()
    $exitCode = 1
    try {
        $res = Invoke-YtDlpWithProgress -ExePath $Runner.Exe -Arguments $argsList.ToArray()
        $output = $res.Output
        $exitCode = $res.ExitCode

        if ($exitCode -ne 0) {
            $errText = ($output | Out-String).Trim()
            if ($errText -match "ModuleNotFoundError: No module named 'yt_dlp'") {
                Write-Log "yt-dlp Python module error detected. Retrying once via '$PythonPath -m yt_dlp'..." "WARN"
                if (Get-Command -Name $PythonPath -ErrorAction SilentlyContinue) {
                    $retryArgs = @("-m", "yt_dlp") + ($argsList | Select-Object -Skip $Runner.PrefixArgs.Count)
                    $res = Invoke-YtDlpWithProgress -ExePath $PythonPath -Arguments $retryArgs
                    $output = $res.Output
                    $exitCode = $res.ExitCode
                }
            }
            elseif ($errText -match "Requested format is not available") {
                Write-Log "Requested format unavailable. Retrying once with yt-dlp default format..." "WARN"
                $fallbackArgs = New-Object System.Collections.Generic.List[string]
                for ($k = 0; $k -lt $argsList.Count; $k++) {
                    if ($argsList[$k] -eq "--format") { $k++; continue }
                    $fallbackArgs.Add($argsList[$k])
                }
                if ($useCustomMerge) {
                    Get-ChildItem -LiteralPath $tmpDir -Force -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
                    $fallbackArgs.Add("--merge-output-format")
                    $fallbackArgs.Add($TrailerFormat)
                }
                $res = Invoke-YtDlpWithProgress -ExePath $Runner.Exe -Arguments $fallbackArgs.ToArray()
                $output = $res.Output
                $exitCode = $res.ExitCode
            }
        }

        if ($exitCode -eq 0 -and $useCustomMerge) {
            $mediaFiles = @(
                Get-ChildItem -LiteralPath $tmpDir -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Extension -notin @(".part", ".ytdl", ".temp", ".tmp") }
            )
            if ($mediaFiles.Count -eq 0) {
                throw "yt-dlp exited cleanly but no downloaded stream files were found in '$tmpDir'."
            }
            elseif ($mediaFiles.Count -eq 1 -and $mediaFiles[0].Extension -ieq ".$TrailerFormat") {
                Move-Item -LiteralPath $mediaFiles[0].FullName -Destination $Target.TrailerPath -Force
            }
            else {
                $inputPaths = @($mediaFiles | ForEach-Object { $_.FullName })
                Invoke-FFmpegMergeWithProgress -InputPaths $inputPaths -OutputPath $Target.TrailerPath -FfmpegExe $ffmpegExe -FfprobeExe $ffprobeExe
            }
        }
    }
    catch {
        Write-Log "Error processing trailer for '$($Target.Title)': $($_.Exception.Message)" "ERROR"
        $exitCode = 1
    }
    finally {
        $ErrorActionPreference = $prevEap
        if ($tmpDir -and (Test-Path -LiteralPath $tmpDir)) {
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    if ($exitCode -eq 0 -and (Test-TrailerExists -Folder $Target.Folder)) {
        Write-Log "Saved trailer: $($Target.TrailerPath)" "OK"
        return "DOWNLOADED"
    }
    else {
        $shortErr = if ($output) { ($output | Select-Object -Last 3) -join " | " } else { "Exit code $exitCode" }
        Write-Log "Failed to download trailer for '$($Target.Title)': $shortErr" "ERROR"
        return "FAILED"
    }
}

function Get-JellyfinMovies {
    param(
        [string]$ServerUrl,
        [hashtable]$AuthHeaders,
        [string]$ParentId = $null,
        [string]$Label    = "All"
    )
    $collected = New-Object System.Collections.Generic.List[object]
    $startIndex = 0
    $totalRecords = [int]::MaxValue

    while ($startIndex -lt $totalRecords) {
        $query = "IncludeItemTypes=Movie&ExcludeItemTypes=BoxSet,Folder,CollectionFolder,Series,Season,Episode&Recursive=true&Fields=Path,ProductionYear&StartIndex=$startIndex&Limit=$PageSize"
        if (-not [string]::IsNullOrWhiteSpace($ParentId)) {
            $query = "ParentId=$ParentId&$query"
        }

        $response = Invoke-RestMethod -Uri "$ServerUrl/Items?$query" -Headers $AuthHeaders -Method Get
        $totalRecords = [int]$response.TotalRecordCount

        if ($null -eq $response.Items -or $response.Items.Count -eq 0) { break }

        foreach ($item in $response.Items) {
            $collected.Add($item)
        }

        $startIndex += $response.Items.Count
        $pct = [Math]::Min(100, [int](($startIndex / [Math]::Max(1, $totalRecords)) * 100))
        $barWidth = 30
        $filled = [Math]::Floor(($pct / 100) * $barWidth)
        $empty = $barWidth - $filled
        $bar = ('#' * $filled) + ('-' * $empty)
        Write-Host -NoNewline ("`r[{0}] {1,3}% ({2}/{3}) | Fetching '{4}'...   " -f $bar, $pct, $startIndex, $totalRecords, $Label) -ForegroundColor Cyan
    }

    if ($collected.Count -gt 0) {
        Write-Host ""
        Write-Log "Fetched $($collected.Count) item(s) from '$Label'." "OK"
    }
    return $collected
}

if ($env:radarr_eventtype -ieq "Test") {
    Write-Log "Mode: RADARR (Test) - connection test succeeded." "OK"
    exit 0
}

if (-not $IsRadarrHook) {
    cls
}
Write-Host ""
Write-Host "POPCORN  //  Version 2.261222" 
Write-Host "==========================================================" -ForegroundColor DarkGray

$Runner = Resolve-YtDlpRunner

if (-not [string]::IsNullOrWhiteSpace($env:radarr_movie_path)) {
    $eventType = if ($env:radarr_eventtype) { [string]$env:radarr_eventtype } else { "Import" }
    Write-Log "Mode: RADARR ($eventType)" "INFO"

    $moviePath  = Convert-JellyfinPath -Path ([string]$env:radarr_movie_path)
    $movieTitle = if ($env:radarr_movie_title) { [string]$env:radarr_movie_title } else { "" }
    $movieYear  = if ($env:radarr_movie_year)  { [string]$env:radarr_movie_year }  else { "" }

    $target = Get-TrailerTargetInfo -MovieFilePath $moviePath -Title $movieTitle -Year $movieYear
    $status = Invoke-TrailerDownload -Target $target -Runner $Runner

    if ($status -eq "FAILED") {
        exit 1
    }
    exit 0
}

Write-Log "Mode: JELLYFIN LIBRARY SCAN" "INFO"

$JellyfinUrl = $JellyfinUrl.TrimEnd('/')
if ([string]::IsNullOrWhiteSpace($ApiKey)) { $ApiKey = $env:JELLYFIN_API_KEY }
if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    $ApiKey = Read-Host "Enter your Jellyfin API key (Dashboard -> API Keys)"
}
$ApiKey = $ApiKey.Trim()
if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    Write-Error "A Jellyfin API key is required for library scan mode."
    exit 1
}

$Headers = @{
    "Authorization" = "MediaBrowser Token=`"$ApiKey`""
    "Accept"        = "application/json"
}

Write-Log "Connecting to Jellyfin at $JellyfinUrl..." "INFO"
try {
    $sysInfo = Invoke-RestMethod -Uri "$JellyfinUrl/System/Info" -Headers $Headers -Method Get
    Write-Log "Connected to $($sysInfo.ServerName) (Jellyfin $($sysInfo.Version)) at $JellyfinUrl" "OK"
}
catch {
    Write-Error "Failed to connect to Jellyfin at $JellyfinUrl. Check the URL and API key. Details: $($_.Exception.Message)"
    exit 1
}

Write-Log "Querying Jellyfin libraries..." "INFO"
$vfRaw = Invoke-RestMethod -Uri "$JellyfinUrl/Library/VirtualFolders" -Headers $Headers -Method Get
$AllLibraries = New-Object System.Collections.Generic.List[object]
foreach ($vfItem in @($vfRaw)) {
    if ($vfItem -is [System.Array]) {
        foreach ($sub in $vfItem) {
            if ($null -ne $sub) { $AllLibraries.Add($sub) }
        }
    }
    elseif ($null -ne $vfItem) {
        $AllLibraries.Add($vfItem)
    }
}
$CleanLibraryNames = @($LibraryNames | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$TargetsToFetch = New-Object System.Collections.Generic.List[object]

if ($CleanLibraryNames.Count -gt 0) {
    foreach ($libName in $CleanLibraryNames) {
        $matchedLib = $AllLibraries | Where-Object { ([string]$_.Name).Trim() -ieq $libName.Trim() } | Select-Object -First 1
        if ($null -eq $matchedLib) {
            $available = ($AllLibraries | ForEach-Object { $_.Name }) -join ", "
            Write-Error "Library '$libName' not found. Available libraries: $available"
            exit 1
        }
        $TargetsToFetch.Add($matchedLib)
    }
}
else {
    $movieLibs = @($AllLibraries | Where-Object { $_.PSObject.Properties['CollectionType'] -and $_.CollectionType -ieq "movies" })
    if ($movieLibs.Count -eq 0) {
        Write-Log "No libraries explicitly marked 'movies'; scanning all Jellyfin libraries." "WARN"
        $movieLibs = $AllLibraries
    }
    foreach ($lib in $movieLibs) { $TargetsToFetch.Add($lib) }
}

$DiscoveredDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($lib in $TargetsToFetch) {
    $locs = @()
    if ($lib.PSObject.Properties['Locations'] -and $null -ne $lib.Locations) {
        $locs = @($lib.Locations)
    }
    elseif ($lib.PSObject.Properties['LibraryOptions'] -and $null -ne $lib.LibraryOptions -and $lib.LibraryOptions.PSObject.Properties['PathInfos'] -and $null -ne $lib.LibraryOptions.PathInfos) {
        $locs = @($lib.LibraryOptions.PathInfos | ForEach-Object { $_.Path })
    }
    foreach ($loc in $locs) {
        if (-not [string]::IsNullOrWhiteSpace($loc)) { [void]$DiscoveredDirs.Add((Convert-JellyfinPath -Path ([string]$loc))) }
    }
}

Write-Log "Libraries   : $(($TargetsToFetch | ForEach-Object { $_.Name }) -join ', ')" "INFO"
Write-Log "Directories : $(($DiscoveredDirs | Sort-Object) -join '; ')" "INFO"
$cookieMode = if (-not [string]::IsNullOrWhiteSpace($CookiesFromBrowser)) { "Browser ($CookiesFromBrowser)" } elseif (-not [string]::IsNullOrWhiteSpace($CookiesPath)) { "File ($CookiesPath)" } else { "None" }
Write-Log "Cookies     : $cookieMode" "INFO"
Write-Log "Cooldown    : ${CooldownSeconds}s between downloads | DryRun: $UseDryRun | Force: $UseForce" "INFO"

$SeenIds = New-Object 'System.Collections.Generic.HashSet[string]'
$MissingTargets = New-Object System.Collections.Generic.List[object]
$SkippedCount = 0

foreach ($targetLib in $TargetsToFetch) {
    $parentId = $null
    if ($targetLib.PSObject.Properties['ItemId'] -and -not [string]::IsNullOrWhiteSpace([string]$targetLib.ItemId)) {
        $parentId = [string]$targetLib.ItemId
    }
    elseif ($targetLib.PSObject.Properties['Id'] -and -not [string]::IsNullOrWhiteSpace([string]$targetLib.Id)) {
        $parentId = [string]$targetLib.Id
    }
    if ([string]::IsNullOrWhiteSpace($parentId)) {
        Write-Log "Library '$($targetLib.Name)' has no ParentId - relying on directory path filter." "WARN"
    }
    Write-Log "Fetching movies from library '$($targetLib.Name)'..." "INFO"
    $movies = @(Get-JellyfinMovies -ServerUrl $JellyfinUrl -AuthHeaders $Headers -ParentId $parentId -Label ([string]$targetLib.Name))

    $totalInLib = $movies.Count
    $checkedInLib = 0
    Write-Log "Checking $totalInLib folder(s) in '$($targetLib.Name)' for existing trailers..." "INFO"

    foreach ($movie in $movies) {
        $checkedInLib++
        if (-not $SeenIds.Add([string]$movie.Id)) { continue }

        if ($movie.PSObject.Properties['Type'] -and [string]$movie.Type -ine "Movie") { continue }

        $itemPath = if ($movie.PSObject.Properties['Path']) { Convert-JellyfinPath -Path ([string]$movie.Path) } else { "" }
        if ([string]::IsNullOrWhiteSpace($itemPath)) { continue }
        if ($itemPath -match '-trailer(\s*\(\d{4}\))?\.[^.\\/]+$') { continue }
        if (-not (Test-InDiscoveredDirs -ItemPath $itemPath -AllowedDirs $DiscoveredDirs)) { continue }

        $year = if ($movie.PSObject.Properties['ProductionYear'] -and $null -ne $movie.ProductionYear) {
            [string]$movie.ProductionYear
        } else { "" }

        $targetInfo = Get-TrailerTargetInfo -MovieFilePath $itemPath -Title ([string]$movie.Name) -Year $year
        if (-not $UseForce -and (Test-TrailerExists -Folder $targetInfo.Folder)) {
            $SkippedCount++
        }
        else {
            $MissingTargets.Add($targetInfo)
        }

        if ($totalInLib -gt 0) {
            $pct = [Math]::Floor(($checkedInLib / $totalInLib) * 100)
            $barWidth = 30
            $filled = [Math]::Floor(($pct / 100) * $barWidth)
            $empty = $barWidth - $filled
            $bar = ('#' * $filled) + ('-' * $empty)
            Write-Host -NoNewline ("`r[{0}] {1,3}% ({2}/{3}) | Have: {4} | Missing: {5}   " -f $bar, $pct, $checkedInLib, $totalInLib, $SkippedCount, $MissingTargets.Count) -ForegroundColor Cyan
        }
    }
    if ($totalInLib -gt 0) {
        Write-Host ""
        Write-Log "Finished checking '$($targetLib.Name)': $SkippedCount have trailers, $($MissingTargets.Count) missing." "OK"
    }
}

Write-Log "Found $($MissingTargets.Count) movie(s) missing trailers ($SkippedCount already have trailers)." "INFO"

$DownloadedCount = 0
$FailedCount = 0

for ($i = 0; $i -lt $MissingTargets.Count; $i++) {
    $targetInfo = $MissingTargets[$i]
    $result = Invoke-TrailerDownload -Target $targetInfo -Runner $Runner

    if ($result -eq "DOWNLOADED") { $DownloadedCount++ }
    elseif ($result -eq "FAILED") { $FailedCount++ }

    $isLast = ($i -ge ($MissingTargets.Count - 1))
    if (-not $UseDryRun -and -not $isLast -and $CooldownSeconds -gt 0 -and ($result -eq "DOWNLOADED" -or $result -eq "FAILED")) {
        for ($sec = $CooldownSeconds; $sec -gt 0; $sec--) {
            $elapsed = $CooldownSeconds - $sec
            $pct = [Math]::Floor(($elapsed / $CooldownSeconds) * 100)
            $barWidth = 30
            $filled = [Math]::Floor(($pct / 100) * $barWidth)
            $empty = $barWidth - $filled
            $bar = ('#' * $filled) + ('-' * $empty)
            Write-Host -NoNewline ("`r[{0}] Cooldown: {1,3}s remaining...   " -f $bar, $sec) -ForegroundColor DarkCyan
            Start-Sleep -Seconds 1
        }
        Write-Host ("`r[" + ('#' * 30) + "] Cooldown complete.              ") -ForegroundColor DarkCyan
    }
}

Write-Host ""
Write-Host "==========================================================" -ForegroundColor DarkCyan
Write-Host "Downloaded : $DownloadedCount" -ForegroundColor Green
Write-Host "Skipped    : $SkippedCount" -ForegroundColor Gray
Write-Host "Failed     : $FailedCount" -ForegroundColor $(if ($FailedCount -gt 0) { "Red" } else { "Gray" })
Write-Host "==========================================================" -ForegroundColor DarkCyan

if ($RefreshAfterDownload -and -not $UseDryRun -and $DownloadedCount -gt 0) {
    try {
        Invoke-RestMethod -Uri "$JellyfinUrl/Library/Refresh" -Headers $Headers -Method Post | Out-Null
        Write-Log "Triggered Jellyfin library refresh." "OK"
    }
    catch {
        Write-Log "Trailers downloaded, but could not trigger Jellyfin library refresh: $($_.Exception.Message)" "WARN"
    }
}
