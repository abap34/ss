// Declarations for the pinned tree-sitter C runtime used by syntax highlighting.

pub const TSLanguage = opaque {};
pub const TSParser = opaque {};
pub const TSTree = opaque {};
pub const TSQuery = opaque {};
pub const TSQueryCursor = opaque {};

pub const TSQueryError = enum(c_int) {
    none = 0,
    syntax = 1,
    node_type = 2,
    field = 3,
    capture = 4,
    structure = 5,
    language = 6,
};

pub const TSNode = extern struct {
    context: [4]u32,
    id: ?*const anyopaque,
    tree: ?*const TSTree,
};

pub const TSQueryCapture = extern struct {
    node: TSNode,
    index: u32,
};

pub const TSQueryMatch = extern struct {
    id: u32,
    pattern_index: u16,
    capture_count: u16,
    captures: [*c]const TSQueryCapture,

    pub fn captureSlice(self: *const TSQueryMatch) []const TSQueryCapture {
        if (self.capture_count == 0) return &.{};
        return self.captures[0..self.capture_count];
    }
};

pub const TSQueryPredicateStepType = enum(c_int) {
    done = 0,
    capture = 1,
    string = 2,
};

pub const TSQueryPredicateStep = extern struct {
    type: TSQueryPredicateStepType,
    value_id: u32,
};

pub extern fn ts_parser_new() ?*TSParser;
pub extern fn ts_parser_delete(*TSParser) void;
pub extern fn ts_parser_set_language(*TSParser, *const TSLanguage) bool;
pub extern fn ts_parser_parse_string(*TSParser, ?*const TSTree, [*c]const u8, u32) ?*TSTree;
pub extern fn ts_tree_delete(*TSTree) void;
pub extern fn ts_tree_root_node(*const TSTree) TSNode;
pub extern fn ts_query_new(*const TSLanguage, [*c]const u8, u32, *u32, *TSQueryError) ?*TSQuery;
pub extern fn ts_query_delete(*TSQuery) void;
pub extern fn ts_query_pattern_count(*const TSQuery) u32;
pub extern fn ts_query_start_byte_for_pattern(*const TSQuery, u32) u32;
pub extern fn ts_query_capture_name_for_id(*const TSQuery, u32, *u32) ?[*]const u8;
pub extern fn ts_query_string_value_for_id(*const TSQuery, u32, *u32) ?[*]const u8;
pub extern fn ts_query_predicates_for_pattern(*const TSQuery, u32, *u32) ?[*]const TSQueryPredicateStep;
pub extern fn ts_query_disable_pattern(*TSQuery, u32) void;
pub extern fn ts_query_cursor_new() ?*TSQueryCursor;
pub extern fn ts_query_cursor_delete(*TSQueryCursor) void;
pub extern fn ts_query_cursor_exec(*TSQueryCursor, *const TSQuery, TSNode) void;
pub extern fn ts_query_cursor_next_capture(*TSQueryCursor, *TSQueryMatch, *u32) bool;
pub extern fn ts_query_cursor_remove_match(*TSQueryCursor, u32) void;
pub extern fn ts_node_start_byte(TSNode) u32;
pub extern fn ts_node_end_byte(TSNode) u32;
pub extern fn ts_node_parent(TSNode) TSNode;
pub extern fn ts_node_is_null(TSNode) bool;
pub extern fn ts_node_type(TSNode) ?[*:0]const u8;
