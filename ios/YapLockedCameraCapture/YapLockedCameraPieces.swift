import SwiftUI
import UIKit
import YapCore

// What the locked camera draws for itself. The rest of it is the app's own: the housings of the
// camera's themes and what they are made of are compiled into both.

/// The last photo or clip, as the housings have it. The app's own (`Yap/Views/YapCameraLastCapture`)
/// shows a moment of Yap's. There are none here, and nothing here could read one: it is the picture of
/// what was last taken since the iPhone was locked, and leads to those.
struct YapCameraLastCapture<Shape: InsettableShape>: View {
    let state: YapCameraDeckState
    let action: () -> Void
    let width: CGFloat
    let height: CGFloat
    let radius: CGFloat
    let shape: Shape
    /// How far past the picture a touch still counts, for one smaller than 44 points.
    var touchOutset = EdgeInsets()

    var body: some View {
        if let picture = state.sampleLast {
            Button(action: action) {
                Image(uiImage: picture)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipShape(shape)
                    .padding(touchOutset)
                    .contentShape(Rectangle())
            }
            .buttonStyle(YapDeckPressStyle())
            .padding(EdgeInsets(
                top: -touchOutset.top, leading: -touchOutset.leading, bottom: -touchOutset.bottom, trailing: -touchOutset.trailing))
            .accessibilityLabel("Last Capture")
            .accessibilityHint("Shows what you took since your iPhone was locked")
            .accessibilityIdentifier("locked_camera_last_capture")
        } else {
            shape
                .fill(state.deck.dark ? Color.white.opacity(0.05) : Color.black.opacity(0.06))
                .frame(width: width, height: height)
                .overlay(
                    Image(systemName: "photo")
                        .font(.system(size: min(width, height) * 0.3, weight: .medium))
                        .foregroundStyle(state.deck.engrave.opacity(0.7))
                )
                .accessibilityHidden(true)
        }
    }
}

/// The locked camera does not read Yap's live microphone meter.
struct YapCameraLevels<Content: View>: View {
    @ViewBuilder var content: ([Double]) -> Content

    var body: some View { content([]) }
}

/// Thirds of what is kept of the picture.
struct YapLockedCameraGrid: View {
    let ratio: YapCameraAspectRatio
    let viewport: YapFramelineViewport

