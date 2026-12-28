import SwiftUI

struct CameraScreen: View {
    @StateObject private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var focusMark: CGPoint?
    @State private var focusID = 0
    @State private var showsAlbum = false
    @State private var showsVersions = false
    /// 셔터 링이 돌기 시작한 때. 돌지 않으면 nil.
    @State private var ringStart: Date?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @AppStorage("showsGrid") private var showsGrid = true

    var body: some View {
        GeometryReader { safe in
            // 안쪽은 화면 전체를 쓰고, 바깥쪽에서는 안전 영역의 크기만 읽는다.
            GeometryReader { screen in
                let layout = CameraLayout(size: screen.size, leading: safe.safeAreaInsets.leading,
                                          aspect: model.shot.ratio.aspect)
                ZStack {
                    BackdropView(backdrop: model.backdrop, framed: layout.frame)
                    Color.black
                        .frame(width: layout.frame.width, height: layout.frame.height)
                        .position(x: layout.frame.midX, y: layout.frame.midY)
                        .animation(.easeInOut(duration: 0.25), value: model.shot.ratio)
                    viewfinder(layout)
                    DropTarget(drops: model.drops, layout: layout) {
                        WindTarget(film: model.film) { albumButton }
                    }
                    .position(layout.album)
                    // 옮겨 가는 사진은 찍은 사진 버튼 위, 나머지 버튼 아래로 지나간다.
                    FilmWindView(film: model.film, layout: layout)
                    ratioPicker.position(layout.ratioPicker)
                    gridToggle.position(layout.grid)
                    shutter.position(layout.shutter)
                    PhotoDropView(drops: model.drops, layout: layout)
                    versionButton.position(layout.version)
                    motionButton.position(layout.motion)
                }
            }
            .ignoresSafeArea()
        }
        .persistentSystemOverlays(.hidden) // 홈 막대가 프레임을 가리지 않게
        .task(id: scenePhase) {
            switch scenePhase {
            case .active: if !showsAlbum { await model.activate() }
            case .background: model.deactivate()
            default: break
            }
        }
        .fullScreenCover(isPresented: $showsAlbum, onDismiss: { Task { await model.activate() } }) {
            AlbumView(model: model)
        }
        .alert("알림", isPresented: Binding(get: { model.message != nil },
                                          set: { if !$0 { model.message = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(model.message ?? "")
        }
    }

    /// 임시: 필름 버전을 고르는 버튼. 배치를 건드리지 않게 격자 버튼 옆 구석에 둔다.
    private var versionButton: some View {
        Button { showsVersions = true } label: {
            cornerLabel("V\(model.shot.version + 1)")
        }
        .disabled(model.status != .ready)
        .accessibilityLabel("필름 버전 \(model.shot.version + 1)")
        .confirmationDialog("필름 버전", isPresented: $showsVersions, titleVisibility: .visible) {
            ForEach(Film.luts.indices, id: \.self) { version in
                Button(version == model.shot.version ? "V\(version + 1) (사용 중)" : "V\(version + 1)") {
                    model.select(version: version)
                }
            }
            Button("취소", role: .cancel) {}
        }
    }

    /// 임시: 촬영한 사진이 버튼으로 가는 동작을 고르는 버튼. 누를 때마다 물방울과 필름 감기가 바뀐다.
    private var motionButton: some View {
        Button { model.switchMotion() } label: {
            cornerLabel(model.shot.motion.name)
        }
        .disabled(model.status != .ready)
        .accessibilityLabel("촬영 후 동작")
        .accessibilityValue(model.shot.motion.name)
    }

    /// 구석에 두는 임시 버튼의 모양.
    private func cornerLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white.opacity(0.6))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(width: 44, height: 20)
            .background(controlRim, in: Capsule())
            .frame(width: 56, height: 44)
            .contentShape(Rectangle())
    }

    private var ratioPicker: some View {
        CapsulePicker(options: FrameRatio.allCases, selection: model.shot.ratio,
                      title: { $0.rawValue }, label: { "비율 \($0.rawValue)" },
                      select: { focusMark = nil; model.select($0) })
            .disabled(model.status != .ready)
    }

    private func viewfinder(_ layout: CameraLayout) -> some View {
        WindGate(film: model.film, width: layout.frame.width) {
            PreviewContainer(view: model.preview)
                .opacity(model.isBusy ? 0.35 : 1)
                .animation(.easeOut(duration: 0.12), value: model.isBusy)
                .overlay {
                    if showsGrid, model.status == .ready {
                        ThirdsGrid()
                            .stroke(.white.opacity(0.4), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                }
        }
        .overlay { EdgeFade(depth: layout.soft) }
        .overlay { statusOverlay }
        .overlay {
            if let focusMark {
                GeometryReader { area in
                    FocusBox()
                        .id(focusID) // 다시 누르면 애니메이션도 처음부터
                        .position(FocusBox.center(for: focusMark, in: area.size))
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .frame(width: layout.photo.width, height: layout.photo.height)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture { location in
            guard model.focus(at: location) else { return }
            focusMark = location
            focusID += 1
        }
        .task(id: focusID) {
            guard (try? await Task.sleep(for: .seconds(1.2))) != nil else { return }
            withAnimation(.easeOut(duration: 0.2)) { focusMark = nil }
        }
        .position(x: layout.photo.midX, y: layout.photo.midY)
        .animation(.easeInOut(duration: 0.25), value: model.shot.ratio)
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch model.status {
        case .starting:
            ProgressView().tint(.white)
        case .ready:
            EmptyView()
        case .denied:
            VStack(spacing: 16) {
                Text("카메라 권한이 필요합니다.")
                Button("설정 열기") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .foregroundStyle(.black)
                .buttonStyle(.borderedProminent)
                .tint(.white)
            }
        case .unavailable:
            Text("카메라를 사용할 수 없습니다.\n실제 아이폰에서 실행해 주세요.")
                .multilineTextAlignment(.center)
        }
    }

    /// 마지막 사진을 보여 주고, 누르면 찍은 사진 목록을 연다.
    private var albumButton: some View {
        Button {
            guard !model.isBusy else { return } // 촬영이 끝나기 전에 카메라를 멈추지 않는다
            focusMark = nil
            model.deactivate() // 목록을 보는 동안 카메라를 쉬게 한다
            showsAlbum = true
        } label: {
            RoundControl(size: 56) {
                ZStack {
                    if let thumbnail = model.thumbnail {
                        Image(uiImage: thumbnail).resizable().scaledToFill().scaleEffect(CameraLayout.unframed)
                    } else {
                        Color.white.opacity(0.18)
                    }
                    DevelopingPhoto(film: model.film)
                }
            }
            .modifier(Upright(angle: model.iconAngle))
        }
        .disabled(model.photos.isEmpty)
        .accessibilityLabel("찍은 사진 보기")
    }

    private var gridToggle: some View {
        Button { showsGrid.toggle() } label: {
            RoundControl(size: 56) {
                ZStack {
                    Color.white.opacity(showsGrid ? 0.18 : 0)
                    Image(systemName: "squareshape.split.3x3")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.white.opacity(showsGrid ? 1 : 0.6))
                }
            }
        }
        .disabled(model.status != .ready)
        .accessibilityLabel("격자")
        .accessibilityValue(showsGrid ? "켬" : "끔")
    }

    private var shutter: some View {
        Button {
            if !reducesMotion { ringStart = .now }
            model.shoot()
        } label: {
            RoundControl(size: 88, inset: ShutterRing.width) { Color.white }
                .overlay {
                    TimelineView(.animation(paused: ringStart == nil)) { context in
                        if let ringStart {
                            ShutterRing(time: context.date.timeIntervalSince(ringStart))
                        }
                    }
                }
        }
        .task(id: ringStart) {
            guard ringStart != nil, (try? await Task.sleep(for: .seconds(ShutterRing.duration))) != nil else { return }
            ringStart = nil
        }
        .buttonStyle(ShutterStyle())
        .disabled(model.status != .ready || model.isBusy)
        .accessibilityLabel("촬영")
    }
}

/// 버튼 바탕색. 화면 오른쪽은 배경이 어두워 검은색 대신 옅은 흰색을 쓴다.
private let controlRim = Color.white.opacity(0.12)

/// 하나를 고르는 세로 알약 모양 토글.
private struct CapsulePicker<Option: Hashable>: View {
    let options: [Option]
    let selection: Option
    let title: (Option) -> String
    let label: (Option) -> String
    let select: (Option) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button { select(option) } label: {
                    Text(title(option))
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(selected ? 1 : 0.6))
                        .frame(width: 44, height: 64)
                        .background { Capsule().fill(.white.opacity(selected ? 0.18 : 0)).padding(4) }
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(label(option))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .background(controlRim, in: Capsule())
    }
}

/// 옅은 원 안에 한 겹 작은 원이 들어간 버튼 모양. 찍은 사진, 셔터, 격자가 함께 쓴다.
private struct RoundControl<Content: View>: View {
    let size: CGFloat
    var inset: CGFloat = 4
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(width: size - inset * 2, height: size - inset * 2)
            .clipShape(Circle())
            .padding(inset)
            .background(controlRim, in: Circle())
            .contentShape(Circle())
    }
}

private struct ShutterStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 촬영하면 셔터 둘레를 한 바퀴 도는 상징색 띠.
/// 머리가 먼저 한 바퀴를 돌고, 꼬리가 뒤따라와 사라진다.
private struct ShutterRing: View {
    static let width: CGFloat = 7
    static let duration = turn + tailDelay
    private static let turn = 0.6
    private static let tailDelay = 0.35
    /// 띠의 둥근 끝이 반대쪽 색으로 칠해지지 않게 두는 여유. 한 바퀴가 1이다.
    private static let cap = 0.016

    /// 셔터를 누른 뒤 지난 시간(초).
    let time: Double

    var body: some View {
        let head = Self.eased(time / Self.turn)
        let tail = Self.eased((time - Self.tailDelay) / Self.turn)
        let arc = head - tail
        let colors = Gradient(stops: [
            Gradient.Stop(color: Film.accents.tail, location: Self.cap),
            Gradient.Stop(color: Film.accents.head, location: min(1, Self.cap + arc)),
        ])
        Circle()
            .inset(by: Self.width / 2)
            .trim(from: 0, to: arc)
            .stroke(AngularGradient(gradient: colors, center: .center, angle: .degrees(-360 * Self.cap)),
                    style: StrokeStyle(lineWidth: Self.width, lineCap: .round))
            .rotationEffect(.degrees(360 * tail - 90)) // 12시에서 출발
            .opacity(min(1, arc / 0.056)) // 짧을 때 점으로 튀지 않게
    }

    private static func eased(_ value: Double) -> Double {
        let x = min(1, max(0, value))
        return x * x * (3 - 2 * x)
    }
}

/// 초점을 맞춘 곳. 크게 나타났다가 제 크기로 줄어든다.
private struct FocusBox: View {
    private static let side: CGFloat = 72
    @State private var isSettled = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    /// 가장자리를 눌러도 박스가 프리뷰 밖으로 나가지 않는 중심. 초점은 누른 곳에 그대로 맞춘다.
    static func center(for point: CGPoint, in size: CGSize) -> CGPoint {
        let inset = side / 2 + 8
        return CGPoint(x: min(max(point.x, inset), max(inset, size.width - inset)),
                       y: min(max(point.y, inset), max(inset, size.height - inset)))
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(.white, lineWidth: 1.5)
            .frame(width: Self.side, height: Self.side)
            .shadow(color: .black.opacity(0.4), radius: 2) // 밝은 곳에서도 보이게
            .scaleEffect(isSettled || reducesMotion ? 1 : 1.5)
            .opacity(isSettled ? 1 : 0)
            .onAppear {
                withAnimation(.easeOut(duration: 0.25)) { isSettled = true }
            }
    }
}

/// 프리뷰의 위아래 끝이 검은 프레임으로 부드럽게 사라지게 한다. 저장하는 사진도 같다.
struct EdgeFade: View {
    let depth: CGFloat

    private static let stops = (0...8).map { step -> Gradient.Stop in
        let t = Double(step) / 8
        return Gradient.Stop(color: .black.opacity(1 - t * t * (3 - 2 * t)), location: CGFloat(t))
    }

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(stops: Self.stops, startPoint: .top, endPoint: .bottom).frame(height: depth)
            Spacer(minLength: 0)
            LinearGradient(stops: Self.stops, startPoint: .bottom, endPoint: .top).frame(height: depth)
        }
        .allowsHitTesting(false)
    }
}

/// 화면을 가로세로 3등분하는 선.
private struct ThirdsGrid: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            for step in 1...2 {
                let x = rect.minX + rect.width * CGFloat(step) / 3
                let y = rect.minY + rect.height * CGFloat(step) / 3
                path.move(to: CGPoint(x: x, y: rect.minY))
                path.addLine(to: CGPoint(x: x, y: rect.maxY))
                path.move(to: CGPoint(x: rect.minX, y: y))
                path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
        }
    }
}

private struct Upright: ViewModifier {
    let angle: Double
    func body(content: Content) -> some View {
        content
            .rotationEffect(.degrees(angle))
            .animation(.easeInOut(duration: 0.25), value: angle)
    }
}
