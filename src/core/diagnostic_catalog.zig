//! The diagnostic catalog: every code a document diagnostic carries, and
//! the codes of the files a command reads and writes (project configuration,
//! inputs and outputs), with their severity, the label under the source
//! excerpt and, where the wording is fixed, the message template. Codes
//! without a template are reported by a judgment whose message names what
//! it checked (the type checker's `TypeMismatch`, for example); their sites
//! still take the code from here. Syntax errors are the one exception: they
//! carry the parser's error name.
//!
//! Messages start in lower case and do not repeat the code: the CLI prints
//! `Code: message`, and JSON and the language server carry the code beside
//! the message.
const std = @import("std");
const model = @import("model.zig");

pub const Severity = model.DiagnosticSeverity;

pub const Entry = struct {
    /// The severity a report of this code has. `null` for overflow codes,
    /// whose severity is the page's overflow policy.
    severity: ?Severity = .@"error",
    /// The message, as `std.fmt` text taking the arguments of `format`.
    template: ?[]const u8 = null,
    /// The label under the source excerpt; the message when null.
    label: ?[]const u8 = null,
    /// The label of the related location, for codes that have one.
    related_label: ?[]const u8 = null,
};

const entries = .{
    .AmbiguousName = Entry{},
    .AmbiguousReferencePage = Entry{},
    .AssetNotFound = Entry{ .template = "asset not found: {s} (resolved to {s})" },
    .BuildFailed = Entry{},
    .CannotInferTypeArgument = Entry{},
    .ConflictingTypeArguments = Entry{},
    .ConstraintAcrossPages = Entry{},
    .ConstraintAxisMismatch = Entry{},
    .ConstraintConflict = Entry{ .label = "conflicting constraint", .related_label = "earlier constraint" },
    .CrossPageGroup = Entry{},
    .DegenerateDimensionConstraint = Entry{},
    .DependencyQuery = Entry{ .severity = .warning },
    .DiagnosticResolutionFailed = Entry{},
    .DivisionByZero = Entry{},
    .DrawingConditionHasEffects = Entry{},
    .DrawingConditionTypeMismatch = Entry{},
    .DuplicateArgument = Entry{},
    .DuplicateBinding = Entry{},
    .DuplicateDisplay = Entry{},
    .DuplicateEnumCase = Entry{},
    .DuplicateField = Entry{},
    .DuplicateFunction = Entry{},
    .DuplicateGroupChild = Entry{},
    .DuplicateImportAlias = Entry{},
    .DuplicatePage = Entry{},
    .DuplicatePlacementParent = Entry{},
    .DuplicatePropertyDefinition = Entry{},
    .DuplicateType = Entry{},
    .DuplicateValue = Entry{},
    .EmptySelection = Entry{ .template = "first takes the first item of a selection, but this selection is empty; check it with is_empty first" },
    .EvaluationFailed = Entry{ .template = "the document could not be evaluated: {s}" },
    .EvaluationResourceLimit = Entry{},
    .ExecutionDependencyCycle = Entry{},
    .ExpectedPlacement = Entry{},
    .ExpectedPlacementReference = Entry{},
    .FontEnvironmentChanged = Entry{ .template = "the system font catalog changed while the document was being processed; retry after font installation or font-cache updates finish" },
    .FontFaceSubstituted = Entry{ .severity = .warning },
    .FontSetupFailed = Entry{ .template = "ss could not initialize or refresh Pango's Fontconfig backend. Run 'fc-list'. If it fails, repair Fontconfig or unset invalid FONTCONFIG_FILE and FONTCONFIG_PATH values. If it succeeds, verify that Pango includes its Fontconfig/FreeType backend and that ss, Pango, and Fontconfig come from the same package source. On Homebrew systems, run 'brew reinstall pango fontconfig', then rebuild or reinstall ss against those libraries" },
    .ForeignDisplayDeclaration = Entry{},
    .FrameTooSmall = Entry{ .severity = null, .template = "the constraints fix the frame at {f} by {f}, but its content needs {f} by {f}", .label = "frame too small for its content" },
    .FunctionAnalysisLimitExceeded = Entry{},
    .FunctionDidNotReturnValue = Entry{},
    .ImmutablePlacement = Entry{},
    .ImmutableValue = Entry{},
    .ImportCycle = Entry{},
    .ImportFailed = Entry{},
    .ImportReadFailed = Entry{},
    .ImpureDisplayFunction = Entry{},
    .InternalModuleImport = Entry{},
    .InvalidArcRadius = Entry{},
    .InvalidArity = Entry{},
    .InvalidAsset = Entry{ .template = "{s}" },
    .InvalidCallback = Entry{},
    .InvalidConstraint = Entry{},
    .InvalidConstraintUpdate = Entry{},
    .InvalidDisplayResult = Entry{},
    .InvalidDisplaySignature = Entry{},
    .InvalidFieldDefault = Entry{},
    .InvalidFieldValue = Entry{},
    .InvalidFontAwesomeIcon = Entry{},
    .InvalidFrameSize = Entry{},
    .InvalidGroupInput = Entry{},
    .InvalidGroupPage = Entry{},
    .InvalidGroupSplit = Entry{},
    .InvalidHeadingLevel = Entry{ .template = "the heading level must be an integer from 1 to 6, not {d}" },
    .InvalidInstantiation = Entry{},
    .InvalidNativeDisplay = Entry{},
    .InvalidOptionalMember = Entry{},
    .InvalidPatchType = Entry{},
    .InvalidPathArity = Entry{},
    .InvalidPathCommandField = Entry{},
    .InvalidPathCommandOrder = Entry{},
    .InvalidPathVerb = Entry{},
    .InvalidPlacementInput = Entry{},
    .InvalidProperty = Entry{},
    .InvalidReferenceTarget = Entry{},
    .InvalidReferenceType = Entry{},
    .InvalidSelectionAlgebra = Entry{},
    .InvalidSelectionItemType = Entry{},
    .InvalidSelectionMutation = Entry{},
    .InvalidSelectionScope = Entry{},
    .InvalidSelectionType = Entry{},
    .InvalidSemanticAttributes = Entry{},
    .InvalidSettingDefault = Entry{},
    .InvalidType = Entry{},
    .InvalidTypeArity = Entry{},
    .InvalidTypeConstruction = Entry{},
    .InvalidTypeParameter = Entry{},
    .InvalidValueUpdate = Entry{},
    .InvalidValueUpdatePath = Entry{},
    .InvalidVoidType = Entry{},
    .InvalidWidthAllocation = Entry{},
    .LayoutDidNotConverge = Entry{ .template = "the {s} layout did not settle while {s} after {d} iterations (limit {d})" },
    .LayoutFailed = Entry{ .template = "the layout failed: {s}" },
    .MissingArgument = Entry{},
    .MissingDisplay = Entry{},
    .MissingField = Entry{},
    .MissingPathCommandField = Entry{},
    .MissingTypeArguments = Entry{},
    .NamedArgumentRequiresDeclaration = Entry{},
    .NegativeFrameSize = Entry{ .label = "this constraint makes a size negative", .related_label = "earlier constraint" },
    .NoCurrentPage = Entry{},
    .NonFiniteNumber = Entry{},
    .NonFinitePathCoordinate = Entry{},
    .NonTerminatingDisplay = Entry{},
    .OverlappingValueUpdate = Entry{},
    .PageBlockInImportedModule = Entry{},
    .PageCannotBeConstraintTarget = Entry{},
    .PageOverflow = Entry{ .severity = null, .template = "the placement extends {s}", .label = "outside the page" },
    .PageOwnershipConflict = Entry{},
    .PatchTypeRequired = Entry{},
    .PlacementEffect = Entry{},
    .PlacementInConstant = Entry{},
    .PlacementInDefault = Entry{},
    .QualifierConflict = Entry{},
    .ReadTextFailed = Entry{ .template = "could not read {s} (resolved to {s}): {s}" },
    .RecursiveConst = Entry{},
    .RecursiveFunction = Entry{ .template = "recursive function cycle involving {s}" },
    .RecursiveInstantiation = Entry{},
    .ReferenceNeedsType = Entry{},
    .RenderCacheAccessFailed = Entry{},
    .RenderFailed = Entry{ .template = "{s}" },
    .ReturnOutsideFunction = Entry{},
    .ScheduleBuildFailed = Entry{},
    .SelfDimensionConstraint = Entry{},
    .TextLayoutUnavailable = Entry{ .template = "Pango could not initialize or produce usable text layout data; verify that Pango and Fontconfig are installed, confirm that 'fc-list' succeeds, and check FONTCONFIG_FILE and FONTCONFIG_PATH" },
    .TooManyArguments = Entry{},
    .TypeMismatch = Entry{},
    .UnboundedGroupWidth = Entry{},
    .UninstantiatedFunction = Entry{},
    .UnknownAnchor = Entry{ .template = "unknown anchor" },
    .UnknownArgument = Entry{},
    .UnknownEnumCase = Entry{},
    .UnknownField = Entry{},
    .UnknownFunction = Entry{},
    .UnknownGroupShape = Entry{},
    .UnknownIdentifier = Entry{},
    .UnknownImport = Entry{},
    .UnknownImportedName = Entry{},
    .UnknownModuleAlias = Entry{},
    .UnknownName = Entry{},
    .UnknownSelectionItemType = Entry{},
    .UnknownType = Entry{},
    .UnownedLayoutObject = Entry{},
    .UnregisteredConstraint = Entry{},
    .UnresolvedDisplayType = Entry{},
    .UnresolvedFunctionCall = Entry{},
    .UnresolvedPlacementReference = Entry{},
    .UnusedPlacementMarker = Entry{},
    .UserReport = Entry{},
    .VariadicArgumentByName = Entry{},
    .VoidReturnValue = Entry{},
    .VoidValue = Entry{},
    .ImageDecodeFailed = Entry{},
    .AssetConversionFailed = Entry{},
    .InvalidPdfCache = Entry{},
    .UnsupportedAssetType = Entry{},
    .InvalidRasterResource = Entry{},
    .InvalidSvgResource = Entry{},
    .InvalidPdfResource = Entry{},
    .ResourceChangedDuringRead = Entry{},
    .UnknownTreeSitterLanguage = Entry{},
    .TreeSitterParserCreateFailed = Entry{},
    .TreeSitterLanguageRejected = Entry{},
    .TreeSitterParseFailed = Entry{},
    .TreeSitterQueryFailed = Entry{},
    .TreeSitterQueryCursorCreateFailed = Entry{},

    // Project configuration (`ss.toml`); see `projectError`.
    .BuiltinHighlightLanguageReserved = Entry{},
    .DuplicateHighlightLanguage = Entry{},
    .InvalidCacheAutomaticPruning = Entry{},
    .InvalidCacheMaxSize = Entry{},
    .InvalidCachePruneInterval = Entry{},
    .InvalidCliJobs = Entry{},
    .InvalidConfigTable = Entry{},
    .InvalidDependencyName = Entry{},
    .InvalidDependencySource = Entry{},
    .InvalidDiagnosticLevel = Entry{},
    .InvalidEditorSetting = Entry{},
    .InvalidPackageEntry = Entry{},
    .InvalidPackageName = Entry{},
    .InvalidPasteImagePath = Entry{},
    .InvalidProjectPath = Entry{},
    .InvalidToml = Entry{},
    .MissingHighlightParser = Entry{},
    .MissingHighlightQuery = Entry{},
    .MissingPackageName = Entry{},
    .MissingProjectEntry = Entry{},
    .UnknownConfigKey = Entry{},
    .UnknownHighlightLanguageField = Entry{},
    .UnknownHighlightParser = Entry{},
    .ProjectConfigInvalid = Entry{ .template = "ss.toml is invalid; fix the reported configuration and save the file to resume watching" },
    .ProjectConfigIsDirectory = Entry{ .template = "expected an ss.toml file, but found a directory: {s}" },
    .ProjectConfigNotFound = Entry{ .template = "project configuration file was not found: {s}" },
    .ProjectConfigReadFailed = Entry{ .template = "could not read project configuration '{s}': {s}" },

    // Packages (`ss package`, `pkg:` imports and ss.lock); see `packageError`.
    .DependencyAlreadyExists = Entry{},
    .DependencyNotRemovable = Entry{},
    .GitCommandFailed = Entry{},
    .GitNotFound = Entry{},
    .InvalidPackageImport = Entry{},
    .InvalidPackageLock = Entry{},
    .MissingPackageManifest = Entry{},
    .PackageDependencyCycle = Entry{},
    .PackageLockRequired = Entry{},
    .PackageManifestChanged = Entry{},
    .PackageNameMismatch = Entry{},
    .PackageNotFetched = Entry{},
    .PackageProjectNotFound = Entry{},
    .PackageSubmodulesUnsupported = Entry{},
    .TooManyPackages = Entry{},
    .UnknownDependency = Entry{},
    .UnknownPackage = Entry{},

    // The command itself.
    .CommandFailed = Entry{},
    .UserCacheUnavailable = Entry{ .template = "set XDG_CACHE_HOME or HOME to an absolute directory so ss can locate its cache directory" },

    // The command's inputs.
    .InputAccessFailed = Entry{ .template = "could not inspect input file '{s}': {s}" },
    .InputIsDirectory = Entry{ .template = "input path is a directory: {s}; use `--project {s}` to load its ss.toml" },
    .InputNotFound = Entry{ .template = "input file was not found: {s}" },
    .InputReadFailed = Entry{ .template = "could not read input file '{s}': {s}" },
    .ProjectEntryAccessFailed = Entry{ .template = "could not inspect project entry file '{s}': {s}" },
    .ProjectEntryIsDirectory = Entry{ .template = "project entry must be a file, but found a directory: {s}" },
    .ProjectEntryNotFound = Entry{ .template = "project entry file was not found: {s}" },
    .ProjectReadFailed = Entry{ .template = "could not read project entry '{s}': {s}" },
    .WatchInputUnavailable = Entry{ .template = "no input file was given and no ss.toml was found; pass an input file or --project, or create ss.toml to resume watching" },

    // The command's outputs.
    .DiagnosticsOutputFailed = Entry{ .template = "could not serialize diagnostics for '{s}': {s}" },
    .DiagnosticsOutputWriteFailed = Entry{ .template = output_write_template },
    .DumpOutputWriteFailed = Entry{ .template = output_write_template },
    .HtmlMaterializationFailed = Entry{ .template = "could not {s} for '{s}': {s}; retry the command" },
    .HtmlOutputWriteFailed = Entry{ .template = output_write_template },
    .LayoutConflictReportWriteFailed = Entry{ .template = output_write_template },
    .LayoutTraceGenerationFailed = Entry{ .template = "could not {s} for '{s}': {s}; retry the command" },
    .LayoutTraceWriteFailed = Entry{ .template = output_write_template },
    .OutputParentNotDirectory = Entry{ .template = "output parent path is not a directory: {s}" },
    .OutputParentNotFound = Entry{ .template = "output parent directory does not exist: {s}" },
    .OutputPathAccessFailed = Entry{ .template = "could not {s} '{s}': {s}" },
    .OutputPathConflictsWithInput = Entry{ .template = "{s} resolves to the input file '{s}'; choose a different output path" },
    .OutputPathConflictsWithProject = Entry{ .template = "{s} resolves to project configuration '{s}'; choose a different output path" },
    .OutputPathConflictsWithSource = Entry{ .template = "{s} '{s}' resolves to source module '{s}'; choose a different output path" },
    .OutputPathIsDirectory = Entry{ .template = "{s} is a directory: {s}" },
    .OutputPathsConflict = Entry{ .template = "{s} and {s} resolve to the same file '{s}'; choose different output paths" },
    .OutputWriteFailed = Entry{ .template = output_write_template },
    .PdfAssemblyFailed = Entry{ .template = "could not {s} '{s}': {s}; run 'ss cache clear' and retry" },
    .PdfCacheAccessFailed = Entry{ .template = "could not {s} '{s}': {s}; fix the conflicting path or its permissions, or run 'ss cache clear' if the cache is stale" },
    .PdfOutputWriteFailed = Entry{ .template = output_write_template },
    .PdfPageRenderFailed = Entry{ .template = "could not {s} '{s}': {s}" },
    .PdfPreparationFailed = Entry{ .template = "could not {s} for '{s}': {s}; retry, or run 'ss cache clear' if the failure persists" },
    .RenderCachePruneFailed = Entry{ .severity = .warning, .template = "could not prune render cache '{s}': {s}; rendered output was written successfully" },
    .ScheduleTraceWriteFailed = Entry{ .template = output_write_template },
};

