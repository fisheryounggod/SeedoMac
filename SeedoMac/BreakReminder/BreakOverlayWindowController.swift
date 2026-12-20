// Seedo/BreakReminder/BreakOverlayWindowController.swift
import AppKit
import SwiftUI

final class BreakOverlayWindow: NSWindow {
    var allowKeyFocus: Bool = true
    override var canBecomeKey: Bool { allowKeyFocus }
}

final class BreakOverlaySessionModel: ObservableObject {
    enum OverlayState: Hashable {
        case summary
        case countdown
    }

    @Published var state: OverlayState = .summary
    @Published var summary: String = ""
    @Published var notes: String = ""
    @Published var selectedCategoryId: String = "focus"
    @Published var breakTimeLeft: Int = 0
    @Published var topApps: [AppStat] = []
    @Published var config: BreakConfig = BreakConfig.load()
    @Published var categories: [SessionCategory] = SessionCategory.all
    @Published var isGenerating = false
    @Published var hasFinished = false

    let startTs: Int64
    let endTs: Int64
    let durationSecs: Double
    let canPostpone: Bool
    let isLongBreak: Bool
    let durationMins: Int
    let sessionIndex: Int
    let totalSessions: Int
    let sessionAlreadyRecorded: Bool

    private var timer: Timer?
    private var didInitialize = false

    init(
        startTs: Int64,
        endTs: Int64,
        durationSecs: Double,
        canPostpone: Bool,
        isLongBreak: Bool,
        durationMins: Int,
        sessionIndex: Int,
        totalSessions: Int,
        sessionAlreadyRecorded: Bool,
        initialSummary: String,
        initialNotes: String,
        initialCategoryId: String?
    ) {
        self.startTs = startTs
        self.endTs = endTs
        self.durationSecs = durationSecs
        self.canPostpone = canPostpone
        self.isLongBreak = isLongBreak
        self.durationMins = durationMins
        self.sessionIndex = sessionIndex
        self.totalSessions = totalSessions
        self.sessionAlreadyRecorded = sessionAlreadyRecorded
        self.breakTimeLeft = max(1, durationMins) * 60

        let loadedCategories = SessionCategory.all
        self.categories = loadedCategories
        if !initialSummary.isEmpty { self.summary = initialSummary }
        if !initialNotes.isEmpty { self.notes = initialNotes }
        if let catId = initialCategoryId,
           loadedCategories.contains(where: { $0.id == catId }) {
            self.selectedCategoryId = catId
        } else if !loadedCategories.contains(where: { $0.id == self.selectedCategoryId }),
                  let first = loadedCategories.first {
            self.selectedCategoryId = first.id
        }
    }

    func prepareIfNeeded(onStartBreak: @escaping () -> Void) {
        guard !didInitialize else { return }
        didInitialize = true

        config = BreakConfig.load()
        loadTopApps()

        if sessionAlreadyRecorded {
            state = .countdown
            startCountdown()
            onStartBreak()
        } else if AppDatabase.shared.setting(for: "break_pre_ai_enabled") == "true" {
            generateAISummary()
        }
    }

    func beginCountdown(onStartBreak: @escaping () -> Void) {
        guard state != .countdown else { return }
        state = .countdown
        startCountdown()
        onStartBreak()
    }

    func startCountdown() {
        timer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.breakTimeLeft > 0 {
                self.breakTimeLeft -= 1
            } else {
                self.timer?.invalidate()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stopCountdown() {
        timer?.invalidate()
        timer = nil
    }

    func loadTopApps() {
        let s = startTs
        let e = endTs
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let apps = (try? EventStore().topApps(startMs: s, endMs: e, limit: 5)) ?? []
            DispatchQueue.main.async {
                self?.topApps = apps
            }
        }
    }

    func generateAISummary() {
        isGenerating = true
        AIService.shared.generateSessionSummary(startTs: startTs, endTs: endTs) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isGenerating = false
                if case .success(let text) = result, !text.isEmpty {
                    self.notes = text
                }
            }
        }
    }

    deinit {
        timer?.invalidate()
    }
}

