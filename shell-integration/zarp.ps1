# Zarp Shell Integration for PowerShell (Windows)
# - Per-project persistent command history loaded into Up-Arrow on startup
# - Prefix-filtered Up/Down arrow history + Tab MenuComplete
# - Modern editor-like shortcuts (Ctrl+Backspace/Delete word kill, Ctrl+Left/Right)
# - OSC 7 (CWD) & OSC 133 (prompt/command lifecycle for Zarp inline autocomplete & status)

# Not in the environment: a Zarp started from a tab of Zarp must load this file in its own tabs.
if (Get-Variable -Name __zarp_loaded -Scope Global -ErrorAction Ignore) { return }
$global:__zarp_loaded = $true
Remove-Item Env:\ZARP_SHELL_INTEGRATION_LOADED -ErrorAction Ignore # set by versions up to 0.4.13

# Session secret from Zarp. Kept in a variable and removed from the environment, so the
# programs this shell starts cannot read it. It proves that a command came from here.
$global:__zarp_nonce = $env:ZARP_NONCE
Remove-Item Env:\ZARP_NONCE -ErrorAction Ignore

$global:__zarp_has_ran = $false
$global:__zarp_orig_prompt = $function:prompt
$global:__zarp_orig_readline = $function:PSConsoleHostReadLine
# Zarp stores commands of up to this many bytes (history.max_cmd_len).
$global:__zarp_max_cmd = 1024

function global:__zarp_osc([string]$text) {
    [Console]::Write("$([char]27)]$text$([char]7)")
}

function global:__zarp_emit_osc7 {
    $loc = Get-Location
    if ($loc.Provider.Name -ne 'FileSystem') { return }
    $uriPath = $loc.ProviderPath -replace '\\', '/'
    if (-not $uriPath.StartsWith('/')) { $uriPath = "/$uriPath" }
    $uriPath = [Uri]::EscapeDataString($uriPath) -replace '%2F', '/' -replace '%3A', ':'
    __zarp_osc "7;file://localhost$uriPath"
}

# Runs with each line that PSReadLine accepted, before PowerShell runs it.
function global:__zarp_command_start([string]$line) {
    if ([string]::IsNullOrWhiteSpace($line)) { return }
    $title = $line.Trim()
    if ($title.Length -gt 240) { $title = $title.Substring(0, 240) }
    __zarp_osc "2;$($title -replace '[\x00-\x1f\x7f-\x9f]', ' ')"
    # Zarp can run a stored command again, so it gets the exact command or nothing: not a cut
    # one, not one of several lines, and not one with a character that the code page of the
    # console cannot write. A space in front keeps a command out of history.
    if ($global:__zarp_nonce -and $line -cnotmatch '^\s|[\x00-\x1f\x7f-\x9f]' -and
        [System.Text.Encoding]::UTF8.GetByteCount($line) -le $global:__zarp_max_cmd) {
        $enc = [Console]::OutputEncoding
        if ($enc.GetString($enc.GetBytes($line)) -ceq $line) {
            __zarp_osc "9;__zarp_cmd__:$($global:__zarp_nonce):$line"
        }
    }
    __zarp_osc '133;C'
    $global:__zarp_has_ran = $true
}

