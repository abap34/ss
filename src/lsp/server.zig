const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const catalog = core.catalog;
const app_layout = @import("../app/layout.zig");
const render_compiler = @import("../render/compile.zig");
const render_resources = @import("render_resources");
const render_text = @import("render_text");
const editor_snapshot = @import("../editor/snapshot.zig");
const editor_reuse = @import("../editor/reuse.zig");
const analysis = @import("../analysis.zig");
const analysis_snapshot_api = @import("snapshot.zig");
const analysis_query = @import("query.zig");
const module_loader = @import("../modules/loader.zig");
const project = @import("project");
const utils = @import("utils");
const lsp_diagnostics = @import("diagnostics.zig");
const protocol = @import("protocol.zig");
const lsp_state = @import("state.zig");
const feature_colors = @import("features/colors.zig");
const feature_completion = @import("features/completion.zig");
const feature_component_edit = @import("features/component_edit.zig");
const feature_page_edit = @import("features/page_edit.zig");
const feature_definition = @import("features/definition.zig");
const feature_editor = @import("features/editor.zig");
const feature_edit = @import("features/edit.zig");
const feature_folding = @import("features/folding.zig");
const feature_hover = @import("features/hover.zig");
const feature_signature_help = @import("features/signature_help.zig");
const feature_icon_edit = @import("features/icon_edit.zig");
const feature_image_edit = @import("features/image_edit.zig");
const feature_layout = @import("features/layout.zig");
const feature_project = @import("features/project.zig");
const feature_shape_edit = @import("features/shape_edit.zig");
const feature_symbols = @import("features/symbols.zig");
const feature_tokens = @import("features/tokens.zig");
const transport = @import("transport.zig");

const analysis_delay_ms: u64 = 120;

const JsonValue = protocol.JsonValue;
const AnalysisSnapshot = lsp_state.AnalysisSnapshot;
const DocumentStore = lsp_state.DocumentStore;
const ResponseStore = lsp_state.ResponseStore;
const DiagnosticSet = lsp_diagnostics.DiagnosticSet;
const respond = protocol.respond;
const respondError = protocol.respondError;
const sendNotification = protocol.sendNotification;
const appendJsonString = protocol.appendJsonString;
const stringField = protocol.stringField;
const intField = protocol.intField;
const objectField = protocol.objectField;
const arrayField = protocol.arrayField;
const uriFromPath = protocol.uriFromPath;

const LayoutBuildMode = enum {
    configured,
    required,
    semantic,
    single_document,
};

const PendingGeneratedEdit = struct {
    edit: feature_edit.GeneratedEdit,
    watched_files_revision: u64,

    fn init(allocator: std.mem.Allocator, edit: *const feature_edit.GeneratedEdit, watched_files_revision: u64) !PendingGeneratedEdit {
        return .{ .edit = try edit.clone(allocator), .watched_files_revision = watched_files_revision };
    }

    fn deinit(self: *PendingGeneratedEdit, allocator: std.mem.Allocator) void {
        self.edit.deinit(allocator);
        self.* = undefined;
    }
};

