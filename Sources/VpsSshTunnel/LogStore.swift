import Foundation
import AppKit

final class LogStore: ObservableObject {
    @Published private(set) var text = ""

    private let fileURL: URL
    private let queue = DispatchQueue(label: "local.vps-ssh-tunnel.log")
    private var hasContent = false

    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/vps-ssh-tunnel", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("vps-ssh-tunnel.log")
        _ = try? Data().write(to: fileURL)
    }

    func log(_ message: String) {
        append(message, indented: false, separated: false)
    }

    func beginOperation(_ title: String) {
        append(title, indented: false, separated: true)
    }

    func step(_ message: String) {
        append(message, indented: true, separated: false)
    }

    private func append(_ message: String, indented: Bool, separated: Bool) {
        queue.sync {
            let line = "\(indented ? "  " : "")[\(formatter.string(from: Date()))] \(message)"
            let prefix = separated && hasContent ? "\n" : ""
            let fileChunk = prefix + line + "\n"

            if let data = fileChunk.data(using: .utf8),
               let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }

            hasContent = true
            DispatchQueue.main.async {
                if self.text.isEmpty {
                    self.text = line
                } else {
                    self.text += "\n" + prefix + line
                }
            }
        }
    }

    func copyAll() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
