[
  (parameters)
  (lambda_parameters)
  (call_expression)
  (parenthesized_expression)
  (annotation)
  (function_type)
  (primary_type)
  (type_body)
  (enum_declaration)
  (stages_declaration)
  (selected_imports)
  (value_construction)
  (value_update_expression)
  (type_parameters)
  (type_arguments)
] @rainbow.scope

[
  "("
  ")"
  "{"
  "}"
] @rainbow.bracket

; Angle brackets are comparison operators outside type parameter lists.
(type_parameters
  [
    "<"
    ">"
  ] @rainbow.bracket)
(type_arguments
  [
    "<"
    ">"
  ] @rainbow.bracket)
