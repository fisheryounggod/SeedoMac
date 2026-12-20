// Seedo/Services/DataManagementService.swift
import Foundation
import AppKit

// MARK: - Export Compatibility Models

struct BackupData: Codable {
    var version: String = "2.1.0"
    var exportDate: Date = Date()
    var workSessions: [ExportWorkSession]
    var dailySummaries: [DailySummary]
    var categories: [SessionCategory]
    var plans: [AppSetting]? = nil
}

struct ExportWorkSession: Codable {
    let id: String
    let title: String
    let summary: String
    let start_ts: Int64
    let end_ts: Int64
    let created_at: Int64
    let is_manual: Bool
    let outcome: String
    let category_id: String?
    let top_apps_json: String?
}

enum BackupError: LocalizedError {
    case invalidFormat

    var errorDescription: String? {
        switch self {
        case .invalidFormat:
            return "所选 JSON 文件不是有效的 Seedory 备份格式。"
        }
    }
}

final class DataManagementService {
    static let shared = DataManagementService()
    private let store = WorkSessionStore()
    
    func exportData(completion: @escaping (Result<URL, Error>) -> Void) {
        generateExportData { result in
            switch result {
            case .success(let data):
                DispatchQueue.main.async {
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.json]
                    panel.nameFieldStringValue = "SeedoryBackup_\(self.dateString(Date())).json"
                    panel.message = "导出 Seedory 数据备份"
                    
                    if panel.runModal() == .OK, let url = panel.url {
                        do {
                            try data.write(to: url)
                            completion(.success(url))
                        } catch {
                            completion(.failure(error))
                        }
                    }
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }
    
    /// Performs a silent export to a specified URL without showing any UI panels.
    func performSilentExport(to url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        generateExportData { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let data):
                do {
                    self.cleanupOldBackups(at: url, keepCount: 5)
                    // Ensure the filename is included
                    let fileURL = url.appendingPathComponent("SeedoryAutoBackup_\(self.dateString(Date())).json")
                    try data.write(to: fileURL)
                    completion(.success(fileURL))
                } catch {
                    completion(.failure(error))
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    private func cleanupOldBackups(at url: URL, keepCount: Int) {
        let fm = FileManager.default
        do {
            let files = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.creationDateKey])
            let backupFiles = files.filter {
                ($0.lastPathComponent.hasPrefix("SeedoryAutoBackup_") || $0.lastPathComponent.hasPrefix("SeedoAutoBackup_"))
                    && $0.pathExtension == "json"
            }
            
            let sortedBackups = try backupFiles.sorted {
                let attrs1 = try $0.resourceValues(forKeys: [.creationDateKey])
                let attrs2 = try $1.resourceValues(forKeys: [.creationDateKey])
                let date1 = attrs1.creationDate ?? Date.distantPast
                let date2 = attrs2.creationDate ?? Date.distantPast
                return date1 > date2 // Descending, newest first
            }
            
            if sortedBackups.count >= keepCount {
                for fileToRemove in sortedBackups.dropFirst(keepCount - 1) {
                    try? fm.removeItem(at: fileToRemove)
                }
            }
        } catch {
            print("Failed to cleanup old backups: \(error)")
        }
    }
    
    private func generateExportData(completion: @escaping (Result<Data, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let sessions = try self.store.allSessions()
                let summaries = try self.store.allSummaries()
                let categories = SessionCategory.all
                let plans = AppDatabase.shared.allSettings().filter { $0.key.hasPrefix("plan_") }
                
                let exportSessions = sessions.map { s in
                    ExportWorkSession(
                        id: String(s.id ?? 0),
                        title: s.summary, // IOS expects summary in "title" key
                        summary: s.title, // IOS expects title in "summary" key
                        start_ts: s.startTs,
                        end_ts: s.endTs,
                        created_at: s.createdAt,
                        is_manual: s.isManual,
                        outcome: s.outcome,
                        category_id: s.categoryId,
                        top_apps_json: s.topAppsJson
                    )
                }
                
                let backup = BackupData(
                    workSessions: exportSessions,
                    dailySummaries: summaries,
                    categories: categories,
                    plans: plans
                )
                
                let encoder = JSONEncoder()
                encoder.outputFormatting = .prettyPrinted
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(backup)
                completion(.success(data))
            } catch {
                completion(.failure(error))
            }
        }
    }
    
    func importData(completion: @escaping (Result<Int, Error>) -> Void) {
        DispatchQueue.main.async {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.json]
            panel.allowsMultipleSelection = false
            panel.message = "选择 Seedory 数据备份文件 (.json)"
            
            if panel.runModal() == .OK, let url = panel.url {
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let data = try Data(contentsOf: url)
                        let decoder = JSONDecoder()
                        decoder.dateDecodingStrategy = .iso8601
                        
                        var finalSessions: [WorkSession] = []
                        var sessionCount = 0
                        let existingSessions = try self.store.allSessions()
                        let existingKeys = Set(existingSessions.map { "\($0.startTs)|\($0.endTs)|\($0.summary)" })

                        if let backup = try? decoder.decode(BackupData.self, from: data) {
                            // Handle BackupData format with swap & deduplication
                            finalSessions = backup.workSessions.compactMap { es in
                                let key = "\(es.start_ts)|\(es.end_ts)|\(es.title)"
                                guard !existingKeys.contains(key) else { return nil }
                                return WorkSession(
                                    id: nil,
                                    startTs: es.start_ts,
                                    endTs: es.end_ts,
                                    topAppsJson: es.top_apps_json ?? "[]",
                                    summary: es.title, // Swap back
                                    outcome: es.outcome,
                                    createdAt: es.created_at,
                                    isManual: es.is_manual,
                                    title: es.summary, // Swap back
                                    categoryId: es.category_id
                                )
                            }
                            
                            // Import categories first (dependency)
                            try self.store.bulkInsertCategories(backup.categories)
                            // Then sessions, summaries, and plans
                            try self.store.bulkInsertSessions(finalSessions)
                            try self.store.bulkInsertSummaries(backup.dailySummaries)
                            if let plans = backup.plans {
                                for plan in plans where !plan.value.isEmpty {
                                    if (AppDatabase.shared.setting(for: plan.key) ?? "").isEmpty {
                                        AppDatabase.shared.saveSetting(key: plan.key, value: plan.value)
                                    }
                                }
                            }
                            sessionCount = finalSessions.count
                        } else if let legacySessions = try? decoder.decode([WorkSession].self, from: data) {
                            let deduped = legacySessions.filter {
                                !existingKeys.contains("\($0.startTs)|\($0.endTs)|\($0.summary)")
                            }
                            try self.store.bulkInsertSessions(deduped)
                            sessionCount = deduped.count
                        } else {
                            throw BackupError.invalidFormat
                        }
                        
                        completion(.success(sessionCount))
                    } catch {
                        completion(.failure(error))
                    }
                }
            }
        }
    }
    
    private func dateString(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmm"
        return f.string(from: date)
    }
}
