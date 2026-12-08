// Scripts/test-compat-smoke.sh 用：在通用剪贴板上放一条含多种格式（文字、PNG、自定义类型）的内容，
// 或打印剪贴板的指纹（changeCount 和全部条目、类型、数据的 SHA-256），检查冒烟有没有改动剪贴板。
// 用法：pasteboard-tool write-sample <标记> | pasteboard-tool fingerprint

import AppKit
import CryptoKit

let pasteboard = NSPasteboard.general
let customType = NSPasteboard.PasteboardType("com.yepyeel.wdrop.compat-test")

func png(_ tag: String) -> Data {
    let size = 16
    guard
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return Data() }
    // 不同标记用不同颜色，两条样本的图片数据不同
    let hue = CGFloat(abs(tag.hashValue % 360)) / 360
    context.setFillColor(NSColor(hue: hue, saturation: 0.8, brightness: 0.8, alpha: 1).cgColor)
    context.fill(CGRect(x: 0, y: 0, width: size, height: size))
    guard let image = context.makeImage(),
        let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { return Data() }
    return data
}

func fingerprint() -> String {
    var hasher = SHA256()
    var types: [String] = []
    for item in pasteboard.pasteboardItems ?? [] {
        for type in item.types {
            types.append(type.rawValue)
            hasher.update(data: Data(type.rawValue.utf8))
            hasher.update(data: item.data(forType: type) ?? Data())
        }
    }
    let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    return "\(pasteboard.changeCount) \(digest) \(types.sorted().joined(separator: ","))"
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "write-sample":
    let tag = arguments.dropFirst().first ?? "A"
    let item = NSPasteboardItem()
    item.setString("wdrop compat clipboard \(tag)", forType: .string)
    item.setData(png(tag), forType: .png)
    item.setData(Data(tag.utf8), forType: customType)
    pasteboard.clearContents()
    guard pasteboard.writeObjects([item]) else {
        print("无法写入剪贴板")
        exit(1)
    }
    print(fingerprint())
case "fingerprint":
    print(fingerprint())
default:
    print("用法：pasteboard-tool write-sample <标记> | pasteboard-tool fingerprint")
    exit(2)
}
