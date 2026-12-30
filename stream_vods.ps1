<#
.SYNOPSIS
    24/7 automated VOD-to-RTMP streamer using FFmpeg with low-latency NVENC
    hardware encoding and a Windows System Tray interface.

.DESCRIPTION
    Continuously scans a target directory for video files and streams them
    individually to an RTMP endpoint (Twitch, YouTube, Kick, or a local relay).
    Compatible with Windows 10 and Windows 11 (PowerShell 5.1+ and 7+).

    Key behaviors:
- Non-blocking FFmpeg execution: Disables .NET stderr pipe redirection
        so PowerShell never stalls FFmpeg or hangs on Skip.
- Low-latency NVENC & RTMP tuning: Uses p2 preset, strict CBR (-minrate/-maxrate),
        2x VBV bufsize, -fflags +genpts, 10s initial burst, -max_interleave_delta 0,
        and -sws_flags fast_bilinear to prevent buffer starvation.
- Process priority protection: Sets ffmpeg.exe to AboveNormal priority so
        Windows does not throttle the hidden background encoder.
- Silent audio fallback: Probes each file with ffprobe (unless -SkipAudioCheck
        is set) and injects a synthetic stereo silent track if no audio is present.
- Direct warning logging: Uses FFREPORT (level 24) so FFmpeg writes warnings
        directly to disk without pipe backpressure.

.PARAMETER VodFolder
    Path to the directory containing the video files to stream. Defaults to "C:\VODs".

.PARAMETER StreamUrl
    Full RTMP destination URL including the stream key.

.PARAMETER GpuIndex
    Zero-based CUDA/NVENC device index reported by `nvidia-smi`. Defaults to 0.

.PARAMETER Width
    Output video width in pixels. Defaults to 1920.

.PARAMETER Height
    Output video height in pixels. Defaults to 1080.

.PARAMETER Fps
    Output frame rate. Keyframe interval (-g) is automatically set to Fps * 2. Defaults to 60.

.PARAMETER Bitrate
    Target constant video bitrate (CBR), such as "4500k" or "6000k". Defaults to "4500k".

.PARAMETER Preset
    NVENC encoding preset (p1 fastest to p7 highest quality). Defaults to "p2" for low latency.

.PARAMETER StartVideo
    Optional filename or partial substring to start playback from on the first pass.

.PARAMETER Shuffle
    Switch to randomize playback order at the start of every folder pass.

.PARAMETER StartHidden
    Switch to hide the PowerShell console window immediately upon launch.

.PARAMETER SkipAudioCheck
    Switch to bypass the pre-file ffprobe check (reduces gap between videos if all
    your VODs are guaranteed to have audio tracks).

.EXAMPLE
    .\stream_vods.ps1
    Runs with default low-latency settings configured in the param(...) block.

.EXAMPLE
    .\stream_vods.ps1 -VodFolder "C:\VODs" -GpuIndex 0 -Bitrate "4500k" -StartHidden
    Streams VODs from C:\VODs on GPU 0 at 4500 kbps CBR, minimized to the system tray.
#>

