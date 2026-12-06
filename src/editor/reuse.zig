const std = @import("std");
const core = @import("core");
const utils = @import("utils");
const analysis = @import("../analysis.zig");
const analysis_snapshot = @import("../lsp/snapshot.zig");
const app_layout = @import("../app/layout.zig");
const render_resources = @import("render_resources");
const render_text = @import("render_text");
const editor_snapshot = @import("snapshot.zig");
const generated_edit = @import("edit/generated.zig");
const source = @import("reuse/source.zig");
const rebase = @import("reuse/rebase.zig");
const translations = @import("reuse/translations.zig");

pub const collectTranslations = translations.collectTranslations;
pub const translationPatchPreservesRenderedOutput = translations.translationPatchPreservesRenderedOutput;
pub const inputs = @import("reuse/inputs.zig");

fn matchesFontEnvironment(snapshot: *const analysis_snapshot.AnalysisSnapshot, current: app_layout.FontEnvironmentToken) bool {
    const retained = if (snapshot.retained_layout_state) |*value| value else return false;
    const retained_inputs = if (retained.reuse_inputs) |*value| value else return false;
    return render_text.sameFontEnvironment(retained_inputs.font_environment, current);
}

pub fn translateRebuilt(
    allocator: std.mem.Allocator,
    state: *core.DocumentState,
    prepared: *const app_layout.EvaluatedPreparedPages,
    previous: *analysis_snapshot.AnalysisSnapshot,
    generation: u64,
    conflicts_json: []u8,
) !?analysis_snapshot.LayoutHookOutput {
    if (!matchesFontEnvironment(previous, prepared.font_environment)) return null;
    const previous_layout = if (previous.layout_output) |*value| value else return null;
    const previous_editor = if (previous_layout.editor) |*value| value else return null;
    var collected = try collectTranslations(allocator, state, &prepared.layouts, &previous_layout.report) orelse return null;
    defer collected.deinit(allocator);
    if (!translationPatchPreservesRenderedOutput(&prepared.pages, collected.translations)) return null;
    const editor = try editor_snapshot.buildTranslationPatch(
        allocator,
        state,
        generation,
        previous_editor,
        collected.translations,
        conflicts_json,
    );
    return .{ .editor = editor, .conflicts_json = conflicts_json, .report = collected.takeReport() };
}

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    resource_cache: ?*render_resources.SourceCache = null,
    highlight_cache: ?*app_layout.HighlightCache = null,
    text_cache: ?*render_text.Cache = null,
    cancellation: ?utils.Cancellation = null,
};

