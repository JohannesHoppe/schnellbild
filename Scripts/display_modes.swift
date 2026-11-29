// Lists the main display's modes and, with "set", switches to the largest
// HiDPI one (two pixels a point).
import AppKit

let display = CGMainDisplayID()
let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
let modes = (CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode]) ?? []
for m in modes {
    print("\(m.width)x\(m.height) pixels \(m.pixelWidth)x\(m.pixelHeight) \(m.refreshRate) Hz usable \(m.isUsableForDesktopGUI())")
}
if let now = CGDisplayCopyDisplayMode(display) {
    print("now \(now.width)x\(now.height) pixels \(now.pixelWidth)x\(now.pixelHeight)")
}
if CommandLine.arguments.dropFirst().first == "set" {
    let hidpi = modes.filter { $0.pixelWidth == 2 * $0.width && $0.isUsableForDesktopGUI() }
    guard let best = hidpi.max(by: { $0.width * $0.height < $1.width * $1.height }) else {
        print("no HiDPI mode"); exit(1)
    }
    var config: CGDisplayConfigRef?
    CGBeginDisplayConfiguration(&config)
    CGConfigureDisplayWithDisplayMode(config, display, best, nil)
    let err = CGCompleteDisplayConfiguration(config, .permanently)
    print("set \(best.width)x\(best.height) at 2x: \(err.rawValue)")
}
print("backing scale \(NSScreen.main?.backingScaleFactor ?? 0)")
