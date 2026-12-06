const module_loader = @import("../modules/loader.zig");
const utils = @import("utils");

pub const RenderFormat = enum {
    pdf,
    html,
};

pub const RenderOptions = struct {
    jobs: ?usize = null,
    cache: utils.render_cache.Config = .{},
    highlight_languages: []const utils.highlight.Language = &.{},
};

pub const WriteOptions = struct {
    render: RenderOptions = .{},
    diagnostics_json_path: ?[]const u8 = null,
};

pub const SourceRequest = struct {
    project_file: ?[]const u8 = null,
    input_path: []const u8,
    asset_base_dir: []const u8,
    /// The project's render cache (`project.Resolved.render_cache_dir`).
    render_cache_dir: []const u8,
    layout_jobs: ?usize = null,
    highlight_languages: []const utils.highlight.Language = &.{},
    overlay: ?*const module_loader.SourceOverlay = null,
    embedded_cache: ?*module_loader.EmbeddedSyntaxCache = null,
    file_inputs: ?*utils.FileInputs = null,

    /// The request that analyses a project's entry with its configuration
    /// file, asset base, render cache and highlight languages. Commands, watch and the
    /// language server build their requests here. `project` is a
    /// `project.Resolved` or the language server's facts about an analysed
    /// project, which name these fields alike; the facts of an analysis
    /// without a render cache cannot build a request.
    pub fn forProject(project: anytype, layout_jobs: ?usize) SourceRequest {
        return .{
            .project_file = project.project_file,
            .input_path = project.entry_path,
            .asset_base_dir = project.asset_base_dir,
            .render_cache_dir = if (@typeInfo(@TypeOf(project.render_cache_dir)) == .optional) project.render_cache_dir.? else project.render_cache_dir,
            .layout_jobs = layout_jobs,
            .highlight_languages = project.highlight.languages,
        };
    }
};

pub const PdfWriteRequest = struct {
    source: SourceRequest,
    output_path: []const u8,
    options: WriteOptions = .{},
};

pub const HtmlWriteRequest = struct {
    source: SourceRequest,
    output_path: []const u8,
    options: WriteOptions = .{},
    start_presentation: bool = false,
};

pub const PdfAndHtmlWriteRequest = struct {
    source: SourceRequest,
    pdf_output_path: []const u8,
    html_output_path: []const u8,
    options: WriteOptions = .{},
};
