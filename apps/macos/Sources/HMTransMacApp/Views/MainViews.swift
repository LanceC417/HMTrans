import AppKit
import SwiftUI

/// 为标准 macOS“设置”命令保留的辅助设置场景。
struct SettingsView: View {
    let model: TransferViewModel

    var body: some View {
        Form {
            Section("接收") {
                LabeledContent("保存位置", value: model.receiveDirectory)
                Button("选择接收目录") { model.chooseReceiveDirectory() }
            }
            Section("网络") {
                LabeledContent("接收端口", value: String(model.port))
                LabeledContent("设备名称", value: model.deviceName)
            }
        }
        .formStyle(.grouped)
        .padding(20)
        .frame(width: 520)
    }
}

struct ContentView: View {
    let model: TransferViewModel
    var body: some View { V02RootView(model: model) }
}

/// 传输行的文件类型图标：双端共用同一套 SVG。
/// 新图标自带彩色圆角底和留白，因此不再叠加 42×42 的灰色底托，只保留等宽占位来
/// 对齐行高；图形本体 30×30。若以后回退到单色线条图标，需要重新加上底托。
struct TransferKindBadge: View {
    let kind: FileKind

    var body: some View {
        Group {
            if let image = fileKindImage(kind) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 30, height: 30)
            } else {
                Image(systemName: "doc.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(MacAppTheme.accent)
            }
        }
        .frame(width: 42, height: 42)
        .accessibilityLabel(fileKindName(kind))
    }
}

/// 方向标识沿用 Mac 的“箭头 + 文字”层级：箭头是独立小图标，不再套一层文件图标外框。
struct TransferDirectionArrow: View {
    let direction: TransferListItem.Direction

    var body: some View {
        Image(systemName: direction == .sending ? "arrow.up" : "arrow.down")
            .font(.system(size: 10, weight: .bold))
    }
}

/// 任务状态配色，当前任务行与历史行共用，避免两套口径。
func transferStateColor(_ state: TransferListItem.StateText) -> Color {
    switch state {
    case .queued, .preparing, .active, .verifying: MacAppTheme.accent
    case .paused, .waiting: .orange
    case .done: .green
    case .failed: .red
    case .cancelled: .secondary
    }
}

/// 每条历史记录自行管理完整右键菜单，用户无需在嵌套卡片的狭窄缝隙中寻找点击位置。
struct FileRow: View {
    struct Actions {
        let open: (TransferListItem) -> Void
        let reveal: (TransferListItem) -> Void
        let delete: ((TransferListItem) -> Void)?
        let clearPeer: (() -> Void)?
        let clearAll: (() -> Void)?
        let retry: ((TransferListItem) -> Void)?
    }

    let item: TransferListItem
    let actions: Actions

    var body: some View {
        HStack(spacing: 12) {
            // 类型图标说明「这是什么」；方向标识在副标题行，两者并存。
            // 图标与鸿蒙端共用同一份 Tabler SVG，确保两端视觉一致。
            TransferKindBadge(kind: fileKind(of: item.fileName, fileType: item.fileType))
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(item.fileName).font(.system(size: 13, weight: .bold)).lineLimit(1).help(item.fileName)
                    Spacer()
                    Text(item.state.rawValue).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(transferStateColor(item.state))
                }
                HStack(spacing: 5) {
                    TransferDirectionArrow(direction: item.direction)
                    Text("\(item.direction.rawValue) · \(item.peerName)")
                    Spacer()
                    Text(item.timeText)
                }
                .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.primary.opacity(0.68))
                // 历史记录都是终态，不再显示进度条（进度只在当前任务行里出现）。
                // 完成明细包含大小/类型/平均速度/耗时四项，接收记录还带保存目录，
                // 单行在长路径下会截掉“耗时”，因此允许最多两行并保留完整内容提示。
                Text(item.detail).font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.68)).lineLimit(2).help(item.detail)
            }
        }
        .padding(10)
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .background(MacAppTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(MacAppTheme.subtleBorder))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.fileName)，\(item.direction.rawValue)，\(item.peerName)，\(item.state.rawValue)")
        .accessibilityValue(item.detail)
        .contextMenu { contextMenu }
    }

    @ViewBuilder private var contextMenu: some View {
        if item.direction == .sending && (item.state == .failed || item.state == .cancelled),
           let retry = actions.retry {
            Button("重试此任务") { retry(item) }
        }
        if item.state == .done {
            Button("打开") { actions.open(item) }
            Button("在 Finder 中显示") { actions.reveal(item) }
        }
        if actions.delete != nil || actions.clearPeer != nil || actions.clearAll != nil { Divider() }
        if let delete = actions.delete { Button("删除此记录", role: .destructive) { delete(item) } }
        if let clearPeer = actions.clearPeer { Button("清空此设备的记录", role: .destructive, action: clearPeer) }
        if let clearAll = actions.clearAll { Button("清空全部记录", role: .destructive, action: clearAll) }
    }
}

extension View {
    func glassCard(radius: CGFloat) -> some View {
        background(MacAppTheme.cardSurface, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).stroke(MacAppTheme.border))
            .shadow(color: MacAppTheme.shadow, radius: 6, x: 0, y: 2)
    }
}
