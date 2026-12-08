# DMG 安装背景

用户确认的暗色几何方案（D-64）：深石墨底色、圆弧、点阵和细线，少量蓝紫色强调。背景不含文字，仅保留向右的安装指引箭头；两个文件名区域增加浅银灰色底板，让 Finder 的黑色文件名清楚可读。

## 素材

| 文件 | 用途 |
|---|---|
| `background.tiff` | 打包优先使用；包含 720 × 440 和 1440 × 880 两个分辨率，逻辑尺寸均为 720 × 440 pt |
| `background.png` | 普通屏 PNG，720 × 440 px，72 dpi |
| `background@2x.png` | Retina PNG，1440 × 880 px，144 dpi |
| `background-source.png` | 已确认的最终背景源图，包含文件名底板；普通屏、Retina 和 TIFF 素材由此导出 |

应用和 Applications 图标没有画进背景，打包时由 Finder 显示真正的应用和指向 `/Applications` 的替身。目录只保留最终源图、导出素材和本说明；旧方案、预览图和生成过程文件已清理。

当前系统的 Finder 使用图片背景时显示黑色文件名，因此采用浅银灰底板提高对比度。顶部标题栏保留系统样式。验收以真实挂载窗口为准。

## Finder 布局

内容区为 **720 × 440 pt**，不含标题栏，使用图标视图。图标大小为 **96 pt**，文件名字号为 **13 pt**。

| 项目 | 距内容区左侧 | 距内容区顶部 |
|---|---|---|
| wdrop 图标中心 | 198 pt | 216 pt |
| Applications 替身图标中心 | 523 pt | 216 pt |

两块底板约为 128 × 30 pt，中心分别为 `(198, 282)` 和 `(523, 282)`；图标位置与 Finder 的文件名区域一起对齐。

关闭工具栏、侧边栏和状态栏，不自动排列图标。标题栏和文件名由 Finder 绘制，背景固定为深色。背景内没有安装说明，不需要按语言分别生成。

打包由 `Scripts/make-dmg.sh` 完成，签名和公证见 `Scripts/release.sh`。

脚本将背景复制到映像中的 `.background/background.tiff`，挂载后通过 `Scripts/dmg-layout.py` 直接生成 `.DS_Store`，包括背景 Alias、图标位置和窗口配置。不依赖 Finder 自动化授权或延时保存。生成压缩映像后，会重新以只读方式挂载，检查布局，并逐字节核对配置和背景图片；检查通过才替换输出文件。

本地检查布局：

```bash
Scripts/make-dmg.sh .build/xcode/Build/Products/Debug/wdrop.app .build/wdrop-test.dmg
```

打开新生成的 DMG，确认背景和图标实际显示。仅确认图片在包内或脚本执行成功，不能代替这一步。
