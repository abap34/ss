_ss() {
  local command_path='' expect='' literal=0 word name candidate excluded i cur listing
  local -a seen candidates
  cur="$words[CURRENT]"
  for ((i=2; i<CURRENT; i++)); do
    word="$words[i]"
    if [[ -n "$expect" ]]; then expect=''; continue; fi
    if ((literal)); then continue; fi
    if [[ "$word" == -- ]]; then literal=1; continue; fi
    if [[ "$word" == help ]]; then continue; fi
    name=$(__ss_canonical "${word%%=*}")
    if [[ -n "$name" ]]; then
      seen+=("$name")
      if [[ "$word" != *=* && "$(__ss_kind "$name")" != flag ]]; then expect="$name"; fi
      continue
    fi
    listing=$(__ss_children "$command_path")
    for candidate in ${=listing}; do
      if [[ "$candidate" == "$word" ]]; then command_path="${command_path:+$command_path }$word"; break; fi
    done
  done
  if ((literal)); then _files; return; fi
  if [[ "$cur" == --*=* ]]; then
    expect=$(__ss_canonical "${cur%%=*}")
    compset -P '*='
  fi
  if [[ -n "$expect" ]]; then
    case "$(__ss_kind "$expect")" in
      file) _files ;;
      directory) _files -/ ;;
      choice) listing=$(__ss_values "$command_path" "$expect"); candidates=(${=listing}); compadd -- $candidates ;;
    esac
    return
  fi
  if [[ "$cur" != -* ]]; then
    listing=$(__ss_children "$command_path")
    [[ "$command_path" == completion ]] && listing='bash zsh fish'
    if [[ -n "$listing" ]]; then candidates=(${=listing}); compadd -- $candidates; return; fi
    _files
  fi
  listing=$(__ss_options "$command_path")
  for candidate in ${=listing}; do
    excluded=0
    listing=$(__ss_conflicts "$candidate")
    for name in ${=listing}; do
      if (( ${seen[(Ie)$name]} )); then excluded=1; fi
    done
    ((excluded)) || candidates+=("$candidate")
  done
  compadd -- $candidates
}
compdef _ss ss
