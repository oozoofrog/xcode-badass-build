import AppKit

let report = ForecastReport()
if CommandLine.arguments.contains("--probe") {
    print(report.summary)
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 180),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
    window.title = "WeatherDesk"
    let label = NSTextField(wrappingLabelWithString: report.summary)
    label.frame = NSRect(x: 24, y: 32, width: 572, height: 104)
    window.contentView?.addSubview(label)
    window.center()
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    app.run()
}
