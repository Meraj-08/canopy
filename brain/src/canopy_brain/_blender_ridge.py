"""Executed only by Blender's bundled Python in a disposable working directory."""

from pathlib import Path
import json
import os
import sys

import bpy


def observe():
    (obj,) = bpy.context.scene.objects
    (line,) = obj.data.splines
    if (obj.name != "Ridge" or line.type != "POLY" or line.use_cyclic_u
            or obj.hide_render or obj.hide_viewport or not obj.matrix_world.is_identity):
        raise ValueError("Unexpected scene")
    points = []
    for point in line.points:
        x, y, z, w = point.co
        if z != 0 or w != 1:
            raise ValueError("Unexpected stroke plane")
        points.append([x, y])
    return {"points": points, "width": round(obj.data.bevel_depth, 6)}


def main(stage):
    root = Path.cwd()
    if (not bpy.app.background or bpy.app.online_access
            or root.parent != Path("/private/tmp") or not root.name.startswith("canopy-ridge-")
            or os.environ.get("HOME") != str(root) or stage not in ("draw", "edit", "correct", "reopen")):
        raise RuntimeError("Requires an isolated offline Blender workspace")
    before = None
    if stage == "draw":
        bpy.ops.wm.read_factory_settings(use_empty=True)
        curve = bpy.data.curves.new("Ridge", "CURVE")
        curve.dimensions = "3D"
        curve.bevel_depth = 0.05
        line = curve.splines.new("POLY")
        line.points.add(6)
        vertices = [(-4, -1), (-2, 1), (-1, 0), (0, 2), (1, 0), (2, 1), (4, -1)]
        for point, (x, y) in zip(line.points, vertices, strict=True):
            point.co = (x, y, 0, 1)
        bpy.context.scene.collection.objects.link(bpy.data.objects.new("Ridge", curve))
    else:
        source = {"edit": "draw", "correct": "edit", "reopen": "correct"}[stage]
        path = root / f"{source}.blend"
        bpy.ops.wm.open_mainfile(filepath=str(path), load_ui=False, use_scripts=False)
        if Path(bpy.data.filepath) != path:
            raise ValueError("Wrong document")
        before = observe()
        curve = bpy.context.scene.objects["Ridge"].data
        summit = curve.splines[0].points[3]
        if stage == "edit":
            curve.bevel_depth *= 2
            summit.co = (2, 3, 0, 1)
        elif stage == "correct":
            summit.co.x = 0

    if stage != "reopen":
        output = root / f"{stage}.blend"
        if output.exists() or bpy.ops.wm.save_as_mainfile(
            filepath=str(output), check_existing=True, relative_remap=False
        ) != {"FINISHED"}:
            raise ValueError("Could not save revision")
    print("RIDGE " + json.dumps({"before": before, "after": observe()}))


if __name__ == "__main__":
    main(sys.argv[sys.argv.index("--") + 1])
