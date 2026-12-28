import SwiftUI

/// 물방울에 비치는 그림.
struct DropImages {
    private static let side = 144 // 지름 48pt의 3배
    private static let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!

    let plain: Pixels
    /// 프리뷰 오른쪽 끝의 1/8. 프리뷰와 방울이 이어진 부분을 이 색으로 칠한다.
    let strip: Pixels
    /// 필터를 입힌 사진. 처리가 끝나기 전에는 `plain`과 같다.
    var film: Pixels

    /// `still`은 셔터를 누른 순간의 프리뷰.
    init?(still: CGImage) {
        let width: CGFloat = 128, height: CGFloat = 640
        let edge = CGRect(x: width / 2 - width * 8, y: -height / 2, width: width * 8, height: height)
        guard let plain = Self.square(still, zoom: 1, turned: 0),
              let strip = Self.draw(still, in: edge, turned: 0, width: Int(width), height: Int(height)) else { return nil }
        self.plain = plain
        self.strip = strip
        film = plain
    }

    /// 저장한 사진에서 프레임을 뺀 그림. `angle`은 찍은 사진 버튼을 돌리는 각도와 같다.
    static func film(_ photo: CGImage, turned angle: Double) -> Pixels? {
        square(photo, zoom: CameraLayout.unframed, turned: angle)
    }

    private static func square(_ image: CGImage, zoom: CGFloat, turned angle: Double) -> Pixels? {
        let scale = CGFloat(side) / CGFloat(min(image.width, image.height)) * zoom
        let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
        return draw(image, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height),
                    turned: angle, width: side, height: side)
    }

    /// `area`는 그림 중심이 원점인 좌표, `angle`은 시계 방향 각도.
    private static func draw(_ image: CGImage, in area: CGRect, turned angle: Double,
                             width: Int, height: Int) -> Pixels? {
        var pixels = Pixels(width: width, height: height)
        let drawn = pixels.data.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
            context.rotate(by: CGFloat(-angle * Double.pi / 180)) // Core Graphics는 y축이 위를 향한다
            context.draw(image, in: area)
            return true
        }
        return drawn ? pixels : nil
    }
}

/// 처리 중인 사진의 물방울. 사진이 겹치면 앞의 방울이 버튼에 들어간 뒤 다음 방울이 맺힌다.
@MainActor
final class PhotoDrops: ObservableObject {
    struct Drop {
        let id: UUID
        var images: DropImages
        /// 맺히기 시작한 때.
        var start: Date
        /// 떨어지기 시작하는 때. 아직 처리 중이면 nil.
        var fall: Date?
        /// 처리가 끝났으면 버튼에 닿을 때 할 일.
        var land: (() -> Void)?
    }

    @Published private(set) var current: Drop?
    private var waiting: [Drop] = []

    func hang(_ id: UUID, images: DropImages) {
        let drop = Drop(id: id, images: images, start: .now)
        if current == nil { current = drop } else { waiting.append(drop) }
    }

    /// 처리가 끝난 사진의 방울을 떨어뜨리고, 버튼에 닿으면 `land`를 부른다. 그런 방울이 없으면 바로 부른다.
    func release(_ id: UUID, film: Pixels?, land: @escaping () -> Void) {
        if current?.id == id {
            if let film { current?.images.film = film }
            current?.land = land
            fall()
        } else if let index = waiting.firstIndex(where: { $0.id == id }) {
            if let film { waiting[index].images.film = film }
            waiting[index].land = land
        } else {
            land()
        }
    }

    /// 처리하지 못한 사진의 방울을 없앤다.
    func cancel(_ id: UUID) {
        waiting.removeAll { $0.id == id }
        if current?.id == id { next() }
    }

    func motion(at date: Date, in layout: pd_layout) -> pd_motion? {
        guard let current else { return nil }
        let hung = max(0, date.timeIntervalSince(current.start))
        guard let fall = current.fall, date >= fall else { return pd_move(layout, hung, -1) }
        return pd_move(layout, hung, date.timeIntervalSince(fall))
    }

    private func fall() {
        guard let drop = current, let land = drop.land else { return }
        let fall = max(Date.now, drop.start.addingTimeInterval(PD_LEAST))
        current?.fall = fall
        Task {
            try? await Task.sleep(for: .seconds(fall.timeIntervalSinceNow + PD_FLY))
            land()
            try? await Task.sleep(for: .seconds(PD_SETTLE))
            next()
        }
    }

    private func next() {
        current = waiting.isEmpty ? nil : waiting.removeFirst()
        current?.start = .now
        fall()
    }
}

struct PhotoDropView: View {
    @ObservedObject var drops: PhotoDrops
    let layout: CameraLayout
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let drop = drops.current {
            TimelineView(.animation) { context in
                if let motion = drops.motion(at: context.date, in: layout.drop),
                   let image = picture(of: drop.images, motion: motion) {
                    Image(decorative: image, scale: displayScale)
                }
            }
            .frame(width: layout.dropArea.width, height: layout.dropArea.height, alignment: .topLeading)
            .position(x: layout.dropArea.midX, y: layout.dropArea.midY)
            .allowsHitTesting(false)
        }
    }

    private func picture(of images: DropImages, motion: pd_motion) -> CGImage? {
        let area = layout.dropArea, place = layout.drop, scale = Float(displayScale)
        var result = Pixels(width: Int(area.width * displayScale), height: Int(area.height * displayScale))
        let width = Int32(result.width), rows = result.height, band = 16
        images.plain.data.withUnsafeBytes { (plain: UnsafeRawBufferPointer) in
            images.film.data.withUnsafeBytes { (film: UnsafeRawBufferPointer) in
                images.strip.data.withUnsafeBytes { (strip: UnsafeRawBufferPointer) in
                    result.data.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                        let source = pd_images(plain: plain.bindMemory(to: UInt8.self).baseAddress,
                                               film: film.bindMemory(to: UInt8.self).baseAddress,
                                               strip: strip.bindMemory(to: UInt8.self).baseAddress,
                                               side: Int32(images.plain.width),
                                               strip_width: Int32(images.strip.width),
                                               strip_height: Int32(images.strip.height))
                        let pixels = output.bindMemory(to: UInt8.self).baseAddress
                        DispatchQueue.concurrentPerform(iterations: (rows + band - 1) / band) { index in
                            pd_draw(place, motion, source, Float(area.minX), Float(area.minY), scale, width,
                                    Int32(index * band), Int32(min(rows, (index + 1) * band)), pixels)
                        }
                    }
                }
            }
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        return result.makeImage(colorSpace: colorSpace, alpha: .premultipliedLast)
    }
}

/// 방울이 들어올 때 함께 출렁이는 버튼.
struct DropTarget<Content: View>: View {
    @ObservedObject var drops: PhotoDrops
    let layout: CameraLayout
    @ViewBuilder let content: Content

    var body: some View {
        TimelineView(.animation(paused: drops.current == nil)) { context in
            content.scaleEffect(1 + CGFloat(drops.motion(at: context.date, in: layout.drop)?.bounce ?? 0))
        }
    }
}
