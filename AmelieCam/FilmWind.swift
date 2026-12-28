import SwiftUI

/// 필름 감기. 찍은 장면이 검은 프레임째 오른쪽으로 밀려나 찍은 사진 버튼에 들어가고, 다음 장면이 왼쪽에서 따라 들어온다.
/// 버튼에서는 필터 없는 어두운 사진으로 기다리다가, 처리가 끝나는 순간 왼쪽부터 필름 색이 입혀진다.
/// 값과 계산은 MockupFrame.html의 wind, windState와 같다. 시간은 초.
enum FilmWind {
    /// 다음 장면이 들어오는 시간, 찍은 장면이 버튼까지 가는 시간, 색이 입혀지는 시간.
    static let gate = 0.56
    static let fly = 0.62
    static let tint = 0.45
    /// 처리를 기다리는 사진의 밝기.
    static let dim = 0.5
    /// 버튼 속 사진의 지름.
    static let size: CGFloat = 48
    /// 앞뒤 장면 사이의 검은 틈.
    static let gap: CGFloat = 10

    static func eased(_ value: Double) -> Double {
        let x = min(1, max(0, value))
        return x * x * (3 - 2 * x)
    }

    static func mix(_ from: CGFloat, _ to: CGFloat, _ amount: Double) -> CGFloat {
        from + (to - from) * CGFloat(amount)
    }
}

/// 감는 중이거나 처리를 기다리는 사진. 찍은 순서대로 있다.
@MainActor
final class FilmRolls: ObservableObject {
    struct Roll: Identifiable {
        let id: UUID
        /// 셔터를 누른 순간의 프리뷰와 아이콘을 돌린 각도.
        let still: CGImage
        let angle: Double
        let start: Date
        /// 필터를 입힌 사진과 색이 입혀지기 시작하는 때. 아직 처리 중이면 nil.
        var film: UIImage?
        var tint: Date?
    }

    @Published private(set) var rolls: [Roll] = []

    func wind(_ id: UUID, still: CGImage, angle: Double) {
        rolls.append(Roll(id: id, still: still, angle: angle, start: .now))
    }

    /// 처리가 끝난 사진에 색을 입히고, 다 입히면 `land`를 부른다. 그런 사진이 없으면 바로 부른다.
    func finish(_ id: UUID, film: UIImage?, land: @escaping () -> Void) {
        guard let index = rolls.firstIndex(where: { $0.id == id }) else {
            land()
            return
        }
        let tint = max(Date.now, rolls[index].start.addingTimeInterval(FilmWind.fly))
        rolls[index].film = film
        rolls[index].tint = tint
        Task {
            try? await Task.sleep(for: .seconds(tint.timeIntervalSinceNow + FilmWind.tint))
            land()
            cancel(id)
        }
    }

    func cancel(_ id: UUID) {
        rolls.removeAll { $0.id == id }
    }

    /// 버튼에 마지막으로 들어간 사진.
    func landed(at date: Date) -> Roll? {
        rolls.last { date.timeIntervalSince($0.start) >= FilmWind.fly }
    }
}

/// 찍은 장면을 따라 왼쪽에서 들어오는 프리뷰.
struct WindGate<Content: View>: View {
    @ObservedObject var film: FilmRolls
    /// 검은 프레임의 폭.
    let width: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        TimelineView(.animation(paused: film.rolls.isEmpty)) { context in
            content.offset(x: offset(at: context.date))
        }
    }

    private func offset(at date: Date) -> CGFloat {
        guard let last = film.rolls.last else { return 0 }
        let next = FilmWind.eased(date.timeIntervalSince(last.start) / FilmWind.gate)
        return CGFloat(next - 1) * (width + FilmWind.gap)
    }
}

/// 버튼으로 옮겨 가는 사진 한 칸. 검은 프레임까지 함께 움직인다.
struct FilmWindView: View {
    @ObservedObject var film: FilmRolls
    let layout: CameraLayout

