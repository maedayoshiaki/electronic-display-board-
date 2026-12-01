import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct EditorApp: App {
    var body: some Scene {
        Window("電光掲示板エディタ", id: "editor") {
            EditorView()
                .frame(minWidth: 760, minHeight: 650)
        }
        .defaultSize(width: 1030, height: 780)
        .windowResizability(.contentMinSize)
    }
}

@Observable
final class EditorState {
    enum Tool: String, CaseIterable {
        case pen = "ペン"
        case eraser = "消しゴム"
    }

    private struct Snapshot {
        var project: AnimationProject
        var selection: Int
    }

    private(set) var project = AnimationProject(grid: .experiment())
    private(set) var selection = 0
    private(set) var stamp: DotGrid?
    private var past: [Snapshot] = []
    private var future: [Snapshot] = []
    private var strokeStart: DotGrid?
    private var lastCell: Cell?
    var tool: Tool = .pen
    var color = DotGrid.amber
    var brushSize = 1
    var message: String?
    var problem: String?
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var grid: DotGrid { project.frames[selection].grid }
    var milliseconds: Int { project.frames[selection].milliseconds }
    var canAddFrame: Bool { project.frames.count < AnimationProject.maxFrames }
    var imagePlacement: ImagePlacement? { project.frames[selection].image?.placement }
    var faceZoom: Int? { project.frames[selection].face?.zoomPercent }
    var faceFrameCount: Int { project.frames.lazy.filter { $0.face != nil }.count }

    func select(_ tool: Tool) {
        stamp = nil
        self.tool = tool
    }

    func replace(_ next: DotGrid) {
        stamp = nil
        guard next != grid || imagePlacement != nil || faceZoom != nil else { return }
        remember(snapshot)
        project.frames[selection] = AnimationFrame(grid: next, milliseconds: milliseconds)
    }

    func insertImage(_ source: DotGrid, replacingAllFrames: Bool) throws {
        var next = AnimationFrame(grid: grid, milliseconds: replacingAllFrames ? 500 : milliseconds)
        try next.placeImage(source)
        if replacingAllFrames {
            load(try AnimationProject(frames: [next]))
        } else {
            remember(snapshot)
            stamp = nil
            project.frames[selection] = next
        }
    }

    func adjustImage(_ placement: ImagePlacement) {
        guard let current = imagePlacement, placement != current, placement.isValid else { return }
        do {
            var frame = project.frames[selection]
            try frame.adjustImage(placement)
            remember(snapshot)
            stamp = nil
            project.frames[selection] = frame
        } catch {
            problem = error.localizedDescription
        }
    }

    func adjustFaces(zoomPercent: Int, all: Bool) {
        guard FrameFace.zoomRange.contains(zoomPercent) else { return }
        finishStroke()
        let indices = project.frames.indices.filter { index in
            (all || index == selection) && project.frames[index].face.map { $0.zoomPercent != zoomPercent } == true
        }
        guard !indices.isEmpty else { return }
        do {
            var next = project
            for index in indices {
                try next.frames[index].adjustFace(zoomPercent: zoomPercent)
            }
            remember(snapshot)
            stamp = nil
            project = next
            message = "顔の倍率を \(zoomPercent)% に変更しました"
        } catch {
            problem = error.localizedDescription
        }
    }

    func load(_ next: AnimationProject) {
        stamp = nil
        remember(snapshot)
        project = next
        selection = 0
    }

    func resize(width: Int, height: Int) {
        guard grid.width != width || grid.height != height else { return }
        do {
            var resized = project
            for index in resized.frames.indices {
                try resized.frames[index].resize(width: width, height: height)
            }
            remember(snapshot)
            stamp = nil
            project = resized
        } catch {
            problem = error.localizedDescription
        }
    }

    func selectFrame(_ index: Int) {
        finishStroke()
        stamp = nil
        selection = index
    }

    func addFrame(blank: Bool, selectNew: Bool = true) {
        guard canAddFrame else { return }
        remember(snapshot)
        stamp = nil
        let frame = blank
            ? AnimationFrame(grid: DotGrid(width: grid.width, height: grid.height), milliseconds: milliseconds)
            : project.frames[selection]
        project.frames.insert(frame, at: selection + 1)
        if selectNew { selection += 1 }
    }

    func deleteFrame() {
        guard project.frames.count > 1 else { return }
        remember(snapshot)
        stamp = nil
        project.frames.remove(at: selection)
        selection = min(selection, project.frames.count - 1)
    }

    func clearFrames() {
        load(AnimationProject(grid: DotGrid(width: grid.width, height: grid.height)))
    }

    func moveFrame(by offset: Int) {
        let destination = selection + offset
        guard project.frames.indices.contains(destination) else { return }
        remember(snapshot)
        project.frames.swapAt(selection, destination)
        selection = destination
    }

    func setDuration(_ value: Int) {
        guard AnimationProject.duration.contains(value), milliseconds != value else { return }
        remember(snapshot)
        project.frames[selection].milliseconds = value
    }

    func frame(at elapsed: TimeInterval) -> DotGrid {
        let total = project.frames.reduce(0) { $0 + $1.milliseconds }
        var position = max(0, elapsed * 1000).truncatingRemainder(dividingBy: Double(total))
        for frame in project.frames {
            if position < Double(frame.milliseconds) { return frame.grid }
            position -= Double(frame.milliseconds)
        }
        return project.frames[0].grid
    }

    func undo() {
        stamp = nil
        guard let previous = past.popLast() else { return }
        future.append(snapshot)
        apply(previous)
    }

    func redo() {
        stamp = nil
        guard let next = future.popLast() else { return }
        past.append(snapshot)
        apply(next)
    }

    func stroke(to cell: Cell) {
        guard stamp == nil else { return }
        if strokeStart == nil { strokeStart = grid }
        project.frames[selection].grid.draw(from: lastCell ?? cell, to: cell,
                                           color: tool == .pen ? color : 0, diameter: brushSize)
        lastCell = cell
    }