const Server = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    ingress: *transport.Ingress,
    documents: DocumentStore,
    embedded_cache: module_loader.EmbeddedSyntaxCache,
    render_resource_cache: render_resources.SourceCache,
    text_shape_cache: render_text.Cache,
    render_page_cache: render_compiler.PageCache,
    highlight_cache: render_compiler.HighlightCache,
    editor_snapshot_cache: editor_snapshot.Cache,
    analysis: ?AnalysisSnapshot = null,
    analysis_revision: u64 = 0,
    analysis_watched_revision: u64 = 0,
    other_analyses: lsp_state.AnalysisStore = .{},
    query_budget: ?analysis_query.types.QueryBudget = null,
    analysis_diagnostics: DiagnosticSet,
    layout_responses: ResponseStore = .{},
    editor_responses: ResponseStore = .{},
    editor_diagnostics: ResponseStore = .{},
    published_diagnostic_uris: std.StringHashMap(void),
    pending_rebuild_path: ?[]u8 = null,
    pending_profile_task: utils.profile.Task = .{},
    pending_rebuild_due_ms: u64 = 0,
    pending_rebuild_revision: u64 = 0,
    pending_rebuild_translation_patch: bool = false,
    pending_rebuild_layout_build: LayoutBuildMode = .configured,
    generated_edit: ?PendingGeneratedEdit = null,
    watched_files_revision: u64 = 0,
    active_revision: u64 = 0,
    active_request: ?*const transport.RequestState = null,
    exiting: bool = false,
    /// The client runs `ss.editor.revealPage`, the command page code lenses
    /// carry; it says so with `capabilities.experimental.ssRevealPage`.
    reveal_page_lenses: bool = false,
    wysiwyg_paths: std.StringHashMap(void),

    fn init(io: std.Io, allocator: std.mem.Allocator, ingress: *transport.Ingress) Server {
        return .{
            .io = io,
            .allocator = allocator,
            .ingress = ingress,
            .documents = DocumentStore.init(allocator),
            .analysis_diagnostics = DiagnosticSet.init(allocator),
            .embedded_cache = module_loader.EmbeddedSyntaxCache.init(allocator),
            .render_resource_cache = render_resources.SourceCache.init(allocator, io),
            .text_shape_cache = render_text.Cache.init(allocator, io),
            .render_page_cache = render_compiler.PageCache.init(allocator, io),
            .highlight_cache = render_compiler.HighlightCache.init(allocator, io),
            .editor_snapshot_cache = editor_snapshot.Cache.init(allocator, io),
            .published_diagnostic_uris = std.StringHashMap(void).init(allocator),
            .wysiwyg_paths = std.StringHashMap(void).init(allocator),
        };
    }

    fn deinit(self: *Server) void {
        self.documents.deinit();
        if (self.analysis) |*snapshot| snapshot.deinit();
        self.analysis_diagnostics.deinit();
        self.other_analyses.deinit(self.allocator);
        self.embedded_cache.deinit();
        self.render_resource_cache.deinit();
        self.text_shape_cache.deinit();
        self.render_page_cache.deinit();
        self.highlight_cache.deinit();
        self.editor_snapshot_cache.deinit();
        self.layout_responses.deinit(self.allocator);
        self.editor_responses.deinit(self.allocator);
        self.editor_diagnostics.deinit(self.allocator);
        lsp_state.deinitStringSet(self.allocator, &self.published_diagnostic_uris);
        lsp_state.deinitStringSet(self.allocator, &self.wysiwyg_paths);
        self.clearPendingRebuild();
        self.clearGeneratedEdit();
    }

    fn releaseUnusedEditorResources(self: *Server) void {
        const clients = &self.editor_snapshot_cache.clients;
        var index: usize = 0;
        while (index < self.editor_responses.items.items.len) {
            if (clients.hasEntry(self.editor_responses.items.items[index].entry_path)) {
                index += 1;
            } else {
                self.editor_responses.removeAt(self.allocator, index);
            }
        }
        if (self.analysis) |*snapshot| {
            if (!clients.hasEntry(snapshot.project.entry_path)) {
                if (snapshot.layout_output) |*output| {
                    if (output.editor) |*editor| editor.deinit();
                    output.editor = null;
                }
            }
        }
    }

    fn pruneRenderCache(self: *Server) void {
        const snapshot = if (self.analysis) |*value| value else return;
        const cache_dir = snapshot.project.render_cache_dir orelse return;
        utils.render_cache.pruneConfigured(self.io, self.allocator, cache_dir, snapshot.project.cache) catch |err| switch (err) {
            error.Canceled => {},
            else => std.log.warn("failed to prune render cache: {s}", .{@errorName(err)}),
        };
    }

    fn rebuild(
        self: *Server,
        changed_path: []const u8,
        layout_build: LayoutBuildMode,
        prefer_translation_patch: bool,
    ) !void {
        self.rebuildOnce(changed_path, layout_build, prefer_translation_patch) catch |err| {
            if (err == error.Canceled and self.pending_rebuild_path == null) {
                try self.enqueueRebuild(changed_path, layout_build, prefer_translation_patch, analysis_delay_ms);
            }
            return err;
        };
    }

    fn rebuildOnce(
        self: *Server,
        changed_path: []const u8,
        layout_build: LayoutBuildMode,
        prefer_translation_patch: bool,
    ) !void {
        try self.checkCanceled();
        var diagnostics = DiagnosticSet.init(self.allocator);
        defer diagnostics.deinit();
        const rebuild_generation = self.documents.generation;
        var snapshot = try self.buildAnalysis(changed_path, &diagnostics, layout_build, prefer_translation_patch);
        var snapshot_owned = true;
        errdefer if (snapshot_owned) snapshot.deinit();
        try self.checkCanceled();
        if (snapshot.generation != self.documents.generation or rebuild_generation != self.documents.generation) return error.Canceled;
        if (self.analysis) |*old| {
            if (!std.mem.eql(u8, old.project.entry_path, snapshot.project.entry_path)) {
                try self.other_analyses.put(self.allocator, .{ .snapshot = old.*, .diagnostics = self.analysis_diagnostics, .watched_revision = self.analysis_watched_revision });
                self.analysis_diagnostics = DiagnosticSet.init(self.allocator);
            } else old.deinit();
        }
        self.other_analyses.remove(snapshot.project.entry_path);
        self.analysis = snapshot;
        self.analysis_watched_revision = self.watched_files_revision;
        self.analysis_revision = self.active_revision;
        snapshot_owned = false;
        try self.refreshOpenDocumentAnalyses();
        try self.acceptAnalysisDiagnostics(&diagnostics);
    }

    fn sourceInputsMatch(self: *Server, snapshot: *const AnalysisSnapshot) !bool {
        const inputs = if (snapshot.source_inputs) |*value| value else return true;
        return editor_reuse.inputs.matches(inputs, &self.render_resource_cache);
    }

    fn analysisReusable(self: *Server, snapshot: *AnalysisSnapshot, watched_revision: u64) !bool {
        if (watched_revision != self.watched_files_revision or !try self.sourceInputsMatch(snapshot)) return false;
        if (snapshot.generation == self.documents.generation) return true;
        // Failed imports may become available through a newly opened overlay.
        if (snapshot.diagnostics.hasErrors()) return false;
        for (snapshot.modules) |module| {
            const path = module.path orelse continue;
            if (self.documents.sourceForPath(path)) |text| {
                if (!std.mem.eql(u8, text, module.source)) return false;
            }
        }
        snapshot.generation = self.documents.generation;
        return true;
    }

    fn refreshOpenDocumentAnalyses(self: *Server) !void {
        var documents = self.documents.iterator();
        while (documents.next()) |document| {
            const path = document.key_ptr.*;
            if (self.analysis.?.coversPath(path)) continue;
            var covered = false;
            for (self.other_analyses.entries.items) |*entry| {
                if (entry.snapshot.coversPath(path) and try self.analysisReusable(&entry.snapshot, entry.watched_revision)) {
                    covered = true;
                    break;
                }
            }
            if (covered) continue;
            var diagnostics = DiagnosticSet.init(self.allocator);
            errdefer diagnostics.deinit();
            var snapshot = try self.buildAnalysis(path, &diagnostics, .semantic, false);
            var snapshot_owned = true;
            errdefer if (snapshot_owned) snapshot.deinit();
            if (!snapshot.coversPath(path)) {
                snapshot.deinit();
                snapshot_owned = false;
                diagnostics.deinit();
                diagnostics = DiagnosticSet.init(self.allocator);
                snapshot = try self.buildSingleDocumentAnalysis(path, &diagnostics);
                snapshot_owned = true;
            }
            try self.other_analyses.put(self.allocator, .{ .snapshot = snapshot, .diagnostics = diagnostics, .watched_revision = self.watched_files_revision });
        }
        var index: usize = 0;
        while (index < self.other_analyses.entries.items.len) {
            const entry = &self.other_analyses.entries.items[index];
            if (entry.snapshot.generation == self.documents.generation and entry.watched_revision == self.watched_files_revision) {
                index += 1;
            } else {
                var removed = self.other_analyses.entries.swapRemove(index);
                removed.deinit();
            }
        }
    }

    fn acceptAnalysisDiagnostics(self: *Server, diagnostics: *DiagnosticSet) !void {
        // Keep the complete diagnostics alongside the accepted analysis generation.
        // Layout hooks may add information absent from the static analysis bag.
        self.analysis_diagnostics.deinit();
        self.analysis_diagnostics = diagnostics.*;
        diagnostics.* = DiagnosticSet.init(self.allocator);
        try self.publishAnalysisDiagnostics(&self.analysis_diagnostics);
    }

    fn publishAnalysisDiagnostics(self: *Server, diagnostics: *DiagnosticSet) !void {
        var combined = DiagnosticSet.init(self.allocator);
        defer combined.deinit();
        if (self.analysis.?.project.lsp.enabled) try combined.appendFrom(diagnostics);
        for (self.other_analyses.entries.items) |*entry| {
            if (entry.snapshot.generation != self.documents.generation or entry.watched_revision != self.watched_files_revision) continue;
            if (entry.snapshot.project.lsp.enabled) try combined.appendFrom(&entry.diagnostics);
        }
        try self.publishDiagnostics(&combined);
        var editor_diagnostics = std.ArrayList(u8).empty;
        defer editor_diagnostics.deinit(self.allocator);
        try diagnostics.appendEditorErrorsJson(self.allocator, &editor_diagnostics);
        try self.editor_diagnostics.store(
            self.allocator,
            &self.analysis.?,
            editor_diagnostics.items,
        );
    }

    fn rebuildImmediately(self: *Server, changed_path: []const u8) !void {
        self.clearPendingRebuild();
        try self.rebuild(changed_path, .configured, false);
    }

    fn rebuildEditorImmediately(self: *Server, changed_path: []const u8) !void {
        self.clearPendingRebuild();
        if (try self.completeRetainedEditor(changed_path)) return;
        try self.rebuild(changed_path, .required, false);
    }

    fn completeRetainedEditor(self: *Server, changed_path: []const u8) !bool {
        const snapshot = if (self.analysis) |*value| value else return false;
        if (snapshot.generation != self.documents.generation or
            self.analysis_revision != self.active_revision or
            !snapshot.coversPath(changed_path) or
            snapshot.layout_output != null or
            snapshot.retained_layout_inputs == null)
        {
            return false;
        }

        const render_cache_dir = snapshot.project.render_cache_dir orelse return false;
        var diagnostics = DiagnosticSet.init(self.allocator);
        defer diagnostics.deinit();
        var layout_context = AnalysisLayoutContext{
            .server = self,
            .include_editor_snapshot = true,
            .prefer_translation_patch = false,
            .highlight_languages = snapshot.project.highlight.languages,
            .render_cache_dir = render_cache_dir,
        };
        const completed = try snapshot.completeRetainedLayout(.{
            .context = &layout_context,
            .run = runAnalysisLayout,
        }, .{
            .context = self,
            .is_canceled = analysisCanceled,
        });
        if (!completed) return false;
        try self.checkCanceled();
        try diagnostics.addAnalysisBag(&snapshot.diagnostics);
        try self.acceptAnalysisDiagnostics(&diagnostics);
        return true;
    }

    fn acceptCurrentRevision(self: *Server) void {
        if (self.pending_rebuild_path != null) {
            self.pending_rebuild_revision = self.active_revision;
            return;
        }
        if (self.analysis) |*snapshot| {
            if (snapshot.generation == self.documents.generation) self.analysis_revision = self.active_revision;
        }
    }

    fn republishCurrentDiagnostics(self: *Server) !void {
        const snapshot = if (self.analysis) |*value| value else return;
        if (snapshot.generation != self.documents.generation or self.analysis_revision != self.active_revision) return;
        try self.publishAnalysisDiagnostics(&self.analysis_diagnostics);
    }

    fn scheduleRebuild(self: *Server, changed_path: []const u8) !void {
        try self.scheduleRebuildWithDisplayMode(changed_path, false);
    }

    fn scheduleTranslationPatchRebuild(self: *Server, changed_path: []const u8) !void {
        try self.scheduleRebuildWithDisplayMode(changed_path, true);
    }

    fn scheduleRebuildWithDisplayMode(self: *Server, changed_path: []const u8, prefer_translation_patch: bool) !void {
        try self.enqueueRebuild(changed_path, if (prefer_translation_patch) .required else .configured, prefer_translation_patch, analysis_delay_ms);
    }

    fn enqueueRebuild(self: *Server, changed_path: []const u8, layout_build: LayoutBuildMode, prefer_translation_patch: bool, delay_ms: u64) !void {
        const owned_path = try self.allocator.dupe(u8, changed_path);
        errdefer self.allocator.free(owned_path);
        self.clearPendingRebuild();
        self.pending_rebuild_path = owned_path;
        self.pending_profile_task = utils.profile.Task.enqueue("lsp.rebuild", .{ .revision = self.active_revision });
        self.pending_rebuild_due_ms = saturatedAddMillis(monotonicMillis(), delay_ms);
        self.pending_rebuild_revision = self.active_revision;
        self.pending_rebuild_translation_patch = prefer_translation_patch;
        self.pending_rebuild_layout_build = layout_build;
    }

    fn flushPendingRebuild(self: *Server, layout_build: LayoutBuildMode) !void {
        const path = self.pending_rebuild_path orelse return;
        defer self.allocator.free(path);
        const revision = self.pending_rebuild_revision;
        var profile_operation = self.pending_profile_task.run();
        self.pending_profile_task = .{};
        defer profile_operation.finish();
        const prefer_translation_patch = self.pending_rebuild_translation_patch;
        const required_layout = layout_build == .required or self.pending_rebuild_layout_build == .required;
        self.pending_rebuild_path = null;
        self.pending_rebuild_due_ms = 0;
        self.pending_rebuild_revision = 0;
        self.pending_rebuild_translation_patch = false;
        self.pending_rebuild_layout_build = .configured;
        const previous_revision = self.active_revision;
        const previous_request = self.active_request;
        self.active_revision = revision;
        if (previous_revision != revision) self.active_request = null;
        defer {
            self.active_revision = previous_revision;
            self.active_request = previous_request;
        }
        self.rebuild(path, if (required_layout) .required else .configured, prefer_translation_patch) catch |err| {
            profile_operation.outcome = if (err == error.Canceled) .canceled else .failed;
            return err;
        };
    }

    fn flushPendingRebuildIfDue(self: *Server) !void {
        if (self.pending_rebuild_path == null) return;
        if (monotonicMillis() < self.pending_rebuild_due_ms) return;
        try self.flushPendingRebuild(self.pendingLayoutBuildMode());
    }

    fn pendingLayoutBuildMode(self: *const Server) LayoutBuildMode {
        return self.pending_rebuild_layout_build;
    }

    fn pendingRebuildPollTimeout(self: *const Server) ?u64 {
        if (self.pending_rebuild_path == null) return null;
        const now = monotonicMillis();
        if (now >= self.pending_rebuild_due_ms) return 0;
        return self.pending_rebuild_due_ms - now;
    }

    fn clearPendingRebuild(self: *Server) void {
        if (self.pending_rebuild_path) |path| {
            self.pending_profile_task.discard();
            self.allocator.free(path);
        }
        self.pending_rebuild_path = null;
        self.pending_rebuild_due_ms = 0;
        self.pending_rebuild_revision = 0;
        self.pending_rebuild_translation_patch = false;
        self.pending_rebuild_layout_build = .configured;
    }

    fn rememberGeneratedEdit(self: *Server, edit: *const feature_edit.GeneratedEdit) !void {
        self.clearGeneratedEdit();
        self.generated_edit = try PendingGeneratedEdit.init(
            self.allocator,
            edit,
            self.watched_files_revision,
        );
    }

    fn generatedEditMatches(self: *Server, path: []const u8) bool {
        const generated = if (self.generated_edit) |*value| &value.edit else return false;
        const current_source = self.documents.sourceForPath(path) orelse return false;
        if (generated.base_generation == std.math.maxInt(u64)) return false;
        return std.mem.eql(u8, generated.path, path) and
            std.mem.eql(u8, generated.source, current_source) and
            self.documents.generation == generated.base_generation + 1;
    }

    fn generatedEditRequiresFullRebuild(self: *Server) !bool {
        const snapshot = if (self.analysis) |*value| value else return true;
        if (!try self.sourceInputsMatch(snapshot)) return true;
        const generated = if (self.generated_edit) |*value| value else return true;
        return generated.watched_files_revision != self.watched_files_revision or
            self.pending_rebuild_path != null;
    }

    fn clearGeneratedEdit(self: *Server) void {
        if (self.generated_edit) |*generated| generated.deinit(self.allocator);
        self.generated_edit = null;
    }

    fn tryApplyGeneratedEdit(self: *Server, path: []const u8) !bool {
        const pending = if (self.generated_edit) |*value| value else return false;
        if (pending.watched_files_revision != self.watched_files_revision or self.pending_rebuild_path != null) return false;
        const snapshot = if (self.analysis) |*value| value else return false;
        if (!try editor_reuse.apply(.{
            .allocator = self.allocator,
            .io = self.io,
            .resource_cache = &self.render_resource_cache,
            .highlight_cache = &self.highlight_cache,
            .text_cache = &self.text_shape_cache,
            .cancellation = .{ .context = self, .is_canceled = analysisCanceled },
        }, snapshot, path, &pending.edit, self.documents.generation)) return false;
        self.analysis_revision = self.active_revision;
        var diagnostics = DiagnosticSet.init(self.allocator);
        defer diagnostics.deinit();
        try diagnostics.addAnalysisBag(&snapshot.diagnostics);
        try self.acceptAnalysisDiagnostics(&diagnostics);
        return true;
    }

    const WorkStatus = enum {
        current,
        canceled,
        content_modified,
    };

    fn workStatus(self: *const Server) WorkStatus {
        if (self.active_request) |request| {
            if (request.canceled.load(.acquire)) return .canceled;
        }
        if (self.active_revision != self.ingress.revision.load(.acquire)) return .content_modified;
        return .current;
    }

    fn checkCanceled(self: *const Server) !void {
        if (self.workStatus() != .current) return error.Canceled;
    }

    /// Returns true after sending a successful result.
    fn respondResult(self: *Server, id: ?JsonValue, result_json: []const u8) !bool {
        switch (self.workStatus()) {
            .current => {
                try respond(self.allocator, id, result_json);
                return true;
            },
            .canceled => try respondError(self.allocator, id, -32800, "request cancelled"),
            .content_modified => try respondError(self.allocator, id, -32801, "content modified"),
        }
        return false;
    }

    /// Physical source queries read documents in protocol order. Subsequent
    /// edits may cancel the client's request, but do not invalidate this result
    /// through the analysis revision shared by all open documents.
    fn respondSourceResult(self: *Server, id: ?JsonValue, result_json: []const u8) !void {
        if (self.active_request) |request| {
            if (request.canceled.load(.acquire)) {
                try respondError(self.allocator, id, -32800, "request cancelled");
                return;
            }
        }
        try respond(self.allocator, id, result_json);
    }

    fn respondCanceled(self: *Server, id_json: []const u8) !void {
        switch (self.workStatus()) {
            .current, .canceled => try protocol.respondErrorId(self.allocator, id_json, -32800, "request cancelled"),
            .content_modified => try protocol.respondErrorId(self.allocator, id_json, -32801, "content modified"),
        }
    }

    fn buildAnalysis(
        self: *Server,
        changed_path: []const u8,
        diagnostics: *DiagnosticSet,
        layout_build: LayoutBuildMode,
        prefer_translation_patch: bool,
    ) !AnalysisSnapshot {
        return try self.buildAnalysisWithOverride(changed_path, diagnostics, null, layout_build, prefer_translation_patch);
    }

    const SourceOverride = struct {
        path: []const u8,
        source: []const u8,
    };

    fn buildAnalysisWithOverride(
        self: *Server,
        changed_path: []const u8,
        diagnostics: *DiagnosticSet,
        source_override: ?SourceOverride,
        layout_build: LayoutBuildMode,
        prefer_translation_patch: bool,
    ) !AnalysisSnapshot {
        try self.checkCanceled();
        const changed_abs = try project.absolutePath(self.allocator, changed_path);
        defer self.allocator.free(changed_abs);
        const changed_dir = std.fs.path.dirname(changed_abs) orelse ".";

        var source_inputs = utils.FileInputs.init(self.allocator);
        var owns_source_inputs = true;
        defer if (owns_source_inputs) source_inputs.deinit();
        source_inputs.observer = editor_reuse.inputs.observer(&self.render_resource_cache);
        // The project of a document is the one `ss render` would use from its
        // directory. A configuration that fails to load is reported, and the
        // document is analysed on its own meanwhile.
        var config_failure = project.Failure{};
        defer config_failure.deinit(self.allocator);
        var config_error: ?anyerror = null;
        var resolved: ?project.Resolved = project.resolve(self.allocator, self.io, .{
            .search_dir = changed_dir,
            .inputs = &source_inputs,
        }, &config_failure) catch |err| blk: {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            if (config_failure.config_path != null) config_error = err else if (err != error.MissingInputPath) return err;
            break :blk null;
        };
        defer if (resolved) |*value| value.deinit(self.allocator);
        try self.checkCanceled();

        const include_layout = switch (layout_build) {
            .configured => if (resolved) |value| value.wysiwyg.refresh_automatically else true,
            .required => true,
            .semantic, .single_document => false,
        };
        var default_highlight: ?utils.highlight.Config = null;
        defer if (default_highlight) |*cfg| cfg.deinit(self.allocator);
        const highlight = if (resolved) |*value| value.highlight else blk: {
            default_highlight = try utils.highlight.defaultConfig(self.allocator);
            break :blk default_highlight.?;
        };
        try self.checkCanceled();
        var selected_entry = if (layout_build != .single_document and resolved != null) resolved.?.entry_path else changed_abs;
        if (layout_build != .single_document and resolved == null) {
            // Included files borrow the enclosing module's declarations even
            // when the project is opened without an ss.toml file.
            if (self.analysis) |*current| {
                if (current.moduleForPath(changed_abs)) |module| {
                    if (module.source_offset != 0) selected_entry = current.project.entry_path;
                }
            }
            if (std.mem.eql(u8, selected_entry, changed_abs)) {
                for (self.other_analyses.entries.items) |*entry| {
                    const module = entry.snapshot.moduleForPath(changed_abs) orelse continue;
                    if (module.source_offset == 0) continue;
                    selected_entry = entry.snapshot.project.entry_path;
                    break;
                }
            }
        }
        if (layout_build == .semantic) {
            if (self.analysis) |*current| {
                if (std.mem.eql(u8, current.project.entry_path, selected_entry) and
                    try self.analysisReusable(current, self.analysis_watched_revision) and !current.coversPath(changed_abs)) selected_entry = changed_abs;
            }
            for (self.other_analyses.entries.items) |*entry| {
                if (std.mem.eql(u8, entry.snapshot.project.entry_path, selected_entry) and
                    try self.analysisReusable(&entry.snapshot, entry.watched_revision) and !entry.snapshot.coversPath(changed_abs))
                {
                    selected_entry = changed_abs;
                    break;
                }
            }
        }
        const entry_path = try self.allocator.dupe(u8, selected_entry);
        defer self.allocator.free(entry_path);
        const asset_base_dir = if (resolved) |value| try self.allocator.dupe(u8, value.asset_base_dir) else try dirnameAlloc(self.allocator, entry_path);
        defer self.allocator.free(asset_base_dir);
        // A document without ss.toml is the project of its directory, as in `ss render`.
        const render_cache_dir = if (resolved) |value| try self.allocator.dupe(u8, value.render_cache_dir) else try standaloneRenderCacheDir(self.allocator, self.io, entry_path);
        defer self.allocator.free(render_cache_dir);

        var sources = analysis_snapshot_api.SourceSet.init(self.allocator, self.io);
        defer sources.deinit();
        sources.file_inputs = &source_inputs;
        try self.documents.fillOverlay(&sources.overlay);
        if (source_override) |override| try sources.put(override.path, override.source);
        try self.checkCanceled();

        var layout_context = AnalysisLayoutContext{
            .server = self,
            .include_editor_snapshot = include_layout,
            .prefer_translation_patch = prefer_translation_patch,
            .highlight_languages = highlight.languages,
            .render_cache_dir = render_cache_dir,
        };
        if (source_override == null) {
            for (self.other_analyses.entries.items, 0..) |*entry, index| {
                if (!std.mem.eql(u8, entry.snapshot.project.entry_path, entry_path) or
                    !try self.analysisReusable(&entry.snapshot, entry.watched_revision)) continue;
                var retained = self.other_analyses.entries.swapRemove(index);
                defer retained.diagnostics.deinit();
                errdefer retained.snapshot.deinit();
                try diagnostics.appendFrom(&retained.diagnostics);
                if (include_layout and retained.snapshot.layout_output == null) {
                    _ = try retained.snapshot.completeRetainedLayout(.{
                        .context = &layout_context,
                        .run = runAnalysisLayout,
                    }, .{ .context = self, .is_canceled = analysisCanceled });
                    var added = DiagnosticSet.init(self.allocator);
                    defer added.deinit();
                    try added.addAnalysisBag(&retained.snapshot.diagnostics);
                    try diagnostics.appendFrom(&added);
                }
                return retained.snapshot;
            }
        }
        var analysis_snapshot = try analysis_snapshot_api.build(self.allocator, &sources, entry_path, asset_base_dir, .{
            .generation = self.documents.generation,
            .project = .{
                .project_file = if (resolved) |value| value.project_file else null,
                .highlight = highlight,
                .lsp = if (resolved) |value| value.lsp else .{},
                .wysiwyg = if (resolved) |value| value.wysiwyg else .{},
                .page_guide = if (resolved) |value| value.page_guide else .{},
                .paste_image = if (resolved) |value| value.paste_image else .{},
                .cache = if (resolved) |value| value.cache else .{},
                .render_cache_dir = render_cache_dir,
            },
            .layout_hook = if (include_layout) .{
                .context = &layout_context,
                .run = runAnalysisLayout,
            } else null,
            .cancellation = .{
                .context = self,
                .is_canceled = analysisCanceled,
            },
            .embedded_cache = &self.embedded_cache,
            .retain_layout_inputs = !include_layout,
            .retain_evaluated_layout_state = include_layout and self.wysiwyg_paths.count() != 0,
        });
        errdefer analysis_snapshot.deinit();
        source_inputs.observer = null;
        analysis_snapshot.source_inputs = source_inputs;
        owns_source_inputs = false;
        if (config_error) |err| try self.addProjectConfigDiagnostic(&analysis_snapshot.diagnostics, config_failure.config_path.?, err);
        try diagnostics.addAnalysisBag(&analysis_snapshot.diagnostics);
        return analysis_snapshot;
    }

    fn buildSingleDocumentAnalysis(self: *Server, changed_path: []const u8, diagnostics: *DiagnosticSet) !AnalysisSnapshot {
        return self.buildAnalysis(changed_path, diagnostics, .single_document, false);
    }

    fn addProjectConfigDiagnostic(self: *Server, diagnostics: *analysis.diagnostics.DiagnosticBag, path: []const u8, err: anyerror) !void {
        var owned_source: ?[]u8 = null;
        defer if (owned_source) |text| self.allocator.free(text);
        const text = self.documents.sourceForPath(path) orelse blk: {
            owned_source = utils.fs.readFileAlloc(self.io, self.allocator, path) catch |read_err| switch (read_err) {
                error.OutOfMemory => return read_err,
                else => null,
            };
            break :blk owned_source orelse "";
        };
        var reason_buf: [256]u8 = undefined;
        var failure_buf: [512]u8 = undefined;
        const failure = catalog.projectFileError(&failure_buf, err, path, utils.err.formatErrorReason(&reason_buf, err));
        const diagnostic = project.configErrorDiagnostic(text, err);
        var message_buf: [1024]u8 = undefined;
        const message = if (diagnostic.message().len == 0) failure.message else try std.fmt.bufPrint(&message_buf, "{s}: {s}", .{ failure.message, diagnostic.message() });
        try diagnostics.add(path, text, .@"error", @tagName(failure.code), message, diagnostic.span, null);
    }

    fn clearChangedDocumentDiagnostics(self: *Server, uri: []const u8) !void {
        try self.sendEmptyDiagnostics(uri, self.documents.versionForUri(uri));
        try putStringSet(self.allocator, &self.published_diagnostic_uris, uri);
    }

    fn sendEmptyDiagnostics(self: *Server, uri: []const u8, version: ?i64) !void {
        try self.checkCanceled();
        var body = std.ArrayList(u8).empty;
        defer body.deinit(self.allocator);
        try body.appendSlice(self.allocator, "{\"uri\":");
        try appendJsonString(self.allocator, &body, uri);
        if (version) |value| {
            try body.appendSlice(self.allocator, ",\"version\":");
            try protocol.appendInt(self.allocator, &body, value);
        }
        try body.appendSlice(self.allocator, ",\"diagnostics\":[]}");
        try sendNotification(self.allocator, "textDocument/publishDiagnostics", body.items);
    }

    fn publishDiagnostics(self: *Server, diagnostics: *DiagnosticSet) !void {
        try self.checkCanceled();
        var grouped = std.StringHashMap(std.ArrayList(usize)).init(self.allocator);
        defer {
            var it = grouped.iterator();
            while (it.next()) |entry| entry.value_ptr.deinit(self.allocator);
            grouped.deinit();
        }

        for (diagnostics.items.items, 0..) |item, index| {
            const gop = try grouped.getOrPut(item.uri);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.allocator, index);
        }

        var current_published = std.StringHashMap(void).init(self.allocator);
        errdefer lsp_state.deinitStringSet(self.allocator, &current_published);

        var it = grouped.iterator();
        while (it.next()) |entry| {
            try self.checkCanceled();
            var body = std.ArrayList(u8).empty;
            defer body.deinit(self.allocator);
            try body.appendSlice(self.allocator, "{\"uri\":");
            try appendJsonString(self.allocator, &body, entry.key_ptr.*);
            if (self.documents.versionForUri(entry.key_ptr.*)) |version| {
                try body.appendSlice(self.allocator, ",\"version\":");
                try protocol.appendInt(self.allocator, &body, version);
            }
            try body.appendSlice(self.allocator, ",\"diagnostics\":[");
            for (entry.value_ptr.items, 0..) |diag_index, i| {
                if (i != 0) try body.append(self.allocator, ',');
                try diagnostics.items.items[diag_index].appendJson(self.allocator, &body);
            }
            try body.appendSlice(self.allocator, "]}");
            try sendNotification(self.allocator, "textDocument/publishDiagnostics", body.items);
            try putStringSet(self.allocator, &current_published, entry.key_ptr.*);
        }

        var doc_iterator = self.documents.iterator();
        while (doc_iterator.next()) |entry| {
            try self.checkCanceled();
            const uri = try uriFromPath(self.allocator, entry.key_ptr.*);
            defer self.allocator.free(uri);
            if (current_published.contains(uri)) continue;
            try self.sendEmptyDiagnostics(uri, self.documents.versionForPath(entry.key_ptr.*));
            try putStringSet(self.allocator, &current_published, uri);
        }

        var previous_iterator = self.published_diagnostic_uris.iterator();
        while (previous_iterator.next()) |entry| {
            try self.checkCanceled();
            if (current_published.contains(entry.key_ptr.*)) continue;
            try self.sendEmptyDiagnostics(entry.key_ptr.*, null);
        }

        lsp_state.deinitStringSet(self.allocator, &self.published_diagnostic_uris);
        self.published_diagnostic_uris = current_published;
    }
};

