const project = @import("../modules.zig");
const Suite = @import("support.zig").Suite;
const steps = @import("../steps.zig");
const createModule = project.createModule;
const import = project.import;

pub fn register(suite: Suite, modules: project.ProjectModules) void {
    const ctx = suite.ctx;
    const syntax_mod = project.createSyntaxModule(ctx, modules);
    const parser_spec_mod = createModule(ctx, "tests/syntax/parser/spec_tests.zig", &.{
        import("core", modules.core),
        import("utils", modules.utils),
        import("ast", modules.ast),
        import("model", modules.model),
        import("language_type", modules.language_type),
        import("syntax", syntax_mod),
    }, true);
    _ = suite.add(parser_spec_mod, .{ .name = "test-parser", .description = "Run focused syntax parser tests" });
    const desugar_spec_mod = createModule(ctx, "tests/syntax/desugar/spec_tests.zig", &.{
        import("ast", modules.ast),
        import("syntax", syntax_mod),
    }, true);
    _ = suite.add(desugar_spec_mod, .{ .name = "test-desugar", .description = "Run surface syntax expansion and ownership tests" });
    const stages_spec_mod = createModule(ctx, "tests/syntax/staging/spec_tests.zig", &.{
        import("ast", modules.ast),
        import("syntax", syntax_mod),
    }, true);
    _ = suite.add(stages_spec_mod, .{ .name = "test-stages-syntax", .description = "Check integer stages, range combinations, malformed input, and recovery" });
    const print_spec_mod = createModule(ctx, "tests/syntax/print/spec_tests.zig", &.{
        import("ast", modules.ast),
        import("syntax", syntax_mod),
    }, true);
    _ = suite.add(print_spec_mod, .{ .name = "test-syntax-print", .description = "Check expanded AST source output without resugaring" });
    const traversal_spec_mod = createModule(ctx, "tests/ast/traversal/spec_tests.zig", &.{
        import("ast", modules.ast),
        import("syntax", syntax_mod),
    }, true);
    _ = suite.add(traversal_spec_mod, .{ .name = "test-ast-traversal", .description = "Check shared AST child enumeration and walks" });
    const keyword_tables = steps.node(ctx.b, &suite.checks.node.step, "tests/editor/tree-sitter/keywords/spec.mjs", null);
    suite.all.dependOn(&keyword_tables.step);
    steps.focused(ctx.b, "test-keyword-tables", "Check editor grammars against the keyword and built-in type tables", &keyword_tables.step);
    const scanner_mod = createModule(ctx, "src/syntax/scanner.zig", &.{
        import("utils", modules.utils),
    }, null);
    const scanner_spec_mod = createModule(ctx, "tests/syntax/scanner/spec_tests.zig", &.{
        import("scanner", scanner_mod),
    }, null);
    _ = suite.add(scanner_spec_mod, .{ .name = "test-scanner", .description = "Run focused syntax scanner tests" });
    const language_type_spec_mod = createModule(ctx, "tests/language/type/spec_tests.zig", &.{
        import("model", modules.model),
        import("language_type", modules.language_type),
    }, null);
    _ = suite.add(language_type_spec_mod, .{ .name = "test-language-type", .description = "Run focused language type tests" });
    const analysis_mod = project.createAnalysisModule(ctx, modules);
    const analysis_types_spec_mod = createModule(ctx, "tests/analysis/types/spec_tests.zig", &.{
        import("core", modules.core),
        import("language_type", modules.language_type),
        import("analysis", analysis_mod),
    }, true);
    _ = suite.add(analysis_types_spec_mod, .{ .name = "test-analysis-types", .description = "Run focused type assignment and recovery tests" });
    const analysis_query_spec_mod = createModule(ctx, "tests/analysis/query/spec_tests.zig", &.{
        import("analysis", analysis_mod),
        import("utils", modules.utils),
    }, true);
    _ = suite.add(analysis_query_spec_mod, .{ .name = "test-analysis-query", .description = "Run focused analysis query tests" });
    const analysis_snapshot_spec_mod = createModule(ctx, "tests/analysis/snapshot/spec_tests.zig", &.{
        import("analysis", analysis_mod),
        import("ast", modules.ast),
        import("core", modules.core),
        import("render_text", modules.render_text),
    }, true);
    _ = suite.add(analysis_snapshot_spec_mod, .{ .document_fixture = true, .layout_fixture = true, .name = "test-analysis-snapshot", .description = "Run focused analysis snapshot tests" });
    const inference_ownership_spec_mod = createModule(ctx, "tests/analysis/inference/spec_tests.zig", &.{
        import("analysis", analysis_mod),
    }, true);
    _ = suite.add(inference_ownership_spec_mod, .{ .name = "test-inference-ownership", .description = "Run focused inferred type lifetime tests" });
    const analysis_diagnostics_spec_mod = createModule(ctx, "tests/analysis/diagnostics/spec_tests.zig", &.{
        import("analysis", analysis_mod),
    }, true);
    _ = suite.add(analysis_diagnostics_spec_mod, .{ .name = "test-analysis-diagnostics", .description = "Run focused analysis diagnostic ownership tests" });
    const type_defs_mod = createModule(ctx, "src/language/type_defs.zig", &.{}, null);
    suite.addFile("tests/language/type/defs_spec_tests.zig", &.{
        import("type_defs", type_defs_mod),
    }, null);

    const registry_mod = createModule(ctx, "src/language/registry.zig", &.{
        import("core", modules.core),
        import("language_type", modules.language_type),
    }, null);
    const registry_spec_mod = createModule(ctx, "tests/language/registry/spec_tests.zig", &.{
        import("core", modules.core),
        import("model", modules.model),
        import("language_type", modules.language_type),
        import("registry", registry_mod),
    }, true);
    _ = suite.add(registry_spec_mod, .{ .name = "test-language-registry", .description = "Run focused language registry tests" });
}
