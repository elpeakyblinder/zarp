# In a scope of its own: `irm ... | iex` runs this in the shell of the user, whose
# $ErrorActionPreference and variables must stay as they are.
& {
    $ErrorActionPreference = "Stop"
    $Repo = "elpeakyblinder/zarp"
    $InstallDir = Join-Path $env:LOCALAPPDATA "Programs\Zarp"
    $ExePath = Join-Path $InstallDir "zarp.exe"
    $TmpDir = Join-Path $env:TEMP ("zarp-install-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $TmpDir | Out-Null

    try {
        Write-Host "Downloading latest Zarp for Windows x86_64..."
        $TmpZip = Join-Path $TmpDir "zarp-windows-x86_64.zip"
        Invoke-WebRequest -Uri "https://github.com/$Repo/releases/latest/download/zarp-windows-x86_64.zip" -OutFile $TmpZip -UseBasicParsing
        $NewFiles = Join-Path $TmpDir "files"
        Expand-Archive -Path $TmpZip -DestinationPath $NewFiles -Force
        if (-not (Test-Path (Join-Path $NewFiles "zarp.exe"))) { throw "The download has no zarp.exe in it. Nothing was changed." }

        New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
        # Left by an update that was made while Zarp was open.
        Remove-Item (Join-Path $InstallDir "zarp.old-*.exe") -Force -ErrorAction SilentlyContinue

        $Running = @(Get-Process -Name zarp -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $ExePath }).Count -gt 0
        $OldExe = $null
        if ($Running -and (Test-Path $ExePath)) {
            # Windows does not overwrite a program that runs, but it can give it another name.
            $OldExe = Join-Path $InstallDir ("zarp.old-{0}.exe" -f [DateTime]::Now.Ticks)
            Move-Item -Path $ExePath -Destination $OldExe
        }
        try {
            Copy-Item -Path (Join-Path $NewFiles "*") -Destination $InstallDir -Recurse -Force
        } catch {
            if ($OldExe) { Move-Item -Path $OldExe -Destination $ExePath -Force -ErrorAction SilentlyContinue }
            throw
        }
    } finally {
        Remove-Item $TmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }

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
    if ($Running) {
        Write-Host "Zarp is open and still runs the old version. To use the new one, close all Zarp windows and open it again. Programs that run in its tabs will stop."
    } else {
        Start-Process -FilePath $ExePath
    }
}
