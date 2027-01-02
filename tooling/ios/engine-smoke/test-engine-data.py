#!/usr/bin/env python3
"""Exercise the production state reader, log history and file scan with Swift Foundation."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[3]
engine = (root / 'app/ios/Runner/EngineChannel.swift').read_text()
plugin = (root / 'app/ios/Runner/DshPlugin.swift').read_text()
reader = engine[engine.index('  private var lastState:'):engine.index('/// Read-only roots')]
tune = engine[engine.index('  private func tunePolling('):engine.index('  private func finishGuestStartupTemporary(')]
logs = engine[engine.index('  private var logSequence'):engine.index('  private var backgroundTask =')]
logs += engine.split('  // MARK: Logs', 1)[1].split('  // MARK: Others', 1)[0]
files = plugin[plugin.index('private enum RelocatedGuestPaths'):plugin.index('/// Opening, saving and previewing')]
files = files.replace('private func canonical(_ path: String) -> String? {',
                      'private func canonical(_ path: String) -> String? { calls[path, default: 0] += 1;')

program = r'''
import Foundation

final class PollTimer {
  var intervals: [Double] = []
  func schedule(deadline: DispatchTime, repeating: Double) { intervals.append(repeating) }
}

final class Polls {
  let timer: PollTimer? = PollTimer()
  var quietPolls = 0
''' + tune + r'''
  func check() {
    for _ in 1...19 { tunePolling(quiet: true) }
    precondition(timer?.intervals == [])
    tunePolling(quiet: false) // A burst interrupts the initial quiet period.
    for _ in 1...60 { tunePolling(quiet: true) }
    precondition(timer?.intervals == [1.0]) // Do not keep moving the deadline.
    tunePolling(quiet: false)
    tunePolling(quiet: false)
    precondition(timer?.intervals == [1.0, 0.1])
    for _ in 1...20 { tunePolling(quiet: true) }
    precondition(timer?.intervals == [1.0, 0.1, 1.0])
  }
}
Polls().check()

enum JSONSerialization {
  static var reads = 0
  static func jsonObject(with data: Data) throws -> Any {
    reads += 1
    return try Foundation.JSONSerialization.jsonObject(with: data)
  }
}

final class Native {
  typealias Text = () -> UnsafeMutablePointer<CChar>?
  var state: Text = { strdup(#"{"phase":"running","token":"a"}"#) }
  var drain: Text = { strdup("[]") }
  var releases = 0
  func free(_ text: UnsafeMutablePointer<CChar>) { releases += 1; Foundation.free(text) }
''' + reader + r'''
final class History {
  var sent: [String: Any] = [:]
  func emit(_ message: [String: Any]) { sent = message }
''' + logs + r'''
  func check() {
    rememberSecret("private-value")
    for i in 1...4002 { appendLog("\(i)", stream: "stdout", emit: false) }
    precondition(sent.isEmpty && recent(-1).isEmpty && recent(0).isEmpty)
    let tail = recent(3000)
    precondition(tail.count == 2000 && tail.first?["seq"] as? Int == 2003)
    precondition(recent(3).map { $0["line"] as! String } == ["4000", "4001", "4002"])
    let raw = "⚙️ ?token=q&key=w Authorization: Bearer ZZZ, refresh_token=secret private-value"
    let entry = appendLog(raw, stream: "stderr")
    let expected = "⚙️ ?token=[REDACTED]&key=[REDACTED] Authorization: Bearer [REDACTED], refresh_token=[REDACTED] [REDACTED]"
    precondition(entry["line"] as? String == expected && entry["seq"] as? Int == 4003)
    let published = sent["entries"] as! [[String: Any]]
    precondition(published.last?["line"] as? String == expected)
    let large = String(repeating: "📕", count: 8192)
    appendLog(large + "extra", stream: "system")
    precondition(recent(1).last?["line"] as? String == large + " [日志行已截断]")
  }
}

var calls = [String: Int]()
''' + files + r'''
let native = Native()
for _ in 1...8 {
  precondition(native.currentState()["token"] as? String == "a")
  precondition(native.events().isEmpty)
}
precondition(native.releases == 16)
let idleParses = JSONSerialization.reads
native.state = { strdup(#"{"phase":"running","token":"b"}"#) }
native.drain = { strdup(#"[{"kind":"exit"}]"#) }
precondition(native.currentState()["token"] as? String == "b")
precondition(native.events().first?["kind"] as? String == "exit")
native.state = { strdup("invalid") }
precondition(native.currentState().isEmpty && native.releases == 19)
History().check()

let parent = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let root = parent.appendingPathComponent("guest")
let output = root.appendingPathComponent("root/workspace/DSH-Go")
let manager = FileManager.default
try manager.createDirectory(at: output.appendingPathComponent("sub"), withIntermediateDirectories: true)
for name in ["f", "z", ".hidden", "sub/a"] {
  try Data(name.utf8).write(to: output.appendingPathComponent(name))
}
try manager.createSymbolicLink(at: output.appendingPathComponent("escape"), withDestinationURL: parent)
try manager.createSymbolicLink(at: output.appendingPathComponent("alias"), withDestinationURL: output.appendingPathComponent("f"))
private let files = LocalEngineFiles(guestRoot: root)
let rows = files.outputs(depth: 2)
let paths = rows.map { $0["path"] as! String }
let expected = ["f", "sub/a", "z"].map { output.path + "/" + $0 }
precondition(paths == expected, "Expected \(expected), got \(paths)")
precondition(rows[1]["bytes"] as? Int64 == 5)
let roots = calls[root.path]
precondition(files.outputs(depth: 1).count == 2)
precondition(files.resolve(output.path + "/escape/main.swift") == nil)
print("Idle JSON parses:", idleParses, "root resolutions:", roots ?? 0)
precondition(idleParses == 1 && roots == 1, "idle JSON: \(idleParses), roots: \(roots ?? 0)")
'''

with tempfile.TemporaryDirectory() as folder:
    # Match the engine's realpath. Foundation can shorten /private/var to /var on macOS.
    base = Path(folder).resolve()
    (base / 'main.swift').write_text(program)
    subprocess.run(['swiftc', '-swift-version', '5', 'main.swift', '-o', 'check'], cwd=base, check=True)
    subprocess.run([str(base / 'check'), str(base)], cwd=base, check=True)
