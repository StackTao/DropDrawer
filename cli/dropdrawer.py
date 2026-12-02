#!/usr/bin/env python3
"""Run the bundled DropDrawer CLI from a source checkout."""
from pathlib import Path
import runpy

if __name__ == "__main__":
    script = Path(__file__).resolve().parents[1] / "skills/dropdrawer-push/scripts/dropdrawer.py"
    runpy.run_path(str(script), run_name="__main__")
