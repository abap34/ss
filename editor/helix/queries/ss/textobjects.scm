(function_declaration) @function.around

(parameters
  (parameter) @parameter.inside)
(lambda_parameters
  (lambda_parameter) @parameter.inside)

(page_declaration) @class.around
(document_block) @class.around
(type_declaration) @class.around
(enum_declaration) @class.around

(type_body
  (type_field) @entry.inside)
(value_construction
  (value_field) @entry.inside)
(value_update_expression
  (value_update_field) @entry.inside)

(comment) @comment.inside
(comment)+ @comment.around
