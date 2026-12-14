import AppKit

@main
struct LoginItem {
    @MainActor
    static func main() async {
        let mainBundle = (0..<4).reduce(Bundle.main.bundleURL) { path, _ in path.deletingLastPathComponent() }
        guard let id = Bundle(url: mainBundle)?.bundleIdentifier,
              id == "com.sandrikpff.zapret-app-pff",
              NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.arguments = ["--tray"]
        _ = try? await NSWorkspace.shared.openApplication(at: mainBundle, configuration: config)
    }
}
