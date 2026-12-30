#include "drag_geometry.h"

#include <cassert>

int main() {
  const dropdrawer::linux_ui::WorkArea window_area{0, 0, 1920, 1080};
  const dropdrawer::linux_ui::WorkArea pointer_area{-1920, -51, 1920, 1080};
  const auto frame = dropdrawer::linux_ui::FrameForWorkArea(
      pointer_area, false, 500, 252, 48);
  // The pointer monitor has a negative virtual-desktop origin. Its guide must
  // end at that monitor's right edge, rather than the window monitor's edge.
  assert(frame.x == -252);
  assert(frame.y >= pointer_area.y);
  assert(frame.x + frame.width == 0);
  assert(window_area.x != pointer_area.x);
  assert(dropdrawer::linux_ui::ShouldMoveDragGuide(true, false));
  assert(!dropdrawer::linux_ui::ShouldMoveDragGuide(true, true));
  assert(!dropdrawer::linux_ui::ShouldMoveDragGuide(false, false));
  return 0;
}
