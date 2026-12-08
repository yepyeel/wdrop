# 图标源稿

弧口口袋的柔和点阵定稿：保留弧口和紫色描边，加强弧线与白色开口的内阴影，左下圆点缩小、错列排列并沿边缘渐隐。

| 文件 | 用途 |
|---|---|
| `app-icon.svg` | 1024×1024 完整画布，供 Icon Composer 编译；浅色和深色模式共用，外轮廓由系统裁切 |
| `menubar-template.svg` | 20×20 菜单栏单色模板，由系统着色 |
| `app-icon-1024-masked.png` | 带透明圆角的导出图 |

在仓库根目录运行 `python3 Scripts/generate-icons.py`，同步应用和菜单栏图标资源。生成过程不改造型、颜色或比例。

修改源稿时，SVG 保留完整的 1024×1024 画布。弧线和圆点的透明度使用元素级 `opacity`（避免 Icon Composer 编译流程丢失 `stroke-opacity` / `fill-opacity`）。
