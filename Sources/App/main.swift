import AppKit

let launchArguments = Array(CommandLine.arguments.dropFirst())
if launchArguments.first == "--finish-update" {
    guard launchArguments.count == 3, let id = UUID(uuidString: launchArguments[1]),
          let parent = pid_t(launchArguments[2]), parent > 1 else { exit(EX_USAGE) }
    Task { @MainActor in
        do { try await UpdatePackage.finish(id: id, parent: parent); exit(0) }
        catch { fputs("更新失败：\(error.localizedDescription)\n", stderr); exit(1) }
    }
    dispatchMain()
}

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
