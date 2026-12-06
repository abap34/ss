#include "backend.h"

#include <cairo-pdf.h>
#include <cairo-ft.h>
#include <cairo.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <ft2build.h>
#include FT_FREETYPE_H

static _Thread_local char ss_pdf_last_error_message[512];
static _Thread_local int ss_pdf_last_error_write;

static int ss_pdf_status_is_write_failure(cairo_status_t status) {
    return status == CAIRO_STATUS_WRITE_ERROR ||
        status == CAIRO_STATUS_FILE_NOT_FOUND ||
        status == CAIRO_STATUS_TEMP_FILE_ERROR;
}

static void ss_pdf_record_last_error(const char *message, int is_write) {
    snprintf(
        ss_pdf_last_error_message,
        sizeof(ss_pdf_last_error_message),
        "%s",
        message == NULL ? "unknown Cairo PDF failure" : message
    );
    ss_pdf_last_error_write = is_write;
}

void ss_pdf_clear_last_error(void) {
    ss_pdf_last_error_message[0] = '\0';
    ss_pdf_last_error_write = 0;
}

const char *ss_pdf_last_error(void) {
    return ss_pdf_last_error_message;
}

typedef struct SsPdfFontFace {
    char *path;
    long index;
    cairo_font_face_t *face;
    struct SsPdfFontFace *next;
} SsPdfFontFace;

struct SsPdf {
    cairo_surface_t *surface;
    cairo_t *pdf_cr;
    cairo_t *cr;
    SsPdfFontFace *font_faces;
    double item_opacity;
    int item_blend_mode;
    int item_active;
    char error_message[512];
};

void ss_pdf_set_error(SsPdf *pdf, const char *message) {
    if (pdf == NULL || message == NULL) return;
    snprintf(pdf->error_message, sizeof(pdf->error_message), "%s", message);
}

cairo_t *ss_pdf_cairo_context(SsPdf *pdf) {
    return pdf == NULL ? NULL : pdf->cr;
}

static void ss_pdf_set_rgb(double r, double g, double b, cairo_t *cr) {
    cairo_set_source_rgb(cr, r, g, b);
}

static cairo_operator_t ss_pdf_blend_operator(int blend_mode) {
    switch (blend_mode) {
        case 1: return CAIRO_OPERATOR_MULTIPLY;
        case 2: return CAIRO_OPERATOR_SCREEN;
        case 3: return CAIRO_OPERATOR_OVERLAY;
        case 4: return CAIRO_OPERATOR_DARKEN;
        case 5: return CAIRO_OPERATOR_LIGHTEN;
        default: return CAIRO_OPERATOR_OVER;
    }
}

typedef struct SsFtFaceData {
    FT_Library library;
    FT_Face face;
} SsFtFaceData;

static cairo_user_data_key_t ss_ft_face_data_key;

static void ss_ft_face_data_destroy(void *opaque) {
    SsFtFaceData *data = (SsFtFaceData *)opaque;
    if (data == NULL) return;
    if (data->face != NULL) FT_Done_Face(data->face);
    if (data->library != NULL) FT_Done_FreeType(data->library);
    free(data);
}

static void ss_pdf_destroy_font_faces(SsPdf *pdf) {
    if (pdf == NULL) return;
    while (pdf->font_faces != NULL) {
        SsPdfFontFace *entry = pdf->font_faces;
        pdf->font_faces = entry->next;
        if (entry->face != NULL) cairo_font_face_destroy(entry->face);
        free(entry->path);
        free(entry);
    }
}

