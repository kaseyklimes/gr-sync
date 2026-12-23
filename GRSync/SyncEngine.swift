import BackgroundTasks
import SwiftUI
import UIKit

/// Reaches the camera, shows what's on its card, copies the photos asked for, and puts everything back.
@MainActor
final class SyncEngine: ObservableObject {
	enum Phase { case idle, connecting, browsing, syncing, failed, needsPairing }

	@Published private(set) var phase = Phase.idle {
		didSet { if phase != oldValue { stillLooking() } }
	}
	@Published private(set) var status = "Turn the camera on, then tap Connect." {
		didSet { if status != oldValue { SyncLog.add(status) } }
	}
	@Published private(set) var copied = 0
	@Published private(set) var total = 0
	@Published private(set) var lastSync = UserDefaults.standard.string(forKey: "lastSync")
	/// The JPEGs on the card, newest first, while connected.
	@Published private(set) var files: [CameraFile] = []
	/// The photo being copied right now.
	@Published private(set) var copying: CameraFile?
	@Published var selection: Set<CameraFile> = [] {
		didSet { stillLooking() }
	}
	@Published private var ledger = Ledger.load()

	let previews = Previews()
	private let bluetooth = CameraBLE()
	private let library = Library()
	private let camera = CameraHTTP()
	private var seesLibrary = false
	private var task: Task<Void, Never>?
	/// Disconnects a while after the app leaves the screen, so the camera's Wi-Fi isn't left on.
	private var idleDisconnect: Task<Void, Never>?
	/// Disconnects when the grid has sat untouched on screen, for the same reason.
	private var browseTimeout: Task<Void, Never>?
	/// `-browseTimeout <seconds>` shortens it for testing.
	private static var browseLimit: TimeInterval {
		let set = UserDefaults.standard.double(forKey: "browseTimeout")
		return set > 0 ? set : 180
	}

	/// iOS's permission to keep copying after the app leaves the screen, once it has been granted.
	/// iOS wants a new identifier under this prefix for each sync, registered just before it's asked for.
	private static let continuedPrefix = (Bundle.main.bundleIdentifier ?? "") + ".sync."
	private var continued: BGContinuedProcessingTask?
	/// The short grace period iOS gives any app that leaves the screen.
	private var background = UIBackgroundTaskIdentifier.invalid
	/// Why the running sync was cancelled, when it wasn't the Stop button.
	private var stopReason: String?