    func finishStroke() {
        let after = grid
        if let start = strokeStart, start != after {
            var before = snapshot
            before.project.frames[selection].grid = start
            remember(before)
            project.frames[selection].applyPixelEdits(after, previous: start)
        }
        strokeStart = nil
        lastCell = nil
    }

    func prepareText(_ contents: String, size: Int, center: Bool) {
        guard let text = DotGrid.text(
            contents, maxWidth: grid.width, maxHeight: grid.height, fontSize: size, color: color
        ) else {
            problem = "このグリッドに文字を描画できませんでした。文字数やサイズを調整してください。"
            return
        }
        if center {
            var next = DotGrid(width: grid.width, height: grid.height)
            next.place(text, at: next.center(for: text))
            replace(next)
        } else {
            stamp = text
        }
    }

    func placeText(at cell: Cell) {
        guard let stamp else { return }
        let origin = Cell(x: min(cell.x, grid.width - stamp.width),
                          y: min(cell.y, grid.height - stamp.height))
        let previous = grid
        var next = previous
        next.place(stamp, at: origin)
        self.stamp = nil
        guard next != previous else { return }
        remember(snapshot)
        project.frames[selection].applyPixelEdits(next, previous: previous)
    }

    func cancelPlacement() {
        stamp = nil
    }

    private var snapshot: Snapshot { Snapshot(project: project, selection: selection) }

    private func apply(_ snapshot: Snapshot) {
        project = snapshot.project
        selection = snapshot.selection
    }

    private func remember(_ previous: Snapshot) {
        past.append(previous)
        if past.count > 30 { past.removeFirst() }
        future.removeAll()
    }
}

struct EditorView: View {
    private enum ConnectionKind: String {
        case usb, bluetooth
    }

    private enum ConnectionPurpose {
        case write, mirror, presets

        var title: String {
            switch self {
            case .write: "ESP32-LEDPROに書き込む"
            case .mirror: "画面ミラーリング"
            case .presets: "基板のプリセット"
            }
        }
    }

    private enum BoardTarget: Equatable, Sendable {
        case usb(String)
        case bluetooth(UUID)
    }

    private struct MirrorPreview: Identifiable {
        let id = UUID()
        let image: CGImage
    }

    @State private var editor = EditorState()
    @State private var words = "実験中"
    @State private var textSize = 20
    @State private var scrollSpeed: ScrollSpeed = .normal
    @State private var scrollDirection: ScrollDirection = .left
    @State private var registeringPreset = false
    @State private var presetSlot: DisplayPreset = .running
    @State private var zoom = 1.0
    @State private var preview = false
    @State private var playbackStart = Date()
    @State private var importTask: Task<Void, Never>?
    @State private var aligningFaces = false
    @State private var faceZoom = 100.0
    @State private var imageDropTargeted = false
    @State private var imageDropID: UUID?
    @State private var resizing = false
    @State private var columns = 64
    @State private var rows = 64
    @State private var showingConnection = false
    @State private var connectionPurpose: ConnectionPurpose = .write
    @State private var bluetooth = BluetoothBoard()
    @State private var selectedBluetooth: UUID?
    @State private var lastPanelBluetooth: UUID?
    @State private var boardPresets: BoardPresets?
    @State private var boardPresetProblem: String?
    @AppStorage("panelConnection") private var connectionKind: ConnectionKind = .usb
    @State private var writeTask: Task<Void, Never>?
    @State private var stoppingWrite = false
    @State private var committingWrite = false
    @State private var mirrorTask: Task<Void, Never>?
    @State private var mirrorPreview: MirrorPreview?
    @State private var cropContinuation: CheckedContinuation<CGRect?, Error>?
    @State private var ports: [String] = []
    @State private var selectedPort = ""
    @State private var lastPanelPort: String?
    @AppStorage("panelBrightness") private var brightness = 64

    private var sending: Bool { writeTask != nil }

    private var activeConnectionKind: ConnectionKind {
        connectionPurpose == .mirror ? .usb : connectionKind
    }

    private var selectedTarget: BoardTarget? {
        switch activeConnectionKind {
        case .usb:
            return selectedPort.isEmpty ? nil : .usb(selectedPort)
        case .bluetooth:
            guard let selectedBluetooth, bluetooth.devices.contains(where: { $0.id == selectedBluetooth }) else { return nil }
            return .bluetooth(selectedBluetooth)
        }
    }

    private var writeButtonTitle: String {
        if stoppingWrite { return "停止中…" }
        if committingWrite { return "保存を確定中…" }
        return sending ? "書き込みを停止" : "掲示板に書き込む"
    }

