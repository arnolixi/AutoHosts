import AppKit

// The installer retires the old, approved launchd job before replacing its bundle.
if let option = CommandLine.arguments.dropFirst().first, ["--retire-writer", "--retire-legacy-writer"].contains(option) {
    do { try WriterClient.retire(legacy: option == "--retire-legacy-writer") }
    catch { fputs("无法注销旧写入服务：\(error.localizedDescription)\n", stderr); exit(1) }
    exit(0)
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { application.run() }
}
