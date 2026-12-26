"""Headless Blender entry point. Accept only the workflow's private workspace."""

import json
import os
from pathlib import Path
import sys

import bpy


def set_color(material, color):
    material.diffuse_color = color
    if material.node_tree:
        material.node_tree.nodes["Principled BSDF"].inputs["Base Color"].default_value = color


def frame_objects():
    """Set the saved layout so pixel-scale meshes are visible when the file is opened."""
    xs, ys, _ = zip(*(v.co for obj in bpy.context.scene.objects for v in obj.data.vertices))
    for area in bpy.data.screens["Layout"].areas:
        if area.type == "VIEW_3D":
            space = area.spaces.active
            space.shading.light = "FLAT"
            space.shading.color_type = "MATERIAL"
            view = space.region_3d
            view.view_perspective = "ORTHO"
            view.view_rotation = (1, 0, 0, 0)
            view.view_location = ((min(xs) + max(xs)) / 2, (min(ys) + max(ys)) / 2, 0)
            view.view_distance = max(max(xs) - min(xs), max(ys) - min(ys)) * 1.5
            space.clip_end = max(1000, view.view_distance * 2)


def observe():
    result = {}
    for obj in bpy.context.scene.objects:
        if (obj.type != "MESH" or obj.hide_viewport or obj.hide_render
                or obj.modifiers or not obj.matrix_world.is_identity):
            raise ValueError("Unexpected object")
        mesh = obj.data
        (face,) = mesh.polygons
        (material,) = mesh.materials
        if (list(face.vertices) != list(range(len(mesh.vertices)))
                or mesh.users != 1 or material.users != 1):
            raise ValueError("Expected an independent filled polygon")
        if material.node_tree:
            base = material.node_tree.nodes["Principled BSDF"].inputs["Base Color"]
            if base.is_linked or list(base.default_value) != list(material.diffuse_color):
                raise ValueError("Shader and viewport colors disagree")
        result[obj.name] = {
            "vertices": [list(vertex.co) for vertex in mesh.vertices],
            "color": list(material.diffuse_color),
        }
    return result


def main(stage):
    root = Path.cwd()
    if (not bpy.app.background or bpy.app.online_access or os.environ.get("HOME") != str(root)
            or root.parent != Path("/private/tmp") or not root.name.startswith("canopy-objects-")
            or stage not in ("create", "edit", "reopen")):
        raise RuntimeError("Requires a private offline workspace")

    before = None
    if stage == "create":
        bpy.ops.wm.read_factory_settings(use_empty=True)
        for name, item in json.load(sys.stdin).items():
            mesh = bpy.data.meshes.new(name)
            points = item["vertices"]
            mesh.from_pydata(points, [], [list(range(len(points)))])
            material = bpy.data.materials.new(name)
            set_color(material, item["color"])
            mesh.materials.append(material)
            bpy.context.scene.collection.objects.link(bpy.data.objects.new(name, mesh))
    else:
        source = root / ("create.blend" if stage == "edit" else "edit.blend")
        bpy.ops.wm.open_mainfile(filepath=str(source), load_ui=False, use_scripts=False)
        if Path(bpy.data.filepath) != source:
            raise ValueError("Wrong document")
        before = observe()
        if stage == "edit":
            ((name, change),) = json.load(sys.stdin).items()
            mesh = bpy.context.scene.objects[name].data
            for vertex, position in zip(mesh.vertices, change["vertices"], strict=True):
                vertex.co = position
            mesh.update()
            set_color(mesh.materials[0], change["color"])

    if stage != "reopen":
        frame_objects()
        destination = root / f"{stage}.blend"
        if destination.exists() or bpy.ops.wm.save_as_mainfile(
            filepath=str(destination), check_existing=True, relative_remap=False
        ) != {"FINISHED"}:
            raise ValueError("Save failed")
    print("OBJECTS " + json.dumps({"before": before, "after": observe()}))


if __name__ == "__main__":
    main(sys.argv[sys.argv.index("--") + 1])
