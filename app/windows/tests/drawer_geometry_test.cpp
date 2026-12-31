#include <cassert>

#include "../../desktop/drag_placement.h"
#include "../runner/drawer_geometry.h"

int main() {
  using dropdrawer::DragPlacement;
  using dropdrawer::DrawerMode;
  using dropdrawer::PlacementForDrag;
  // OLE starts on the second display, crosses back, then crosses again
  // after the guide has opened. A released drag must never move the window.
  assert(PlacementForDrag(DrawerMode::kCollapsed, true, true, false, false) ==
         DragPlacement::kShowGuide);
  assert(PlacementForDrag(DrawerMode::kDragGuide, true, true, false, false) ==
         DragPlacement::kMoveGuide);
  assert(PlacementForDrag(DrawerMode::kExpanded, true, true, true, false) ==
         DragPlacement::kShowGuide);
  assert(PlacementForDrag(DrawerMode::kDragGuide, false, true, false, false) ==
         DragPlacement::kKeep);
  assert(PlacementForDrag(DrawerMode::kExpanded, true, true, true, true) ==
         DragPlacement::kKeep);
  assert(PlacementForDrag(DrawerMode::kExpanded, true, true, false, false) ==
         DragPlacement::kKeep);

  const RECT primary_area{0, 0, 1920, 1080};
  const RECT secondary_area{-1920, -40, 0, 1040};
  const RECT primary_frame = drawer_geometry::FrameForWorkArea(
      primary_area, 96, false, 500, 252, 48);
  const RECT secondary_frame = drawer_geometry::FrameForWorkArea(
      secondary_area, 144, false, 500, 252, 48);
  assert(primary_frame.left == 1668 && primary_frame.right == 1920);
  assert(secondary_frame.left == -378 && secondary_frame.right == 0);
  assert(secondary_frame.top == 464 && secondary_frame.bottom == 536);

  // A monitor above the primary has the same horizontal extent. At 200%
  // the expanded drawer is taller than the available work area.
  const RECT above{0, -1080, 1920, -40};
  const auto expanded = drawer_geometry::FrameForWorkArea(
      above, 192, true, 1000, 410, 645);
  assert(expanded.left == 0 && expanded.right == 820);
  assert(expanded.top == -1080 && expanded.bottom == -40);
  return 0;
}
