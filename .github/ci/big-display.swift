#!/usr/bin/swift
// CI only: give the runner's virtual display its largest mode, so a Mac window has the room the UI tests were written for.
import CoreGraphics
let display = CGMainDisplayID()
func size(_ m: CGDisplayMode) -> String { "\(m.width)x\(m.height)" }
let modes = (CGDisplayCopyAllDisplayModes(display, nil) as? [CGDisplayMode]) ?? []
print("display was", CGDisplayCopyDisplayMode(display).map(size) ?? "?", "offers", modes.map(size).joined(separator: " "))
if let best = modes.filter({ $0.width <= 2560 }).max(by: { $0.width * $0.height < $1.width * $1.height }) {
    // CGDisplaySetDisplayMode lasts only as long as this script does; a completed configuration stays for the tests.
    var config: CGDisplayConfigRef?
    CGBeginDisplayConfiguration(&config)
    CGConfigureDisplayWithDisplayMode(config, display, best, nil)
    print("set", size(best), "result", CGCompleteDisplayConfiguration(config, .permanently).rawValue)
}
