#ifndef VIEW_SHARPNESS_H
#define VIEW_SHARPNESS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// How much fine detail a box of the picture holds, for choosing the best photo of a pothole. The box is brought to
/// the same size (160 px on its long side) first, so a far, small view and a near, motion-blurred view both score
/// low. Only comparable between views of the same object. 0 when the box is too small to judge.
///
/// `luma`: 8-bit brightness, `stride` bytes per row. `box`: x0, y0, x1, y1 in pixels.
/// Plain C so the same file is tested on the laptop (ml/tools/photo_choice_test).
double rm_view_sharpness(const uint8_t *luma, int32_t width, int32_t height, int32_t stride, const double *box);

#ifdef __cplusplus
}
#endif
#endif
