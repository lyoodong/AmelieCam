import SwiftUI

struct CameraScreen: View {
    @StateObject private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var focusMark: CGPoint?
    @State private var focusID = 0
    @State private var showsVersions = false

    var body: some View {
        VStack(spacing: 0) {
            ratioPicker
            viewfinder
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            lookTitle
            lookPicker
                .padding(.vertical, 12)
            shutterRow
        }
        .padding(.top, 8)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { BackdropView(backdrop: model.backdrop).ignoresSafeArea() }
        .task(id: scenePhase) {
            switch scenePhase {
            case .active: await model.activate()
            case .background: model.deactivate()
            default: break
            }
        }
        .sheet(isPresented: $showsVersions) {
            VersionList(selected: model.shot.version.id, select: { model.select($0) })
                .presentationDetents([.medium, .large])
                .presentationBackgroundInteraction(.enabled(upThrough: .medium)) // 프리뷰를 보며 비교한다
        }
        .alert("알림", isPresented: Binding(get: { model.message != nil },
                                          set: { if !$0 { model.message = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(model.message ?? "")
        }
    }

    private var ratioPicker: some View {
        HStack(spacing: 0) {
            ForEach(FrameRatio.allCases) { ratio in
                let selected = model.shot.ratio == ratio
                Button {
                    focusMark = nil
                    model.select(ratio)
                } label: {
                    Text(ratio.rawValue)
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(selected ? 1 : 0.6))
                        .frame(width: 64, height: 44)
                        .background { Capsule().fill(.white.opacity(selected ? 0.18 : 0)).padding(4) }
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("비율 \(ratio.rawValue)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .background(.black.opacity(0.25), in: Capsule())
        .disabled(model.status != .ready)
    }

    private var viewfinder: some View {
        PreviewContainer(view: model.preview)
            .background(.white.opacity(0.06))
            .opacity(model.isBusy ? 0.35 : 1)
            .animation(.easeOut(duration: 0.12), value: model.isBusy)
            .overlay { statusOverlay }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                if let focusMark {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(.white, lineWidth: 1.5)
                        .frame(width: 68, height: 68)
                        .position(focusMark)
                        .allowsHitTesting(false)
                }
            }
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
                focusMark = nil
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

    /// 곡 제목과 가수처럼, 고른 룩과 그 아래 버전.
    private var lookTitle: some View {
        let version = model.shot.version
        return VStack(alignment: .leading, spacing: 0) {
            Text(model.shot.look.title)
                .font(.title2.bold())
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Button { showsVersions = true } label: {
                Text(version.isLatest ? version.name : "\(version.name) · 지난 버전")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.vertical, 4)
                    .frame(minWidth: 44, alignment: .leading)
                    .contentShape(Rectangle().inset(by: -8))
            }
            .accessibilityLabel("버전 기록, 현재 \(version.name)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
    }

    private var lookPicker: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Look.allCases) { look in
                        let selected = model.shot.look == look
                        Button {
                            model.select(look)
                            withAnimation { proxy.scrollTo(look, anchor: .center) } // 고른 룩이 잘려 보이지 않게
                        } label: {
                            Text(look.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(selected ? Color.black : .white)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 36)
                                .background(.white.opacity(selected ? 1 : 0.12), in: Capsule())
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .disabled(model.status != .ready)
    }

    private var shutterRow: some View {
        ZStack {
            shutter
            lastPhoto.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 20)
        .disabled(model.status != .ready)
    }

    private var lastPhoto: some View {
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
        .accessibilityLabel(model.thumbnail == nil ? "촬영한 사진 없음" : "마지막으로 저장한 사진")
    }

    private var shutter: some View {
        Button(action: model.shoot) {
            Circle().fill(.white).frame(width: 76, height: 76)
        }
        .buttonStyle(ShutterStyle())
        .disabled(model.isBusy)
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

/// 변경 기록. 고르면 프리뷰와 촬영에 바로 적용된다.
private struct VersionList: View {
    let selected: Int
    let select: (LookVersion) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(LookVersion.all) { version in
                Button { select(version) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(version.name)
                            .font(.headline.monospacedDigit())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(version.title).font(.subheadline.weight(.semibold))
                            Text(version.detail).font(.footnote).foregroundStyle(.secondary)
                            Text(version.date).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if version.id == selected {
                            Image(systemName: "checkmark")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(version.id == selected ? .isSelected : [])
            }
            .navigationTitle("버전 기록")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("닫기") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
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
