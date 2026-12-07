export EDITOR='nvim'
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_CACHE_HOME="$HOME/.cache"
export XDG_DATA_HOME="$HOME/.local/share"

export DOTFILES_LOCATION="$HOME/dotfiles"

export LESSHISTFILE="-"

# cache init scripts; regenerate when the binary is upgraded
_cached_eval() {
  local bin=${commands[$1]} f="$XDG_CACHE_HOME/zsh/$1-init.zsh"
  if [[ ! -s $f || $bin -nt $f ]]; then
    mkdir -p ${f:h} && "$@" >| $f
  fi
  source $f
}

_cached_eval direnv hook zsh

export PATH="$HOME/go/bin:$PATH"
export HISTFILE="$XDG_CONFIG_HOME/zsh/.zsh_history"
export HISTSIZE=999999999
export SAVEHIST=$HISTSIZE
setopt share_history          # share across all running shells
setopt inc_append_history     # append each command immediately
setopt hist_ignore_all_dups   # don’t record duplicates

_cached_eval starship init zsh

# load zsh config snippets
for f in $XDG_CONFIG_HOME/zsh/*.zsh; do
  source $f
done

# set to beam cursor before each prompt
precmd_set_beam_cursor() { print -n "\e[6 q" }
precmd_functions+=(precmd_set_beam_cursor)

bindkey -e

# “history-search” on up/down
autoload -U compinit && compinit -C
autoload -U up-line-or-beginning-search
autoload -U down-line-or-beginning-search
zle -N up-line-or-beginning-search
zle -N down-line-or-beginning-search
bindkey '^[[A' up-line-or-beginning-search
bindkey '^[[B' down-line-or-beginning-search
# bindkey "${terminfo[kcuu1]}" up-line-or-beginning-search
# bindkey "${terminfo[kcud1]}" down-line-or-beginning-search

# fix delete char for tmux and zellij
bindkey '^?' backward-delete-char
bindkey '^H' backward-delete-char

# fc
autoload edit-command-line
zle -N edit-command-line
bindkey "^X^E" edit-command-line

# local
if [[ -r "$HOME/.zsh_local" ]]; then
  source "$HOME/.zsh_local"
fi
export PATH="$HOME/bin:$PATH"

export PATH="$HOME/.local/bin:$PATH"
