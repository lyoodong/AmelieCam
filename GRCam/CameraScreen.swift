import SwiftUI

struct CameraScreen: View {
    @StateObject private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var focusMark: CGPoint?
    @State private var focusID = 0
    /// 촬영 화면을 누르고 있는 곳.
    @GestureState private var pressed: CGPoint? = nil
    /// 길게 눌러 이미 고정했으면 true. 손을 떼는 것을 짧게 누른 것으로 세지 않는다.
    @State private var didHold = false
    @State private var showsAlbum = false
    /// 버전을 고르는 중인 필름.
    @State private var choosing: Film?
    /// 찍은 사진 버튼의 띠가 돌기 시작한 때. 돌지 않으면 nil.
    @State private var ringStart: Date?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @AppStorage("showsGrid") private var showsGrid = true

    var body: some View {
        GeometryReader { safe in
            // 안쪽은 화면 전체를 쓰고, 바깥쪽에서는 안전 영역의 크기만 읽는다.
            GeometryReader { screen in
                // 앱은 세로 고정이고 촬영 화면만 가로로 그린다. 가로로 들었을 때 다이내믹 아일랜드가 왼쪽이다.
                let size = CGSize(width: screen.size.height, height: screen.size.width)
                let layout = CameraLayout(size: size, leading: safe.safeAreaInsets.top, aspect: Frame.aspect)
                ZStack {
                    BackdropView(backdrop: model.backdrop, photo: layout.photo)
                    viewfinder(layout)
                    ShotInfoLine(info: model.info, edge: .top)
                        .frame(width: layout.photo.width, height: CameraLayout.infoHeight)
                        .position(layout.topInfo)
                    ShotInfoLine(info: model.info, edge: .bottom)
                        .frame(width: layout.photo.width, height: CameraLayout.infoHeight)
                        .position(layout.bottomInfo)
                    printSwitch.position(layout.print)
                    ForEach(Film.allCases.indices, id: \.self) { index in
                        filmSwitch(Film.allCases[index]).position(layout.films[index])
                    }
                    sourceSwitch.position(layout.source)
                    focalSwitch.position(layout.focalSwitch)
                    gridToggle.position(layout.grid)
                    albumButton.position(layout.album)
                    flipButton.position(layout.flip)
                    hdfButton.position(layout.hdf)
                    grainSlider.position(layout.grain)
                    shutter.position(layout.shutter)
                    if let choosing {
                        VersionPanel(film: choosing, current: model.shot.film == choosing ? model.shot.version(of: choosing) : nil) {
                            model.select(version: $0, of: choosing)
                            self.choosing = nil
                        } close: {
                            self.choosing = nil
                        }
                        .transition(.opacity)
                    }
                    if let message = model.message {
                        MessagePanel(message: message) { model.message = nil }
                    }
                    if model.isPreparing { Splash().transition(.opacity) }
                }
                .frame(width: size.width, height: size.height)
                .rotationEffect(.degrees(90))
                .position(x: screen.size.width / 2, y: screen.size.height / 2)
                .animation(.easeOut(duration: 0.3), value: model.isPreparing)
                .animation(.easeOut(duration: 0.2), value: choosing)
            }
            .ignoresSafeArea()
        }
        .persistentSystemOverlays(.hidden) // 홈 막대가 화면을 가리지 않게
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
    }

    private var printSwitch: some View {
        SwitchRow(label: "인화지", isOn: model.shot.usesPrint, colors: (Accent.tail, Accent.head), knob: Color(white: 0.11),
                  height: CameraLayout.switchHeight, toggle: { model.togglePrint() }) {
            Text("인화지").font(.system(size: 12, weight: .medium)).padding(.leading, 14)
        }
        .disabled(model.status != .ready)
    }

    /// 이름을 누르면 버전을 고르고, 스위치로 켜고 끈다.
    private func filmSwitch(_ film: Film) -> some View {
        let version = "V\(model.shot.version(of: film) + 1)"
        return SwitchRow(label: film.name, isOn: model.shot.film == film, colors: film.accents, toggle: { model.toggle(film) }) {
            Button { choosing = film } label: {
                HStack(spacing: 3) {
                    Text(film.name).padding(.trailing, 3)
                    Text(version).opacity(0.7)
                    Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).opacity(0.7)
                }
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .fixedSize()
                .padding(.leading, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("\(film.name) 버전 선택")
            .accessibilityValue(version)
        }
        .disabled(model.status != .ready)
    }

    /// 하이라이트 확산 필터를 켜고 끈다. 촬영 화면에는 색만 입히므로 찍은 사진에서만 보인다.
    private var hdfButton: some View {
        Button { model.toggleHDF() } label: {
            RoundKey {
                Text("HDF")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(model.shot.usesHDF ? 1 : 0.4))
            }
        }
        .disabled(model.status != .ready)
        .accessibilityLabel("하이라이트 확산 필터")
        .accessibilityValue(model.shot.usesHDF ? "켬" : "끔")
    }

