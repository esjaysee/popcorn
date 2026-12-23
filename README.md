# 🍿 Popcorn 2 

**Dual-mode movie trailer grabber for Jellyfin 12+ and Radarr written in `Powershell` and powered by `yt-dlp`, `FFmpeg`, and `Deno`**

[Overview](#overview) | [Architecture](#architecture) | [Quick Start](#quick-start) | [Configuration](#configuration) | [Usage](#usage) | [Radarr Integration](#radarr-integration) | [Troubleshooting](#troubleshooting)

---

## Overview

Popcorn automates local movie trailer acquisition for self-hosted media servers without external API quotas or third-party metadata plugins, the only API key required is for Jellyfin. A single script (`popcorn.ps1`) handles both real-time **Radarr** post-import hooks and manual or scheduled **Jellyfin 12+** library scans, backed by a declarative PowerShell data config (`config.psd1`) and a self-contained prerequisite installer (`inc.ps1`).

| Capability | Description |
| :--- | :--- |
| **Dual-Mode Engine** | Automatically switches between **Radarr Hook Mode** (`On Import`, `On Upgrade`, `Test`) and **Jellyfin Scan Mode** with zero manual flags. |
| **Jellyfin 12+ Native** | Authenticates with the `Authorization: MediaBrowser Token="..."` header and auto-discovers folders from `/Library/VirtualFolders`. |
| **Multi-PC Path Mapping** | Translates mapped drive prefixes between your Jellyfin/Radarr server and the script host using longest-prefix-first `PathMaps`. |
| **Live Progress Bars** | Real-time console progress bars for `yt-dlp` downloads, `FFmpeg`/`ffprobe` stream-copy merges, API pagination, and batch cooldowns. |
| **Zero-Friction Setup** | `inc.ps1` installs and updates `yt-dlp`, `FFmpeg`, `ffprobe`, and `Deno` via `winget` or SHA-256 verified portable downloads. |
| **Throttle and Fault Resilient** | Includes `ejs:github` remote components, cookie authentication, configurable cooldowns, and automatic format/Python fallback retries. |

### Repository Contents

| File | Role | Notes |
| :--- | :--- | :--- |
| `inc.ps1` | **Prerequisite Installer and Updater** | Installs/updates `yt-dlp`, `FFmpeg`/`ffprobe`, and `Deno`; audits `PATH` via `where.exe`. |
| `config.psd1` | **External Configuration** | Native PowerShell data file - supports `#` comments and single-backslash Windows paths. |
| `popcorn.ps1` | **Main Trailer Grabber** | Dual-mode automation for Radarr custom scripts and Jellyfin library scans. |

---

## Architecture

```mermaid
flowchart TD
    A["popcorn.ps1"] --> B{"Radarr env vars set?"}
    B -- "radarr_eventtype = Test" --> C["Log OK and exit 0 immediately"]
    B -- "radarr_movie_path set" --> D["Radarr Hook Mode"]
    B -- "None detected" --> E["Jellyfin Scan Mode"]

    D --> F["Apply PathMaps and skip browser cookies"]
    F --> G["Download via yt-dlp"]

    E --> H["Auth via MediaBrowser Token header"]
    H --> I["Query VirtualFolders and paginated /Items. Apply PathMaps if needed."]
    I --> J["Skip folders with existing *-trailer* file"]
    J --> G

    G --> K["Stream-copy merge via FFmpeg (-c copy)"]
    K --> L["Save: lowercase title (year)-trailer.ext"]
    L --> M{"Batch scan and downloads > 0?"}
    M -- "Yes" --> N["Cooldown countdown and POST /Library/Refresh"]
    M -- "No" --> O["Write summary to popcorn.log"]
```

---

## Quick Start

1. **Install or update prerequisites**

   ```powershell
   ./inc.ps1
   ```

   `inc.ps1` automatically selects `Direct` (if `.\bin\yt-dlp.exe` already exists), `Winget` (if available), or `Direct` portable downloads into `.\bin`.

> [!NOTE]
> If `inc.ps1` modifies your User `PATH`, **close and reopen PowerShell** before running `popcorn.ps1`.

2. **Configure `config.psd1`**

   Keep `config.psd1` in the same directory as `popcorn.ps1`. Set your `JellyfinUrl`, `ApiKey`, `LibraryNames`, and/or any `PathMaps`.

3. **Verify with a dry run**

   ```powershell
   ./popcorn.ps1 -DryRun
   ```

4. **Execute the library scan**

   ```powershell
   ./popcorn.ps1
   ```

---

## Configuration

`popcorn.ps1` loads `config.psd1` from its own directory (override with `-ConfigPath`).

```powershell
# Example config

@{
    # Jellyfin connection
    JellyfinUrl               = "http://localhost:8096"
    ApiKey                    = "abcdefghijklmnopqrstuvwxyz"   
    
    LibraryNames              = @("Movies"  , "4k Movies")  # Use @() to auto-select all movie libraries

    PathMaps                  = @{
        "C:\media\movies" = "D:\media\movies"
    }

    # Tooling and download settings
    YtDlpPath                 = "yt-dlp"
    PythonPath                = "python"
    FfmpegPath                = "ffmpeg"
    FfprobePath               = "ffprobe"
    DefaultCookiesPath        = ""
    DefaultCookiesFromBrowser = "firefoz"
    MaxHeight                 = 1080
    TrailerFormat             = "mp4"
    CooldownSeconds           = 300
    MaxCooldownSeconds        = 60
    UseRemoteEjs              = $true

    # Behavior flags
    DefaultDryRun             = $false
    DefaultForce              = $false
    RefreshAfterDownload      = $true
    PageSize                  = 500
}
```

### Configuration Key Reference

| Key | Default | Description |
| :--- | :--- | :--- |
| `JellyfinUrl` | `""` | Base URL of your Jellyfin server (e.g., `http://192.168.1.10:8096`). |
| `ApiKey` | `""` | Jellyfin API key (`Dashboard -> API Keys`). Falls back to `$env:JELLYFIN_API_KEY`, then prompts interactively in scan mode. |
| `LibraryNames` | `@()` | Library names to scan. Empty `@()` scans all libraries with `CollectionType = "movies"` (falls back to all libraries if none are marked). |
| `PathMaps` | `@{}` | Translates path prefixes from Jellyfin/Radarr (keys) to local paths on the script host (values). Longest matching prefix wins. |
| `YtDlpPath` | `"yt-dlp"` | Command name or full path to `yt-dlp.exe`. |
| `PythonPath` | `"python"` | Fallback runner (`python -m yt_dlp`) if `yt-dlp` is missing or raises `ModuleNotFoundError`. |
| `FfmpegPath` | `"ffmpeg"` | Command name or full path to `ffmpeg.exe`. Enables stream-copy merge progress bars (adds `-movflags +faststart` for `.mp4`). |
| `FfprobePath` | `"ffprobe"` | Command name or full path to `ffprobe.exe` (auto-resolved next to `ffmpeg.exe`) for accurate merge progress percentages. |
| `DefaultCookiesPath` | `""` | Optional path to a `cookies.txt` file for `yt-dlp`. |
| `DefaultCookiesFromBrowser` | `""` | Browser name/profile for `--cookies-from-browser` (e.g., `Firefox`, `chrome`, `edge`, `brave`, or `chrome:Default`). **Ignored in Radarr mode** to prevent profile locks. |
| `MaxHeight` | `1080` | Maximum video resolution height requested from `yt-dlp`. |
| `TrailerFormat` | `"mp4"` | Output container format (`mp4` or `mkv`). |
| `CooldownSeconds` | `1367` | Seconds to wait between downloads in Jellyfin batch scan mode (helps prevent YouTube throttling). |
| `MaxCooldownSeconds` | `60` | Upper cap used by the `Invoke-BoundedSleep` helper function (not applied to the batch scan countdown loop). |
| `UseRemoteEjs` | `$true` | Adds `--remote-components ejs:github` to `yt-dlp` for YouTube JS challenge solving. |
| `DefaultDryRun` | `$false` | Enables dry-run preview mode by default (equivalent to `-DryRun`). |
| `DefaultForce` | `$false` | Re-downloads even if a matching trailer already exists (equivalent to `-Force`). |
| `RefreshAfterDownload` | `$true` | Sends `POST /Library/Refresh` to Jellyfin after a batch scan downloads at least one new trailer. |
| `PageSize` | `500` | Number of movie items requested per Jellyfin `/Items` API page. |

---

## Usage

### `popcorn.ps1` - Trailer Grabber

```powershell
# Standard Jellyfin library scan
./popcorn.ps1

# Dry run with an alternate configuration file
./popcorn.ps1 -ConfigPath "D:\configs\4k.psd1" -DryRun

# Force re-download using a cookies.txt file
./popcorn.ps1 -CookiesPath "C:\tools\cookies.txt" -Force

# Override browser cookie extraction for a single run
./popcorn.ps1 -CookiesFromBrowser "chrome:Default"
```

| Parameter | Type | Description |
| :--- | :--- | :--- |
| `-ConfigPath` | `string` | Custom path to a `.psd1` config file (defaults to `config.psd1` next to `popcorn.ps1`). |
| `-CookiesPath` | `string` | Path to a  `cookies.txt` file (overrides `DefaultCookiesPath`). |
| `-CookiesFromBrowser` | `string` | Browser name/profile for `--cookies-from-browser` (takes precedence over `-CookiesPath`). |
| `-DryRun` | `switch` | Logs planned searches and output paths without running `yt-dlp`. |
| `-Force` | `switch` | Downloads a trailer even if a matching `*-trailer*` file already exists. |

### `inc.ps1` - Prerequisite Installer and Updater

```powershell
# Auto-detect install method (Direct if bin\yt-dlp.exe exists, else Winget, else Direct)
./inc.ps1

# Portable install into a custom directory without modifying User PATH
./inc.ps1 -InstallMethod Direct -ToolsDir "C:\tools\popcorn-bin" -SkipPathUpdate

# Install/upgrade yt-dlp nightly via winget and skip Deno
./inc.ps1 -InstallMethod Winget -YtDlpChannel nightly -SkipDeno

# Force fresh downloads in Direct mode
./inc.ps1 -InstallMethod Direct -Force
```

| Parameter | Allowed Values | Default | Description |
| :--- | :--- | :--- | :--- |
| `-InstallMethod` | `Auto`, `Direct`, `Winget` | `Auto` | Selects `winget` or direct portable downloads into `-ToolsDir`. |
| `-YtDlpChannel` | `stable`, `nightly` | `stable` | Chooses the `yt-dlp` release channel or `winget` package ID. |
| `-ToolsDir` | `string` | `.\bin` | Target directory for `Direct` portable downloads. |
| `-SkipDeno` | `switch` | `off` | Skips installing/updating `Deno`. |
| `-SkipPathUpdate` | `switch` | `off` | Skips permanently updating User `PATH` (still prepended for the current session). |
| `-Force` | `switch` | `off` | Forces fresh downloads instead of running self-updates/version checks. |

> [!TIP]
> Direct downloads for `FFmpeg` and `Deno` require 64-bit Windows (`x64` or `ARM64`). Both `yt-dlp` and `FFmpeg` direct downloads are verified against upstream SHA-256 checksums.

---

## Radarr Integration

`popcorn.ps1` automatically enters **Radarr Hook Mode** whenever `$env:radarr_eventtype` or `$env:radarr_movie_path` is set.

1. In Radarr, navigate to **Settings -> Connect -> `+` -> Custom Script**.
2. Configure the connection:

| Field | Value |
| :--- | :--- |
| **Name** | `Popcorn` |
| **Notification Triggers** | `On Import`, `On Upgrade` |
| **Path** | `c:\file_location\popcorn.ps1` |

3. Click **Test** - `popcorn.ps1` handles `radarr_eventtype = Test` with an instant exit code `0` before clearing the console or resolving `yt-dlp`.

> [!NOTE]
> Radarr mode automatically skips `DefaultCookiesFromBrowser` to avoid browser profile locks under service contexts. Set `DefaultCookiesPath` to an exported `cookies.txt` file if Radarr needs authenticated `yt-dlp` requests.

---

## Output and Logging

| Artifact | Pattern / Behavior |
| :--- | :--- |
| **Trailer Filename** | `lowercase title (year)-trailer.TrailerFormat` *(omits `(year)` if unavailable; strips invalid Windows characters)* |
| **Destination** | Saved in the exact same directory as the movie file |
| **Duplicate Detection** | Regex: `-trailer(\s*\(\d{4}\))?\.(mp4|mkv|webm|mov|avi)$` |
| **Log File** | `popcorn.log` in the script directory (ASCII, append-only; write errors are non-fatal) |

---

## Troubleshooting

| Symptom | Resolution |
| :--- | :--- |
| `ModuleNotFoundError: No module named 'yt_dlp'` | `popcorn.ps1` retries once via `python -m yt_dlp`. For a permanent fix, run `.\inc.ps1 -InstallMethod Direct` and remove or deprioritize any `Python*\Scripts\yt-dlp.exe` on `PATH`. |
| `Requested format is not available` | `popcorn.ps1` automatically retries once without `--format` using `yt-dlp`'s default format selection. |
| YouTube `403` / bot-check sign-in prompt | Keep `UseRemoteEjs = $true`, install `Deno` via `inc.ps1`, configure cookies (`DefaultCookiesFromBrowser` for scans or `DefaultCookiesPath` for Radarr), and raise `CooldownSeconds`. |
| `ffmpeg not found` warning | `popcorn.ps1` falls back to `yt-dlp`'s built-in merge without the custom FFmpeg progress bar. Run `.\inc.ps1` and reopen PowerShell. |
| Execution policy blocked | Launch with `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\popcorn.ps1` (or `.\inc.ps1`). |
| Jellyfin `401 Unauthorized` | Jellyfin 12+ requires `Authorization: MediaBrowser Token="..."`. Confirm `ApiKey` in `config.psd1` (or `$env:JELLYFIN_API_KEY`) matches an active key in **Dashboard -> API Keys**. |

---
