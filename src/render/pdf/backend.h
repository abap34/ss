#ifndef SS_RENDER_PDF_BACKEND_H
#define SS_RENDER_PDF_BACKEND_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* The native PDF backend: Cairo drawing, raster and SVG assets, and the qpdf
 * bridge. Text is shaped by the native text library (src/render/text/native.h);
 * this backend only draws the glyph runs it produced. */

typedef struct SsPdf SsPdf;

typedef struct SsRasterMetadata {
    size_t pixel_width;
    size_t pixel_height;
    size_t oriented_width;
    size_t oriented_height;
    int orientation;
    int has_alpha;
    int color_space;
} SsRasterMetadata;

typedef struct SsSvgMetadata {
    double width;
    double height;
    int has_view_box;
    double view_box_x;
    double view_box_y;
    double view_box_width;
    double view_box_height;
} SsSvgMetadata;

typedef struct SsPdfDocumentMetadata {
    size_t page_count;
    int encrypted;
    int has_javascript;
} SsPdfDocumentMetadata;

typedef struct SsPdfPageMetadata {
    double boxes[5][4];
    double user_unit;
    int rotation;
    size_t annotation_count;
    int has_unsafe_annotations;
} SsPdfPageMetadata;

typedef struct SsReplayGlyph {
    unsigned long id;
    double x;
    double y;
} SsReplayGlyph;

typedef struct SsReplayCluster {
    int bytes;
    int glyphs;
} SsReplayCluster;

typedef struct SsLayerEffects {
    double xx;
    double yx;
    double xy;
    double yy;
    double x0;
    double y0;
    int has_clip;
    double clip_x;
    double clip_y;
    double clip_width;
    double clip_height;
    double opacity;
    int blend_mode;
} SsLayerEffects;

typedef struct SsQpdfLayer {
    const char *path;
    size_t page_index;
    int box;
    double x;
    double y;
    double width;
    double height;
    int copy_annotations;
    SsLayerEffects effects;
} SsQpdfLayer;

typedef enum SsQpdfLinkKind {
    SS_QPDF_LINK_URI = 0,
    SS_QPDF_LINK_DESTINATION = 1
} SsQpdfLinkKind;

typedef struct SsQpdfLink {
    size_t page_index;
    int kind;
    const char *target;
    double x;
    double y;
    double width;
    double height;
} SsQpdfLink;

typedef struct SsQpdfDestination {
    size_t page_index;
    const char *name;
    double x;
    double y;
} SsQpdfDestination;

const char *ss_pdf_cairo_version_string(void);
const char *ss_pdf_librsvg_version_string(void);
const char *ss_pdf_gdk_pixbuf_version_string(void);

SsPdf *ss_pdf_create(const char *path, double width, double height);
void ss_pdf_destroy(SsPdf *pdf);
const char *ss_pdf_status_string(const SsPdf *pdf);
void ss_pdf_clear_last_error(void);
const char *ss_pdf_last_error(void);
int ss_pdf_failure_is_write(const SsPdf *pdf);
void ss_pdf_set_creator(SsPdf *pdf, const char *creator);
void ss_pdf_begin_page(SsPdf *pdf, double width, double height);
void ss_pdf_end_page(SsPdf *pdf);
int ss_pdf_finish(SsPdf *pdf);
int ss_pdf_begin_item(SsPdf *pdf, const SsLayerEffects *effects);
int ss_pdf_end_item(SsPdf *pdf);
void ss_pdf_state_save(SsPdf *pdf);
void ss_pdf_state_restore(SsPdf *pdf);
void ss_pdf_path_new(SsPdf *pdf);
void ss_pdf_path_move_to(SsPdf *pdf, double x, double y);
void ss_pdf_path_line_to(SsPdf *pdf, double x, double y);
void ss_pdf_path_curve_to(SsPdf *pdf, double x1, double y1, double x2, double y2, double x3, double y3);
void ss_pdf_path_close(SsPdf *pdf);
void ss_pdf_path_clip(SsPdf *pdf, int fill_rule);
void ss_pdf_path_fill_solid(SsPdf *pdf, double r, double g, double b, double alpha, int fill_rule);
void ss_pdf_path_fill_linear(
    SsPdf *pdf,
    double x1,
    double y1,
    double x2,
    double y2,
    const double *offsets,
    const double *colors,
    size_t stop_count,
    int spread,
    double alpha,
    int fill_rule
);
void ss_pdf_path_fill_radial(
    SsPdf *pdf,
    double x1,
    double y1,
    double radius1,
    double x2,
    double y2,
    double radius2,
    const double *offsets,
    const double *colors,
    size_t stop_count,
    int spread,
    double alpha,
    int fill_rule
);
void ss_pdf_path_stroke(
    SsPdf *pdf,
    double r,
    double g,
    double b,
    double alpha,
    double line_width,
    int line_cap,
    int line_join,
    double miter_limit,
    const double *dashes,
    size_t dash_count,
    double dash_offset
);
int ss_pdf_draw_glyph_run(
    SsPdf *pdf,
    const char *font_path,
    long font_index,
    double font_size,
    double r,
    double g,
    double b,
    const char *utf8,
    int utf8_length,
    const SsReplayGlyph *glyphs,
    int glyph_count,
    const SsReplayCluster *clusters,
    int cluster_count,
    int backward
);
int ss_raster_metadata_bytes(const unsigned char *bytes, size_t length, SsRasterMetadata *metadata);
int ss_pdf_draw_raster(SsPdf *pdf, const char *path, double x, double y, double width, double height);
int ss_svg_metadata_bytes(const unsigned char *bytes, size_t length, SsSvgMetadata *metadata);
int ss_pdf_draw_svg(SsPdf *pdf, const char *path, double x, double y, double width, double height);
int ss_pdf_draw_svg_tinted(SsPdf *pdf, const char *path, double x, double y, double width, double height, double r, double g, double b);
#if defined(__GNUC__) || defined(__clang__)
#define SS_QPDF_BRIDGE_API __attribute__((visibility("default")))
#else
#define SS_QPDF_BRIDGE_API
#endif

SS_QPDF_BRIDGE_API const char *ss_qpdf_version_string(void);
SS_QPDF_BRIDGE_API int ss_qpdf_validate(const char *path, size_t expected_page_count, int strict);
SS_QPDF_BRIDGE_API int ss_qpdf_merge(
    const char *output,
    const char *const *inputs,
    size_t input_count,
    int single_page_inputs,
    const SsQpdfLink *links,
    size_t link_count,
    const SsQpdfDestination *destinations,
    size_t destination_count
);
SS_QPDF_BRIDGE_API int ss_qpdf_replace_pages(
    const char *output,
    const char *base,
    const char *const *replacements,
    const size_t *page_indices,
    size_t replacement_count
);
SS_QPDF_BRIDGE_API int ss_qpdf_empty(const char *output);
SS_QPDF_BRIDGE_API int ss_qpdf_page_sizes(const char *path, int box, double *widths, double *heights, size_t page_count);
SS_QPDF_BRIDGE_API int ss_qpdf_metadata_bytes(
    const unsigned char *bytes,
    size_t length,
    SsPdfDocumentMetadata *document,
    SsPdfPageMetadata *pages,
    size_t page_capacity
);
SS_QPDF_BRIDGE_API int ss_qpdf_compose(const char *output, const SsQpdfLayer *layers, size_t layer_count);
SS_QPDF_BRIDGE_API const char *ss_qpdf_last_error(void);

#undef SS_QPDF_BRIDGE_API

#ifdef __cplusplus
}
#endif

#endif
