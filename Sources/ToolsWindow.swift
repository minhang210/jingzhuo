import AppKit
import SwiftUI

// 小工具窗口：UUID、时间戳、随机字符串、JSON 四个工具页签。
// 逻辑全部走 ToolsCore，界面只做输入收集与结果展示。
// 说明：状态放在 ObservableObject 而非 @State，规避命令行 swiftc 直编时 SwiftUI 宏插件不可用的问题（与 SettingsView 同一模式）。
final class ToolsModel: ObservableObject {
    enum Tool: String, CaseIterable {
        case uuid = "UUID"
        case timestamp = "时间戳"
        case random = "随机字符串"
        case json = "JSON"
    }

    @Published var tool: Tool = .uuid
    @Published var status = "准备就绪"
    @Published var statusIsError = false

    // UUID
    @Published var uuidCount = "1"
    @Published var uuidHyphenated = false
    @Published var uuidOutput = ""

    // 时间戳
    @Published var timestampOutput = ToolsCore.timestampText()

    // 随机字符串
    @Published var randomLength = "16"
    @Published var randomCount = "1"
    @Published var randomCharset: ToolsCore.RandomCharset = .lettersDigits
    @Published var randomOutput = ""

    // JSON
    @Published var jsonInput = "{\"name\":\"净桌\",\"items\":[1,2,3]}"
    @Published var jsonOutput = ""

    func setStatus(_ text: String, error: Bool) {
        status = text
        statusIsError = error
    }

    func switchTool(_ newTool: Tool) {
        tool = newTool
        setStatus("准备就绪", error: false)
    }

    func generateUUIDs() {
        let count = Int(uuidCount.trimmingCharacters(in: .whitespaces)) ?? 0
        guard let result = ToolsCore.uuids(count: count, hyphenated: uuidHyphenated) else {
            setStatus("生成数量请输入 1 到 1000 之间的整数。", error: true)
            return
        }
        uuidOutput = result
        setStatus("已生成 \(count) 个 UUID", error: false)
    }

    func clearUUID() {
        uuidOutput = ""
        setStatus("已清空 UUID 结果", error: false)
    }

    func refreshTimestamp() {
        timestampOutput = ToolsCore.timestampText()
        setStatus("已刷新当前时间", error: false)
    }

    func clearTimestamp() {
        timestampOutput = ""
        setStatus("已清空时间戳结果", error: false)
    }

    func generateRandom() {
        let length = Int(randomLength.trimmingCharacters(in: .whitespaces)) ?? 0
        let count = Int(randomCount.trimmingCharacters(in: .whitespaces)) ?? 0
        guard let result = ToolsCore.randomStrings(length: length, count: count, charset: randomCharset) else {
            setStatus("长度和数量请输入 1 到合理上限的正整数。", error: true)
            return
        }
        randomOutput = result
        setStatus("已生成 \(count) 条随机字符串", error: false)
    }

    func clearRandom() {
        randomOutput = ""
        setStatus("已清空随机字符串结果", error: false)
    }

    func processJSON(pretty: Bool) {
        switch ToolsCore.processJSON(jsonInput, pretty: pretty) {
        case .formatted(let text): jsonOutput = text; setStatus("JSON 已格式化", error: false)
        case .compacted(let text): jsonOutput = text; setStatus("JSON 已压缩", error: false)
        case .invalid(let message): setStatus(message, error: true)
        }
    }

    func clearJSON() {
        jsonInput = ""
        jsonOutput = ""
        setStatus("已清空 JSON 内容", error: false)
    }

    // 直接写入系统剪贴板，不依赖「编辑」菜单的 ⌘C 派发。
    func copy(_ text: String, label: String) {
        guard !text.isEmpty else {
            setStatus("没有可复制的内容。", error: true)
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            setStatus("复制失败，请重试。", error: true)
            return
        }
        setStatus("已复制\(label)", error: false)
    }
}

enum AppTab {
    case desk, tools
}

final class TabRouter: ObservableObject {
    // 默认页是小工具页：用户打开的净桌窗口除非明确点了设置（菜单、⌘,），否则落在工具页。
    @Published var tab: AppTab = .tools
}