    var body: some View {
        if !film.rolls.isEmpty {
            TimelineView(.animation) { context in
                ZStack {
                    ForEach(film.rolls) { roll in
                        let progress = context.date.timeIntervalSince(roll.start) / FilmWind.fly
                        if progress < 1 { cell(roll.still, progress: progress) }
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }

    private func cell(_ still: CGImage, progress: Double) -> some View {
        let frame = layout.frame, photo = layout.photo, album = layout.album
        let light = 1 - (1 - FilmWind.dim) * FilmWind.eased((progress - 0.5) / 0.5)
        let shrink = FilmWind.eased((progress - 0.12) / 0.88)
        let scale = pow(FilmWind.size / photo.height, CGFloat(shrink))
        // 버튼에 닿을 때 가운데만 남은 원이 된다.
        let round = FilmWind.eased((progress - 0.4) / 0.6)
        let width = FilmWind.mix(frame.width, photo.height, round)
        let height = FilmWind.mix(frame.height, photo.height, round)
        let window = CGRect(x: (frame.width - width) / 2, y: (frame.height - height) / 2, width: width, height: height)
        let x = FilmWind.mix(photo.midX, album.x, FilmWind.eased(progress))
        let y = FilmWind.mix(photo.midY, album.y, FilmWind.eased((progress - 0.2) / 0.8))

        return Image(decorative: still, scale: 1)
            .resizable()
            .scaledToFill()
            .frame(width: photo.width, height: photo.height)
            .clipped()
            .opacity(light)
            .overlay { EdgeFade(depth: layout.soft) }
            .frame(width: frame.width, height: frame.height)
            .background(Color.black)
            .clipShape(Path(roundedRect: window, cornerRadius: photo.height / 2 * CGFloat(round),
                            style: .circular))
            .scaleEffect(scale)
            .position(x: x, y: y)
    }
}

/// 버튼에 들어와 처리를 기다리는 사진. 찍은 사진 버튼의 그림 위에 겹친다.
struct DevelopingPhoto: View {
    @ObservedObject var film: FilmRolls

    var body: some View {
        TimelineView(.animation(paused: film.rolls.isEmpty)) { context in
            if let roll = film.landed(at: context.date) {
                ZStack {
                    Color.black
                    square(Image(decorative: roll.still, scale: 1), zoom: 1)
                        .opacity(FilmWind.dim)
                        .rotationEffect(.degrees(-roll.angle)) // 버튼이 돌아가 있어도 화면에서 본 방향 그대로
                    if let photo = roll.film, let tint = roll.tint {
                        square(Image(uiImage: photo), zoom: CameraLayout.unframed)
                            .mask { wipe(context.date.timeIntervalSince(tint) / FilmWind.tint) }
                    }
                }
                .frame(width: FilmWind.size, height: FilmWind.size)
            }
        }
    }

    private func square(_ image: Image, zoom: CGFloat) -> some View {
        image.resizable().scaledToFill().scaleEffect(zoom)
            .frame(width: FilmWind.size, height: FilmWind.size)
            .clipped()
    }

    /// 왼쪽부터 드러나는 부드러운 경계.
    private func wipe(_ progress: Double) -> LinearGradient {
        let edge = CGFloat(min(1, max(0, progress))) * 1.5
        return LinearGradient(colors: [.black, .clear], startPoint: UnitPoint(x: edge - 0.5, y: 0.5),
                              endPoint: UnitPoint(x: edge, y: 0.5))
    }
}

/// 사진이 들어올 때 살짝 튀는 버튼.
struct WindTarget<Content: View>: View {
    @ObservedObject var film: FilmRolls
    @ViewBuilder let content: Content

    var body: some View {
        TimelineView(.animation(paused: film.rolls.isEmpty)) { context in
            content.scaleEffect(1 + bounce(at: context.date))
        }
    }

    private func bounce(at date: Date) -> CGFloat {
        guard let roll = film.landed(at: date) else { return 0 }
        let time = date.timeIntervalSince(roll.start) - FilmWind.fly
        return CGFloat(0.08 * exp(-time * 9) * sin(time * 22))
    }
}
