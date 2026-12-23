[CmdletBinding()]
param(
    [ValidateSet("Auto", "Direct", "Winget")]
    [string]$InstallMethod,

    [ValidateSet("stable", "nightly")]
    [string]$YtDlpChannel,

    [string]$ToolsDir,

    [switch]$SkipDeno,
    [switch]$SkipPathUpdate,
    [switch]$Force
)

$Config = @{
    InstallMethod   = "Auto"          
    YtDlpChannel    = "stable"        
    ToolsDir        = ""             
    InstallDeno     = $true           
    UpdateUserPath  = $true          
    WingetYtDlp     = "yt-dlp.yt-dlp"
    WingetYtDlpNgt  = "yt-dlp.yt-dlp.nightly"
    WingetFFmpeg    = "Gyan.FFmpeg"
    WingetDeno      = "DenoLand.Deno"
    YtDlpReleaseUrl = "https://github.com/yt-dlp/yt-dlp/releases/latest/download"
    YtDlpNightlyUrl = "https://github.com/yt-dlp/yt-dlp-nightly-builds/releases/latest/download"
    FFmpegZipUrl    = "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip"
    FFmpegShaUrl    = "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip.sha256"
    DenoReleaseUrl  = "https://github.com/denoland/deno/releases/latest/download"
}

$ErrorActionPreference = "Stop"

if (-not $PSBoundParameters.ContainsKey("InstallMethod")) { $InstallMethod = $Config.InstallMethod }
if (-not $PSBoundParameters.ContainsKey("YtDlpChannel"))  { $YtDlpChannel  = $Config.YtDlpChannel }
if (-not $PSBoundParameters.ContainsKey("ToolsDir")) {
    if ([string]::IsNullOrWhiteSpace($Config.ToolsDir)) {
        $scriptRoot = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
        $ToolsDir = Join-Path $scriptRoot "bin"
    }
    else {
        $ToolsDir = $Config.ToolsDir
    }
}
$DoDeno       = $Config.InstallDeno -and (-not $SkipDeno)
$DoPathUpdate = $Config.UpdateUserPath -and (-not $SkipPathUpdate)

try {
    $tlsProtocols = [Net.SecurityProtocolType]::Tls12
    if ([Enum]::GetNames([Net.SecurityProtocolType]) -contains "Tls13") {
        $tlsProtocols = $tlsProtocols -bor [Net.SecurityProtocolType]::Tls13
    }
    [Net.ServicePointManager]::SecurityProtocol = $tlsProtocols
}
catch {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}
$ProgressPreference = "SilentlyContinue"

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "[*] $Message" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Message)
    Write-Host "    [OK] $Message" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Message)
    Write-Host "    [WARN] $Message" -ForegroundColor Yellow
}

function Write-Fail {
    param([string]$Message)
    Write-Host "    [ERR] $Message" -ForegroundColor Red
}

function Get-CpuArch {
    $arch = $env:PROCESSOR_ARCHITECTURE
    if ($env:PROCESSOR_ARCHITEW6432) { $arch = $env:PROCESSOR_ARCHITEW6432 }
    if ($arch -match "ARM64") { return "ARM64" }
    if ([Environment]::Is64BitOperatingSystem) { return "x64" }
    return "x86"
}

function Test-WingetAvailable {
    $cmd = Get-Command "winget.exe" -ErrorAction SilentlyContinue
    if (-not $cmd) { return $false }
    try {
        $ver = & winget.exe --version 2>$null
        return ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace("$ver"))
    }
    catch {
        return $false
    }
}

function Refresh-SessionPath {
    $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $userPath    = [Environment]::GetEnvironmentVariable("Path", "User")
    $combined    = @($machinePath, $userPath) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $env:Path    = $combined -join ";"
}

