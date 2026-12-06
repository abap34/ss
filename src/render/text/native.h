#ifndef SS_RENDER_TEXT_NATIVE_H
#define SS_RENDER_TEXT_NATIVE_H

/* The native text library: the process font environment, text shaping and
 * measurement over Pango, HarfBuzz, Fontconfig and FreeType. Layout measures
 * text through it, and the renderers shape text with it; it draws nothing. */

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SsTextExtents {
    double x;
    double y;
    double width;
    double height;
} SsTextExtents;

typedef struct SsTextGlyph {
    unsigned int id;
    double offset_x;
    double offset_y;
    double advance_x;
    double advance_y;
} SsTextGlyph;

typedef struct SsMathConstants {
    int has_data;
    double script_scale;
    double script_script_scale;
    double axis_height;
    double subscript_shift_down;
    double subscript_top_max;
    double subscript_baseline_drop_min;
    double superscript_shift_up;
    double superscript_bottom_min;
    double superscript_baseline_drop_max;
    double sub_superscript_gap_min;
    double superscript_bottom_max_with_subscript;
    double space_after_script;
    double fraction_numerator_shift_up;
    double fraction_numerator_display_shift_up;
    double fraction_denominator_shift_down;
    double fraction_denominator_display_shift_down;
    double fraction_numerator_gap_min;
    double fraction_numerator_display_gap_min;
    double fraction_rule_thickness;
    double fraction_denominator_gap_min;
    double fraction_denominator_display_gap_min;
    double radical_vertical_gap;
    double radical_display_vertical_gap;
    double radical_rule_thickness;
    double radical_extra_ascender;
} SsMathConstants;

typedef struct SsTextRun {
    size_t source_start;
    size_t source_end;
    size_t glyph_start;
    size_t glyph_count;
    size_t cluster_start;
    size_t cluster_count;
    double x;
    double baseline_y;
    double advance;
    double ascent;
    double descent;
    double line_gap;
    double underline_position;
    double underline_thickness;
    double strikethrough_position;
    double strikethrough_thickness;
    SsMathConstants math;
    char *font_family;
    char *font_path;
    unsigned int font_index;
    char *font_postscript_name;
    int font_weight;
    int font_style;
    int font_stretch;
    int synthetic_bold;
    int synthetic_italic;
    char *language;
    unsigned char bidi_level;
} SsTextRun;

typedef struct SsTextCluster {
    size_t source_start;
    size_t source_end;
    size_t glyph_start;
    size_t glyph_count;
    double x;
    double baseline_y;
    double advance_x;
    double advance_y;
    SsTextExtents logical_bounds;
    SsTextExtents ink_bounds;
} SsTextCluster;

typedef struct SsTextLine {
    size_t source_start;
    size_t source_end;
    size_t run_start;
    size_t run_count;
    double baseline_y;
    SsTextExtents logical_bounds;
    SsTextExtents ink_bounds;
} SsTextLine;

#define SS_FONT_ENVIRONMENT_ID_SIZE 32

typedef struct SsFontEnvironment {
    unsigned char id[SS_FONT_ENVIRONMENT_ID_SIZE];
    uint64_t generation;
} SsFontEnvironment;

typedef struct SsTextShape {
    SsTextLine *lines;
    size_t line_count;
    SsTextRun *runs;
    size_t run_count;
    SsTextCluster *clusters;
    size_t cluster_count;
    SsTextGlyph *glyphs;
    size_t glyph_count;
    SsTextExtents logical_bounds;
    SsTextExtents ink_bounds;
    SsFontEnvironment environment;
} SsTextShape;

typedef struct SsParagraphStyle {
    size_t source_start;
    size_t source_end;
    const char *font_family;
    int font_weight;
    int font_style;
    int font_stretch;
    double letter_spacing;
} SsParagraphStyle;

typedef struct SsParagraphObject {
    size_t source_start;
    double width;
    double height;
    double baseline_from_bottom;
    double spacing;
} SsParagraphObject;

typedef struct SsParagraphOptions {
    const char *font_family;
    int font_weight;
    int font_style;
    int font_stretch;
    double font_size;
    double width;
    int wrap;
    double emoji_spacing;
    const SsParagraphStyle *styles;
    size_t style_count;
    const SsParagraphObject *objects;
    size_t object_count;
} SsParagraphOptions;

typedef struct SsInlinePosition {
    size_t line_index;
    double x;
    double baseline_y;
} SsInlinePosition;

typedef struct SsTextMeasurement {
    SsTextExtents logical_bounds;
    SsTextExtents ink_bounds;
    double first_baseline;
} SsTextMeasurement;

const char *ss_text_pango_version_string(void);
const char *ss_text_fontconfig_version_string(void);
const char *ss_text_freetype_version_string(void);
const char *ss_text_harfbuzz_version_string(void);
int ss_font_register(const char *path);
uint64_t ss_font_generation(void);
int ss_font_environment_snapshot(SsFontEnvironment *output);
int ss_font_environment_refresh(SsFontEnvironment *output);
double ss_text_measure_text(const char *text, const char *font_family, int font_weight, int font_style, int font_stretch, double font_size);
int ss_text_measure_layout(
    const char *text,
    const char *font_family,
    int font_weight,
    int font_style,
    int font_stretch,
    double font_size,
    double width,
    int wrap,
    SsTextMeasurement *measurement
);
int ss_text_shape(
    const char *text,
    const char *font_family,
    int font_weight,
    int font_style,
    int font_stretch,
    double font_size,
    double width,
    int wrap,
    SsTextShape *shape
);
void ss_text_shape_free(SsTextShape *shape);
int ss_text_shape_paragraph(
    const char *text,
    const SsParagraphOptions *options,
    SsTextShape *shape,
    SsInlinePosition *positions
);

#ifdef __cplusplus
}
#endif

#endif
