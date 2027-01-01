"""Validate Finder's saved layout on the compressed, read-only Sky image."""
import stat
import sys
from pathlib import Path

from ds_store.store import DSStore, codecs
from mac_alias import Alias

volume = Path(sys.argv[1])
background = volume / ".background" / "sky.png"
positions = {"Canopy.app": (180, 219), "Applications": (540, 219)}
visible = {p.name for p in volume.iterdir()
           if not p.name.startswith(".") and not p.lstat().st_flags & stat.UF_HIDDEN}
if visible != set(positions):
    raise ValueError(f"Unexpected visible items: {visible}")

# Finder may split bookmarks across pBBk and pBB0. Leave those opaque
# because mac_alias expects a standalone bookmark. Check the image alias.
codecs.pop(b"pBBk", None)
with DSStore.open(str(volume / ".DS_Store"), "r") as store:
    root = store["."]
    # Finder can omit vstl for the default icon view. Switching to list
    # view retains the icon settings and positions, so check any override.
    try:
        view = root["vstl"]
    except KeyError:
        pass
    else:
        if view != (b"type", b"icnv"):
            raise ValueError(f"Expected Finder icon view, got {view!r}")
    window = root["bwsp"]
    options = root["icvp"]
    alias = Alias.from_bytes(options["backgroundImageAlias"])
    if (not window["WindowBounds"].endswith("{720, 468}}")
            or window["ShowToolbar"] or window["ShowSidebar"]
            or options["iconSize"] != 112 or options["backgroundType"] != 2
            or options["arrangeBy"] != "none"
            or alias.target.cnid != background.stat().st_ino
            or any(tuple(store[name]["Iloc"]) != xy for name, xy in positions.items())):
        raise ValueError("Incorrect Finder window, icons or background reference")
