// Compare what macOS serves to clients with the actual signed bundle asset.
// Does not launch the app or contact the receiver.
import AppKit

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data(("PhotoBridge 图标检查失败，" + reason + "\n").utf8))
    exit(1)
}

let target = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/PhotoBridge.app")
let identifier = "local.photobridge.mac"
guard let bundle = Bundle(url: target), bundle.bundleIdentifier == identifier,
      let filename = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
      let image = NSImage(contentsOf: target.appendingPathComponent("Contents/Resources/" + filename))
else { fail("缺少应用包或图标资源") }

func pixels(_ icon: NSImage, size: Int) -> [UInt8] {
    guard let buffer = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
              colorSpaceName: .deviceRGB, bytesPerRow: size * 4, bitsPerPixel: 32),
          let context = NSGraphicsContext(bitmapImageRep: buffer), let data = buffer.bitmapData
    else { fail("无法创建对比画布") }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    icon.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero, operation: .copy, fraction: 1)
    return Array(UnsafeBufferPointer(start: data, count: size * size * 4))
}

let references = [32, 128, 256].map { ($0, pixels(image, size: $0)) }
func matches(_ icon: NSImage) -> Bool {
    for (size, expected) in references {
        let obtained = pixels(icon, size: size)
        // Allow slight interpolation differences between macOS releases.
        var error = 0
        for i in expected.indices { error += abs(Int(expected[i]) - Int(obtained[i])) }
        if error > 5 * expected.count { return false }
    }
    return true
}

let workspace = NSWorkspace.shared
var found = false
for _ in 0..<10 {
    if matches(workspace.icon(forFile: target.path)) { found = true; break }
    Thread.sleep(forTimeInterval: 0.3)
}
guard found else { fail("系统仍在使用其他图标，请检查应用注册") }
print("PASS macOS 文件图标与安装包一致（32、128、256 像素）")
for app in NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
    where app.bundleURL?.standardizedFileURL.path == target.standardizedFileURL.path {
    guard let current = app.icon, matches(current) else { fail("运行中的图标未更新，请退出后重新打开 PhotoBridge") }
    print("PASS 运行中的 PhotoBridge 图标与安装包一致")
}