[CmdletBinding()]
param(
    [string]$VodFolder   = "C:\VODs",
    [string]$StreamUrl   = "rtmp://dfw.contribute.live-video.net/app/<YOUR STREAM KEY>",
    [int]$GpuIndex       = 0,
    [int]$Width          = 1920,
    [int]$Height         = 1080,
    [int]$Fps            = 60,
    [string]$Bitrate     = "4500k",
    [string]$Preset      = "p2",
    [string]$StartVideo  = "",
    [switch]$Shuffle,
    [switch]$StartHidden,
    [switch]$SkipAudioCheck
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Add-Type -Name WindowHelper -Namespace Console -MemberDefinition @'
[DllImport("kernel32.dll")]
public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")]
public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@

$LogFolder   = Join-Path $VodFolder "logs"
$Extensions  = @(".mp4", ".mkv", ".mov", ".flv", ".ts", ".webm")
$KeyframeInt = $Fps * 2

if ($Bitrate -match '^(\d+)([kKmM]?)$') {
    $BufSize = ("{0}{1}" -f ([int]$Matches[1] * 2), $Matches[2])
} else {
    $BufSize = "9000k"
}

if (-not (Test-Path $LogFolder)) {
    New-Item -ItemType Directory -Path $LogFolder -Force | Out-Null
}

$Script:IsRunning       = $true
$Script:SkipRequested   = $false
$Script:NextVideoTarget = $StartVideo
$Script:FfmpegProcess   = $null
$Script:ConsoleVisible  = -not $StartHidden.IsPresent
$Script:ConsoleHwnd     = [Console.WindowHelper]::GetConsoleWindow()

function Set-ConsoleVisibility {
    param([bool]$Visible)
    $Script:ConsoleVisible = $Visible
    $ShowCmd = if ($Visible) { 5 } else { 0 }
    [void][Console.WindowHelper]::ShowWindow($Script:ConsoleHwnd, $ShowCmd)
}

function Write-Log {
    param([string]$Message, [string]$Color = "Gray")
    $Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $Line = "[$Timestamp] $Message"
    Write-Host $Line -ForegroundColor $Color
    $LogFile = Join-Path $LogFolder ("stream_{0}.log" -f (Get-Date -Format "yyyy-MM-dd"))
    Add-Content -Path $LogFile -Value $Line -Encoding UTF8
}

function Stop-ActiveFfmpeg {
    if ($Script:FfmpegProcess -and -not $Script:FfmpegProcess.HasExited) {
        try {
            $Script:FfmpegProcess.StandardInput.WriteLine("q")
            $Script:FfmpegProcess.StandardInput.Flush()
            $Script:FfmpegProcess.StandardInput.Close()
            if (-not $Script:FfmpegProcess.WaitForExit(4000)) {
                $Script:FfmpegProcess.Kill()
                [void]$Script:FfmpegProcess.WaitForExit(2000)
            }
        } catch {
            try { $Script:FfmpegProcess.Kill() } catch { }
        }
    }
}

function Test-HasAudioStream {
    param([string]$FilePath)
    if ($SkipAudioCheck.IsPresent) { return $true }
    if (-not (Get-Command ffprobe -ErrorAction SilentlyContinue)) { return $true }
    try {
        $probe = & ffprobe -v error -select_streams a -show_entries stream=codec_type -of csv=p=0 "$FilePath" 2>$null
        return (-not [string]::IsNullOrWhiteSpace($probe))
    } catch {
        return $true
    }
}

function Wait-Responsive {
    param([int]$Seconds)
    $Iterations = $Seconds * 4
    for ($i = 0; $i -lt $Iterations -and $Script:IsRunning; $i++) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 250
    }
}

if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) {
    Write-Log "ERROR: 'ffmpeg' not found in PATH." "Red"
    exit 1
}
if (-not (Test-Path $VodFolder)) {
    Write-Log "ERROR: VodFolder '$VodFolder' does not exist." "Red"
    exit 1
}

# Check once at startup whether this FFmpeg build supports -readrate_initial_burst (6.1+)
$SupportsBurst = [bool]((& ffmpeg -hide_banner -h long 2>$null) | Select-String -SimpleMatch "readrate_initial_burst" -Quiet)

# System Tray UI
$TrayIcon = New-Object System.Windows.Forms.NotifyIcon
$TrayIcon.Icon    = [System.Drawing.SystemIcons]::Application
$TrayIcon.Text    = "24/7 VOD Streamer (GPU $GpuIndex)"
$TrayIcon.Visible = $true

$ContextMenu = New-Object System.Windows.Forms.ContextMenuStrip
$StatusItem  = $ContextMenu.Items.Add("Status: Initializing...")
$StatusItem.Enabled = $false
[void]$ContextMenu.Items.Add("-")

$ToggleItem = $ContextMenu.Items.Add("Show / Hide Console")
$ToggleItem.Add_Click({ Set-ConsoleVisibility (-not $Script:ConsoleVisible) })

$SkipItem = $ContextMenu.Items.Add("Skip Current Video")
$SkipItem.Add_Click({
    $Script:SkipRequested = $true
    Stop-ActiveFfmpeg
    Write-Log "Skip requested via system tray." "Cyan"
})

