#include <cassert>
#include <cstdint>

#include "../runner/drawer_geometry.h"

int main() {
  const HMONITOR primary = reinterpret_cast<HMONITOR>(static_cast<uintptr_t>(1));
  const HMONITOR secondary = reinterpret_cast<HMONITOR>(static_cast<uintptr_t>(2));

  // An external drag follows the monitor under the pointer, including a
  // monitor whose coordinates are negative in the virtual desktop.
  assert(drawer_geometry::MonitorForPointerDrag(primary, secondary, true) ==
         secondary);
  assert(drawer_geometry::MonitorForPointerDrag(primary, secondary, false) ==
         primary);

  const RECT primary_area{0, 0, 1920, 1080};
  const RECT secondary_area{-1920, -40, 0, 1040};
  const RECT primary_frame = drawer_geometry::FrameForWorkArea(
      primary_area, 96, false, 500, 252, 48);
  const RECT secondary_frame = drawer_geometry::FrameForWorkArea(
      secondary_area, 144, false, 500, 252, 48);
  assert(primary_frame.right == 1920);
  assert(secondary_frame.right == 0);
  assert(secondary_frame.left < secondary_frame.right);
  assert(secondary_frame.top >= secondary_area.top);
  assert(secondary_frame.bottom <= secondary_area.bottom);
  return 0;
}
