const std = @import("std");
const steps = @import("../steps.zig");
const inputs = @import("../inputs.zig");
const Suite = @import("support.zig").Suite;
const Step = std.Build.Step;
const addFocusedTestStep = steps.focused;

const Spec = struct {
    path: []const u8,
    name: ?[]const u8 = null,
    description: []const u8 = "",
};

pub fn register(suite: Suite, exe: std.Build.LazyPath) void {
    const b = suite.ctx.b;
    const test_step = suite.all;
    const specs = [_]Spec{
        .{ .path = "tests/runtime/cli/arguments/spec.mjs", .name = "test-cli", .description = "Check CLI validation, help, output streams and completion update failures" },
        .{ .path = "tests/runtime/cli/cache/spec.mjs", .name = "test-cli-cache", .description = "Check cache scopes and explicit pruning" },
        .{ .path = "tests/runtime/cli/interrupt/spec.mjs", .name = "test-cli-interrupt", .description = "Check CLI signal cancellation and child-process cleanup" },
        .{ .path = "tests/runtime/packages/completion_spec.mjs", .name = "test-package-completion", .description = "Check package import completion, dependency scope and offline module discovery" },
        .{ .path = "tests/runtime/packages/cache_spec.mjs", .name = "test-package-cache", .description = "Check analysis invalidation without file notifications after dependency changes" },
        .{ .path = "tests/runtime/packages/graph_spec.mjs", .name = "test-package-graph", .description = "Check graph-wide Git selections, package identity, names and locked restoration" },
        .{ .path = "tests/runtime/packages/status_spec.mjs", .name = "test-package-status", .description = "Check read-only package status, missing sources and stale lockfiles" },
        .{ .path = "tests/runtime/packages/spec.mjs", .name = "test-git-packages", .description = "Check Git dependency commands, offline package imports and packaged assets" },
        .{ .path = "tests/runtime/stdlib/spec.mjs", .name = "test-stdlib", .description = "Check public standard-library construction and placement contracts" },
        .{ .path = "tests/runtime/assets/constructors_spec.mjs", .name = "test-asset-constructors", .description = "Check immutable asset constructors, reuse, styles, and placement validation" },
        .{ .path = "tests/runtime/assets/icon_spec.mjs", .name = "test-asset-icon", .description = "Check immutable icon inputs, catalog validation, composition, and rendering" },
        .{ .path = "tests/runtime/assets/pdf_spec.mjs", .name = "test-asset-pdf", .description = "Check PDF inputs, page selection, and rendering" },
        .{ .path = "tests/runtime/code/display_spec.mjs", .name = "test-code-display", .description = "Check immutable code display inputs and syntax highlighting" },
        .{ .path = "tests/runtime/code/diff_spec.mjs", .name = "test-diff-code", .description = "Check diff highlighting in code displays and Markdown fences" },
        .{ .path = "tests/runtime/layout/composition/placed_spec.mjs", .name = "test-placed-composition", .description = "Check placed composition identity, constraints, queries, and rendering" },
        .{ .path = "tests/runtime/layout/composition/mixed_spec.mjs", .name = "test-mixed-composition", .description = "Check code and expanded assets inside positioned compositions" },
        .{ .path = "tests/runtime/layout/composition/operators_spec.mjs", .name = "test-composition-operators", .description = "Check immutable composition operators, spacing, and equal cells" },
        .{ .path = "tests/runtime/layout/group/spec.mjs", .name = "test-layout-group", .description = "Check group ownership, bounds, and rendering" },
        .{ .path = "tests/runtime/math/latex/spec.mjs", .name = "test-math-latex", .description = "Check immutable LaTeX bodies, configuration, and rendering" },
        .{ .path = "tests/runtime/graphics/path/spec.mjs", .name = "test-graphics-path", .description = "Check immutable vector paths, dimensions, composition, and rendering" },
        .{ .path = "tests/runtime/math/formula/spec.mjs", .name = "test-math-formula", .description = "Check formula construction, composition, and rendering" },
        .{ .path = "tests/runtime/document/references/spec.mjs", .name = "test-placement-references", .description = "Check placement references, alias dependencies, and reference diagnostics" },
        .{ .path = "tests/runtime/document/bindings/spec.mjs", .name = "test-forward-bindings", .description = "Check scheduled forward bindings, scopes, dependencies, and cycles" },
        .{ .path = "tests/runtime/document/references/practical_spec.mjs", .name = "test-placement-reference-practical", .description = "Check themed reference decks, declaration permutations, and editor recovery" },
        .{ .path = "tests/runtime/document/page_numbers/spec.mjs", .name = "test-page-numbers", .description = "Check page numbers, contents, and references in a multi-page document" },
        .{ .path = "tests/runtime/cli/diagnostics/spec.mjs", .name = "test-cli-diagnostics", .description = "Check CLI diagnostics for sources, imports, projects, and outputs" },
        .{ .path = "tests/runtime/cli/diagnostics/level_spec.mjs", .name = "test-diagnostic-level", .description = "Check diagnostic level options and project settings" },
        .{ .path = "tests/runtime/cli/init/spec.mjs", .name = "test-init", .description = "Check generated decks and packages, imports, customization, and overwrite protection" },
        .{ .path = "tests/runtime/cli/completion/spec.mjs", .name = "test-shell-completion", .description = "Check shell completion commands, options, argument values and installation" },
        .{ .path = "tests/runtime/cli/debug/spec.mjs", .name = "test-cli-debug", .description = "Check debug schedule, layout trace, and conflict output" },
        .{ .path = "tests/runtime/cli/doctor/spec.mjs", .name = "test-cli-doctor", .description = "Check doctor output and strict project validation" },
        .{ .path = "tests/runtime/cli/exit/spec.mjs", .name = "test-cli-exit", .description = "Check CLI exit statuses, output streams and failure prefixes" },
        .{ .path = "tests/runtime/editor/diagnostics/spec.mjs" },
        .{ .path = "tests/runtime/editor/deletion/spec.mjs" },
        .{ .path = "tests/runtime/editor/empty/spec.mjs" },
        .{ .path = "tests/runtime/editor/icons/spec.mjs" },
        .{ .path = "tests/runtime/editor/names/spec.mjs" },
        .{ .path = "tests/runtime/lsp/code_lens/editing_spec.mjs", .name = "test-code-lens-editing", .description = "Check stable slide navigation while editing incomplete source" },
        .{ .path = "tests/runtime/lsp/page_ranges/spec.mjs", .name = "test-page-ranges", .description = "Check compiler page boundaries for source decorations" },
        .{ .path = "tests/runtime/editor/navigation/spec.mjs", .name = "test-editor-page-navigation", .description = "Check page CodeLens declarations and expanded preview targets" },
        .{ .path = "tests/runtime/editor/navigation/objects_spec.mjs", .name = "test-editor-object-navigation", .description = "Check object navigation to component call sites" },
        .{ .path = "tests/runtime/editor/outline/spec.mjs", .name = "test-editor-outline", .description = "Check source names, input types, and text excerpts in editor outlines" },
        .{ .path = "tests/runtime/editor/relations/spec.mjs" },
        .{ .path = "tests/runtime/editor/pages/spec.mjs" },
        .{ .path = "tests/runtime/editor/shapes/spec.mjs", .name = "test-editor-shapes", .description = "Check shape insertion, editing, and the defaults of shape calls" },
        .{ .path = "tests/runtime/editor/staging/spec.mjs", .name = "test-editor-staging", .description = "Check staged previews, shared source edits, and diagnostics" },
        .{ .path = "tests/runtime/editor/spec.mjs" },
        .{ .path = "tests/runtime/layout/composition/spec.mjs", .name = "test-layout-composition", .description = "Run focused layout composition semantics tests" },
        .{ .path = "tests/runtime/layout/frame_too_small_spec.mjs" },
        .{ .path = "tests/runtime/layout/measurement_spec.mjs" },
        .{ .path = "tests/runtime/layout/width_allocation_spec.mjs", .name = "test-width-allocation", .description = "Check width allocation before wrapping across display types and nested groups" },
        .{ .path = "tests/runtime/layout/display/spec.mjs", .name = "test-layout-display", .description = "Check automatic composition flow through display expansion and PDF page layouts" },
        .{ .path = "tests/runtime/layout/text-wrapping/spec.mjs" },
        .{ .path = "tests/runtime/layout/vflow/policy_spec.mjs" },
        .{ .path = "tests/runtime/layout/margin/spec.mjs", .name = "test-layout-margin", .description = "Check page margins, backgrounds and overflow policies" },
        .{ .path = "tests/runtime/layout/hflow/spec.mjs", .name = "test-layout-hflow", .description = "Run horizontal flow policy tests" },
        .{ .path = "tests/runtime/layout/practical/spec.mjs", .name = "test-layout-practical", .description = "Check synthetic practical layouts and editor updates" },
        .{ .path = "tests/runtime/lsp/analysis/sharing_spec.mjs", .name = "test-lsp-analysis-sharing", .description = "Check semantic query sharing and deferred layout" },
        .{ .path = "tests/runtime/lsp/cancellation/spec.mjs", .name = "test-lsp-cancellation", .description = "Check cancellation races and document recovery" },
        .{ .path = "tests/runtime/lsp/rapid_edits/spec.mjs", .name = "test-lsp-rapid-edits", .description = "Check preview recovery after rapid edits and cancellation" },
        .{ .path = "tests/runtime/lsp/diagnostics/spec.mjs" },
        .{ .path = "tests/runtime/lsp/diagnostics/multiple_spec.mjs", .name = "test-lsp-multiple-documents", .description = "Check diagnostics across independent entries and shared imports" },
        .{ .path = "tests/runtime/lsp/diagnostics/layout_spec.mjs" },
        .{ .path = "tests/runtime/lsp/generated_edit/spec.mjs" },
        .{ .path = "tests/runtime/lsp/generated_edit/reuse_spec.mjs", .name = "test-generated-edit-reuse", .description = "Check retained layout reuse and invalidation after generated edits" },
        .{ .path = "tests/runtime/lsp/completion/modules_spec.mjs", .name = "test-module-completion", .description = "Check incomplete qualified names and import path completion" },
        .{ .path = "tests/runtime/lsp/protocol/spec.mjs", .name = "test-lsp-protocol", .description = "Check malformed input and failed output shutdown" },
        .{ .path = "tests/runtime/lsp/render_cancellation/spec.mjs", .name = "test-lsp-render-cancellation", .description = "Check in-flight rendering cancellation and tool cleanup" },
        .{ .path = "tests/runtime/lsp/completion/spec.mjs", .name = "test-lsp-completion", .description = "Check project completion and definition through the language server" },
        .{ .path = "tests/runtime/lsp/spec.mjs", .name = "test-lsp", .description = "Check language server definitions, configuration, and diagnostics" },
        .{ .path = "tests/runtime/render/markdown_table/spec.mjs", .name = "test-markdown-table", .description = "Check Markdown table column alignment in rendered output" },
        .{ .path = "tests/runtime/math/pdf/spec.mjs", .name = "test-math-pdf", .description = "Check LaTeX math in PDF output and engine process sharing" },
        .{ .path = "tests/runtime/math/scaling/spec.mjs", .name = "test-math-scaling", .description = "Check math sizing against text and fixed frames" },
        .{ .path = "tests/runtime/render/math/spec.mjs", .name = "test-math-sizing", .description = "Check inherited math sizing and explicit width fitting" },
        .{ .path = "tests/runtime/cache/render/spec.mjs", .name = "test-render-cache-reuse", .description = "Check render cache generations, invalidation, reuse, and cache commands" },
        .{ .path = "tests/runtime/render/diagnostics/spec.mjs", .name = "test-render-diagnostics", .description = "Check render failure diagnostics and diagnostics JSON" },
        .{ .path = "tests/runtime/render/html/spec.mjs" },
        .{ .path = "tests/runtime/render/semantics/spec.mjs", .name = "test-semantic-html", .description = "Check declared semantics in HTML output" },
        .{ .path = "tests/runtime/render/markdown_underline/spec.mjs" },
        .{ .path = "tests/runtime/render/inline_code/spec.mjs", .name = "test-inline-code", .description = "Check inline code colors in themes, PDF, and HTML" },
        .{ .path = "tests/runtime/render/vector_shapes/spec.mjs" },
        .{ .path = "tests/runtime/stdlib/wrappers_spec.mjs", .name = "test-stdlib-wrappers", .description = "Check prelude wrappers and explicit theme values" },
        .{ .path = "tests/runtime/syntax/blocks/spec.mjs", .name = "test-block-syntax", .description = "Check block string expressions and CLI/LSP diagnostics" },
        .{ .path = "tests/runtime/syntax/staging/spec.mjs", .name = "test-staging-diagnostics", .description = "Check stage declaration and drawing condition CLI diagnostics" },
        .{ .path = "tests/runtime/syntax/include/spec.mjs", .name = "test-source-include", .description = "Check source includes through CLI and editor operations" },
        .{ .path = "tests/runtime/syntax/expand/spec.mjs", .name = "test-expand", .description = "Check expanded AST source output and parse-only CLI behavior" },
        .{ .path = "tests/runtime/syntax/formatting/spec.mjs", .name = "test-syntax-formatting", .description = "Compare generated formatting variants through evaluation and layout" },
        .{ .path = "tests/runtime/theme/spec.mjs" },
        .{ .path = "tests/runtime/theme/scopes_spec.mjs", .name = "test-scoped-themes", .description = "Check page and document themes, display resolution, and exact scheduling dependencies" },
    };
    for (specs) |spec| {
        const run = steps.node(b, &suite.checks.node.step, spec.path, exe);
        test_step.dependOn(&run.step);
        if (spec.name) |name| steps.focused(b, name, spec.description, &run.step);
    }
    // Public-repository coverage is opt-in so ordinary tests work offline.
    const remote_packages = steps.node(b, &suite.checks.node.step, "tests/runtime/packages/remote_spec.mjs", exe);
    steps.focused(b, "test-git-packages-remote", "Check public Git package installation, rendering and locked restoration (requires network)", &remote_packages.step);
    addWebviewSpecs(suite);
    addManualWysiwygSpec(suite, exe);

    const vscode_tests = b.addSystemCommand(&.{ "npm", "run", "test:compiled" });
    vscode_tests.setName("npm run test:compiled (editor/vscode)");
    vscode_tests.setCwd(b.path("editor/vscode"));
    steps.isolateUserCache(b, vscode_tests, "editor/vscode");
    vscode_tests.stdio = .inherit;
    vscode_tests.step.dependOn(suite.editor_build);
    test_step.dependOn(&vscode_tests.step);
    addFocusedTestStep(b, "test-vscode", "Run VS Code extension tests", &vscode_tests.step);

    const code_lens_tests = steps.node(b, &suite.checks.node.step, "tests/editor/vscode/code_lens/spec.mjs", null);
    code_lens_tests.step.dependOn(&suite.checks.vscode_packages.step);
    addFocusedTestStep(b, "test-editor-code-lens", "Check CodeLens request versions and cancellation", &code_lens_tests.step);

    const project_settings_tests = steps.node(b, &suite.checks.node.step, "tests/editor/vscode/project_config/spec.mjs", null);
    project_settings_tests.step.dependOn(&suite.checks.vscode_packages.step);
    addFocusedTestStep(b, "test-editor-project-settings", "Run focused editor project settings cache tests", &project_settings_tests.step);

    const page_guide_tests = steps.node(b, &suite.checks.node.step, "tests/editor/vscode/page_guide/spec.mjs", null);
    page_guide_tests.step.dependOn(&suite.checks.vscode_packages.step);
    addFocusedTestStep(b, "test-editor-page-guide", "Check page guide boundaries and adjacent page colors", &page_guide_tests.step);

    const editor_view_tests = steps.node(b, &suite.checks.node.step, "tests/editor/vscode/view/spec.mjs", null);
    editor_view_tests.step.dependOn(&suite.checks.vscode_packages.step);
    addFocusedTestStep(b, "test-editor-view", "Run focused editor view resource tests", &editor_view_tests.step);
    addStdlibChecks(b, test_step, exe);
}