/// Whether `[editor.lsp] enabled` holds for the project of the document in
/// `params`, so that features answered from the text alone are gated
/// without building an analysis: the analysis covering the document, else
/// the ss.toml `ss render` would use from the document's directory, else
/// the default.
fn lspEnabledForParams(server: *Server, params: ?protocol.JsonValue) !bool {
    const doc_path = try protocol.docPathFromParams(server.allocator, params) orelse return true;
    defer server.allocator.free(doc_path);
    if (!std.fs.path.isAbsolute(doc_path)) return true;
    if (server.analysis) |*snapshot| {
        if (snapshot.coversPath(doc_path)) return lsp_state.featureEnabledForAnalysis(snapshot);
    }
    for (server.other_analyses.entries.items) |*entry| {
        if (entry.snapshot.coversPath(doc_path)) return lsp_state.featureEnabledForAnalysis(&entry.snapshot);
    }
    var resolved = project.resolve(server.allocator, server.io, .{
        .search_dir = std.fs.path.dirname(doc_path) orelse return true,
    }, null) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        // No project, or one whose configuration fails to load: the
        // analysis reports the failure and the defaults apply meanwhile.
        else => return true,
    };
    defer resolved.deinit(server.allocator);
    return resolved.lsp.enabled;
}

fn analysisProvider(server: *Server) lsp_state.AnalysisProvider {
    return .{
        .context = server,
        .current = if (server.analysis) |*snapshot| snapshot else null,
        .cancellation = .{
            .context = server,
            .is_canceled = analysisCanceled,
        },
        .resolve = resolveAnalysisForFeature,
    };
}

