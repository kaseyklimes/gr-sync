import CoreBluetooth
import Foundation

struct WiFiCredentials: Equatable {
	var ssid: String
	var passphrase: String
}

enum BLEError: LocalizedError {
	case bluetoothOff, unauthorized, unsupported, notFound, needsPairing, disconnected
	case timeout(String)
	case missing(String)
	case refusedWiFi

	var errorDescription: String? {
		switch self {
		case .bluetoothOff: return "Bluetooth is off on this iPhone."
		case .unauthorized: return "GR Sync isn't allowed to use Bluetooth. Turn it on in Settings › Apps › GR Sync."
		case .unsupported: return "Bluetooth isn't available here."
		case .notFound: return "Couldn't find the camera. Turn it on and keep it close."
		case .needsPairing: return "The camera needs pairing."
		case .disconnected: return "The camera dropped the Bluetooth connection."
		case .timeout: return "The camera didn't answer over Bluetooth."
		case .missing(let what): return "The camera doesn't offer \(what) over Bluetooth."
		case .refusedWiFi: return "The camera refused to turn on its Wi-Fi. It does that in movie mode and while plugged into USB."
		}
	}
}

/// The Bluetooth side of the camera: wakes it and switches its Wi-Fi on and off.
final class CameraBLE: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
	private static let wlanService = CBUUID(string: "F37F568F-9071-445D-A938-5441F2E82399")
	private static let wlanSwitch = CBUUID(string: "9111CDD0-9F01-45C4-A2D4-E09E8FB0424D")
	private static let wlanSSID = CBUUID(string: "90638E5A-E77D-409D-B550-78F7E1CA5AB4")
	private static let wlanPassphrase = CBUUID(string: "0F38279C-FE9E-461B-8596-81287E8C9A81")
	private static let stateService = CBUUID(string: "4B445988-CAA0-4DD3-941D-37B4F52ACA86")
	private static let operationMode = CBUUID(string: "1452335A-EC7F-4877-B8AB-0F72E18BB295")
	private static let cameraPower = CBUUID(string: "B58CE84C-0666-4DE9-BEC8-2D27B27B3211")
	// Advertised while the camera is on, and while it is off with Bluetooth "On anytime".
	private static let advertisedOn = CBUUID(string: "9A5ED1C5-74CC-4C50-B5B6-66A48E7CCFF1")
	private static let advertisedOff = CBUUID(string: "0F291746-0C80-4726-87A7-3C501FD3B4B6")

	struct Session {
		let cameraID: UUID
		let credentials: WiFiCredentials
		/// The camera's Wi-Fi was on before we asked, so its network is already up.
		let wifiWasOn: Bool
	}

	/// We woke the camera from off this session, so it should go back off when we are done.
	private var wokeCamera = false

	private let queue = DispatchQueue(label: "GRSync.ble")
	private var central: CBCentralManager!
	private var peripheral: CBPeripheral?
	private var found: CBPeripheral?
	private var characteristics: [CBUUID: CBCharacteristic] = [:]

	// One waiter per kind of answer we can be waiting for. Touched only on `queue`.
	private struct Waiter {
		let id: Int
		let finish: (Result<Data?, Error>) -> Void
	}
	private var waiters: [String: Waiter] = [:]
	private var lastWaiterID = 0

	/// Connects to the camera (the saved one, or the first Ricoh camera in range), wakes it if it is off,
	/// switches its Wi-Fi on and reads the network's name and password.
	func turnOnWiFi(savedCamera: UUID?, status: @escaping (String) -> Void) async throws -> Session {
		try await ready()
		var target = savedCamera.flatMap { central.retrievePeripherals(withIdentifiers: [$0]).first }
		var lastError: Error = BLEError.notFound
		var drops = 0
		let deadline = Date().addingTimeInterval(60)
		while Date() < deadline {
			try Task.checkCancellation()
			do {
				if target == nil {
					status("Looking for the camera…")
					target = try await scan(timeout: 15)
				}
				try await connect(target!, timeout: 10)
				SyncLog.add("Bluetooth: connected")
				return try await prepare(target!, status: status)
			} catch BLEError.needsPairing {
				disconnect()
				throw BLEError.needsPairing
			} catch BLEError.refusedWiFi {
				disconnect()
				throw BLEError.refusedWiFi
			} catch BLEError.timeout("scan") {
				throw BLEError.notFound
			} catch BLEError.timeout("connect") {
				SyncLog.add("Bluetooth: the saved camera didn't answer; scanning")
				// The saved camera didn't answer; it may be showing up under a new identity.
				disconnect()
				target = nil
				lastError = BLEError.notFound
			} catch is CancellationError {
				disconnect()
				throw CancellationError()
			} catch {
				// A camera that is waking drops its first link after a few seconds; connect again at once.
				// One that keeps dropping us is refusing an unpaired phone (this GR IIIx hangs up on an
				// unpaired Mac a quarter of a second after it connects).
				lastError = error
				disconnect()
				drops += 1
				SyncLog.add("Bluetooth: link lost (\(drops)): \(error)")
				if drops >= 4 { throw BLEError.needsPairing }
				try await Task.sleep(nanoseconds: [100, 500, 2000][drops - 1] * 1_000_000)
			}
		}
		throw lastError
	}

	private func prepare(_ camera: CBPeripheral, status: @escaping (String) -> Void) async throws -> Session {
		status("Talking to the camera…")
		try await discover(camera)
		guard characteristics[Self.wlanSwitch] != nil || characteristics[Self.operationMode] != nil else {
			throw BLEError.missing("Wi-Fi control")
		}
		// The first read is where iOS asks for the pairing code if the two aren't paired, so give it time.
		let mode = try await readIfPresent(Self.operationMode, timeout: 60)?.first
		let wifiWasOn = try await readIfPresent(Self.wlanSwitch, timeout: 60)?.first == 1
		SyncLog.add("Bluetooth: operation mode \(mode.map(String.init) ?? "absent"), Wi-Fi \(wifiWasOn ? "on" : "off")")
		if mode == 2 {
			// Off, with only Bluetooth alive. Ricoh's app asks for Wi-Fi first, then wakes the camera into playback.
			status("Waking the camera…")
			_ = try? await write(Self.wlanSwitch, 1)
			try await write(Self.operationMode, 1)
			wokeCamera = true
			try await Task.sleep(nanoseconds: 4_000_000_000)
		}
		status("Turning on the camera's Wi-Fi…")
		try await switchWiFi(on: true)
		guard let ssid = try await readIfPresent(Self.wlanSSID, timeout: 10).map(Self.text), !ssid.isEmpty else {
			throw BLEError.missing("its Wi-Fi name")
		}
		let passphrase = try await readIfPresent(Self.wlanPassphrase, timeout: 10).map(Self.text) ?? ""
		return Session(
			cameraID: camera.identifier,
			credentials: WiFiCredentials(ssid: ssid, passphrase: passphrase),
			wifiWasOn: wifiWasOn && !wokeCamera
		)
	}

	/// Writes the camera's Wi-Fi switch, three tries as Ricoh's app does.
	private func switchWiFi(on: Bool) async throws {
		for attempt in 1...3 {
			do {
				try await write(Self.wlanSwitch, on ? 1 : 0)
				return
			} catch BLEError.disconnected {
				throw BLEError.disconnected
			} catch BLEError.needsPairing {
				throw BLEError.needsPairing
			} catch {
				if attempt == 3 { throw BLEError.refusedWiFi }
				try await Task.sleep(nanoseconds: 50_000_000)
			}
		}
	}

	/// Asks again for Wi-Fi on over a link that is still up. Harmless if it already is. False if the link is gone.
	func reassertWiFi() async -> Bool {
		(try? await write(Self.wlanSwitch, 1, timeout: 4)) != nil
	}

	/// Switches the camera's Wi-Fi off, so it isn't left draining the battery, turns the camera back off if we
	/// were the ones who woke it, and lets go of it. Returns false if the Wi-Fi may still be on.
	func turnOffWiFiAndDisconnect() async -> Bool {
		let off = (try? await write(Self.wlanSwitch, 0, timeout: 4)) != nil
		if wokeCamera { _ = try? await write(Self.cameraPower, 0, timeout: 4) }
		wokeCamera = false
		disconnect()
		return off
	}

	func disconnect() {
		queue.async {
			if let peripheral = self.peripheral { self.central?.cancelPeripheralConnection(peripheral) }
			self.central?.stopScan()
			self.peripheral = nil
			self.characteristics = [:]
			self.failAll(BLEError.disconnected)
		}
	}

	// MARK: Steps

	private func ready() async throws {
		queue.sync {
			if central == nil { central = CBCentralManager(delegate: self, queue: queue) }
		}
		// The first time, iOS is asking whether the app may use Bluetooth; wait for the answer.
		var waited = 0
		while waited < 50 || (CBCentralManager.authorization == .notDetermined && waited < 1200) {
			waited += 1
			switch queue.sync(execute: { central.state }) {
			case .poweredOn: return
			case .poweredOff: throw BLEError.bluetoothOff
			case .unauthorized: throw BLEError.unauthorized
			case .unsupported: throw BLEError.unsupported
			default: try await Task.sleep(nanoseconds: 100_000_000)
			}
		}
		throw BLEError.timeout("bluetooth")
	}

	private func scan(timeout: TimeInterval) async throws -> CBPeripheral {
		do {
			_ = try await wait("scan", timeout: timeout) {
				self.found = nil
				self.central.scanForPeripherals(withServices: nil)
			}
		} catch {
			queue.async { self.central.stopScan() }
			throw error
		}
		guard let camera = queue.sync(execute: { found }) else { throw BLEError.notFound }
		return camera
	}

	private func connect(_ camera: CBPeripheral, timeout: TimeInterval) async throws {
		_ = try await wait("connect", timeout: timeout) {
			self.peripheral = camera
			camera.delegate = self
			self.central.connect(camera)
		}
	}

	private func discover(_ camera: CBPeripheral) async throws {
		_ = try await wait("services", timeout: 15) { camera.discoverServices(nil) }
		let services = queue.sync { camera.services ?? [] }
		for service in services where service.uuid == Self.wlanService || service.uuid == Self.stateService {
			_ = try await wait("characteristics:\(service.uuid)", timeout: 15) {
				camera.discoverCharacteristics(nil, for: service)
			}
		}
	}

	private func readIfPresent(_ uuid: CBUUID, timeout: TimeInterval) async throws -> Data? {
		guard let (camera, characteristic) = queue.sync(execute: { target(uuid) }) else { return nil }
		return try await wait("read:\(uuid)", timeout: timeout) { camera.readValue(for: characteristic) }
	}

	private func write(_ uuid: CBUUID, _ byte: UInt8, timeout: TimeInterval = 10) async throws {
		guard let (camera, characteristic) = queue.sync(execute: { target(uuid) }) else { throw BLEError.disconnected }
		_ = try await wait("write:\(uuid)", timeout: timeout) {
			camera.writeValue(Data([byte]), for: characteristic, type: .withResponse)
		}
	}

	private func target(_ uuid: CBUUID) -> (CBPeripheral, CBCharacteristic)? {
		guard let peripheral, peripheral.state == .connected, let characteristic = characteristics[uuid] else { return nil }
		return (peripheral, characteristic)
	}

	private static func text(_ data: Data) -> String {
		(String(data: data.filter { $0 != 0 }, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
	}

	// MARK: Waiting

	/// Runs `start` on the Bluetooth queue and suspends until the matching delegate call, a drop or the timeout.
	private func wait(_ key: String, timeout: TimeInterval, start: @escaping () -> Void) async throws -> Data? {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
			queue.async {
				self.lastWaiterID += 1
				let id = self.lastWaiterID
				self.waiters[key]?.finish(.failure(BLEError.disconnected))
				self.waiters[key] = Waiter(id: id) { continuation.resume(with: $0) }
				self.queue.asyncAfter(deadline: .now() + timeout) {
					if self.waiters[key]?.id == id { self.resolve(key, .failure(BLEError.timeout(key))) }
				}
				start()
			}
		}
	}

	private func resolve(_ key: String, _ result: Result<Data?, Error>) {
		waiters.removeValue(forKey: key)?.finish(result)
	}

	private func resolve(_ key: String, value: Data? = nil, error: Error?) {
		resolve(key, error.map { .failure(Self.translate($0)) } ?? .success(value))
	}

	private func failAll(_ error: Error) {
		let waiting = waiters
		waiters = [:]
		for waiter in waiting.values { waiter.finish(.failure(error)) }
	}

	/// Errors that mean the phone and camera don't share a pairing become `.needsPairing`.
	private static func translate(_ error: Error) -> Error {
		let ns = error as NSError
		if ns.domain == CBATTErrorDomain,
		   [CBATTError.insufficientAuthentication.rawValue, CBATTError.insufficientEncryption.rawValue,
		    CBATTError.insufficientAuthorization.rawValue].contains(ns.code) {
			return BLEError.needsPairing
		}
		if ns.domain == CBErrorDomain,
		   [CBError.peerRemovedPairingInformation.rawValue, CBError.encryptionTimedOut.rawValue].contains(ns.code) {
			return BLEError.needsPairing
		}
		return error
	}

	// MARK: CBCentralManagerDelegate

	func centralManagerDidUpdateState(_ central: CBCentralManager) {}

	func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
	                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
		guard found == nil, Self.isRicoh(peripheral, advertisementData) else { return }
		SyncLog.add("Bluetooth: found \(peripheral.name ?? "a camera"), signal \(RSSI)")
		found = peripheral
		central.stopScan()
		resolve("scan", .success(nil))
	}

	/// Ricoh cameras advertise company id 0x065F and one of two service ids, depending on whether they are on.
	/// (Seen from a GR IIIx: a name like GR_1A2B3C, the "on" service id, and the company id in a second packet.)
	private static func isRicoh(_ peripheral: CBPeripheral, _ advertisement: [String: Any]) -> Bool {
		if let data = advertisement[CBAdvertisementDataManufacturerDataKey] as? Data, data.starts(with: [0x5F, 0x06]) {
			return true
		}
		let services = (advertisement[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
			+ (advertisement[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
		if services.contains(advertisedOn) || services.contains(advertisedOff) { return true }
		let name = (advertisement[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "").uppercased()
		return name.hasPrefix("RICOH GR") || name.hasPrefix("GR III") || name.hasPrefix("GR_")
	}

	func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
		resolve("connect", .success(nil))
	}

	func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
		resolve("connect", .failure(Self.translate(error ?? BLEError.disconnected)))
	}

	func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
		// A late report of a link we closed ourselves can arrive after we have started connecting again.
		guard peripheral === self.peripheral, peripheral.state == .disconnected else { return }
		characteristics = [:]
		if let error, case BLEError.needsPairing = Self.translate(error) {
			failAll(BLEError.needsPairing)
		} else {
			failAll(BLEError.disconnected)
		}
	}

	// MARK: CBPeripheralDelegate

	func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
		resolve("services", error: error)
	}

	func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
		for characteristic in service.characteristics ?? [] { characteristics[characteristic.uuid] = characteristic }
		resolve("characteristics:\(service.uuid)", error: error)
	}

	func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
		resolve("read:\(characteristic.uuid)", value: characteristic.value, error: error)
	}

	func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
		resolve("write:\(characteristic.uuid)", error: error)
	}
}
