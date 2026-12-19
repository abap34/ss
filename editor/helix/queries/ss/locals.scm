;; Generated from editor/tree-sitter-ss/queries/locals.scm by editor/helix/sync-queries.mjs.
;; Edit the shared query and rerun the script instead of editing this file.

(selected_import alias: (bare_callable_identifier) @local.definition)
(selected_import name: (bare_callable_identifier) @local.definition !alias)
(function_declaration name: [(identifier) (bare_callable_identifier)] @local.definition.function)
(parameter name: (identifier) @local.definition.variable.parameter)
(lambda_parameter name: (identifier) @local.definition.variable.parameter)
(let_statement name: (identifier) @local.definition.variable)
(identifier) @local.reference
(callable_identifier) @local.reference
