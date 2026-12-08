#!/usr/bin/env python3
"""D-54：从确认过的 SVG 源稿生成 Xcode 的应用和菜单栏图标，不依赖第三方库。"""

import json
from pathlib import Path
from shutil import copyfile


ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Design/Icons"


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def main():
    icon = ROOT / "wdrop/AppIcon.icon"
    (icon / "Assets").mkdir(parents=True, exist_ok=True)
    # D-54：浅色和深色共用定稿；SVG 已铺满画布，外轮廓由系统裁切。
    copyfile(SOURCES / "app-icon.svg", icon / "Assets/app-icon.svg")
    write_json(
        icon / "icon.json",
        {
            "fill": {"solid": "extended-gray:1.00000,1.00000"},
            "groups": [
                {
                    "name": "wdrop",
                    "layers": [
                        {
                            "name": "Pocket",
                            "image-name": "app-icon.svg",
                            "glass": False,
                        }
                    ],
                    "shadow": {"kind": "none", "opacity": 0},
                    "translucency": {"enabled": False, "value": 0},
                    "specular": False,
                }
            ],
            "supported-platforms": {"circles": [], "squares": "shared"},
        },
    )

    catalog = ROOT / "wdrop/Assets.xcassets"
    info = {"author": "xcode", "version": 1}
    write_json(catalog / "Contents.json", {"info": info})
    menu = catalog / "MenuBarIcon.imageset"
    write_json(
        menu / "Contents.json",
        {
            "images": [{"filename": "MenuBarIcon.svg", "idiom": "universal"}],
            "info": info,
            "properties": {"preserves-vector-representation": True, "template-rendering-intent": "template"},
        },
    )
    copyfile(SOURCES / "menubar-template.svg", menu / "MenuBarIcon.svg")
    print("已生成 AppIcon.icon 和 MenuBarIcon.imageset")


if __name__ == "__main__":
    main()
