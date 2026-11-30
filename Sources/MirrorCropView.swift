import SwiftUI

struct MirrorCropView: View {
    let image: CGImage
    let onConfirm: (CGRect?) -> Void
    let onCancel: () -> Void
    @State private var selection: CGRect?

    private var previewSize: CGSize {
        let scale = min(690 / CGFloat(image.width), 425 / CGFloat(image.height))
        return CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("掲示板に映す範囲").font(.headline)
            Text("ドラッグで正方形の枠を作ると、その範囲を64 × 64ドットに拡大します。")
                .foregroundStyle(.secondary)
            HStack {
                Spacer(minLength: 0)
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: previewSize.width, height: previewSize.height)
                    .overlay {
                        if let selection {
                            Path { path in
                                path.addRect(CGRect(origin: .zero, size: previewSize))
                                path.addRect(selection)
                            }
                            .fill(.black.opacity(0.5), style: FillStyle(eoFill: true))
                            Path { $0.addRect(selection) }.stroke(.white, lineWidth: 2)
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                        selection = Self.square(from: drag.startLocation, to: drag.location, in: previewSize)
                    })
                    .clipped()
                    .accessibilityLabel("共有画面のプレビュー")
                Spacer(minLength: 0)
            }
            HStack {
                Button("キャンセル", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("画面全体に戻す") { selection = nil }
                    .disabled(selection == nil)
                Button(selection == nil ? "画面全体を映す" : "選んだ範囲を映す") {
                    onConfirm(selection.map { box in
                        CGRect(
                            x: box.minX / previewSize.width, y: box.minY / previewSize.height,
                            width: box.width / previewSize.width, height: box.height / previewSize.height
                        )
                    })
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(minWidth: 460)
    }

    static func square(from start: CGPoint, to end: CGPoint, in size: CGSize) -> CGRect? {
        let left = end.x < start.x
        let up = end.y < start.y
        let side = min(
            max(abs(end.x - start.x), abs(end.y - start.y)),
            left ? start.x : size.width - start.x,
            up ? start.y : size.height - start.y
        )
        guard side >= 4 else { return nil }
        return CGRect(x: start.x - (left ? side : 0), y: start.y - (up ? side : 0), width: side, height: side)
    }
}
