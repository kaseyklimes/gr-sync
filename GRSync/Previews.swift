import UIKit

/// Fetches the camera's small previews for the grid and keeps the ones already seen.
/// A connection of its own, so the grid fills in while a full-size copy is under way.
@MainActor
final class Previews {
	private let camera = CameraHTTP()
	private let cache = NSCache<NSString, UIImage>()

	init() { cache.countLimit = 600 }

	func cached(_ file: CameraFile, size: String = "thumb") -> UIImage? {
		cache.object(forKey: (size + file.path) as NSString)
	}

	func load(_ file: CameraFile, size: String = "thumb") async -> UIImage? {
		if let image = cached(file, size: size) { return image }
		guard let data = try? await camera.preview(file, size: size), let image = UIImage(data: data) else { return nil }
		// Decode off the main thread, so scrolling stays smooth.
		let ready = await Task.detached(priority: .userInitiated) { image.preparingForDisplay() ?? image }.value
		cache.setObject(ready, forKey: (size + file.path) as NSString)
		return ready
	}

	func clear() { cache.removeAllObjects() }
}