# Pre-seeds this pane's Up-Arrow history with recent commands from THIS project folder. They go
# to the memory of this shell only: the history file of PSReadLine does not get them again.
function global:__zarp_preload_history {
    try {
        $histFile = Join-Path (Join-Path $env:APPDATA 'zarp') 'history.tsv'
        $curDir = ((Get-Location).ProviderPath).TrimEnd('\')
        if (-not (Test-Path -LiteralPath $histFile) -or -not $curDir) { return }
        $projCmds = foreach ($row in [System.IO.File]::ReadAllLines($histFile)) {
            $parts = $row.Split([char[]]"`t", 4)
            if ($parts.Length -eq 4 -and $parts[2].TrimEnd('\').Equals($curDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                $parts[3]
            }
        }
        if (-not $projCmds) { return }
        # The last used command comes last in the file.
        $projCmds = @($projCmds | Select-Object -Last 60)

        $rl = [Microsoft.PowerShell.PSConsoleReadLine]
        $opts = $rl::GetOptions()
        if ('Microsoft.PowerShell.AddToHistoryOption' -as [type]) {
            $handler = $opts.AddToHistoryHandler
            try {
                $opts.AddToHistoryHandler = [Func[string, object]] { [Microsoft.PowerShell.AddToHistoryOption]::MemoryOnly }
                foreach ($cmd in $projCmds) { $rl::AddToHistory($cmd) }
            } finally {
                $opts.AddToHistoryHandler = $handler
            }
            return
        }
        # The PSReadLine of Windows PowerShell 5.1 has no commands that stay in memory. Mark them
        # as saved: it writes only what comes after them. SaveAtExit writes all of its memory.
        $style = $opts.HistorySaveStyle
        if ("$style" -eq 'SaveAtExit') { return }
        $flags = [System.Reflection.BindingFlags]'NonPublic, Instance, Static'
        $self = $rl.GetField('_singleton', $flags).GetValue($null)
        if (-not $self -or -not $rl.GetField('_history', $flags).GetValue($self)) { return }
        try {
            $opts.HistorySaveStyle = 'SaveNothing'
            foreach ($cmd in $projCmds) { $rl::AddToHistory($cmd) }
            foreach ($item in ($rl::GetHistoryItems() | Select-Object -Last $projCmds.Count)) {
                $item.GetType().GetField('_saved', $flags).SetValue($item, $true)
            }
        } finally {
            $opts.HistorySaveStyle = $style
        }
    } catch {}
}

if ((Get-Module -Name PSReadLine -ErrorAction Ignore) -and $global:__zarp_orig_readline) {
    try {
        Set-PSReadLineOption -HistorySearchCursorMovesToEnd -ErrorAction Ignore

        # Binds the keys of Zarp, only where the key still has the function that PSReadLine gave
        # it in its Windows mode, or none. A binding of the user or of a module stays, and so do
        # the Emacs and Vi modes.
        $bound = @{}
        foreach ($handler in (Get-PSReadLineKeyHandler -Bound)) { $bound[$handler.Key] = $handler.Function }
        $wanted = @(
            # Prefix-filtered Up/Down arrow history + MenuComplete on Tab
            @('UpArrow', 'HistorySearchBackward', 'PreviousHistory'),
            @('DownArrow', 'HistorySearchForward', 'NextHistory'),
            @('Tab', 'MenuComplete', 'TabCompleteNext'),
            # Editor-like fast editing
            @('Ctrl+w', 'BackwardKillWord', ''),
            @('Ctrl+Backspace', 'BackwardKillWord', ''),
            @('Ctrl+Delete', 'KillWord', ''),
            @('Ctrl+u', 'RevertLine', ''),
            @('Ctrl+RightArrow', 'ForwardWord', 'NextWord'),
            @('Ctrl+Shift+RightArrow', 'SelectForwardWord', 'SelectNextWord')
        )
        foreach ($want in $wanted) {
            if ("$($bound[$want[0]])" -in @('', $want[2])) {
                Set-PSReadLineKeyHandler -Chord $want[0] -Function $want[1] -ErrorAction Ignore
            }
        }

        # PSReadLine reads its history file with the first line, and has no history before that.
        $null = Register-EngineEvent -SourceIdentifier PowerShell.OnIdle -MaxTriggerCount 1 -SupportEvent -Action { __zarp_preload_history }
    } catch {}

    # Around the function that reads a line, so the Enter key keeps its binding and a line that
    # goes on in the next one is not a command yet. Nothing may run before the original: it
    # looks at $?.
    function global:PSConsoleHostReadLine {
        $line = & $global:__zarp_orig_readline
        try { __zarp_command_start $line } catch {}
        return $line
    }
}

# Adds the folders that an installer put in the PATH of the registry while Zarp is open. Each
# is added once, so a folder that the user takes out of $env:Path stays out.
$global:__zarp_path_seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($p in ("$env:ZARP_START_PATH" -split ';')) { [void]$global:__zarp_path_seen.Add($p.Trim().TrimEnd('\')) }
Remove-Item Env:\ZARP_START_PATH -ErrorAction Ignore

function global:__zarp_refresh_path {
    try {
        $current = @("$env:Path" -split ';' | ForEach-Object { $_.Trim().TrimEnd('\') })
        foreach ($scope in 'User', 'Machine') {
            foreach ($p in ("$([Environment]::GetEnvironmentVariable('Path', $scope))" -split ';')) {
                $dir = $p.Trim()
                if (-not $dir -or -not $global:__zarp_path_seen.Add($dir.TrimEnd('\'))) { continue }
                if ($current -notcontains $dir.TrimEnd('\')) { $env:Path = "$env:Path;$dir" }
            }
        }
    } catch {}
}
__zarp_refresh_path

function global:prompt {
    $ok = $?
    Set-StrictMode -Off
    $nativeCode = $global:LASTEXITCODE
    $exitCode = if ($ok) { 0 } elseif ($nativeCode) { $nativeCode } else { 1 }

    if ($global:__zarp_has_ran) {
        __zarp_osc "133;D;$exitCode"
        $global:__zarp_has_ran = $false
        __zarp_refresh_path
    }

    __zarp_emit_osc7
    $venvLeaf = if ($env:VIRTUAL_ENV) { Split-Path -Leaf $env:VIRTUAL_ENV } else { "" }
    __zarp_osc "9;__zarp_venv__:$venvLeaf"

    # The prompt of the user sees the $? and $LASTEXITCODE of the last command. Only a command
    # that fails makes $? false.
    $text = "PS $((Get-Location).Path)> "
    $global:LASTEXITCODE = $nativeCode
    if (-not $ok) { Write-Error 'failed' -ErrorAction Ignore }
    if ($global:__zarp_orig_prompt) { $text = & $global:__zarp_orig_prompt }
    return "$([char]27)]133;A$([char]7)$text$([char]27)]133;B$([char]7)"
}
