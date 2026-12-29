<#
.SYNOPSIS
    24/7 automated VOD-to-RTMP streamer using FFmpeg with hardware-accelerated
    NVENC encoding and a Windows System Tray interface.

.DESCRIPTION
    Continuously scans a target directory for video files and streams them
    individually to an RTMP endpoint (Twitch, YouTube, Kick, or a local relay).
    Compatible with Windows 10 and Windows 11 (PowerShell 5.1+ and 7+).

    Key behaviors:
      - Per-file streaming: Avoids FFmpeg concat demuxer crashes caused by mixed
        codecs, pixel formats, resolutions, or frame rates across VOD files.
      - Dynamic normalization: Scales, letterboxes/pads, and converts every file
        to a consistent output resolution, frame rate, and yuv420p format.
      - Silent audio fallback: Probes each file with ffprobe; if no audio track
        is present, injects a synthetic stereo silent track (anullsrc) to keep
        the RTMP/FLV audio stream compliant.
      - GPU pinning: Pins the h264_nvenc encoder to a specific GPU index so a
        secondary GPU can handle streaming without impacting the primary GPU.
      - Starting video selection: Supports starting from a specific video via
        the -StartVideo parameter or dynamically via the System Tray submenu.
      - System tray control: Provides a NotifyIcon menu to show/hide the console,
        view the currently playing file, skip/jump to any video, open the logs
        directory, or cleanly stop the stream.
      - Controlled logging: Writes daily script logs and capped FFmpeg warning
        logs (-nostats -loglevel warning) in UTF-8.

.PARAMETER VodFolder
    Path to the directory containing the video files to stream. Defaults to "C:\VODs".

.PARAMETER StreamUrl
    Full RTMP destination URL including the stream key (for example:
    "rtmp://live.twitch.tv/app/YOUR_STREAM_KEY").

.PARAMETER GpuIndex
    Zero-based CUDA/NVENC device index reported by `nvidia-smi` (0 = primary GPU,
    1 = secondary GPU, etc.). Defaults to 0.

.PARAMETER Width
    Output video width in pixels. Defaults to 1920.

.PARAMETER Height
    Output video height in pixels. Defaults to 1080.

.PARAMETER Fps
    Output frame rate. Keyframe interval (-g) is automatically calculated as
    2 seconds (Fps * 2). Defaults to 60.

.PARAMETER Bitrate
    Target constant video bitrate (CBR), such as "4500k" or "6000k". Defaults to "4500k".

.PARAMETER Preset
    NVENC encoding preset (p1 = fastest, p4 = balanced, p7 = slowest/highest quality).
    Defaults to "p4".

.PARAMETER StartVideo
    Optional filename or partial substring to start playback from on the first pass.

.PARAMETER Shuffle
    Switch to randomize playback order at the start of every folder pass.

.PARAMETER StartHidden
    Switch to hide the PowerShell console window immediately upon launch. The script
    remains accessible via the system tray icon.

.EXAMPLE
    .\stream_vods.ps1
    Runs with default settings configured in the param(...) block.

.EXAMPLE
    .\stream_vods.ps1 -VodFolder "C:\VODs" -GpuIndex 1 -Bitrate "6000k" -StartVideo "video_05" -StartHidden
    Streams VODs from C:\VODs using secondary GPU (index 1) at 6000 kbps CBR,
    starting at the first file matching "video_05", minimized to the system tray.

.NOTES
    Requirements:
      - Windows 10 or Windows 11 with PowerShell 5.1+ (or PowerShell 7+).
      - FFmpeg and ffprobe available on the system PATH.
      - An NVIDIA GPU and driver supporting h264_nvenc for the selected GpuIndex.

    GPU Verification:
      Run `nvidia-smi` in a terminal to confirm the exact index assigned to each GPU.
      Windows Task Manager and CUDA/NVENC do not always list PCIe slots in the same order.

    Windows 11 Terminal Note:
      In Windows 11, Windows Terminal is the default console host. When launching hidden
      via Start_VOD_Stream.bat or -WindowStyle Hidden, the script runs safely in the
      background and remains accessible through the Windows System Tray (^ overflow menu).
#>

