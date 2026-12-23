@{
    JellyfinUrl               = "http://192.168.1.158:8096"
    ApiKey                    = "ac86517f37ff4d4eb21d7ce2d13802d0"

    LibraryNames              = @("Movies")

    PathMaps                  = @{
        "V:\media\movies" = "S:\media\movies"
        "J:\movies"       = "d:\movies"
        "x:\movies"       = "f:\movies"
    }

    YtDlpPath                 = "yt-dlp"  
    PythonPath                = "python" 
    FfmpegPath                = "ffmpeg" 
    FfprobePath               = "ffprobe"
    DefaultCookiesPath        = ""       
    DefaultCookiesFromBrowser = "Firefox"
    MaxHeight                 = 1080     
    TrailerFormat             = "mp4"    
    CooldownSeconds           = 600
    MaxCooldownSeconds        = 60       
    UseRemoteEjs              = $true    
    DefaultDryRun             = $false   
    DefaultForce              = $false   
    RefreshAfterDownload      = $true     
    PageSize                  = 500     
}
