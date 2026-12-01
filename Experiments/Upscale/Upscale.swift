// Compares local 4x upscalers for photos: Core Image's Lanczos, Apple's
// VTSuperResolutionScaler (VideoToolbox, macOS 26+) and Real-ESRGAN
// RealESRGAN_x4plus converted to Core ML (convert_realesrgan.py).
// A standalone experiment, not part of the app. See README.md.
//
//   upscale prepare <photo> <low.png> <width>       Lanczos down to <width> px
//   upscale run <method> <out dir> <low.png>...       lanczos | apple | esrgan
//       esrgan reads ESRGAN_MODEL (.mlpackage) and ESRGAN_UNITS (all | gpu | cpu)
//   upscale sheet <name> <reference> <lanczos> <apple> <esrgan> <sheet.jpg> [timings]
//
// Every step runs on this Mac; nothing is sent anywhere (Apple's scaler may
// download its model once through the system, before it is used).

import AppKit
import CoreImage
import CoreML
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
let ciContext = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                    .outputColorSpace: sRGB])

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

func ms(_ seconds: Double) -> String { String(format: "%.0f ms", seconds * 1000) }

func loadImage(_ path: String) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    else { fail("can't read \(path)") }
    return image
}

func write(_ image: CGImage, to path: String, type: UTType, quality: Double = 0.9) {
    guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, type.identifier as CFString, 1, nil)
    else { fail("can't write \(path)") }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fail("can't write \(path)") }
}

/// Lanczos scale through Core Image, rendered as sRGB.
func lanczos(_ image: CGImage, scale: Double) -> CGImage {
    let input = CIImage(cgImage: image)
    let scaled = input.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
    let rect = CGRect(x: 0, y: 0, width: (Double(image.width) * scale).rounded(), height: (Double(image.height) * scale).rounded())
    guard let out = ciContext.createCGImage(scaled.cropped(to: rect), from: rect, format: .RGBA8, colorSpace: sRGB)
    else { fail("Lanczos failed") }
    return out
}

// MARK: Apple VTSuperResolutionScaler

final class AppleScaler {
    let processor = VTFrameProcessor()
    let configuration: VTSuperResolutionScalerConfiguration
    let width: Int, height: Int

    /// The header limits images to 1920 x 1920 on macOS; only scale factor 4 is offered on this Mac.
    init(width: Int, height: Int) throws {
        guard VTSuperResolutionScalerConfiguration.isSupported else { fail("VTSuperResolutionScaler is not supported here") }
        guard let configuration = VTSuperResolutionScalerConfiguration(
            frameWidth: width, frameHeight: height, scaleFactor: 4, inputType: .image,
            usePrecomputedFlow: false, qualityPrioritization: .normal, revision: .revision1)
        else { fail("no configuration for \(width)x\(height) at 4x") }
        self.configuration = configuration
        self.width = width
        self.height = height
        try processor.startSession(configuration: configuration)
    }

    /// Downloads the system's model when it isn't there yet; returns the seconds it took (0 when present).
    static func ensureModel(width: Int, height: Int) async throws -> Double {
        guard let configuration = VTSuperResolutionScalerConfiguration(
            frameWidth: width, frameHeight: height, scaleFactor: 4, inputType: .image,
            usePrecomputedFlow: false, qualityPrioritization: .normal, revision: .revision1)
        else { fail("no configuration for \(width)x\(height) at 4x") }
        print("apple model status: \(configuration.configurationModelStatus.rawValue) (0 download required, 1 downloading, 2 ready)")
        if configuration.configurationModelStatus == .ready { return 0 }
        let start = now()
        if configuration.configurationModelStatus == .downloadRequired {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                configuration.downloadConfigurationModel { error in
                    if let error { done.resume(throwing: error) } else { done.resume() }
                }
            }
        }
        while configuration.configurationModelStatus != .ready {
            print(String(format: "apple model download %.0f %%", configuration.configurationModelPercentageAvailable * 100))
            try await Task.sleep(for: .seconds(1))
        }
        return now() - start
    }

    func buffer(attributes: [String: any Sendable]) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, attributes["Width"] as! Int, attributes["Height"] as! Int,
                                         kCVPixelFormatType_64RGBAHalf, attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { fail("CVPixelBufferCreate \(status)") }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, sRGB, .shouldPropagate)
        return buffer
    }

    func upscale(_ image: CGImage) async throws -> CGImage {
        let source = buffer(attributes: configuration.sourcePixelBufferAttributes)
        let destination = buffer(attributes: [
            "Width": width * 4, "Height": height * 4,
            "PixelFormatType": [kCVPixelFormatType_64RGBAHalf], "IOSurfaceProperties": [String: Int](),
        ])
        ciContext.render(CIImage(cgImage: image), to: source, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: sRGB)
        guard let sourceFrame = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: .zero),
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: .zero),
              let parameters = VTSuperResolutionScalerParameters(
                  sourceFrame: sourceFrame, previousFrame: nil, previousOutputFrame: nil, opticalFlow: nil,
                  submissionMode: .random, destinationFrame: destinationFrame)
        else { fail("can't make frames or parameters") }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            processor.process(parameters: parameters) { _, error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            }
        }
        let output = CIImage(cvPixelBuffer: destination, options: [.colorSpace: sRGB])
        guard let result = ciContext.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: sRGB)
        else { fail("can't read the scaler's output") }
        return result
    }
}