fn addWebviewSpecs(suite: Suite) void {
    const b = suite.ctx.b;
    const webview_step = b.step("test-editor-webview", "Run editor webview unit tests after building shared render assets");
    suite.all.dependOn(webview_step);
    const specs = [_]Spec{
        .{ .path = "tests/editor/build-status/spec.mjs" },
        .{ .path = "tests/editor/component-width/spec.mjs" },
        .{ .path = "tests/editor/deletion/spec.mjs" },
        .{ .path = "tests/editor/locks/spec.mjs" },
        .{ .path = "tests/editor/navigation/spec.mjs" },
        .{ .path = "tests/editor/shapes/spec.mjs" },
        .{ .path = "tests/editor/snapping/spec.mjs", .name = "test-editor-snapping", .description = "Check object alignment snapping and hysteresis" },
        .{ .path = "tests/editor/icons/webview_spec.mjs" },
        .{ .path = "tests/editor/images/webview_spec.mjs" },
        .{ .path = "tests/editor/edit_queue/spec.mjs" },
        .{ .path = "tests/editor/translation/spec.mjs" },
    };
    for (specs) |spec| {
        const run = steps.node(b, suite.editor_build, spec.path, null);
        webview_step.dependOn(&run.step);
        if (spec.name) |name| steps.focused(b, name, spec.description, &run.step);
    }
}

