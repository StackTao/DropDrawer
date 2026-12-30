#ifndef RUNNER_DRAG_GEOMETRY_H_
#define RUNNER_DRAG_GEOMETRY_H_

namespace dropdrawer::linux_ui {

// An external XDND guide follows the pointer only after it has moved to a
// different monitor. The caller separately handles a missing pointer monitor.
constexpr bool ShouldMoveDragGuide(bool guide_from_external_drag,
                                   bool same_monitor) {
  return guide_from_external_drag && !same_monitor;
}

}  // namespace dropdrawer::linux_ui

#endif  // RUNNER_DRAG_GEOMETRY_H_
