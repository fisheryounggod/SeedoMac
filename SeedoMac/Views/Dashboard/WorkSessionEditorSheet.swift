// Seedo/Views/Dashboard/WorkSessionEditorSheet.swift
import SwiftUI

struct WorkSessionEditorSheet: View {
    @State var session: WorkSession
    let onSave: (WorkSession) -> Void
    let onCancel: () -> Void
    
    @State private var isGenerating = false

    private var startDate: Binding<Date> {
        Binding(
            get: { Date(timeIntervalSince1970: Double(session.startTs) / 1000) },
            set: { session.startTs = Int64($0.timeIntervalSince1970 * 1000) }
        )
    }

    private var endDate: Binding<Date> {
        Binding(
            get: { Date(timeIntervalSince1970: Double(session.endTs) / 1000) },
            set: { session.endTs = Int64($0.timeIntervalSince1970 * 1000) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SeedoPageHeading(title: session.isManual ? "编辑手动活动" : "编辑专注段",
                             subtitle: "补充细节，留住这段进展。", symbol: "square.and.pencil")
            
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("标题").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(action: generateAISummary) {
                            Label(isGenerating ? "生成中..." : "AI 一键生成", systemImage: "sparkles")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(SeedoStyle.accent)
                        .disabled(isGenerating)
                    }
                    TextField("这次活动的主要总结...", text: $session.summary)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("备注").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $session.title)
                        .font(.body)
                        .frame(minHeight: 100)
                        .padding(4)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.secondary.opacity(0.3))
                        )
                }
                
                HStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("开始时间").font(.caption).foregroundStyle(.secondary)
                        DatePicker("", selection: startDate, displayedComponents: [.date, .hourAndMinute])
                            .labelsHidden()
                            .datePickerStyle(.compact)
                    }
                    
                    VStack(alignment: .leading, spacing: 4) {
                        Text("结束时间").font(.caption).foregroundStyle(.secondary)
                        DatePicker("", selection: endDate, displayedComponents: [.date, .hourAndMinute])
                            .labelsHidden()
                            .datePickerStyle(.compact)
                    }
                }
                
                VStack(alignment: .leading, spacing: 4) {
                    Text("类别").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $session.categoryId) {
                        Text("未分类").tag(nil as String?)
                        ForEach(SessionCategory.all) { cat in
                            Label {
                                Text(cat.name)
                            } icon: {
                                Circle().fill(cat.color).frame(width: 8, height: 8)
                            }
                            .tag(cat.id as String?)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
            }

            if session.endTs <= session.startTs {
                Text("结束时间必须晚于开始时间。")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { onCancel() }.buttonStyle(SeedoButtonStyle())
                Button("保存") {
                    onSave(session)
                }
                    .buttonStyle(SeedoButtonStyle(prominent: true))
                    .disabled(session.endTs <= session.startTs)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(28)
        .frame(width: 480)
        .background(SeedoStyle.canvas)
        .tint(SeedoStyle.accent)
    }

    private func generateAISummary() {
        isGenerating = true
        AIService.shared.generateSessionSummary(startTs: session.startTs, endTs: session.endTs) { result in
            DispatchQueue.main.async {
                isGenerating = false
                switch result {
                case .success(let text):
                    if !text.isEmpty {
                        self.session.summary = text
                    }
                case .failure(let error):
                    print("AI Generate error: \(error)")
                }
            }
        }
    }
}