fn analysisCanceled(context: *const anyopaque) bool {
    const server: *const Server = @ptrCast(@alignCast(context));
    return server.workStatus() != .current or (if (server.query_budget) |budget| budget.expired() else false);
}

fn resolveAnalysisForFeature(context: *anyopaque, path: []const u8, options: ?analysis_query.types.QueryOptions) !?*AnalysisSnapshot {
    const server: *Server = @ptrCast(@alignCast(context));
    try server.checkCanceled();
    if (server.analysis) |*snapshot| {
        if (snapshot.coversPath(path) and try server.analysisReusable(snapshot, server.analysis_watched_revision)) return snapshot;
    }
    for (server.other_analyses.entries.items) |*entry| {
        if (entry.snapshot.coversPath(path) and try server.analysisReusable(&entry.snapshot, entry.watched_revision)) return &entry.snapshot;
    }
    const previous_budget = server.query_budget;
    defer server.query_budget = previous_budget;
    if (options) |opts| {
        // Work cancellation is checked independently; avoid a recursive token.
        var budget_options = opts;
        budget_options.cancellation = null;
        server.query_budget = analysis_query.types.QueryBudget.start(budget_options);
    }
    return buildSharedAnalysis(server, path) catch |err| {
        try server.checkCanceled();
        if (err != error.Canceled) return err;
        if (server.pending_rebuild_path == null) try server.enqueueRebuild(path, .configured, false, analysis_delay_ms);
        return null;
    };
}

