import SwiftUI

struct CameraScreen: View {
    @StateObject private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var focusMark: CGPoint?
    @State private var focusID = 0
    @State private var showsAlbum = false
    @AppStorage("showsGrid") private var showsGrid = true

    var body: some View {
        VStack(spacing: 0) {
            viewfinder
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 20)
            controlRow
                .padding(.vertical, 16)
            shutterRow
        }
        .padding(.top, 8)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    /// 프리뷰와 셔터 사이의 촬영 설정.
    private var controlRow: some View {
        HStack(spacing: 56) {
            Button { showsGrid.toggle() } label: {
                Image(systemName: "squareshape.split.3x3")
                    .font(.system(size: 22))
                    .foregroundStyle(.white.opacity(showsGrid ? 1 : 0.45))
                    .modifier(Upright(angle: model.iconAngle))
                    .frame(width: 56, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("격자")
            .accessibilityValue(showsGrid ? "켬" : "끔")

            Button {
                focusMark = nil
                model.select(model.ratio == .fourThree ? .sixteenNine : .fourThree)
            } label: {
                Text(model.ratio.rawValue)
                    .font(.system(size: 19, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white)
                    .modifier(Upright(angle: model.iconAngle))
                    .frame(width: 56, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("화면 비율")
            .accessibilityValue(model.ratio.rawValue)
        }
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
            .aspectRatio(model.ratio.portraitAspect, contentMode: .fit)
            .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
            .animation(.easeInOut(duration: 0.25), value: model.ratio)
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
            albumButton.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 20)
    }

    /// 마지막 사진을 보여 주고, 누르면 찍은 사진 목록을 연다.
    private var albumButton: some View {
        Button {
            guard !model.isBusy else { return } // 촬영이 끝나기 전에 카메라를 멈추지 않는다
            focusMark = nil
            model.deactivate() // 목록을 보는 동안 카메라를 쉬게 한다
            showsAlbum = true
        } label: {
            Group {
                if let thumbnail = model.thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.12)
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .modifier(Upright(angle: model.iconAngle))
        }
        .disabled(model.photos.isEmpty)
        .accessibilityLabel("찍은 사진 보기")
    }

    private var shutter: some View {
        Button(action: model.shoot) {
            Circle().fill(.white).frame(width: 76, height: 76)
        }
        .buttonStyle(ShutterStyle())
        .disabled(model.status != .ready || model.isBusy)
        .accessibilityLabel("촬영")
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