/// The message of a failed output write: what was written, its path and
/// the reason.
const output_write_template = "could not write {s} '{s}': {s}";

pub const Code = std.meta.FieldEnum(@TypeOf(entries));

pub fn entry(code: Code) Entry {
    return switch (code) {
        inline else => |value| @field(entries, @tagName(value)),
    };
}

pub fn severity(code: Code) ?Severity {
    return entry(code).severity;
}

/// Formats the message of a code with a template.
pub fn format(allocator: std.mem.Allocator, comptime code: Code, args: anytype) ![]u8 {
    const template = comptime entry(code).template orelse @compileError("diagnostic code " ++ @tagName(code) ++ " has no template");
    return std.fmt.allocPrint(allocator, template, args);
}

/// The name of a code, as reports carry it as text.
pub fn name(code: Code) []const u8 {
    return @tagName(code);
}

/// The code of a name, for reports that carry a code as text.
pub fn parse(text: []const u8) ?Code {
    return std.meta.stringToEnum(Code, text);
}

pub const Failure = struct { code: Code, message: []const u8 };

/// The code and message the evaluator reports for an error that ends an
/// execution unit. Errors without an entry are reported as `EvaluationFailed`.
pub fn evaluationError(err: anyerror) ?Failure {
    return switch (err) {
        error.ReturnOutsideFunction => .{ .code = .ReturnOutsideFunction, .message = "return is only valid inside a function" },
        error.InvalidArity => .{ .code = .InvalidArity, .message = "wrong number of arguments" },
        error.InvalidValueTag => .{ .code = .TypeMismatch, .message = "the value does not have the expected type" },
        error.RecursiveFunction => .{ .code = .RecursiveFunction, .message = "recursive functions are not allowed" },
        error.RecursiveConst => .{ .code = .RecursiveConst, .message = "recursive constants are not allowed" },
        error.EmptySelection => .{ .code = .EmptySelection, .message = entry(.EmptySelection).template.? },
        error.InvalidSelectionItemType => .{ .code = .InvalidSelectionItemType, .message = "the items of the selection have different types" },
        error.InvalidSelectionMutation => .{ .code = .InvalidSelectionMutation, .message = "callbacks must not add placements or pages to the selection being iterated" },
        error.ExecutionDependencyCycle => .{ .code = .ExecutionDependencyCycle, .message = "the document evaluation dependencies contain a cycle" },
        error.DuplicateObjectParent => .{ .code = .DuplicatePlacementParent, .message = "a placement occurs under several parents in the group" },
        error.DuplicatePropertyDefinition => .{ .code = .DuplicatePropertyDefinition, .message = "the property is already defined on this target" },
        error.ExpectedSelection => .{ .code = .TypeMismatch, .message = "expected a selection" },
        error.ExpectedConstraintSet => .{ .code = .TypeMismatch, .message = "expected constraints" },
        error.ExpectedStringArgument => .{ .code = .TypeMismatch, .message = "expected a string argument" },
        error.ExpectedNumberArgument => .{ .code = .TypeMismatch, .message = "expected a number argument" },
        error.ExpectedPathCommand => .{ .code = .TypeMismatch, .message = "expected a PathCommand argument" },
        error.DuplicateGroupChild => .{ .code = .DuplicateGroupChild, .message = "the group contains the same placement more than once" },
        error.DuplicatePlacementParent => .{ .code = .DuplicatePlacementParent, .message = "the placement already has a group parent; group its existing parent or create a fresh placement" },
        error.CrossPageGroup => .{ .code = .CrossPageGroup, .message = "the children of a group must be on the same page" },
        error.InvalidGroupPage => .{ .code = .InvalidGroupPage, .message = "an empty group requires a current page" },
        error.InvalidGroupInput => .{ .code = .InvalidGroupInput, .message = "a group of placements requires live placement references" },
        error.InvalidPathArity => .{ .code = .InvalidPathArity, .message = "a path takes between 1 and 255 commands" },
        error.InvalidPathCommandOrder => .{ .code = .InvalidPathCommandOrder, .message = "drawing commands require an open subpath" },
        error.InvalidPathVerb => .{ .code = .InvalidPathVerb, .message = "unknown path command verb" },
        error.MissingPathCommandField => .{ .code = .MissingPathCommandField, .message = "a path command field is missing" },
        error.InvalidPathCommandField => .{ .code = .InvalidPathCommandField, .message = "a path command field has the wrong type" },
        error.NonFinitePathCoordinate => .{ .code = .NonFinitePathCoordinate, .message = "path coordinates must be finite" },
        error.InvalidArcRadius => .{ .code = .InvalidArcRadius, .message = "arc radii must not be negative" },
        error.ExpectedObject => .{ .code = .ExpectedPlacement, .message = "expected a placement" },
        error.UnknownAnchor => .{ .code = .UnknownAnchor, .message = "unknown anchor" },
        error.PageCannotBeConstraintTarget => .{ .code = .PageCannotBeConstraintTarget, .message = "a page anchor or dimension cannot be a constraint target; constrain a placement relative to the page instead" },
        error.InvalidConstraint => .{ .code = .InvalidConstraint, .message = "'==' relates anchors to anchors and dimensions to dimensions or numbers" },
        error.ConstraintAxisMismatch => .{ .code = .ConstraintAxisMismatch, .message = "a constraint relates a horizontal endpoint to a vertical one" },
        error.SelfDimensionConstraint => .{ .code = .SelfDimensionConstraint, .message = "a dimension cannot be constrained by its own extent" },
        error.DegenerateDimensionConstraint => .{ .code = .DegenerateDimensionConstraint, .message = "the constrained dimension is scaled by zero" },
        error.FunctionDidNotReturnValue => .{ .code = .FunctionDidNotReturnValue, .message = "the function did not return a value" },
        error.EvaluationResourceLimit => .{ .code = .EvaluationResourceLimit, .message = "evaluation exhausted its call-frame resource limit" },
        else => null,
    };
}

