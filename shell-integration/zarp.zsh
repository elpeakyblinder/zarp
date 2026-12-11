# Zarp Shell Integration for Zsh (macOS / Linux)
# - Per-project Up-Arrow history preloaded from ~/.config/zarp/history.tsv
# - Prefix-filtered Up/Down arrow history + fast word/line editing
# - OSC 7 (CWD) & OSC 133 (prompt/command lifecycle for Zarp inline autocomplete)

[[ -n "$ZARP_SHELL_INTEGRATION_LOADED" ]] && return
export ZARP_SHELL_INTEGRATION_LOADED=1

# Session secret from Zarp. Kept in a shell variable and removed from the environment, so
# the programs this shell starts cannot read it. It proves that a command came from here.
__zarp_nonce="${ZARP_NONCE:-}"
unset ZARP_NONCE

setopt INC_APPEND_HISTORY HIST_IGNORE_DUPS HIST_IGNORE_SPACE
zmodload -F zsh/stat b:zstat 2>/dev/null

# Ensure common macOS/Linux user & Homebrew tool directories are in PATH immediately
# (GUI-launched Zarp.app on macOS starts with minimal /usr/bin:/bin PATH, and newly
# installed tools like claude, brew, pnpm, deno, bun, uv should work without restarting Zarp).
__zarp_sync_std_paths() {
    local _zd
    for _zd in \
        /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin \
        "$HOME/.local/bin" "$HOME/Library/pnpm" \
        "$HOME/.bun/bin" "$HOME/.deno/bin" "$HOME/.cargo/bin" "$HOME/go/bin"; do
        [[ -d "$_zd" && ":$PATH:" != *":$_zd:"* ]] && export PATH="$_zd:$PATH"
    done
}
__zarp_sync_std_paths

__zarp_rc_sig() {
    local _s="" _f _m
    for _f in "$HOME/.zprofile" "$HOME/.zshrc" "$HOME/.zshenv"; do
        if [[ -f "$_f" ]]; then
            zstat -A _m +mtime "$_f" 2>/dev/null && _s+="${_m[1]}:"
        fi
    done
    REPLY="$_s"
}
__zarp_rc_sig
__zarp_last_rc_sig="$REPLY"

autoload -Uz up-line-or-beginning-search down-line-or-beginning-search
zle -N up-line-or-beginning-search
zle -N down-line-or-beginning-search

bindkey '^[[A' up-line-or-beginning-search
bindkey '^[[B' down-line-or-beginning-search
bindkey '^[OA' up-line-or-beginning-search
bindkey '^[OB' down-line-or-beginning-search
bindkey '^W' backward-kill-word
bindkey '^[[3;5~' kill-word
bindkey '^[[1;5D' backward-word
bindkey '^[[1;5C' forward-word
bindkey '^U' kill-whole-line

# Pre-seed this session's Up-Arrow history with recent commands from THIS project directory
if [[ -f "$HOME/.config/zarp/history.tsv" ]]; then
    while IFS=$'\t' read -r _ts _cnt _cwd _cmd; do
        if [[ "$_cwd" == "$PWD" && -n "$_cmd" ]]; then
            print -s -- "$_cmd"
        fi
    done < <(tail -n 500 "$HOME/.config/zarp/history.tsv")
fi

__zarp_cmd_running=0

__zarp_preexec() {
    __zarp_cmd_running=1
    local cmd="${1[1,240]}"
    printf '\e]2;%s\a' "$cmd"
    [[ -n "$__zarp_nonce" ]] && printf '\e]9;__zarp_cmd__:%s:%s\a' "$__zarp_nonce" "${cmd//[[:cntrl:]]/ }"
    printf '\e]133;C\a'
}

__zarp_precmd() {
    local exit_code=$?
    if (( __zarp_cmd_running )); then
        printf '\e]133;D;%d\a' "$exit_code"
        __zarp_cmd_running=0
        # Pick up newly installed tools automatically without restarting Zarp:
        __zarp_sync_std_paths
        __zarp_rc_sig
        if [[ "$REPLY" != "$__zarp_last_rc_sig" ]]; then
            __zarp_last_rc_sig="$REPLY"
            [[ -f "$HOME/.zprofile" ]] && source "$HOME/.zprofile" 2>/dev/null
            [[ -f "$HOME/.zshrc" ]] && source "$HOME/.zshrc" 2>/dev/null
            __zarp_sync_std_paths
        fi
        rehash 2>/dev/null
    fi
    printf '\e]7;file://%s%s\a' "${HOST:-localhost}" "$PWD"
    local _zv=""
    [[ -n "$VIRTUAL_ENV" ]] && _zv="${VIRTUAL_ENV:t}"
    printf '\e]9;__zarp_venv__:%s\a' "$_zv"
    printf '\e]133;A\a'
    # Re-add the end-of-prompt mark on every prompt: themes (oh-my-zsh, starship,
    # p10k) can rebuild PROMPT each time and drop it.
    [[ "$PROMPT" == *"$__zarp_prompt_end"* ]] || PROMPT="${PROMPT}${__zarp_prompt_end}"
}

# OSC 133;B (end of prompt). $'...' turns \e and \a into real control bytes;
# inside "..." zsh keeps them as literal text. %{ %} marks it zero-width.
__zarp_prompt_end=$'%{\e]133;B\a%}'

autoload -Uz add-zsh-hook
add-zsh-hook preexec __zarp_preexec
add-zsh-hook precmd __zarp_precmd
