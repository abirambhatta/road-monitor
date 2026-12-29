#ifndef ROAD_PARALLAX_H
#define ROAD_PARALLAX_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Depth of a pothole from ordinary video, without LiDAR ("plane and parallax").
///
/// While the vehicle moves, the road around the hole shifts in the picture the way a flat surface must. The bottom
/// of a hole is further from the camera, so it shifts a little less. The difference gives its depth in units of the
/// camera's height above the road; multiply by the calibrated height to get centimetres.
///
/// Plain C on purpose: the same file is compiled and tested on the laptop with real ride videos
/// (ml/tools/video_depth_test). It has no Apple types and keeps no state, so it can run on any thread.

typedef enum {
  RM_OK = 0,
  RM_BAD_INPUT = 1,
  RM_FEW_ROAD_POINTS = 2,   ///< too little sharp road around the box (blur, traffic, box at the edge)
  RM_NOT_ENOUGH_MOTION = 3, ///< the camera hardly moved, or the hole could not be followed long enough
  RM_ROAD_NOT_FLAT = 4,     ///< the road around the box does not behave like a flat surface
  RM_FEW_HOLE_POINTS = 5,   ///< too little texture inside the box (water, dark, blur)
  RM_UNSTEADY = 6           ///< the frames disagree with each other
} RMIssue;

typedef struct {
  int32_t issue;           ///< RMIssue. The numbers below are only meaningful when it is RM_OK or RM_UNSTEADY.
  int32_t frames_used;     ///< frames compared with the reference frame
  int32_t road_points;     ///< points that define the road surface
  int32_t hole_points;     ///< points measured inside the box
  // All lengths are in camera heights (1.0 = the camera's height above the road). Positive = below the road.
  double depth_median;     ///< middle depth of the points inside the box
  double depth_p90;        ///< 90th percentile: the deep part, without single wrong points
  double depth_low;        ///< quartiles of the median depth found with each frame alone:
  double depth_high;       ///< how well the frames agree
  double road_scatter;     ///< quartile range of the road points around the flat surface
  double baseline;         ///< furthest camera movement used
  int32_t baseline_frame;  ///< the frame (index in `frames`) it belongs to; -1 when there is none
  double beside_left;      ///< same measurement on plain road left and right of the box (should be near 0);
  double beside_right;     ///< NaN when there was no room or no texture
  double normal[3];        ///< road direction found (unit, camera axes: x right, y down, z forward), pointing down
} RMDepth;

/// frames: `count` grey pictures (8 bit, `stride` bytes per row) in time order; `ref` is the one the box belongs to.
/// fx, fy, cx, cy: camera matrix in pixels. down: gravity in camera axes (any length), a first guess for the road's
/// direction. box: x0, y0, x1, y1 in pixels. Returns out->issue.
int32_t rm_pothole_depth(const uint8_t *const *frames, int32_t count, int32_t ref, int32_t width, int32_t height,
                         int32_t stride, double fx, double fy, double cx, double cy, const double *down,
                         const double *box, RMDepth *out);

#ifdef __cplusplus
}
#endif
#endif
