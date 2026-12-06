//! The diagnostic catalog: every code a document diagnostic carries, with
//! its severity, the label under the source excerpt and, where the wording
//! is fixed, the message template. Codes without a template are reported by
//! a judgment whose message names what it checked (the type checker's
//! `TypeMismatch`, for example); their sites still take the code from here.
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
    .CannotInferTypeArgument = Entry{},
    .ConflictingTypeArguments = Entry{},
    .ConstraintAcrossPages = Entry{},
    .ConstraintAxisMismatch = Entry{},
    .ConstraintConflict = Entry{ .label = "conflicting constraint", .related_label = "earlier constraint" },
    .CrossPageGroup = Entry{},
    .DegenerateDimensionConstraint = Entry{},
    .DependencyQuery = Entry{ .severity = .warning },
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
    .EmptySelection = Entry{},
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
    .RecursiveConst = Entry{},
    .RecursiveFunction = Entry{ .template = "recursive function cycle involving {s}" },
    .RecursiveInstantiation = Entry{},
    .ReferenceNeedsType = Entry{},
    .RenderCacheAccessFailed = Entry{},
    .RenderFailed = Entry{ .template = "{s}" },
    .ReturnOutsideFunction = Entry{},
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
};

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

/// The code of a name, for reports that carry a code as text.
pub fn parse(name: []const u8) ?Code {
    return std.meta.stringToEnum(Code, name);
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
        error.EmptySelection => .{ .code = .EmptySelection, .message = "the selection is empty" },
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
