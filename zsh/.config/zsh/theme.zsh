export FZF_COMPLETION_TRIGGER="**"

_fzf_base_opts='--height 40% --layout=reverse --border=rounded'
_fzf_dark='--color=bg:#191724,bg+:#26233a,fg:#e0def4,fg+:#e0def4,hl:#c4a7e7,hl+:#c4a7e7,border:#403d52,prompt:#9ccfd8,pointer:#eb6f92,info:#6e6a86,header:#31748f'
_fzf_light='--color=bg:#faf4ed,bg+:#f2e9e1,fg:#575279,fg+:#575279,hl:#907aa9,hl+:#907aa9,border:#dfdad9,prompt:#56949f,pointer:#b4637a,info:#9893a5,header:#286983'

zmodload -F zsh/stat b:zstat
_theme_prefs="$HOME/Library/Preferences/.GlobalPreferences.plist"
_theme_mtime=

# _update_theme reruns `defaults read` only after the global prefs file changes.
_update_theme() {
  # Without macOS appearance prefs (Linux), pick the variant from THEME, defaulting to light.
  if [[ ! -e $_theme_prefs ]]; then
    if [[ $THEME == dark ]]; then
      export FZF_DEFAULT_OPTS="$_fzf_base_opts $_fzf_dark" BAT_THEME="rose-pine"
    else
      export FZF_DEFAULT_OPTS="$_fzf_base_opts $_fzf_light" BAT_THEME="rose-pine-dawn"
    fi
    return
  fi
  local -a mtime
  zstat -A mtime +mtime "$_theme_prefs" 2>/dev/null
  [[ $mtime == $_theme_mtime ]] && return
  _theme_mtime=$mtime
  if [[ "$(defaults read -g AppleInterfaceStyle 2>/dev/null)" == "Dark" ]]; then
    export FZF_DEFAULT_OPTS="$_fzf_base_opts $_fzf_dark"
    export BAT_THEME="rose-pine"
  else
    export FZF_DEFAULT_OPTS="$_fzf_base_opts $_fzf_light"
    export BAT_THEME="rose-pine-dawn"
  fi
}
precmd_functions+=(_update_theme)
_update_theme