static cairo_font_face_t *ss_pdf_font_face(SsPdf *pdf, const char *path, long index) {
    if (pdf == NULL) return NULL;
    if (path == NULL || path[0] == '\0') {
        ss_pdf_set_error(pdf, "missing PDF font path");
        return NULL;
    }
    for (SsPdfFontFace *entry = pdf->font_faces; entry != NULL; entry = entry->next) {
        if (entry->index == index && strcmp(entry->path, path) == 0) return entry->face;
    }

    FT_Library library = NULL;
    FT_Face face = NULL;
    cairo_font_face_t *cairo_face = NULL;
    SsFtFaceData *face_data = NULL;
    SsPdfFontFace *entry = NULL;
    if (FT_Init_FreeType(&library) != 0) {
        ss_pdf_set_error(pdf, "could not initialize FreeType for PDF text");
        goto fail;
    }
    if (FT_New_Face(library, path, index, &face) != 0) {
        snprintf(pdf->error_message, sizeof(pdf->error_message), "could not load PDF font face: %s", path);
        goto fail;
    }
    cairo_face = cairo_ft_font_face_create_for_ft_face(face, 0);
    if (cairo_face == NULL) {
        ss_pdf_set_error(pdf, "could not allocate the Cairo PDF font face");
        goto fail;
    }
    const cairo_status_t face_status = cairo_font_face_status(cairo_face);
    if (face_status != CAIRO_STATUS_SUCCESS) {
        snprintf(
            pdf->error_message,
            sizeof(pdf->error_message),
            "could not create the Cairo PDF font face: %s",
            cairo_status_to_string(face_status)
        );
        goto fail;
    }
    face_data = (SsFtFaceData *)calloc(1, sizeof(SsFtFaceData));
    if (face_data == NULL) {
        ss_pdf_set_error(pdf, "could not allocate PDF font-face state");
        goto fail;
    }
    face_data->library = library;
    face_data->face = face;
    const cairo_status_t user_data_status = cairo_font_face_set_user_data(
        cairo_face,
        &ss_ft_face_data_key,
        face_data,
        ss_ft_face_data_destroy
    );
    if (user_data_status != CAIRO_STATUS_SUCCESS) {
        snprintf(
            pdf->error_message,
            sizeof(pdf->error_message),
            "could not retain the PDF font face: %s",
            cairo_status_to_string(user_data_status)
        );
        goto fail;
    }
    face_data = NULL;
    library = NULL;
    face = NULL;

    entry = (SsPdfFontFace *)calloc(1, sizeof(SsPdfFontFace));
    if (entry == NULL) {
        ss_pdf_set_error(pdf, "could not allocate the PDF font-face cache entry");
        goto fail;
    }
    const size_t path_length = strlen(path);
    entry->path = (char *)malloc(path_length + 1);
    if (entry->path == NULL) {
        ss_pdf_set_error(pdf, "could not copy the PDF font path");
        goto fail;
    }
    memcpy(entry->path, path, path_length + 1);
    entry->index = index;
    entry->face = cairo_face;
    entry->next = pdf->font_faces;
    pdf->font_faces = entry;
    return cairo_face;

fail:
    if (entry != NULL) {
        free(entry->path);
        free(entry);
    }
    if (cairo_face != NULL) cairo_font_face_destroy(cairo_face);
    if (face_data != NULL) free(face_data);
    if (face != NULL) FT_Done_Face(face);
    if (library != NULL) FT_Done_FreeType(library);
    return NULL;
}

const char *ss_pdf_cairo_version_string(void) {
    return cairo_version_string();
}

SsPdf *ss_pdf_create(const char *path, double width, double height) {
    ss_pdf_clear_last_error();
    SsPdf *pdf = (SsPdf *)calloc(1, sizeof(SsPdf));
    if (pdf == NULL) {
        ss_pdf_record_last_error("could not allocate the Cairo PDF renderer", 0);
        return NULL;
    }

    pdf->surface = cairo_pdf_surface_create(path, width, height);
    if (pdf->surface == NULL || cairo_surface_status(pdf->surface) != CAIRO_STATUS_SUCCESS) {
        const cairo_status_t status = pdf->surface == NULL ? CAIRO_STATUS_NO_MEMORY : cairo_surface_status(pdf->surface);
        ss_pdf_record_last_error(cairo_status_to_string(status), ss_pdf_status_is_write_failure(status));
        ss_pdf_destroy(pdf);
        return NULL;
    }

    pdf->pdf_cr = cairo_create(pdf->surface);
    pdf->cr = pdf->pdf_cr;
    if (pdf->pdf_cr == NULL || cairo_status(pdf->pdf_cr) != CAIRO_STATUS_SUCCESS) {
        const cairo_status_t status = pdf->pdf_cr == NULL ? CAIRO_STATUS_NO_MEMORY : cairo_status(pdf->pdf_cr);
        ss_pdf_record_last_error(cairo_status_to_string(status), ss_pdf_status_is_write_failure(status));
        ss_pdf_destroy(pdf);
        return NULL;
    }

    return pdf;
}

