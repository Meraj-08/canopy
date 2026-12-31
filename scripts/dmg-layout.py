"""Set or check Finder metadata on a privately mounted Canopy disk image."""
import sys
from pathlib import Path

from ds_store import DSStore
from mac_alias import Alias

volume = Path(sys.argv[1]).resolve()
background = volume / ".background" / "sky.png"
positions = {"Canopy.app": (180, 219), "Applications": (540, 219)}
bounds = "{{140, 100}, {720, 440}}"
verify = sys.argv[2] == "verify"
with DSStore.open(str(volume / ".DS_Store"), "r" if verify else "w+") as store:
    root = store["."]
    if not verify:
        root["vSrn"] = ("long", 1)
        root["icvl"] = ("type", "icnv")
        root["bwsp"] = dict(WindowBounds=bounds, ShowToolbar=False, ShowSidebar=False,
                            ShowStatusBar=False, ShowPathbar=False, ShowTabView=False,
                            ContainerShowSidebar=False, PreviewPaneVisibility=False)
        root["icvp"] = dict(
            viewOptionsVersion=1, backgroundType=2,
            backgroundImageAlias=Alias.for_file(str(background)).to_bytes(),
            gridOffsetX=0.0, gridOffsetY=0.0, gridSpacing=100.0, arrangeBy="none",
            showIconPreview=True, showItemInfo=False, labelOnBottom=True,
            textSize=15.0, iconSize=112.0, scrollPositionX=0.0, scrollPositionY=0.0,
        )
        for name, point in positions.items():
            store[name]["Iloc"] = point
    else:
        options = root["icvp"]
        alias = Alias.from_bytes(options["backgroundImageAlias"])
        if (root["bwsp"]["WindowBounds"] != bounds or options["iconSize"] != 112
                or alias.target.cnid != background.stat().st_ino
                or any(tuple(store[name]["Iloc"]) != xy for name, xy in positions.items())):
            raise ValueError("Incorrect Finder layout or stale background reference")
