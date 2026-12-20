// Seedo/AI/AIService.swift
import Foundation

final class AIService {
    static let shared = AIService()
    private init() {}

    private var baseURL: String {
        let raw = AppDatabase.shared.setting(for: "ai_base_url") ?? "https://api.openai.com/v1"
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
    }

    private var model: String {
        let raw = AppDatabase.shared.setting(for: "ai_model") ?? "gpt-4o-mini"
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "gpt-4o-mini" : trimmed
    }

    /// Generates a summary for the given period (does NOT persist).
    func generateSummary(
        context: SummaryContext,
        periodLabel: String,
        completion: @escaping (Result<DailySummary, Error>) -> Void
    ) {
        let systemPrompt = """
你是效能复盘专家。根据用户数据生成深度工作复盘报告。严格用 Markdown 输出，不解释，不废话：
  ## 工具磨刀时间
  量化非核心行为耗时

  ## 核心产出时间
  量化核心目标产出

  ## 效能比率
  核心时间占比 + 一句评价

  ## 效能痛点
  列出主要低效原因

  ## 目标进度
  ✅/❌ 对比计划完成度

  ## 明日前三专注块
  09:00-10:30 | 90m | 任务名（最小阻力原则）
  ---
SCORE: X（1-5 整数评分，1 最低，5 最高）
KEYWORDS: 关键字1, 关键字2, 关键字3
"""
        let userContent = buildPrompt(context: context, periodLabel: periodLabel)
        performChatRequest(systemPrompt: systemPrompt, userContent: userContent, timeout: 60) { result in
            switch result {
            case .success(let content):
                let summary = self.parseSummary(date: context.dateRange, content: content)
                completion(.success(summary))
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    /// Generates Top 3 prioritized tasks based on context.
    func generateCoachTasks(
        context: SummaryContext,
        completion: @escaping (Result<[String], Error>) -> Void
    ) {
        let systemPrompt = """
        你是效能教练。你的任务是分析用户的长期愿景、月度计划、今日目标以及当下的实际执行情况，为用户生成当下最值得投入的 Top 3 任务。原则：最小阻力、核心产出、直击执行痛点。
        规则：
        1. 必须针对性强，能直击当前的执行痛点。
        2. 任务描述要具体、可操作。
        3. 请严格按照以下格式输出 3 个任务，控制字数5~8个汉字，不要解释，每个任务一行：
        TASK: 任务描述1
        TASK: 任务描述2
        TASK: 任务描述3
        """

        let userContent = buildPrompt(context: context, periodLabel: "当前执行力分析")
        performChatRequest(systemPrompt: systemPrompt, userContent: userContent, timeout: 30) { result in
            switch result {
            case .success(let content):
                completion(.success(self.parseCoachTasks(content: content)))
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    private func parseCoachTasks(content: String) -> [String] {
        var tasks: [String] = []
        for line in content.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("TASK:") {
                let task = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if !task.isEmpty {
                    tasks.append(task)
                }
            }
        }
        return Array(tasks.prefix(3))
    }

    /// Generates a short summary for a specific session based on app usage.
    func generateSessionSummary(
        startTs: Int64,
        endTs: Int64,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let store = EventStore()
            let apps = (try? store.topApps(startMs: startTs, endMs: endTs, limit: 15)) ?? []
            let urls = (try? store.topURLs(startMs: startTs, endMs: endTs, limit: 10)) ?? []

            let systemPrompt = """
            你是效能复盘助手。请根据用户在一段时间内使用的主要应用及其时长（以及浏览器访问的网址），用一句话生成一个简短精炼的活动总结（约10-30字），描述用户主要在做什么。
            直接输出这段总结内容，不要任何前缀或解释。
            """

            var userContent = "活动期间应用使用统计：\n"
            if apps.isEmpty {
                userContent += "无明显应用使用记录（可能在阅读、开会或离开电脑）。"
            } else {
                for app in apps {
                    let am = max(1, Int(app.totalSecs) / 60)
                    userContent += "- \(app.appOrDomain): \(am)分钟\n"
                }
            }
            if !urls.isEmpty {
                userContent += "\n浏览器访问网址（按时长排序）：\n"
                for item in urls {
                    let am = max(1, Int(item.totalSecs) / 60)
                    userContent += "- \(item.url): \(am)分钟\n"
                }
            }

            self.performChatRequest(systemPrompt: systemPrompt, userContent: userContent, timeout: 30) { result in
                DispatchQueue.main.async {
                    completion(result.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                }
            }
        }
    }

    private func performChatRequest(
        systemPrompt: String,
        userContent: String,
        timeout: TimeInterval,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard let apiKey = KeychainHelper.loadAPIKey(), !apiKey.isEmpty else {
            completion(.failure(AIError.noAPIKey))
            return
        }

        let currentBaseURL = baseURL
        let currentModel = model
        let isAnthropic = currentBaseURL.lowercased().contains("anthropic.com")

        let endpointString = isAnthropic ? "\(currentBaseURL)/messages" : "\(currentBaseURL)/chat/completions"
        guard let url = URL(string: endpointString),
              url.scheme == "https" || url.scheme == "http" else {
            completion(.failure(AIError.invalidConfig))
            return
        }

        let body: [String: Any]
        if isAnthropic {
            body = [
                "model": currentModel,
                "max_tokens": 2048,
                "system": systemPrompt,
                "messages": [
                    ["role": "user", "content": userContent]
                ]
            ]
        } else {
            body = [
                "model": currentModel,
                "stream": false,
                "messages": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": userContent]
                ]
            ]
        }

        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            completion(.failure(AIError.invalidConfig))
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if isAnthropic {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData
        request.timeoutInterval = timeout

        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                completion(.failure(error))
                return
            }

            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data else {
                completion(.failure(AIError.badResponse))
                return
            }

            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if statusCode < 200 || statusCode >= 300 {
                let apiMessage = (json?["error"] as? [String: Any])?["message"] as? String
                    ?? String(data: data, encoding: .utf8)
                completion(.failure(AIError.httpError(statusCode: statusCode, message: apiMessage)))
                return
            }

            if isAnthropic {
                if let blocks = json?["content"] as? [[String: Any]] {
                    let text = blocks
                        .filter { ($0["type"] as? String) == "text" }
                        .compactMap { $0["text"] as? String }
                        .joined(separator: "\n")
                    if !text.isEmpty {
                        completion(.success(text))
                        return
                    }
                }
                completion(.failure(AIError.badResponse))
            } else {
                guard let choices = json?["choices"] as? [[String: Any]],
                      let message = choices.first?["message"] as? [String: Any],
                      let content = message["content"] as? String else {
                    completion(.failure(AIError.badResponse))
                    return
                }
                completion(.success(content))
            }
        }.resume()
    }

    /// Persists a summary (overwriting any existing row with the same date/periodKey)
    /// and posts `.dailySummaryDidSave` so the Log view can refresh.
    func persistSummary(_ summary: DailySummary) throws {
        try WorkSessionStore().saveSummary(summary)
        NotificationCenter.default.post(name: .dailySummaryDidSave, object: nil)
    }

    // MARK: - Helpers

    private func buildPrompt(context: SummaryContext, periodLabel: String) -> String {
        var lines = ["时间范围：\(periodLabel)", ""]
        
        // 1. Digital Activity (All-app baseline)
        let totalSecs = context.topApps.reduce(0) { $0 + $1.totalSecs }
        let h = Int(totalSecs) / 3600
        let m = (Int(totalSecs) % 3600) / 60
        lines += ["# 基础电脑统计", "记录时长：\(h)h \(m)m"]
        
        lines += ["", "核心应用使用时长："]
        for (i, app) in context.topApps.prefix(12).enumerated() {
            let ah = Int(app.totalSecs) / 3600
            let am = (Int(app.totalSecs) % 3600) / 60
            lines.append("\(i+1). \(app.appOrDomain) - \(ah)h \(am)m")
        }

        // 2. Focused Work Sessions (Unified Auto + Manual)
        if !context.workSessions.isEmpty {
            lines += ["", "# 工作实绩 (专注会话 & 手动记录)", "共计：\(context.workSessions.count) 段"]
            for ws in context.workSessions.sorted(by: { $0.startTs < $1.startTs }) {
                let start = Date(timeIntervalSince1970: Double(ws.startTs) / 1000)
                let timeStr = AIService.timeFormatter.string(from: start)
                let typePrefix = ws.isManual ? "[手动]" : "[自动]"
                // v1.3.9+: ws.summary is title, ws.title is note
                let label = ws.summary.isEmpty ? (ws.title.isEmpty ? "未记录活动" : ws.title) : ws.summary
                lines.append("- \(typePrefix) \(timeStr) | \(Int(ws.durationSecs/60))m | \(label)")
                
                if !ws.summary.isEmpty && !ws.title.isEmpty {
                    lines.append("  背景/备注：\(ws.title)")
                }
            }
        }

        // 3. Goals/Plans Alignment
        if context.planDaily != nil || context.planMonthly != nil || context.planYearly != nil {
            lines += ["", "# 目标对齐 (Target Goals)", "请结合以下设定的目标评估："]
            if let d = context.planDaily, !d.isEmpty { lines.append("- 今日任务: \(d)") }
            if let m = context.planMonthly, !m.isEmpty { lines.append("- 本阶段计划: \(m)") }
            if let y = context.planYearly, !y.isEmpty { lines.append("- 长期愿景: \(y)") }
        }

        return lines.joined(separator: "\n")
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private func parseSummary(date: String, content: String) -> DailySummary {
        var score = 0
        var keywords = ""
        var bodyLines: [String] = []

        // Robust parsing for SCORE: X and KEYWORDS: ...
        for line in content.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("SCORE:") {
                let val = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
                score = Int(val) ?? 0
            } else if trimmed.hasPrefix("KEYWORDS:") {
                keywords = trimmed.dropFirst(9).trimmingCharacters(in: .whitespaces)
            } else {
                bodyLines.append(line)
            }
        }

        return DailySummary(
            date: date,
            content: bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
            score: min(5, max(0, score)),
            keywords: keywords,
            createdAt: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }
}

extension Notification.Name {
    static let dailySummaryDidSave = Notification.Name("tech.seedo.dailySummaryDidSave")
    static let settingsDidSave     = Notification.Name("tech.seedo.settingsDidSave")
}

enum AIError: LocalizedError {
    case noAPIKey, invalidConfig, badResponse
    case httpError(statusCode: Int, message: String?)
    var errorDescription: String? {
        switch self {
        case .noAPIKey:      return "未配置 API Key，请先到设置中添加。"
        case .invalidConfig: return "AI 接口地址或配置无效。"
        case .badResponse:   return "AI 返回格式异常，请检查模型名称与接口地址。"
        case .httpError(let statusCode, let message):
            if let message, !message.isEmpty {
                return "AI 请求失败 (HTTP \(statusCode)): \(message)"
            }
            return "AI 请求失败 (HTTP \(statusCode))"
        }
    }
}
