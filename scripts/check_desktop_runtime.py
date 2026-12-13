"""Exercise the exact desktop binaries being packaged, without an account."""
import argparse
import ctypes
import json
from pathlib import Path
import re
import subprocess


def check_library(library, probe=None):
    bindings = Path(__file__).resolve().parents[1] / "app/lib/services/p2p_ffi.dart"
    symbols = sorted(set(re.findall(r"""['"](dropdrawer_p2p_\w+)['"]""", bindings.read_text(encoding="utf8"))))
    if "dropdrawer_p2p_start" not in symbols:
        raise ValueError("Could not read P2P bindings")
    if probe:
        # macOS: the probe must be signed by the app team with library validation.
        subprocess.run([probe, library, *symbols], check=True, timeout=20)
    else:
        lib = ctypes.CDLL(str(library.resolve()))
        for name in symbols:
            getattr(lib, name)
    print(f"Loaded {library} and resolved {len(symbols)} Dart FFI exports")


def check_helper(helper):
    # No desktop discovery, session access, or network requests.
    request = {"jsonrpc": "2.0", "id": 1, "method": "tools/list"}
    result = subprocess.run([helper.resolve(), "mcp"], check=True, timeout=20,
                            input=json.dumps(request) + "\n", stdout=subprocess.PIPE,
                            encoding="utf8")
    reply = json.loads(result.stdout)
    names = {tool["name"] for tool in reply["result"]["tools"]}
    if reply["id"] != request["id"] or not {"push_file", "desktop_status"} <= names:
        raise ValueError("Packaged helper returned unexpected MCP tools")
    print(f"Started {helper} and checked MCP tool discovery")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library", type=Path)
    parser.add_argument("helper", type=Path)
    parser.add_argument("--probe", type=Path)
    args = parser.parse_args()
    check_library(args.library, args.probe)
    check_helper(args.helper)