    var body: some View {
        Canvas { context, size in
            let frame = ratio.frame(in: viewport).map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
                ?? CGRect(origin: .zero, size: size)
            var lines = Path()
            for third in 1..<3 {
                let x = frame.minX + frame.width * CGFloat(third) / 3, y = frame.minY + frame.height * CGFloat(third) / 3
                lines.addRect(CGRect(x: x, y: frame.minY, width: 0.75, height: frame.height))
                lines.addRect(CGRect(x: frame.minX, y: y, width: frame.width, height: 0.75))
            }
            context.fill(lines, with: .color(.white.opacity(0.42)))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - What Was Just Taken

/// The photos and clips taken since the iPhone was locked, and nothing else: they are read from the one
/// folder iOS lent for it. Any of them can be deleted here for good.
struct YapLockedCaptureReview: View {
    @ObservedObject var camera: YapLockedCamera
    let close: () -> Void

    @State private var shown: UUID?
    @State private var isAsking = false

    /// Newest first, as the thumbnail that led here is.
    private var files: [YapLockedCaptureFile] { camera.captures.reversed() }
    private var index: Int { files.firstIndex { $0.id == shown } ?? 0 }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: Binding(get: { shown ?? files.first?.id }, set: { shown = $0 })) {
                ForEach(files, id: \.id) { file in
                    YapLockedCapturePage(file: file, url: camera.url(of: file)).tag(Optional(file.id))
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            VStack {
                HStack {
                    key("xmark", action: close)
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier("locked_camera_review_close")
                    Spacer()
                    key("trash") { isAsking = true }
                        .accessibilityLabel("Delete")
                        .accessibilityIdentifier("locked_camera_review_delete")
                        // Out of the key itself.
                        .confirmationDialog("Delete This?", isPresented: $isAsking) {
                            Button("Delete", role: .destructive, action: delete)
                        } message: {
                            Text("It’s deleted for good.")
                        }
                }
                .overlay {
                    Text("\(index + 1) of \(files.count)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .accessibilityIdentifier("locked_camera_review_place")
                }
                Spacer()
                Text("In Yap after unlock")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.bottom, 12)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("locked_camera_review")
    }

    private func delete() {
        guard files.indices.contains(index) else { return }
        let file = files[index]
        let left = files.filter { $0 != file }
        // The one that takes its place, or the one before it at the end.
        shown = left.isEmpty ? nil : left[min(index, left.count - 1)].id
        camera.delete(file)
    }

    private func key(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 44, height: 44)
                .yapCameraGlass(in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(YapDeckPressStyle())
    }
}

/// One of them, cut to its shape as Yap will cut it. Decoded as it is turned to, and no larger than a
/// screen: this extension has little memory.
private struct YapLockedCapturePage: View {
    let file: YapLockedCaptureFile
    let url: URL

    @State private var picture: UIImage?
    @State private var hasFailed = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let picture {
                    let whole = picture.size
                    let kept = file.setup.ratio.crop(
                        photoWidth: Int(whole.width), photoHeight: Int(whole.height), viewport: file.setup.viewport
                    ).map { CGSize(width: $0.width, height: $0.height) } ?? whole
                    let scale = min(geo.size.width / kept.width, geo.size.height / kept.height)
                    Image(uiImage: picture)
                        .resizable()
                        .frame(width: whole.width * scale, height: whole.height * scale)
                        .frame(width: kept.width * scale, height: kept.height * scale)
                        .clipped()
                        .overlay {
                            if file.isClip {
                                Label("Clip", systemImage: "video.fill")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .frame(height: 32)
                                    .background(.black.opacity(0.55), in: Capsule())
                            }
                        }
                } else if hasFailed {
                    Image(systemName: "photo").font(.largeTitle).foregroundStyle(.white.opacity(0.4))
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .padding(.vertical, 64)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(file.isClip ? "Clip" : "Photo")
        .accessibilityValue(file.capturedAt.formatted(date: .omitted, time: .shortened))
        .task(id: file.id) {
            picture = await YapLockedCamera.picture(of: url, isClip: file.isClip, shortSide: 1_080)
            hasFailed = picture == nil
        }
        .onDisappear { picture = nil }
    }
}

// MARK: - Simulator Sample

#if DEBUG && targetEnvironment(simulator)
/// What the Simulator's camera looks at, and what its shutter takes.
enum YapLockedCameraSample {
    struct Scene: View {
        @State private var image: UIImage?

        var body: some View {
            Color.black
                .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
                .clipped()
                .task { image = UIImage(data: photo()) }
        }
    }

    static func photo() -> Data {
        let size = CGSize(width: 1_800, height: 2_400)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let colors = [UIColor(red: 0.97, green: 0.72, blue: 0.48, alpha: 1).cgColor, UIColor(red: 0.27, green: 0.31, blue: 0.52, alpha: 1).cgColor]
            if let sky = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(sky, start: CGPoint(x: 0, y: size.height * 0.7), end: .zero, options: [.drawsAfterEndLocation, .drawsBeforeStartLocation])
            }
            UIColor(red: 1, green: 0.93, blue: 0.8, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 1_050, y: 900, width: 300, height: 300))
            for (hill, shade) in [0.34, 0.24, 0.14].enumerated() {
                UIColor(red: shade * 0.9, green: shade, blue: shade * 1.5, alpha: 1).setFill()
                let path = UIBezierPath()
                path.move(to: CGPoint(x: 0, y: size.height))
                for step in 0...60 {
                    let x = CGFloat(step) / 60
                    path.addLine(to: CGPoint(x: x * size.width, y: size.height * (0.5 + CGFloat(hill) * 0.1 + 0.05 * sin(x * 8 + CGFloat(hill) * 2.2))))
                }
                path.addLine(to: CGPoint(x: size.width, y: size.height))
                path.close()
                path.fill()
            }
        }.jpegData(compressionQuality: 0.9) ?? Data()
    }
}
#endif
