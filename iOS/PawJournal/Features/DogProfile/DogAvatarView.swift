import SwiftUI

/// The dog's photo, round. Falls back to a paw glyph — which is also what a dog restored from
/// a backup shows, since photo bytes never leave the device that took them.
struct DogAvatarView: View {
    let source: PhotoThumbnail.Source?
    var size: CGFloat = 72

    @Environment(\.displayScale) private var displayScale
    @State private var image: Image?

    var body: some View {
        Group {
            if let image {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                Circle()
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: "pawprint.fill")
                            .font(.system(size: size * 0.4))
                            .foregroundStyle(.tertiary)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        .task(id: taskId) { await load() }
    }

    private var taskId: String {
        switch source {
        case nil: "none"
        case .data(let data): "data-\(data.count)-\(data.hashValue)"
        case .file(let url): "file-\(url.path)"
        }
    }

    private func load() async {
        guard let source else {
            image = nil
            return
        }
        let maxPixel = size * displayScale
        image = await Task.detached(priority: .userInitiated) {
            switch source {
            case .data(let data): ThumbnailDecoder.decode(data: data, maxPixel: maxPixel)
            case .file(let url): ThumbnailDecoder.decode(fileAt: url, maxPixel: maxPixel)
            }
        }.value
    }
}
