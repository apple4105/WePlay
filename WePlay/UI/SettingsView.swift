import SwiftUI
import UIKit

/// 设置页：Wi-Fi 加入方式 / 音频路由 / 诊断
struct SettingsView: View {
    @AppStorage("wifi_auto_join") var wifiAutoJoin = false
    @AppStorage("audio_route") var audioRoute = "bluetooth"
    @AppStorage(Link.clientInfoTypeKey) var clientInfoType = Link.defaultClientInfoType
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Wi-Fi 加入") {
                    Toggle("自动加入车机网络", isOn: $wifiAutoJoin)
                    if wifiAutoJoin {
                        Text("需要付费开发者账号的 HotspotConfiguration entitlement，否则自动加入会失败并回退到手动模式。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        Text("每次连接时需要手动在 设置→Wi-Fi 里加入车机网络。iOS 会记住该网络，之后自动连。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section("连接类型（Client Info type）") {
                    Picker("type", selection: $clientInfoType) {
                        Text("1002 热点（推荐，可自动回退 P2P）").tag(1002)
                        Text("1001 Wi-Fi Direct (P2P)").tag(1001)
                        Text("1003 双模").tag(1003)
                    }
                    .pickerStyle(.inline)
                    Text("车机反汇编结论：手机发 1001 而车机仅支持热点时会被立即拒绝并显示失败；1002 在三种车机配置下都有可用路径。默认 1002。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("音频路由") {
                    Picker("输出方式", selection: $audioRoute) {
                        Text("蓝牙（推荐）").tag("bluetooth")
                        Text("Wi-Fi 同传").tag("wifi")
                    }
                    .pickerStyle(.inline)
                    Text("蓝牙路由：iPhone 通过蓝牙连车机，车机音源切蓝牙。WiFi 同传：音频随画面一起传输，无需蓝牙。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("关于") {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (构建 \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
                            .foregroundColor(.secondary)
                    }
                    HStack { Text("目标系统"); Spacer(); Text("iOS 16.0+") }
                    HStack { Text("投屏协议"); Spacer(); Text("WFD 1.0") }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// 待分享的内容。
///
/// 用 `.sheet(item:)` 而不是 `.sheet(isPresented:)`：后者要同时维护
/// `showShare` 和 `shareItems` 两个 @State，SwiftUI 可能在 `shareItems` 生效前
/// 就构建了分享页，于是第一次点「导出」只弹出一个空壳图标、没有内容，
/// 第二次才正常（真机反馈）。`item:` 把内容和呈现合成一次原子更新。
struct SharePayload: Identifiable {
    let id = UUID()
    let items: [Any]
}

/// 可靠的分享弹窗。
///
/// 以前直接把 UIActivityViewController 在 sheet 里 present，真机上弹不出来
/// （用户反馈"导出键坏的"）。走 SwiftUI 的 .sheet 承载它，由系统在最上层
/// VC 上 present，这是稳定路径。
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// 诊断日志页：实时显示所有模块日志，可复制 / 可导出文件
struct DiagnosticsView: View {
    @Environment(\.dismiss) var dismiss
    @State private var logText = ""
    @State private var copied = false
    @State private var sharePayload: SharePayload?
    @State private var exportFailed = false
    @State private var showClearConfirmation = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(logText)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .textSelection(.enabled)
            }
            .navigationTitle("诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("导出") { exportFile() }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button("清空", role: .destructive) { showClearConfirmation = true }
                    Button("复制") {
                        UIPasteboard.general.string = Diagnostics.shared.exportText()
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copied = false
                        }
                    }
                }
            }
            .overlay(alignment: .center) {
                if copied {
                    Text("已复制到剪贴板（\(Diagnostics.shared.lineCount) 条）")
                        .font(.system(size: 14))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.8))
                        .cornerRadius(10)
                }
                if exportFailed {
                    Text("导出失败：无法写入临时文件")
                        .font(.system(size: 14))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.red.opacity(0.85))
                        .cornerRadius(10)
                }
            }
            // 拉满全高：默认半高 sheet 一屏只露几十行，往上拖很别扭
            .presentationDetents([.large])
            .sheet(item: $sharePayload) { payload in
                ShareSheet(items: payload.items)
            }
            .confirmationDialog("清空全部诊断日志？", isPresented: $showClearConfirmation,
                                titleVisibility: .visible) {
                Button("清空日志", role: .destructive) {
                    Diagnostics.shared.clear()
                    logText = Diagnostics.shared.exportText()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("此操作会删除此前保存的日志，无法撤销。")
            }
            .onAppear {
                logText = Diagnostics.shared.exportText()
                Diagnostics.shared.onUpdate = { line in
                    logText.append(line + "\n")
                }
            }
            .onDisappear {
                // 必须解绑：否则关掉页面后日志还在往一个死视图里灌，内存白涨
                Diagnostics.shared.onUpdate = nil
            }
        }
    }

    /// 导出：完整报告写成 .txt，走系统分享（AirDrop / 存文件 / 微信均可）
    private func exportFile() {
        guard let url = Diagnostics.shared.exportFileURL() else {
            exportFailed = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exportFailed = false }
            return
        }
        // 内容与呈现合成一次原子更新，避免第一次弹出空壳
        sharePayload = SharePayload(items: [url])
    }
}
