// Seedo/Data/AppDatabase.swift
import Foundation
import GRDB

final class AppDatabase {
    static let shared = AppDatabase()

    let pool: DatabasePool

    private init() {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0]
        let dir = appSupport.appendingPathComponent("Seedo")

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            // Directory may already exist — only log if it's a real error
            if (error as NSError).code != NSFileWriteFileExistsError {
                print("[AppDatabase] Failed to create app directory: \(error)")
            }
        }

        let dbURL = dir.appendingPathComponent("seedo.db")

        do {
            pool = try DatabasePool(path: dbURL.path)
        } catch {
            // Fatal: can't open database. Show error and terminate gracefully.
            print("[AppDatabase] FATAL: Cannot open database at \(dbURL.path): \(error)")
            // Provide a last-resort in-memory queue so the app doesn't crash silently mid-init
            pool = try! DatabasePool(path: ":memory:")
            return
        }

        do {
            try migrate()
        } catch {
            print("[AppDatabase] Migration failed: \(error)")
            // Don't crash — app can still run with existing schema
        }
    }

    private func migrate() throws {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS events (
                    id            INTEGER PRIMARY KEY AUTOINCREMENT,
                    source        TEXT    NOT NULL DEFAULT 'desktop',
                    start_ts      INTEGER NOT NULL,
                    end_ts        INTEGER NOT NULL,
                    app_or_domain TEXT    NOT NULL,
                    bundle_id     TEXT,
                    title         TEXT    NOT NULL DEFAULT '',
                    url           TEXT,
                    path          TEXT,
                    page_type     TEXT,
                    is_redacted   INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX IF NOT EXISTS idx_events_start_ts ON events(start_ts);
                CREATE INDEX IF NOT EXISTS idx_events_app ON events(app_or_domain);

                CREATE TABLE IF NOT EXISTS categories (
                    id    TEXT PRIMARY KEY,
                    name  TEXT NOT NULL,
                    color TEXT NOT NULL DEFAULT '#4A90D9',
                    rules TEXT NOT NULL DEFAULT '[]'
                );

                CREATE TABLE IF NOT EXISTS category_rules (
                    app_or_domain TEXT PRIMARY KEY,
                    category_id   TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS offline_activities (
                    id            INTEGER PRIMARY KEY AUTOINCREMENT,
                    start_ts      INTEGER NOT NULL,
                    duration_secs INTEGER NOT NULL,
                    label         TEXT    NOT NULL,
                    tag_id        TEXT,
                    created_at    INTEGER NOT NULL
                );

                CREATE TABLE IF NOT EXISTS daily_summaries (
                    date       TEXT PRIMARY KEY,
                    content    TEXT NOT NULL DEFAULT '',
                    score      INTEGER NOT NULL DEFAULT 0,
                    keywords   TEXT NOT NULL DEFAULT '',
                    created_at INTEGER NOT NULL
                );

                CREATE TABLE IF NOT EXISTS settings (
                    key   TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );
            """)
        }

        migrator.registerMigration("v2_category_include_in_stats") { db in
            try db.execute(sql: """
                ALTER TABLE categories
                ADD COLUMN include_in_stats INTEGER NOT NULL DEFAULT 1;
            """)
        }

        migrator.registerMigration("v4_unify_storage") { db in
            // 1. Create work_sessions if it doesn't exist
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS work_sessions (
                    id            INTEGER PRIMARY KEY AUTOINCREMENT,
                    start_ts      INTEGER NOT NULL,
                    end_ts        INTEGER NOT NULL,
                    top_apps_json TEXT NOT NULL DEFAULT '[]',
                    summary       TEXT NOT NULL DEFAULT '',
                    outcome       TEXT NOT NULL DEFAULT 'completed',
                    created_at    INTEGER NOT NULL
                );
            """)

            // 1.1 Add columns safely
            let columns = try db.columns(in: "work_sessions")
            if !columns.contains(where: { $0.name == "is_manual" }) {
                try db.execute(sql: "ALTER TABLE work_sessions ADD COLUMN is_manual INTEGER NOT NULL DEFAULT 0")
            }
            if !columns.contains(where: { $0.name == "title" }) {
                try db.execute(sql: "ALTER TABLE work_sessions ADD COLUMN title TEXT NOT NULL DEFAULT ''")
            }
            if !columns.contains(where: { $0.name == "category_id" }) {
                try db.execute(sql: "ALTER TABLE work_sessions ADD COLUMN category_id TEXT")
            }

            // 2. Migrate data from offline_activities
            if try db.tableExists("offline_activities") {
                try db.execute(sql: """
                    INSERT INTO work_sessions (start_ts, end_ts, top_apps_json, summary, outcome, created_at, is_manual, title)
                    SELECT start_ts, (start_ts + duration_secs * 1000), '[]', '', 'completed', created_at, 1, label
                    FROM offline_activities
                """)
                try db.execute(sql: "DROP TABLE offline_activities")
            }

            // 3. Drop old tables
            if try db.tableExists("categories") {
                let catCols = try db.columns(in: "categories")
                if catCols.contains(where: { $0.name == "rules" }) {
                    try db.execute(sql: "DROP TABLE categories")
                }
            }
            if try db.tableExists("category_rules") {
                try db.execute(sql: "DROP TABLE category_rules")
            }
        }

        migrator.registerMigration("v6_dynamic_categories") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS categories (
                    id    TEXT PRIMARY KEY,
                    name  TEXT NOT NULL,
                    color TEXT NOT NULL,
                    display_order INTEGER NOT NULL DEFAULT 0
                );
                
                INSERT OR IGNORE INTO categories (id, name, color, display_order) VALUES ('focus', '专注工作', '#4A90D9', 0);
                INSERT OR IGNORE INTO categories (id, name, color, display_order) VALUES ('daily', '日常事务', '#52C41A', 1);
                INSERT OR IGNORE INTO categories (id, name, color, display_order) VALUES ('distraction', '其他干扰', '#F5222D', 2);
            """)
        }

        migrator.registerMigration("v7_long_running_performance_indexes") { db in
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_events_end_ts ON events(end_ts);
                CREATE INDEX IF NOT EXISTS idx_events_start_end ON events(start_ts, end_ts);
                CREATE INDEX IF NOT EXISTS idx_work_sessions_start_ts ON work_sessions(start_ts);
                CREATE INDEX IF NOT EXISTS idx_work_sessions_category_start ON work_sessions(category_id, start_ts);
            """)
        }

        migrator.registerMigration("v8_remove_misleading_event_app_index") { db in
            try db.execute(sql: "DROP INDEX IF EXISTS idx_events_app")
        }

        migrator.registerMigration("v9_integrity_and_schema_cleanup") { db in
            let catCols = try db.columns(in: "categories")
            if !catCols.contains(where: { $0.name == "is_focus" }) {
                try db.execute(sql: "ALTER TABLE categories ADD COLUMN is_focus INTEGER NOT NULL DEFAULT 0")
                try db.execute(sql: "UPDATE categories SET is_focus = 1 WHERE id = 'focus' OR name LIKE '%专注%'")
            }

            let sessionCols = try db.columns(in: "work_sessions")
            if !sessionCols.contains(where: { $0.name == "calendar_event_id" }) {
                try db.execute(sql: "ALTER TABLE work_sessions ADD COLUMN calendar_event_id TEXT")
            }

            // Migrate legacy Chinese plan keys ("plan_日度:", "plan_月度:", "plan_年度:")
            // written by StatsView before key unification.
            let planMigrations = [
                ("plan_日度:", "plan_daily:"),
                ("plan_月度:", "plan_monthly:"),
                ("plan_年度:", "plan_yearly:")
            ]
            for (legacyPrefix, targetPrefix) in planMigrations {
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT key, value FROM settings WHERE key LIKE ?",
                    arguments: [legacyPrefix + "%"]
                )
                for row in rows {
                    let oldKey: String = row["key"]
                    let value: String = row["value"]
                    let suffix = String(oldKey.dropFirst(legacyPrefix.count))
                    let newKey = targetPrefix + suffix
                    let existing = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key = ?", arguments: [newKey])
                    if (existing ?? "").isEmpty && !value.isEmpty {
                        try db.execute(
                            sql: "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)",
                            arguments: [newKey, value]
                        )
                    }
                    try db.execute(sql: "DELETE FROM settings WHERE key = ?", arguments: [oldKey])
                }
            }

            // Clear the broken 3-group default regex previously auto-saved by SettingsView.
            let brokenDefaultRegex = #"^\s*-\s+(\d{1,2}):(\d{2})\s+(.+?)\s*$"#
            try db.execute(
                sql: "DELETE FROM settings WHERE key = 'obsidian_import_regex' AND value = ?",
                arguments: [brokenDefaultRegex]
            )
        }

        try migrator.migrate(pool)
    }

    // MARK: - Convenience helpers

    func read<T>(_ block: (Database) throws -> T) throws -> T {
        try pool.read(block)
    }

    func write<T>(_ block: (Database) throws -> T) throws -> T {
        try pool.write(block)
    }

    func setting(for key: String) -> String? {
        do {
            return try read { db in
                try AppSetting.fetchOne(db, key: key)?.value
            }
        } catch {
            print("[AppDatabase] Failed to read setting '\(key)': \(error)")
            return nil
        }
    }

    func saveSetting(key: String, value: String) {
        do {
            try write { db in
                try AppSetting(key: key, value: value).save(db)
            }
        } catch {
            print("[AppDatabase] Failed to save setting '\(key)': \(error)")
        }
    }

    func allSettings() -> [AppSetting] {
        do {
            return try read { db in
                try AppSetting.fetchAll(db)
            }
        } catch {
            print("[AppDatabase] Failed to read all settings: \(error)")
            return []
        }
    }
    
    /// Returns the daily plan ONLY if it was explicitly set for that exact date.
    /// Used by the history list — does NOT inherit from previous days.
    func exactDailyPlan(for dateString: String) -> String {
        let key = "plan_daily:\(dateString)"
        return setting(for: key) ?? ""
    }

    func exactDailyPlans(from startDate: String, through endDate: String) -> [String: String] {
        let prefix = "plan_daily:"
        do {
            return try read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT key, value FROM settings
                    WHERE key >= ? AND key <= ? AND key LIKE 'plan_daily:%'
                """, arguments: [prefix + startDate, prefix + endDate])
                return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
                    let key: String = row["key"]
                    let value: String = row["value"]
                    guard key.hasPrefix(prefix) else { return nil }
                    return (String(key.dropFirst(prefix.count)), value)
                })
            }
        } catch {
            print("[AppDatabase] Failed to load daily plans: \(error)")
            return [:]
        }
    }

    /// Returns the daily plan for a specific date string (yyyy-MM-dd).
    /// If today's plan is empty, it looks back for the most recent non-empty plan.
    func dailyPlan(for dateString: String) -> String {
        let keyPrefix = "plan_daily:"
        let targetKey = keyPrefix + dateString
        
        do {
            return try read { db in
                // Find latest non-empty plan BEFORE or ON this date
                // We exclude empty strings to ensure real content is inherited
                let sql = """
                    SELECT value FROM settings 
                    WHERE key LIKE '\(keyPrefix)%' 
                    AND key <= ? 
                    AND value != '' 
                    ORDER BY key DESC LIMIT 1
                """
                let found = try String.fetchOne(db, sql: sql, arguments: [targetKey])
                print("[AppDatabase] dailyPlan lookup for \(dateString) -> \(found ?? "nil")")
                return found ?? ""
            }
        } catch {
            print("[AppDatabase] dailyPlan lookup failed: \(error)")
            return ""
        }
    }

    /// Returns the content of the most recent summary record across all dates.
    func latestSummary() -> String {
        do {
            return try read { db in
                let sql = "SELECT content FROM daily_summaries ORDER BY date DESC LIMIT 1"
                return try String.fetchOne(db, sql: sql) ?? ""
            }
        } catch {
            return ""
        }
    }

    func savePlan(date: String, content: String) {
        let key = "plan_daily:\(date)"
        saveSetting(key: key, value: content)
    }
}
