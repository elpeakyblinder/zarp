# Zarp Shell Integration for Zsh (macOS / Linux)
# - Per-project Up-Arrow history preloaded from ~/.config/zarp/history.tsv
# - Prefix-filtered Up/Down arrow history + fast word/line editing
# - OSC 7 (CWD) & OSC 133 (prompt/command lifecycle for Zarp inline autocomplete)

# Never exported: a Zarp started from a tab of Zarp must load this file in its own tabs.
[[ -n "${__zarp_loaded:-}" ]] && return 0
typeset -g +x __zarp_loaded=1
unset ZARP_SHELL_INTEGRATION_LOADED # exported by versions up to 0.4.13

# The user's aliases must not change the functions below. Restored at the end of the file.
typeset -g +x __zarp_aliases=0
[[ -o aliases ]] && __zarp_aliases=1
unsetopt aliases

# Session secret from Zarp. Kept in a shell variable and removed from the environment, so
# the programs this shell starts cannot read it. It proves that a command came from here.
typeset -g +x __zarp_nonce="${__zarp_nonce:-${ZARP_NONCE:-}}"
unset ZARP_NONCE

typeset -g +x __zarp_dir="$HOME/.config/zarp"
[[ -n "${ZARP_ZSH_INTEGRATION:-}" ]] && __zarp_dir="${ZARP_ZSH_INTEGRATION:h}"
unset ZARP_ZSH_INTEGRATION

# Zarp stores commands of up to this many bytes (history.max_cmd_len).
typeset -g +x -i __zarp_max_cmd=1024
typeset -g +x -i __zarp_cmd_running=0

# SHARE_HISTORY and INC_APPEND_HISTORY_TIME write each command already, and exclude this option.
[[ -o sharehistory || -o incappendhistorytime ]] || setopt INC_APPEND_HISTORY
setopt HIST_IGNORE_DUPS HIST_IGNORE_SPACE

# Common macOS/Linux user & Homebrew tool folders: a GUI-launched Zarp.app starts with a
# minimal /usr/bin:/bin PATH, and an installer (claude, brew, pnpm, deno, bun, uv) can create
# one of them while the tab is open. Each is added once, so a folder that the user takes out
# of PATH stays out.
typeset -gA +x __zarp_path_done
__zarp_sync_std_paths() {
    emulate -L zsh
    local dir
    for dir in \
        /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin \
        "$HOME/.local/bin" "$HOME/Library/pnpm" \
        "$HOME/.bun/bin" "$HOME/.deno/bin" "$HOME/.cargo/bin" "$HOME/go/bin"; do
        (( ${+__zarp_path_done[$dir]} )) && continue
        [[ -d "$dir" ]] || continue
        __zarp_path_done[$dir]=1
        [[ ":$PATH:" == *":$dir:"* ]] && continue
        # In PATH before the startup files ran and gone after them: the user removed it.
        [[ ":${__zarp_start_path:-}:" == *":$dir:"* ]] && continue
        export PATH="$dir:$PATH"
    done
}

