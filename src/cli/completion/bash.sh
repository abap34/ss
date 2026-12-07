# ss bash completion
# The dependencies that ss.toml declares, as `ss package status` lists them.
__ss_dependency_names() {
  local -a args=(package status --color never)
  [[ -n "$2" ]] && args+=(--project "$2")
  "$1" "${args[@]}" 2>/dev/null | awk '/^Dependencies in ss.toml:$/ { listing = 1; next } listing && /^  [^ ]/ { print $1; next } { listing = 0 }'
}
_ss() {
  local command_path='' expect='' literal=0 word name kind candidate excluded i cur prefix='' values project=''
  local -a seen=()
  COMPREPLY=()
  cur="${COMP_WORDS[COMP_CWORD]}"
  for ((i=1; i<COMP_CWORD; i++)); do
    word="${COMP_WORDS[i]}"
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
    if [[ "$(__ss_operand "$command_path")" == dependency ]]; then
      values=$(__ss_dependency_names "${COMP_WORDS[0]}" "$project")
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
