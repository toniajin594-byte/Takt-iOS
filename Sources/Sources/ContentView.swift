import SwiftUI
import Combine

// MARK: - 数据模型
enum TaskCategory: String, CaseIterable, Identifiable, Codable {
    case must = "必须做"
    case want = "想做"
    case interrupt = "沟通打断"
    case chore = "杂务"
    case rest = "休息摸鱼"

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .must: return .red
        case .want: return .blue
        case .interrupt: return .orange
        case .chore: return .purple
        case .rest: return .green
        }
    }
}

enum FinishTag: String, CaseIterable, Identifiable, Codable {
    case done = "完成"
    case stuck = "卡住了"
    case interrupted = "被打断"
    case quit = "不想干了"

    var id: String { rawValue }
}

struct TimeEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var category: TaskCategory
    var startTime: Date
    var endTime: Date
    var tag: FinishTag
    var note: String = ""

    var durationMinutes: Int {
        max(1, Int(round(endTime.timeIntervalSince(startTime) / 60)))
    }

    var timeRangeString: String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return "\(f.string(from: startTime))–\(f.string(from: endTime))"
    }

    var markdownLine: String {
        let notePart = note.isEmpty ? "" : " | \(note)"
        return "- \(timeRangeString) (\(durationMinutes)m) | \(category.rawValue) | \(title) | #\(tag.rawValue)\(notePart)"
    }
}

struct ActiveTask: Codable {
    var title: String
    var category: TaskCategory
    var startTime: Date
}

// MARK: - 核心状态与存储（纯文本按天落盘）
@MainActor
final class TaktStore: ObservableObject {
    @Published var entries: [TimeEntry] = []
    @Published var activeTask: ActiveTask?
    @Published var lastFinishedTask: (title: String, category: TaskCategory)?
    @Published var now = Date()
    @Published var pendingAwayGap: (start: Date, end: Date)?

    private var timer: AnyCancellable?
    private let activeKey = "takt_active_task"
    private let entriesKey = "takt_entries_today"
    private let lastDayKey = "takt_last_day"

