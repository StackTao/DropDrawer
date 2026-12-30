#ifndef RUNNER_DRAG_GEOMETRY_H_
#define RUNNER_DRAG_GEOMETRY_H_

#include <algorithm>

namespace dropdrawer::linux_ui {

struct WorkArea {
  int x;
  int y;
  int width;
  int height;
};

struct DrawerFrame {
  int x;
  int y;
  int width;
  int height;
};

// Keep the monitor-specific placement arithmetic independent from GTK so it
// can be checked on every CI runner, including those without X11 displays.
constexpr DrawerFrame FrameForWorkArea(WorkArea area, bool dock_left,
                                       int anchor, int logical_width,
                                       int logical_height) {
  const int width = std::min(logical_width, area.width);
  const int height = std::min(logical_height, area.height);
  const int center = area.y + area.height * anchor / 1000;
  const int top = std::clamp(center - height / 2, area.y,
                             std::max(area.y, area.y + area.height - height));
  const int left = dock_left ? area.x : area.x + area.width - width;
  return {left, top, width, height};
}

// An external XDND guide follows the pointer only after it has moved to a
// different monitor. The caller separately handles a missing pointer monitor.
constexpr bool ShouldMoveDragGuide(bool guide_from_external_drag,
                                   bool same_monitor) {
  return guide_from_external_drag && !same_monitor;
}

}  // namespace dropdrawer::linux_ui

#endif  // RUNNER_DRAG_GEOMETRY_H_