struct MainTabsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var toolsModel: ToolsModel
    @ObservedObject var router: TabRouter

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            Group {
                switch router.tab {
                case .desk: SettingsView(model: model)
                case .tools: ToolsView(model: toolsModel)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 340, minHeight: 300)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var tabBar: some View {
        HStack(spacing: 8) {
            tabButton("净桌", tab: .desk)
            tabButton("小工具", tab: .tools)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    private func tabButton(_ title: String, tab: AppTab) -> some View {
        let selected = router.tab == tab
        return Text(title)
            .font(.system(size: 13, weight: selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(selected ? Color(nsColor: .controlBackgroundColor) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Color.primary.opacity(0.18) : Color.clear))
            .contentShape(Rectangle())
            .onTapGesture { router.tab = tab }
            .accessibilityLabel(title)
            .accessibilityValue(selected ? "已选择" : "未选择")
            .accessibilityAddTraits(.isButton)
    }
}

struct ToolsView: View {
    @ObservedObject var model: ToolsModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("工具", selection: Binding(
                get: { model.tool },
                set: { model.switchTool($0) })) {
                ForEach(ToolsModel.Tool.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 14)
            Divider().padding(.top, 10)
            Group {
                switch model.tool {
                case .uuid: uuidPage
                case .timestamp: timestampPage
                case .random: randomPage
                case .json: jsonPage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Text(model.status)
                    .foregroundStyle(model.statusIsError ? Color.red : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Text("本地运行 · 数据不上传")
                    .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .font(.callout)
        }
        .frame(minWidth: 460, minHeight: 420)
    }

    // MARK: - UUID

    private var uuidPage: some View {
        VStack(spacing: 10) {
            HStack {
                Text("生成数量")
                TextField("1", text: $model.uuidCount).frame(width: 70)
                Text("个")
                Spacer()
                Text("格式")
                Toggle("带横杠", isOn: $model.uuidHyphenated)
                    .toggleStyle(.checkbox)
                    .help("勾选时保留 UUID 中的横杠，否则输出 32 位无横杠格式")
                Text(model.uuidHyphenated ? "带横杠" : "无横杠").foregroundStyle(.secondary)
            }
            hint("每行一个结果，可以拖选复制，或点「复制结果」整段复制。")
            outputBox("生成结果", text: $model.uuidOutput)
            actionBar(primary: "生成 UUID", primaryAction: { model.generateUUIDs() },
                      copyAction: { model.copy(model.uuidOutput, label: " UUID 结果") },
                      clearAction: { model.clearUUID() })
        }
        .padding(16)
    }

    // MARK: - 时间戳

    private var timestampPage: some View {
        VStack(spacing: 10) {
            hint("点击刷新，获取当前本地时间、Unix 秒级时间戳和毫秒级时间戳。")
            outputBox("当前时间", text: $model.timestampOutput)
            actionBar(primary: "刷新时间", primaryAction: { model.refreshTimestamp() },
                      copyAction: { model.copy(model.timestampOutput, label: "时间戳") },
                      clearAction: { model.clearTimestamp() })
        }
        .padding(16)
    }

    // MARK: - 随机字符串

    private var randomPage: some View {
        VStack(spacing: 10) {
            HStack {
                Text("长度")
                TextField("16", text: $model.randomLength).frame(width: 60)
                Text("位")
                Text("数量").padding(.leading, 8)
                TextField("1", text: $model.randomCount).frame(width: 60)
                Text("个")
                Spacer(minLength: 0)
            }
            HStack {
                Text("字符集")
                Picker("字符集", selection: $model.randomCharset) {
                    ForEach(ToolsCore.RandomCharset.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
                Spacer(minLength: 0)
            }
            hint("每行生成一条随机字符串，使用系统安全随机源。")
            outputBox("生成结果", text: $model.randomOutput)
            actionBar(primary: "生成字符串", primaryAction: { model.generateRandom() },
                      copyAction: { model.copy(model.randomOutput, label: "随机字符串") },
                      clearAction: { model.clearRandom() })
        }
        .padding(16)
    }

    // MARK: - JSON

    private var jsonPage: some View {
        VStack(spacing: 10) {
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 6) {
                    Text("输入 JSON").frame(maxWidth: .infinity, alignment: .leading)
                    outputEditor(text: $model.jsonInput)
                }
                VStack(spacing: 6) {
                    Text("处理结果").frame(maxWidth: .infinity, alignment: .leading)
                    outputEditor(text: $model.jsonOutput)
                }
            }
            HStack {
                Spacer()
                Button("清空") { model.clearJSON() }
                if !model.jsonOutput.isEmpty {
                    Button("复制结果") { model.copy(model.jsonOutput, label: " JSON 结果") }
                        .help("把处理结果整段写入系统剪贴板")
                }
                Button("压缩 JSON") { model.processJSON(pretty: false) }
                Button("格式化 JSON") { model.processJSON(pretty: true) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    // MARK: - 复用组件

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func outputBox(_ title: String, text: Binding<String>) -> some View {
        VStack(spacing: 6) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            outputEditor(text: text)
        }
    }

    private func outputEditor(text: Binding<String>) -> some View {
        TextEditor(text: text)
            .font(.system(.body, design: .monospaced))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
            .background(Color(nsColor: .textBackgroundColor).clipShape(RoundedRectangle(cornerRadius: 6)))
    }

    private func actionBar(primary: String, primaryAction: @escaping () -> Void,
                           copyAction: (() -> Void)? = nil, clearAction: @escaping () -> Void) -> some View {
        HStack {
            Spacer()
            if let copyAction {
                Button("复制结果", action: copyAction)
                    .help("把结果整段写入系统剪贴板")
            }
            Button("清空", action: clearAction)
            Button(primary, action: primaryAction).keyboardShortcut(.defaultAction)
        }
    }
}