fn buildSharedAnalysis(server: *Server, path: []const u8) !*AnalysisSnapshot {
    var diagnostics = DiagnosticSet.init(server.allocator);
    errdefer diagnostics.deinit();
    var snapshot = try server.buildAnalysis(path, &diagnostics, .semantic, false);
    var snapshot_owned = true;
    errdefer if (snapshot_owned) snapshot.deinit();
    if (!snapshot.coversPath(path)) {
        // Retain the configured entry too, even when this file is independent.
        try server.other_analyses.put(server.allocator, .{ .snapshot = snapshot, .diagnostics = diagnostics, .watched_revision = server.watched_files_revision });
        snapshot_owned = false;
        diagnostics = DiagnosticSet.init(server.allocator);
        snapshot = try server.buildSingleDocumentAnalysis(path, &diagnostics);
        snapshot_owned = true;
    }
    try server.other_analyses.put(server.allocator, .{ .snapshot = snapshot, .diagnostics = diagnostics, .watched_revision = server.watched_files_revision });
    for (server.other_analyses.entries.items) |*entry| {
        if (std.mem.eql(u8, entry.snapshot.project.entry_path, snapshot.project.entry_path)) return &entry.snapshot;
    }
    unreachable;
}

const AnalysisLayoutContext = struct {
    server: *Server,
    include_editor_snapshot: bool,
    prefer_translation_patch: bool,
    highlight_languages: []const utils.highlight.Language,
    render_cache_dir: []const u8,
};

fn standaloneRenderCacheDir(allocator: std.mem.Allocator, io: std.Io, entry_path: []const u8) ![]u8 {
    const partition = try utils.user_cache.projectDir(allocator, io, std.fs.path.dirname(entry_path) orelse ".");
    defer allocator.free(partition);
    return utils.render_cache.dirIn(allocator, partition);
}

fn rememberGeneratedEdit(context: *anyopaque, edit: *const feature_edit.GeneratedEdit) !void {
    const server: *Server = @ptrCast(@alignCast(context));
    try server.rememberGeneratedEdit(edit);
}

const AnalysisLayoutTaskResult = union(enum) {
    layout: anyerror!analysis_snapshot_api.LayoutHookOutput,
    canceled: void,
};

fn runAnalysisLayout(context: *anyopaque, state: *core.DocumentState, graph: *const analysis.execution.ExecutionGraph) !analysis_snapshot_api.LayoutHookOutput {
    const hook: *AnalysisLayoutContext = @ptrCast(@alignCast(context));
    try hook.server.checkCanceled();

    var result_buffer: [2]AnalysisLayoutTaskResult = undefined;
    var tasks = std.Io.Select(AnalysisLayoutTaskResult).init(hook.server.io, &result_buffer);
    try utils.profile.concurrent(&tasks, .layout, runAnalysisLayoutWork, .{ context, state, graph });
    defer cancelAnalysisLayoutTasks(&tasks, state.allocator);
    try tasks.concurrent(.canceled, waitForAnalysisCancellation, .{hook.server});

    return switch (try tasks.await()) {
        .layout => |result| try result,
        .canceled => error.Canceled,
    };
}

fn runAnalysisLayoutWork(context: *anyopaque, state: *core.DocumentState, graph: *const analysis.execution.ExecutionGraph) !analysis_snapshot_api.LayoutHookOutput {
    const hook: *AnalysisLayoutContext = @ptrCast(@alignCast(context));
    try hook.server.checkCanceled();
    var render_cache_lease = try utils.render_cache.Lease.acquire(hook.server.io, hook.render_cache_dir);
    defer render_cache_lease.deinit();
    var external_inputs = utils.FileInputs.init(state.allocator);
    external_inputs.observer = editor_reuse.inputs.observer(&hook.server.render_resource_cache);
    var external_inputs_owned = true;
    defer if (external_inputs_owned) external_inputs.deinit();
    state.file_inputs = &external_inputs;
    defer state.file_inputs = null;
    try recordLayoutInputs(hook, state, &external_inputs);
    const layout_start = utils.profile.start();
    var prepared = try app_layout.evaluateAndSolvePreparedPages(hook.server.io, state, graph, .{
        .cache_dir = hook.render_cache_dir,
        .highlight_languages = hook.highlight_languages,
        .resource_cache = &hook.server.render_resource_cache,
        .highlight_cache = &hook.server.highlight_cache,
        .text_cache = &hook.server.text_shape_cache,
        .cancellation = .{
            .context = hook.server,
            .is_canceled = analysisCanceled,
        },
    });
    utils.profile.recordWysiwyg(.evaluate_solve, layout_start);
    var prepared_owned = true;
    defer if (prepared_owned) prepared.deinit(state.allocator);
    try hook.server.checkCanceled();
    const conflicts_json = try core.layout.conflicts.toJson(state.allocator, state, &prepared.layouts);
    errdefer state.allocator.free(conflicts_json);
    const layout_valid = if (prepared.layouts.validate()) |_| true else |_| false;
    if (!layout_valid or !hook.include_editor_snapshot or hook.server.wysiwyg_paths.count() == 0) {
        prepared_owned = false;
        return .{ .conflicts_json = conflicts_json, .reuse_inputs = prepared };
    }

    if (try reuseLayoutPreview(hook, state, &prepared, &external_inputs, conflicts_json)) |result| {
        var output = result;
        external_inputs.observer = null;
        prepared.external_inputs = external_inputs;
        external_inputs_owned = false;
        output.reuse_inputs = prepared;
        prepared_owned = false;
        return output;
    }

    const editor = try buildLayoutPreview(hook, state, &prepared, &external_inputs, conflicts_json);
    external_inputs.observer = null;
    prepared.external_inputs = external_inputs;
    external_inputs_owned = false;
    prepared_owned = false;
    return .{
        .reuse_inputs = prepared,
        .editor = editor,
        .conflicts_json = conflicts_json,
    };
}

