import SwiftUI

struct CameraScreen: View {
    @StateObject private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var focusMark: CGPoint?
    @State private var focusID = 0
    @State private var showsAlbum = false
    @AppStorage("showsGrid") private var showsGrid = true

    /// 화면 높이에서 프리뷰가 차지하는 최대 비율. 너무 크면 구도를 한눈에 보기 어렵다.
    private static let viewfinderShare: CGFloat = 0.57

    var body: some View {
        GeometryReader { screen in
            let height = screen.size.height + screen.safeAreaInsets.top + screen.safeAreaInsets.bottom
            VStack(spacing: 0) {
                versionPicker
                    .padding(.bottom, 12)
                viewfinder
                    .frame(maxHeight: height * Self.viewfinderShare)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 20)
                ratioPicker
                    .padding(.vertical, 16)
                shutterRow
            }
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .background { BackdropView(backdrop: model.backdrop).ignoresSafeArea() }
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

    /// 필름 버전. 프리뷰를 보면서 바로 비교할 수 있게 프리뷰 위에 둔다.
    private var versionPicker: some View {
        CapsulePicker(options: Array(Film.luts.indices), selection: model.shot.version, width: 52,
                      title: { "V\($0 + 1)" }, label: { "필름 버전 \($0 + 1)" },
                      select: { model.select(version: $0) })
            .disabled(model.status != .ready)
    }

    private var ratioPicker: some View {
        CapsulePicker(options: FrameRatio.allCases, selection: model.shot.ratio, width: 64,
                      title: { $0.rawValue }, label: { "비율 \($0.rawValue)" },
                      select: { focusMark = nil; model.select($0) })
            .disabled(model.status != .ready)
    }

    private var viewfinder: some View {
        PreviewContainer(view: model.preview)
            .background(.white.opacity(0.06))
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
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .aspectRatio(model.shot.ratio.portraitAspect, contentMode: .fit)
            .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
            .animation(.easeInOut(duration: 0.25), value: model.shot.ratio)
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

    private var shutterRow: some View {
        ZStack {
            shutter
            HStack {
                albumButton
                Spacer()
                gridToggle
            }
        }
        .padding(.horizontal, 32)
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
                if let thumbnail = model.thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.18)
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
        Button(action: model.shoot) {
            RoundControl(size: 88, inset: 7) { Color.white }
        }
        .buttonStyle(ShutterStyle())
        .disabled(model.status != .ready || model.isBusy)
        .accessibilityLabel("촬영")
    }
}

/// 버튼 바탕색. 화면 아래쪽은 배경이 어두워 검은색 대신 옅은 흰색을 쓴다.
private let controlRim = Color.white.opacity(0.12)

/// 하나를 고르는 알약 모양 토글. 버전과 비율이 함께 쓴다.
private struct CapsulePicker<Option: Hashable>: View {
    let options: [Option]
    let selection: Option
    let width: CGFloat
    let title: (Option) -> String
    let label: (Option) -> String
    let select: (Option) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button { select(option) } label: {
                    Text(title(option))
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(selected ? 1 : 0.6))
                        .frame(width: width, height: 44)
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

private struct Upright: ViewModifier {
    let angle: Double
    func body(content: Content) -> some View {
        content
            .rotationEffect(.degrees(angle))
            .animation(.easeInOut(duration: 0.25), value: angle)
    }
}