void ss_pdf_destroy(SsPdf *pdf) {
    if (pdf == NULL) return;
    if (pdf->pdf_cr != NULL) cairo_destroy(pdf->pdf_cr);
    ss_pdf_destroy_font_faces(pdf);
    if (pdf->surface != NULL) cairo_surface_destroy(pdf->surface);
    free(pdf);
}

const char *ss_pdf_status_string(const SsPdf *pdf) {
    const char *message = NULL;
    int is_write = 0;
    if (pdf == NULL) {
        ss_pdf_record_last_error("invalid PDF renderer", ss_pdf_last_error_write);
        return ss_pdf_last_error_message;
    }
    if (pdf->error_message[0] != '\0') {
        message = pdf->error_message;
    }
    if (message == NULL && pdf->cr != NULL && cairo_status(pdf->cr) != CAIRO_STATUS_SUCCESS) {
        const cairo_status_t status = cairo_status(pdf->cr);
        message = cairo_status_to_string(status);
        is_write = ss_pdf_status_is_write_failure(status);
    }
    if (message == NULL && pdf->surface != NULL && cairo_surface_status(pdf->surface) != CAIRO_STATUS_SUCCESS) {
        const cairo_status_t status = cairo_surface_status(pdf->surface);
        message = cairo_status_to_string(status);
        is_write = ss_pdf_status_is_write_failure(status);
    }
    if (message == NULL) message = cairo_status_to_string(CAIRO_STATUS_SUCCESS);
    ss_pdf_record_last_error(message, is_write);
    return ss_pdf_last_error_message;
}

int ss_pdf_failure_is_write(const SsPdf *pdf) {
    if (pdf == NULL) return ss_pdf_last_error_write;
    if (pdf->cr != NULL && cairo_status(pdf->cr) != CAIRO_STATUS_SUCCESS) {
        return ss_pdf_status_is_write_failure(cairo_status(pdf->cr));
    }
    if (pdf->surface != NULL && cairo_surface_status(pdf->surface) != CAIRO_STATUS_SUCCESS) {
        return ss_pdf_status_is_write_failure(cairo_surface_status(pdf->surface));
    }
    return 0;
}

void ss_pdf_set_creator(SsPdf *pdf, const char *creator) {
    if (pdf == NULL || pdf->surface == NULL) return;
    cairo_pdf_surface_set_metadata(pdf->surface, CAIRO_PDF_METADATA_CREATOR, creator);
}

void ss_pdf_begin_page(SsPdf *pdf, double width, double height) {
    if (pdf == NULL || pdf->surface == NULL) return;
    cairo_pdf_surface_set_size(pdf->surface, width, height);
}

void ss_pdf_end_page(SsPdf *pdf) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_show_page(pdf->cr);
}

int ss_pdf_finish(SsPdf *pdf) {
    if (pdf == NULL) return 1;
    if (pdf->surface == NULL || pdf->pdf_cr == NULL) {
        ss_pdf_set_error(pdf, "invalid PDF renderer state while finishing output");
        return 1;
    }
    cairo_surface_finish(pdf->surface);
    if (cairo_status(pdf->pdf_cr) != CAIRO_STATUS_SUCCESS) return 1;
    if (cairo_surface_status(pdf->surface) != CAIRO_STATUS_SUCCESS) return 1;
    return 0;
}

int ss_pdf_begin_item(SsPdf *pdf, const SsLayerEffects *effects) {
    if (pdf == NULL || pdf->cr == NULL) return 1;
    if (effects == NULL) {
        ss_pdf_set_error(pdf, "missing item effects");
        return 1;
    }
    if (pdf->item_active) {
        ss_pdf_set_error(pdf, "nested PDF item");
        return 1;
    }
    if (effects->opacity < 0 || effects->opacity > 1) {
        ss_pdf_set_error(pdf, "invalid item opacity");
        return 1;
    }
    cairo_save(pdf->cr);
    pdf->item_opacity = effects->opacity;
    pdf->item_blend_mode = effects->blend_mode;
    pdf->item_active = 1;
    cairo_matrix_t matrix;
    cairo_matrix_init(
        &matrix,
        effects->xx,
        effects->yx,
        effects->xy,
        effects->yy,
        effects->x0,
        effects->y0
    );
    cairo_transform(pdf->cr, &matrix);
    if (effects->has_clip) {
        cairo_rectangle(
            pdf->cr,
            effects->clip_x,
            effects->clip_y,
            effects->clip_width,
            effects->clip_height
        );
        cairo_clip(pdf->cr);
    }
    if (effects->opacity != 1 || effects->blend_mode != 0) cairo_push_group(pdf->cr);
    return cairo_status(pdf->cr) == CAIRO_STATUS_SUCCESS ? 0 : 1;
}

