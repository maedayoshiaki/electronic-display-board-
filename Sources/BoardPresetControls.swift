import SwiftUI

struct BoardPresetControls: View {
    private struct NameEdit {
        let slot: Int
        let saving: Bool
        var name: String
    }

    let presets: BoardPresets?
    let available: Bool
    let canSave: Bool
    let perform: (BoardPresetAction) -> Void

    @State private var nameEdit: NameEdit?
    @State private var deletingSlot: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Button("基板から読み込む") { perform(.list) }
                    .disabled(!available)
                Spacer()
                Button("通常の表示に戻す") { perform(.show(0)) }
                    .disabled(!available || presets == nil || presets?.active == 0)
            }
            if let presets {
                VStack(spacing: 0) {
                    ForEach(1...presets.slotCount, id: \.self) { slot in
                        row(slot, in: presets)
                        if slot < presets.slotCount { Divider() }
                    }
                }
                if let edit = nameEdit {
                    nameForm(edit)
                }
            }
        }
        .onChange(of: presets == nil) { _, empty in
            if empty { nameEdit = nil }
        }
        .confirmationDialog("このプリセットを削除しますか？", isPresented: Binding(
            get: { deletingSlot != nil },
            set: { if !$0 { deletingSlot = nil } }
        ), titleVisibility: .visible) {
            if let slot = deletingSlot {
                Button("プリセット \(slot) を削除", role: .destructive) { perform(.delete(slot)) }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }

    private func row(_ slot: Int, in presets: BoardPresets) -> some View {
        let entry = presets.entries[slot]
        return HStack(spacing: 10) {
            Text(String(slot))
                .monospacedDigit()
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.map { $0.name.isEmpty ? "無題" : $0.name } ?? "空き")
                    .lineLimit(1)
                if let entry {
                    Text(entry.frameCount == 1 ? "静止画" : "\(entry.frameCount)フレーム")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if presets.active == slot {
                Text("表示中").font(.caption).foregroundStyle(.secondary)
            }
            Button("表示") { perform(.show(slot)) }
                .disabled(!available || entry == nil || presets.active == slot)
            Menu("操作") {
                Button("今の表示を登録…") {
                    nameEdit = NameEdit(slot: slot, saving: true, name: entry?.name ?? "")
                }
                .disabled(!canSave)
                Button("名前を変える…") {
                    nameEdit = NameEdit(slot: slot, saving: false, name: entry?.name ?? "")
                }
                .disabled(entry == nil)
                Button("削除…", role: .destructive) { deletingSlot = slot }
                    .disabled(entry == nil)
            }
            .fixedSize()
            .disabled(!available)
        }
        .padding(.vertical, 4)
    }

    private func nameForm(_ edit: NameEdit) -> some View {
        let bytes = edit.name.utf8.count
        return HStack {
            TextField("プリセット \(edit.slot) の名前", text: Binding(
                get: { nameEdit?.name ?? "" },
                set: { nameEdit?.name = $0 }
            ))
            Text("\(bytes) / \(BoardPresets.nameLimit) バイト")
                .font(.caption.monospacedDigit())
                .foregroundStyle(bytes > BoardPresets.nameLimit ? Color.red : Color.secondary)
            Button("キャンセル") { nameEdit = nil }
            Button(edit.saving ? (presets?.entries[edit.slot] == nil ? "登録" : "上書き") : "名前を保存") {
                nameEdit = nil
                perform(edit.saving ? .save(edit.slot, edit.name) : .rename(edit.slot, edit.name))
            }
            .disabled(bytes > BoardPresets.nameLimit || !available || (edit.saving && !canSave))
        }
    }
}