# Binds the keys of Zarp, only where the key still does what zsh or the system gave it. A
# binding of the user or of a plugin (fzf, atuin, history-substring-search) stays.
__zarp_bind_keys() {
    emulate -L zsh
    local widget
    for widget in up-line-or-beginning-search down-line-or-beginning-search; do
        (( ${+widgets[$widget]} )) && continue
        autoload -Uz "$widget"
        zle -N "$widget"
    done

    # Each line of the list is a quoted key and its widget: "^[[A" up-line-or-history
    local -A bound
    local line spec key current
    for line in "${(@f)$(bindkey)}"; do
        key="${${line%\" *}#\"}"
        bound[$key]="${line##* }"
    done

    # Key, widget, and the widgets it may replace.
    local -a parts
    for spec in \
        '^[[A up-line-or-beginning-search up-line-or-history up-line-or-search' \
        '^[OA up-line-or-beginning-search up-line-or-history up-line-or-search' \
        '^[[B down-line-or-beginning-search down-line-or-history down-line-or-search' \
        '^[OB down-line-or-beginning-search down-line-or-history down-line-or-search' \
        '^W backward-kill-word vi-backward-kill-word' \
        '^U kill-whole-line vi-kill-line' \
        '^[[3;5~ kill-word' \
        '^[[1;5D backward-word' \
        '^[[1;5C forward-word'; do
        parts=("${(@s: :)spec}")
        current="${bound[${parts[1]}]:-undefined-key}"
        [[ "$current" == undefined-key ]] || (( ${parts[(ib:3:e)$current]} <= ${#parts} )) || continue
        bindkey -- "${parts[1]}" "${parts[2]}"
    done
}

# Pre-seeds this session's Up-Arrow history with the commands of THIS project directory. They
# go to the memory of this shell only: the history file of the user does not get them again.
__zarp_preload_history() {
    emulate -L zsh -o extendedglob
    local file="$__zarp_dir/history.tsv"
    [[ -r "$file" ]] || return 0
    # A row is: time, uses, folder, command. The last used command comes last.
    local tab=$'\t' row
    local -a rows
    rows=("${(@f)$(<"$file")}")
    rows=(${(M)rows:#[0-9]##${~tab}[0-9]##${~tab}${(b)PWD}${~tab}*})
    (( ${#rows} )) || return 0
    (( ${#rows} > 200 )) && rows=("${(@)rows[-200,-1]}")
    for row in "${(@)rows}"; do
        print -rs -- "${row#*${tab}*${tab}*${tab}}"
    done
    # Writing "the new entries" to a file that is thrown away marks them as saved.
    fc -AI =(:)
}

# Up to 0.4.13 the commands typed in Zarp went to a history file of its own, because macOS puts
# HISTFILE in ZDOTDIR and Zarp points that at its folder. This moves them, once, to the file
# of the user. Returns 0 when that file changed.
#
# Nothing can be lost: the file of the user only grows at its end, under the lock that zsh
# itself uses, and after a copy of it was made. The old file is renamed, never deleted. A run
# that stops halfway repeats: a command that is there already is not added again.
__zarp_adopt_history() {
    emulate -L zsh
    local old="$__zarp_dir/zsh/.zsh_history"
    [[ -f "$old" && -s "$old" && ! -L "$old" ]] || return 1
    [[ -n "${HISTFILE:-}" && "${HISTFILE:A}" != "${old:A}" ]] || return 1
    (( ${SAVEHIST:-0} > 0 )) || return 1
    (
        umask 077
        local lock="$HISTFILE.LOCK" new="$__zarp_dir/zsh/merge.$$"
        local stamp="${(%):-%D{%Y%m%d-%H%M%S\}}"
        local user="$HISTFILE"
        # Another tab does it now, or a shell writes its history: the next tab tries again.
        ln -s "/pid-$$/host-${HOST:-localhost}" "$lock" 2>/dev/null || exit 1
        {
            [[ -s "$old" ]] || exit 1
            if [[ -e "$user" ]]; then
                cp -- "$user" "$__zarp_dir/zsh/user_history.$stamp.bak" || exit 1
            else
                user=/dev/null
            fi
            # An entry is one line, or several when all but the last end in a backslash. With
            # EXTENDED_HISTORY it starts with ": <time>:<seconds>;", kept as it is. Repeated
            # commands count once, at their last use. zsh cuts a file of more than SAVEHIST
            # entries at its start, so in a full file they take at most half of the room.
            LC_ALL=C awk '
                function take(    text) {
                    text = entry
                    sub(/^: [0-9]+:[0-9]+;/, "", text)
                    if (which == "user") { users++; seen[text] = 1; return }
                    if (text == "" || (text in seen)) return
                    n++; block[n] = entry; key[n] = text; last[text] = n
                }
                which != before { before = which; open = 0 }
                {
                    entry = open ? entry "\n" $0 : $0
                    open = ($0 ~ /\\$/)
                    if (!open) take()
                }
                END {
                    room = max - users
                    if (room < int(max / 2)) room = int(max / 2)
                    for (i = n; i > 0 && room > 0; i--)
                        if (last[key[i]] == i) { keep[i] = 1; room-- }
                    for (i = 1; i <= n; i++) if (keep[i]) print block[i]
                }
            ' max="$SAVEHIST" which=user "$user" which=zarp "$old" >"$new" || exit 1
            if [[ -s "$new" ]]; then
                # A last line without its end would swallow the first entry.
                if [[ -s "$HISTFILE" && -n "$(tail -c 1 -- "$HISTFILE")" ]]; then
                    print >>"$HISTFILE" || exit 1
                fi
                cat -- "$new" >>"$HISTFILE" || exit 1
            fi
            mv -- "$old" "$__zarp_dir/zsh/zarp_history.$stamp.merged"
        } always {
            rm -f -- "$new" "$lock"
        }
    ) 2>/dev/null
}

# zsh reads HISTFILE after the startup files, so the history waits for the first prompt.
__zarp_first_prompt() {
    add-zsh-hook -d precmd __zarp_first_prompt
    __zarp_adopt_history && fc -RI "$HISTFILE"
    __zarp_preload_history
}

# Percent-encodes a path for OSC 7, byte by byte. The result is in REPLY.
__zarp_encode_path() {
    emulate -L zsh -o extendedglob -o no_multibyte
    local LC_ALL=C
    local MATCH MBEGIN MEND
    typeset -g REPLY="${1//(#m)[^a-zA-Z0-9\/._~+@,:-]/%${(l:2::0:)$(( [##16] #MATCH ))}}"
}

__zarp_preexec() {
    emulate -L zsh
    __zarp_cmd_running=1
    local cmd="$1"
    builtin printf '\e]2;%s\a' "${${cmd[1,240]}//[[:cntrl:]]/ }"
    # Zarp can run a stored command again, so it gets the exact command or nothing: not a cut
    # one, and not one of several lines. A space in front keeps a command out of history.
    if [[ -n "$__zarp_nonce" && -n "$cmd" && "$cmd" != [[:space:]]* && "$cmd" != *[[:cntrl:]]* ]]; then
        setopt no_multibyte # counts bytes
        if (( ${#cmd} <= __zarp_max_cmd )); then
            builtin printf '\e]9;__zarp_cmd__:%s:%s\a' "$__zarp_nonce" "$cmd"
        fi
    fi
    builtin printf '\e]133;C\a'
}

# Puts the marks of Zarp in PROMPT. Returns 0 when PROMPT changed.
__zarp_mark_prompt() {
    [[ -o promptpercent ]] || return 1
    emulate -L zsh
    [[ "$PROMPT" == *"$__zarp_prompt_start"* && "$PROMPT" == *"$__zarp_prompt_end"* ]] && return 1
    [[ "$PROMPT" == *"$__zarp_prompt_start"* ]] || PROMPT="${__zarp_prompt_start}${PROMPT}"
    [[ "$PROMPT" == *"$__zarp_prompt_end"* ]] || PROMPT="${PROMPT}${__zarp_prompt_end}"
    return 0
}

# powerlevel10k always keeps its own precmd last and sets PROMPT there, without the marks.
__zarp_line_init() {
    [[ "${CONTEXT:-}" == start ]] || return 0
    __zarp_mark_prompt && zle reset-prompt
    return 0
}

__zarp_precmd() {
    local exit_code=$? REPLY
    # On every prompt: themes (oh-my-zsh, starship) can rebuild PROMPT each time.
    __zarp_mark_prompt || :
    emulate -L zsh
    if (( __zarp_cmd_running )); then
        builtin printf '\e]133;D;%d\a' "$exit_code"
        __zarp_cmd_running=0
        # Pick up newly installed tools automatically without restarting Zarp:
        __zarp_sync_std_paths
        rehash 2>/dev/null
    fi
    __zarp_encode_path "$PWD"
    builtin printf '\e]7;file://localhost%s\a' "$REPLY"
    builtin printf '\e]9;__zarp_venv__:%s\a' "${${VIRTUAL_ENV:-}:t}"
    builtin printf '\e]133;A\a'
    return 0
}

# $'...' turns \e and \a into real control bytes; inside "..." zsh keeps them as literal text.
# %{ %} marks them zero-width.
# OSC 133;P (a prompt starts here). zsh draws the prompt again after a resize, without precmd:
# without this mark the prompt would count as typed text.
typeset -g +x __zarp_prompt_start=$'%{\e]133;P;k=i\a%}'
# OSC 133;B (end of prompt).
typeset -g +x __zarp_prompt_end=$'%{\e]133;B\a%}'

__zarp_sync_std_paths
__zarp_bind_keys

autoload -Uz add-zsh-hook
add-zsh-hook preexec __zarp_preexec
add-zsh-hook precmd __zarp_first_prompt
add-zsh-hook precmd __zarp_precmd
autoload -Uz add-zle-hook-widget
add-zle-hook-widget line-init __zarp_line_init 2>/dev/null

(( __zarp_aliases )) && setopt aliases
unset __zarp_aliases
return 0
