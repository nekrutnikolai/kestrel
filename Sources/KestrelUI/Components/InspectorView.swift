import KestrelCore
import SwiftUI

struct InspectorView: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        Form {
            if let asset = state.selectedAsset {
                Section("Triage") {
                    Picker("Flag", selection: Binding(
                        get: { asset.pickState },
                        set: { state.setPickState($0) }
                    )) {
                        Text("Pick").tag(PickState.picked)
                        Text("None").tag(PickState.undecided)
                        Text("Reject").tag(PickState.rejected)
                    }
                    .pickerStyle(.segmented)

                    LabeledContent("File", value: asset.filename)
                    LabeledContent("Format", value: asset.metadata.isRAW ? "Camera RAW" : "Standard Image")
                    if let group = state.selectedGroup {
                        LabeledContent("Group", value: "\(group.kind.displayName) (\(group.count))")
                    }
                }

                Section("Viewport") {
                    LabeledContent("Zoom", value: String(format: "%.0f%%", state.zoomScale * 100))
                    HStack {
                        Text("EV")
                        Slider(value: $state.exposureEV, in: -2.0...2.0, step: 0.1)
                        Text(String(format: "%+.1f", state.exposureEV))
                            .monospacedDigit()
                            .frame(width: 36, alignment: .trailing)
                    }
                    Toggle("Focus Peaking (F)", isOn: $state.showFocusPeaking)
                    Button("Reset View") {
                        state.resetViewportTransform()
                        state.exposureEV = 0
                    }
                }

                Section("Camera & Optics") {
                    if let model = asset.metadata.cameraModel {
                        LabeledContent("Camera", value: model)
                    }
                    if let lens = asset.metadata.lensModel {
                        LabeledContent("Lens", value: lens)
                    }
                    if let focal = asset.metadata.formattedFocalLength {
                        LabeledContent("Focal Length", value: focal)
                    }
                    if let aperture = asset.metadata.formattedAperture {
                        LabeledContent("Aperture", value: aperture)
                    }
                    if let shutter = asset.metadata.formattedShutter {
                        LabeledContent("Shutter", value: shutter)
                    }
                    if let iso = asset.metadata.iso {
                        LabeledContent("ISO", value: "\(iso)")
                    }
                    if let dims = asset.metadata.formattedDimensions {
                        LabeledContent("Resolution", value: dims)
                    }
                    if let date = asset.metadata.captureDate {
                        LabeledContent("Captured", value: date.formatted(date: .abbreviated, time: .standard))
                    }
                }

                if let lat = asset.metadata.latitude, let lon = asset.metadata.longitude {
                    Section("Location") {
                        LabeledContent("Coordinates", value: String(format: "%.4f, %.4f", lat, lon))
                    }
                }
            } else {
                ContentUnavailableView(
                    "No Photo Selected",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("Select an Apple Photos album or drop a shoot folder to inspect RAW metadata.")
                )
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 260, idealWidth: 285)
    }
}