fn recordLayoutInputs(hook: *const AnalysisLayoutContext, state: *const core.DocumentState, external_inputs: *utils.FileInputs) !void {
    try editor_reuse.inputs.recordHighlightQueries(external_inputs, hook.highlight_languages);
    for (state.modules.entries.items) |module| {
        for (module.syntax.source_files.items) |file| {
            if (hook.server.documents.sourceForPath(file.path) == null) try editor_reuse.inputs.recordSource(external_inputs, file.path, file.source);
        }
        const path = module.path orelse continue;
        if (hook.server.documents.sourceForPath(path) == null) {
            try editor_reuse.inputs.recordSource(external_inputs, path, module.original_source orelse module.source);
        }
    }
}

fn reuseLayoutPreview(hook: *const AnalysisLayoutContext, state: *core.DocumentState, prepared: *const app_layout.EvaluatedPreparedPages, external_inputs: *utils.FileInputs, conflicts_json: []u8) !?analysis_snapshot_api.LayoutHookOutput {
    if (!hook.prefer_translation_patch) return null;
    const previous = if (hook.server.analysis) |*value| value else return null;
    const retained = if (previous.retained_layout_state) |*value| value else return null;
    const inputs = if (retained.reuse_inputs) |*value| value else return null;
    const previous_inputs = if (inputs.external_inputs) |*value| value else return null;
    const cache = &hook.server.render_resource_cache;
    if (!try editor_reuse.inputs.matches(previous_inputs, cache)) return null;
    // Rendering may have observed files that page preparation did not reopen.
    for (previous_inputs.ordered.items) |input| try external_inputs.record(".", input.path, input.kind);
    if (!try editor_reuse.inputs.matches(external_inputs, cache) or
        !try editor_reuse.inputs.matches(previous_inputs, cache)) return null;
    return editor_reuse.translateRebuilt(state.allocator, state, prepared, previous, hook.server.documents.generation, conflicts_json);
}

fn buildLayoutPreview(hook: *const AnalysisLayoutContext, state: *core.DocumentState, prepared: *const app_layout.EvaluatedPreparedPages, external_inputs: *utils.FileInputs, conflicts_json: []u8) !editor_snapshot.Output {
    const render_start = utils.profile.start();
    var render_ir = try render_compiler.compile(state.allocator, hook.server.io, state, &prepared.pages, &prepared.layouts, .{
        .jobs = 1,
        .cache_dir = hook.render_cache_dir,
        .highlight_languages = hook.highlight_languages,
        .resource_cache = &hook.server.render_resource_cache,
        .highlight_cache = &hook.server.highlight_cache,
        .text_cache = &hook.server.text_shape_cache,
        .page_cache = &hook.server.render_page_cache,
        .font_environment = prepared.font_environment,
    });
    utils.profile.recordWysiwyg(.render_compile, render_start);
    defer render_ir.deinit(state.allocator);
    try hook.server.checkCanceled();
    const snapshot_start = utils.profile.start();
    defer utils.profile.recordWysiwyg(.snapshot, snapshot_start);
    external_inputs.observations_complete = try editor_reuse.inputs.matches(external_inputs, &hook.server.render_resource_cache);
    return try editor_snapshot.build(
        state.allocator,
        hook.server.io,
        state,
        &render_ir,
        hook.server.documents.generation,
        conflicts_json,
        &hook.server.editor_snapshot_cache,
        hook.render_cache_dir,
    );
}

fn waitForAnalysisCancellation(server: *Server) void {
    while (server.workStatus() == .current) {
        std.Io.sleep(server.io, std.Io.Duration.fromMilliseconds(10), .awake) catch return;
    }
}

fn cancelAnalysisLayoutTasks(tasks: *std.Io.Select(AnalysisLayoutTaskResult), allocator: std.mem.Allocator) void {
    while (tasks.cancel()) |result| switch (result) {
        .layout => |layout_result| {
            var output = layout_result catch continue;
            output.deinit(allocator);
        },
        .canceled => {},
    };
}

fn putStringSet(allocator: std.mem.Allocator, set: *std.StringHashMap(void), value: []const u8) !void {
    if (set.contains(value)) return;
    const owned = try allocator.dupe(u8, value);
    errdefer allocator.free(owned);
    try set.put(owned, {});
}

pub fn run(io: std.Io, allocator: std.mem.Allocator) !void {
    var ingress: transport.Ingress = undefined;
    ingress.init(allocator, io);
    defer ingress.deinit();

    var reader = try io.concurrent(transport.Ingress.read, .{&ingress});
    defer {
        ingress.stop();
        reader.cancel(io);
    }
    try runWorker(io, allocator, &ingress);
    if (ingress.readFailed()) return error.ReadFailed;
}

fn runWorker(io: std.Io, allocator: std.mem.Allocator, ingress: *transport.Ingress) !void {
    var server = Server.init(io, allocator, ingress);
    defer server.deinit();

    while (!server.exiting) {
        server.flushPendingRebuildIfDue() catch |err| switch (err) {
            error.Canceled => {},
            else => return err,
        };

        const envelope = try ingress.next(server.pendingRebuildPollTimeout());
        if (envelope) |value| {
            try processEnvelope(&server, value);
            continue;
        }
        if (ingress.isFinished()) break;
    }
}

fn processEnvelope(server: *Server, value: transport.Envelope) !void {
    var envelope = value;
    defer envelope.deinit(server.ingress);
    var profile_operation = envelope.profile_task.run();
    envelope.profile_task = .{};
    defer {
        if (profile_operation.outcome == .success) {
            if (envelope.request) |request| {
                if (request.state.canceled.load(.acquire)) profile_operation.outcome = .canceled;
            }
            if (profile_operation.outcome == .success and envelope.revision != server.ingress.revision.load(.acquire)) profile_operation.outcome = .superseded;
        }
        utils.profile.counter("document.generation", server.documents.generation);
        profile_operation.finish();
    }
    errdefer profile_operation.outcome = .failed;

    server.active_revision = envelope.revision;
    server.active_request = if (envelope.request) |request| request.state else null;
    defer {
        server.active_revision = server.ingress.revision.load(.acquire);
        server.active_request = null;
    }

    switch (envelope.payload) {
        .parse_error => {
            try protocol.respondError(server.allocator, null, -32700, "Parse error");
            return;
        },
        .message => |*message| handleMessage(server, &message.value) catch |err| switch (err) {
            error.Canceled => {
                profile_operation.outcome = if (server.workStatus() == .content_modified) .superseded else .canceled;
                if (envelope.request) |request| try server.respondCanceled(request.key);
            },
            error.InvalidParams => {
                profile_operation.outcome = .failed;
                if (envelope.request) |request| {
                    try protocol.respondErrorId(server.allocator, request.key, -32602, "Invalid params");
                } else {
                    server.acceptCurrentRevision();
                }
            },
            error.OutOfMemory, error.WriteFailed => return err,
            else => {
                // Requests own their temporary state and unwind it before this
                // boundary. Failed notifications may have mutated shared state.
                profile_operation.outcome = .failed;
                const request = envelope.request orelse return err;
                try protocol.respondErrorId(server.allocator, request.key, -32603, @errorName(err));
            },
        },
    }
}

