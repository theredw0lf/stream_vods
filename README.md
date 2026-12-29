# 24/7 VOD Streamer (`stream_vods.ps1`)

A lightweight Windows 10 and Windows 11 automation tool that continuously streams a folder of local video files to an RTMP endpoint (Twitch, YouTube, Kick, or a local relay) using FFmpeg with NVIDIA `h264_nvenc` hardware encoding. It runs cleanly in the background with a Windows System Tray interface so you can manage playback without leaving a terminal window open.

---

## Table of Contents
1. [Files Included](#files-included)
2. [How It Works](#how-it-works)
3. [Requirements](#requirements)
4. [First-Time Setup (Step-by-Step)](#first-time-setup-step-by-step)
5. [Configuration & Parameters](#configuration--parameters)
6. [Usage Examples](#usage-examples)
7. [System Tray Controls](#system-tray-controls)
8. [Managing Your Video Folder](#managing-your-video-folder)
9. [Logs & Diagnostics](#logs--diagnostics)
10. [Windows 10 & 11 Notes](#windows-10--11-notes)
11. [Troubleshooting](#troubleshooting)

---

## Files Included

Place all three files in the same directory (for example, `C:\VODs\`):

| File | Purpose |
| :--- | :--- |
| `stream_vods.ps1` | Main PowerShell script handling folder scanning, FFmpeg normalization, GPU pinning, logging, and the Windows System Tray UI. |
| `Start_VOD_Stream.bat` | One-click launcher that prompts for an optional starting video and launches `stream_vods.ps1` hidden in the system tray. |
| `README.md` | Full documentation, setup guide, and usage examples. |

---

## How It Works

Instead of relying on FFmpeg's `concat` demuxer (which frequently crashes when files have mismatched codecs, resolutions, frame rates, or audio layouts), `stream_vods.ps1` streams each video file sequentially in its own FFmpeg process:

1. **Folder Scan:** At the start of every loop pass, the script scans `-VodFolder` for supported video extensions (`.mp4`, `.mkv`, `.mov`, `.flv`, `.ts`, `.webm`) and sorts them alphabetically (or shuffles them if `-Shuffle` is enabled).
2. **Optional Start Point:** If `-StartVideo` was provided—or selected from the **Jump to Video** tray menu—the playlist rotates so the matching file plays first, followed by the remaining files in order.
3. **Audio Check:** Before launching FFmpeg, `ffprobe` checks whether the file contains an audio stream. If no audio track is found, a synthetic stereo silent track (`anullsrc`) is injected automatically so the RTMP/FLV stream remains compliant.
4. **Dynamic Normalization:** Video is scaled to fit inside `-Width` × `-Height` while preserving aspect ratio (adding black letterboxing/pillarboxing if needed), converted to `-Fps`, and encoded in `yuv420p` using `h264_nvenc` on the chosen `-GpuIndex`.
5. **Continuous Loop:** Once the last file finishes, the script re-scans the folder and begins a new pass. Newly added files are picked up automatically on the next loop.

---

## Requirements

- **Operating System:** Windows 10 or Windows 11
- **PowerShell:** Windows PowerShell 5.1 (built into Windows) or PowerShell 7+
- **FFmpeg & ffprobe:** Both binaries must be installed and available on your system `PATH`
- **GPU:** An NVIDIA GPU and driver supporting `h264_nvenc` for the `-GpuIndex` you select

---

## First-Time Setup (Step-by-Step)

### Step 1: Verify FFmpeg and ffprobe are installed
Open Command Prompt or PowerShell and run:

```powershell
ffmpeg -version
ffprobe -version
```

If either command returns *"not recognized"*, install FFmpeg (for example, via `winget install Gyan.FFmpeg` or a manual download), add its `bin` folder to your Windows **PATH** environment variable, and open a new terminal window.

### Step 2: Check your GPU Index
If your PC has more than one NVIDIA GPU, run:

```powershell
nvidia-smi
```

Look at the left-hand index column (`0`, `1`, etc.) to confirm which number corresponds to the GPU you want to use for encoding. Note that CUDA/NVENC indexing does not always match the GPU numbering shown in Windows Task Manager.

### Step 3: Place the files and configure defaults
1. Put `stream_vods.ps1`, `Start_VOD_Stream.bat`, and `README.md` into `C:\VODs\` (or any folder you prefer).
2. Right-click `stream_vods.ps1` and open it in a text editor (Notepad, VS Code, etc.).
3. Locate the `param(...)` block and update the default values for your environment:

```powershell
[string]$VodFolder   = "C:\VODs"
[string]$StreamUrl   = "rtmp://live.twitch.tv/app/YOUR_STREAM_KEY"
[int]$GpuIndex       = 0
```

4. Save the file.

### Step 4: Test the stream
Before running hidden in the background, run it once from an open PowerShell window to confirm everything connects cleanly:

```powershell
cd "C:\VODs"
.\stream_vods.ps1
```

Watch the console output for `Streaming: example_video_01.mp4 (Audio: True)` and verify on your streaming platform that video and audio arrive smoothly. Press `Ctrl+C` or use the tray icon's **Exit & Stop Stream** option when done testing.

---

## Configuration & Parameters

All settings can be edited directly as defaults inside `stream_vods.ps1` or overridden at launch time via command-line parameters:

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `-VodFolder` | `string` | `C:\VODs` | Directory scanned on every pass for `.mp4`, `.mkv`, `.mov`, `.flv`, `.ts`, `.webm`. |
| `-StreamUrl` | `string` | `rtmp://live.twitch.tv/app/YOUR_STREAM_KEY` | Full RTMP destination URL including your stream key. |
| `-GpuIndex` | `int` | `0` | Zero-based NVIDIA GPU index from `nvidia-smi`. |
| `-Width` | `int` | `1920` | Output video width in pixels. |
| `-Height` | `int` | `1080` | Output video height in pixels. |
| `-Fps` | `int` | `60` | Output frame rate. Keyframe interval (`-g`) is automatically set to `Fps * 2` (2 seconds). |
| `-Bitrate` | `string` | `4500k` | Target CBR video bitrate (buffer size is computed as `2x`). |
| `-Preset` | `string` | `p4` | NVENC encoding preset (`p1` fastest to `p7` highest quality). |
| `-StartVideo` | `string` | `""` | Optional filename or partial substring to start playback from on the first pass. |
| `-Shuffle` | `switch` | `$false` | Randomizes playback order at the start of every folder pass. |
| `-StartHidden` | `switch` | `$false` | Hides the console window immediately upon launch and runs from the system tray. |

You can also view the built-in PowerShell documentation at any time:

```powershell
Get-Help .\stream_vods.ps1 -Full
```

---

## Usage Examples

### 1. One-click launch with the `.bat` file (Recommended)
Double-click `Start_VOD_Stream.bat`. A prompt will appear:

```text
Start with which video (partial name, or press Enter for first):
```

- **Press Enter** (leave blank) to start from the first file in alphabetical order (or a random file if `-Shuffle` is enabled).
- **Type a partial filename**, such as `part_03` or `video_05`, and press **Enter** to jump straight to the first matching file (e.g., `series_part_03.mp4`). The queue continues sequentially from there.

After you press Enter, the launcher closes and the streamer runs quietly in the Windows System Tray.

### 2. Basic PowerShell launch with a custom folder

```powershell
.\stream_vods.ps1 -VodFolder "C:\VODs"
```

### 3. Secondary GPU at 1080p60, 6000 kbps CBR

```powershell
.\stream_vods.ps1 -VodFolder "C:\VODs" -GpuIndex 1 -Width 1920 -Height 1080 -Fps 60 -Bitrate "6000k" -Preset "p4"
```

### 4. Lower-bandwidth 720p30 stream (good for slower uploads or older GPUs)

```powershell
.\stream_vods.ps1 -VodFolder "C:\VODs" -Width 1280 -Height 720 -Fps 30 -Bitrate "3000k" -Preset "p3"
```

### 5. Start at a specific video, shuffled after the first pass

```powershell
.\stream_vods.ps1 -VodFolder "C:\VODs" -StartVideo "video_05" -Shuffle -StartHidden
```

Note: On the first pass, the script rotates the shuffled list so `video_05` plays first. On subsequent passes, it re-shuffles the folder normally.

### 6. Launch hidden via a Windows Desktop Shortcut (skipping the `.bat` prompt)
Create a Windows shortcut with the following **Target**:

```text
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\VODs\stream_vods.ps1" -StartHidden
```

To pass extra flags from a shortcut, append them to the end:

```text
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\VODs\stream_vods.ps1" -VodFolder "C:\VODs" -GpuIndex 1 -Bitrate "6000k" -StartHidden
```

### 7. Stream to a local RTMP relay (e.g., MediaMTX or Nginx-RTMP)

```powershell
.\stream_vods.ps1 -VodFolder "C:\VODs" -StreamUrl "rtmp://127.0.0.1:1935/live/stream" -StartHidden
```

---

## System Tray Controls

Once running, look for the application icon in the Windows System Tray (near the clock).

- **Double-click** the icon to toggle (Show / Hide) the PowerShell console window.
- **Right-click** the icon to open the menu:
  - **Playing: `<filename>`** — Displays the currently streaming video title (truncated to fit Windows tooltip limits).
  - **Show / Hide Console** — Toggles visibility of the hosting PowerShell window.
  - **Skip Current Video** — Immediately stops the current FFmpeg process and advances to the next video in the queue.
  - **Jump to Video** — Dynamically scans `-VodFolder` and lists every supported video file. Clicking any file stops the current stream, starts that video immediately, and continues from there.
  - **Open Logs Folder** — Opens `<VodFolder>\logs\` in Windows File Explorer.
  - **Exit & Stop Stream** — Terminates the active FFmpeg process, removes the tray icon, and exits cleanly.

---

## Managing Your Video Folder

- **Ordering:** Use zero-padded prefixes in your filenames so alphabetical sorting plays them in the intended order:
  - Good: `01_intro.mp4`, `02_main_session.mkv`, `03_outro.mp4`
  - Problematic: `1_intro.mp4`, `2_main_session.mkv`, `10_finale.mp4` (`10_` will sort before `2_`)
- **Adding new videos while live:** You can drop new files into `-VodFolder` while the script is running. They will appear immediately inside the **Jump to Video** tray submenu and will be included automatically on the next loop pass.
- **Deleting or renaming files:** Avoid deleting or renaming the *currently playing* file while FFmpeg has it open.

---

## Logs & Diagnostics

All logs are saved inside `<VodFolder>\logs\` in UTF-8 format and rotated daily:

- `stream_YYYY-MM-DD.log` — High-level script events (startup settings, which file started playing, silent audio injections, skips, jumps, and exit codes).
- `ffmpeg_YYYY-MM-DD.log` — FFmpeg warnings and errors only (`-nostats -loglevel warning`) to prevent massive multi-gigabyte log files during 24/7 operation.

If a video fails to stream or crashes FFmpeg, check the latest entry in `ffmpeg_YYYY-MM-DD.log` to see the exact error message.

---

## Windows 10 & 11 Notes

- **Hidden Tray Icon:** On both Windows 10 and Windows 11, newly created tray icons are usually placed inside the `^` overflow chevron next to the clock. Drag the icon onto the taskbar (or enable it under **Taskbar Settings → Other system tray icons**) to keep it permanently visible.
- **Windows 11 Terminal:** When launched via `Start_VOD_Stream.bat` or `-WindowStyle Hidden`, Windows 11 may briefly flash a terminal host before hiding. The script continues running cleanly in the background.
- **Seamless Transitions:** Because each file starts its own FFmpeg process, RTMP destinations typically show a brief (~1–2 second) buffer or reconnect between videos. If you want gapless transitions with mixed files, point `-StreamUrl` at a local RTMP relay (such as MediaMTX or Nginx-RTMP) or pre-normalize your VOD library to identical codecs and frame rates.

---

## Troubleshooting

- **`ERROR: 'ffmpeg' was not found in PATH`**
  FFmpeg is not installed or its `bin` directory is missing from your Windows `PATH`. Verify with `ffmpeg -version` in a new terminal window.
- **`ERROR: VodFolder '...' does not exist`**
  Check the `-VodFolder` path in `stream_vods.ps1` or your launch command for typos.
- **Black screen or no video reaching the platform**
  Double-check `$StreamUrl` (including your stream key) and confirm your `-GpuIndex` matches a valid NVIDIA GPU in `nvidia-smi`. Check `logs\ffmpeg_YYYY-MM-DD.log` for NVENC errors (such as driver mismatch or unsupported encoder preset).
- **Stream stutters or buffers continuously**
  Try lowering `-Bitrate` (e.g., from `6000k` to `4500k`), lowering `-Preset` (e.g., from `p4` to `p3` or `p2`), or reducing output resolution/frame rate to `1280x720` at `30` FPS.
- **`StartVideo match '...' not found`**
  Make sure the text you typed matches part of an actual filename in `-VodFolder` and has a supported extension (`.mp4`, `.mkv`, `.mov`, `.flv`, `.ts`, `.webm`). The match is not case-sensitive.
- **FFmpeg keeps running after killing PowerShell manually**
  Always exit using **Exit & Stop Stream** in the tray menu (or `Ctrl+C` in a visible console) so the `finally` cleanup block can close FFmpeg. If PowerShell was force-closed via Task Manager, end the leftover `ffmpeg.exe` process in Task Manager.
