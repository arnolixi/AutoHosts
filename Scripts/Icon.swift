import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let icons = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Resources/Icons", isDirectory: true)

func png(_ image: CGImage) -> Data {
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "无法编码图标")
    return data as Data
}

struct Artwork {
    let data: Data
    let source: CGImageSource
    let pixels: Int

    init(_ name: String, pixels: Int) throws {
        self.pixels = pixels
        data = try Data(contentsOf: icons.appendingPathComponent(name))
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              metadata[kCGImagePropertyPixelWidth] as? Int == pixels,
              metadata[kCGImagePropertyPixelHeight] as? Int == pixels else { fatalError("图标尺寸错误：\(name)") }
        self.source = source
    }

    func pngData(at side: Int) -> Data {
        if side == pixels { return data }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: side]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            fatalError("无法生成 \(side) px 图标")
        }
        return png(thumbnail)
    }
}

// The menu bar tints template images. Retain the folded sheet and two mapping columns at 18 pt.
func menuMark() -> Data {
    let side = 54
    let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.translateBy(x: 0, y: CGFloat(side))
    ctx.scaleBy(x: 3, y: -3)
    ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
    ctx.setLineWidth(1.45)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: 4.75, y: 1.5))
    ctx.addLine(to: CGPoint(x: 10.8, y: 1.5))
    ctx.addLine(to: CGPoint(x: 15.1, y: 5.8))
    ctx.addLine(to: CGPoint(x: 15.1, y: 14.8))
    ctx.addQuadCurve(to: CGPoint(x: 13.4, y: 16.5), control: CGPoint(x: 15.1, y: 16.5))
    ctx.addLine(to: CGPoint(x: 4.75, y: 16.5))
    ctx.addQuadCurve(to: CGPoint(x: 3.05, y: 14.8), control: CGPoint(x: 3.05, y: 16.5))
    ctx.addLine(to: CGPoint(x: 3.05, y: 3.2))
    ctx.addQuadCurve(to: CGPoint(x: 4.75, y: 1.5), control: CGPoint(x: 3.05, y: 1.5))
    ctx.closePath()
    ctx.move(to: CGPoint(x: 10.6, y: 2.1))
    ctx.addLine(to: CGPoint(x: 10.6, y: 5.0))
    ctx.addQuadCurve(to: CGPoint(x: 11.6, y: 6.0), control: CGPoint(x: 10.6, y: 6.0))
    ctx.addLine(to: CGPoint(x: 14.55, y: 6.0))
    for y: CGFloat in [9.3, 12.4] {
        ctx.move(to: CGPoint(x: 5.7, y: y))
        ctx.addLine(to: CGPoint(x: 7.1, y: y))
        ctx.move(to: CGPoint(x: 9.5, y: y))
        ctx.addLine(to: CGPoint(x: 12.35, y: y))
    }
    ctx.strokePath()
    return png(ctx.makeImage()!)
}

func chunk(_ type: String, _ data: Data) -> Data {
    var length = UInt32(data.count + 8).bigEndian
    return Data(type.utf8) + withUnsafeBytes(of: &length) { Data($0) } + data
}

let master = try Artwork("AppIcon.png", pixels: 1024)
let compact = try Artwork("AppIcon-64.png", pixels: 64)
let variants = [("icp4", 16), ("ic11", 32), ("icp5", 32), ("ic12", 64), ("ic07", 128),
                ("ic13", 256), ("ic08", 256), ("ic14", 512), ("ic09", 512), ("ic10", 1024)]
var contents = Data()
for (type, side) in variants {
    let source = side <= compact.pixels ? compact : master
    contents.append(chunk(type, source.pngData(at: side)))
}
try chunk("icns", contents).write(to: output, options: .atomic)
let directory = output.deletingLastPathComponent()
try menuMark().write(to: directory.appendingPathComponent("MenuMark.png"), options: .atomic)
