# ss bash completion
_ss() {
  local command_path='' expect='' literal=0 word name kind candidate excluded i cur prefix='' values
  local -a seen=()
  COMPREPLY=()
  cur="${COMP_WORDS[COMP_CWORD]}"
  for ((i=1; i<COMP_CWORD; i++)); do
    word="${COMP_WORDS[i]}"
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
    for candidate in $(__ss_children "$command_path"); do
      if [[ "$candidate" == "$word" ]]; then command_path="${command_path:+$command_path }$word"; break; fi
    done
  done
  if ((literal)); then
    while IFS= read -r candidate; do COMPREPLY+=("$candidate"); done < <(compgen -f -- "$cur")
    return
  fi
  if [[ "$cur" == --*=* ]]; then
    expect=$(__ss_canonical "${cur%%=*}")
    prefix="${cur%%=*}="
    cur="${cur#*=}"
  fi
  if [[ -n "$expect" ]]; then
    kind=$(__ss_kind "$expect")
    case "$kind" in
      file|directory)
        local generator=-f
        [[ "$kind" == directory ]] && generator=-d
        while IFS= read -r candidate; do COMPREPLY+=("$prefix$candidate"); done < <(compgen "$generator" -- "$cur")
        ;;
      choice)
        values=$(__ss_values "$command_path" "$expect")
        while IFS= read -r candidate; do COMPREPLY+=("$prefix$candidate"); done < <(compgen -W "$values" -- "$cur")
        ;;
    esac
    return
  fi
  if [[ "$cur" != -* ]]; then
    values=$(__ss_children "$command_path")
    [[ "$command_path" == completion ]] && values='bash zsh fish'
    if [[ -n "$values" ]]; then
      while IFS= read -r candidate; do COMPREPLY+=("$candidate"); done < <(compgen -W "$values" -- "$cur")
      return
    fi
    while IFS= read -r candidate; do COMPREPLY+=("$candidate"); done < <(compgen -f -- "$cur")
  fi
  for candidate in $(__ss_options "$command_path"); do
    [[ "$candidate" == "$cur"* ]] || continue
    excluded=0
    for name in $(__ss_conflicts "$candidate"); do
      for word in "${seen[@]}"; do [[ "$word" == "$name" ]] && excluded=1; done
    done
    ((excluded)) || COMPREPLY+=("$candidate")
  done
}
complete -F _ss ss
