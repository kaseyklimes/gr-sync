import SwiftUI
import UIKit

@main
struct GRSyncApp: App {
	var body: some Scene {
		WindowGroup {
			SyncScreen()
		}
	}
}

struct SyncScreen: View {
	@StateObject private var engine = SyncEngine()

	var body: some View {
		VStack(spacing: 0) {
			HStack {
				Text("GR Sync")
					.font(.headline)
				Spacer()
				if engine.phase == .browsing {
					Button("Disconnect", action: engine.disconnect)
						.font(.subheadline)
				}
				Menu {
					Button("Forget this camera", systemImage: "camera", action: engine.forgetCamera)
						.disabled(!engine.hasCamera)
					Button("Forget what's been copied", systemImage: "arrow.counterclockwise", action: engine.forgetHistory)
						.disabled(engine.copiedEver == 0)
					Button("Copy last sync log", systemImage: "doc.on.doc") { UIPasteboard.general.string = SyncLog.text }
				} label: {
					Image(systemName: "ellipsis")
						.frame(width: 44, height: 44)
				}
				.disabled(engine.phase == .connecting || engine.phase == .syncing)
			}
			.foregroundStyle(.secondary)
			.padding(.horizontal, 20)

			if engine.connected {
				CardGrid(engine: engine)
			} else {
				ConnectView(engine: engine)
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity)
		.background(Color.black)
		.preferredColorScheme(.dark)
		.task {
			// `-autoSync YES` connects and copies everything at launch, for driving the app from a script.
			if UserDefaults.standard.bool(forKey: "autoSync") { engine.autoSync() }
		}
	}
}

/// Before the camera is reached: one button.
private struct ConnectView: View {
	@ObservedObject var engine: SyncEngine

	private var connecting: Bool { engine.phase == .connecting }

	var body: some View {
		VStack(spacing: 0) {
			Spacer()
			Button(action: engine.connect) {
				ZStack {
					Circle()
						.fill(Color.white.opacity(connecting ? 0.06 : 0.12))
					Circle()
						.stroke(Color.white.opacity(0.15), lineWidth: 6)
					VStack(spacing: 6) {
						if connecting {
							ProgressView()
								.controlSize(.large)
							Text("Stop")
								.font(.subheadline)
								.foregroundStyle(.secondary)
						} else {
							Text("Connect")
								.font(.system(size: 38, weight: .semibold))
						}
					}
				}
				.frame(width: 240, height: 240)
				.contentShape(Circle())
			}
			.buttonStyle(.plain)

			Group {
				if engine.phase == .needsPairing {
					PairingSteps()
				} else {
					Text(engine.status)
						.font(.body)
						.foregroundStyle(engine.phase == .failed ? Color.orange : Color.primary.opacity(0.8))
						.multilineTextAlignment(.center)
				}
			}
			.padding(.horizontal, 32)
			.padding(.top, 32)
			.frame(minHeight: 150, alignment: .top)

			Spacer()

			// Always laid out, so the button doesn't move when the first sync finishes.
			Text("Last sync \(engine.lastSync ?? "")")
				.font(.footnote)
				.foregroundStyle(.tertiary)
				.padding(.bottom, 12)
				.opacity(engine.lastSync == nil ? 0 : 1)
		}
	}
}

/// What's on the card, newest first, straight from the camera. Nothing is copied until asked.
private struct CardGrid: View {
	@ObservedObject var engine: SyncEngine
	@State private var selecting = false
	@State private var looking: CameraFile?

	private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
	private var syncing: Bool { engine.phase == .syncing }

	var body: some View {
		ZStack(alignment: .bottom) {
			ScrollView {
				LazyVGrid(columns: columns, spacing: 2) {
					ForEach(engine.files, id: \.self) { file in
						Cell(engine: engine, file: file, selecting: selecting, selected: engine.selection.contains(file))
							.onTapGesture { tapped(file) }
					}
				}
				.padding(.bottom, 140)
			}
			.scrollIndicators(.hidden)
			.onScrollPhaseChange { _, _ in engine.stillLooking() }
			.overlay {
				if engine.files.isEmpty {
					Text("No JPEGs on the card.")
						.foregroundStyle(.secondary)
				}
			}

			bar
		}
		.sheet(item: $looking, onDismiss: engine.stillLooking) { file in
			Preview(engine: engine, file: file)
		}
		.onChange(of: engine.phase) { _, phase in
			if phase == .browsing, engine.selection.isEmpty { selecting = false }
		}
	}

	private func tapped(_ file: CameraFile) {
		engine.stillLooking()
		guard selecting else { return looking = file }
		guard !syncing else { return }
		if engine.selection.contains(file) { engine.selection.remove(file) } else { engine.selection.insert(file) }
	}