    /// 임시: RAW와 아이폰이 처리한 보통 사진(ORIGIN)을 비교한다.
    private var sourceSwitch: some View {
        Button { model.toggleRAW() } label: { SourceSwitch(usesRAW: model.shot.usesRAW) }
            .disabled(model.status != .ready)
            .accessibilityLabel("사진 원본")
            .accessibilityValue(model.shot.usesRAW ? "RAW" : "보통 사진")
    }

    private var grainSlider: some View {
        let grain = model.shot.grain, range = ShotSettings.grainRange
        return VStack(spacing: 4) {
            HStack {
                Text("입자")
                Spacer()
                Text("\(grain * 10)%")
            }
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.85))
            .accessibilityHidden(true)
            Slider(value: Binding(get: { Double(grain) }, set: { model.select(grain: Int($0.rounded())) }),
                   in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
                .tint(.white)
                .accessibilityLabel("입자")
                .accessibilityValue("\(grain * 10)%")
        }
        .frame(width: CameraLayout.panelWidth)
        .disabled(model.status != .ready)
    }

    private var focalSwitch: some View {
        Button {
            focusMark = nil
            model.select(model.shot.focal == .mm28 ? .mm40 : .mm28)
        } label: {
            FocalSwitch(focal: model.shot.focal)
        }
        .disabled(model.status != .ready)
        .accessibilityLabel("화각")
        .accessibilityValue("\(model.shot.focal.rawValue)밀리미터")
    }

    private func viewfinder(_ layout: CameraLayout) -> some View {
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
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    if model.isLocked { Notice(text: "초점·노출 고정") }
                    if model.showsSmudge { Notice(text: "렌즈를 닦아 주세요") }
                }
                .padding(.top, 12)
                .allowsHitTesting(false)
            }
            .animation(.easeOut(duration: 0.3), value: model.showsSmudge)
            .animation(.easeOut(duration: 0.2), value: model.isLocked)
            .frame(width: layout.photo.width, height: layout.photo.height)
            .background(.black) // 찍는 순간 배경색이 비치지 않게
            .clipShape(RoundedRectangle(cornerRadius: 2))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressed) { value, pressed, _ in pressed = Self.isStill(value) ? value.startLocation : nil }
                    .onEnded { value in
                        if !didHold, Self.isStill(value) { focus(at: value.startLocation, locks: false) }
                    }
            )
            .task(id: pressed) {
                didHold = false
                guard let pressed, (try? await Task.sleep(for: .seconds(0.5))) != nil else { return }
                didHold = true
                focus(at: pressed, locks: true)
            }
            .task(id: focusID) {
                guard (try? await Task.sleep(for: .seconds(1.2))) != nil else { return }
                withAnimation(.easeOut(duration: 0.2)) { focusMark = nil }
            }
            .position(x: layout.photo.midX, y: layout.photo.midY)
    }

    /// 손가락이 거의 움직이지 않았으면 true.
    private static func isStill(_ value: DragGesture.Value) -> Bool {
        abs(value.translation.width) < 12 && abs(value.translation.height) < 12
    }

    private func focus(at location: CGPoint, locks: Bool) {
        guard model.focus(at: location, locks: locks) else {
            focusMark = nil
            return
        }
        focusMark = location
        focusID += 1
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

    /// 마지막 사진을 보여 주고, 누르면 찍은 사진 목록을 연다. 사진을 처리하는 동안 둘레에 띠가 돈다.
    private var albumButton: some View {
        Button {
            guard !model.isBusy else { return } // 촬영이 끝나기 전에 카메라를 멈추지 않는다
            focusMark = nil
            model.deactivate() // 목록을 보는 동안 카메라를 쉬게 한다
            showsAlbum = true
        } label: {
            RoundKey {
                Group {
                    if let thumbnail = model.thumbnail {
                        Image(uiImage: thumbnail).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.12)
                    }
                }
                .frame(width: 36, height: 36)
                .clipShape(Circle())
            }
        }
        .disabled(model.photos.isEmpty)
        .accessibilityLabel("찍은 사진 보기")
        .accessibilityValue(model.isDeveloping ? "처리 중" : "")
        .overlay {
            TimelineView(.animation(paused: ringStart == nil)) { context in
                if let ringStart {
                    DevelopingRing(time: context.date.timeIntervalSince(ringStart))
                }
            }
            .allowsHitTesting(false)
        }
        .task(id: model.isDeveloping) {
            guard let start = ringStart else {
                if model.isDeveloping, !reducesMotion { ringStart = .now }
                return
            }
            guard !model.isDeveloping else { return } // 멈추기 전에 또 찍으면 이어서 돈다
            // 처리가 끝나면 돌던 바퀴만 마저 돌고 멈춘다.
            let turned = Date.now.timeIntervalSince(start).truncatingRemainder(dividingBy: DevelopingRing.duration)
            guard (try? await Task.sleep(for: .seconds(DevelopingRing.duration - turned))) != nil else { return }
            ringStart = nil
        }
    }

    /// 뒷면 카메라와 셀카를 오간다.
    private var flipButton: some View {
        Button {
            focusMark = nil
            model.flipCamera()
        } label: {
            RoundKey {
                Image(systemName: "camera.rotate")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.white)
            }
        }
        .disabled(model.status != .ready || model.isBusy)
        .accessibilityLabel("카메라 전환")
        .accessibilityValue(model.shot.isSelfie ? "앞면" : "뒷면")
    }

    private var gridToggle: some View {
        Button { showsGrid.toggle() } label: {
            RoundKey {
                Image(systemName: "squareshape.split.3x3")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white.opacity(showsGrid ? 1 : 0.4))
            }
        }
        .disabled(model.status != .ready)
        .accessibilityLabel("격자")
        .accessibilityValue(showsGrid ? "켬" : "끔")
    }

    private var shutter: some View {
        Button("촬영") { model.shoot() }
            .buttonStyle(ShutterStyle())
            .disabled(model.status != .ready || model.isBusy)
            .accessibilityLabel("촬영") // 버튼 모양이 글자를 그리지 않으므로 따로 알려 준다
    }
}