/// The code and message of an error that stops drawing a placement.
pub fn renderError(err: anyerror) ?Failure {
    return switch (err) {
        error.ImageDecodeFailed => .{ .code = .ImageDecodeFailed, .message = "could not decode the image; verify that its contents match a supported image format" },
        error.AssetConversionFailed => .{ .code = .AssetConversionFailed, .message = "could not convert the asset; verify the input and the required external tool" },
        error.InvalidPdfCache => .{ .code = .InvalidPdfCache, .message = "a generated or cached PDF artifact is invalid; verify the LaTeX or PDF input, then run 'ss cache clear' if the failure persists" },
        error.InvalidFontAwesomeIcon => .{ .code = .InvalidFontAwesomeIcon, .message = "the icon name is not in the bundled catalog; choose a valid fa-solid, fa-regular, or fa-brands icon" },
        error.UnsupportedAssetType => .{ .code = .UnsupportedAssetType, .message = "this placement cannot draw the asset type; use image! for images and pdf! for PDF files" },
        error.InvalidRasterResource => .{ .code = .InvalidRasterResource, .message = "the file is not a valid raster image; verify its contents and use pdf! for PDF files" },
        error.InvalidSvgResource => .{ .code = .InvalidSvgResource, .message = "the file is not a valid SVG with usable intrinsic dimensions; repair or replace the SVG" },
        error.InvalidPdfResource => .{ .code = .InvalidPdfResource, .message = "the file is not a readable PDF or the requested page is unavailable; verify the PDF and page number; use image! for images and pdf! for PDF files" },
        error.ResourceChangedDuringRead => .{ .code = .ResourceChangedDuringRead, .message = "the asset changed repeatedly while it was being read; wait for the writer to finish and retry" },
        error.UnknownTreeSitterLanguage => .{ .code = .UnknownTreeSitterLanguage, .message = "the configured parser is unavailable; select a supported built-in parser in ss.toml" },
        error.TreeSitterParserCreateFailed => .{ .code = .TreeSitterParserCreateFailed, .message = "could not initialize syntax highlighting; retry or disable highlighting for this language" },
        error.TreeSitterLanguageRejected => .{ .code = .TreeSitterLanguageRejected, .message = "the bundled parser is incompatible with the tree-sitter runtime; reinstall or update ss" },
        error.TreeSitterParseFailed => .{ .code = .TreeSitterParseFailed, .message = "tree-sitter could not create a syntax tree; retry or disable highlighting for this language" },
        error.TreeSitterQueryFailed => .{ .code = .TreeSitterQueryFailed, .message = "the highlight query is invalid; fix the query file or select a built-in query" },
        error.TreeSitterQueryCursorCreateFailed => .{ .code = .TreeSitterQueryCursorCreateFailed, .message = "could not initialize the syntax highlighter; retry or disable highlighting for this language" },
        else => null,
    };
}