[CmdletBinding()]
param(
    [string]$VodFolder   = "C:\VODs",
    [string]$StreamUrl   = "rtmp://live.twitch.tv/app/YOUR_STREAM_KEY",
    [int]$GpuIndex       = 0,
    [int]$Width          = 1920,
    [int]$Height         = 1080,
    [int]$Fps            = 60,
    [string]$Bitrate     = "4500k",
    [string]$Preset      = "p4",
    [string]$StartVideo  = "",
    [switch]$Shuffle,
    [switch]$StartHidden
)

# =====================================================================
# ASSEMBLIES & WIN32 CONSOLE HELPER
# =====================================================================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Exposes ShowWindow so the console can be hidden to the system tray and restored.
Add-Type -Name WindowHelper -Namespace Console -MemberDefinition @'
[DllImport("kernel32.dll")]
public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")]
public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@

# =====================================================================
# DERIVED CONFIGURATION & VALIDATION
# =====================================================================
$LogFolder    = Join-Path $VodFolder "logs"
$Extensions   = @(".mp4", ".mkv", ".mov", ".flv", ".ts", ".webm")
$KeyframeInt  = $Fps * 2  # 2-second GOP interval required by most live platforms

# Compute CBR buffer size as 2x the numeric bitrate (preserving unit suffix if present)
if ($Bitrate -match '^(\d+)([kKmM]?)$') {
    $BufSize = ("{0}{1}" -f ([int]$Matches[1] * 2), $Matches[2])
} else {
    $BufSize = "9000k"
}

if (-not (Test-Path $LogFolder)) {
    New-Item -ItemType Directory -Path $LogFolder -Force | Out-Null
}

# Shared state accessed by system tray event handlers
$Script:IsRunning       = $true
$Script:SkipRequested   = $false
$Script:NextVideoTarget = $StartVideo
$Script:FfmpegProcess   = $null
$Script:ConsoleVisible  = -not $StartHidden.IsPresent
$Script:ConsoleHwnd     = [Console.WindowHelper]::GetConsoleWindow()

# =====================================================================
# HELPER FUNCTIONS
# =====================================================================
function Set-ConsoleVisibility {
    <#
    .SYNOPSIS
        Shows or hides the hosting PowerShell console window.
    #>
    param([bool]$Visible)
    $Script:ConsoleVisible = $Visible
    $ShowCmd = if ($Visible) { 5 } else { 0 } # 5 = SW_SHOW, 0 = SW_HIDE
    [void][Console.WindowHelper]::ShowWindow($Script:ConsoleHwnd, $ShowCmd)
}

function Write-Log {
    <#
    .SYNOPSIS
        Writes a timestamped entry to the console and the daily UTF-8 script log.
    #>
    param(
        [string]$Message,
        [string]$Color = "Gray"
    )
    $Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $Line = "[$Timestamp] $Message"
    Write-Host $Line -ForegroundColor $Color
    $LogFile = Join-Path $LogFolder ("stream_{0}.log" -f (Get-Date -Format "yyyy-MM-dd"))
    Add-Content -Path $LogFile -Value $Line -Encoding UTF8
}

function Test-HasAudioStream {
    <#
    .SYNOPSIS
        Uses ffprobe to check whether the target media file contains an audio stream.
        Returns $true if ffprobe is unavailable so normal streaming can still proceed.
    #>
    param([string]$FilePath)
    if (-not (Get-Command ffprobe -ErrorAction SilentlyContinue)) {
        return $true
    }
    try {
        $probe = & ffprobe -v error -select_streams a -show_entries stream=codec_type -of csv=p=0 "$FilePath" 2>$null
        return (-not [string]::IsNullOrWhiteSpace($probe))
    } catch {
        return $true
    }
}

function Wait-Responsive {
    <#
    .SYNOPSIS
        Sleeps in short increments while pumping WinForms events so the tray menu stays responsive.
    #>
    param([int]$Seconds)
    $Iterations = $Seconds * 2
    for ($i = 0; $i -lt $Iterations -and $Script:IsRunning; $i++) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 500
    }
}

# =====================================================================
# PRE-FLIGHT CHECKS
# =====================================================================
if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) {
    Write-Log "ERROR: 'ffmpeg' was not found in PATH. Install FFmpeg and retry." "Red"
    exit 1
}

if (-not (Test-Path $VodFolder)) {
    Write-Log "ERROR: VodFolder '$VodFolder' does not exist." "Red"
    exit 1
}

