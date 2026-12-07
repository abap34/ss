# ss fish completion
function __ss_context
    set -g __ss_completion_used
    set -g __ss_completion_expect ''
    set -g __ss_completion_literal 0
    set -g __ss_completion_project ''
    set -l command_path ''
    set -l words (commandline -opc)
    for word in $words[2..-1]
        if test -n "$__ss_completion_expect"
            if test "$__ss_completion_expect" = --project
                set -g __ss_completion_project "$word"
            end
            set -g __ss_completion_expect ''
            continue
        end
        if test $__ss_completion_literal -eq 1
            continue
        end
        if test "$word" = --
            set -g __ss_completion_literal 1
            continue
        end
        if test "$word" = help
            continue
        end
        set -l parts (string split -m1 = -- "$word")
        set -l name (__ss_canonical "$parts[1]")
        if test -n "$name"
            set -ga __ss_completion_used "$name"
            if test "$name" = --project; and test (count $parts) -eq 2
                set -g __ss_completion_project "$parts[2]"
            end
            if test (count $parts) -eq 1; and test (__ss_kind "$name") != flag
                set -g __ss_completion_expect "$name"
            end
            continue
        end
        if contains -- "$word" (string split ' ' -- (__ss_children "$command_path"))
            set command_path (string trim -- "$command_path $word")
        end
    end
    printf '%s\n' "$command_path"
end
function __ss_at
    set -l command_path (__ss_context)
    test "$command_path" = "$argv[1]"; and test $__ss_completion_literal -eq 0; and test -z "$__ss_completion_expect"
end
function __ss_offer
    set -l command_path (__ss_context)
    test "$command_path" = "$argv[1]"; or return 1
    test $__ss_completion_literal -eq 0; or return 1
    if test "$__ss_completion_expect" = "$argv[2]"
        return 0
    end
    test -z "$__ss_completion_expect"; or return 1
    if string match -q -- "$argv[2]=*" (commandline -ct)
        return 0
    end
    for option in (string split ' ' -- (__ss_conflicts "$argv[2]"))
        contains -- "$option" $__ss_completion_used; and return 1
    end
    return 0
end
# The dependencies that ss.toml declares, as `ss package status` lists them.
function __ss_dependency_names
    set -l command (commandline -opc)[1]
    __ss_context >/dev/null
    set -l args package status --color never
    if test -n "$__ss_completion_project"
        set -a args --project "$__ss_completion_project"
    end
    $command $args 2>/dev/null | awk '/^Dependencies in ss.toml:$/ { listing = 1; next } listing && /^  [^ ]/ { print $1; next } { listing = 0 }'
end
complete -c ss -e
