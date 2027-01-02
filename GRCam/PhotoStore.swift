import ImageIO
import UIKit
import UniformTypeIdentifiers

struct SavedPhoto: Identifiable, Hashable {
    let url: URL
    var id: URL { url }
}

/// 앱 안에서 보는 사진. 원본은 사진 앱에 저장하고 여기에는 화면 크기로 줄인 사본만 둔다.
/// 사진 앱을 읽을 권한을 따로 묻지 않기 위해서다.
enum PhotoStore {
    enum StoreError: Error { case encoding }

    static let longEdge = 2048
    private static let folder = URL.applicationSupportDirectory.appending(path: "Photos", directoryHint: .isDirectory)

    /// 최신순.
    static func all() -> [SavedPhoto] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "jpg" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .map { SavedPhoto(url: $0) }
    }

    static func add(_ image: CGImage) throws -> SavedPhoto {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var directory = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true // 원본이 사진 앱에 있으므로 백업하지 않는다
        try? directory.setResourceValues(values)

        // 이름순이 곧 촬영순이 되도록 자릿수를 맞춘다.
        let name = String(format: "%015.0f.jpg", Date().timeIntervalSince1970 * 1000)
        let output = NSMutableData()
        guard let image = shrink(image),
              let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw StoreError.encoding
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw StoreError.encoding }
        let photo = SavedPhoto(url: folder.appending(path: name))
        try (output as Data).write(to: photo.url, options: .atomic)
        return photo
    }

    static func remove(_ photo: SavedPhoto) throws {
        try FileManager.default.removeItem(at: photo.url)
    }

    static func image(for photo: SavedPhoto, longEdge: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(photo.url as CFURL, nil),
              let image = thumbnail(of: source, longEdge: longEdge) else { return nil }
        return UIImage(cgImage: image)
    }

    /// 긴 변이 `longEdge`를 넘지 않게 줄인다.
    private static func shrink(_ image: CGImage) -> CGImage? {
        let scale = min(1, CGFloat(longEdge) / CGFloat(max(image.width, image.height)))
        let size = CGSize(width: (CGFloat(image.width) * scale).rounded(), height: (CGFloat(image.height) * scale).rounded())
        guard let canvas = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                     space: Pixels.colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        canvas.interpolationQuality = .high
        canvas.draw(image, in: CGRect(origin: .zero, size: size))
        return canvas.makeImage()
    }

    private static func thumbnail(of source: CGImageSource, longEdge: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longEdge
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
