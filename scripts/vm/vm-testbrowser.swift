// vm-testbrowser: a synthetic browser for the guest, to check that Clearpath treats an unknown app that
// opens web addresses as a browser it can't check. It shows one empty window and loads nothing.
// Usage (guest only):
//   vm-testbrowser install FOLDER   write "Clearpath Test Browser.app" into FOLDER, then `open` it
//   vm-testbrowser --print-plist    print the bundle's Info.plist and exit
// The bundle registers for http and https, so it is made only inside the guest: on any other Mac, Launch
// Services would list it as a browser. `install` refuses to run outside a virtual machine.
import AppKit
import Foundation

let bundleName = "Clearpath Test Browser"
let infoPlist = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.clearpath.test.browser</string>
<key>CFBundleName</key><string>\(bundleName)</string>
<key>CFBundleExecutable</key><string>vm-testbrowser</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>CFBundleURLTypes</key><array><dict>
<key>CFBundleURLName</key><string>Web address</string>
<key>CFBundleURLSchemes</key><array><string>http</string><string>https</string></array>
</dict></array>
</dict></plist>

"""

/// True inside a virtual machine (`kern.hv_vmm_present`), the only place the bundle may be made.
func runningInVM() -> Bool {
    var present: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0) == 0 && present == 1
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(2)
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "--print-plist":
    print(infoPlist, terminator: "")
    exit(0)
case "install":
    guard arguments.count == 2 else { fail("Usage: vm-testbrowser install FOLDER") }
    guard runningInVM() else { fail("vm-testbrowser install runs only inside a virtual machine") }
    guard let me = Bundle.main.executableURL?.resolvingSymlinksInPath() else { fail("Can't find this program's file") }
    let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
    let bundle = folder.appendingPathComponent("\(bundleName).app")
    let contents = bundle.appendingPathComponent("Contents")
    let macOS = contents.appendingPathComponent("MacOS")
    guard !FileManager.default.fileExists(atPath: bundle.path) else { fail("\(bundle.path) already exists") }
    do {
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: me, to: macOS.appendingPathComponent("vm-testbrowser"))
        // Last, so a bundle left half-written never claims web addresses.
        try Data(infoPlist.utf8).write(to: contents.appendingPathComponent("Info.plist"))
    } catch {
        try? FileManager.default.removeItem(at: bundle)
        fail("Couldn't write \(bundle.path): \(error.localizedDescription)")
    }
    print(bundle.path)
    exit(0)
case nil:
    guard Bundle.main.bundleIdentifier == "io.clearpath.test.browser" else {
        fail("Usage: vm-testbrowser install FOLDER | --print-plist")
    }
default:
    fail("Usage: vm-testbrowser install FOLDER | --print-plist")
}

// Running from the bundle: one empty window, so it reads as an open browser.
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 480, height: 320),
                      styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
window.title = bundleName
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
app.run()
