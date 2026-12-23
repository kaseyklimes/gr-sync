import Foundation

/// One file on the camera's card, e.g. 100RICOH/R0001234.JPG.
struct CameraFile: Hashable {
	let dir: String
	let name: String
	var path: String { dir + "/" + name }
}

extension CameraFile: Identifiable {
	var id: String { path }
}

struct PhotoInfo {
	/// Capture time on the camera's clock, `yyyy-MM-ddTHH:mm:ss`, no zone. Empty if the camera gave none.
	var datetime = ""
	var size: Int64 = 0
	/// e.g. "3:2"
	var aspectRatio = ""
}

enum CameraError: LocalizedError {
	case badResponse(String)
	case lostConnection
	case noAnswer

	var errorDescription: String? {
		switch self {
		case .badResponse(let what): return "The camera gave an unexpected answer (\(what))."
		case .lostConnection: return "Lost the connection to the camera."
		case .noAnswer: return "Joined the camera's Wi-Fi, but the camera didn't answer. Check that Local Network is on in Settings › Apps › GR Sync."
		}
	}
}

/// The HTTP API the camera serves on its own Wi-Fi network.
final class CameraHTTP {
	/// The camera's address on its own network. `-cameraHost host:port` points the app at a stand-in.
	static var host: String { UserDefaults.standard.string(forKey: "cameraHost") ?? "192.168.0.1" }

	private let base: String
	private let session: URLSession

	init(host: String = CameraHTTP.host) {
		base = "http://" + host
		let config = URLSessionConfiguration.ephemeral
		config.timeoutIntervalForRequest = 15
		config.timeoutIntervalForResource = 600
		config.allowsCellularAccess = false
		config.waitsForConnectivity = false
		config.requestCachePolicy = .reloadIgnoringLocalCacheData
		config.httpMaximumConnectionsPerHost = 1
		session = URLSession(configuration: config)
	}

	private func json(_ path: String, timeout: TimeInterval = 10) async throws -> [String: Any] {
		var request = URLRequest(url: URL(string: base + path)!)
		request.timeoutInterval = timeout
		let (data, response) = try await session.data(for: request)
		guard (response as? HTTPURLResponse)?.statusCode == 200,
		      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      (object["errCode"] as? NSNumber)?.intValue == 200
		else { throw CameraError.badResponse(path) }
		return object
	}

	/// The camera's model name if a Ricoh camera answers at the address, else nil.
	/// (192.168.0.1 is also a common home router, so an answer alone proves nothing.)
	func model(timeout: TimeInterval = 2) async -> String? {
		guard let props = try? await json("/v1/props", timeout: timeout), let model = props["model"] as? String else { return nil }
		return model
	}

	/// Every JPEG on the card, oldest first. The camera pages the listing at 3000 files.
	func listJPEGs() async throws -> [CameraFile] {
		var files: [CameraFile] = []
		var after: String?
		while true {
			let page = try await json("/v1/photos" + (after.map { "?after=" + $0 } ?? ""), timeout: 20)
			let dirs = page["dirs"] as? [[String: Any]] ?? []
			var count = 0
			var last: String?
			for dir in dirs {
				guard let name = dir["name"] as? String, let names = dir["files"] as? [String] else { continue }
				count += names.count
				if let final = names.last { last = name + "/" + final }
				for file in names where file.uppercased().hasSuffix(".JPG") || file.uppercased().hasSuffix(".JPEG") {
					files.append(CameraFile(dir: name, name: file))
				}
			}
			guard count >= 3000, let last, last != after else { break }
			after = last
		}
		return files.sorted { $0.path < $1.path }
	}

	func info(_ file: CameraFile) async throws -> PhotoInfo {
		let object = try await json("/v1/photos/\(file.path)/info", timeout: 15)
		return PhotoInfo(
			datetime: object["datetime"] as? String ?? "",
			size: (object["size"] as? NSNumber)?.int64Value ?? 0,
			aspectRatio: object["aspectRatio"] as? String ?? ""
		)
	}

	/// The camera's own small rendering of a photo: `thumb` for the grid, `view` for looking at one up close.
	/// Nothing is copied to Photos; the picture is only shown.
	func preview(_ file: CameraFile, size: String) async throws -> Data {
		var request = URLRequest(url: URL(string: base + "/v1/photos/\(file.path)?size=\(size)")!)
		request.timeoutInterval = 15
		let (data, response) = try await session.data(for: request)
		guard (response as? HTTPURLResponse)?.statusCode == 200, data.starts(with: [0xFF, 0xD8]) else {
			throw CameraError.badResponse("\(file.name) preview")
		}
		return data
	}

	/// Downloads the full-size file to `destination` and returns its size. Throws unless a whole JPEG arrived.
	func download(_ file: CameraFile, to destination: URL) async throws -> Int64 {
		let request = URLRequest(url: URL(string: base + "/v1/photos/\(file.path)?size=full")!)
		let (temporary, response) = try await session.download(for: request)
		defer { try? FileManager.default.removeItem(at: temporary) }
		guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CameraError.badResponse(file.name) }
		let size = (try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber)?.int64Value ?? 0
		if response.expectedContentLength > 0, size != response.expectedContentLength {
			throw CameraError.badResponse("\(file.name) arrived incomplete")
		}
		// The camera can answer 200 with a JSON error in place of the picture.
		let handle = try FileHandle(forReadingFrom: temporary)
		let head = try handle.read(upToCount: 2) ?? Data()
		try handle.close()
		guard head == Data([0xFF, 0xD8]) else { throw CameraError.badResponse("\(file.name) is not a JPEG") }
		try? FileManager.default.removeItem(at: destination)
		try FileManager.default.moveItem(at: temporary, to: destination)
		return size
	}
}
