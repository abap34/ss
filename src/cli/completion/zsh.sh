# The dependencies that ss.toml declares, as `ss package status` lists them.
__ss_dependency_names() {
  local -a args=(package status --color never)
  [[ -n "$2" ]] && args+=(--project "$2")
  "$1" "${args[@]}" 2>/dev/null | awk '/^Dependencies in ss.toml:$/ { listing = 1; next } listing && /^  [^ ]/ { print $1; next } { listing = 0 }'
}
_ss() {
  local command_path='' expect='' literal=0 word name candidate excluded i cur listing project=''
  local -a seen candidates
  cur="$words[CURRENT]"
  for ((i=2; i<CURRENT; i++)); do
    word="$words[i]"
    if [[ -n "$expect" ]]; then [[ "$expect" == --project ]] && project="$word"; expect=''; continue; fi
    if ((literal)); then continue; fi
    if [[ "$word" == -- ]]; then literal=1; continue; fi
    if [[ "$word" == help ]]; then continue; fi
    name=$(__ss_canonical "${word%%=*}")
    if [[ -n "$name" ]]; then
      seen+=("$name")
      [[ "$name" == --project && "$word" == *=* ]] && project="${word#*=}"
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
    if [[ "$(__ss_operand "$command_path")" == dependency ]]; then
      candidates=(${(f)"$(__ss_dependency_names "$words[1]" "$project")"})
      compadd -- $candidates
      return
    fi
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