/// Applies only validated numeric position rewrites to an evaluated generation.
/// A failed solve discards the retained state so the caller can rebuild from source.
pub fn apply(ctx: Context, snapshot: *analysis_snapshot.AnalysisSnapshot, path: []const u8, generated: *const generated_edit.Edit, generation: u64) !bool {
    if (ctx.cancellation) |cancellation| try cancellation.check();
    const validation_start = utils.profile.start();
    if (!source.canApply(snapshot, path, generated, generation)) return false;
    const retained = &snapshot.retained_layout_state.?;
    const state = &retained.state;

    utils.profile.recordGeneratedEdit(.validation, validation_start);
    const prepare_start = utils.profile.start();
    var discard_retained_state = false;
    defer if (discard_retained_state) {
        if (snapshot.retained_layout_state) |*value| value.deinit();
        snapshot.retained_layout_state = null;
    };

    const render_cache_dir = snapshot.project.render_cache_dir orelse return false;
    var render_cache_lease = utils.render_cache.Lease.acquire(ctx.io, render_cache_dir) catch return false;
    defer render_cache_lease.deinit();
    const reuse_inputs = if (retained.reuse_inputs) |*value| value else return false;
    const pages = &reuse_inputs.pages;
    const external_inputs = if (reuse_inputs.external_inputs) |*value| value else return false;
    const cache = ctx.resource_cache orelse return false;
    const inputs_start = utils.profile.start();
    if (snapshot.source_inputs) |*observed| if (!try inputs.matches(observed, cache)) return false;
    if (!try inputs.matches(external_inputs, cache)) return false;
    utils.profile.recordGeneratedEdit(.inputs, inputs_start);
    utils.profile.recordGeneratedEdit(.prepare, prepare_start);

    for (generated.replacements) |replacement| {
        state.constraints.active.items[replacement.index].offset = replacement.new_offset;
        source.syncConstraintUpdate(state, replacement);
    }
    discard_retained_state = true;
    const solve_start = utils.profile.start();
    var results = app_layout.solvePreparedPages(ctx.io, state, pages, .{
        .cache_dir = render_cache_dir,
        .page_id = generated.page_id,
        .font_environment = reuse_inputs.font_environment,
        .retained_measurements = &reuse_inputs.measurements,
        .resource_cache = ctx.resource_cache,
        .highlight_cache = ctx.highlight_cache,
        .text_cache = ctx.text_cache,
        .highlight_languages = snapshot.project.highlight.languages,
        .cancellation = ctx.cancellation,
    }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    defer results.deinit(state.allocator);
    utils.profile.recordGeneratedEdit(.solve, solve_start);
    results.validate() catch return false;
    for (results.pages) |page| if (page.diagnostics.len != 0) return false;
    try reuse_inputs.layouts.replacePages(state.allocator, &results);
    const verify_inputs_start = utils.profile.start();
    if (snapshot.source_inputs) |*observed| if (!try inputs.matches(observed, cache)) return false;
    if (!try inputs.matches(external_inputs, cache)) return false;
    utils.profile.recordGeneratedEdit(.inputs, verify_inputs_start);

    const syntax_start = utils.profile.start();
    try snapshot.updateSyntax(path, generated.source, ctx.cancellation);
    const syntax = snapshot.syntaxForSource(path, generated.source) orelse return false;
    rebase.stateSource(state, pages, &reuse_inputs.layouts, generated, syntax) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return false,
    };
    utils.profile.recordGeneratedEdit(.syntax, syntax_start);

    const translations_start = utils.profile.start();
    const previous_layout = &snapshot.layout_output.?;
    const previous_editor = &previous_layout.editor.?;
    var collected = try collectTranslations(ctx.allocator, state, &reuse_inputs.layouts, &previous_layout.report) orelse
        return false;
    defer collected.deinit(ctx.allocator);
    if (!translationPatchPreservesRenderedOutput(
        pages,
        collected.translations,
    )) return false;
    utils.profile.recordGeneratedEdit(.translations, translations_start);

    const snapshot_start = utils.profile.start();
    const conflicts_json = try core.layout.conflicts.toJson(ctx.allocator, state, &reuse_inputs.layouts);
    const editor = editor_snapshot.buildTranslationPatch(
        ctx.allocator,
        state,
        generation,
        previous_editor,
        collected.translations,
        conflicts_json,
    ) catch |err| {
        ctx.allocator.free(conflicts_json);
        return err;
    };
    var next_layout = try analysis_snapshot.LayoutOutput.fromDocumentStateWithOwnedReport(
        ctx.allocator,
        state,
        &reuse_inputs.layouts,
        collected.takeReport(),
        editor,
        conflicts_json,
    );

    var next_layout_owned = true;
    errdefer if (next_layout_owned) next_layout.deinit(ctx.allocator);
    utils.profile.recordGeneratedEdit(.snapshot, snapshot_start);
    previous_layout.deinit(ctx.allocator);
    snapshot.layout_output = next_layout;
    next_layout_owned = false;
    try rebase.snapshotSource(snapshot, generated);
    snapshot.generation = generation;
    discard_retained_state = false;

    utils.profile.recordGeneratedEdit(.applied, validation_start);
    return true;
}