/// 촬영 화면 위쪽에 뜨는 짧은 알림.
private struct Notice: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.black.opacity(0.6), in: Capsule())
            .transition(.opacity)
    }
}

/// 화각 토글 스위치. 어디를 눌러도 다른 쪽으로 넘어간다.
private struct FocalSwitch: View {
    let focal: FocalLength

    var body: some View {
        HStack(spacing: 0) {
            ForEach(FocalLength.allCases) { option in
                Text("\(option.rawValue)mm")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(option == focal ? 1 : 0.5))
                    .frame(width: 70)
            }
        }
        .frame(width: CameraLayout.panelWidth, height: CameraLayout.switchHeight)
        .background {
            Capsule()
                .fill(.white.opacity(0.18))
                .frame(width: 70, height: 40)
                .offset(x: focal == .mm28 ? -35 : 35)
        }
        .background(.white.opacity(0.07), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1) }
        .contentShape(Capsule())
        .animation(.easeInOut(duration: 0.25), value: focal)
    }
}

/// 임시: RAW와 ORIGIN을 오가는 토글 스위치. 어디를 눌러도 다른 쪽으로 넘어간다.
private struct SourceSwitch: View {
    let usesRAW: Bool

    var body: some View {
        HStack(spacing: 0) {
            name("RAW", isOn: usesRAW)
            name("ORIGIN", isOn: !usesRAW)
        }
        .frame(width: CameraLayout.filmWidth, height: 40)
        .background {
            Capsule()
                .fill(.white.opacity(0.18))
                .frame(width: 56, height: 32)
                .offset(x: usesRAW ? -28.5 : 28.5)
        }
        .background(.white.opacity(0.07), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1) }
        .contentShape(Capsule())
        .animation(.easeInOut(duration: 0.25), value: usesRAW)
    }

    private func name(_ text: String, isOn: Bool) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(isOn ? 1 : 0.5))
            .frame(width: 57)
    }
}

/// 이름과 스위치가 든 줄. 인화지와 필름마다 하나씩 쓴다.
private struct SwitchRow<Name: View>: View {
    let label: String
    let isOn: Bool
    let colors: (tail: Color, head: Color)
    var knob = Color.white
    var height = CameraLayout.keySize
    let toggle: () -> Void
    @ViewBuilder let name: Name

    var body: some View {
        HStack(spacing: 0) {
            name
                .foregroundStyle(.white.opacity(isOn ? 1 : 0.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            Button(action: toggle) {
                Capsule()
                    .fill(track)
                    .frame(width: 36, height: 22)
                    .overlay(alignment: isOn ? .trailing : .leading) {
                        Circle()
                            .fill(isOn ? knob : Color.white.opacity(0.65))
                            .frame(width: 18, height: 18)
                            .padding(2)
                    }
                    .frame(width: 54, height: height) // 누르는 자리는 스위치보다 넓다
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(label)
            .accessibilityValue(isOn ? "켬" : "끔")
        }
        .frame(width: CameraLayout.filmWidth, height: height)
        .background(.white.opacity(0.07), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1).allowsHitTesting(false) }
        .animation(.easeInOut(duration: 0.2), value: isOn)
    }

    private var track: AnyShapeStyle {
        isOn ? AnyShapeStyle(LinearGradient(colors: [colors.tail, colors.head], startPoint: .leading, endPoint: .trailing))
            : AnyShapeStyle(Color.white.opacity(0.18))
    }
}

/// 옅은 테두리를 두른 작은 원 버튼 모양. 격자, 찍은 사진, HDF가 함께 쓴다.
private struct RoundKey<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(width: CameraLayout.keySize, height: CameraLayout.keySize)
            .background(.white.opacity(0.07), in: Circle())
            .overlay { Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1) }
            .contentShape(Circle())
    }
}