	init() {
		// Leaving the app is the usual reason a sync stops early, so the log notes it.
		NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
			SyncLog.add("App left the screen")
			MainActor.assumeIsolated { self?.leftScreen() }
		}
		NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
			SyncLog.add("App back on screen")
			MainActor.assumeIsolated {
				self?.idleDisconnect?.cancel()
				self?.idleDisconnect = nil
			}
		}
	}

	/// Called on any tap or scroll in the grid. While browsing, the camera's Wi-Fi is switched off after
	/// a few minutes with neither, so a phone put down on the grid doesn't run the camera's battery flat.
	func stillLooking() {
		browseTimeout?.cancel()
		browseTimeout = nil
		guard phase == .browsing else { return }
		let limit = Self.browseLimit
		browseTimeout = Task {
			guard (try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))) != nil, phase == .browsing, task == nil else { return }
			SyncLog.add("Disconnecting: nothing touched for \(Int(limit)) s")
			browseTimeout = nil
			await disconnectNow(status: "Disconnected after \(Int(limit / 60) > 0 ? "\(Int(limit / 60)) minutes" : "\(Int(limit)) seconds") untouched, to save the camera's battery. Tap Connect to look again.")
		}
	}

	/// Looking at the grid keeps the camera's Wi-Fi on. If the app is left for more than a moment, switch it
	/// off within the grace period iOS gives, rather than leave the camera draining its battery.
	private func leftScreen() {
		guard phase == .browsing, task == nil, idleDisconnect == nil else { return }
		var grace = UIBackgroundTaskIdentifier.invalid
		grace = UIApplication.shared.beginBackgroundTask {
			UIApplication.shared.endBackgroundTask(grace)
		}
		idleDisconnect = Task {
			defer { UIApplication.shared.endBackgroundTask(grace) }
			guard (try? await Task.sleep(nanoseconds: 15_000_000_000)) != nil else { return }
			SyncLog.add("Disconnecting: the app was left")
			idleDisconnect = nil
			await disconnectNow(status: "Disconnected when GR Sync was left. Tap Connect to look again.")
		}
	}

	/// Asks iOS to let the sync keep going if the app leaves the screen. Must be done while it's on screen.
	private func askForBackgroundTime() {
		let id = Self.continuedPrefix + UUID().uuidString
		let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] granted in
			MainActor.assumeIsolated {
				guard let granted = granted as? BGContinuedProcessingTask else { return }
				guard let self, self.task != nil else { return granted.setTaskCompleted(success: true) }
				granted.expirationHandler = { [weak self] in
					Task { @MainActor in self?.stop(because: "iOS ended the time it gave the app to copy in the background") }
				}
				SyncLog.add("iOS allowed copying in the background")
				self.continued = granted
				self.reportProgress()
			}
		}
		guard registered else { return SyncLog.add("iOS refused the background task identifier") }
		let request = BGContinuedProcessingTaskRequest(identifier: id, title: "Copying photos", subtitle: "Reaching the camera")
		do { try BGTaskScheduler.shared.submit(request) } catch { SyncLog.add("Couldn't ask iOS for background time: \(error)") }
	}

	/// iOS ends background time that shows no progress, so the slow checks before copying count too.
	private func reportProgress(checked: Int? = nil, of checking: Int = 0) {
		guard let continued else { return }
		if let checked {
			continued.progress.totalUnitCount = Int64(max(checking, 1))
			continued.progress.completedUnitCount = Int64(checked)
			continued.updateTitle("Checking photos", subtitle: "\(checked) of \(checking)")
			return
		}
		continued.progress.totalUnitCount = Int64(max(total, 1))
		continued.progress.completedUnitCount = Int64(copied)
		continued.updateTitle("Copying photos", subtitle: total > 0 ? "\(copied) of \(total)" : status)
	}

	// What we changed on the way in, to undo on the way out.
	private var joinedSSID: String?
	private var usedBluetooth = false

	private var savedCamera: UUID? {
		get { UserDefaults.standard.string(forKey: "cameraID").flatMap(UUID.init) }
		set { UserDefaults.standard.set(newValue?.uuidString, forKey: "cameraID") }
	}

	private var savedCredentials: WiFiCredentials? {
		get {
			guard let ssid = UserDefaults.standard.string(forKey: "ssid") else { return nil }
			return WiFiCredentials(ssid: ssid, passphrase: UserDefaults.standard.string(forKey: "passphrase") ?? "")
		}
		set {
			UserDefaults.standard.set(newValue?.ssid, forKey: "ssid")
			UserDefaults.standard.set(newValue?.passphrase, forKey: "passphrase")
		}
	}

	/// Seconds to wait between switching the camera's Wi-Fi on and trying to join it. Joining before the
	/// network is up fails, so this grows to however long this camera turns out to need.
	private var networkWait: TimeInterval {
		get { UserDefaults.standard.object(forKey: "networkWait") as? TimeInterval ?? 5 }
		set { UserDefaults.standard.set(newValue, forKey: "networkWait") }
	}

	var hasCamera: Bool { savedCamera != nil }
	var copiedEver: Int { ledger.entries.count }
	var connected: Bool { phase == .browsing || phase == .syncing }

	/// True once the photo is in the phone's library, copied by us or found there.
	func onPhone(_ file: CameraFile) -> Bool { ledger[file] != nil }
	var newCount: Int { files.reduce(0) { $0 + (onPhone($1) ? 0 : 1) } }

	/// Connects and shows the card, or stops a connection under way.
	func connect() {
		if task != nil { return stop() }
		start { await self.runConnect() }
	}

	/// Copies every photo that isn't on the phone yet.
	func syncEverything() { start { await self.runSync(only: nil) } }

	/// Copies the selected photos.
	func syncSelection() {
		let chosen = files.filter(selection.contains)
		start { await self.runSync(only: chosen) }
	}

	func stop() {
		SyncLog.add("Stop tapped")
		task?.cancel()
	}

	func disconnect() {
		start { await self.disconnectNow(status: "Turn the camera on, then tap Connect.") }
	}

	/// `-autoSync YES`: connect and copy everything, for driving the app from a script.
	func autoSync() {
		start {
			await self.runConnect()
			if self.phase == .browsing { await self.runSync(only: nil) }
		}
	}

	private func start(_ work: @escaping @MainActor () async -> Void) {
		guard task == nil else { return }
		task = Task {
			await work()
			task = nil
		}
	}

	func forgetCamera() {
		savedCamera = nil
		savedCredentials = nil
		UserDefaults.standard.removeObject(forKey: "networkWait")
		objectWillChange.send()
	}

	func forgetHistory() {
		ledger.clear()
		objectWillChange.send()
	}

	private func stop(because reason: String) {
		guard let task else { return }
		SyncLog.add("Stopping: \(reason)")
		stopReason = reason
		task.cancel()
	}

	private func runConnect() async {
		SyncLog.begin()
		stopReason = nil
		phase = .connecting
		holdGracePeriod()
		do {
			seesLibrary = try await Library.authorize()
			try await reach(camera, recovering: false)
			try await readCard()
			phase = .browsing
			status = ""
		} catch {
			await failed(error)
		}
		SyncLog.save()
		endBackground()
	}

	private func runSync(only chosen: [CameraFile]?) async {
		SyncLog.add(chosen.map { "Syncing \(Self.photos($0.count)) chosen" } ?? "Syncing everything new")
		stopReason = nil
		phase = .syncing
		copied = 0
		total = 0
		UIApplication.shared.isIdleTimerDisabled = true
		holdGracePeriod()
		askForBackgroundTime()
		do {
			var recoveries = 0
			var summary = ""
			while true {
				do {
					summary = try await transfer(chosen)
					break
				} catch CameraError.lostConnection where recoveries < 2 {
					try Task.checkCancellation()
					recoveries += 1
					status = "Lost the camera's Wi-Fi. Reconnecting…"
					try await reach(camera, recovering: true)
				}
			}
			phase = .browsing
			status = summary
			selection = []
			let stamp = Date().formatted(date: .abbreviated, time: .shortened)
			lastSync = stamp
			UserDefaults.standard.set(stamp, forKey: "lastSync")
		} catch where Task.isCancelled && stopReason == nil {
			// The Stop button: stay connected, with what was copied kept.
			phase = .browsing
			status = copied > 0 ? "Stopped after \(Self.photos(copied))." : "Stopped."
		} catch {
			await failed(error)
		}
		copying = nil
		SyncLog.save()
		continued?.setTaskCompleted(success: phase == .browsing)
		continued = nil
		UIApplication.shared.isIdleTimerDisabled = false
		endBackground()
	}

	/// Says what went wrong and lets go of the camera.
	private func failed(_ error: Error) async {
		SyncLog.add("Error: \(error)")
		let saved = copied > 0 ? "\(Self.photos(copied).capitalizedFirst) saved. " : ""
		let phase: Phase, status: String
		if case BLEError.needsPairing = error {
			phase = .needsPairing
			status = "The camera and this iPhone need pairing."
		} else if Task.isCancelled, let stopReason {
			phase = .failed
			status = "Stopped because \(stopReason). \(saved)Keep GR Sync open and tap Connect to carry on."
		} else if Task.isCancelled {
			phase = .idle
			status = saved.isEmpty ? "Stopped." : saved + "Tap Connect to carry on."
		} else {
			phase = .failed
			status = error.localizedDescription + (saved.isEmpty ? "" : " " + saved + "Tap Connect to carry on.")
		}
		// Run the clean-up in its own task: this one may be cancelled, and the clean-up must still finish.
		await Task { await self.disconnectNow(status: status) }.value
		self.phase = phase
	}

	private func disconnectNow(status: String) async {
		await cleanUp()
		files = []
		selection = []
		previews.clear()
		phase = .idle
		self.status = status
		SyncLog.save()
	}

	/// If the app is sent to the background, stop cleanly while we still can, so the camera's Wi-Fi isn't
	/// left on. With iOS's longer permission in hand a sync carries on instead, but the grace period must
	/// still be handed back when it runs out.
	private func holdGracePeriod() {
		endBackground()
		background = UIApplication.shared.beginBackgroundTask { [weak self] in
			MainActor.assumeIsolated {
				guard let self else { return }
				if self.continued != nil { self.endBackground() } else { self.stop(because: "the app left the screen and iOS didn't allow copying in the background") }
			}
		}
	}

	private func endBackground() {
		guard background != .invalid else { return }
		UIApplication.shared.endBackgroundTask(background)
		background = .invalid
	}

	/// Gets the phone onto the camera's network.
	private func reach(_ camera: CameraHTTP, recovering: Bool) async throws {
		if !recovering { status = "Looking for the camera…" }
		// Already on the camera's network? After a drop the phone often hops back by itself, so look for longer.
		for _ in 1...(recovering ? 5 : 1) {
			if await camera.model(timeout: 1) != nil { return }
			if recovering { try await Task.sleep(nanoseconds: 1_000_000_000) }
		}

		var credentials = savedCredentials
		var wifiWasOn = false
		if usedBluetooth, credentials != nil, await bluetooth.reassertWiFi() {
			// The Bluetooth link from earlier in this sync is still up, and the camera has been asked again.
			wifiWasOn = true
		} else {
			do {
				let session = try await bluetooth.turnOnWiFi(savedCamera: savedCamera) { [weak self] text in
					Task { @MainActor in self?.status = text }
				}
				usedBluetooth = true
				savedCamera = session.cameraID
				savedCredentials = session.credentials
				credentials = session.credentials
				wifiWasOn = session.wifiWasOn
			} catch BLEError.needsPairing {
				throw BLEError.needsPairing
			} catch is CancellationError {
				throw CancellationError()
			} catch {
				// Bluetooth didn't get us there. If the camera's Wi-Fi was switched on by hand, joining still works.
				SyncLog.add("Bluetooth failed: \(error)")
				guard credentials != nil else { throw error }
				wifiWasOn = true
			}
		}
		guard let credentials else { throw BLEError.notFound }

		status = "Joining \(credentials.ssid)…"
		joinedSSID = credentials.ssid
		let asked = Date()
		if !wifiWasOn { try await Task.sleep(nanoseconds: UInt64(networkWait * 1_000_000_000)) }
		var joinError: Error?
		for attempt in 1...4 {
			do {
				try await CameraWiFi.join(credentials)
				joinError = nil
				SyncLog.add("Join \(attempt): accepted")
			} catch WiFiError.denied {
				throw WiFiError.denied
			} catch {
				joinError = error
				SyncLog.add("Join \(attempt): \(error)")
			}
			for _ in 1...8 {
				try Task.checkCancellation()
				if await camera.model() != nil {
					let took = Date().timeIntervalSince(asked)
					SyncLog.add(String(format: "Camera answered %.1f s after its Wi-Fi was asked for (waited %.0f s first)", took, wifiWasOn ? 0 : networkWait))
					if !wifiWasOn, attempt > 1 { networkWait = min(25, took.rounded(.up)) }
					return
				}
				try await Task.sleep(nanoseconds: 1_000_000_000)
			}
			if usedBluetooth { _ = await bluetooth.reassertWiFi() }
		}
		guard usedBluetooth else { throw BLEError.notFound }
		throw joinError ?? CameraError.noAnswer
	}

	/// Lists the card, newest first, for the grid.
	private func readCard() async throws {
		status = "Reading the card…"
		let listed = try await retrying { try await camera.listJPEGs() }

		// File names repeat after a card is formatted with numbering reset. If the newest file we think we
		// know was shot at a different time than we recorded, re-check every name we know.
		let known = listed.filter { ledger[$0] != nil }
		if let newest = known.last, let info = try? await camera.info(newest), reused(newest, info) {
			SyncLog.add("File names are being reused; re-checking \(known.count)")
			for file in known {
				try Task.checkCancellation()
				if let info = try? await camera.info(file), reused(file, info) { ledger.forget(file) }
			}
		}
		files = listed.reversed()
		SyncLog.add("\(files.count) JPEGs on the card, \(newCount) not on the phone")
	}

	/// Copies the chosen photos, or every one that isn't on the phone yet, newest first, so a sync that is cut
	/// short has already brought over the latest shots. Returns the sentence to show at the end.
	private func transfer(_ chosen: [CameraFile]?) async throws -> String {
		// A chosen photo is checked against the library even if it was copied before: it may have been
		// deleted from Photos since, and is wanted back.
		let candidates = chosen ?? files.filter { ledger[$0] == nil }
		SyncLog.add("\(candidates.count) to check")
		var infos: [CameraFile: PhotoInfo] = [:]
		for (index, file) in candidates.enumerated() {
			try Task.checkCancellation()
			status = "Checking \(index + 1) of \(candidates.count)…"
			reportProgress(checked: index, of: candidates.count)
			do {
				infos[file] = try await retrying { try await camera.info(file) }
			} catch {
				// The camera won't describe this one file. Copy it anyway, without the library check.
				try Task.checkCancellation()
				guard await camera.model() != nil else { throw CameraError.lostConnection }
				SyncLog.add("No details for \(file.path): \(error)")
				infos[file] = PhotoInfo()
			}
		}

		var alreadyInLibrary = 0
		var pending = candidates
		if seesLibrary, !candidates.isEmpty {
			library.index(around: infos.values.map(\.datetime))
			pending = candidates.filter { file in
				let info = infos[file]!
				guard library.claim(file, info) else { return true }
				ledger.record(file, .init(datetime: info.datetime, size: info.size, copied: false))
				alreadyInLibrary += 1
				return false
			}
		}
		SyncLog.add("\(alreadyInLibrary) already in Photos, \(pending.count) to copy")

		// `copied` carries over when this runs again after a lost connection.
		total = copied + pending.count
		reportProgress()
		var failed = 0
		let scratch = FileManager.default.temporaryDirectory
		for file in pending {
			try Task.checkCancellation()
			status = "Copying \(file.name)"
			copying = file
			let destination = scratch.appendingPathComponent(file.name)
			do {
				let started = Date()
				let size = try await retrying { try await camera.download(file, to: destination) }
				let downloaded = Date()
				try await library.save(destination, named: file.name)
				let took = downloaded.timeIntervalSince(started)
				SyncLog.add(String(format: "  %.1f MB: download %.1f s (%.1f MB/s), save %.1f s",
				                   Double(size) / 1_000_000, took, Double(size) / 1_000_000 / max(took, 0.001), Date().timeIntervalSince(downloaded)))
				ledger.record(file, .init(datetime: infos[file]!.datetime, size: size, copied: true))
				copied += 1
				reportProgress()
			} catch {
				try? FileManager.default.removeItem(at: destination)
				try Task.checkCancellation()
				// One bad file shouldn't stop the rest, but a camera that has gone away should.
				guard await camera.model() != nil else { throw CameraError.lostConnection }
				SyncLog.add("Couldn't copy \(file.path): \(error)")
				failed += 1
			}
		}

		var summary = copied > 0
			? "\(Self.photos(copied).capitalizedFirst) saved to Photos."
			: chosen != nil ? "Those are already in Photos." : "Nothing new. Everything on the card is already on this iPhone."
		if copied > 0, alreadyInLibrary > 0 { summary += " \(alreadyInLibrary) were already there." }
		if failed > 0 { summary += " \(Self.photos(failed).capitalizedFirst) couldn't be copied; try again." }
		return summary
	}

	/// True if the camera's file was shot at a different time than the one we recorded under that name.
	private func reused(_ file: CameraFile, _ info: PhotoInfo) -> Bool {
		guard let recorded = ledger[file]?.datetime, !recorded.isEmpty, !info.datetime.isEmpty else { return false }
		return recorded != info.datetime
	}

	/// Three tries, since the camera's Wi-Fi hiccups.
	private func retrying<T>(_ work: () async throws -> T) async throws -> T {
		for _ in 1...2 {
			do { return try await work() } catch {
				try Task.checkCancellation()
				try await Task.sleep(nanoseconds: 500_000_000)
			}
		}
		return try await work()
	}

	/// Switches the camera's Wi-Fi back off and returns the phone to its usual network.
	private func cleanUp() async {
		// Does nothing when Bluetooth was never connected, as when the camera's Wi-Fi was switched on by hand.
		let wifiIsOff = await bluetooth.turnOffWiFiAndDisconnect()
		// With the camera's Wi-Fi off the phone drifts back to its usual network by itself, and keeping the
		// camera's network on file should spare the "Join network?" question next time. If the Wi-Fi may
		// still be on, forget the network so the phone isn't stuck on it.
		if let joinedSSID, !wifiIsOff { CameraWiFi.leave(joinedSSID) }
		SyncLog.add("Finished; camera's Wi-Fi \(wifiIsOff ? "switched off" : "not switched off by us")")
		usedBluetooth = false
		joinedSSID = nil
	}

	private static func photos(_ count: Int) -> String { count == 1 ? "1 photo" : "\(count) photos" }
}

private extension String {
	var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
