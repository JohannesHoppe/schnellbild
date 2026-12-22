// Makes the Mac App Store screenshots (2880 × 1800, 16:10, PNG) from the window
// shots (the originals, build/screenshots/<lang>/<name>.png): each shot, with its shadow as captured,
// centred on one flat colour: #f5f5f7 (the website's light page), or
// #2c2c2e for shots whose name has "-dark" (a little lighter than the
// website's #1d1d1f, so the window's shadow shows).
//
//   swift Scripts/make_store_screenshots.swift <out dir> <shot.png>[+<shot.png>] …
//
// Two shots joined by "+" are one picture: the first window at the top left, the
// second, smaller, in front of its bottom right corner. The files are numbered
// in the order given (01-<name>.png …), the order App Store Connect shows them in.
//
// Scripts/appstore_connect.swift runs it at upload into a temporary folder: the
// PNGs never go into the repository.
import AppKit
import CoreGraphics

let args = CommandLine.arguments.dropFirst()
guard let outDir = args.first, args.count > 1 else {
    FileHandle.standardError.write("usage: make_store_screenshots.swift <out dir> <shot.png> …\n".data(using: .utf8)!)
    exit(2)
}
let width = 2880, height = 1800
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
func read(_ path: String) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let shot = CGImageSourceCreateImageAtIndex(source, 0, nil) else { print("!! can't read \(path)"); exit(1) }
    return shot
}
for (index, argument) in args.dropFirst().enumerated() {
    let paths = argument.split(separator: "+").map(String.init)
    let shots = paths.map(read)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
    let names = paths.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
    let name = String(format: "%02d-", index + 1) + names.joined(separator: "+")
    let dark = name.contains("-dark")
    context.setFillColor(dark ? CGColor(srgbRed: 0x2c / 255, green: 0x2c / 255, blue: 0x2e / 255, alpha: 1)
                              : CGColor(srgbRed: 0xf5 / 255, green: 0xf5 / 255, blue: 0xf7 / 255, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.interpolationQuality = .high
    /// The window as large as fits into a part of the picture, never enlarged (it has two pixels a point already)
    func size(_ shot: CGImage, _ part: Double) -> CGSize {
        let scale = min(Double(width) * part / Double(shot.width), Double(height) * part / Double(shot.height), 1)
        return CGSize(width: Double(shot.width) * scale, height: Double(shot.height) * scale)
    }
    if shots.count == 2 {
        let back = size(shots[0], 0.86), front = size(shots[1], 0.62)
        let edge = 60.0   // the windows' own shadows add to it
        context.draw(shots[0], in: CGRect(origin: CGPoint(x: edge, y: Double(height) - edge / 2 - back.height), size: back))
        context.draw(shots[1], in: CGRect(origin: CGPoint(x: Double(width) - edge - front.width, y: edge / 2), size: front))
    } else {
        let whole = size(shots[0], 0.88)
        context.draw(shots[0], in: CGRect(origin: CGPoint(x: (Double(width) - whole.width) / 2, y: (Double(height) - whole.height) / 2), size: whole))
    }
    let out = URL(fileURLWithPath: outDir).appendingPathComponent(name + ".png")
    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(out as CFURL, "public.png" as CFString, 1, nil) else { exit(1) }
    // Opaque: App Store Connect takes no transparency
    let opaque = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    opaque.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    CGImageDestinationAddImage(destination, opaque.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { print("!! can't write \(out.path)"); exit(1) }
    print("==> \(out.path) (\(width)×\(height))")
}
