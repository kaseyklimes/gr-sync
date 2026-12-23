import Foundation
import NetworkExtension
import Photos

/// The record of what has already been copied, so nothing is copied twice.
struct Ledger {
	struct Entry: Codable {
		/// The camera's capture time for the file. Tells a reused file name from the same photo.
		var datetime: String
		var size: Int64
		/// False when the photo was found already in the library and not copied by us.
		var copied: Bool
	}

	private(set) var entries: [String: Entry] = [:]

	private static var url: URL {
		let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
		try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		return folder.appendingPathComponent("ledger.json")
	}

	static func load() -> Ledger {
		guard let data = try? Data(contentsOf: url),
		      let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else { return Ledger() }
		return Ledger(entries: entries)
	}

	subscript(file: CameraFile) -> Entry? { entries[file.path] }

	mutating func record(_ file: CameraFile, _ entry: Entry) {
		entries[file.path] = entry
		save()
	}

	mutating func forget(_ file: CameraFile) {
		entries[file.path] = nil
	}

	mutating func clear() {
		entries = [:]
		save()
	}

	private func save() {
		guard let data = try? JSONEncoder().encode(entries) else { return }
		try? data.write(to: Self.url, options: .atomic)
	}
}

enum LibraryError: LocalizedError {
	case denied

	var errorDescription: String? { "GR Sync isn't allowed to save to Photos. Turn it on in Settings › Apps › GR Sync › Photos." }
}

/// The iPhone's photo library: saving into it, and spotting photos that are already in it.
final class Library {
	private struct Existing {
		let asset: PHAsset
		let seconds: Int
		var used = false
	}

	/// Photos already in the library, keyed by capture time within the quarter hour (see `claim`).
	private var existing: [Int: [Existing]] = [:]

	/// Asks for access. Returns true when the whole library can be read, which is what spotting duplicates needs.
	static func authorize() async throws -> Bool {
		switch await PHPhotoLibrary.requestAuthorization(for: .readWrite) {
		case .authorized: return true
		case .limited: return false
		default:
			guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { throw LibraryError.denied }
			return false
		}
	}

	private static let cameraClock: DateFormatter = {
		let formatter = DateFormatter()
		formatter.locale = Locale(identifier: "en_US_POSIX")
		formatter.timeZone = TimeZone(identifier: "UTC")
		formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
		return formatter
	}()

	/// Reads the library's photos taken around the given camera times.
	func index(around datetimes: [String]) {
		existing = [:]
		let times = datetimes.compactMap { Self.cameraClock.date(from: $0) }
		guard let first = times.min(), let last = times.max() else { return }
		let options = PHFetchOptions()
		options.predicate = NSPredicate(
			format: "creationDate >= %@ AND creationDate <= %@",
			first.addingTimeInterval(-15 * 3600) as NSDate, last.addingTimeInterval(15 * 3600) as NSDate
		)
		PHAsset.fetchAssets(with: .image, options: options).enumerateObjects { asset, _, _ in
			guard let date = asset.creationDate else { return }
			let seconds = Int(date.timeIntervalSince1970.rounded(.down))
			self.existing[seconds % 900, default: []].append(Existing(asset: asset, seconds: seconds))
		}
	}

	/// True if the library already holds this photo. Each library photo vouches for one camera file only,
	/// so two frames shot in the same second need two photos in the library.
	///
	/// The camera's clock has no time zone, and Photos assigned one when the photo was first imported, so a
	/// library photo with the same file name counts as the same moment when it is a whole number of quarter
	/// hours away (every time zone is).
	///
	/// A photo that another app renamed on the way in has to match more closely: the same shape, at the same
	/// time to the second on this iPhone's clock. Anything looser skips photos that were never copied, which is
	/// far worse than copying one twice.
	func claim(_ file: CameraFile, _ info: PhotoInfo) -> Bool {
		guard let date = Self.cameraClock.date(from: info.datetime) else { return false }
		let seconds = Int(date.timeIntervalSince1970)
		let key = ((seconds % 900) + 900) % 900
		guard let candidates = existing[key] else { return false }
		for index in candidates.indices {
			let candidate = candidates[index]
			guard !candidate.used, abs(candidate.seconds - seconds) <= 14 * 3600 else { continue }
			let names = PHAssetResource.assetResources(for: candidate.asset).map(\.originalFilename)
			let sameName = names.contains { $0.caseInsensitiveCompare(file.name) == .orderedSame }
			// R0001234 and R0001235 are two photos, however alike they look.
			let renamed = !names.contains { Self.series($0) == Self.series(file.name) }
			let offset = TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(candidate.seconds)))
			let sameClock = candidate.seconds + offset == seconds
			guard sameName || (renamed && sameClock && Self.sameShape(candidate.asset, info.aspectRatio)) else { continue }
			existing[key]![index].used = true
			return true
		}
		return false
	}

	/// A file name without its number: "R" for R0001234.JPG.
	private static func series(_ name: String) -> String {
		(name as NSString).deletingPathExtension.filter { !$0.isNumber }.uppercased()
	}

	private static func sameShape(_ asset: PHAsset, _ aspectRatio: String) -> Bool {
		let parts = aspectRatio.split(separator: ":").compactMap { Double($0) }
		guard parts.count == 2, parts.min()! > 0, asset.pixelWidth > 0, asset.pixelHeight > 0 else { return false }
		let wanted = parts.max()! / parts.min()!
		let actual = Double(max(asset.pixelWidth, asset.pixelHeight)) / Double(min(asset.pixelWidth, asset.pixelHeight))
		return abs(wanted - actual) / wanted < 0.01
	}

	/// Saves the JPEG at `url` to the library untouched, under its camera file name. The file is moved away.
	func save(_ url: URL, named name: String) async throws {
		try await PHPhotoLibrary.shared().performChanges {
			let options = PHAssetResourceCreationOptions()
			options.originalFilename = name
			options.shouldMoveFile = true
			PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: options)
		}
	}
}

enum WiFiError: LocalizedError {
	case denied

	var errorDescription: String? { "GR Sync needs to join the camera's Wi-Fi. Tap Connect again and choose Join." }
}

/// Joining and leaving the camera's Wi-Fi network.
enum CameraWiFi {
	static func join(_ credentials: WiFiCredentials) async throws {
		let configuration = credentials.passphrase.isEmpty
			? NEHotspotConfiguration(ssid: credentials.ssid)
			: NEHotspotConfiguration(ssid: credentials.ssid, passphrase: credentials.passphrase, isWEP: false)
		configuration.joinOnce = false
		do {
			try await NEHotspotConfigurationManager.shared.apply(configuration)
		} catch let error as NSError where error.domain == NEHotspotConfigurationErrorDomain {
			switch error.code {
			case NEHotspotConfigurationError.alreadyAssociated.rawValue: return
			case NEHotspotConfigurationError.userDenied.rawValue: throw WiFiError.denied
			default: throw error
			}
		}
	}

	/// Forgets the camera's network, which sends the iPhone back to its usual Wi-Fi.
	static func leave(_ ssid: String) {
		NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
	}
}
