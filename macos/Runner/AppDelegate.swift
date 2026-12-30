import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  // Set over the node channel from Dart while the native node runs.
  var nodeRunning = false

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  // Between a quit request and Dart's answer, FlutterAppDelegate accepts a
  // second quit without asking Dart again; that would exit the process under
  // the running node.
  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    let reply = super.applicationShouldTerminate(sender)
    if reply == .terminateNow && nodeRunning {
      return .terminateCancel
    }
    return reply
  }
}
