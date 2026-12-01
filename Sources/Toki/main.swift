import AppKit

switch UpdateInstaller.helperInvocation(arguments: CommandLine.arguments) {
case .notHelper:
    break
case .invalid(let message):
    fputs("Toki update failed: \(message)\n", stderr)
    exit(EXIT_FAILURE)
case .install(let request):
    exit(UpdateInstaller.runHelper(request) ? EXIT_SUCCESS : EXIT_FAILURE)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