/// The code and message of an error loading a project configuration. Every
/// configuration error is its own code.
pub fn projectError(err: anyerror) ?Failure {
    return switch (err) {
        error.InvalidToml => .{ .code = .InvalidToml, .message = "use valid TOML 1.1, including quoted strings and unique keys and tables" },
        error.UnknownConfigKey => .{ .code = .UnknownConfigKey, .message = "remove or correct the unsupported configuration key" },
        error.InvalidConfigTable => .{ .code = .InvalidConfigTable, .message = "this configuration section must be a TOML table" },
        error.MissingPackageName => .{ .code = .MissingPackageName, .message = "add name under [package]" },
        error.InvalidPackageName => .{ .code = .InvalidPackageName, .message = "package.name must be an identifier" },
        error.InvalidPackageEntry => .{ .code = .InvalidPackageEntry, .message = "package.entry must be a relative path to an existing .ss file inside the package" },
        error.InvalidDependencySource => .{ .code = .InvalidDependencySource, .message = "declare a Git URL and at most one tag, branch or revision" },
        error.InvalidDependencyName => .{ .code = .InvalidDependencyName, .message = "dependency names must be identifiers" },
        error.InvalidProjectPath => .{ .code = .InvalidProjectPath, .message = "use a string path without NUL characters and a non-empty project entry" },
        error.InvalidEditorSetting => .{ .code = .InvalidEditorSetting, .message = "use booleans for editor switches" },
        error.InvalidPasteImagePath => .{ .code = .InvalidPasteImagePath, .message = "editor.paste_image.path must be a relative file path without quotes or backslashes, using only the {stem}, {datetime} and {ext} placeholders" },
        error.MissingProjectEntry => .{ .code = .MissingProjectEntry, .message = "add or set 'entry = \"path/to/slides.ss\"' under [project] using a quoted path" },
        error.UnknownHighlightLanguageField => .{ .code = .UnknownHighlightLanguageField, .message = "remove the unsupported key from the highlight language section" },
        error.BuiltinHighlightLanguageReserved => .{ .code = .BuiltinHighlightLanguageReserved, .message = "rename the custom language because its name is reserved by a built-in language" },
        error.MissingHighlightParser => .{ .code = .MissingHighlightParser, .message = "add or set the parser key in the highlight language section using a quoted built-in parser name" },
        error.MissingHighlightQuery => .{ .code = .MissingHighlightQuery, .message = "add or set the query key in the highlight language section using a quoted path or builtin:name value" },
        error.UnknownHighlightParser => .{ .code = .UnknownHighlightParser, .message = "use a supported built-in tree-sitter parser name" },
        error.DuplicateHighlightLanguage => .{ .code = .DuplicateHighlightLanguage, .message = "each highlight language name may be declared only once" },
        error.InvalidDiagnosticLevel => .{ .code = .InvalidDiagnosticLevel, .message = "use warning, error, or off for cli.diagnostic_level" },
        error.InvalidCliJobs => .{ .code = .InvalidCliJobs, .message = "cli.jobs must be a positive integer" },
        error.InvalidCacheAutomaticPruning => .{ .code = .InvalidCacheAutomaticPruning, .message = "cache.automatic_pruning must be true or false" },
        error.InvalidCacheMaxSize => .{ .code = .InvalidCacheMaxSize, .message = "cache.max_size_mib must be a positive integer whose byte value fits in 64 bits" },
        error.InvalidCachePruneInterval => .{ .code = .InvalidCachePruneInterval, .message = "cache.prune_interval_seconds must be a non-negative integer" },
        else => null,
    };
}