/// 은색으로 그린 얇은 링 셔터. 누르는 동안 안쪽이 살짝 밝아지고 작아진다.
private struct ShutterStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Circle()
            .fill(.white.opacity(configuration.isPressed ? 0.12 : 0))
            .strokeBorder(LinearGradient(colors: [Accent.tail, Accent.head],
                                         startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 2)
            .frame(width: CameraLayout.shutterSize, height: CameraLayout.shutterSize)
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 사진을 처리하는 동안 찍은 사진 버튼의 둘레를 도는 은색 띠.
/// 머리가 먼저 한 바퀴를 돌고, 꼬리가 뒤따라와 사라진다. 이를 되풀이한다.
private struct DevelopingRing: View {
    private static let width: CGFloat = 3
    static let duration = turn + tailDelay
    private static let turn = 0.6
    private static let tailDelay = 0.35
    /// 띠의 둥근 끝이 반대쪽 색으로 칠해지지 않게 두는 여유. 한 바퀴가 1이다.
    private static let cap = 0.016

    /// 돌기 시작한 뒤 지난 시간(초).
    let time: Double

    var body: some View {
        let turned = max(0, time).truncatingRemainder(dividingBy: Self.duration)
        let head = Self.eased(turned / Self.turn)
        let tail = Self.eased((turned - Self.tailDelay) / Self.turn)
        let arc = head - tail
        let colors = Gradient(stops: [
            Gradient.Stop(color: Accent.tail, location: Self.cap),
            Gradient.Stop(color: Accent.head, location: min(1, Self.cap + arc)),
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

/// 새로 깔거나 업데이트한 뒤 첫 실행에서 거리 모델을 준비하는 동안 촬영 화면을 덮는다.
private struct Splash: View {
    private static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? ""
    @State private var start = Date.now
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 24) {
                TimelineView(.animation(paused: reducesMotion)) { context in
                    DevelopingRing(time: context.date.timeIntervalSince(start))
                }
                .frame(width: 64, height: 64)
                Text(Self.name)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .tracking(2)
                    .foregroundStyle(.white.opacity(0.85))
                Text("뉴럴 엔진 준비 중 · 최대 1분")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Self.name) 준비 중, 최대 1분")
        .accessibilityAddTraits(.isModal)
        // 준비가 길면 그사이 화면이 저절로 꺼져 준비도 멈춘다.
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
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

/// 필름의 버전을 고르는 창. 시스템 창은 세로로 떠서 가로 화면에서는 옆으로 눕기 때문에 직접 그린다.
private struct VersionPanel: View {
    let film: Film
    /// 지금 입히는 버전. 이 필름이 꺼져 있으면 nil.
    let current: Int?
    let select: (Int) -> Void
    let close: () -> Void
    private static let fill = Color(white: 0.17)

    var body: some View {
        ZStack {
            Color.black.opacity(0.47)
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
            VStack(spacing: 8) {
                VStack(spacing: 0) {
                    Text("\(film.name) 버전")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(12)
                    LazyVGrid(columns: [GridItem(spacing: 0), GridItem(spacing: 0)], spacing: 0) {
                        ForEach(0..<film.versionCount, id: \.self) { version in
                            row(version == current ? "V\(version + 1) (사용 중)" : "V\(version + 1)") { select(version) }
                        }
                    }
                }
                .background(Self.fill, in: RoundedRectangle(cornerRadius: 14))
                row("취소", action: close)
                    .fontWeight(.semibold)
                    .background(Self.fill, in: RoundedRectangle(cornerRadius: 14))
            }
            .frame(width: 360)
        }
        .accessibilityAddTraits(.isModal)
    }

    private func row(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
    }
}

/// 촬영 화면 위에 가로로 뜨는 알림. 시스템 창은 세로로 떠서 가로 화면에서는 옆으로 눕기 때문에 직접 그린다.
private struct MessagePanel: View {
    let message: String
    let close: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.47)
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
            VStack(spacing: 0) {
                Text(message)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .padding(20)
                Divider()
                Button(action: close) {
                    Text("확인")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                }
            }
            .frame(width: 360)
            .background(Color(white: 0.17), in: RoundedRectangle(cornerRadius: 14))
        }
        .accessibilityAddTraits(.isModal)
    }
}
