// Run from the remote-desktop project root with swift scripts/make-app-icon.swift.
import CoreGraphics
import ImageIO
import Foundation

let size = 1024
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                        bytesPerRow: size * 4, space: rgb,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGColor {
    CGColor(colorSpace: rgb, components: [red / 255, green / 255, blue / 255, 1])!
}

let colors = [color(8, 12, 23), color(21, 28, 45)] as CFArray
let gradient = CGGradient(colorsSpace: rgb, colors: colors, locations: [0, 1])!
context.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 0), end: CGPoint(x: 512, y: 1024), options: [])
context.setFillColor(color(93, 175, 250))
context.fill(CGRect(x: 133, y: 708, width: 750, height: 70))
context.fill(CGRect(x: 133, y: 270, width: 70, height: 508))
context.fill(CGRect(x: 133, y: 270, width: 445, height: 70))
context.fill(CGRect(x: 813, y: 382, width: 70, height: 396))
context.setFillColor(color(252, 249, 246))
context.beginPath()
context.move(to: CGPoint(x: 592, y: 480))
context.addLine(to: CGPoint(x: 644, y: 130))
context.addLine(to: CGPoint(x: 722, y: 213))
context.addLine(to: CGPoint(x: 802, y: 92))
context.addLine(to: CGPoint(x: 865, y: 130))
context.addLine(to: CGPoint(x: 787, y: 252))
context.addLine(to: CGPoint(x: 900, y: 282))
context.closePath()
context.fillPath()
let target = URL(fileURLWithPath: "Client/Assets.xcassets/AppIcon.appiconset/icon-1024.png")
let png = CGImageDestinationCreateWithURL(target as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(png, context.makeImage()!, nil)
precondition(CGImageDestinationFinalize(png))