# =====================================================================
# SYSTEM TRAY INITIALIZATION
# =====================================================================
$TrayIcon = New-Object System.Windows.Forms.NotifyIcon
$TrayIcon.Icon    = [System.Drawing.SystemIcons]::Application
$TrayIcon.Text    = "24/7 VOD Streamer (GPU $GpuIndex)"
$TrayIcon.Visible = $true

$ContextMenu = New-Object System.Windows.Forms.ContextMenuStrip

$StatusItem = $ContextMenu.Items.Add("Status: Initializing...")
$StatusItem.Enabled = $false

[void]$ContextMenu.Items.Add("-")

$ToggleItem = $ContextMenu.Items.Add("Show / Hide Console")
$ToggleItem.Add_Click({
    Set-ConsoleVisibility (-not $Script:ConsoleVisible)
})

$SkipItem = $ContextMenu.Items.Add("Skip Current Video")
$SkipItem.Add_Click({
    $Script:SkipRequested = $true
    if ($Script:FfmpegProcess -and -not $Script:FfmpegProcess.HasExited) {
        $Script:FfmpegProcess.Kill()
    }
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
            if ($Script:FfmpegProcess -and -not $Script:FfmpegProcess.HasExited) {
                $Script:FfmpegProcess.Kill()
            }
            Write-Log "Jumping to '$($Script:NextVideoTarget)' via system tray." "Cyan"
        })
    }
})
[void]$ContextMenu.Items.Add($JumpMenu)

$LogsItem = $ContextMenu.Items.Add("Open Logs Folder")
$LogsItem.Add_Click({
    Start-Process explorer.exe $LogFolder
})

[void]$ContextMenu.Items.Add("-")

$ExitItem = $ContextMenu.Items.Add("Exit && Stop Stream")
$ExitItem.Add_Click({
    $Script:IsRunning = $false
    if ($Script:FfmpegProcess -and -not $Script:FfmpegProcess.HasExited) {
        $Script:FfmpegProcess.Kill()
    }
    $TrayIcon.Visible = $false
    Write-Log "Shutdown requested via system tray." "Yellow"
})

$TrayIcon.ContextMenuStrip = $ContextMenu
$TrayIcon.Add_DoubleClick({
    Set-ConsoleVisibility (-not $Script:ConsoleVisible)
})

if ($StartHidden.IsPresent) {
    Set-ConsoleVisibility $false
}

# =====================================================================
# MAIN 24/7 STREAM LOOP
# =====================================================================
Write-Log "Starting 24/7 VOD stream | GPU: $GpuIndex | Output: ${Width}x${Height}@${Fps}fps | CBR: $Bitrate" "Cyan"
Write-Log "Right-click the system tray icon to Hide/Show Console, Skip, Jump, Open Logs, or Exit." "DarkCyan"

