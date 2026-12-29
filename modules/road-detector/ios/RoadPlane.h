#ifndef ROAD_PLANE_H
#define ROAD_PLANE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Height of the camera above the road from one LiDAR depth picture, taken parked with the phone in its mount.
///
/// Finds the largest nearly level surface below the camera and gives the camera's distance to it, square to that
/// surface. The scooter's own front, a kerb or a car in view are left out because they do not lie on it. Gravity is
/// only used to know which surface is level, so a small gravity error does not change the height.
///
/// Plain C like RoadParallax.c, so the same file is tested on the laptop (ml/tools/camera_height_test).

typedef enum {
  RM_PLANE_OK = 0,
  RM_PLANE_BAD_INPUT = 1,
  RM_PLANE_FEW_POINTS = 2,   ///< too few depth readings below the camera
  RM_PLANE_NOT_FOUND = 3     ///< no level surface holds enough of them
} RMPlaneIssue;

typedef struct {
  int32_t issue;      ///< RMPlaneIssue
  int32_t points;     ///< depth readings looked at
  double height_m;    ///< camera to the road, square to the road
  double slope_deg;   ///< angle between the road found and level
  double share;       ///< part of the readings that lie on the road, 0-1
  double scatter_m;   ///< typical distance of those readings from the surface
  double near_m;      ///< range of the readings used (5th and 95th percentile, along the ray's depth)
  double far_m;
} RMRoadPlane;

/// depth: metres, `stride` floats per row. conf: ARKit confidence 0-2 (`conf_stride` bytes per row) or NULL.
/// fx, fy, cx, cy: camera matrix at the depth picture's size. down: gravity in camera axes (x right, y down,
/// z forward), any length. Returns out->issue.
int32_t rm_camera_height(const float *depth, int32_t width, int32_t height, int32_t stride, const uint8_t *conf,
                         int32_t conf_stride, double fx, double fy, double cx, double cy, const double *down,
                         RMRoadPlane *out);

#ifdef __cplusplus
}
#endif
#endif
