#ifndef RUNNER_DRAWER_GEOMETRY_H_
#define RUNNER_DRAWER_GEOMETRY_H_

#include <windows.h>

#include <algorithm>

namespace drawer_geometry {

// External OLE drags follow the pointer across monitors. Other placements keep
// using the monitor that owns the window, so regular mode changes are stable.
inline HMONITOR MonitorForPointerDrag(HMONITOR window_monitor,
                                      HMONITOR pointer_monitor,
                                      bool external_drag) {
  return external_drag && pointer_monitor ? pointer_monitor : window_monitor;
}

inline RECT FrameForWorkArea(const RECT& area, int dpi, bool dock_left,
                             DWORD anchor, int logical_width,
                             int logical_height) {
  const LONG width = std::min<LONG>(MulDiv(logical_width, dpi, 96),
                                    area.right - area.left);
  const LONG height = std::min<LONG>(MulDiv(logical_height, dpi, 96),
                                     area.bottom - area.top);
  const LONG center =
      area.top + MulDiv(area.bottom - area.top, static_cast<int>(anchor), 1000);
  const LONG top = std::clamp(center - height / 2, area.top,
                              std::max(area.top, area.bottom - height));
  const LONG left = dock_left ? area.left : area.right - width;
  return RECT{left, top, left + width, top + height};
}

}  // namespace drawer_geometry

#endif  // RUNNER_DRAWER_GEOMETRY_H_