    private let palette: [(name: String, rgb: UInt32)] = [
        ("琥珀", DotGrid.amber), ("赤", 0xFF4D57), ("緑", 0x5BDE89),
        ("水色", 0x5ABFFF), ("白", 0xF5F4F0)
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                inspector
                Divider()
                stage
            }
            Divider()
            timeline
            Divider()
            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            ToolbarItemGroup {
                Button(action: openProject) {
                    Label("開く", systemImage: "folder")
                }
                .keyboardShortcut("o")
                Button(action: saveProject) {
                    Label("保存", systemImage: "square.and.arrow.down")
                }
                .keyboardShortcut("s")
                Button(action: exportPNG) {
                    Label("PNGを書き出す", systemImage: "square.and.arrow.up")
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    if sending {
                        stopWriting()
                    } else {
                        openConnection(.write)
                    }
                } label: {
                    Label(writeButtonTitle, systemImage: sending ? "stop.circle" : "arrow.up.to.line")
                        .labelStyle(.titleAndIcon)
                }
                .disabled(stoppingWrite || committingWrite || mirrorTask != nil)
                Button {
                    if let mirrorTask {
                        mirrorTask.cancel()
                    } else {
                        openConnection(.mirror)
                    }
                } label: {
                    Label(mirrorTask == nil ? "画面ミラーリング" : "ミラーリングを停止",
                          systemImage: mirrorTask == nil ? "display" : "stop.circle")
                        .labelStyle(.titleAndIcon)
                }
                .disabled(sending)
            }
        }
        .onDisappear {
            mirrorTask?.cancel()
            if !committingWrite { writeTask?.cancel() }
            bluetooth.stopScanning()
            if !sending { bluetooth.disconnect() }
        }
        .onChange(of: editor.faceZoom) { _, value in
            if let value { faceZoom = Double(value) }
        }
        .sheet(isPresented: $showingConnection, onDismiss: bluetooth.stopScanning) {
            connectionForm
                .onAppear(perform: refreshConnection)
                .onChange(of: connectionKind) { _, _ in refreshConnection() }
                .onChange(of: selectedTarget) { _, _ in
                    boardPresets = nil
                    boardPresetProblem = nil
                }
                .interactiveDismissDisabled(sending)
        }
        .sheet(item: $mirrorPreview, onDismiss: { finishCrop(.failure(CancellationError())) }) { preview in
            MirrorCropView(image: preview.image) { region in
                finishCrop(.success(region))
            } onCancel: {
                finishCrop(.failure(CancellationError()))
            }
        }
        .alert("操作を完了できませんでした", isPresented: Binding(
            get: { editor.problem != nil },
            set: { if !$0 { editor.problem = nil } }
        )) {
            Button("閉じる", role: .cancel) { editor.problem = nil }
        } message: {
            Text(editor.problem ?? "")
        }
        .onExitCommand { editor.cancelPlacement() }
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("描画").font(.headline)
                    Picker("描画ツール", selection: Binding(
                        get: { editor.tool },
                        set: { selectTool($0) }
                    )) {
                        ForEach(EditorState.Tool.allCases, id: \.self) { tool in
                            Text(tool.rawValue).tag(tool)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    HStack {
                        Text("太さ").font(.caption)
                        Slider(value: Binding(
                            get: { Double(editor.brushSize) },
                            set: { editor.brushSize = Int($0) }
                        ), in: 1...15, step: 1) { Text("ペン・消しゴムの太さ") }
                        .labelsHidden()
                        Text("\(editor.brushSize) ドット")
                            .font(.caption.monospacedDigit())
                            .frame(minWidth: 48, alignment: .trailing)
                    }

                    HStack(spacing: 8) {
                        ForEach(palette, id: \.rgb) { item in
                            Button {
                                editor.color = item.rgb
                                selectTool(.pen)
                            } label: {
                                Circle()
                                    .fill(Color(rgb: item.rgb))
                                    .frame(width: 21, height: 21)
                                    .overlay(Circle().strokeBorder(.black.opacity(0.23)))
                                    .padding(3)
                                    .overlay(Circle().strokeBorder(
                                        editor.color == item.rgb && editor.tool == .pen
                                            ? Color.accentColor : .clear, lineWidth: 2
                                    ))
                            }
                            .buttonStyle(.plain)
                            .help(item.name)
                            .accessibilityLabel(item.name)
                        }
                        ColorPicker("その他の色", selection: drawingColor, supportsOpacity: false)
                            .labelsHidden()
                            .help("その他の色")
                    }
                }

                Divider()
                VStack(alignment: .leading, spacing: 9) {
                    Text("文字").font(.headline)
                    TextEditor(text: $words)
                        .font(.body)
                        .frame(height: 57)
                        .overlay {
                            RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary).allowsHitTesting(false)
                        }
                        .accessibilityLabel("表示する文字列")
                    Stepper(value: $textSize, in: 4...96) {
                        Text("文字サイズ  \(textSize) px")
                            .monospacedDigit()
                    }
                    HStack {
                        Button("中央に置換") { placeText(center: true) }
                            .help("グリッド全体を、中央に配置した文字で置き換えます")
                        Button("位置を指定") { placeText(center: false) }
                            .help("グリッドをクリックした位置に文字を重ねます")
                    }
                    .disabled(words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Picker("流す方向", selection: $scrollDirection) {
                        ForEach(ScrollDirection.allCases, id: \.self) { direction in
                            Text(direction.title).tag(direction)
                        }
                    }
                    Picker("流す速度", selection: $scrollSpeed) {
                        ForEach(ScrollSpeed.allCases, id: \.self) { speed in
                            Text(speed.title).tag(speed)
                        }
                    }
                    Button("文字を流す", action: makeScrollingText)
                        .help("選んだ方向に文字を流すアニメーションで、全フレームを置き換えます")
                        .disabled(words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("画像とひな形").font(.headline)
                    Button {
                        importImage(replacingAllFrames: false)
                    } label: {
                        Label("このフレームに画像…", systemImage: "photo")
                    }
                    .help("選択中のフレームだけを画像で置き換えます")
                    Button {
                        importImage(replacingAllFrames: true)
                    } label: {
                        Label("画像1枚に置換…", systemImage: "photo.on.rectangle")
                    }
                    .help("すべてのフレームを画像1枚で置き換えます")
                    VStack(alignment: .leading, spacing: 6) {
                        Button(action: importAlignedFaces) {
                            Label(aligningFaces ? "顔を位置合わせ中…" : "顔画像を一括で位置合わせ…", systemImage: "face.dashed")
                        }
                        HStack {
                            Text("顔の倍率").font(.caption)
                            Slider(
                                value: $faceZoom,
                                in: Double(FrameFace.zoomRange.lowerBound)...Double(FrameFace.zoomRange.upperBound),
                                step: 1
                            ) { Text("顔の倍率") }
                            .labelsHidden()
                            Text("\(Int(faceZoom))%")
                                .font(.caption.monospacedDigit())
                                .frame(minWidth: 36, alignment: .trailing)
                        }
                        .help("倍率を下げると、すべての顔でより広い範囲が映ります")
                        if editor.faceFrameCount > 0 {
                            HStack {
                                Button("この顔に適用") {
                                    editTimeline { editor.adjustFaces(zoomPercent: Int(faceZoom), all: false) }
                                }
                                .disabled(editor.faceZoom == nil)
                                Button("全ての顔に適用") {
                                    editTimeline { editor.adjustFaces(zoomPercent: Int(faceZoom), all: true) }
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .disabled(aligningFaces || importTask != nil)
                    Button(action: importAnimation) {
                        Label(importTask != nil ? "動画を取り込み中…" : "動画・GIFを開く…",
                              systemImage: "film")
                    }
                    .disabled(importTask != nil || aligningFaces)
                    Button {
                        words = "実験中"
                        editor.replace(.experiment(width: editor.grid.width, height: editor.grid.height))
                    } label: {
                        Label("「実験中」に戻す", systemImage: "arrow.counterclockwise")
                    }
                    Button {
                        editor.replace(DotGrid(width: editor.grid.width, height: editor.grid.height))
                    } label: {
                        Label("このフレームを消去", systemImage: "eraser")
                    }
                }
                .buttonStyle(.plain)

                if editor.imagePlacement != nil {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("このフレームの画像").font(.headline)
                        placementField("大きさ", value: \.scale, range: ImagePlacement.scales, step: 5, unit: "%")
                        placementField("横位置", value: \.x, range: ImagePlacement.horizontal, step: 1, unit: "px")
                            .help("正の値で右へ移動")
                        placementField("縦位置", value: \.y, range: ImagePlacement.vertical, step: 1, unit: "px")
                            .help("正の値で下へ移動")
                        Button("大きさと位置をリセット") {
                            editTimeline { editor.adjustImage(ImagePlacement()) }
                        }
                        .disabled(editor.imagePlacement == ImagePlacement())
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 25)
        }
        .frame(width: 252)
        .background(.background)
    }

    private func placementField(
        _ label: String, value keyPath: WritableKeyPath<ImagePlacement, Int>,
        range: ClosedRange<Int>, step: Int, unit: String
    ) -> some View {
        let value = Binding(
            get: { (editor.imagePlacement ?? ImagePlacement())[keyPath: keyPath] },
            set: { next in
                guard let current = editor.imagePlacement else { return }
                var placement = current
                placement[keyPath: keyPath] = min(range.upperBound, max(range.lowerBound, next))
                editTimeline { editor.adjustImage(placement) }
            }
        )
        return HStack(spacing: 6) {
            Text(label).frame(width: 48, alignment: .leading)
            TextField(label, value: value, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .frame(width: 55)
            Text(unit).frame(width: 19, alignment: .leading)
            Stepper(label, value: value, in: range, step: step)
                .labelsHidden()
                .fixedSize()
        }
    }

    private var stage: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("LEDパネル").font(.title2.weight(.semibold))
                    Button {
                        columns = editor.grid.width
                        rows = editor.grid.height
                        resizing = true
                    } label: {
                        Text("\(editor.grid.width) × \(editor.grid.height) ドット")
                            .monospacedDigit()
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("グリッドの大きさを変更")
                    .popover(isPresented: $resizing) { sizeForm }
                }
                Spacer()
                Button(action: editor.undo) {
                    Label("元に戻す", systemImage: "arrow.uturn.backward")
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut("z")
                .disabled(!editor.canUndo)
                Button(action: editor.redo) {
                    Label("やり直す", systemImage: "arrow.uturn.forward")
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!editor.canRedo)
                Toggle(isOn: $preview) { Label("プレビュー", systemImage: "eye") }
                    .toggleStyle(.button)
                    .onChange(of: preview) { _, active in
                        if active {
                            editor.cancelPlacement()
                            playbackStart = .now
                        }
                    }
            }

            presetBar

            ImageDropArea(
                targeted: $imageDropTargeted,
                onDrop: importDroppedImage,
                content: GeometryReader { geometry in
                    let padding: CGFloat = 13
                    let availableWidth = max(1, geometry.size.width - padding * 2)
                    let availableHeight = max(1, geometry.size.height - padding * 2)
                    let fit = min(availableWidth / CGFloat(editor.grid.width),
                                  availableHeight / CGFloat(editor.grid.height))
                    let cellSize = preview ? fit : max(3, floor(fit * zoom))
                    ScrollView([.horizontal, .vertical]) {
                        Group {
                            if preview {
                                TimelineView(.animation(minimumInterval: 0.025)) { clock in
                                    GridImage(grid: editor.frame(at: clock.date.timeIntervalSince(playbackStart)))
                                }
                            } else {
                                GridCanvas(editor: editor, cellSize: cellSize)
                            }
                        }
                        .frame(
                            width: CGFloat(editor.grid.width) * cellSize,
                            height: CGFloat(editor.grid.height) * cellSize
                        )
                        .padding(padding)
                        .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                    }
                    .defaultScrollAnchor(.center)
                }
            )
            .background(Color(rgb: 0x171A20), in: RoundedRectangle(cornerRadius: 16))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay {
                if imageDropTargeted {
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [7, 4]))
                        .allowsHitTesting(false)
                }
            }

            HStack {
                Text(imageDropTargeted ? "ドロップでこのフレームに画像を挿入" : stageHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if editor.stamp != nil {
                    Button("キャンセル", action: editor.cancelPlacement)
                        .buttonStyle(.link)
                        .controlSize(.small)
                }
                Spacer()
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                Slider(value: $zoom, in: 1...4, step: 0.25) { Text("グリッドの拡大率") }
                    .labelsHidden()
                    .frame(width: 109)
                    .disabled(preview)
                Button(zoom == 1 || preview ? "全体" : "\(Int(zoom * 100))%") { zoom = 1 }
                    .controlSize(.small)
                    .frame(minWidth: 53)
                    .disabled(preview)
                    .help("グリッド全体を表示する倍率に戻す")
            }
            .frame(height: 23)
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var stageHint: String {
        if editor.stamp != nil { return "グリッドをクリックして文字を配置" }
        if preview { return "プレビュー表示" }
        return "マスをクリックして編集。画像はドロップで挿入"
    }

    private var presetBar: some View {
        HStack(spacing: 7) {
            Text("表示切り替え").foregroundStyle(.secondary)
            ForEach(DisplayPreset.allCases) { preset in
                Button(preset.title) { recallPreset(preset) }
                    .keyboardShortcut(KeyEquivalent(Character(String(preset.rawValue))))
                    .help("「\(preset.title)」を掲示板に表示（⌘\(preset.rawValue)）")
                    .disabled(sending || mirrorTask != nil)
            }
            Spacer()
            Button("基板のプリセット…") { openConnection(.presets) }
                .disabled(sending || mirrorTask != nil)
            Button("今の表示を登録…") { registeringPreset = true }
                .disabled(!matchesPanel)
                .popover(isPresented: $registeringPreset) {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("登録先", selection: $presetSlot) {
                            ForEach(DisplayPreset.allCases) { preset in
                                Text(preset.title).tag(preset)
                            }
                        }
                        Text("今の作品の全フレームで登録先を上書きします。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("登録") { savePreset() }
                            .keyboardShortcut(.defaultAction)
                    }
                    .padding(16)
                }
        }
        .controlSize(.small)
    }

    private var sizeForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("グリッドの大きさ").font(.headline)
            HStack {
                Text("横")
                TextField("横のドット数", value: $columns, format: .number)
                    .frame(width: 55)
                Text("×")
                Text("縦")
                TextField("縦のドット数", value: $rows, format: .number)
                    .frame(width: 55)
            }
            HStack {
                Button("64 × 64") { columns = 64; rows = 64 }
                Spacer()
                Button("変更") {
                    editor.resize(width: columns, height: rows)
                    resizing = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!DotGrid.columns.contains(columns) || !DotGrid.rows.contains(rows))
            }
        }
        .padding(16)
    }

    private var connectionForm: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(connectionPurpose.title).font(.headline)
            if connectionPurpose != .mirror {
                Picker("接続", selection: $connectionKind) {
                    Text("USB").tag(ConnectionKind.usb)
                    Text("Bluetooth").tag(ConnectionKind.bluetooth)
                }
                .pickerStyle(.segmented)
                .disabled(sending)
            }
            connectionPicker.disabled(sending)
            HStack {
                Text("明るさ")
                Slider(
                    value: Binding(get: { Double(brightness) }, set: { brightness = Int($0) }),
                    in: 8...128, step: 1
                ) { Text("明るさ") }
                .labelsHidden()
                Text("\(Int((Double(brightness) / 255 * 100).rounded()))%")
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
            .disabled(sending)
            if connectionPurpose == .presets {
                Divider()
                BoardPresetControls(presets: boardPresets, available: selectedTarget != nil && !sending,
                                    canSave: matchesPanel, perform: performPresetAction)
                if let boardPresetProblem {
                    Text(boardPresetProblem).font(.caption).foregroundStyle(.red)
                } else if let message = editor.message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            } else if connectionPurpose == .mirror {
                Text("画面やウインドウを選んだあと、プレビューで映す範囲を指定できます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !matchesPanel {
                Text("実機には64 × 64ドットのグリッドを使用してください。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(connectionPurpose == .presets ? "閉じる" : "キャンセル") { showingConnection = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(sending)
                Spacer()
                if connectionPurpose == .presets {
                    if sending {
                        Button(writeButtonTitle, action: stopWriting)
                            .disabled(stoppingWrite || committingWrite)
                    }
                } else {
                    Button(connectionPurpose == .mirror ? "共有する画面を選ぶ" : "書き込む") {
                        if connectionPurpose == .mirror { startMirroring() }
                        else if let target = selectedTarget { sendToPanel(target) }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedTarget == nil || (connectionPurpose == .write && !matchesPanel))
                }
            }
        }
        .padding(17)
        .frame(width: connectionPurpose == .presets ? 515 : 380)
    }

    @ViewBuilder private var connectionPicker: some View {
        switch activeConnectionKind {
        case .usb:
            HStack {
                Picker("USBポート", selection: $selectedPort) {
                    Text(ports.isEmpty ? "未接続" : "選択してください").tag("")
                    ForEach(ports, id: \.self) { port in
                        Text(URL(fileURLWithPath: port).lastPathComponent).tag(port)
                    }
                }
                Button(action: refreshPorts) {
                    Label("USBポートを更新", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
            }
        case .bluetooth:
            HStack {
                Picker("掲示板", selection: $selectedBluetooth) {
                    Text("選択してください").tag(nil as UUID?)
                    ForEach(bluetooth.devices) { device in
                        Text(bluetooth.connectedID == device.id ? "\(device.name)（接続中）" : device.name)
                            .tag(Optional(device.id))
                    }
                }
                Button("探し直す", action: searchBluetooth)
                if bluetooth.connectedID != nil {
                    Button("切断", action: bluetooth.disconnect)
                }
            }
            if let message = bluetooth.scanMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var matchesPanel: Bool {
        editor.grid.width == BoardLink.width && editor.grid.height == BoardLink.height
    }

    private var timeline: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("フレーム").font(.headline)
                Text("\(editor.selection + 1) / \(editor.project.frames.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("複製", systemImage: "plus.square.on.square") { editTimeline { editor.addFrame(blank: false) } }
                    .disabled(!editor.canAddFrame)
                Button("空白", systemImage: "plus.square") { editTimeline { editor.addFrame(blank: true) } }
                    .disabled(!editor.canAddFrame)
                Button("点滅", systemImage: "lightbulb.slash") {
                    editTimeline { editor.addFrame(blank: true, selectNew: false) }
                }
                .disabled(!editor.canAddFrame)
                .help("選択中のフレームの直後に消灯フレームを追加します")
                Menu("並べ替え") {
                    Button("前へ移動") { editTimeline { editor.moveFrame(by: -1) } }
                        .disabled(editor.selection == 0)
                    Button("後へ移動") { editTimeline { editor.moveFrame(by: 1) } }
                        .disabled(editor.selection + 1 == editor.project.frames.count)
                    Button("このフレームを削除", role: .destructive) { editTimeline { editor.deleteFrame() } }
                        .disabled(editor.project.frames.count == 1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Button("全フレームを消去", systemImage: "trash") {
                    cancelAnimationImport()
                    editTimeline { editor.clearFrames() }
                    editor.message = "空のフレーム1枚に戻しました"
                }
                .help("すべてのフレームを消去して、空のフレーム1枚から編集を始めます")
                Spacer(minLength: 10)
                Text("表示時間")
                TextField("表示時間", value: Binding(
                    get: { editor.milliseconds }, set: { editor.setDuration($0) }
                ), format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .frame(width: 62)
                .help("1〜60000ミリ秒")
                Text("ms").foregroundStyle(.secondary)
            }
            .controlSize(.small)
            ScrollViewReader { scroll in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(editor.project.frames.indices, id: \.self) { index in
                            let frame = editor.project.frames[index]
                            Button {
                                editTimeline { editor.selectFrame(index) }
                            } label: {
                                HStack(spacing: 6) {
                                    GridImage(grid: frame.grid)
                                        .frame(width: 30, height: 30)
                                        .clipShape(RoundedRectangle(cornerRadius: 3))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(index + 1)").font(.caption.weight(.semibold))
                                        Text("\(frame.milliseconds) ms").font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .monospacedDigit()
                                }
                                .frame(width: 78, alignment: .leading)
                                .padding(4)
                                .background(editor.selection == index ? Color.accentColor.opacity(0.13) : .clear)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(
                                    editor.selection == index ? Color.accentColor : .secondary.opacity(0.3)
                                ))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("フレーム \(index + 1)、\(frame.milliseconds)ミリ秒")
                            .id(index)
                        }
                    }
                }
                .scrollIndicators(.never)
                .onChange(of: editor.selection) { _, index in scroll.scrollTo(index) }
            }
            .frame(height: 40)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.background)
    }

    private func editTimeline(_ action: () throws -> Void) rethrows {
        preview = false
        try action()
    }

    private var footer: some View {
        HStack {
            Text(editor.message ?? "P3 LEDパネル")
                .lineLimit(1)
            Spacer()
            Text("\(editor.grid.pixels.lazy.filter { $0 != 0 }.count) ドット点灯")
                .monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .frame(height: 29)
        .background(.background)
    }

    private var drawingColor: Binding<Color> {
        Binding(get: { Color(rgb: editor.color) }, set: { next in
            guard let rgb = NSColor(next).usingColorSpace(.sRGB) else { return }
            let red = UInt32((rgb.redComponent * 255).rounded())
            let green = UInt32((rgb.greenComponent * 255).rounded())
            let blue = UInt32((rgb.blueComponent * 255).rounded())
            editor.color = max(1, red << 16 | green << 8 | blue)
            selectTool(.pen)
        })
    }

    private func selectTool(_ tool: EditorState.Tool) {
        preview = false
        editor.select(tool)
    }

    private func placeText(center: Bool) {
        preview = false
        editor.prepareText(words, size: textSize, center: center)
    }

    private func makeScrollingText() {
        do {
            guard let project = try DotGrid.scrollingText(
                words, width: editor.grid.width, height: editor.grid.height,
                fontSize: textSize, color: editor.color, speed: scrollSpeed, direction: scrollDirection
            ) else {
                editor.problem = "流す文字を描画できませんでした。文字やサイズを調整してください。"
                return
            }
            cancelAnimationImport()
            editor.finishStroke()
            editor.load(project)
            playbackStart = .now
            preview = true
            editor.message = "文字スクロールを \(project.frames.count) フレームで作成しました"
        } catch {
            editor.problem = error.localizedDescription
        }
    }

    private func savePreset() {
        guard matchesPanel else { return }
        do {
            editor.finishStroke()
            try presetSlot.save(editor.project)
            registeringPreset = false
            editor.message = "今の表示を「\(presetSlot.title)」に登録しました"
        } catch {
            editor.problem = error.localizedDescription
        }
    }

    private func recallPreset(_ preset: DisplayPreset) {
        guard !sending, mirrorTask == nil, !showingConnection else { return }
        do {
            let project = try preset.load()
            cancelAnimationImport()
            editor.finishStroke()
            editTimeline { editor.load(project) }
            if project.frames.count > 1 {
                playbackStart = .now
                preview = true
            }
            editor.message = "「\(preset.title)」を開きました"
            switch connectionKind {
            case .usb:
                refreshPorts()
                if let port = lastPanelPort, ports.contains(port) {
                    sendToPanel(.usb(port))
                    return
                }
            case .bluetooth:
                if let id = lastPanelBluetooth, bluetooth.devices.contains(where: { $0.id == id }) {
                    sendToPanel(.bluetooth(id))
                    return
                }
            }
            openConnection(.write)
        } catch {
            editor.problem = error.localizedDescription
        }
    }

    private func refreshPorts() {
        ports = SerialLink.ports()
        if !ports.contains(selectedPort) {
            selectedPort = ports.count == 1 ? ports[0] : ""
        }
    }

    private func openConnection(_ purpose: ConnectionPurpose) {
        connectionPurpose = purpose
        if purpose == .presets {
            boardPresets = nil
            boardPresetProblem = nil
            editor.message = nil
        }
        showingConnection = true
    }

    private func refreshConnection() {
        switch activeConnectionKind {
        case .usb:
            bluetooth.stopScanning()
            if connectionPurpose != .mirror { bluetooth.disconnect() }
            refreshPorts()
        case .bluetooth:
            if bluetooth.devices.isEmpty { searchBluetooth() }
        }
    }

    private func searchBluetooth() {
        if selectedBluetooth != bluetooth.connectedID { selectedBluetooth = nil }
        bluetooth.startScanning()
    }

    private func sendToPanel(_ target: BoardTarget) {
        guard matchesPanel else { return }
        let project = editor.project
        let brightness = brightness
        showingConnection = false
        runBoardOperation(on: target, message: "掲示板に書き込み中（\(project.frames.count)フレーム）…") { transport, progress in
            try await BoardLink.send(project, over: transport, brightness: brightness, progress: progress)
            return "掲示板に表示を保存しました"
        }
    }

    private func performPresetAction(_ action: BoardPresetAction) {
        guard let target = selectedTarget else { return }
        let project = editor.project
        let brightness = brightness
        boardPresetProblem = nil
        runBoardOperation(on: target, message: "基板のプリセットと通信中…", inPresetSheet: true) { transport, progress in
            if case .list = action {
                let value = try await BoardPresets.read(over: transport)
                await MainActor.run { boardPresets = value }
                return "基板のプリセットを読み込みました"
            }
            let message = try await BoardPresets.change(action, project: project, brightness: brightness,
                                                        over: transport, progress: progress)
            do {
                let value = try await BoardPresets.read(over: transport)
                await MainActor.run { boardPresets = value }
            } catch {
                await MainActor.run {
                    boardPresets = nil
                    boardPresetProblem = "\(message)。一覧を更新できませんでした。\(error.localizedDescription)"
                }
            }
            return message
        }
    }

    private func runBoardOperation(
        on target: BoardTarget, message: String, inPresetSheet: Bool = false,
        work: @escaping @Sendable (any BoardTransport, BoardWriteProgress) async throws -> String
    ) {
        guard !sending, mirrorTask == nil else { return }
        editor.message = message
        let bluetooth = bluetooth
        let progress = BoardWriteProgress { sent, total in
            if !stoppingWrite {
                editor.message = "掲示板に書き込み中  \(sent) / \(total) フレーム"
            }
        } willCommit: {
            committingWrite = true
            editor.message = "掲示板の処理を確定中…"
        }
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let transport: any BoardTransport
            switch target {
            case .usb(let port):
                transport = try SerialLink.open(port: port)
            case .bluetooth(let id):
                try await bluetooth.open(id)
                transport = bluetooth
            }
            return try await work(transport, progress)
        }
        writeTask = Task {
            await withTaskCancellationHandler {
                defer {
                    writeTask = nil
                    stoppingWrite = false
                    committingWrite = false
                }
                do {
                    editor.message = try await worker.value
                    switch target {
                    case .usb(let port): lastPanelPort = port
                    case .bluetooth(let id): lastPanelBluetooth = id
                    }
                } catch {
                    if case .bluetooth = target {
                        if let linkError = error as? LinkError, case .controller = linkError {
                            // A board-level error does not invalidate a healthy BLE connection.
                        } else {
                            bluetooth.disconnect()
                        }
                    }
                    if worker.isCancelled {
                        editor.message = "書き込みを停止しました"
                    } else {
                        switch target {
                        case .usb(let port):
                            if lastPanelPort == port { lastPanelPort = nil }
                        case .bluetooth(let id):
                            if lastPanelBluetooth == id { lastPanelBluetooth = nil }
                        }
                        editor.message = "掲示板との操作を完了できませんでした"
                        if inPresetSheet { boardPresetProblem = error.localizedDescription }
                        else { editor.problem = error.localizedDescription }
                    }
                }
            } onCancel: {
                worker.cancel()
            }
        }
    }

    private func stopWriting() {
        guard let writeTask, !stoppingWrite, !committingWrite else { return }
        stoppingWrite = true
        editor.message = "書き込みを停止中…"
        writeTask.cancel()
    }

    private func startMirroring() {
        let port = selectedPort
        let brightness = brightness
        showingConnection = false
        editor.message = "共有する画面を選択…"
        mirrorTask = Task {
            defer { mirrorTask = nil }
            do {
                try await ScreenMirror.run(port: port, brightness: brightness, chooseRegion: chooseCrop) {
                    Task { @MainActor in
                        if mirrorTask?.isCancelled == false {
                            lastPanelPort = port
                            editor.message = "画面を掲示板にミラーリング中"
                        }
                    }
                }
                editor.message = "画面ミラーリングを終了しました"
            } catch is CancellationError {
                editor.message = "画面ミラーリングを終了しました"
            } catch {
                editor.message = "画面ミラーリングを開始・継続できませんでした"
                editor.problem = error.localizedDescription
            }
        }
    }

    private func chooseCrop(_ image: CGImage) async throws -> CGRect? {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation {
                cropContinuation = $0
                mirrorPreview = MirrorPreview(image: image)
            }
        } onCancel: {
            Task { @MainActor in finishCrop(.failure(CancellationError())) }
        }
    }

    private func finishCrop(_ result: Result<CGRect?, Error>) {
        guard let continuation = cropContinuation else { return }
        cropContinuation = nil
        mirrorPreview = nil
        continuation.resume(with: result)
    }

    private func openProject() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "編集用に保存したグリッドを開きます"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let next = try AnimationProject.decodeProject(Data(contentsOf: url))
            cancelAnimationImport()
            editTimeline { editor.load(next) }
            editor.message = "\(url.lastPathComponent) を開きました"
        } catch {
            editor.problem = "編集用のグリッドを開けませんでした。\(error.localizedDescription)"
        }
    }

    private func saveProject() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "LEDパネル.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let project = editor.project
            let data = project.frames.count == 1
                && project.frames[0].milliseconds == 500 && project.frames[0].image == nil
                && project.frames[0].face == nil
                ? try encoder.encode(editor.grid) : try encoder.encode(project)
            try data.write(to: url, options: .atomic)
            editor.message = "\(url.lastPathComponent) に保存しました"
        } catch {
            editor.problem = error.localizedDescription
        }
    }

    private func exportPNG() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "LEDパネル.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try editor.grid.pngData().write(to: url, options: .atomic)
            editor.message = "\(url.lastPathComponent) を書き出しました"
        } catch {
            editor.problem = error.localizedDescription
        }
    }

    private func importImage(replacingAllFrames: Bool) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let image = try DotGrid.imageAsset(from: url)
            cancelAnimationImport()
            try editTimeline { try editor.insertImage(image, replacingAllFrames: replacingAllFrames) }
            editor.message = replacingAllFrames
                ? "全フレームを \(url.lastPathComponent) に置き換えました"
                : "選択中のフレームに \(url.lastPathComponent) を読み込みました"
        } catch {
            editor.problem = error.localizedDescription
        }
    }

    private func importDroppedImage(_ source: DroppedImage) {
        cancelAnimationImport()
        let request = UUID()
        imageDropID = request
        let project = editor.project
        let selection = editor.selection
        editor.message = "ドロップした画像を取り込み中…"
        source.load { result in
            guard imageDropID == request else { return }
            imageDropID = nil
            do {
                let image = try result.get()
                guard editor.project == project, editor.selection == selection else {
                    editor.message = "フレームが変わりました。画像をもう一度ドロップしてください"
                    return
                }
                try editTimeline { try editor.insertImage(image, replacingAllFrames: false) }
                editor.message = "選択中のフレームに画像を挿入しました"
            } catch {
                editor.message = nil
                editor.problem = error.localizedDescription
            }
        }
    }

    private func importAlignedFaces() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.jpeg, .png]
        panel.allowsMultipleSelection = true
        panel.message = "顔が1人ずつ写ったJPEGまたはPNGを2〜\(AnimationProject.maxFrames)枚選んでください。"
        guard panel.runModal() == .OK else { return }
        let images = panel.urls
        guard (2...AnimationProject.maxFrames).contains(images.count) else {
            editor.problem = "顔画像を2〜\(AnimationProject.maxFrames)枚選んでください。"
            return
        }
        alignFaces(images)
    }

    private func alignFaces(_ images: [URL]) {
        let previous = editor.project
        let zoom = Int(faceZoom)
        aligningFaces = true
        editor.message = "顔画像\(images.count)枚を位置合わせ中…"
        Task {
            defer { aligningFaces = false }
            do {
                let project = try await FaceRegistration.align(images, zoomPercent: zoom)
                guard editor.project == previous else {
                    editor.message = "編集中のフレームが変わったため、位置合わせの結果を開けませんでした"
                    return
                }
                editTimeline { editor.load(project) }
                playbackStart = .now
                preview = true
                editor.message = "顔画像を\(project.frames.count)フレームで読み込みました（倍率\(zoom)%）"
            } catch {
                editor.problem = error.localizedDescription
                editor.message = nil
            }
        }
    }

    private func cancelAnimationImport() {
        if let importTask {
            importTask.cancel()
            self.importTask = nil
        }
    }

    private func importAnimation() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .gif]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        editor.message = "動画を取り込み中…"
        let width = editor.grid.width
        let height = editor.grid.height
        importTask = Task {
            defer { if !Task.isCancelled { importTask = nil } }
            do {
                let clip = try await AnimationImport.load(url, width: width, height: height)
                try Task.checkCancellation()
                editTimeline { editor.load(clip) }
                editor.message = "\(url.lastPathComponent) を \(clip.frames.count) フレームで取り込みました"
            } catch {
                guard !Task.isCancelled else { return }
                editor.problem = error.localizedDescription
                editor.message = nil
            }
        }
    }
}