$JumpMenu = New-Object System.Windows.Forms.ToolStripMenuItem("Jump to Video")
$JumpMenu.Add_DropDownOpening({
    $JumpMenu.DropDownItems.Clear()
    $CurrentFiles = Get-ChildItem -Path $VodFolder -File | Where-Object {
        $Extensions -contains $_.Extension.ToLower()
    } | Sort-Object Name

    if ($CurrentFiles.Count -eq 0) {
        $EmptyItem = $JumpMenu.DropDownItems.Add("(No videos found)")
        $EmptyItem.Enabled = $false
        return
    }

    foreach ($cf in $CurrentFiles) {
        $Item = $JumpMenu.DropDownItems.Add($cf.Name)
        $Item.Tag = $cf.Name
        $Item.Add_Click({
            param($sender, $e)
            $ClickedItem = if ($sender) { $sender } else { $this }
            $Script:NextVideoTarget = [string]$ClickedItem.Tag
            $Script:SkipRequested   = $true
            Stop-ActiveFfmpeg
            Write-Log "Jumping to '$($Script:NextVideoTarget)' via system tray." "Cyan"
        })
    }
})
[void]$ContextMenu.Items.Add($JumpMenu)

$LogsItem = $ContextMenu.Items.Add("Open Logs Folder")
$LogsItem.Add_Click({ Start-Process explorer.exe $LogFolder })

[void]$ContextMenu.Items.Add("-")

$ExitItem = $ContextMenu.Items.Add("Exit && Stop Stream")
$ExitItem.Add_Click({
    $Script:IsRunning = $false
    Stop-ActiveFfmpeg
    $TrayIcon.Visible = $false
    Write-Log "Shutdown requested via system tray." "Yellow"
})

$TrayIcon.ContextMenuStrip = $ContextMenu
$TrayIcon.Add_DoubleClick({ Set-ConsoleVisibility (-not $Script:ConsoleVisible) })

if ($StartHidden.IsPresent) { Set-ConsoleVisibility $false }

Write-Log "Starting 24/7 VOD stream | GPU: $GpuIndex | ${Width}x${Height}@${Fps}fps | CBR: $Bitrate (Buf: $BufSize) | Burst: $SupportsBurst" "Cyan"