    init() {
        loadState()
        timer = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] date in
                self?.now = date
            }
    }

    var todayString: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    var markdownFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let taktDir = docs.appendingPathComponent("Takt", isDirectory: true)
        try? FileManager.default.createDirectory(at: taktDir, withIntermediateDirectories: true)
        return taktDir.appendingPathComponent("\(todayString).md")
    }

    var markdownContent: String {
        var lines = ["# \(todayString)", ""]
        for entry in entries.sorted(by: { $0.startTime < $1.startTime }) {
            lines.append(entry.markdownLine)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func startTask(title: String, category: TaskCategory) {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^-\\s+", with: "", options: .regularExpression)
        guard !cleaned.isEmpty else { return }

        if activeTask != nil {
            finishCurrent(tag: .interrupted, note: "切换新任务")
        }
        activeTask = ActiveTask(title: cleaned, category: category, startTime: Date())
        saveState()
    }

    func resumeLastTask() {
        guard let last = lastFinishedTask else { return }
        startTask(title: last.title, category: last.category)
    }

    func finishCurrent(tag: FinishTag, note: String = "") {
        guard let active = activeTask else { return }
        let entry = TimeEntry(
            title: active.title,
            category: active.category,
            startTime: active.startTime,
            endTime: Date(),
            tag: tag,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        entries.append(entry)
        lastFinishedTask = (active.title, active.category)
        activeTask = nil
        saveState()
        writeMarkdownToDisk()
    }

    /// 事后切分：把最近 minutes 分钟划给其他分类，原任务无缝继续
    func splitRecent(minutes: Int, to category: TaskCategory, title: String) {
        guard var active = activeTask else { return }
        let now = Date()
        let splitStart = max(active.startTime, now.addingTimeInterval(-Double(minutes * 60)))
        if splitStart > active.startTime {
            entries.append(TimeEntry(
                title: active.title,
                category: active.category,
                startTime: active.startTime,
                endTime: splitStart,
                tag: .interrupted,
                note: "切分前"
            ))
        }
        entries.append(TimeEntry(
            title: title,
            category: category,
            startTime: splitStart,
            endTime: now,
            tag: .done,
            note: "事后切分"
        ))
        active.startTime = now
        activeTask = active
        saveState()
        writeMarkdownToDisk()
    }

    func addManualEntry(title: String, category: TaskCategory, start: Date, end: Date, note: String = "") {
        guard end > start else { return }
        entries.append(TimeEntry(
            title: title,
            category: category,
            startTime: start,
            endTime: end,
            tag: .done,
            note: note
        ))
        entries.sort { $0.startTime < $1.startTime }
        saveState()
        writeMarkdownToDisk()
    }

    func deleteEntry(_ entry: TimeEntry) {
        entries.removeAll { $0.id == entry.id }
        saveState()
        writeMarkdownToDisk()
    }

    // 上下午分类耗时统计（分钟）
    func categoryMinutes(isAfternoon: Bool) -> [TaskCategory: Int] {
        var result: [TaskCategory: Int] = [:]
        let cal = Calendar.current
        for e in entries {
            let hour = cal.component(.hour, from: e.startTime)
            let match = isAfternoon ? (hour >= 12) : (hour < 12)
            if match {
                result[e.category, default: 0] += e.durationMinutes
            }
        }
        return result
    }

    private func writeMarkdownToDisk() {
        try? markdownContent.write(to: markdownFileURL, atomically: true, encoding: .utf8)
    }

    private func saveState() {
        let ud = UserDefaults.standard
        if let active = activeTask, let data = try? JSONEncoder().encode(active) {
            ud.set(data, forKey: activeKey)
        } else {
            ud.removeObject(forKey: activeKey)
        }
        if let data = try? JSONEncoder().encode(entries) {
            ud.set(data, forKey: entriesKey)
        }
        ud.set(todayString, forKey: lastDayKey)
    }

    private func loadState() {
        let ud = UserDefaults.standard
        if ud.string(forKey: lastDayKey) == todayString,
           let data = ud.data(forKey: entriesKey),
           let decoded = try? JSONDecoder().decode([TimeEntry].self, from: data) {
            entries = decoded
        }
        if let data = ud.data(forKey: activeKey),
           let decoded = try? JSONDecoder().decode(ActiveTask.self, from: data) {
            activeTask = decoded
        }
        writeMarkdownToDisk()
    }
}

// MARK: - 主界面
struct ContentView: View {
    @StateObject private var store = TaktStore()
    @Environment(\.scenePhase) private var scenePhase

    @State private var inputTitle = ""
    @State private var selectedCategory: TaskCategory = .must
    @State private var finishNote = ""
    @State private var showManualSheet = false
    @State private var showExportSheet = false
    @State private var lastBackgroundDate: Date?

    var body: some View {
        NavigationStack {
            List {
                // 上下午对照镜子
                Section {
                    VStack(spacing: 10) {
                        DistributionBar(title: "上午 (<12:00)", data: store.categoryMinutes(isAfternoon: false))
                        DistributionBar(title: "下午 (≥12:00)", data: store.categoryMinutes(isAfternoon: true))
                    }
                    .padding(.vertical, 4)
                }

                // 离开补录轻提示
                if let gap = store.pendingAwayGap {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("检测到离开约 \(max(1, Int(gap.end.timeIntervalSince(gap.start) / 60))) 分钟")
                                .font(.subheadline.weight(.medium))
                            HStack {
                                Button("归为沟通") {
                                    store.addManualEntry(title: "沟通/处理消息", category: .interrupt, start: gap.start, end: gap.end)
                                    store.pendingAwayGap = nil
                                }
                                .buttonStyle(.bordered)
                                Button("归为休息") {
                                    store.addManualEntry(title: "离开休息", category: .rest, start: gap.start, end: gap.end)
                                    store.pendingAwayGap = nil
                                }
                                .buttonStyle(.bordered)
                                Button("忽略", role: .cancel) {
                                    store.pendingAwayGap = nil
                                }
                                .buttonStyle(.borderless)
                            }
                            .font(.caption)
                        }
                    }
                }

                // 当前锚点 / 新建任务
                Section("当前节拍") {
                    if let active = store.activeTask {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Circle().fill(active.category.color).frame(width: 10, height: 10)
                                Text(active.category.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(active.category.color)
                                Spacer()
                                Text(elapsedString(from: active.startTime, to: store.now))
                                    .font(.system(.title3, design: .monospaced).weight(.semibold))
                            }

                            Text(active.title)
                                .font(.headline)

                            TextField("可选短备注（如：看到微信）", text: $finishNote)
                                .textFieldStyle(.roundedBorder)
                                .font(.subheadline)

                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                                ForEach(FinishTag.allCases) { tag in
                                    Button(tag.rawValue) {
                                        store.finishCurrent(tag: tag, note: finishNote)
                                        finishNote = ""
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(tag == .done ? .green : .secondary)
                                    .font(.subheadline)
                                }
                            }

                            Menu("事后切分（划给打断/摸鱼）") {
                                ForEach([5, 10, 15, 20, 30], id: \.self) { m in
                                    Button("最近 \(m) 分钟 → 沟通打断") {
                                        store.splitRecent(minutes: m, to: .interrupt, title: "沟通打断")
                                    }
                                    Button("最近 \(m) 分钟 → 休息摸鱼") {
                                        store.splitRecent(minutes: m, to: .rest, title: "休息摸鱼")
                                    }
                                }
                            }
                            .font(.caption)
                        }
                        .padding(.vertical, 4)
                    } else {
                        VStack(spacing: 12) {
                            TextField("此刻要专注的一件事…", text: $inputTitle)
                                .textFieldStyle(.roundedBorder)
                                .submitLabel(.go)
                                .onSubmit {
                                    store.startTask(title: inputTitle, category: selectedCategory)
                                    inputTitle = ""
                                }

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(TaskCategory.allCases) { cat in
                                        Button {
                                            selectedCategory = cat
                                        } label: {
                                            Text(cat.rawValue)
                                                .font(.caption.weight(.medium))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(selectedCategory == cat ? cat.color : cat.color.opacity(0.12))
                                                .foregroundStyle(selectedCategory == cat ? .white : cat.color)
                                                .clipShape(Capsule())
                                        }
                                    }
                                }
                            }

                            HStack {
                                Button("开始计时") {
                                    store.startTask(title: inputTitle, category: selectedCategory)
                                    inputTitle = ""
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(inputTitle.trimmingCharacters(in: .whitespaces).isEmpty)

                                if let last = store.lastFinishedTask {
                                    Button("继续：\(last.title)") {
                                        store.resumeLastTask()
                                    }
                                    .buttonStyle(.bordered)
                                    .lineLimit(1)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                // 今日流水
                Section("今日流水（\(store.entries.count) 条）") {
                    if store.entries.isEmpty {
                        Text("还没有记录，开始今天的第一拍吧。")
                            .foregroundStyle(.secondary)
                            .font(.subheadline)
                    } else {
                        ForEach(store.entries.reversed()) { entry in
                            HStack(alignment: .top, spacing: 10) {
                                Circle()
                                    .fill(entry.category.color)
                                    .frame(width: 8, height: 8)
                                    .padding(.top, 6)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title)
                                        .font(.subheadline.weight(.medium))
                                    Text("\(entry.timeRangeString) · \(entry.durationMinutes)m · #\(entry.tag.rawValue)\(entry.note.isEmpty ? "" : " · \(entry.note)")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    store.startTask(title: entry.title, category: entry.category)
                                } label: {
                                    Image(systemName: "play.fill")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                            }
                            .swipeActions {
                                Button("删除", role: .destructive) {
                                    store.deleteEntry(entry)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Takt")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showExportSheet = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showManualSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showManualSheet) {
                ManualEntrySheet { title, cat, start, end, note in
                    store.addManualEntry(title: title, category: cat, start: start, end: end, note: note)
                }
            }
            .sheet(isPresented: $showExportSheet) {
                ShareSheet(items: [store.markdownFileURL])
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    lastBackgroundDate = Date()
                } else if phase == .active, let bg = lastBackgroundDate {
                    let gap = Date().timeIntervalSince(bg)
                    if store.activeTask == nil && gap >= 300 {
                        store.pendingAwayGap = (bg, Date())
                    }
                    lastBackgroundDate = nil
                }
            }
        }
    }

    private func elapsedString(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

// MARK: - 上下午分布条
struct DistributionBar: View {
    let title: String
    let data: [TaskCategory: Int]

    var total: Int { max(1, data.values.reduce(0, +)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption.weight(.medium))
                Spacer()
                Text("\(data.values.reduce(0, +))m").font(.caption).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                HStack(spacing: 1) {
                    if data.isEmpty {
                        RoundedRectangle(cornerRadius: 4).fill(Color.gray.opacity(0.15))
                    } else {
                        ForEach(TaskCategory.allCases) { cat in
                            if let mins = data[cat], mins > 0 {
                                Rectangle()
                                    .fill(cat.color)
                                    .frame(width: geo.size.width * CGFloat(mins) / CGFloat(total))
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .frame(height: 10)
        }
    }
}

// MARK: - 手动补录弹窗
struct ManualEntrySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var category: TaskCategory = .must
    @State private var start = Date().addingTimeInterval(-1800)
    @State private var end = Date()
    @State private var note = ""

    let onSave: (String, TaskCategory, Date, Date, String) -> Void

    var body: some View {
        NavigationStack {
            Form {
                TextField("任务名称", text: $title)
                Picker("分类", selection: $category) {
                    ForEach(TaskCategory.allCases) { cat in
                        Text(cat.rawValue).tag(cat)
                    }
                }
                DatePicker("开始时间", selection: $start, displayedComponents: .hourAndMinute)
                DatePicker("结束时间", selection: $end, displayedComponents: .hourAndMinute)
                TextField("备注（可选）", text: $note)
            }
            .navigationTitle("手动补录")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(title, category, start, end, note)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || end <= start)
                }
            }
        }
    }
}

// MARK: - 系统分享导出 Markdown
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