private struct GridImage: View {
    let grid: DotGrid

    var body: some View {
        if let image = try? grid.cgImage() {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.none)
                .scaledToFit()
                .accessibilityHidden(true)
        }
    }
}

private struct GridCanvas: View {
    let editor: EditorState
    let cellSize: CGFloat
    @State private var hover: Cell?

    var body: some View {
        let grid = editor.grid
        let stamp = editor.stamp
        Canvas { context, size in
            let background = Path(CGRect(origin: .zero, size: size))
            context.fill(background, with: .color(Color(rgb: 0x0C0F13)))
            var unlit = Path()
            var lit: [UInt32: Path] = [:]
            let diameter = cellSize * 0.69
            let offset = (cellSize - diameter) / 2
            for y in 0..<grid.height {
                for x in 0..<grid.width {
                    let rect = CGRect(x: CGFloat(x) * cellSize + offset,
                                      y: CGFloat(y) * cellSize + offset,
                                      width: diameter, height: diameter)
                    let color = grid[x, y]
                    if color == 0 {
                        unlit.addRoundedRect(in: rect, cornerSize: CGSize(width: 1, height: 1))
                    } else {
                        lit[color, default: Path()].addEllipse(in: rect)
                    }
                }
            }
            context.fill(unlit, with: .color(Color(rgb: 0x28313C)))
            for (color, dots) in lit { context.fill(dots, with: .color(Color(rgb: color))) }
            if let hover {
                if let stamp {
                    let x = min(hover.x, grid.width - stamp.width)
                    let y = min(hover.y, grid.height - stamp.height)
                    let box = CGRect(x: CGFloat(x) * cellSize, y: CGFloat(y) * cellSize,
                                     width: CGFloat(stamp.width) * cellSize,
                                     height: CGFloat(stamp.height) * cellSize)
                    context.fill(Path(box), with: .color(.white.opacity(0.08)))
                    context.stroke(Path(box), with: .color(.white.opacity(0.7)), lineWidth: 1)
                    var dots = Path()
                    for row in 0..<stamp.height {
                        for column in 0..<stamp.width where stamp[column, row] != 0 {
                            dots.addEllipse(in: CGRect(
                                x: CGFloat(x + column) * cellSize + offset,
                                y: CGFloat(y + row) * cellSize + offset,
                                width: diameter, height: diameter
                            ))
                        }
                    }
                    context.fill(dots, with: .color(.white.opacity(0.72)))
                } else {
                    var footprint = Path()
                    for offset in DotGrid.brushOffsets(diameter: editor.brushSize) {
                        let x = hover.x + offset.x, y = hover.y + offset.y
                        footprint.addRect(CGRect(x: CGFloat(x) * cellSize, y: CGFloat(y) * cellSize,
                                                 width: cellSize, height: cellSize))
                    }
                    context.fill(footprint, with: .color(.white.opacity(0.20)))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): hover = cell(at: location)
            case .ended: hover = nil
            }
        }
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard stamp == nil, let point = cell(at: value.location) else { return }
                hover = point
                editor.stroke(to: point)
            }
            .onEnded { value in
                if stamp != nil, let point = cell(at: value.location) {
                    editor.placeText(at: point)
                }
                editor.finishStroke()
            })
        .accessibilityLabel("LEDパネルの編集グリッド")
    }

    private func cell(at point: CGPoint) -> Cell? {
        guard point.x >= 0, point.y >= 0 else { return nil }
        let x = Int(point.x / cellSize), y = Int(point.y / cellSize)
        guard x < editor.grid.width, y < editor.grid.height else { return nil }
        return Cell(x: x, y: y)
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(
            red: Double((rgb >> 16) & 255) / 255,
            green: Double((rgb >> 8) & 255) / 255,
            blue: Double(rgb & 255) / 255
        )
    }
}
