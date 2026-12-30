import KestrelCore
import SwiftUI

/// Compact Apple Photos–inspired Info & Triage Inspector (`I` / `⌥⌘I`).
///
/// Eliminates duplicate toolbar toggles and raw engineering floats, presenting a clean
/// file/date header, single-line optical summary strip, triage flag control, and EV preview slider
/// per Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
struct InspectorView: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        ScrollView {
            if let asset = state.selectedAsset {
                VStack(alignment: .leading, spacing: 18) {
                    headerCard(for: asset)
                    Divider()
                    triageSection(for: asset)
                    opticsCard(for: asset)
                    exposureSection
                    if let lat = asset.metadata.latitude, let lon = asset.metadata.longitude {
                        locationCard(asset: asset, latitude: lat, longitude: lon)
                    }
                }
                .padding(16)
            } else {
                ContentUnavailableView(
                    "No Photo Selected",
                    systemImage: "photo",
                    description: Text("Select a photo to view camera settings and metadata.")
                )
                .padding(.top, 48)
            }
        }
    }

    private func headerCard(for asset: PhotoAsset) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(asset.filename)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if asset.metadata.isRAW {
                    Text("RAW")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
            }

            if let date = asset.metadata.captureDate {
                Text(date.formatted(date: .abbreviated, time: .standard))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let dims = asset.metadata.formattedDimensions {
                Text(dims)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let group = state.selectedGroup, group.recommendedAssetID == asset.id, group.count > 1 {
                Label("Sharpest in burst", systemImage: "crown.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .padding(.top, 2)
            }
        }
    }

    private func triageSection(for asset: PhotoAsset) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Flag")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Picker("Flag", selection: Binding(
                get: { asset.pickState },
                set: { state.setPickState($0) }
            )) {
                Text("Pick").tag(PickState.picked)
                Text("None").tag(PickState.undecided)
                Text("Reject").tag(PickState.rejected)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .accessibilityLabel("Photo triage flag")
        }
    }

    private func opticsCard(for asset: PhotoAsset) -> some View {
        let cameraLine = [asset.metadata.cameraMake, asset.metadata.cameraModel]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let exposureStrip = [
            asset.metadata.formattedFocalLength,
            asset.metadata.formattedAperture,
            asset.metadata.formattedShutter,
            asset.metadata.iso.map { "ISO \($0)" }
        ].compactMap { $0 }.joined(separator: " · ")

        return Group {
            if !cameraLine.isEmpty || asset.metadata.lensModel != nil || !exposureStrip.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if !cameraLine.isEmpty {
                        Text(cameraLine)
                            .font(.subheadline.weight(.medium))
                    }
                    if let lens = asset.metadata.lensModel, !lens.isEmpty {
                        Text(lens)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !exposureStrip.isEmpty {
                        Text(exposureStrip)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.primary)
                            .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private var exposureSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Exposure Preview")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .help("Double-click to reset EV to 0.0")
                    .onTapGesture(count: 2) {
                        state.exposureEV = 0
                    }
                Spacer()
                Text(String(format: "%+.1f EV", state.exposureEV))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(abs(state.exposureEV) > 0.01 ? .primary : .secondary)
                    .onTapGesture(count: 2) {
                        state.exposureEV = 0
                    }
            }
            Slider(value: $state.exposureEV, in: -2.0...2.0, step: 0.1)
                .accessibilityLabel("Exposure preview offset")
        }
    }

    private func locationCard(asset: PhotoAsset, latitude: Double, longitude: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Location")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(String(format: "%.4f, %.4f", latitude, longitude))
                .font(.caption.monospacedDigit())
            if asset.metadata.hasLikelyStaleGPSFix {
                Label("GPS timestamp differs from capture time by >24h", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }
}
