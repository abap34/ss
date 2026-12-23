//! What every WYSIWYG edit request needs before it can write: the document
//! the editor shows, the snapshot the request was made against, and the
//! source that the edit changes.
const std = @import("std");
const core = @import("core");
const utils = @import("utils");

const editor_edit = @import("../../../editor/edit.zig");
const editor_snapshot = @import("../../../editor/snapshot.zig");
const lsp_snapshot = @import("../../snapshot.zig");
const lsp_state = @import("../../state.zig");
const protocol = @import("../../protocol.zig");
const response = @import("response.zig");
const validation = @import("validation.zig");

const Allocator = std.mem.Allocator;

pub const Context = struct {
    io: std.Io,
    allocator: Allocator,
    documents: *lsp_state.DocumentStore,
    active_editor_paths: *const std.StringHashMap(void),
    provider: *lsp_state.AnalysisProvider,
    /// Remembers an edit whose layout the server can update in place once
    /// the client applies it.
    generated_context: *anyopaque,
    on_generated: *const fn (context: *anyopaque, edit: *const editor_edit.generated.Edit) anyerror!void,
};

pub const TargetPage = struct {
    editing: *const editor_snapshot.PageEditingTarget,
    page: core.layout.conflicts.Page,
};

/// Answers an edit request with `edit`, which writes the response for a
/// request made against the current snapshot. `stale_message` is the answer
/// to one made against an earlier snapshot.
pub fn answer(
    ctx: *Context,
    params: ?protocol.JsonValue,
    stale_message: []const u8,
    edit: *const fn (request: *Request) anyerror![]const u8,
) ![]const u8 {
    var request = Request{ .ctx = ctx, .allocator = ctx.allocator, .stale_message = stale_message };
    defer request.deinit();
    request.open(params) catch |err| return request.refusalJson(err);
    return edit(&request) catch |err| return request.refusalJson(err);
}