/// The code and message of an error resolving, fetching or editing package
/// dependencies, for `ss package` commands and `pkg:` imports alike.
pub fn packageError(err: anyerror) ?Failure {
    return switch (err) {
        error.PackageProjectNotFound => .{ .code = .PackageProjectNotFound, .message = "add dependencies to ss.toml with 'ss package add'" },
        error.MissingPackageLock, error.StalePackageLock => .{ .code = .PackageLockRequired, .message = "run 'ss package fetch' to resolve dependencies from ss.toml" },
        error.InvalidPackageLock => .{ .code = .InvalidPackageLock, .message = "restore a valid ss.lock or remove it and run 'ss package fetch'" },
        error.PackageNotFetched => .{ .code = .PackageNotFetched, .message = "run 'ss package fetch' to download the locked dependencies" },
        error.UnknownPackage => .{ .code = .UnknownPackage, .message = "this package is not declared in the importing package's dependencies" },
        error.InvalidPackageImport => .{ .code = .InvalidPackageImport, .message = "use pkg:name or pkg:name/module without an extension or parent path" },
        error.DependencyAlreadyExists => .{ .code = .DependencyAlreadyExists, .message = "edit its source in ss.toml or use 'ss package update NAME'" },
        error.PackageNameMismatch => .{ .code = .PackageNameMismatch, .message = "dependency keys must match the target package.name" },
        error.TooManyPackages => .{ .code = .TooManyPackages, .message = "the dependency graph exceeds 1024 packages" },
        error.GitNotFound => .{ .code = .GitNotFound, .message = "install Git to fetch packages" },
        error.GitCommandFailed => .{ .code = .GitCommandFailed, .message = "verify the repository URL, revision and Git credentials" },
        error.MissingPackageManifest => .{ .code = .MissingPackageManifest, .message = "the repository must contain ss.toml with [package] and an entry file" },
        error.PackageDependencyCycle => .{ .code = .PackageDependencyCycle, .message = "package dependencies must not form a cycle" },
        error.PackageSubmodulesUnsupported => .{ .code = .PackageSubmodulesUnsupported, .message = "package assets and sources must be stored in the repository itself" },
        error.PackageManifestChanged => .{ .code = .PackageManifestChanged, .message = "ss.toml changed during fetching; run the command again" },
        error.UnknownDependency => .{ .code = .UnknownDependency, .message = "no dependency in ss.toml has this name; 'ss package status' lists them" },
        error.DependencyNotRemovable => .{ .code = .DependencyNotRemovable, .message = "the declaration could not be removed without rewriting other parts of ss.toml; remove it by hand and run 'ss package fetch'" },
        else => null,
    };
}

/// The code and message of a project configuration that could not be
/// loaded from `path`: a configuration error, or a failure to read the file
/// for `reason`. Formatted messages are written to `buffer`.
pub fn projectFileError(buffer: []u8, err: anyerror, path: []const u8, reason: []const u8) Failure {
    if (projectError(err)) |failure| return failure;
    return switch (err) {
        error.IsDir => formatFailure(buffer, .ProjectConfigIsDirectory, .{path}),
        error.FileNotFound => formatFailure(buffer, .ProjectConfigNotFound, .{path}),
        else => formatFailure(buffer, .ProjectConfigReadFailed, .{ path, reason }),
    };
}

fn formatFailure(buffer: []u8, comptime code: Code, args: anytype) Failure {
    const template = comptime entry(code).template orelse @compileError("diagnostic code " ++ @tagName(code) ++ " has no template");
    return .{ .code = code, .message = std.fmt.bufPrint(buffer, template, args) catch "the message was too long to print" };
}
