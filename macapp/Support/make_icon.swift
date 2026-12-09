import AppKit
import Foundation

let size = 1024
let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                              colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
let plate = NSBezierPath(roundedRect: NSRect(x: 80, y: 80, width: 864, height: 864),
                        xRadius: 200, yRadius: 200)
NSGradient(starting: NSColor(srgbRed: 0.09, green: 0.31, blue: 0.35, alpha: 1),
           ending: NSColor(srgbRed: 0.04, green: 0.13, blue: 0.19, alpha: 1))!.draw(in: plate, angle: 52)
let eye = NSBezierPath()
eye.move(to: CGPoint(x: 230, y: 512))
eye.curve(to: CGPoint(x: 794, y: 512), controlPoint1: CGPoint(x: 365, y: 713), controlPoint2: CGPoint(x: 659, y: 713))
eye.curve(to: CGPoint(x: 230, y: 512), controlPoint1: CGPoint(x: 659, y: 311), controlPoint2: CGPoint(x: 365, y: 311))
eye.close()
NSColor(srgbRed: 0.87, green: 0.97, blue: 0.93, alpha: 1).setStroke()
eye.lineWidth = 43
eye.lineJoinStyle = .round
eye.stroke()
NSColor(srgbRed: 0.37, green: 0.88, blue: 0.73, alpha: 1).setFill()
NSBezierPath(ovalIn: NSRect(x: 444, y: 444, width: 136, height: 136)).fill()
NSGraphicsContext.restoreGraphicsState()
try canvas.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
