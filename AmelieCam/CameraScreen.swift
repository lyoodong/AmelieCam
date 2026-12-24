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

    private var viewfinder: some View {
        PreviewContainer(view: model.preview)
            .aspectRatio(2 / 3, contentMode: .fit)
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
            versionButton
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

    /// 지난 버전으로 찍는 중이면 금색으로 알린다.
    private var versionButton: some View {
        let version = model.shot.version
        return Button { showsVersions = true } label: {
            Text(version.isLatest ? "\(version.name) · 최신" : "\(version.name) · 지난 버전")
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundStyle(version.isLatest ? .white.opacity(0.75) : Palette.gold)
                .frame(minWidth: 72, minHeight: 44)
        }
        .accessibilityLabel("버전 기록, 현재 \(version.name)")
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
                            .foregroundStyle(Palette.gold)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(version.title).font(.subheadline.weight(.semibold))
                            Text(version.detail).font(.footnote).foregroundStyle(.secondary)
                            Text(version.date).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if version.id == selected {
                            Image(systemName: "checkmark").foregroundStyle(Palette.gold)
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

private enum Palette {
    static let gold = Color(red: 0.93, green: 0.78, blue: 0.42)
    static let red = Color(red: 0.70, green: 0.11, blue: 0.11)
}
