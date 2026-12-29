import AppKit
import KestrelCore
import SwiftUI

struct FilmstripView: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            LazyHStack(spacing: 8) {
                ForEach(state.displayedFilmstripAssets) { asset in
                    FilmstripItem(
                        asset: asset,
                        thumbnail: state.thumbnails[asset.id],
                        isSelected: state.selectedAssetID == asset.id,
                        isRecommended: state.selectedGroup?.recommendedAssetID == asset.id && (state.selectedGroup?.count ?? 0) > 1
                    )
                    .onAppear {
                        state.requestThumbnailIfNeeded(for: asset)
                    }
                    .onTapGesture {
                        state.selectAsset(id: asset.id)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(height: 108)
        .background(.ultraThinMaterial)
    }
}

private struct FilmstripItem: View {
    let asset: PhotoAsset
    let thumbnail: CGImage?
    let isSelected: Bool
    let isRecommended: Bool

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    ZStack {
                        Color.secondary.opacity(0.18)
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .frame(width: 92, height: 84)
            .clipped()
            .opacity(asset.pickState == .rejected ? 0.35 : 1.0)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: isSelected ? 2.5 : 1)
            )

            HStack(spacing: 3) {
                if isRecommended {
                    Image(systemName: "crown.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.yellow)
                        .padding(3)
                        .background(.black.opacity(0.65), in: Circle())
                }
                if asset.metadata.isRAW {
                    Text("RAW")
                        .font(.system(size: 8, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.68), in: Capsule())
                }
            }
            .padding(4)

            if asset.pickState != .undecided {
                VStack {
                    Spacer()
                    HStack {
                        Image(systemName: asset.pickState == .picked ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(asset.pickState == .picked ? .green : .red)
                            .background(Circle().fill(.black.opacity(0.65)))
                        Spacer()
                    }
                }
                .padding(4)
            }
        }
    }

    private var borderColor: Color {
        if isSelected { return .accentColor }
        switch asset.pickState {
        case .picked: return .green.opacity(0.7)
        case .rejected: return .red.opacity(0.5)
        case .undecided: return .primary.opacity(0.15)
        }
    }
}
