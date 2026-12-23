import Foundation

/// A timestamped account of the last sync, for working out what the camera did when something goes wrong.
/// Each line starts with the seconds since Sync was tapped.
enum SyncLog {
	private static let lock = NSLock()
	private static var lines: [String] = []
	private static var started = Date()

	private static var url: URL {
		let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
		try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		return folder.appendingPathComponent("last-sync.log")
	}

	static func begin() {
		lock.lock()
		defer { lock.unlock() }
		started = Date()
		lines = ["Sync started \(started.formatted(.iso8601))"]
	}

	static func add(_ text: String) {
		lock.lock()
		defer { lock.unlock() }
		lines.append(String(format: "%6.1f  ", Date().timeIntervalSince(started)) + text)
	}

	/// Keeps the log for after the app is closed.
	static func save() {
		try? text.write(to: url, atomically: true, encoding: .utf8)
	}

	static var text: String {
		lock.lock()
		defer { lock.unlock() }
		if lines.isEmpty { return (try? String(contentsOf: url, encoding: .utf8)) ?? "No sync yet." }
		return lines.joined(separator: "\n")
	}
}
