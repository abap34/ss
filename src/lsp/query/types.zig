const std = @import("std");
const utils = @import("utils");

pub const SourceRequest = struct {
    path: []const u8,
    offset: usize,
    source: []const u8,
    line_index: ?utils.source.LineIndex = null,
};

pub const QueryOptions = struct {
    budget_ms: u32,
    io: ?std.Io = null,
    start_ns: ?i128 = null,
    cancellation: ?utils.Cancellation = null,
    clock: ?Clock = null,
};

pub const Clock = struct {
    context: *const anyopaque,
    now_ns: *const fn (*const anyopaque) i128,

    fn now(self: Clock) i128 {
        return self.now_ns(self.context);
    }
};

pub const QueryBudget = struct {
    start_ns: i128,
    budget_ns: i128,
    cancellation: ?utils.Cancellation = null,
    clock: ?Clock = null,

    pub fn start(opts: QueryOptions) QueryBudget {
        return .{
            .start_ns = opts.start_ns orelse (if (opts.clock) |clock| clock.now() else monotonicNowNs()),
            .budget_ns = @as(i128, opts.budget_ms) * std.time.ns_per_ms,
            .cancellation = opts.cancellation,
            .clock = opts.clock,
        };
    }

    pub fn expired(self: QueryBudget) bool {
        if (self.canceled()) return true;
        if (self.budget_ns <= 0) return true;
        const now = if (self.clock) |clock| clock.now() else monotonicNowNs();
        return now - self.start_ns >= self.budget_ns;
    }

    pub fn canceled(self: QueryBudget) bool {
        return if (self.cancellation) |token| token.canceled() else false;
    }
};

/// A declared parameter, for signature help and argument name completion.
pub const ParameterFact = struct {
    name: []const u8,
    has_default: bool,
    /// The parameter as written in the callee's signature.
    label: []const u8,
};

pub const SignatureHelp = struct {
    label: []u8,
    documentation: []u8,
    /// UTF-16 offsets of each parameter label within `label`.
    parameters: [][2]usize,
    active_parameter: ?usize,

    pub fn deinit(self: *SignatureHelp, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        allocator.free(self.documentation);
        allocator.free(self.parameters);
    }
};

pub const CompletionKind = enum {
    module,
    folder,
    keyword,
    function,
    variable,
    property,
    enum_case,
    type_decl,
};

pub const CompletionCandidate = struct {
    label: []const u8,
    kind: CompletionKind,
    detail: ?[]const u8 = null,
    documentation: ?[]const u8 = null,
    text_edit: ?struct {
        start: utils.source.Utf16Position,
        end: utils.source.Utf16Position,
        text: []const u8,
    } = null,
};

pub const CompletionResult = struct {
    items: []CompletionCandidate,
    is_incomplete: bool = false,
    owned_strings: [][]const u8 = &.{},

    pub fn deinit(self: *CompletionResult, allocator: std.mem.Allocator) void {
        for (self.owned_strings) |detail| allocator.free(detail);
        allocator.free(self.owned_strings);
        allocator.free(self.items);
    }
};

const monotonicNowNs = utils.time.monotonicNowNs;

pub const HoverInfo = struct {
    markdown: []u8,

    pub fn deinit(self: *HoverInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.markdown);
    }
};

pub const DefinitionTarget = struct {
    path: ?[]const u8 = null,
    module_spec: ?[]const u8 = null,
    line: usize,
    character: usize,
    end_line: usize,
    end_character: usize,
};
