import SwiftUI

struct CameraScreen: View {
    @StateObject private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var focusMark: CGPoint?
    @State private var focusID = 0

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            viewfinder
            Spacer(minLength: 0)
            controls
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .task(id: scenePhase) {
            switch scenePhase {
            case .active: await model.activate()
            case .background: model.deactivate()
            default: break
            }
        }
        .alert("알림", isPresented: Binding(get: { model.message != nil },
                                          set: { if !$0 { model.message = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(model.message ?? "")
        }
    }

    private var viewfinder: some View {
        PreviewContainer(view: model.preview)
            .aspectRatio(3 / 4, contentMode: .fit)
            .opacity(model.isBusy ? 0.35 : 1)
            .animation(.easeOut(duration: 0.12), value: model.isBusy)
            .overlay { statusOverlay }
            .overlay {
                if let focusMark {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Palette.gold, lineWidth: 1.5)
                        .frame(width: 68, height: 68)
                        .position(focusMark)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                guard model.focus(at: location) else { return }
                focusMark = location
                focusID += 1
            }
            .task(id: focusID) {
                guard (try? await Task.sleep(for: .seconds(1.2))) != nil else { return }
                focusMark = nil
            }
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch model.status {
        case .starting:
            ProgressView().tint(Palette.gold)
        case .ready:
            EmptyView()
        case .denied:
            VStack(spacing: 16) {
                Text("카메라 권한이 필요합니다.")
                Button("설정 열기") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .buttonStyle(.borderedProminent)
                .tint(Palette.red)
            }
        case .unavailable:
            Text("카메라를 사용할 수 없습니다.\n실제 아이폰에서 실행해 주세요.")
                .multilineTextAlignment(.center)
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            lookPicker
            Button(action: model.toggleFraming) {
                Text(model.shot.framing.rawValue)
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Palette.gold)
                    .frame(minWidth: 72, minHeight: 44)
            }
            .accessibilityLabel("화면 비율 \(model.shot.framing.rawValue)")

            HStack {
                lastPhoto.frame(maxWidth: .infinity)
                shutter
                flipButton.frame(maxWidth: .infinity)
            }
        }
        .padding(.bottom, 24)
        .disabled(model.status != .ready)
    }

    private var lookPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Look.allCases) { look in
                    let selected = model.shot.look == look
                    Button { model.select(look) } label: {
                        Text(look.title)
                            .font(.footnote.weight(selected ? .bold : .regular))
                            .foregroundStyle(selected ? Palette.gold : .white.opacity(0.75))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 44)
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private var lastPhoto: some View {
        Group {
            if let thumbnail = model.thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFill()
            } else {
                Color.white.opacity(0.08)
            }
        }
        .frame(width: 52, height: 52)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .modifier(Upright(angle: model.iconAngle))
        .accessibilityLabel(model.thumbnail == nil ? "촬영한 사진 없음" : "마지막으로 저장한 사진")
    }

    private var shutter: some View {
        Button(action: model.shoot) {
            Circle()
                .fill(Palette.red)
                .frame(width: 64, height: 64)
                .padding(5)
                .overlay(Circle().stroke(Palette.gold, lineWidth: 3))
        }
        .disabled(model.isBusy)
        .accessibilityLabel("촬영")
    }

    private var flipButton: some View {
        Button(action: model.switchCamera) {
            Image(systemName: "arrow.triangle.2.circlepath.camera")
                .font(.title2)
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .modifier(Upright(angle: model.iconAngle))
        }
        .disabled(model.isBusy)
        .accessibilityLabel("전면·후면 카메라 전환")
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

private enum Palette {
    static let gold = Color(red: 0.93, green: 0.78, blue: 0.42)
    static let red = Color(red: 0.70, green: 0.11, blue: 0.11)
}
