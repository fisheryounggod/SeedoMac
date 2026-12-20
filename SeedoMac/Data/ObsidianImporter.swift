// Seedo/Data/ObsidianImporter.swift
import Foundation
import GRDB

/// Parses today's Obsidian daily note and upserts the parsed ` - HH:MM label`
/// lines as rows in the `offline_activities` table. Designed to be idempotent:
/// re-running on the same day skips rows that already exist (dedup by
/// `(start_ts, label)`).
///
/// Expected daily-note path: `{vault}/sources/diarys/{yyyyMMdd}.md` — matches
/// Fisher's actual vault layout.
final class ObsidianImporter {
    static let shared = ObsidianImporter()
    static let defaultImportPattern = #"^\s*-\s+(\d{1,2}):(\d{2})\s+#log/(\w+)\s+(.*?)\s*花了\s*(\d+)\s*分钟\s*$"#
    static let defaultDailyNoteTemplate = "sources/diarys/{yyyyMMdd}.md"
    private static let legacyBrokenDefaultPattern = #"^\s*-\s+(\d{1,2}):(\d{2})\s+(.+?)\s*$"#
    private init() {}

    /// Executes `block` with read/write access to the configured Obsidian vault,
    /// using the persisted security-scoped bookmark when available (required under App Sandbox).
    private func withVaultAccess<T>(_ block: (URL) throws -> T) throws -> T {
        if let bookmarkBase64 = AppDatabase.shared.setting(for: "obsidian_vault_bookmark"),
           let bookmarkData = Data(base64Encoded: bookmarkBase64) {
            var isStale = false
            if let scopedURL = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale, let refreshed = try? scopedURL.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    AppDatabase.shared.saveSetting(key: "obsidian_vault_bookmark", value: refreshed.base64EncodedString())
                }
                let accessing = scopedURL.startAccessingSecurityScopedResource()
                defer {
                    if accessing { scopedURL.stopAccessingSecurityScopedResource() }
                }
                return try block(scopedURL)
            }
        }

        guard let vault = AppDatabase.shared.setting(for: "obsidian_vault_path"),
              !vault.isEmpty else {
            throw ImportError.noVault
        }
        return try block(URL(fileURLWithPath: vault))
    }

    private func dailyNoteURL(in vaultURL: URL, for date: Date) -> URL {
        let rawTemplate = AppDatabase.shared.setting(for: "obsidian_daily_note_template")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let template = (rawTemplate?.isEmpty == false) ? rawTemplate! : Self.defaultDailyNoteTemplate

        let fmtCompact = DateFormatter()
        fmtCompact.locale = Locale(identifier: "en_US_POSIX")
        fmtCompact.dateFormat = "yyyyMMdd"

        let fmtISO = DateFormatter()
        fmtISO.locale = Locale(identifier: "en_US_POSIX")
        fmtISO.dateFormat = "yyyy-MM-dd"

        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        let yearStr = String(format: "%04d", comps.year ?? 2026)
        let monthStr = String(format: "%02d", comps.month ?? 1)
        let dayStr = String(format: "%02d", comps.day ?? 1)

        let relative = template
            .replacingOccurrences(of: "{yyyyMMdd}", with: fmtCompact.string(from: date))
            .replacingOccurrences(of: "{yyyy-MM-dd}", with: fmtISO.string(from: date))
            .replacingOccurrences(of: "{yyyy}", with: yearStr)
            .replacingOccurrences(of: "{MM}", with: monthStr)
            .replacingOccurrences(of: "{dd}", with: dayStr)

        return vaultURL.appendingPathComponent(relative)
    }

    /// Parses today's Obsidian daily note and upserts each matching line
    /// into `work_sessions`. Returns the number of NEW activities inserted.
    @discardableResult
    func importToday() throws -> Int {
        let today = Date()
        return try withVaultAccess { vaultURL in
            let fileURL = dailyNoteURL(in: vaultURL, for: today)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                throw ImportError.fileMissing(fileURL.path)
            }

            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let entries = parseEntries(content, day: today)
            return try upsertActivities(entries)
        }
    }

    // MARK: - Parsing

    struct ParsedEntry: Equatable {
        let startTs: Int64
        let durationSecs: Int64
        let title: String
        let categoryId: String?
    }

    /// Parses ` - HH:MM <label>` lines. Duration = time-to-next-entry (with a
    /// 30-minute default for the last entry of the day).
    ///
    /// Matching rules:
    /// - Line may have leading whitespace and must start with `-`
    /// - HH:MM must be 1–2 digit hour + 2 digit minute
    /// - Label must contain `#log` (case-insensitive) or `#记录`
    /// - Label is everything after the first run of whitespace, with tags stripped
    func parseEntries(_ content: String, day: Date) -> [ParsedEntry] {
        let customPattern = AppDatabase.shared.setting(for: "obsidian_import_regex")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern: String
        if let customPattern, !customPattern.isEmpty, customPattern != Self.legacyBrokenDefaultPattern {
            pattern = customPattern
        } else {
            pattern = Self.defaultImportPattern
        }
        
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.anchorsMatchLines]
        ) else {
            return []
        }

        let cal = Calendar.current
        var dayComps = cal.dateComponents([.year, .month, .day], from: day)
        let categories = SessionCategory.all

        var out: [ParsedEntry] = []
        let range = NSRange(content.startIndex..., in: content)
        regex.enumerateMatches(in: content, range: range) { match, _, _ in
            guard let m = match else { return }

            if m.numberOfRanges >= 6,
               let hRange = Range(m.range(at: 1), in: content),
               let mRange = Range(m.range(at: 2), in: content),
               let catRange = Range(m.range(at: 3), in: content),
               let titleRange = Range(m.range(at: 4), in: content),
               let durRange = Range(m.range(at: 5), in: content) {
                let hour = Int(content[hRange]) ?? -1
                let minute = Int(content[mRange]) ?? -1
                guard (0...23).contains(hour), (0...59).contains(minute) else { return }

                let categoryName = String(content[catRange]).trimmingCharacters(in: .whitespaces)
                let title = String(content[titleRange]).trimmingCharacters(in: .whitespaces)
                let durationMins = max(1, Int(content[durRange]) ?? 30)

                dayComps.hour = hour
                dayComps.minute = minute
                dayComps.second = 0
                guard let date = cal.date(from: dayComps) else { return }

                let categoryId = categories.first { $0.name == categoryName || $0.id == categoryName }?.id
                out.append(ParsedEntry(
                    startTs: Int64(date.timeIntervalSince1970 * 1000),
                    durationSecs: Int64(durationMins * 60),
                    title: title,
                    categoryId: categoryId
                ))
            } else if m.numberOfRanges >= 4,
                      let hRange = Range(m.range(at: 1), in: content),
                      let mRange = Range(m.range(at: 2), in: content),
                      let titleRange = Range(m.range(at: 3), in: content) {
                let hour = Int(content[hRange]) ?? -1
                let minute = Int(content[mRange]) ?? -1
                guard (0...23).contains(hour), (0...59).contains(minute) else { return }

                let rawTitle = String(content[titleRange]).trimmingCharacters(in: .whitespaces)
                guard !rawTitle.isEmpty else { return }

                dayComps.hour = hour
                dayComps.minute = minute
                dayComps.second = 0
                guard let date = cal.date(from: dayComps) else { return }

                out.append(ParsedEntry(
                    startTs: Int64(date.timeIntervalSince1970 * 1000),
                    durationSecs: 1800,
                    title: rawTitle,
                    categoryId: nil
                ))
            }
        }

        return out.sorted { $0.startTs < $1.startTs }
    }



    // MARK: - Upsert

    /// Inserts entries into `work_sessions`, skipping any row that already
    /// exists with the same `(start_ts, is_manual=true)`. Returns count of NEW inserts.
    private func upsertActivities(_ entries: [ParsedEntry]) throws -> Int {
        let store = WorkSessionStore()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        var inserted = 0
        for entry in entries {
            if try existsObsidianActivity(startTs: entry.startTs) {
                continue
            }
            var session = WorkSession(
                startTs: entry.startTs,
                endTs: entry.startTs + entry.durationSecs * 1000,
                topAppsJson: "[]",
                summary: "",
                outcome: "completed",
                createdAt: nowMs,
                isManual: true,
                title: entry.title,
                categoryId: entry.categoryId
            )
            try store.insert(&session, syncToObsidian: false)
            inserted += 1
        }
        return inserted
    }

    /// Appends the AI summary to the end of today's Obsidian daily note.
    /// Format: `- HH:mm #work CONTENT`
    func appendSummary(_ content: String) throws {
        try withVaultAccess { vaultURL in
            let fileURL = dailyNoteURL(in: vaultURL, for: Date())

            let tf = DateFormatter()
            tf.dateFormat = "HH:mm"
            tf.locale = Locale(identifier: "en_US_POSIX")
            let timeStr = tf.string(from: Date())

            let cleanContent = content.replacingOccurrences(of: "\n", with: " ")
            let line = "\n- \(timeStr) #work \(cleanContent)"
            try appendLine(line, to: fileURL)
        }
    }

    /// Appends a work session record to the session date's Obsidian daily note.
    func appendSession(_ session: WorkSession) throws {
        guard SessionCategory.find(session.categoryId).id != "none" else { return }

        let sessionDate = Date(timeIntervalSince1970: Double(session.startTs) / 1000)
        try withVaultAccess { vaultURL in
            let fileURL = dailyNoteURL(in: vaultURL, for: sessionDate)

            let tf = DateFormatter()
            tf.dateFormat = "HH:mm"
            tf.locale = Locale(identifier: "en_US_POSIX")
            let timeStr = tf.string(from: sessionDate)

            let totalMins = Int(session.durationSecs) / 60
            let durationStr: String
            if totalMins >= 60 {
                let h = totalMins / 60
                let m = totalMins % 60
                durationStr = m > 0 ? "\(h)小时\(m)分钟" : "\(h)小时"
            } else {
                durationStr = "\(max(1, totalMins))分钟"
            }

            let category = SessionCategory.find(session.categoryId).name.replacingOccurrences(of: " ", with: "")
            let title = session.title.isEmpty ? (session.summary.isEmpty ? "专注" : session.summary) : session.title
            let summary = session.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            let summaryPart = summary.isEmpty || summary == title ? "" : summary

            // Format: - HH:mm #seedo/分类 {{summary}}花了{{X}}分钟：{{Title}}
            let line = "\n- \(timeStr) #seedo/\(category) \(summaryPart)花了\(durationStr)：\(title)"
            try appendLine(line, to: fileURL)
            print("[ObsidianImporter] Appended session to \(fileURL.lastPathComponent): \(line.trimmingCharacters(in: .newlines))")
        }
    }

    private func appendLine(_ line: String, to fileURL: URL) throws {
        let dir = fileURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try line.trimmingCharacters(in: .newlines).appending("\n").write(to: fileURL, atomically: true, encoding: .utf8)
        } else {
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { handle.closeFile() }
            handle.seekToEndOfFile()
            if let data = line.data(using: .utf8) {
                handle.write(data)
            }
        }
    }

    private func existsObsidianActivity(startTs: Int64) throws -> Bool {
        try AppDatabase.shared.pool.read { d in
            let count = try WorkSession
                .filter(Column("start_ts") == startTs && Column("is_manual") == true)
                .fetchCount(d)
            return count > 0
        }
    }

    // MARK: - Errors

    enum ImportError: LocalizedError {
        case noVault
        case fileMissing(String)

        var errorDescription: String? {
            switch self {
            case .noVault:
                return "Obsidian vault 路径未配置。请到设置里选择。"
            case .fileMissing(let path):
                return "找不到今天的日记文件: \(path)"
            }
        }
    }
}