// MARK: Real-ESRGAN through Core ML, tile by tile

final class ESRGAN {
    let model: MLModel
    let tile: Int
    let pad = 16

    init(compiled: URL, units: MLComputeUnits) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        model = try MLModel(contentsOf: compiled, configuration: configuration)
        guard let constraint = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint
        else { fail("model has no image input") }
        tile = constraint.pixelsWide
    }

    /// Tile origins along one side, the last one flush with the edge, overlapping by 2 * pad.
    func origins(_ length: Int) -> [Int] {
        if length <= tile { return [0] }
        var result: [Int] = []
        var x = 0
        while x + tile < length { result.append(x); x += tile - 2 * pad }
        result.append(length - tile)
        return result
    }

    /// Each tile's own part of the side: from the middle of the overlap with the one before to the middle of the next.
    func owned(_ origins: [Int], length: Int) -> [(Int, Int)] {
        origins.indices.map { i in
            let start = i == 0 ? 0 : (origins[i] + origins[i - 1] + tile) / 2
            let end = i == origins.count - 1 ? length : (origins[i + 1] + origins[i] + tile) / 2
            return (start, end)
        }
    }

    func bgra(_ width: Int, _ height: Int) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        return buffer!
    }

    func upscale(_ image: CGImage) throws -> (CGImage, tiles: Int) {
        let (w, h) = (image.width, image.height)
        guard w >= tile, h >= tile else { fail("picture smaller than a tile (\(tile) px)") }
        let input = bgra(w, h)
        ciContext.render(CIImage(cgImage: image), to: input, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: sRGB)
        let output = bgra(w * 4, h * 4)
        let tileBuffer = bgra(tile, tile)
        let xs = origins(w), ys = origins(h)
        let ownX = owned(xs, length: w), ownY = owned(ys, length: h)
        CVPixelBufferLockBaseAddress(input, .readOnly)
        CVPixelBufferLockBaseAddress(output, [])
        defer {
            CVPixelBufferUnlockBaseAddress(input, .readOnly)
            CVPixelBufferUnlockBaseAddress(output, [])
        }
        let inBase = CVPixelBufferGetBaseAddress(input)!, inRow = CVPixelBufferGetBytesPerRow(input)
        let outBase = CVPixelBufferGetBaseAddress(output)!, outRow = CVPixelBufferGetBytesPerRow(output)
        for (j, y) in ys.enumerated() {
            for (i, x) in xs.enumerated() {
                CVPixelBufferLockBaseAddress(tileBuffer, [])
                let tBase = CVPixelBufferGetBaseAddress(tileBuffer)!, tRow = CVPixelBufferGetBytesPerRow(tileBuffer)
                for r in 0..<tile {
                    memcpy(tBase + r * tRow, inBase + (y + r) * inRow + x * 4, tile * 4)
                }
                CVPixelBufferUnlockBaseAddress(tileBuffer, [])
                let features = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: tileBuffer)])
                let result = try model.prediction(from: features)
                guard let up = result.featureValue(for: "upscaled")?.imageBufferValue else { fail("no output image") }
                CVPixelBufferLockBaseAddress(up, .readOnly)
                let uBase = CVPixelBufferGetBaseAddress(up)!, uRow = CVPixelBufferGetBytesPerRow(up)
                let (x0, x1) = ownX[i], (y0, y1) = ownY[j]
                for r in (y0 * 4)..<(y1 * 4) {
                    memcpy(outBase + r * outRow + x0 * 16, uBase + (r - y * 4) * uRow + (x0 - x) * 16, (x1 - x0) * 16)
                }
                CVPixelBufferUnlockBaseAddress(up, .readOnly)
            }
        }
        let ci = CIImage(cvPixelBuffer: output, options: [.colorSpace: sRGB])
        guard let cg = ciContext.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: sRGB) else { fail("can't read output") }
        return (cg, xs.count * ys.count)
    }
}

