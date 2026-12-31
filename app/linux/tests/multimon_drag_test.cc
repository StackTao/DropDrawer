#include "drag_geometry.h"
#include "../../desktop/drag_placement.h"

#include <cassert>

int main() {
  using dropdrawer::DragPlacement;
  using dropdrawer::DrawerMode;
  using dropdrawer::PlacementForDrag;
  using dropdrawer::linux_ui::FrameForWorkArea;
  // A new XDND session must show the guide even on the current monitor.
  assert(PlacementForDrag(DrawerMode::kCollapsed, true, false, false, false) ==
         DragPlacement::kShowGuide);
  assert(PlacementForDrag(DrawerMode::kDragGuide, true, false, false, false) ==
         DragPlacement::kKeep);
  assert(PlacementForDrag(DrawerMode::kDragGuide, true, true, false, false) ==
         DragPlacement::kMoveGuide);
  assert(PlacementForDrag(DrawerMode::kExpanded, true, true, true, false) ==
         DragPlacement::kShowGuide);
  assert(PlacementForDrag(DrawerMode::kExpanded, true, false, true, false) ==
         DragPlacement::kKeep);
  assert(PlacementForDrag(DrawerMode::kExpanded, false, true, true, false) ==
         DragPlacement::kKeep);

  const dropdrawer::linux_ui::WorkArea pointer_area{-1920, -51, 1920, 1080};
  const auto frame = FrameForWorkArea(pointer_area, false, 500, 252, 48);
  // The pointer monitor has a negative virtual-desktop origin. Its guide must
  // end at that monitor's right edge, rather than the window monitor's edge.
  assert(frame.x == -252);
  assert(frame.y == 465);
  assert(frame.x + frame.width == 0);

  const auto above = FrameForWorkArea({0, -1080, 1920, 1040}, false, 500, 252, 48);
  assert(above.x == 1668 && above.y == -584);
  const auto below = FrameForWorkArea({40, 1080, 1200, 600}, true, 1000, 410, 645);
  assert(below.x == 40 && below.y == 1080 && below.height == 600);
  return 0;
}
