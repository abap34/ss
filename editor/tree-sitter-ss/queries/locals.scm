(selected_import alias: (bare_callable_identifier) @local.definition)
(selected_import name: (bare_callable_identifier) @local.definition !alias)
(function_declaration name: [(identifier) (bare_callable_identifier)] @local.definition.function)
(parameter name: (identifier) @local.definition.parameter)
(lambda_parameter name: (identifier) @local.definition.parameter)
(let_statement name: (identifier) @local.definition.var)
(identifier) @local.reference
(callable_identifier) @local.reference
