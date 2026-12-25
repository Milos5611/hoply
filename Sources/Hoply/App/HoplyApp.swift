import AgentKit
import AgentSystem
import AppKit
import SwiftUI

#if AppStore && Sparkle
#error("The App Store edition can't contain Sparkle: build it with --disable-default-traits --traits AppStore")
#elseif !AppStore && !Sparkle
#error("Build with the Sparkle trait (the default) or with --disable-default-traits --traits AppStore")
#endif

@main
struct HoplyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if ConnectCommand.isRequested(arguments) {
            exit(ConnectCommand.run(arguments: arguments, settings: AppSettings.load()))
        }
    }

    var body: some Scene {
        Settings { EmptyView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: StatusItemController?
    private var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if Bundle.main.bundleURL.pathExtension != "app" {
            NSApp.applicationIconImage = HoplyMark.appIconImage()
        }

        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--snapshot") {
            let directory = arguments.indices.contains(flag + 1) && !arguments[flag + 1].hasPrefix("--")
                ? arguments[flag + 1] : "build/snapshots"
            var only: String?
            if let option = arguments.firstIndex(of: "--only") {
                guard arguments.indices.contains(option + 1) else {
                    FileHandle.standardError.write(Data("--only needs the text to look for in file names\n".utf8))
                    exit(2)
                }
                only = arguments[option + 1]
            }
            var repeats = 1
            if let option = arguments.firstIndex(of: "--repeat") {
                guard only != nil, arguments.indices.contains(option + 1), let count = Int(arguments[option + 1]),
                      count >= 2 else {
                    FileHandle.standardError.write(Data("--repeat needs --only and a whole number of 2 or more\n".utf8))
                    exit(2)
                }
                repeats = count
            }
            exit(Snapshot.render(to: URL(fileURLWithPath: directory), only: only, repeats: repeats) ? 0 : 1)
        }

        let model = AppModel()
        self.model = model
        let controller = StatusItemController(model: model)
        statusItem = controller
        if let surface = ProcessInfo.processInfo.environment["HOPLY_OPEN"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                switch surface {
                case "panel": controller.showPanel()
                case "dashboard": controller.openDashboard()
                case "palette": controller.togglePalette()
                default: break
                }
            }
        }
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        model?.iCloudLink.receivedPush(userInfo)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.history.isReady else { return .terminateNow }
        Task {
            await model.history.closeStateSpans(within: .seconds(1))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
