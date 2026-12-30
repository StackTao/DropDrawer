#include "drag_geometry.h"

#include <cassert>

int main() {
  assert(dropdrawer::linux_ui::ShouldMoveDragGuide(true, false));
  assert(!dropdrawer::linux_ui::ShouldMoveDragGuide(true, true));
  assert(!dropdrawer::linux_ui::ShouldMoveDragGuide(false, false));
  return 0;
}
