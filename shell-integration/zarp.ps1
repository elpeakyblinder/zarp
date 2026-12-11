# Zarp Shell Integration for PowerShell (Windows)
# - Per-project persistent command history loaded into Up-Arrow on startup
# - Prefix-filtered Up/Down arrow history + Tab MenuComplete
# - Modern editor-like shortcuts (Ctrl+A select all, Ctrl+Backspace/Delete word kill, Ctrl+Left/Right)
# - OSC 7 (CWD) & OSC 133 (prompt/command lifecycle for Zarp inline autocomplete & status)

if ($env:ZARP_SHELL_INTEGRATION_LOADED -eq "1") { return }
$env:ZARP_SHELL_INTEGRATION_LOADED = "1"

# Session secret from Zarp. Kept in a variable and removed from the environment, so the
# programs this shell starts cannot read it. It proves that a command came from here.
$script:__zarp_nonce = $env:ZARP_NONCE
Remove-Item Env:\ZARP_NONCE -ErrorAction SilentlyContinue

$script:__zarp_esc = [char]27
$script:__zarp_bel = [char]7
$script:__zarp_has_ran = $false
$script:__zarp_orig_prompt = $function:prompt

function script:__zarp_emit_osc7 {
    $loc = (Get-Location).ProviderPath
    if ($loc) {
        $uriPath = $loc -replace '\\', '/'
        [Console]::Write("$($script:__zarp_esc)]7;file://localhost/$uriPath$($script:__zarp_bel)")
    }
}

if (Get-Module -Name PSReadLine -ErrorAction SilentlyContinue) {
    try {
        Set-PSReadLineOption -EditMode Windows -ErrorAction SilentlyContinue
        Set-PSReadLineOption -HistorySaveStyle SaveIncrementally -ErrorAction SilentlyContinue
        Set-PSReadLineOption -HistoryNoDuplicates -ErrorAction SilentlyContinue
        Set-PSReadLineOption -HistorySearchCursorMovesToEnd -ErrorAction SilentlyContinue

        # Prefix-filtered Up/Down arrow history + MenuComplete on Tab
        Set-PSReadLineKeyHandler -Key UpArrow -Function HistorySearchBackward -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Key DownArrow -Function HistorySearchForward -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Key Tab -Function MenuComplete -ErrorAction SilentlyContinue

        # Editor-like fast editing
        Set-PSReadLineKeyHandler -Chord 'Ctrl+a' -Function SelectAll -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Chord 'Ctrl+w' -Function BackwardKillWord -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Chord 'Ctrl+Backspace' -Function BackwardKillWord -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Chord 'Ctrl+Delete' -Function KillWord -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Chord 'Ctrl+u' -Function RevertLine -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Chord 'Ctrl+LeftArrow' -Function BackwardWord -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Chord 'Ctrl+RightArrow' -Function ForwardWord -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Chord 'Shift+LeftArrow' -Function SelectBackwardChar -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Chord 'Shift+RightArrow' -Function SelectForwardChar -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Chord 'Ctrl+Shift+LeftArrow' -Function SelectBackwardWord -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Chord 'Ctrl+Shift+RightArrow' -Function SelectForwardWord -ErrorAction SilentlyContinue

        # Pre-seed this pane's Up-Arrow history with recent commands from THIS project folder!
        $histFile = Join-Path $env:APPDATA "zarp\history.tsv"
        $curDir = ((Get-Location).ProviderPath).TrimEnd('\')
        if ((Test-Path $histFile) -and $curDir) {
            $projCmds = [System.Collections.Generic.List[object]]::new()
            foreach ($line in [System.IO.File]::ReadLines($histFile)) {
                $parts = $line.Split("`t", 4)
                if ($parts.Length -eq 4 -and $parts[2].TrimEnd('\').Equals($curDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $ts = 0L; [void][long]::TryParse($parts[0], [ref]$ts)
                    $projCmds.Add(@{ ts = $ts; cmd = $parts[3] })
                }
            }
            if ($projCmds.Count -gt 0) {
                $sorted = $projCmds | Sort-Object { $_.ts } | Select-Object -Last 60
                foreach ($item in $sorted) {
                    [Microsoft.PowerShell.PSConsoleReadLine]::AddToHistory($item.cmd)
                }
            }
        }
    } catch {}

    Set-PSReadLineKeyHandler -Key Enter -ScriptBlock {
        $line = $null
        $cursor = $null
        [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
        if ($line -and $line.Trim().Length -gt 0) {
            $cmdText = $line.Trim()
            if ($cmdText.Length -gt 240) { $cmdText = $cmdText.Substring(0, 240) }
            [Console]::Write("$([char]27)]2;$cmdText$([char]7)")
            if ($script:__zarp_nonce) {
                $safeCmd = $cmdText -replace '[\x00-\x1f\x7f]', ' '
                [Console]::Write("$([char]27)]9;__zarp_cmd__:$($script:__zarp_nonce):$safeCmd$([char]7)")
            }
            [Console]::Write("$([char]27)]133;C$([char]7)")
            $script:__zarp_has_ran = $true
        }
        [Microsoft.PowerShell.PSConsoleReadLine]::AcceptLine()
    }
}

function script:__zarp_refresh_path {
    try {
        $cur = ($env:Path -split ';') | Where-Object { $_ }
        $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($p in $cur) { [void]$set.Add($p.TrimEnd('\')) }
        $added = $false
        foreach ($scope in @("User", "Machine")) {
            $raw = [Environment]::GetEnvironmentVariable("Path", $scope)
            if (-not $raw) { continue }
            foreach ($p in ($raw -split ';')) {
                $tp = $p.Trim()
                if ($tp -and $set.Add($tp.TrimEnd('\'))) {
                    $env:Path = "$env:Path;$tp"
                    $added = $true
                }
            }
        }
    } catch {}
}
__zarp_refresh_path

function global:prompt {
    $lastSuccess = $?
    $exitCode = if ($lastSuccess) { 0 } elseif ($LASTEXITCODE) { $LASTEXITCODE } else { 1 }

    if ($script:__zarp_has_ran) {
        [Console]::Write("$($script:__zarp_esc)]133;D;$exitCode$($script:__zarp_bel)")
        $script:__zarp_has_ran = $false
        __zarp_refresh_path
    }

    __zarp_emit_osc7
    $venvLeaf = if ($env:VIRTUAL_ENV) { Split-Path -Leaf $env:VIRTUAL_ENV } else { "" }
    [Console]::Write("$($script:__zarp_esc)]9;__zarp_venv__:$venvLeaf$($script:__zarp_bel)")

    $out = "$($script:__zarp_esc)]133;A$($script:__zarp_bel)"
    if ($script:__zarp_orig_prompt) {
        $out += (& $script:__zarp_orig_prompt)
    } else {
        $out += "PS $((Get-Location).Path)> "
    }
    $out += "$($script:__zarp_esc)]133;B$($script:__zarp_bel)"
    return $out
}