try {
    while ($Script:IsRunning) {
        # Re-scan every pass so newly added files are automatically picked up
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

        # Rotate playlist if -StartVideo or a tray Jump target is set
        if (-not [string]::IsNullOrWhiteSpace($Script:NextVideoTarget)) {
            $MatchIndex = -1
            for ($idx = 0; $idx -lt $Files.Count; $idx++) {
                if ($Files[$idx].Name -like "*$($Script:NextVideoTarget)*") {
                    $MatchIndex = $idx
                    break
                }
            }

            if ($MatchIndex -ge 0) {
                $TargetName = $Files[$MatchIndex].Name
                Write-Log "Starting playback at '$TargetName'." "Cyan"
                if ($MatchIndex -gt 0) {
                    $Files = @($Files[$MatchIndex..($Files.Count - 1)]) + @($Files[0..($MatchIndex - 1)])
                }
            } else {
                Write-Log "StartVideo match '$($Script:NextVideoTarget)' not found; starting from beginning." "Yellow"
            }

            # Clear after applying once so subsequent passes follow normal order
            $Script:NextVideoTarget = ""
        }

        foreach ($File in $Files) {
            if (-not $Script:IsRunning) { break }

            $Script:SkipRequested = $false

            # Windows caps NotifyIcon.Text at 63 characters
            $ShortName       = if ($File.Name.Length -gt 40) { $File.Name.Substring(0, 37) + "..." } else { $File.Name }
            $StatusItem.Text = "Playing: $ShortName"
            $TrayIcon.Text   = "VOD: $ShortName"

            $HasAudio  = Test-HasAudioStream -FilePath $File.FullName
            $FfmpegLog = Join-Path $LogFolder ("ffmpeg_{0}.log" -f (Get-Date -Format "yyyy-MM-dd"))

            # Build FFmpeg CLI arguments (quoted explicitly for ProcessStartInfo.Arguments)
            $ArgList = New-Object System.Collections.Generic.List[string]
            $ArgList.AddRange([string[]]@(
                "-nostats", "-loglevel", "warning",
                "-re",
                "-i", "`"$($File.FullName)`""
            ))

            # Inject silent stereo audio when the input file has no audio track
            if (-not $HasAudio) {
                Write-Log "No audio stream in '$($File.Name)'; injecting silent stereo track." "Yellow"
                $ArgList.AddRange([string[]]@(
                    "-f", "lavfi",
                    "-i", "anullsrc=channel_layout=stereo:sample_rate=48000",
                    "-shortest"
                ))
            }

            $VideoFilter = "scale=${Width}:${Height}:force_original_aspect_ratio=decrease," +
                           "pad=${Width}:${Height}:(ow-iw)/2:(oh-ih)/2," +
                           "fps=${Fps},format=yuv420p"

            $ArgList.AddRange([string[]]@(
                "-vf", $VideoFilter,
                "-c:v", "h264_nvenc",
                "-gpu", "$GpuIndex",
                "-preset", $Preset,
                "-rc", "cbr",
                "-b:v", $Bitrate,
                "-maxrate", $Bitrate,
                "-bufsize", $BufSize,
                "-g", "$KeyframeInt",
                "-c:a", "aac",
                "-b:a", "160k",
                "-ar", "48000",
                "-ac", "2",
                "-f", "flv",
                "`"$StreamUrl`""
            ))

            Write-Log "Streaming: $($File.Name) (Audio: $HasAudio)" "Green"

            $Psi = New-Object System.Diagnostics.ProcessStartInfo
            $Psi.FileName              = "ffmpeg"
            $Psi.Arguments             = ($ArgList -join " ")
            $Psi.UseShellExecute       = $false
            $Psi.CreateNoWindow        = $true
            $Psi.RedirectStandardError = $true

            $Script:FfmpegProcess = [System.Diagnostics.Process]::Start($Psi)
            $StderrTask = $Script:FfmpegProcess.StandardError.ReadToEndAsync()

            # Keep WinForms tray events alive while FFmpeg streams
            while (-not $Script:FfmpegProcess.HasExited -and $Script:IsRunning -and -not $Script:SkipRequested) {
                [System.Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 150
            }

            # Ensure FFmpeg is actually terminated if Skip/Exit was clicked
            if (-not $Script:FfmpegProcess.HasExited) {
                try {
                    $Script:FfmpegProcess.Kill()
                    [void]$Script:FfmpegProcess.WaitForExit(3000)
                } catch {
                    # Process already exited
                }
            }

            # Wait at most 2 seconds for stderr pipe to close so Skip never hangs
            $StderrOutput = ""
            try {
                if ($StderrTask.Wait(2000)) {
                    $StderrOutput = $StderrTask.Result
                }
            } catch {
                # Ignore pipe close errors on forced kill
            }

            if (-not [string]::IsNullOrWhiteSpace($StderrOutput)) {
                $Header = "`r`n--- [$((Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))] $($File.Name) ---`r`n"
                Add-Content -Path $FfmpegLog -Value ($Header + $StderrOutput) -Encoding UTF8
            }

            $ExitCode = if ($Script:FfmpegProcess.HasExited) { $Script:FfmpegProcess.ExitCode } else { -1 }
            $Script:FfmpegProcess.Dispose()
            $Script:FfmpegProcess = $null

            if ($Script:SkipRequested) {
                Write-Log "Skipped '$($File.Name)'." "Cyan"
                if (-not [string]::IsNullOrWhiteSpace($Script:NextVideoTarget)) {
                    break
                }
            } elseif ($Script:IsRunning -and $ExitCode -ne 0) {
                Write-Log "FFmpeg exited with code $ExitCode on '$($File.Name)'. Advancing in 3s..." "Yellow"
                Wait-Responsive -Seconds 3
            }
        }
    }
} finally {
    # Ensure child FFmpeg process and tray icon are always cleaned up on exit
    if ($Script:FfmpegProcess -and -not $Script:FfmpegProcess.HasExited) {
        $Script:FfmpegProcess.Kill()
    }
    $TrayIcon.Visible = $false
    $TrayIcon.Dispose()
    Set-ConsoleVisibility $true
}