	private var bar: some View {
		VStack(spacing: 10) {
			if syncing {
				ProgressView(value: Double(engine.copied), total: Double(max(engine.total, 1)))
					.tint(.white)
				HStack {
					Text(engine.total > 0 ? "Copying \(engine.copied + 1 > engine.total ? engine.total : engine.copied + 1) of \(engine.total)" : engine.status)
						.monospacedDigit()
						.contentTransition(.numericText())
					Spacer()
					Button("Stop", action: engine.stop)
						.buttonStyle(.bordered)
				}
			} else {
				if !engine.status.isEmpty {
					Text(engine.status)
						.font(.footnote)
						.foregroundStyle(.secondary)
						.frame(maxWidth: .infinity, alignment: .leading)
				}
				HStack(spacing: 12) {
					if selecting {
						Button("Cancel") {
							selecting = false
							engine.selection = []
						}
						.buttonStyle(.bordered)
						Spacer()
						Button(engine.selection.isEmpty ? "Sync" : "Sync \(engine.selection.count)", action: engine.syncSelection)
							.buttonStyle(.borderedProminent)
							.foregroundStyle(.black)
							.disabled(engine.selection.isEmpty)
					} else {
						Button("Select") {
							selecting = true
							engine.stillLooking()
						}
							.buttonStyle(.bordered)
						Spacer()
						Button(engine.newCount > 0 ? "Sync everything (\(engine.newCount))" : "All on this iPhone", action: engine.syncEverything)
							.buttonStyle(.borderedProminent)
							.foregroundStyle(.black)
							.disabled(engine.newCount == 0)
					}
				}
				.controlSize(.large)
			}
		}
		.font(.subheadline)
		.tint(.white)
		.foregroundStyle(.white)
		.padding(.horizontal, 20)
		.padding(.top, 14)
		.padding(.bottom, 8)
		.background(.ultraThinMaterial)
	}
}

private struct Cell: View {
	@ObservedObject var engine: SyncEngine
	let file: CameraFile
	let selecting: Bool
	let selected: Bool
	@State private var image: UIImage?

	var body: some View {
		Color.white.opacity(0.06)
			.aspectRatio(1, contentMode: .fit)
			.overlay {
				if let image {
					Image(uiImage: image)
						.resizable()
						.scaledToFill()
						.transition(.opacity)
				}
			}
			.clipped()
			.overlay(alignment: .bottomTrailing) {
				if engine.onPhone(file) {
					Image(systemName: "checkmark.circle.fill")
						.font(.system(size: 18))
						.symbolRenderingMode(.palette)
						.foregroundStyle(.black, .white)
						.padding(5)
						.transition(.scale.combined(with: .opacity))
				}
			}
			.overlay {
				if engine.copying == file {
					Color.black.opacity(0.4)
					ProgressView()
				}
			}
			.overlay(alignment: .topTrailing) {
				if selecting {
					Image(systemName: selected ? "checkmark.circle.fill" : "circle")
						.font(.system(size: 22))
						.symbolRenderingMode(.palette)
						.foregroundStyle(selected ? Color.white : Color.white.opacity(0.9), selected ? Color.blue : Color.clear)
						.shadow(radius: 2)
						.padding(6)
				}
			}
			.overlay {
				if selected { Rectangle().stroke(Color.blue, lineWidth: 3) }
			}
			.animation(.snappy, value: engine.onPhone(file))
			.contentShape(Rectangle())
			.accessibilityElement()
			.accessibilityLabel(file.name)
			.accessibilityIdentifier(file.name)
			.accessibilityAddTraits(selected ? [.isSelected] : [])
			.task(id: file) {
				if let cached = engine.previews.cached(file) { return image = cached }
				let loaded = await engine.previews.load(file)
				withAnimation(.easeOut(duration: 0.2)) { image = loaded }
			}
	}
}

/// One photo, larger, from the camera's screen-sized rendering.
private struct Preview: View {
	@ObservedObject var engine: SyncEngine
	let file: CameraFile
	@State private var image: UIImage?

	var body: some View {
		VStack(spacing: 16) {
			Spacer()
			ZStack {
				if let image = image ?? engine.previews.cached(file) {
					Image(uiImage: image)
						.resizable()
						.scaledToFit()
				}
				if image == nil { ProgressView() }
			}
			Spacer()
			HStack {
				Text(file.name)
					.foregroundStyle(.secondary)
				Spacer()
				if engine.onPhone(file) {
					Label("On this iPhone", systemImage: "checkmark.circle.fill")
						.foregroundStyle(.secondary)
				}
			}
			.font(.footnote)
			.padding(.horizontal, 20)
			.padding(.bottom, 12)
		}
		.background(Color.black)
		.presentationDragIndicator(.visible)
		.task { image = await engine.previews.load(file, size: "view") }
	}
}

/// What to do on the camera the first time, or after either side has forgotten the other.
private struct PairingSteps: View {
	var body: some View {
		VStack(alignment: .leading, spacing: 10) {
			Text("Pair the camera once")
				.font(.headline)
			Text("1. On the camera: MENU › Wireless Connection › Bluetooth Setting. Set Action Mode to On anytime.")
			Text("2. Same menu: Pairing › Execute Pairing.")
			Text("3. Tap Connect here and type the code the camera shows.")
			Text("If it still fails, remove this iPhone under Paired Devices on the camera, and the camera under Settings › Bluetooth here, then start over.")
				.foregroundStyle(.secondary)
		}
		.font(.subheadline)
		.frame(maxWidth: .infinity, alignment: .leading)
	}
}