function Add-ToUserPath {
    param([string]$Directory)
    $normalizedTarget = $Directory.TrimEnd("\")
    $currentUserPath  = [Environment]::GetEnvironmentVariable("Path", "User")
    $entries = @()
    if (-not [string]::IsNullOrWhiteSpace($currentUserPath)) {
        $entries = $currentUserPath.Split(";") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    }

    $alreadyPresent = $false
    foreach ($entry in $entries) {
        if ($entry.TrimEnd("\") -ieq $normalizedTarget) {
            $alreadyPresent = $true
            break
        }
    }

    if (-not $alreadyPresent) {
        $newPath = ($entries + $normalizedTarget) -join ";"
        [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
        Write-Ok "Added '$normalizedTarget' to User PATH."
    }
    else {
        Write-Ok "'$normalizedTarget' is already in User PATH."
    }

    Refresh-SessionPath
}

function Test-Sha256File {
    param(
        [string]$FilePath,
        [string]$ChecksumUrl,
        [string]$AssetName
    )
    try {
        $raw = (Invoke-WebRequest -Uri $ChecksumUrl -UseBasicParsing -TimeoutSec 30).Content
        if ($raw -is [byte[]]) {
            $raw = [System.Text.Encoding]::UTF8.GetString($raw)
        }
        $expected = $null
        $lines = $raw -split "`r?`n"
        foreach ($line in $lines) {
            $trimmed = $line.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
            if ($AssetName -and ($trimmed -match "^([0-9a-fA-F]{64})\s+\*?$([regex]::Escape($AssetName))$")) {
                $expected = $Matches[1].ToUpperInvariant()
                break
            }
            elseif (-not $AssetName -and ($trimmed -match "^([0-9a-fA-F]{64})")) {
                $expected = $Matches[1].ToUpperInvariant()
                break
            }
        }

        if (-not $expected) {
            Write-Warn "Could not parse expected SHA-256 hash; skipping hash check."
            return $true
        }

        $actual = (Get-FileHash -Path $FilePath -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($actual -eq $expected) {
            Write-Ok "SHA-256 verified."
            return $true
        }
        else {
            Write-Fail "SHA-256 mismatch! Expected $expected, got $actual."
            return $false
        }
    }
    catch {
        Write-Warn "Checksum download failed ($($_.Exception.Message)); skipping hash check."
        return $true
    }
}

function Invoke-WingetInstallOrUpgrade {
    param(
        [string]$DisplayName,
        [string]$PackageId
    )
    Write-Step "Checking $DisplayName via winget ($PackageId)..."
    $listOut = & winget.exe list --id $PackageId --exact --accept-source-agreements 2>&1 | Out-String
    $isInstalled = ($LASTEXITCODE -eq 0 -and $listOut -match [regex]::Escape($PackageId))

    if ($isInstalled) {
        Write-Host "    Installed. Checking for updates..." -ForegroundColor Gray
        & winget.exe upgrade --id $PackageId --exact --source winget --accept-package-agreements --accept-source-agreements --silent | Out-Host
        if ($LASTEXITCODE -eq 0) {
            Write-Ok "$DisplayName upgraded."
        }
        elseif ($LASTEXITCODE -eq -1978335189) {
            Write-Ok "$DisplayName is already up to date."
        }
        else {
            Write-Warn "$DisplayName winget upgrade exited with code $LASTEXITCODE."
        }
    }
    else {
        Write-Host "    Not found. Installing..." -ForegroundColor Gray
        & winget.exe install --id $PackageId --exact --source winget --accept-package-agreements --accept-source-agreements --silent | Out-Host
        if ($LASTEXITCODE -eq 0) {
            Write-Ok "$DisplayName installed."
        }
        else {
            Write-Warn "$DisplayName winget install exited with code $LASTEXITCODE."
        }
    }
}

function Install-YtDlpDirect {
    param(
        [string]$DestDir,
        [string]$Channel,
        [string]$Arch,
        [bool]$ForceDownload
    )
    Write-Step "Setting up yt-dlp ($Channel) in '$DestDir'..."
    $exePath = Join-Path $DestDir "yt-dlp.exe"

    if ((Test-Path $exePath) -and (-not $ForceDownload)) {
        Write-Host "    Existing yt-dlp.exe found. Running self-update..." -ForegroundColor Gray
        & $exePath --update-to $Channel | Out-Host
        if ($LASTEXITCODE -eq 0) {
            Write-Ok "yt-dlp self-update complete."
            return
        }
        Write-Warn "Self-update returned exit code $LASTEXITCODE; falling back to fresh download."
    }

    $asset = switch ($Arch) {
        "ARM64" { "yt-dlp_arm64.exe" }
        "x86"   { "yt-dlp_x86.exe" }
        default { "yt-dlp.exe" }
    }
    $baseUrl = if ($Channel -eq "nightly") { $Config.YtDlpNightlyUrl } else { $Config.YtDlpReleaseUrl }
    $dlUrl   = "$baseUrl/$asset"
    $sumUrl  = "$baseUrl/SHA2-256SUMS"
    $tmpFile = Join-Path $env:TEMP ("popcorn_" + [Guid]::NewGuid().ToString("N") + ".exe")

    try {
        Write-Host "    Downloading $dlUrl ..." -ForegroundColor Gray
        Invoke-WebRequest -Uri $dlUrl -OutFile $tmpFile -UseBasicParsing -TimeoutSec 180
        if (-not (Test-Sha256File -FilePath $tmpFile -ChecksumUrl $sumUrl -AssetName $asset)) {
            throw "yt-dlp checksum verification failed."
        }
        Move-Item -Path $tmpFile -Destination $exePath -Force
        Write-Ok "Installed $exePath"
    }
    finally {
        if (Test-Path $tmpFile) { Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue }
    }
}

function Get-RemoteTextVersion {
    param([string]$Url)
    try {
        $text = (Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 30).Content
        if ($text -is [byte[]]) { $text = [System.Text.Encoding]::UTF8.GetString($text) }
        return $text.Trim()
    }
    catch {
        return $null
    }
}

function Install-FFmpegDirect {
    param(
        [string]$DestDir,
        [string]$Arch,
        [bool]$ForceDownload
    )
    Write-Step "Setting up FFmpeg (essentials) in '$DestDir'..."
    if ($Arch -eq "x86") {
        Write-Warn "Gyan.dev FFmpeg builds are 64-bit only; skipping direct download on 32-bit OS."
        return
    }

    $ffmpegExe  = Join-Path $DestDir "ffmpeg.exe"
    $ffprobeExe = Join-Path $DestDir "ffprobe.exe"
    $latestVer  = Get-RemoteTextVersion -Url "https://www.gyan.dev/ffmpeg/builds/release-version"

    if ((Test-Path $ffmpegExe) -and (Test-Path $ffprobeExe) -and (-not $ForceDownload)) {
        $localLine = (& $ffmpegExe -version 2>$null | Select-Object -First 1)
        if ($latestVer -and $localLine -and ($localLine -match [regex]::Escape($latestVer))) {
            Write-Ok "FFmpeg is already up to date ($latestVer)."
            return
        }
        elseif (-not $latestVer) {
            Write-Ok "FFmpeg already installed (could not check remote version)."
            return
        }
        Write-Host "    Newer FFmpeg release detected ($latestVer). Updating..." -ForegroundColor Gray
    }

    $tmpZip = Join-Path $env:TEMP ("popcorn_ffmpeg_" + [Guid]::NewGuid().ToString("N") + ".zip")
    $tmpExt = Join-Path $env:TEMP ("popcorn_ffmpeg_" + [Guid]::NewGuid().ToString("N"))

    try {
        Write-Host "    Downloading $($Config.FFmpegZipUrl) ..." -ForegroundColor Gray
        Invoke-WebRequest -Uri $Config.FFmpegZipUrl -OutFile $tmpZip -UseBasicParsing -TimeoutSec 300
        if (-not (Test-Sha256File -FilePath $tmpZip -ChecksumUrl $Config.FFmpegShaUrl -AssetName "")) {
            throw "FFmpeg checksum verification failed."
        }

        Write-Host "    Extracting ffmpeg.exe and ffprobe.exe..." -ForegroundColor Gray
        Expand-Archive -Path $tmpZip -DestinationPath $tmpExt -Force

        $foundFfmpeg  = Get-ChildItem -Path $tmpExt -Recurse -Filter "ffmpeg.exe"  | Select-Object -First 1
        $foundFfprobe = Get-ChildItem -Path $tmpExt -Recurse -Filter "ffprobe.exe" | Select-Object -First 1

        if (-not $foundFfmpeg -or -not $foundFfprobe) {
            throw "Could not locate ffmpeg.exe or ffprobe.exe in extracted archive."
        }

        Copy-Item -Path $foundFfmpeg.FullName  -Destination $ffmpegExe  -Force
        Copy-Item -Path $foundFfprobe.FullName -Destination $ffprobeExe -Force
        Write-Ok "Installed ffmpeg.exe and ffprobe.exe to '$DestDir'."
    }
    finally {
        if (Test-Path $tmpZip) { Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue }
        if (Test-Path $tmpExt) { Remove-Item $tmpExt -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Install-DenoDirect {
    param(
        [string]$DestDir,
        [string]$Arch,
        [bool]$ForceDownload
    )
    Write-Step "Setting up Deno (yt-dlp JS runtime) in '$DestDir'..."
    if ($Arch -eq "x86") {
        Write-Warn "Deno Windows builds are 64-bit only; skipping on 32-bit OS."
        return
    }

    $denoExe = Join-Path $DestDir "deno.exe"
    if ((Test-Path $denoExe) -and (-not $ForceDownload)) {
        Write-Host "    Existing deno.exe found. Running self-upgrade..." -ForegroundColor Gray
        & $denoExe upgrade | Out-Host
        if ($LASTEXITCODE -eq 0) {
            Write-Ok "Deno is up to date."
            return
        }
        Write-Warn "deno upgrade exited with code $LASTEXITCODE; falling back to fresh download."
    }

    $asset  = if ($Arch -eq "ARM64") { "deno-aarch64-pc-windows-msvc.zip" } else { "deno-x86_64-pc-windows-msvc.zip" }
    $dlUrl  = "$($Config.DenoReleaseUrl)/$asset"
    $tmpZip = Join-Path $env:TEMP ("popcorn_deno_" + [Guid]::NewGuid().ToString("N") + ".zip")
    $tmpExt = Join-Path $env:TEMP ("popcorn_deno_" + [Guid]::NewGuid().ToString("N"))

    try {
        Write-Host "    Downloading $dlUrl ..." -ForegroundColor Gray
        Invoke-WebRequest -Uri $dlUrl -OutFile $tmpZip -UseBasicParsing -TimeoutSec 180
        Write-Host "    Extracting deno.exe..." -ForegroundColor Gray
        Expand-Archive -Path $tmpZip -DestinationPath $tmpExt -Force
        $foundDeno = Get-ChildItem -Path $tmpExt -Recurse -Filter "deno.exe" | Select-Object -First 1
        if (-not $foundDeno) {
            throw "Could not locate deno.exe in extracted archive."
        }
        Copy-Item -Path $foundDeno.FullName -Destination $denoExe -Force
        Write-Ok "Installed $denoExe"
    }
    finally {
        if (Test-Path $tmpZip) { Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue }
        if (Test-Path $tmpExt) { Remove-Item $tmpExt -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Show-ToolCheck {
    param(
        [string]$ExeName,
        [string[]]$VersionArgs
    )
    $allMatches = @(& where.exe $ExeName 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($allMatches.Count -eq 0) {
        Write-Warn "$ExeName not found on PATH."
        return
    }

    $primary = $allMatches[0]
    try {
        $verLine = (& $primary @VersionArgs 2>$null | Select-Object -First 1)
        if (-not $verLine) { $verLine = "(no version output)" }
    }
    catch {
        $verLine = "ERROR: $($_.Exception.Message)"
    }

    Write-Ok "$ExeName -> $primary"
    Write-Host "         $verLine" -ForegroundColor Gray

    if ($allMatches.Count -gt 1) {
        Write-Warn "Multiple copies of $ExeName found on PATH (first one wins):"
        foreach ($m in $allMatches) {
            Write-Host "           - $m" -ForegroundColor Yellow
        }
    }
    if ($ExeName -eq "yt-dlp.exe" -and $primary -match "\\Python\d+\\Scripts\\") {
        Write-Warn "Active yt-dlp.exe is inside a Python Scripts folder; if you see ModuleNotFoundError, remove it or reorder PATH."
    }
}


$arch = Get-CpuArch
$osCaption = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue).Caption
if (-not $osCaption) { $osCaption = [Environment]::OSVersion.VersionString }

cls
Write-Host "" 
Write-Host "Popcorn Prerequisite Installer/Updater" 
Write-Host "==========================================================" -ForegroundColor DarkGray
Write-Host "OS:          $osCaption ($arch)"
Write-Host "PowerShell:  $($PSVersionTable.PSVersion)"
Write-Host "Channel:     yt-dlp ($YtDlpChannel)"
Write-Host "Deno JS:     $(if ($DoDeno) { 'Enabled' } else { 'Skipped' })"

$wingetReady = Test-WingetAvailable
$resolvedMethod = $InstallMethod
if ($resolvedMethod -eq "Auto") {
    if (Test-Path (Join-Path $ToolsDir "yt-dlp.exe")) {
        $resolvedMethod = "Direct"
    }
    elseif ($wingetReady) {
        $resolvedMethod = "Winget"
    }
    else {
        $resolvedMethod = "Direct"
    }
}
Write-Host "Method:      $resolvedMethod$(if ($InstallMethod -eq 'Auto') { ' (auto-selected)' } else { '' })"

if ($resolvedMethod -eq "Winget") {
    if (-not $wingetReady) {
        Write-Fail "winget is not available on this system. Re-run with -InstallMethod Direct."
        exit 1
    }
    $ytPkg = if ($YtDlpChannel -eq "nightly") { $Config.WingetYtDlpNgt } else { $Config.WingetYtDlp }
    Invoke-WingetInstallOrUpgrade -DisplayName "yt-dlp" -PackageId $ytPkg
    Invoke-WingetInstallOrUpgrade -DisplayName "FFmpeg" -PackageId $Config.WingetFFmpeg
    if ($DoDeno) {
        Invoke-WingetInstallOrUpgrade -DisplayName "Deno" -PackageId $Config.WingetDeno
    }
    Refresh-SessionPath
}
else {
    if (-not (Test-Path $ToolsDir)) {
        New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
    }
    Install-YtDlpDirect  -DestDir $ToolsDir -Channel $YtDlpChannel -Arch $arch -ForceDownload ([bool]$Force)
    Install-FFmpegDirect -DestDir $ToolsDir -Arch $arch -ForceDownload ([bool]$Force)
    if ($DoDeno) {
        Install-DenoDirect -DestDir $ToolsDir -Arch $arch -ForceDownload ([bool]$Force)
    }
    if ($DoPathUpdate) {
        Add-ToUserPath -Directory $ToolsDir
    }
    else {
        $env:Path = "$ToolsDir;$env:Path"
    }
}

Write-Step "Verifying active binaries on PATH..."
Show-ToolCheck -ExeName "yt-dlp.exe"  -VersionArgs @("--version")
Show-ToolCheck -ExeName "ffmpeg.exe"  -VersionArgs @("-version")
Show-ToolCheck -ExeName "ffprobe.exe" -VersionArgs @("-version")
if ($DoDeno) {
    Show-ToolCheck -ExeName "deno.exe" -VersionArgs @("--version")
}

Write-Host ""
Write-Host "Done. If you just updated PATH, open a new PowerShell window before running Invoke-PopcornTrailer.ps1." -ForegroundColor Cyan