final class BreakOverlayWindowController: NSWindowController {
    private let sessionModel: BreakOverlaySessionModel
    private var overlayWindows: [NSWindow] = []
    private var screenObserver: NSObjectProtocol?

    init(startTs: Int64, endTs: Int64, durationSecs: Double, canPostpone: Bool,
         isLongBreak: Bool, durationMins: Int, sessionIndex: Int, totalSessions: Int,
         sessionAlreadyRecorded: Bool = false,
         initialSummary: String = "", initialNotes: String = "", initialCategoryId: String? = nil) {
        self.sessionModel = BreakOverlaySessionModel(
            startTs: startTs,
            endTs: endTs,
            durationSecs: durationSecs,
            canPostpone: canPostpone,
            isLongBreak: isLongBreak,
            durationMins: durationMins,
            sessionIndex: sessionIndex,
            totalSessions: totalSessions,
            sessionAlreadyRecorded: sessionAlreadyRecorded,
            initialSummary: initialSummary,
            initialNotes: initialNotes,
            initialCategoryId: initialCategoryId
        )

        super.init(window: nil)
        setupWindows()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.rebuildWindowsForCurrentScreens()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func rebuildWindowsForCurrentScreens() {
        for window in overlayWindows {
            window.close()
        }
        overlayWindows.removeAll()
        setupWindows()
        showWindow(nil)
    }

    private func setupWindows() {
        let screens = NSScreen.screens
        let primaryScreen = NSScreen.main ?? screens.first

        for screen in screens {
            let isPrimary = (screen == primaryScreen)
            let window = BreakOverlayWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.allowKeyFocus = isPrimary
            window.level = .screenSaver
            window.isReleasedWhenClosed = false
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = false
            window.ignoresMouseEvents = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let contentView = BreakOverlayView(
                model: sessionModel,
                isPrimary: isPrimary,
                onStartBreak: {
                    BreakScheduler.shared.startBreak()
                },
                onPostpone: { [weak self] in
                    BreakScheduler.shared.postponeBreak()
                    self?.close()
                },
                onSkip: { [weak self] summary, notes, catId in
                    guard let self else { return }
                    BreakScheduler.shared.skipBreak(
                        summary: summary,
                        title: notes,
                        categoryId: catId,
                        startTs: self.sessionModel.startTs,
                        endTs: self.sessionModel.endTs
                    )
                    self.close()
                },
                onFinishBreak: { [weak self] summary, notes, catId in
                    guard let self else { return }
                    if self.sessionModel.sessionAlreadyRecorded {
                        BreakScheduler.shared.finishAlreadyRecordedBreak()
                    } else {
                        BreakScheduler.shared.endBreak(
                            summary: summary,
                            title: notes,
                            categoryId: catId,
                            outcome: "completed",
                            startTs: self.sessionModel.startTs,
                            endTs: self.sessionModel.endTs
                        )
                    }
                    self.close()
                },
                onPauseTracking: { [weak self] in
                    BreakScheduler.shared.pauseTracking()
                    self?.close()
                }
            )

            window.contentView = NSHostingView(rootView: contentView)
            overlayWindows.append(window)

            if isPrimary {
                self.window = window
            }
        }

        if self.window == nil, let first = overlayWindows.first {
            self.window = first
        }
    }

    override func showWindow(_ sender: Any?) {
        for window in overlayWindows {
            if let breakWin = window as? BreakOverlayWindow, breakWin.allowKeyFocus {
                breakWin.makeKeyAndOrderFront(nil)
            } else {
                window.orderFrontRegardless()
            }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    override func close() {
        sessionModel.stopCountdown()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        for window in overlayWindows {
            window.close()
        }
        overlayWindows.removeAll()
        super.close()
    }
}