pub const Request = struct {
    ctx: *Context,
    allocator: Allocator,
    stale_message: []const u8,
    refusal: struct { status: response.Status, message: []const u8 } = undefined,
    document_path: []const u8 = &.{},
    file_source: ?[]const u8 = null,
    // Set once the request is open.
    fields: *const protocol.JsonObject = undefined,
    snapshot: *const lsp_state.AnalysisSnapshot = undefined,
    layout: *const lsp_snapshot.LayoutOutput = undefined,
    model: *const editor_snapshot.Model = undefined,

    fn deinit(self: *Request) void {
        self.allocator.free(self.document_path);
        if (self.file_source) |text| self.allocator.free(text);
    }

    /// Ends the request with a status and a message for the user.
    pub fn refuse(self: *Request, status: response.Status, message: []const u8) error{EditRefused} {
        self.refusal = .{ .status = status, .message = message };
        return error.EditRefused;
    }

    fn refusalJson(self: *const Request, err: anyerror) ![]const u8 {
        if (err != error.EditRefused) return err;
        return response.statusJson(self.allocator, self.refusal.status, self.refusal.message);
    }

    fn open(self: *Request, params: ?protocol.JsonValue) !void {
        const value = params orelse return self.refuse(.unsupported, "Missing edit request.");
        if (value != .object) return self.refuse(.unsupported, "Invalid edit request.");
        self.fields = &value.object;
        self.document_path = try protocol.docPathFromParams(self.allocator, params) orelse
            return self.refuse(.unsupported, "Missing source document.");
        if (!self.ctx.active_editor_paths.contains(self.document_path)) {
            return self.refuse(.unsupported, "The WYSIWYG editor is not active for this document.");
        }
        const snapshot = try self.ctx.provider.forDocument(self.document_path) orelse
            return self.refuse(.unsupported, "No compiler snapshot is available.");
        const requested_id = protocol.stringField(self.fields, "snapshot_id") orelse "";
        const layout = if (snapshot.layout_output) |*output| output else return self.refuse(
            .stale,
            if (snapshot.diagnostics.hasErrors()) "The current source cannot be built. See the WYSIWYG build diagnostics." else self.stale_message,
        );
        const editor = if (layout.editor) |*output| output else return self.refuse(.stale, self.stale_message);
        if (requested_id.len == 0 or
            !std.mem.eql(u8, editor.model.snapshot_id, requested_id) or
            snapshot.generation != self.ctx.documents.generation)
        {
            return self.refuse(.stale, self.stale_message);
        }
        self.snapshot = snapshot;
        self.layout = layout;
        self.model = &editor.model;
    }

    /// A node or page id field; null when it is missing or not an id.
    pub fn idField(self: *const Request, name: []const u8) ?core.NodeId {
        const value = protocol.intField(self.fields, name) orelse return null;
        return std.math.cast(core.NodeId, value);
    }

    /// Refuses a placement that is not on the page the request names.
    pub fn requirePage(self: *Request, page_id: core.NodeId) !void {
        if (self.idField("page_id") != page_id) {
            return self.refuse(.stale, "The selected placement is no longer on this page.");
        }
    }

    pub fn page(self: *Request, page_id: core.NodeId) !core.layout.conflicts.Page {
        return self.layout.report.pageById(page_id) orelse
            return self.refuse(.stale, "The target page no longer exists.");
    }

    /// The page that an insertion goes to.
    pub fn insertionPage(self: *Request) !TargetPage {
        const page_id = self.idField("page_id") orelse return self.refuse(.unsupported, "Missing target page.");
        const editing = self.model.pageEditingTarget(page_id) orelse
            return self.refuse(.unsupported, "This page has no place where the editor can insert.");
        return .{ .editing = editing, .page = try self.page(page_id) };
    }

    /// The `bounds` field, which must lie on the page.
    pub fn boundsField(self: *Request, on_page: core.layout.conflicts.Page) !editor_edit.Bounds {
        const object = protocol.objectFieldObject(self.fields, "bounds") orelse return self.refuse(.rejected, "Missing bounds.");
        const bounds = parseBounds(object) orelse return self.refuse(.rejected, "Invalid bounds.");
        if (!validation.validBounds(bounds, on_page.width, on_page.height)) {
            return self.refuse(.rejected, "Bounds must be finite, positive, and inside the page.");
        }
        return bounds;
    }

    /// The text of a module that the snapshot was built from: the open
    /// document, or the file when it still holds the text of the snapshot.
    pub fn source(self: *Request, path: []const u8) ![]const u8 {
        if (self.ctx.documents.sourceForPath(path)) |text| return text;
        std.debug.assert(self.file_source == null);
        const text = utils.fs.readFileAlloc(self.ctx.io, self.allocator, path) catch
            return self.refuse(.unsupported, "The target source document is unavailable.");
        self.file_source = text;
        const module = self.snapshot.moduleForPath(path) orelse
            return self.refuse(.stale, "The target source module changed.");
        if (!std.mem.eql(u8, text, module.source)) {
            return self.refuse(.stale, "The target source document changed on disk.");
        }
        return text;
    }

    pub fn missingInsertionPoint(self: *Request) error{EditRefused} {
        return self.refuse(.unsupported, "The page insertion point could not be located.");
    }

    /// The response that applies `edits` to `text`, the source at `path`.
    pub fn respond(
        self: *const Request,
        path: []const u8,
        text: []const u8,
        edits: []const editor_edit.TextEdit,
        selection: ?response.Selection,
    ) ![]const u8 {
        const uri = try protocol.uriFromPath(self.allocator, path);
        defer self.allocator.free(uri);
        return response.workspaceEditJson(self.allocator, uri, text, edits, selection);
    }
};

pub fn parseBounds(object: *const protocol.JsonObject) ?editor_edit.Bounds {
    return .{
        .x = protocol.numberField(object, "x") orelse return null,
        .y = protocol.numberField(object, "y") orelse return null,
        .width = protocol.numberField(object, "width") orelse return null,
        .height = protocol.numberField(object, "height") orelse return null,
    };
}