fn handleMessage(server: *Server, message: *const JsonValue) !void {
    if (message.* != .object) {
        try protocol.respondError(server.allocator, null, -32600, "Invalid Request");
        return;
    }
    const root = message.object;
    const id = if (utils.json.fieldValue(&root, "id")) |value| value.* else null;
    const rpc_version = stringField(&root, "jsonrpc") orelse {
        try respondError(server.allocator, id, -32600, "Invalid Request");
        return;
    };
    const method = stringField(&root, "method") orelse {
        try respondError(server.allocator, id, -32600, "Invalid Request");
        return;
    };
    if (!std.mem.eql(u8, rpc_version, "2.0")) {
        try respondError(server.allocator, id, -32600, "Invalid Request");
        return;
    }
    const params = if (utils.json.fieldValue(&root, "params")) |value| value.* else null;

    if (std.mem.eql(u8, method, "ss/profile")) {
        if (!try utils.profile.checkpoint()) return error.InvalidParams;
        try respond(server.allocator, id, "{\"schema\":1,\"kind\":\"ss-profile\",\"written\":true}");
        return;
    }
    if (std.mem.eql(u8, method, "initialize")) {
        server.reveal_page_lenses = clientRevealsPages(params);
        const result = try initializeResult(server.allocator, server.reveal_page_lenses);
        defer server.allocator.free(result);
        try respond(server.allocator, id, result);
        return;
    }
    if (std.mem.eql(u8, method, "shutdown")) {
        try respond(server.allocator, id, "null");
        return;
    }
    if (std.mem.eql(u8, method, "exit")) {
        server.exiting = true;
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/didOpen")) {
        if (params) |p| if (objectField(p, "textDocument")) |doc| {
            if (stringField(doc, "uri")) |uri| {
                const text = stringField(doc, "text") orelse "";
                utils.profile.identifySource(text);
                const path = try server.documents.replaceUri(uri, text, intField(doc, "version"));
                defer server.allocator.free(path);
                try server.scheduleRebuild(path);
            }
        };
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/didChange")) {
        const p = params orelse return error.InvalidParams;
        const doc = objectField(p, "textDocument") orelse return error.InvalidParams;
        const uri = stringField(doc, "uri") orelse return error.InvalidParams;
        const changes = arrayField(p, "contentChanges") orelse return error.InvalidParams;
        const version = try protocol.requiredIntField(doc, "version");
        const path = try server.documents.absolutePathFromUri(uri);
        defer server.allocator.free(path);
        const previous_generation = server.documents.generation;
        _ = try server.documents.applyChangesAtPath(path, changes);
        try server.documents.setVersionAtPath(path, version);
        if (server.documents.generation == previous_generation) {
            server.acceptCurrentRevision();
            try server.republishCurrentDiagnostics();
            return;
        }
        try server.clearChangedDocumentDiagnostics(uri);
        if (server.generatedEditMatches(path)) {
            defer server.clearGeneratedEdit();
            if (try server.generatedEditRequiresFullRebuild()) {
                try server.scheduleRebuild(path);
            } else {
                if (try server.tryApplyGeneratedEdit(path)) return;
                try server.scheduleTranslationPatchRebuild(path);
            }
        } else {
            server.clearGeneratedEdit();
            try server.scheduleRebuild(path);
        }
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/didSave")) {
        if (params) |p| if (objectField(p, "textDocument")) |doc| {
            if (stringField(doc, "uri")) |uri| {
                const path = try server.documents.absolutePathFromUri(uri);
                defer server.allocator.free(path);
                if (server.pending_rebuild_path != null) {
                    server.pending_rebuild_revision = server.active_revision;
                    try server.flushPendingRebuild(server.pendingLayoutBuildMode());
                } else if (server.analysis != null and
                    server.analysis.?.generation == server.documents.generation and
                    server.analysis.?.coversPath(path))
                {
                    server.acceptCurrentRevision();
                } else {
                    try server.rebuildImmediately(path);
                }
            }
        };
        return;
    }
    if (std.mem.eql(u8, method, "workspace/didChangeWatchedFiles")) {
        const previous_watched_revision = server.watched_files_revision;
        server.watched_files_revision +%= 1;
        var relevant = params == null;
        if (params) |p| if (arrayField(p, "changes")) |changes| {
            for (changes.items) |*change| {
                if (change.* != .object) continue;
                const uri = stringField(&change.object, "uri") orelse continue;
                const path = try server.documents.absolutePathFromUri(uri);
                defer server.allocator.free(path);
                if (server.documents.sourceForPath(path) != null) continue;
                if (std.mem.eql(u8, std.fs.path.basename(path), "ss.toml") or
                    std.mem.eql(u8, std.fs.path.basename(path), "ss.lock") or
                    std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".ss"))
                {
                    relevant = true;
                    break;
                }
            }
        };
        if (relevant) {
            if (server.analysis) |*snapshot| {
                const entry_path = try server.allocator.dupe(u8, snapshot.project.entry_path);
                defer server.allocator.free(entry_path);
                try server.scheduleRebuild(entry_path);
            } else {
                server.acceptCurrentRevision();
            }
        } else {
            // Disk notifications for open overlays do not change their source.
            if (server.analysis_watched_revision == previous_watched_revision) server.analysis_watched_revision = server.watched_files_revision;
            for (server.other_analyses.entries.items) |*entry| {
                if (entry.watched_revision == previous_watched_revision) entry.watched_revision = server.watched_files_revision;
            }
            server.acceptCurrentRevision();
        }
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/didClose")) {
        if (params) |p| if (objectField(p, "textDocument")) |doc| {
            if (stringField(doc, "uri")) |uri| {
                if (server.documents.removeUri(uri)) |path| server.allocator.free(path);
            }
        };
        server.other_analyses.deinit(server.allocator);
        server.analysis_watched_revision = std.math.maxInt(u64);
        var remaining = server.documents.iterator();
        if (remaining.next()) |document| {
            try server.scheduleRebuild(document.key_ptr.*);
        } else {
            server.clearPendingRebuild();
            server.acceptCurrentRevision();
        }
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/codeLens") and !server.reveal_page_lenses) {
        // Without the client's command, a lens could not be run.
        try respond(server.allocator, id, "[]");
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/codeLens") or std.mem.eql(u8, method, "ss/pageRanges")) {
        var provider = analysisProvider(server);
        var ctx = feature_symbols.Context{
            .allocator = server.allocator,
            .io = server.io,
            .provider = &provider,
            .documents = &server.documents,
        };
        const result = if (std.mem.eql(u8, method, "textDocument/codeLens"))
            try feature_symbols.codeLenses(&ctx, params)
        else
            try feature_symbols.pageRanges(&ctx, params);
        defer server.allocator.free(result);
        try server.respondSourceResult(id, result);
        return;
    }

    if (id != null) try server.checkCanceled();

    if (std.mem.eql(u8, method, "textDocument/completion")) {
        var provider = analysisProvider(server);
        var ctx = feature_completion.Context{
            .allocator = server.allocator,
            .io = server.io,
            .provider = &provider,
            .documents = &server.documents,
        };
        const result = try feature_completion.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/hover")) {
        var provider = analysisProvider(server);
        var ctx = feature_hover.Context{
            .allocator = server.allocator,
            .provider = &provider,
            .documents = &server.documents,
        };
        const result = try feature_hover.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/signatureHelp")) {
        var provider = analysisProvider(server);
        var ctx = feature_signature_help.Context{
            .allocator = server.allocator,
            .provider = &provider,
            .documents = &server.documents,
        };
        const result = try feature_signature_help.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/definition")) {
        var provider = analysisProvider(server);
        var ctx = feature_definition.Context{
            .io = server.io,
            .allocator = server.allocator,
            .provider = &provider,
            .documents = &server.documents,
        };
        const result = try feature_definition.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/documentSymbol")) {
        var provider = analysisProvider(server);
        var ctx = feature_symbols.Context{
            .allocator = server.allocator,
            .io = server.io,
            .provider = &provider,
            .documents = &server.documents,
        };
        const result = try feature_symbols.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/foldingRange")) {
        var provider = analysisProvider(server);
        var ctx = feature_folding.Context{
            .allocator = server.allocator,
            .provider = &provider,
        };
        const result = try feature_folding.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/semanticTokens/full")) {
        var ctx = feature_tokens.Context{
            .allocator = server.allocator,
            .io = server.io,
            .documents = &server.documents,
            .enabled = try lspEnabledForParams(server, params),
        };
        const result = try feature_tokens.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/documentColor")) {
        var ctx = feature_colors.Context{
            .allocator = server.allocator,
            .io = server.io,
            .documents = &server.documents,
            .enabled = try lspEnabledForParams(server, params),
        };
        const result = try feature_colors.documentColorsResult(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/colorPresentation")) {
        var ctx = feature_colors.Context{
            .allocator = server.allocator,
            .io = server.io,
            .documents = &server.documents,
            .enabled = try lspEnabledForParams(server, params),
        };
        const result = try feature_colors.colorPresentationResult(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/projectSettings")) {
        const result = try feature_project.settingsResult(server.allocator, server.io, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/projectInfo")) {
        var provider = analysisProvider(server);
        var ctx = feature_project.Context{
            .allocator = server.allocator,
            .provider = &provider,
        };
        const result = try feature_project.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/layoutConflicts")) {
        var provider = analysisProvider(server);
        var ctx = feature_layout.Context{
            .io = server.io,
            .allocator = server.allocator,
            .documents = &server.documents,
            .provider = &provider,
            .responses = &server.layout_responses,
        };
        const result = try feature_layout.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/editorSnapshot")) {
        const base_snapshot_id = if (params) |p| switch (p) {
            .object => |*object| stringField(object, "base_snapshot_id") orelse "",
            else => "",
        } else "";
        const doc_path = try protocol.docPathFromParams(server.allocator, params);
        defer if (doc_path) |path| server.allocator.free(path);
        if (doc_path) |path| {
            const first_for_path = !server.wysiwyg_paths.contains(path);
            if (first_for_path) try putStringSet(server.allocator, &server.wysiwyg_paths, path);
            const flushed_pending = server.pending_rebuild_path != null;
            if (flushed_pending) try server.flushPendingRebuild(.required);
            if (server.analysis == null or
                !server.analysis.?.coversPath(path) or
                !try server.analysisReusable(&server.analysis.?, server.analysis_watched_revision) or
                server.analysis_revision != server.active_revision or
                (!flushed_pending and (server.analysis.?.layout_output == null or
                    server.analysis.?.layout_output.?.editor == null)) or
                (server.analysis.?.layout_output != null and
                    server.analysis.?.layout_output.?.editor != null and
                    !editorDisplayMatches(server.analysis.?.layout_output.?.editor.?.model, base_snapshot_id)))
            {
                try server.rebuildEditorImmediately(path);
            }
        } else if (server.pending_rebuild_path != null) {
            try server.flushPendingRebuild(server.pendingLayoutBuildMode());
        } else if (server.analysis) |*snapshot| {
            if (!try server.sourceInputsMatch(snapshot)) {
                const entry = try server.allocator.dupe(u8, snapshot.project.entry_path);
                defer server.allocator.free(entry);
                try server.rebuildEditorImmediately(entry);
            }
        }
        var provider = analysisProvider(server);
        var ctx = feature_editor.Context{
            .allocator = server.allocator,
            .documents = &server.documents,
            .provider = &provider,
            .responses = &server.editor_responses,
            .diagnostics = &server.editor_diagnostics,
            .snapshot_cache = &server.editor_snapshot_cache,
        };
        const result = try feature_editor.snapshotResult(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        server.releaseUnusedEditorResources();
        server.pruneRenderCache();
        return;
    }
    if (std.mem.eql(u8, method, "ss/editorResources")) {
        try feature_editor.observeResources(server.allocator, &server.editor_snapshot_cache, params);
        server.pruneRenderCache();
        return;
    }
    if (std.mem.eql(u8, method, "ss/editorClose")) {
        const doc_path = try protocol.docPathFromParams(server.allocator, params);
        defer if (doc_path) |path| server.allocator.free(path);
        if (doc_path) |path| {
            if (server.wysiwyg_paths.fetchRemove(path)) |entry| server.allocator.free(entry.key);
            server.editor_snapshot_cache.clients.close(path);
        }
        server.releaseUnusedEditorResources();
        server.pruneRenderCache();
        return;
    }
    if (std.mem.eql(u8, method, "ss/layoutEdit")) {
        server.clearGeneratedEdit();
        errdefer server.clearGeneratedEdit();
        var provider = analysisProvider(server);
        var ctx = feature_edit.Context{
            .io = server.io,
            .allocator = server.allocator,
            .documents = &server.documents,
            .active_editor_paths = &server.wysiwyg_paths,
            .provider = &provider,
            .generated_context = server,
            .on_generated = rememberGeneratedEdit,
        };
        const result = try feature_edit.result(&ctx, params);
        defer server.allocator.free(result);
        // The client may apply the edit before the response write returns.
        // Preserve its metadata whenever the successful result was sent.
        if (!try server.respondResult(id, result)) server.clearGeneratedEdit();
        return;
    }
    if (std.mem.eql(u8, method, "ss/deleteComponent")) {
        var provider = analysisProvider(server);
        var ctx = feature_component_edit.Context{
            .io = server.io,
            .allocator = server.allocator,
            .documents = &server.documents,
            .active_editor_paths = &server.wysiwyg_paths,
            .provider = &provider,
        };
        const result = try feature_component_edit.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/pageEdit")) {
        var provider = analysisProvider(server);
        var ctx = feature_page_edit.Context{
            .io = server.io,
            .allocator = server.allocator,
            .documents = &server.documents,
            .active_editor_paths = &server.wysiwyg_paths,
            .provider = &provider,
        };
        const result = try feature_page_edit.result(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/insertShape")) {
        var provider = analysisProvider(server);
        var ctx = feature_shape_edit.Context{
            .io = server.io,
            .allocator = server.allocator,
            .documents = &server.documents,
            .active_editor_paths = &server.wysiwyg_paths,
            .provider = &provider,
        };
        const result = try feature_shape_edit.insertResult(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/iconCatalog")) {
        const result = try feature_icon_edit.catalogResult(server.allocator, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/insertIcon")) {
        var provider = analysisProvider(server);
        var ctx = feature_icon_edit.Context{
            .io = server.io,
            .allocator = server.allocator,
            .documents = &server.documents,
            .active_editor_paths = &server.wysiwyg_paths,
            .provider = &provider,
        };
        const result = try feature_icon_edit.insertResult(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/insertImage")) {
        var provider = analysisProvider(server);
        var ctx = feature_image_edit.Context{
            .io = server.io,
            .allocator = server.allocator,
            .documents = &server.documents,
            .active_editor_paths = &server.wysiwyg_paths,
            .provider = &provider,
        };
        const result = try feature_image_edit.insertResult(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/editLineGeometry")) {
        var provider = analysisProvider(server);
        var ctx = feature_shape_edit.Context{
            .io = server.io,
            .allocator = server.allocator,
            .documents = &server.documents,
            .active_editor_paths = &server.wysiwyg_paths,
            .provider = &provider,
        };
        const result = try feature_shape_edit.lineGeometryResult(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/editShapeBounds")) {
        var provider = analysisProvider(server);
        var ctx = feature_shape_edit.Context{
            .io = server.io,
            .allocator = server.allocator,
            .documents = &server.documents,
            .active_editor_paths = &server.wysiwyg_paths,
            .provider = &provider,
        };
        const result = try feature_shape_edit.closedGeometryResult(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (std.mem.eql(u8, method, "ss/shapeStyleEdit")) {
        var provider = analysisProvider(server);
        var ctx = feature_shape_edit.Context{
            .io = server.io,
            .allocator = server.allocator,
            .documents = &server.documents,
            .active_editor_paths = &server.wysiwyg_paths,
            .provider = &provider,
        };
        const result = try feature_shape_edit.styleResult(&ctx, params);
        defer server.allocator.free(result);
        _ = try server.respondResult(id, result);
        return;
    }
    if (id != null) switch (server.workStatus()) {
        .current => try respondError(server.allocator, id, -32601, "method not found"),
        .canceled => try respondError(server.allocator, id, -32800, "request cancelled"),
        .content_modified => try respondError(server.allocator, id, -32801, "content modified"),
    };
}

fn editorDisplayMatches(model: editor_snapshot.Model, base_snapshot_id: []const u8) bool {
    const required = model.display_base_snapshot_id orelse return true;
    return std.mem.eql(u8, required, base_snapshot_id);
}

const initializeResultPrefix =
    \\{"capabilities":{"textDocumentSync":2,"completionProvider":{"triggerCharacters":[".","\"","@",":","/"]},"hoverProvider":true,"signatureHelpProvider":{"triggerCharacters":["(",","],"retriggerCharacters":["="]},"definitionProvider":true,"documentSymbolProvider":true,"foldingRangeProvider":true,"semanticTokensProvider":{"legend":{"tokenTypes":["keyword","function","variable","string","number","type","property","operator"],"tokenModifiers":[]},"full":true},"colorProvider":true
;
const initializeResultServerInfo =
    \\},"serverInfo":{"name":"ss-lsp","version":
;

/// Whether the client declares `capabilities.experimental.ssRevealPage`.
fn clientRevealsPages(params: ?std.json.Value) bool {
    const value = params orelse return false;
    if (value != .object) return false;
    const capabilities = utils.json.fieldValue(&value.object, "capabilities") orelse return false;
    if (capabilities.* != .object) return false;
    const experimental = utils.json.fieldValue(&capabilities.object, "experimental") orelse return false;
    if (experimental.* != .object) return false;
    const reveal = utils.json.fieldValue(&experimental.object, "ssRevealPage") orelse return false;
    return reveal.* == .bool and reveal.bool;
}

fn initializeResult(allocator: std.mem.Allocator, code_lenses: bool) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, initializeResultPrefix);
    if (code_lenses) try out.appendSlice(allocator, ",\"codeLensProvider\":{\"resolveProvider\":false}");
    try out.appendSlice(allocator, initializeResultServerInfo);
    try appendJsonString(allocator, &out, build_options.version);
    try out.appendSlice(allocator, "}}");
    return out.toOwnedSlice(allocator);
}

fn monotonicMillis() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    const sec: u64 = @intCast(ts.sec);
    const nsec: u64 = @intCast(ts.nsec);
    return sec * std.time.ms_per_s + nsec / std.time.ns_per_ms;
}

fn saturatedAddMillis(base: u64, delta: u64) u64 {
    return std.math.add(u64, base, delta) catch std.math.maxInt(u64);
}

fn dirnameAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const dir = std.fs.path.dirname(path) orelse ".";
    return project.absolutePath(allocator, dir);
}