fn addManualWysiwygSpec(suite: Suite, exe: std.Build.LazyPath) void {
    const ctx = suite.ctx;
    const b = ctx.b;
    const run = steps.node(b, &suite.checks.node.step, "tests/runtime/lsp/manual_wysiwyg/spec.mjs", exe);
    if (ctx.target.result.os.tag == .linux) {
        const module = b.createModule(.{ .target = ctx.target, .optimize = ctx.optimize, .link_libc = true });
        module.addCSourceFile(.{ .file = b.path("tests/runtime/lsp/manual_wysiwyg/response_delay.c") });
        module.linkSystemLibrary("dl", .{});
        const delay = b.addLibrary(.{ .name = "ss-test-edit-response-delay", .root_module = module, .linkage = .dynamic });
        run.addFileArg(delay.getEmittedBin());
    }
    suite.all.dependOn(&run.step);
    steps.focused(b, "test-lsp-manual-wysiwyg", "Check manual previews and generated edit response ordering", &run.step);
}

fn addStdlibChecks(b: *std.Build, test_step: *Step, exe: std.Build.LazyPath) void {
    const stdlib_step = b.step("test-stdlib-modules", "Check every embedded standard-library module");
    const directory = ".test-tmp/stdlib-modules";
    const prepare = b.addSystemCommand(&.{ "mkdir", "-p", inputs.pathFromRoot(b, directory) });
    for (@import("../../stdlib/embed.zig").modules) |module| {
        const run = steps.runExecutable(b, exe);
        run.step.dependOn(&prepare.step);
        run.setCwd(b.path(directory));
        run.setName(b.fmt("ss debug dump {s}", .{module.path}));
        steps.isolateUserCache(b, run, directory);
        run.addArgs(&.{ "debug", "dump", "--quiet" });
        run.addFileArg(b.path(module.path));
        run.expectExitCode(0);
        stdlib_step.dependOn(&run.step);
    }
    test_step.dependOn(stdlib_step);
}
