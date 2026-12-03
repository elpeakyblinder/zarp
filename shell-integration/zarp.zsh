# Zarp Shell Integration for Zsh (macOS / Linux)
# - Per-project Up-Arrow history preloaded from ~/.config/zarp/history.tsv
# - Prefix-filtered Up/Down arrow history + fast word/line editing
# - OSC 7 (CWD) & OSC 133 (prompt/command lifecycle for Zarp inline autocomplete)

[[ -n "$ZARP_SHELL_INTEGRATION_LOADED" ]] && return
export ZARP_SHELL_INTEGRATION_LOADED=1

setopt INC_APPEND_HISTORY HIST_IGNORE_DUPS HIST_IGNORE_SPACE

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
    printf '\e]133;C\a'
}

__zarp_precmd() {
    local exit_code=$?
    if (( __zarp_cmd_running )); then
        printf '\e]133;D;%d\a' "$exit_code"
        __zarp_cmd_running=0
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