int ss_pdf_end_item(SsPdf *pdf) {
    if (pdf == NULL || pdf->cr == NULL) return 1;
    if (!pdf->item_active) {
        ss_pdf_set_error(pdf, "PDF item is not active");
        return 1;
    }
    if (pdf->item_opacity != 1 || pdf->item_blend_mode != 0) {
        cairo_pop_group_to_source(pdf->cr);
        cairo_set_operator(pdf->cr, ss_pdf_blend_operator(pdf->item_blend_mode));
        cairo_paint_with_alpha(pdf->cr, pdf->item_opacity);
    }
    cairo_restore(pdf->cr);
    pdf->item_active = 0;
    return cairo_status(pdf->cr) == CAIRO_STATUS_SUCCESS ? 0 : 1;
}

void ss_pdf_state_save(SsPdf *pdf) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_save(pdf->cr);
}

void ss_pdf_state_restore(SsPdf *pdf) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_restore(pdf->cr);
}

void ss_pdf_path_new(SsPdf *pdf) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_new_path(pdf->cr);
}

void ss_pdf_path_move_to(SsPdf *pdf, double x, double y) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_move_to(pdf->cr, x, y);
}

void ss_pdf_path_line_to(SsPdf *pdf, double x, double y) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_line_to(pdf->cr, x, y);
}

void ss_pdf_path_curve_to(SsPdf *pdf, double x1, double y1, double x2, double y2, double x3, double y3) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_curve_to(pdf->cr, x1, y1, x2, y2, x3, y3);
}

void ss_pdf_path_close(SsPdf *pdf) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_close_path(pdf->cr);
}

static cairo_fill_rule_t ss_pdf_fill_rule(int fill_rule) {
    return fill_rule == 1 ? CAIRO_FILL_RULE_EVEN_ODD : CAIRO_FILL_RULE_WINDING;
}

static cairo_extend_t ss_pdf_gradient_extend(int spread) {
    switch (spread) {
        case 1: return CAIRO_EXTEND_REPEAT;
        case 2: return CAIRO_EXTEND_REFLECT;
        default: return CAIRO_EXTEND_PAD;
    }
}

static void ss_pdf_add_gradient_stops(
    cairo_pattern_t *pattern,
    const double *offsets,
    const double *colors,
    size_t stop_count,
    double alpha
) {
    if (pattern == NULL || offsets == NULL || colors == NULL) return;
    for (size_t index = 0; index < stop_count; index++) {
        cairo_pattern_add_color_stop_rgba(
            pattern,
            offsets[index],
            colors[index * 3],
            colors[index * 3 + 1],
            colors[index * 3 + 2],
            alpha
        );
    }
}

void ss_pdf_path_clip(SsPdf *pdf, int fill_rule) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_set_fill_rule(pdf->cr, ss_pdf_fill_rule(fill_rule));
    cairo_clip(pdf->cr);
}

