$ErrorActionPreference = "Stop"
$Repo = "elpeakyblinder/zarp"
$InstallDir = Join-Path $env:LOCALAPPDATA "Programs\Zarp"
$TmpZip = Join-Path $env:TEMP "zarp-windows-x86_64.zip"

Write-Host "Downloading latest Zarp for Windows x86_64..."
Invoke-WebRequest -Uri "https://github.com/$Repo/releases/latest/download/zarp-windows-x86_64.zip" -OutFile $TmpZip -UseBasicParsing

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
Expand-Archive -Path $TmpZip -DestinationPath $InstallDir -Force
Remove-Item $TmpZip -Force -ErrorAction SilentlyContinue

$ExePath = Join-Path $InstallDir "zarp.exe"

# Create Start Menu shortcut automatically so it appears in Windows Search & can be pinned cleanly
$StartMenu = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\Zarp.lnk"
try {
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($StartMenu)
    $sc.TargetPath = $ExePath
    $sc.WorkingDirectory = $env:USERPROFILE
    $sc.IconLocation = "$ExePath,0"
    $sc.Description = "Zarp Terminal"
    $sc.Save()
} catch {}

Write-Host "Installed Zarp to $ExePath"
Start-Process -FilePath $ExePath