try {
    while ($Script:IsRunning) {
        $Files = Get-ChildItem -Path $VodFolder -File | Where-Object {
            $Extensions -contains $_.Extension.ToLower()
        } | Sort-Object Name

        if ($Files.Count -eq 0) {
            $StatusItem.Text = "Status: Waiting for VODs..."
            $TrayIcon.Text   = "VOD Streamer: Folder empty"
            Write-Log "No supported video files found in '$VodFolder'. Rechecking in 15s..." "Yellow"
            Wait-Responsive -Seconds 15
            continue
        }

        if ($Shuffle.IsPresent) {
            $Files = $Files | Get-Random -Count $Files.Count
        }

        if (-not [string]::IsNullOrWhiteSpace($Script:NextVideoTarget)) {
            $MatchIndex = -1
            for ($idx = 0; $idx -lt $Files.Count; $idx++) {
                if ($Files[$idx].Name -like "*$($Script:NextVideoTarget)*") {
                    $MatchIndex = $idx
                    break
                }
            }
            if ($MatchIndex -ge 0) {
                Write-Log "Starting playback at '$($Files[$MatchIndex].Name)'." "Cyan"
                if ($MatchIndex -gt 0) {
                    $Files = @($Files[$MatchIndex..($Files.Count - 1)]) + @($Files[0..($MatchIndex - 1)])
                }
            } else {
                Write-Log "StartVideo match '$($Script:NextVideoTarget)' not found; starting from beginning." "Yellow"
            }
            $Script:NextVideoTarget = ""
        }

        foreach ($File in $Files) {
            if (-not $Script:IsRunning) { break }

            $Script:SkipRequested = $false
            $ShortName       = if ($File.Name.Length -gt 40) { $File.Name.Substring(0, 37) + "..." } else { $File.Name }
            $StatusItem.Text = "Playing: $ShortName"
            $TrayIcon.Text   = "VOD: $ShortName"

            $HasAudio  = Test-HasAudioStream -FilePath $File.FullName
            $FfmpegLog = Join-Path $LogFolder ("ffmpeg_{0}.log" -f (Get-Date -Format "yyyy-MM-dd"))

            $EscapedLogPath = $FfmpegLog.Replace('\', '/').Replace(':', '\:')
            $env:FFREPORT   = "file=${EscapedLogPath}:level=24"

            $ArgList = New-Object System.Collections.Generic.List[string]
            $ArgList.AddRange([string[]]@(
                "-nostats", "-loglevel", "warning"
            ))

            if ($SupportsBurst) {
                $ArgList.AddRange([string[]]@(
                    "-fflags", "+genpts",
                    "-thread_queue_size", "1024",
                    "-readrate", "1",
                    "-readrate_initial_burst", "10"
                ))
            } else {
                $ArgList.AddRange([string[]]@(
                    "-fflags", "+genpts",
                    "-thread_queue_size", "1024",
                    "-re"
                ))
            }

            $ArgList.AddRange([string[]]@("-i", "`"$($File.FullName)`""))

            if (-not $HasAudio) {
                Write-Log "No audio stream in '$($File.Name)'; injecting silent stereo track." "Yellow"
                $ArgList.AddRange([string[]]@(
                    "-thread_queue_size", "1024",
                    "-f", "lavfi",
                    "-i", "anullsrc=channel_layout=stereo:sample_rate=48000",
                    "-shortest"
                ))
            }

            $VideoFilter = "scale=${Width}:${Height}:force_original_aspect_ratio=decrease," +
                           "pad=${Width}:${Height}:(ow-iw)/2:(oh-ih)/2," +
                           "fps=${Fps},format=yuv420p"

            $ArgList.AddRange([string[]]@(
                "-sws_flags", "fast_bilinear",
                "-vf", "`"$VideoFilter`""
            ))

            if ($HasAudio) {
                $ArgList.AddRange([string[]]@("-af", "`"aresample=async=1:first_pts=0`""))
            }

            $ArgList.AddRange([string[]]@(
                "-c:v", "h264_nvenc",
                "-gpu", "$GpuIndex",
                "-preset", $Preset,
                "-rc", "cbr",
                "-b:v", $Bitrate,
                "-minrate", $Bitrate,
                "-maxrate", $Bitrate,
                "-bufsize", $BufSize,
                "-g", "$KeyframeInt",
                "-keyint_min", "$KeyframeInt",
                "-no-scenecut", "1",
                "-forced-idr", "1",
                "-c:a", "aac",
                "-b:a", "160k",
                "-ar", "48000",
                "-ac", "2",
                "-max_muxing_queue_size", "1024",
                "-max_interleave_delta", "0",
                "-flvflags", "no_duration_filesize",
                "-f", "flv",
                "`"$StreamUrl`""
            ))

            Write-Log "Streaming: $($File.Name) (Audio: $HasAudio)" "Green"

            $Psi = New-Object System.Diagnostics.ProcessStartInfo
            $Psi.FileName               = "ffmpeg"
            $Psi.Arguments              = ($ArgList -join " ")
            $Psi.UseShellExecute        = $false
            $Psi.CreateNoWindow         = $true
            $Psi.RedirectStandardInput  = $true
            $Psi.RedirectStandardError  = $false
            $Psi.RedirectStandardOutput = $false

            $Script:FfmpegProcess = [System.Diagnostics.Process]::Start($Psi)
            try {
                $Script:FfmpegProcess.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::AboveNormal
            } catch { }

            while (-not $Script:FfmpegProcess.HasExited -and $Script:IsRunning -and -not $Script:SkipRequested) {
                [System.Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 250
            }

            Stop-ActiveFfmpeg

            $ExitCode = if ($Script:FfmpegProcess.HasExited) { $Script:FfmpegProcess.ExitCode } else { -1 }
            $Script:FfmpegProcess.Dispose()
            $Script:FfmpegProcess = $null

            if ($Script:SkipRequested) {
                Write-Log "Skipped '$($File.Name)'." "Cyan"
                if (-not [string]::IsNullOrWhiteSpace($Script:NextVideoTarget)) { break }
            } elseif ($Script:IsRunning -and $ExitCode -ne 0) {
                Write-Log "FFmpeg exited with code $ExitCode on '$($File.Name)'. Advancing in 3s..." "Yellow"
                Wait-Responsive -Seconds 3
            }
        }
    }
} finally {
    Stop-ActiveFfmpeg
    if ($Script:FfmpegProcess) {
        $Script:FfmpegProcess.Dispose()
        $Script:FfmpegProcess = $null
    }
    Remove-Item Env:\FFREPORT -ErrorAction SilentlyContinue
    $TrayIcon.Visible = $false
    $TrayIcon.Dispose()
    Set-ConsoleVisibility $true
}
