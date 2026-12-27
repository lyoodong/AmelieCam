import SwiftUI

/// 이 앱으로 찍은 사진 목록. 누르면 크게 보고 좌우로 넘긴다.
struct AlbumView: View {
    @ObservedObject var model: CameraModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                    ForEach(model.photos) { photo in
                        NavigationLink(value: photo) {
                            Color.white.opacity(0.06)
                                .aspectRatio(1, contentMode: .fit)
                                .overlay { StoredImage(photo: photo, longEdge: 480, contentMode: .fill) }
                                .clipped()
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("찍은 사진")
                    }
                }
            }
            .overlay {
                if model.photos.isEmpty {
                    Text("찍은 사진이 없습니다.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("찍은 사진")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("닫기") { dismiss() }
                }
            }
            .navigationDestination(for: SavedPhoto.self) { PhotoPager(model: model, first: $0) }
        }
        .tint(.white)
        .preferredColorScheme(.dark)
    }
}

private struct PhotoPager: View {
    @ObservedObject var model: CameraModel
    @State private var current: SavedPhoto.ID?
    @State private var asksRemoval = false
    @Environment(\.dismiss) private var dismiss

    init(model: CameraModel, first: SavedPhoto) {
        self.model = model
        _current = State(initialValue: first.id)
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                ForEach(model.photos) { photo in
                    StoredImage(photo: photo, longEdge: PhotoStore.longEdge, contentMode: .fit)
                        .containerRelativeFrame([.horizontal, .vertical])
                        .accessibilityLabel("찍은 사진")
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $current)
        .background(.black)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { asksRemoval = true } label: { Image(systemName: "trash") }
                    .accessibilityLabel("삭제")
            }
        }
        .confirmationDialog("이 앱의 목록에서만 지워지고, 사진 앱에 저장된 사진은 그대로 남습니다.",
                            isPresented: $asksRemoval, titleVisibility: .visible) {
            Button("목록에서 삭제", role: .destructive, action: removeCurrent)
        }
    }

    private func removeCurrent() {
        guard let index = model.photos.firstIndex(where: { $0.id == current }) else { return }
        let photo = model.photos[index]
        let neighbor = index + 1 < model.photos.count ? model.photos[index + 1] : (index > 0 ? model.photos[index - 1] : nil)
        guard model.remove(photo) else { return }
        if let neighbor { current = neighbor.id } else { dismiss() }
    }
}

/// 보일 때만 읽고, 화면 밖으로 나가면 메모리에서 내린다.
private struct StoredImage: View {
    let photo: SavedPhoto
    let longEdge: Int
    let contentMode: ContentMode
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.clear
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
            }
        }
        .task(id: photo.id) {
            let loaded = await Task.detached(priority: .userInitiated) { [photo, longEdge] in
                PhotoStore.image(for: photo, longEdge: longEdge)
            }.value
            if !Task.isCancelled { image = loaded }
        }
        .onDisappear { image = nil }
    }
}