// MARK: Comparison sheet

/// Pixels as 8-bit RGBA in sRGB.
func rgba(_ image: CGImage) -> [UInt8] {
    var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let context = CGContext(data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: image.width * 4, space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return pixels
}

/// PSNR in dB over RGB against the reference (same width; the rows both have).
func psnr(_ a: [UInt8], _ b: [UInt8]) -> Double {
    var sum = 0.0, n = 0
    for k in stride(from: 0, to: min(a.count, b.count), by: 4) {
        for c in 0..<3 { let d = Double(a[k + c]) - Double(b[k + c]); sum += d * d }
        n += 3
    }
    return 10 * log10(255 * 255 / (sum / Double(n)))
}

/// The square of `size` px with the most fine detail in the reference (sum of absolute horizontal and vertical differences).
func detailSquare(_ image: CGImage, size: Int) -> CGRect {
    let p = rgba(image), w = image.width, h = image.height
    var best = (0.0, 0, 0)
    for y in stride(from: size / 2, through: h - size - size / 2, by: size / 4) {
        for x in stride(from: size / 2, through: w - size - size / 2, by: size / 4) {
            var energy = 0.0
            for yy in stride(from: y, to: y + size - 1, by: 2) {
                for xx in stride(from: x, to: x + size - 1, by: 2) {
                    let k = (yy * w + xx) * 4
                    energy += abs(Double(p[k + 1]) - Double(p[k + 5])) + abs(Double(p[k + 1]) - Double(p[k + 1 + w * 4]))
                }
            }
            if energy > best.0 { best = (energy, x, y) }
        }
    }
    return CGRect(x: best.1, y: best.2, width: size, height: size)
}

func sheet(name: String, reference: String, panels: [(String, String)], out: String, notes: String) {
    let ref = loadImage(reference)
    let images = panels.map { ($0.0, loadImage($0.1)) }
    let refPixels = rgba(ref)
    let crop = 480
    let square = detailSquare(ref, size: crop)

    let margin = 24.0, label = 34.0, gap = 16.0
    let overviewWidth = 1000.0
    let overviewHeight = (overviewWidth * Double(ref.height) / Double(ref.width)).rounded()
    let columns = Double(images.count)
    let width = margin * 2 + columns * overviewWidth + (columns - 1) * gap
    let cropColumns = Double(images.count + 1)
    let cropSide = ((width - margin * 2 - (cropColumns - 1) * gap) / cropColumns).rounded(.down)
    let height = margin + 60 + label + overviewHeight + gap + label + cropSide + 40 + margin

    let context = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                            space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(gray: 0.12, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    func text(_ s: String, x: Double, top: Double, size: Double = 22, bold: Bool = false) {
        let font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor(white: 0.92, alpha: 1)])
        a.draw(at: NSPoint(x: x, y: height - top - a.size().height))
    }

    text("\(name): \(ref.width / 4) px wide, upscaled 4x to \(ref.width) px", x: margin, top: margin, size: 30, bold: true)
    var y = margin + 60
    for (i, (title, image)) in images.enumerated() {
        let x = margin + Double(i) * (overviewWidth + gap)
        let score = image.width == ref.width ? String(format: "  PSNR %.2f dB", psnr(rgba(image), refPixels)) : ""
        text(title + score, x: x, top: y)
        let frame = CGRect(x: x, y: height - y - label - overviewHeight, width: overviewWidth, height: overviewHeight)
        context.interpolationQuality = .high
        context.draw(image, in: frame)
        let s = overviewWidth / Double(ref.width)
        context.setStrokeColor(CGColor(red: 1, green: 0.8, blue: 0, alpha: 1))
        context.setLineWidth(3)
        context.stroke(CGRect(x: frame.minX + square.minX * s, y: frame.maxY - square.maxY * s, width: square.width * s, height: square.height * s))
    }
    y += label + overviewHeight + gap
    let crops = [("Source photo (2048 px)", ref)] + images
    for (i, (title, image)) in crops.enumerated() {
        let x = margin + Double(i) * (cropSide + gap)
        text(title.components(separatedBy: " (").first! + " (100 %)", x: x, top: y)
        guard let part = image.cropping(to: square) else { continue }
        context.interpolationQuality = .none
        context.draw(part, in: CGRect(x: x, y: height - y - label - cropSide, width: cropSide, height: cropSide))
    }
    text(notes, x: margin, top: y + label + cropSide + 10, size: 18)
    NSGraphicsContext.current = nil
    write(context.makeImage()!, to: out, type: .jpeg, quality: 0.92)
}

