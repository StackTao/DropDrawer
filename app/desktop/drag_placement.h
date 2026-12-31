#ifndef DROPDRAWER_DESKTOP_DRAG_PLACEMENT_H_
#define DROPDRAWER_DESKTOP_DRAG_PLACEMENT_H_

namespace dropdrawer {

enum class DrawerMode { kCollapsed, kDragGuide, kExpanded };
enum class DragPlacement { kKeep, kShowGuide, kMoveGuide };

// An automatically opened drawer becomes a guide again on the next screen.
// Manual and pinned drawers stay where the user put them.
constexpr DragPlacement PlacementForDrag(DrawerMode mode, bool external_drag,
                                         bool crossed_monitor,
                                         bool opened_by_drag, bool pinned) {
  if (!external_drag) return DragPlacement::kKeep;
  if (mode == DrawerMode::kCollapsed) return DragPlacement::kShowGuide;
  if (!crossed_monitor) return DragPlacement::kKeep;
  if (mode == DrawerMode::kDragGuide) return DragPlacement::kMoveGuide;
  return opened_by_drag && !pinned ? DragPlacement::kShowGuide
                                   : DragPlacement::kKeep;
}

}  // namespace dropdrawer

#endif  // DROPDRAWER_DESKTOP_DRAG_PLACEMENT_H_
