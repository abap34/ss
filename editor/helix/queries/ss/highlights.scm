;; Generated from editor/tree-sitter-ss/queries/highlights.scm by editor/helix/sync-queries.mjs.
;; Edit the shared query and rerun the script instead of editing this file.

[
  "import"
  "include"
  "as"
  "using"
  "const"
  "document"
  "page"
  "fn"
  "fn/!"
  "let"
  "with"
  "return"
  "end"
  "type"
  "enum"
  "stages"
  "show"
  "if"
  "else"
  "and"
  "or"
  "not"
] @keyword

[
  "->"
  "|->"
  "??"
  "?"
  "++"
  "|"
  "&"
  "||"
  "//"
  "|=|"
  "/=/"
  "::"
  "=="
  "!="
  "<="
  ">="
  "="
  ":"
  "."
  "?."
  ","
  "!"
  "~!~"
  "~"
  "<"
  ">"
  "-"
  "+"
  "*"
  "/"
] @operator

(comment) @comment
(string) @string
(block_text) @string
(color_string) @string.special
(number) @constant.numeric
(boolean) @constant.builtin
(none) @constant.builtin
(type) @type
(type_identifier) @type

(function_declaration name: [(identifier) (bare_callable_identifier)] @function)
(call_expression function: (callable_identifier) @function.call)
(text_call_expression function: (callable_identifier) @function.call)
(line_call_statement function: (callable_identifier) @function.call)
(block_call_statement function: (callable_identifier) @function.call)
(qualified_callable_identifier
  module: (identifier) @namespace
  name: (bare_callable_identifier) @function.call)
(parameter name: (identifier) @variable.parameter)
(lambda_parameter name: (identifier) @variable.parameter)
(named_argument name: (identifier) @variable.parameter)
(let_statement name: (identifier) @variable)
(type_field name: (identifier) @variable.other.member)
(member_expression member: (identifier) @variable.other.member)
(annotation name: (identifier) @attribute)

(selected_import (bare_callable_identifier) @variable)
((selected_import (bare_callable_identifier) @type)
  (#match? @type "^[A-Z]"))

(value_field name: (identifier) @variable.other.member)

(qualified_identifier module: (identifier) @namespace name: (identifier) @variable)
(value_field_path (identifier) @variable.other.member)