void ss_pdf_path_fill_solid(SsPdf *pdf, double r, double g, double b, double alpha, int fill_rule) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_set_source_rgba(pdf->cr, r, g, b, alpha);
    cairo_set_fill_rule(pdf->cr, ss_pdf_fill_rule(fill_rule));
    cairo_fill(pdf->cr);
}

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
) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_pattern_t *pattern = cairo_pattern_create_linear(x1, y1, x2, y2);
    if (pattern == NULL) return;
    ss_pdf_add_gradient_stops(pattern, offsets, colors, stop_count, alpha);
    cairo_pattern_set_extend(pattern, ss_pdf_gradient_extend(spread));
    cairo_set_source(pdf->cr, pattern);
    cairo_set_fill_rule(pdf->cr, ss_pdf_fill_rule(fill_rule));
    cairo_fill(pdf->cr);
    cairo_pattern_destroy(pattern);
}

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
) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_pattern_t *pattern = cairo_pattern_create_radial(x1, y1, radius1, x2, y2, radius2);
    if (pattern == NULL) return;
    ss_pdf_add_gradient_stops(pattern, offsets, colors, stop_count, alpha);
    cairo_pattern_set_extend(pattern, ss_pdf_gradient_extend(spread));
    cairo_set_source(pdf->cr, pattern);
    cairo_set_fill_rule(pdf->cr, ss_pdf_fill_rule(fill_rule));
    cairo_fill(pdf->cr);
    cairo_pattern_destroy(pattern);
}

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
) {
    if (pdf == NULL || pdf->cr == NULL) return;
    cairo_set_source_rgba(pdf->cr, r, g, b, alpha);
    cairo_set_line_width(pdf->cr, line_width);
    cairo_set_line_cap(pdf->cr, line_cap == 1 ? CAIRO_LINE_CAP_ROUND : (line_cap == 2 ? CAIRO_LINE_CAP_SQUARE : CAIRO_LINE_CAP_BUTT));
    cairo_set_line_join(pdf->cr, line_join == 1 ? CAIRO_LINE_JOIN_ROUND : (line_join == 2 ? CAIRO_LINE_JOIN_BEVEL : CAIRO_LINE_JOIN_MITER));
    cairo_set_miter_limit(pdf->cr, miter_limit);
    cairo_set_dash(pdf->cr, dashes, (int)dash_count, dash_offset);
    cairo_stroke(pdf->cr);
    cairo_set_dash(pdf->cr, NULL, 0, 0);
}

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
) {
    if (pdf == NULL) return 1;
    if (pdf->cr == NULL || font_path == NULL || utf8 == NULL || utf8_length < 0 ||
        glyph_count < 0 || cluster_count < 0 || font_size <= 0 ||
        (glyph_count > 0 && glyphs == NULL) || (cluster_count > 0 && clusters == NULL)) {
        ss_pdf_set_error(pdf, "invalid PDF glyph run");
        return 1;
    }

    cairo_font_face_t *cairo_face = NULL;
    cairo_glyph_t *cairo_glyphs = NULL;
    cairo_text_cluster_t *cairo_clusters = NULL;
    int result = 1;

    cairo_face = ss_pdf_font_face(pdf, font_path, font_index);
    if (cairo_face == NULL) {
        if (pdf->error_message[0] == '\0') ss_pdf_set_error(pdf, "could not load the PDF font face");
        goto cleanup;
    }

    if (glyph_count > 0) {
        cairo_glyphs = cairo_glyph_allocate(glyph_count);
        if (cairo_glyphs == NULL) {
            ss_pdf_set_error(pdf, "could not allocate Cairo glyphs for PDF text");
            goto cleanup;
        }
        for (int index = 0; index < glyph_count; index++) {
            cairo_glyphs[index].index = glyphs[index].id;
            cairo_glyphs[index].x = glyphs[index].x;
            cairo_glyphs[index].y = glyphs[index].y;
        }
    }
    if (cluster_count > 0) {
        cairo_clusters = cairo_text_cluster_allocate(cluster_count);
        if (cairo_clusters == NULL) {
            ss_pdf_set_error(pdf, "could not allocate Cairo text clusters for PDF text");
            goto cleanup;
        }
        for (int index = 0; index < cluster_count; index++) {
            cairo_clusters[index].num_bytes = clusters[index].bytes;
            cairo_clusters[index].num_glyphs = clusters[index].glyphs;
        }
    }

    cairo_save(pdf->cr);
    cairo_set_font_face(pdf->cr, cairo_face);
    cairo_set_font_size(pdf->cr, font_size);
    ss_pdf_set_rgb(r, g, b, pdf->cr);
    cairo_show_text_glyphs(
        pdf->cr,
        utf8,
        utf8_length,
        cairo_glyphs,
        glyph_count,
        cairo_clusters,
        cluster_count,
        backward ? CAIRO_TEXT_CLUSTER_FLAG_BACKWARD : 0
    );
    cairo_restore(pdf->cr);
    result = cairo_status(pdf->cr) == CAIRO_STATUS_SUCCESS ? 0 : 1;

cleanup:
    if (cairo_clusters != NULL) cairo_text_cluster_free(cairo_clusters);
    if (cairo_glyphs != NULL) cairo_glyph_free(cairo_glyphs);
    return result;
}
