import AppKit

// SwiftPM executables have no storyboard or @main app scene, so the entry point sets up
// NSApplication by hand. Top-level code runs on the main thread before anything else starts,
// so adopting the main actor here is safe. `run()` does not return until the app quits, which
// is also what keeps `delegate` alive — NSApplication only holds a weak reference to it.
MainActor.assumeIsolated {
    let delegate = AppDelegate()
    let application = NSApplication.shared
    application.delegate = delegate
    application.setActivationPolicy(.accessory)
    application.run()
}