// MARK: Main

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
guard args.count >= 2 else { fail("usage: see the head of Upscale.swift") }

switch args[1] {
case "prepare":
    let image = loadImage(args[2])
    let low = lanczos(image, scale: Double(args[4])! / Double(image.width))
    write(low, to: args[3], type: .png)
    print("\(args[3]) \(low.width)x\(low.height)")

case "run":
    let method = args[2], outDir = args[3], inputs = Array(args[4...])
    let first = loadImage(inputs[0])
    var setup = 0.0
    var esrgan: ESRGAN?
    if method == "esrgan" {
        guard let path = ProcessInfo.processInfo.environment["ESRGAN_MODEL"] else { fail("ESRGAN_MODEL not set") }
        let units: MLComputeUnits = switch ProcessInfo.processInfo.environment["ESRGAN_UNITS"] ?? "all" {
        case "gpu": .cpuAndGPU
        case "cpu": .cpuOnly
        case "ane": .cpuAndNeuralEngine
        default: .all
        }
        var start = now()
        let compiled = try MLModel.compileModel(at: URL(fileURLWithPath: path))
        print("esrgan compile: \(ms(now() - start))")
        start = now()
        esrgan = try ESRGAN(compiled: compiled, units: units)
        setup = now() - start
        print("esrgan load: \(ms(setup)) (units \(units.rawValue), tile \(esrgan!.tile))")
    }
    if method == "apple" {
        let download = try await AppleScaler.ensureModel(width: first.width, height: first.height)
        print("apple model download: \(ms(download))")
    }
    var appleScalers: [String: AppleScaler] = [:]
    for (n, input) in inputs.enumerated() {
        let image = loadImage(input)
        let name = URL(fileURLWithPath: input).deletingPathExtension().lastPathComponent
        let start = now()
        var result: CGImage
        var extra = ""
        switch method {
        case "lanczos":
            result = lanczos(image, scale: 4)
        case "apple":
            let key = "\(image.width)x\(image.height)"
            let sessionStart = now()
            if appleScalers[key] == nil { appleScalers[key] = try AppleScaler(width: image.width, height: image.height) }
            extra = " (session start \(ms(now() - sessionStart)))"
            result = try await appleScalers[key]!.upscale(image)
        case "esrgan":
            let (out, tiles) = try esrgan!.upscale(image)
            result = out
            extra = " (\(tiles) tiles)"
        default:
            fail("unknown method \(method)")
        }
        let seconds = now() - start
        print("\(method) \(name) \(image.width)x\(image.height) -> \(result.width)x\(result.height): \(ms(seconds))\(extra)\(n == 0 ? " [first]" : "")")
        write(result, to: "\(outDir)/\(name).\(method).png", type: .png)
    }

case "sheet":
    sheet(name: args[2], reference: args[3],
          panels: [("Lanczos (Core Image)", args[4]), ("Apple VTSuperResolutionScaler", args[5]), ("Real-ESRGAN x4plus (Core ML)", args[6])],
          out: args[7], notes: args.count > 8 ? args[8] : "")

default:
    fail("unknown command \(args[1])")
}
