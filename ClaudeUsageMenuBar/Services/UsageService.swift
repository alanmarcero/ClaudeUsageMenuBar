import Foundation
import Combine
import WebKit

@MainActor
class UsageService: NSObject, ObservableObject, WKNavigationDelegate {

    // MARK: - Constants

    enum Constants {
        static let refreshInterval: TimeInterval = 120
        static let claudeCodeRefreshInterval: TimeInterval = 120
        static let timerInterval: TimeInterval = 1.0
        static let initialRefreshDelay: TimeInterval = 2.0
        static let scrapeDelay: TimeInterval = 2.0
        static let refreshTimeout: TimeInterval = 30
        static let backgroundWebViewSize = CGSize(width: 1024, height: 768)
    }

    // MARK: - Published Properties

    @Published var usageData = UsageData()
    @Published var isRefreshing = false
    @Published var countdown: Int = Int(Constants.refreshInterval)
    @Published var dailyResetCountdown: String?
    @Published var weeklyResetCountdown: String?
    @Published var sonnetWeeklyResetCountdown: String?
    @Published var designDailyResetCountdown: String?
    @Published var designWeeklyResetCountdown: String?
    @Published var debugInfo: String = ""
    @Published var isUsingClaudeCodeLogin = false

    // MARK: - Private Properties

    private var countdownTimer: Timer?
    private var backgroundWebView: WKWebView?
    private var rawDailyResetTime: String?
    private var rawWeeklyResetTime: String?
    private var rawSonnetWeeklyResetTime: String?
    private var rawDesignDailyResetTime: String?
    private var rawDesignWeeklyResetTime: String?
    private var isCheckingClaudeResets = false
    private var scrapeGeneration: Int = 0
    private var pendingScrapeWorkItem: DispatchWorkItem?
    private var pendingVisibleHydrationScrape: DispatchWorkItem?
    private weak var usageBrowserWebView: WKWebView?
    // When the login/usage window is open, scrape that web view instead of loading
    // a second copy of the dashboard in the background (parallel loads can wedge the SPA).
    private(set) var isUsageBrowserOpen = false
    var refreshStartTime: Date?  // internal for @testable import
    var completedRefreshes = 0  // internal for @testable import
    // Set by UsageProviders while the provider is hidden from the menu: the
    // service keeps its state but stops polling until it is shown again.
    var isRefreshPaused = false

    let provider: UsageProvider

    init(provider: UsageProvider = .claude) {
        self.provider = provider
        super.init()
        usageData.weeklyBlocksPrimary = provider.weeklyBlocksPrimary
        restoreCachedUsage()
        startAutoRefresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.initialRefreshDelay) { [weak self] in
            self?.triggerRefresh()
        }
    }

    // Show the last known percentages immediately on launch (stale until the first
    // refresh confirms; isLoggedIn stays false so a logged-out state isn't faked).
    private func restoreCachedUsage() {
        guard let snapshot = UsageCache.load(for: provider.id) else { return }
        usageData.percentage = snapshot.percentage
        usageData.resetTime = snapshot.resetTime
        usageData.isSessionDisabled = snapshot.isSessionDisabled ?? false
        usageData.weeklyPercentage = snapshot.weeklyPercentage
        usageData.weeklyResetTime = snapshot.weeklyResetTime
        usageData.geminiSharedDescription = snapshot.geminiSharedDescription
        usageData.geminiThirdPartyDescription = snapshot.geminiThirdPartyDescription
        usageData.geminiExtraRows = snapshot.geminiExtraRows ?? []
        usageData.sonnetWeeklyPercentage = snapshot.sonnetWeeklyPercentage
        usageData.sonnetWeeklyResetTime = snapshot.sonnetWeeklyResetTime
        usageData.designDailyPercentage = snapshot.designDailyPercentage
        usageData.designDailyResetTime = snapshot.designDailyResetTime
        usageData.designWeeklyPercentage = snapshot.designWeeklyPercentage
        usageData.designWeeklyResetTime = snapshot.designWeeklyResetTime
        usageData.sonnetWeeklyLabel = snapshot.sonnetWeeklyLabel
        usageData.designDailyLabel = snapshot.designDailyLabel
        usageData.designWeeklyLabel = snapshot.designWeeklyLabel
        usageData.creditsUsed = snapshot.creditsUsed
        usageData.creditsLimit = snapshot.creditsLimit
        usageData.onDemandUsedDollars = snapshot.onDemandUsedDollars
        usageData.extraUsageUsedDollars = snapshot.extraUsageUsedDollars
        usageData.extraUsageLimitDollars = snapshot.extraUsageLimitDollars
        usageData.lastUpdated = snapshot.lastUpdated
        rawDailyResetTime = snapshot.resetTime
        rawWeeklyResetTime = snapshot.weeklyResetTime
        rawSonnetWeeklyResetTime = snapshot.sonnetWeeklyResetTime
        rawDesignDailyResetTime = snapshot.designDailyResetTime
        rawDesignWeeklyResetTime = snapshot.designWeeklyResetTime
        updateResetCountdowns()
    }

    private var dataStore: WKWebsiteDataStore {
        ClaudeWebViewFactory.dataStore(for: provider)
    }

    @discardableResult
    private func ensureBackgroundWebView() -> WKWebView {
        if let existing = backgroundWebView {
            return existing
        }
        let frame = CGRect(origin: .zero, size: Constants.backgroundWebViewSize)
        let webView = ClaudeWebViewFactory.makeWebView(frame: frame, for: provider)
        webView.navigationDelegate = self
        backgroundWebView = webView
        return webView
    }

    // MARK: - Public Methods

    func setUsageBrowserOpen(_ open: Bool) {
        isUsageBrowserOpen = open
        if open {
            pendingVisibleHydrationScrape?.cancel()
            pendingVisibleHydrationScrape = nil
            invalidatePendingScrapes()
            backgroundWebView?.stopLoading()
            isRefreshing = false
            refreshStartTime = nil
        } else {
            usageBrowserWebView = nil
            pendingVisibleHydrationScrape?.cancel()
            pendingVisibleHydrationScrape = nil
            if !isRefreshing {
                triggerRefresh()
            }
        }
    }

    func scheduleVisibleBrowserScrapeAfterHydration(
        webView: WKWebView,
        delay: TimeInterval = 2.5
    ) {
        guard isUsageBrowserOpen else { return }
        pendingVisibleHydrationScrape?.cancel()
        let workItem = DispatchWorkItem { [weak self, weak webView] in
            guard let self, let webView else { return }
            self.noteVisibleBrowserReadyToScrape(webView: webView)
        }
        pendingVisibleHydrationScrape = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    func registerUsageBrowserWebView(_ webView: WKWebView) {
        guard isUsageBrowserOpen else { return }
        usageBrowserWebView = webView
    }

    func noteVisibleBrowserReadyToScrape(webView: WKWebView) {
        guard !isRefreshPaused, isUsageBrowserOpen else { return }
        guard let url = webView.url else { return }
        guard provider.isUsagePage(url) || provider.canScrapeUsageFromURL(url) else { return }
        guard !webView.isLoading else { return }

        usageBrowserWebView = webView

        if !isRefreshing {
            invalidatePendingScrapes()
            isRefreshing = true
            refreshStartTime = Date()
            usageData.errorMessage = nil
        }
        scheduleScrape(from: webView)
    }

    private func beginRefreshFromVisibleBrowserIfReady() -> Bool {
        guard isUsageBrowserOpen,
              let webView = usageBrowserWebView,
              let url = webView.url else { return false }
        guard provider.isUsagePage(url) || provider.canScrapeUsageFromURL(url) else { return false }
        guard !webView.isLoading else { return false }

        scheduleScrape(from: webView)
        return true
    }

    func triggerRefresh() {
        guard !isRefreshPaused, !isRefreshing else { return }
        invalidatePendingScrapes()
        isRefreshing = true
        refreshStartTime = Date()
        usageData.errorMessage = nil

        if provider.id == UsageProvider.cursor.id {
            Task {
                let login = await Task.detached { CursorUsageAPI.readLogin() }.value
                guard let login else {
                    if !isUsageBrowserOpen {
                        loadUsagePage()
                    } else {
                        isRefreshing = false
                        refreshStartTime = nil
                    }
                    return
                }
                handleScrapingResult(await CursorUsageAPI.fetchResult(login: login), error: nil)
            }
            return
        }

        if !provider.readsGeminiLogin,
           !provider.readsClaudeCodeLogin,
           isUsageBrowserOpen {
            if beginRefreshFromVisibleBrowserIfReady() { return }
            isRefreshing = false
            refreshStartTime = nil
            return
        }

        if provider.readsGeminiLogin {
            Task {
                let login = await Task.detached { GeminiUsageAPI.readLogin() }.value
                isUsingClaudeCodeLogin = login != nil
                guard let login else {
                    loadUsagePage()
                    return
                }
                handleScrapingResult(await GeminiUsageAPI.fetchResult(login: login), error: nil)
            }
            return
        }

        guard provider.readsClaudeCodeLogin else {
            if !isUsageBrowserOpen {
                loadUsagePage()
            } else {
                isRefreshing = false
                refreshStartTime = nil
            }
            return
        }
        Task {
            let login = await Task.detached { ClaudeCodeUsageAPI.readLogin() }.value
            isUsingClaudeCodeLogin = login != nil
            guard let login else {
                isCheckingClaudeResets = false
                loadUsagePage()
                return
            }
            let result = await ClaudeCodeUsageAPI.fetchResult(login: login)
            handleScrapingResult(result, error: nil)
            if result["availableResets"] != nil {
                applyClaudeResets(result)
            } else {
                checkClaudeResets()
            }
        }
    }

    // Reads resets from the claude.ai page when the usage API omits them.
    // The page loads only if the web view has a claude.ai session. With no session,
    // the Resets row stays hidden and no error shows.
    private func checkClaudeResets() {
        isCheckingClaudeResets = true
        loadUsagePage()
    }

    private func finishClaudeResetsCheck(_ result: Any?) {
        isCheckingClaudeResets = false
        let dict = result as? [String: Any]
        applyClaudeResets(dict)
        debugInfo += "\n\nclaudeResets: \(dict?["debug"] as? String ?? "no usage page")"
    }

    private func applyClaudeResets(_ dict: [String: Any]?) {
        let count = dict?["availableResets"] as? Int ?? 0
        usageData.availableResets = count > 0 ? count : nil
        usageData.resets = UsageReset.list(from: dict?["resets"])
    }

    func shouldRunResetsCheck(for url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && provider.isPrimaryHost(url.host)
            && url.absoluteString.lowercased().contains(provider.usagePathFragment)
    }

    private func handleResetsCheckNavigation(webView: WKWebView, url: URL) {
        if shouldRunResetsCheck(for: url) {
            DispatchQueue.main.asyncAfter(deadline: .now() + Constants.scrapeDelay) { [weak self, weak webView] in
                guard let self,
                      let webView,
                      let currentURL = webView.url,
                      self.shouldRunResetsCheck(for: currentURL) else {
                    self?.finishClaudeResetsCheck(nil)
                    return
                }
                webView.callAsyncJavaScript(ClaudeResetsScript.script, arguments: [:], in: nil, in: .page) { [weak self] result in
                    Task { @MainActor [weak self] in
                        self?.finishClaudeResetsCheck(try? result.get())
                    }
                }
            }
            return
        }
        finishClaudeResetsCheck(nil)
    }

    private func loadUsagePage() {
        let webView = ensureBackgroundWebView()
        webView.load(URLRequest(url: provider.usageURL))
    }

    func logout() {
        let store = dataStore
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()

        if #available(macOS 14.0, *) {
            store.removeData(ofTypes: dataTypes, modifiedSince: .distantPast) { [weak self] in
                Task { @MainActor in
                    self?.resetToLoggedOut()
                }
            }
            return
        }

        store.fetchDataRecords(ofTypes: dataTypes) { [weak self] records in
            guard let self else { return }
            let providerRecords = records.filter { record in
                let name = record.displayName.lowercased()
                return self.provider.dataRecordTokens.contains { name.contains($0) }
            }
            store.removeData(ofTypes: dataTypes, for: providerRecords) { [weak self] in
                Task { @MainActor in
                    self?.resetToLoggedOut()
                }
            }
        }
    }

    func clearCache() {
        let store = dataStore
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        let sinceDate = Date.distantPast

        store.removeData(ofTypes: dataTypes, modifiedSince: sinceDate) { [weak self] in
            Task { @MainActor in
                self?.resetToLoggedOut()
                self?.backgroundWebView = nil
            }
        }
    }

    // MARK: - State Updates

    func setError(_ message: String) {
        usageData.errorMessage = message
        isRefreshing = false
        refreshStartTime = nil
        resetCountdown()
    }

    func setLoggedOut() {
        usageData.isLoggedIn = false
        usageData.percentage = nil
        isRefreshing = false
        refreshStartTime = nil
        resetCountdown()
    }

    private func invalidatePendingScrapes() {
        pendingScrapeWorkItem?.cancel()
        pendingScrapeWorkItem = nil
        scrapeGeneration += 1
    }

    private func resetToLoggedOut() {
        invalidatePendingScrapes()
        usageData = UsageData()
        usageData.weeklyBlocksPrimary = provider.weeklyBlocksPrimary
        dailyResetCountdown = nil
        weeklyResetCountdown = nil
        sonnetWeeklyResetCountdown = nil
        designDailyResetCountdown = nil
        designWeeklyResetCountdown = nil
        rawDailyResetTime = nil
        rawWeeklyResetTime = nil
        rawSonnetWeeklyResetTime = nil
        rawDesignDailyResetTime = nil
        rawDesignWeeklyResetTime = nil
        // Drop the persisted snapshot so a later launch doesn't restore stale usage
        // after an explicit logout / cache clear.
        UsageCache.clear(for: provider.id)
        setLoggedOut()
        usageData.errorMessage = "Logged out. Click the person icon next to \(provider.displayName) to sign in."
    }

    private func applyScrapedData(_ data: ScrapedUsageData) {
        usageData.percentage = data.percentage
        usageData.resetTime = data.resetTime
        usageData.isSessionDisabled = data.isSessionDisabled
        usageData.weeklyPercentage = data.weeklyPercentage
        usageData.weeklyResetTime = data.weeklyResetTime
        usageData.geminiSharedDescription = data.geminiSharedDescription
        usageData.geminiThirdPartyDescription = data.geminiThirdPartyDescription
        usageData.geminiExtraRows = data.geminiExtraRows
        usageData.sonnetWeeklyPercentage = data.sonnetWeeklyPercentage
        usageData.sonnetWeeklyResetTime = data.sonnetWeeklyResetTime
        usageData.designDailyPercentage = data.designDailyPercentage
        usageData.designDailyResetTime = data.designDailyResetTime
        usageData.designWeeklyPercentage = data.designWeeklyPercentage
        usageData.designWeeklyResetTime = data.designWeeklyResetTime
        usageData.sonnetWeeklyLabel = data.sonnetWeeklyLabel
        usageData.designDailyLabel = data.designDailyLabel
        usageData.designWeeklyLabel = data.designWeeklyLabel
        usageData.email = data.email
        usageData.organizationName = data.organizationName
        usageData.planName = data.planName
        usageData.creditsUsed = data.creditsUsed
        usageData.creditsLimit = data.creditsLimit
        usageData.onDemandUsedDollars = data.onDemandUsed
        usageData.extraUsageUsedDollars = data.extraUsageUsed
        usageData.extraUsageLimitDollars = data.extraUsageLimit
        // With the Claude Code login, checkClaudeResets sets the count.
        if !isUsingClaudeCodeLogin {
            usageData.availableResets = data.availableResets
            usageData.resets = data.resets
        }
        usageData.lastUpdated = Date()
        usageData.isLoggedIn = true
        usageData.errorMessage = nil

        UsageCache.save(
            UsageSnapshot(
                percentage: data.percentage,
                resetTime: data.resetTime,
                weeklyPercentage: data.weeklyPercentage,
                weeklyResetTime: data.weeklyResetTime,
                sonnetWeeklyPercentage: data.sonnetWeeklyPercentage,
                sonnetWeeklyResetTime: data.sonnetWeeklyResetTime,
                designDailyPercentage: data.designDailyPercentage,
                designDailyResetTime: data.designDailyResetTime,
                designWeeklyPercentage: data.designWeeklyPercentage,
                designWeeklyResetTime: data.designWeeklyResetTime,
                sonnetWeeklyLabel: data.sonnetWeeklyLabel,
                designDailyLabel: data.designDailyLabel,
                designWeeklyLabel: data.designWeeklyLabel,
                creditsUsed: data.creditsUsed,
                creditsLimit: data.creditsLimit,
                onDemandUsedDollars: data.onDemandUsed,
                lastUpdated: usageData.lastUpdated,
                isSessionDisabled: data.isSessionDisabled,
                geminiSharedDescription: data.geminiSharedDescription,
                geminiThirdPartyDescription: data.geminiThirdPartyDescription,
                geminiExtraRows: data.geminiExtraRows,
                extraUsageUsedDollars: data.extraUsageUsed,
                extraUsageLimitDollars: data.extraUsageLimit
            ),
            for: provider.id
        )

        rawDailyResetTime = data.resetTime
        rawWeeklyResetTime = data.weeklyResetTime
        rawSonnetWeeklyResetTime = data.sonnetWeeklyResetTime
        rawDesignDailyResetTime = data.designDailyResetTime
        rawDesignWeeklyResetTime = data.designWeeklyResetTime
        updateResetCountdowns()

        isRefreshing = false
        refreshStartTime = nil
        resetCountdown()

        completedRefreshes += 1
        if CacheMaintenance.shouldPurge(refreshCount: completedRefreshes) {
            CacheMaintenance.purge(from: dataStore)
        }
    }

    // MARK: - Auto Refresh

    private func startAutoRefresh() {
        countdown = Int(Constants.refreshInterval)
        countdownTimer = Timer.scheduledTimer(withTimeInterval: Constants.timerInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.handleTimerTick()
            }
        }
    }

    private func handleTimerTick() {
        guard !isRefreshPaused else { return }
        if isUsageBrowserOpen {
            updateResetCountdowns()
            return
        }
        updateResetCountdowns()

        if isRefreshing {
            checkForRefreshTimeout()
            return
        }

        if countdown > 0 {
            countdown -= 1
        } else {
            triggerRefresh()
        }
    }

    func checkForRefreshTimeout(currentDate: Date = Date()) {  // internal for @testable import
        guard let startTime = refreshStartTime else { return }

        let elapsed = currentDate.timeIntervalSince(startTime)
        if elapsed > Constants.refreshTimeout {
            recoverFromStuckRefresh()
        }
    }

    func recoverFromStuckRefresh() {  // internal for @testable import
        invalidatePendingScrapes()
        refreshStartTime = nil
        isRefreshing = false
        backgroundWebView = nil
        setError("Refresh timed out. Will retry automatically.")
    }

    func resetCountdown() {  // internal for UsageProviders.refreshAll()
        countdown = Int(currentRefreshInterval)
    }

    var currentRefreshInterval: TimeInterval {  // internal for @testable import
        isUsingClaudeCodeLogin ? Constants.claudeCodeRefreshInterval : Constants.refreshInterval
    }

    var geminiClaudeGPTWeeklyResetCountdown: String? {
        if UsageData.isClaudeGPTLabel(usageData.sonnetWeeklyLabel) {
            return sonnetWeeklyResetCountdown
        }
        if UsageData.isClaudeGPTLabel(usageData.designWeeklyLabel) {
            return designWeeklyResetCountdown
        }
        guard usageData.sonnetWeeklyLabel == nil, usageData.designWeeklyLabel == nil else { return nil }
        return designWeeklyResetCountdown ?? sonnetWeeklyResetCountdown
    }

    func extraRowCountdown(for row: GeminiExtraRow) -> String? {
        if row.window == "5h" {
            return DailyCountdownCalculator.calculate(from: row.resetTime)
        }
        return WeeklyCountdownCalculator.calculate(from: row.resetTime)
    }

    private func updateResetCountdowns() {
        dailyResetCountdown = DailyCountdownCalculator.calculate(from: rawDailyResetTime)
        weeklyResetCountdown = WeeklyCountdownCalculator.calculate(from: rawWeeklyResetTime)
        sonnetWeeklyResetCountdown = WeeklyCountdownCalculator.calculate(from: rawSonnetWeeklyResetTime)
        designDailyResetCountdown = DailyCountdownCalculator.calculate(from: rawDesignDailyResetTime)
        designWeeklyResetCountdown = WeeklyCountdownCalculator.calculate(from: rawDesignWeeklyResetTime)
    }
    // MARK: - WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            guard let self, webView === self.backgroundWebView else { return }
            self.invalidatePendingScrapes()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            self?.handleNavigationFinished(webView: webView)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            self?.handleNavigationFailure("Navigation failed: \(error.localizedDescription)")
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            self?.handleNavigationFailure("Load failed: \(error.localizedDescription)")
        }
    }

    nonisolated func isAllowedBackgroundNavigation(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && provider.isAllowedHost(url.host)
    }

    nonisolated func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url, isAllowedBackgroundNavigation(url) else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    // With the Claude Code login, the web view loads only to count resets. claude.ai can
    // finish a second navigation to its login page after that check ends. Ignore it, or
    // the logged-out path clears the Daily usage the API already filled.
    private func handleNavigationFailure(_ message: String) {
        guard !isUsingClaudeCodeLogin else {
            if isCheckingClaudeResets { finishClaudeResetsCheck(nil) }
            return
        }
        if message.lowercased().contains("bad url") { return }
        setError(message)
    }

    private func handleNavigationFinished(webView: WKWebView) {
        guard webView === backgroundWebView, let url = webView.url else { return }

        if isUsingClaudeCodeLogin {
            if isCheckingClaudeResets { handleResetsCheckNavigation(webView: webView, url: url) }
            return
        }
        let urlString = url.absoluteString.lowercased()

        if provider.isLoginPage(urlString) {
            debugInfo = navigationDiagnostic(state: "loginPage", url: urlString)
            setLoggedOut()
            setError("Click the person icon next to \(provider.displayName) to log in.")
            return
        }

        if provider.isUsagePage(url) || provider.canScrapeUsageFromURL(url) {
            scheduleScrape(from: webView)
            return
        }

        if urlString.contains("/callback") {
            debugInfo = navigationDiagnostic(state: "oauthCallback", url: urlString)
            scheduleUsagePageReload(from: webView, delay: 1.5)
            return
        }

        if provider.isOAuthHandshakeURL(url) {
            debugInfo = navigationDiagnostic(state: "oauthHandshake", url: urlString)
            setLoggedOut()
            setError("Click the person icon next to \(provider.displayName) to log in.")
            return
        }

        if provider.isPrimaryHost(url.host),
           !urlString.contains("/oauth"), !urlString.contains("/callback") {
            debugInfo = navigationDiagnostic(state: "redirectingToUsage", url: urlString)
            webView.load(URLRequest(url: provider.usageURL))
            return
        }

        debugInfo = navigationDiagnostic(state: "unhandled", url: urlString)
        setError("Couldn't load \(provider.displayName) usage. Will retry automatically.")
    }

    private func scheduleScrape(from webView: WKWebView) {
        pendingScrapeWorkItem?.cancel()
        let generation = scrapeGeneration
        let workItem = DispatchWorkItem { [weak self, weak webView] in
            guard let self, let webView else { return }
            self.scrapeUsage(from: webView, generation: generation)
        }
        pendingScrapeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.scrapeDelay, execute: workItem)
    }

    private func scheduleUsagePageReload(from webView: WKWebView, delay: TimeInterval) {
        let generation = scrapeGeneration
        let workItem = DispatchWorkItem { [weak self, weak webView] in
            guard let self, let webView, webView === self.backgroundWebView, generation == self.scrapeGeneration else { return }
            webView.load(URLRequest(url: self.provider.usageURL))
        }
        pendingScrapeWorkItem?.cancel()
        pendingScrapeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func navigationDiagnostic(state: String, url: String) -> String {
        """
        {
          "provider": "\(provider.id)",
          "navigationState": "\(state)",
          "finalURL": "\(url)",
          "expectedUsageFragment": "\(provider.usagePathFragment)",
          "primaryHost": "\(provider.primaryHost)"
        }
        """
    }

    // MARK: - Scraping

    private func isScrapeWebView(_ webView: WKWebView) -> Bool {
        if webView === backgroundWebView { return true }
        return isUsageBrowserOpen && webView === usageBrowserWebView
    }

    private func scrapeUsage(from webView: WKWebView, generation: Int) {
        guard isScrapeWebView(webView),
              generation == scrapeGeneration,
              !webView.isLoading,
              let sourceURL = webView.url,
              provider.isUsagePage(sourceURL) || provider.canScrapeUsageFromURL(sourceURL) else { return }
        webView.callAsyncJavaScript(
            provider.scrapingScript,
            arguments: [:],
            in: nil,
            in: .page
        ) { [weak self, weak webView] result in
            Task { @MainActor [weak self, weak webView] in
                guard let self,
                      let webView,
                      self.isScrapeWebView(webView),
                      generation == self.scrapeGeneration else { return }
                switch result {
                case .success(let value):
                    self.handleScrapingResult(value, error: nil, sourceURL: sourceURL)
                case .failure(let error):
                    self.handleScrapingResult(nil, error: error, sourceURL: sourceURL)
                }
            }
        }
    }

    private func handleScrapingResult(_ result: Any?, error: Error?, sourceURL: URL? = nil) {
        if let error = error {
            let nsError = error as NSError
            var details: [String: Any] = [
                "provider": provider.id,
                "domain": nsError.domain,
                "code": nsError.code,
                "description": error.localizedDescription,
                "url": sourceURL?.absoluteString ?? ""
            ]
            if let jsMessage = nsError.userInfo["WKJavaScriptExceptionMessage"] as? String {
                details["jsExceptionMessage"] = jsMessage
            }
            if let jsLine = nsError.userInfo["WKJavaScriptExceptionLineNumber"] {
                details["jsExceptionLine"] = jsLine
            }
            if let jsonData = try? JSONSerialization.data(withJSONObject: details, options: [.prettyPrinted, .sortedKeys]),
               let jsonString = String(data: jsonData, encoding: .utf8) {
                debugInfo = jsonString
            }
            setError("Script error: \(error.localizedDescription)")
            return
        }

        guard let dict = result as? [String: Any] else {
            setError("Invalid response format")
            return
        }

        debugInfo = dict["debug"] as? String ?? ""

        guard let success = dict["success"] as? Bool, success else {
            setError(dict["error"] as? String ?? "Failed to parse usage")
            return
        }

        let data = ScrapedUsageData(
            percentage: dict["percentage"] as? Int,
            resetTime: dict["resetTime"] as? String,
            isSessionDisabled: dict["isSessionDisabled"] as? Bool ?? false,
            weeklyPercentage: dict["weeklyPercentage"] as? Int,
            weeklyResetTime: dict["weeklyResetTime"] as? String,
            geminiSharedDescription: dict["geminiSharedDescription"] as? String,
            geminiThirdPartyDescription: dict["geminiThirdPartyDescription"] as? String,
            geminiExtraRows: GeminiExtraRow.list(from: dict["geminiExtraRows"]),
            sonnetWeeklyPercentage: dict["sonnetWeeklyPercentage"] as? Int,
            sonnetWeeklyResetTime: dict["sonnetWeeklyResetTime"] as? String,
            designDailyPercentage: dict["designDailyPercentage"] as? Int,
            designDailyResetTime: dict["designDailyResetTime"] as? String,
            designWeeklyPercentage: dict["designWeeklyPercentage"] as? Int,
            designWeeklyResetTime: dict["designWeeklyResetTime"] as? String,
            sonnetWeeklyLabel: dict["sonnetWeeklyLabel"] as? String,
            designDailyLabel: dict["designDailyLabel"] as? String,
            designWeeklyLabel: dict["designWeeklyLabel"] as? String,
            email: dict["email"] as? String,
            organizationName: dict["orgName"] as? String,
            planName: dict["planName"] as? String,
            availableResets: dict["availableResets"] as? Int,
            resets: UsageReset.list(from: dict["resets"]),
            creditsUsed: dict["creditsUsed"] as? Double,
            creditsLimit: dict["creditsLimit"] as? Double,
            onDemandUsed: dict["onDemandUsed"] as? Double,
            extraUsageUsed: dict["extraUsageUsed"] as? Double,
            extraUsageLimit: dict["extraUsageLimit"] as? Double
        )
        applyScrapedData(data)
    }
}

// MARK: - Supporting Types

private struct ScrapedUsageData {
    let percentage: Int?
    let resetTime: String?
    let isSessionDisabled: Bool
    let weeklyPercentage: Int?
    let weeklyResetTime: String?
    let geminiSharedDescription: String?
    let geminiThirdPartyDescription: String?
    let geminiExtraRows: [GeminiExtraRow]
    let sonnetWeeklyPercentage: Int?
    let sonnetWeeklyResetTime: String?
    let designDailyPercentage: Int?
    let designDailyResetTime: String?
    let designWeeklyPercentage: Int?
    let designWeeklyResetTime: String?
    let sonnetWeeklyLabel: String?
    let designDailyLabel: String?
    let designWeeklyLabel: String?
    let email: String?
    let organizationName: String?
    let planName: String?
    let availableResets: Int?
    let resets: [UsageReset]
    let creditsUsed: Double?
    let creditsLimit: Double?
    let onDemandUsed: Double?
    let extraUsageUsed: Double?
    let extraUsageLimit: Double?
}

// MARK: - Cache Maintenance

// Polling one page every 30 seconds makes WebKit hoard response data: each load writes a
// fresh, never-reused NetworkCache entry, and WebKit sizes that cache from *available*
// disk space, so on a roomy volume the container grew past 750 MB (~845 MB of writes a
// day). That matters beyond the footprint: under disk pressure macOS asks cache_delete to
// reclaim space, and cache_delete kills an app before purging its container caches —
// picking the fattest ones, and rating an LSUIElement accessory app NonInteractive, so
// this app gets terminated (0xBADDD15C) while windowed apps are spared.
//
// WebKit exposes no cache-size cap, so the only lever is to purge on a schedule. A counter
// bounds it without the recurring walk of thousands of files a byte limit would need.
// Measured with a 1-minute interval: 330 MB collapses to ~5 MB and re-settles at ~44 MB,
// nearly all of it the cold-cache asset refetch on the next load rather than accumulation,
// so the hourly interval trades one asset refetch per hour for a cache an order of
// magnitude smaller.
enum CacheMaintenance {
    static let purgeEveryNRefreshes = 30  // ~1 hour at a 2-minute refresh interval

    // Response caches only. Cookies and local/session storage hold the signed-in session,
    // so purging them would log the user out on a timer.
    static let httpCacheDataTypes: Set<String> = [
        WKWebsiteDataTypeDiskCache,
        WKWebsiteDataTypeMemoryCache,
        WKWebsiteDataTypeFetchCache
    ]

    // Purges once on the first refresh after launch, then on the interval. The launch purge
    // is what reclaims a cache an earlier version already grew large, and it matters most
    // when the app is reopened after being terminated: the disk is still under the pressure
    // that caused the kill, so shrinking now beats shrinking an hour from now.
    static func shouldPurge(refreshCount: Int, every interval: Int = purgeEveryNRefreshes) -> Bool {
        guard interval > 0, refreshCount > 0 else { return false }
        return refreshCount == 1 || refreshCount % interval == 0
    }

    static func purge(from dataStore: WKWebsiteDataStore = .default(), completion: @escaping () -> Void = {}) {
        dataStore.removeData(ofTypes: httpCacheDataTypes, modifiedSince: .distantPast, completionHandler: completion)
    }
}

// MARK: - Daily Countdown Calculator

// Converts a daily reset that names an absolute clock time (e.g. Codex's
// "Resets 9:55 PM") into a countdown to its next occurrence. Strings with no clock
// time (e.g. Claude's already-relative "Resets in 2 hr 40 min") pass through unchanged.
enum DailyCountdownCalculator {
    static func calculate(from resetString: String?, currentDate: Date = Date()) -> String? {
        guard let resetString = resetString else { return nil }

        // A reset that names a full date (Cursor's monthly billing-cycle end)
        // counts down to that date, not to the next day at that clock time.
        if WeeklyCountdownCalculator.extractAbsoluteDate(from: resetString) != nil {
            return WeeklyCountdownCalculator.calculate(from: resetString, currentDate: currentDate)
        }

        guard let (hour, minute) = WeeklyCountdownCalculator.extractTime(from: resetString) else {
            return stripResetPrefix(resetString)
        }

        guard let targetDate = nextOccurrence(hour: hour, minute: minute, from: currentDate) else {
            return stripResetPrefix(resetString)
        }

        return WeeklyCountdownCalculator.formatCountdown(from: currentDate, to: targetDate)
    }

    // The UI already labels the row "Resets in", so drop a leading "Resets"/"Resets in"
    // that the raw page text (e.g. Claude's "Resets in 2 hr 40 min") carries.
    static func stripResetPrefix(_ string: String) -> String {
        let pattern = #"^\s*resets?\s+(in\s+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return string
        }
        let range = NSRange(string.startIndex..., in: string)
        let stripped = regex.stringByReplacingMatches(in: string, range: range, withTemplate: "")
        return stripped.trimmingCharacters(in: .whitespaces)
    }

    private static func nextOccurrence(hour: Int, minute: Int, from currentDate: Date) -> Date? {
        let calendar = Calendar.current
        guard let target = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: currentDate) else {
            return nil
        }

        if target <= currentDate {
            return calendar.date(byAdding: .day, value: 1, to: target)
        }
        return target
    }
}

// MARK: - Weekly Countdown Calculator

enum WeeklyCountdownCalculator {
    private static let dayAbbreviations = ["Sun": 1, "Mon": 2, "Tue": 3, "Wed": 4, "Thu": 5, "Fri": 6, "Sat": 7]
    private static let monthNumbers = [
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
        "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12
    ]

    static func calculate(from resetString: String?, currentDate: Date = Date()) -> String? {
        guard let resetString = resetString else { return nil }

        if let targetDate = extractAbsoluteDate(from: resetString) {
            return formatCountdown(from: currentDate, to: targetDate)
        }

        guard let weekday = extractWeekday(from: resetString),
              let (hour, minute) = extractTime(from: resetString) else {
            return DailyCountdownCalculator.stripResetPrefix(resetString)
        }

        guard let targetDate = calculateTargetDate(weekday: weekday, hour: hour, minute: minute, from: currentDate) else {
            return DailyCountdownCalculator.stripResetPrefix(resetString)
        }

        return formatCountdown(from: currentDate, to: targetDate)
    }

    static func extractAbsoluteDate(from string: String, calendar: Calendar = .current) -> Date? {
        let pattern = #"\b(Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:tember)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\s+(\d{1,2}),\s+(\d{4})(?:\s+at)?\s+(\d{1,2}):(\d{2})\s*(AM|PM)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
              let monthRange = Range(match.range(at: 1), in: string),
              let dayRange = Range(match.range(at: 2), in: string),
              let yearRange = Range(match.range(at: 3), in: string),
              let hourRange = Range(match.range(at: 4), in: string),
              let minuteRange = Range(match.range(at: 5), in: string),
              let ampmRange = Range(match.range(at: 6), in: string),
              let month = monthNumbers[String(string[monthRange]).prefix(3).lowercased()],
              let day = Int(string[dayRange]),
              let year = Int(string[yearRange]),
              var hour = Int(string[hourRange]),
              let minute = Int(string[minuteRange]) else {
            return nil
        }

        let ampm = String(string[ampmRange]).uppercased()
        if ampm == "PM" && hour != 12 { hour += 12 }
        else if ampm == "AM" && hour == 12 { hour = 0 }

        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return calendar.date(from: components)
    }

    static func extractWeekday(from string: String) -> Int? {
        for (abbrev, weekday) in dayAbbreviations {
            if string.contains(abbrev) { return weekday }
        }
        return nil
    }

    static func extractTime(from string: String) -> (hour: Int, minute: Int)? {
        let pattern = #"(\d{1,2}):(\d{2})\s*(AM|PM)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
              let hourRange = Range(match.range(at: 1), in: string),
              let minuteRange = Range(match.range(at: 2), in: string),
              let ampmRange = Range(match.range(at: 3), in: string) else {
            return nil
        }

        var hour = Int(string[hourRange]) ?? 0
        let minute = Int(string[minuteRange]) ?? 0
        let ampm = String(string[ampmRange]).uppercased()

        if ampm == "PM" && hour != 12 { hour += 12 }
        else if ampm == "AM" && hour == 12 { hour = 0 }

        return (hour, minute)
    }

    static func calculateTargetDate(weekday: Int, hour: Int, minute: Int, from currentDate: Date = Date()) -> Date? {
        let calendar = Calendar.current
        let currentWeekday = calendar.component(.weekday, from: currentDate)

        var daysUntilReset = weekday - currentWeekday
        if daysUntilReset < 0 { daysUntilReset += 7 }

        guard var targetDate = calendar.date(byAdding: .day, value: daysUntilReset, to: currentDate) else { return nil }
        targetDate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: targetDate) ?? targetDate

        if targetDate <= currentDate {
            targetDate = calendar.date(byAdding: .day, value: 7, to: targetDate) ?? targetDate
        }

        return targetDate
    }

    static func formatCountdown(from currentDate: Date = Date(), to targetDate: Date) -> String {
        let components = Calendar.current.dateComponents([.day, .hour, .minute], from: currentDate, to: targetDate)
        var parts: [String] = []

        if let days = components.day, days > 0 { parts.append("\(days)d") }
        if let hours = components.hour, hours > 0 { parts.append("\(hours)hr") }
        if let minutes = components.minute, minutes > 0 { parts.append("\(minutes)min") }

        return parts.isEmpty ? "< 1min" : parts.joined(separator: " ")
    }
}

// MARK: - JavaScript Scraping Script

enum UsageScrapingScript {
    // Executed via WKWebView.callAsyncJavaScript: the script body IS the async function body,
    // so top-level `await` works and the returned value is the resolved value.
    //
    // The page is fully client-side rendered — on a fresh load, the usage heading and "% used"
    // text appear only after React + react-query fetch and hydrate. We poll for both the DOM
    // to populate and for the react-query cache in IndexedDB to hold account data.
    static let script = """
    const result = {
        success: false,
        percentage: null,
        resetTime: null,
        weeklyPercentage: null,
        weeklyResetTime: null,
        sonnetWeeklyPercentage: null,
        sonnetWeeklyResetTime: null,
        designWeeklyPercentage: null,
        designWeeklyResetTime: null,
        email: null,
        orgName: null,
        planName: null,
        error: null,
        debug: ''
    };

    const sleep = (ms) => new Promise(r => setTimeout(r, ms));
    const limitLabels = ['Current session', 'All models', 'Sonnet only', 'Claude Design'];
    const textSelector = 'span,p,div,h1,h2,h3,h4,a,button';

    const readAccountFromIDB = () => new Promise((resolve) => {
        try {
            const req = indexedDB.open('keyval-store');
            req.onerror = () => resolve(null);
            req.onsuccess = () => {
                try {
                    const db = req.result;
                    const tx = db.transaction('keyval', 'readonly');
                    const store = tx.objectStore('keyval');
                    const get = store.get('react-query-cache');
                    get.onerror = () => resolve(null);
                    get.onsuccess = () => resolve(get.result || null);
                } catch (e) {
                    resolve(null);
                }
            };
            setTimeout(() => resolve(null), 2000);
        } catch (e) {
            resolve(null);
        }
    });

    const findHeading = () => Array.from(document.querySelectorAll('h1, h2, h3'))
        .find(h => (h.textContent || '').trim().toLowerCase().includes('usage limits'));

    const pageHasUsage = () => {
        const bodyText = document.body.innerText || document.body.textContent || '';
        return /%\\s*used/i.test(bodyText) ||
            (document.querySelector('[role="progressbar"]') !== null && limitLabels.some(label => bodyText.includes(label)));
    };

    const cacheHasAccount = (cache) => {
        const queries = cache && cache.clientState && cache.clientState.queries;
        if (!Array.isArray(queries)) return false;
        return queries.some(q => {
            const key = q && q.queryKey;
            if (!Array.isArray(key) || key[0] !== 'current_account') return false;
            return !!(q.state && q.state.data && q.state.data.account);
        });
    };

    const pollAttempts = 60;      // 15s max wait
    const pollIntervalMs = 250;
    const logs = [];

    const normalizeText = (value) => (value || '').replace(/\\s+/g, ' ').trim();

    const getTexts = (container, selector = textSelector) => Array.from(container.querySelectorAll(selector))
        .map(el => normalizeText(el.textContent))
        .filter(text => text && text.length <= 180);

    const labelMatches = (text, label) => {
        const normalized = normalizeText(text).toLowerCase();
        const expected = label.toLowerCase();
        return normalized === expected || normalized.startsWith(expected + ' ');
    };

    const choosePlanLabel = (texts, progressCount) => {
        if (progressCount !== 1) return null;
        const matches = limitLabels.filter(label => texts.some(text => labelMatches(text, label)));
        return matches.length === 1 ? matches[0] : null;
    };

    const parsePercentage = (value) => {
        if (value === null || value === undefined) return null;
        const match = String(value).match(/(\\d+(?:\\.\\d+)?)/);
        return match ? Math.round(Number(match[1])) : null;
    };

    const getProgressPercentage = (progressBar) => {
        const ariaNow = parsePercentage(progressBar.getAttribute('aria-valuenow'));
        if (ariaNow !== null) return ariaNow;

        const ariaText = parsePercentage(progressBar.getAttribute('aria-valuetext'));
        if (ariaText !== null) return ariaText;

        const fill = Array.from(progressBar.children).find(child => child.style && child.style.width);
        return fill ? parsePercentage(fill.style.width) : null;
    };

    const findPlanRowForProgressBar = (progressBar) => {
        let node = progressBar.parentElement;
        while (node && node !== document.body) {
            const progressCount = node.querySelectorAll('[role="progressbar"]').length;
            const label = choosePlanLabel(getTexts(node), progressCount);
            if (label) return { row: node, label };
            node = node.parentElement;
        }
        return null;
    };

    const findGroupByHeading = (row, heading) => {
        let node = row.parentElement;
        while (node && node !== document.body) {
            if (getTexts(node, 'h1,h2,h3,h4').some(text => text === heading)) return node;
            node = node.parentElement;
        }
        return null;
    };

    const findResetTextInTexts = (texts) => {
        // Prefer texts that start with "Reset(s)" over generic time matches — this avoids
        // picking up the whole-row text "Current sessionResets in 4 hr 54 min" when a tighter
        // child element "Resets in 4 hr 54 min" is also present.
        const startsWithReset = texts.find(text => /^resets?\\b/i.test(text));
        if (startsWithReset) return startsWithReset;
        return texts.find(text => /\\b\\d+\\s*(?:days?|d|hours?|hrs?|hr|h|minutes?|mins?|min)\\b/i.test(text)) || null;
    };

    const findResetText = (label, row) => {
        const directReset = findResetTextInTexts(getTexts(row));
        if (directReset) return directReset;

        if (label === 'All models' || label === 'Sonnet only' || label === 'Claude Design') {
            const weeklyGroup = findGroupByHeading(row, 'Weekly limits');
            if (weeklyGroup) return findResetTextInTexts(getTexts(weeklyGroup));
        }

        return null;
    };

    const getProgressRowData = (labelText) => {
        const progressBars = Array.from(document.querySelectorAll('[role="progressbar"]'));
        for (const progressBar of progressBars) {
            const planRow = findPlanRowForProgressBar(progressBar);
            if (!planRow || planRow.label !== labelText) continue;

            const percentage = getProgressPercentage(progressBar);
            const resetTime = findResetText(labelText, planRow.row);
            logs.push(`Progressbar data for "${labelText}": %=${percentage}, reset=${resetTime}`);
            return { percentage, resetTime };
        }

        logs.push(`Progressbar row for "${labelText}" not found`);
        return null;
    };

    const getTextRowData = (labelText) => {
        const allElements = Array.from(document.querySelectorAll(textSelector));
        const labelEl = allElements.find(el => labelMatches(el.textContent, labelText));

        if (!labelEl) {
            logs.push(`Label "${labelText}" not found`);
            return null;
        }

        let row = labelEl.parentElement;
        while (row && row !== document.body) {
            const text = row.textContent || '';
            const hasUsage = /\\d+(?:\\.\\d+)?\\s*%\\s*used/i.test(text);
            const hasSingleLabel = limitLabels.filter(label => getTexts(row).some(t => labelMatches(t, label))).length === 1;
            if (hasUsage && hasSingleLabel) break;
            row = row.parentElement;
        }

        if (!row || row === document.body) {
            logs.push(`Text container for "${labelText}" not found`);
            return null;
        }

        const text = row.textContent || '';
        const percentMatch = text.match(/(\\d+(?:\\.\\d+)?)\\s*%\\s*used/i);
        const resetTime = findResetText(labelText, row);
        logs.push(`Text data for "${labelText}": %=${percentMatch?.[1]}, reset=${resetTime}`);

        return {
            percentage: percentMatch ? Math.round(Number(percentMatch[1])) : null,
            resetTime: resetTime || null
        };
    };

    const findRowData = (labelText) => {
        const progressData = getProgressRowData(labelText);
        if (progressData && progressData.percentage !== null) return progressData;
        return getTextRowData(labelText);
    };

    try {
        let cache = null;
        for (let i = 0; i < pollAttempts; i++) {
            if (!cache || !cacheHasAccount(cache)) cache = await readAccountFromIDB();
            // Wait until the usage UI is present. Claude now exposes some rows only through
            // progressbar aria attributes, so "% used" text is not always available.
            if ((findHeading() || pageHasUsage()) && (cacheHasAccount(cache) || pageHasUsage())) break;
            await sleep(pollIntervalMs);
        }

        const queries = (cache && cache.clientState && cache.clientState.queries) || [];
        for (const q of queries) {
            const key = q && q.queryKey;
            if (!Array.isArray(key) || key[0] !== 'current_account') continue;
            const acc = q.state && q.state.data && q.state.data.account;
            if (!acc) continue;
            if (!result.email && acc.email_address) result.email = acc.email_address;
            if (!result.orgName && Array.isArray(acc.memberships) && acc.memberships[0] && acc.memberships[0].organization) {
                result.orgName = acc.memberships[0].organization.name || null;
            }
        }

        const heading = findHeading();
        if (heading) {
            logs.push(`Found heading: ${heading.textContent.trim()}`);
            const row = heading.parentElement;
            if (row) {
                const badge = Array.from(row.children).find(el => el !== heading && el.textContent.trim());
                if (badge) {
                    const text = badge.textContent.trim();
                    if (/^(Team|Pro|Free|Enterprise|Max|Business)$/i.test(text)) result.planName = text;
                }
            }
        } else {
            logs.push('Heading "Your usage limits" not found');
        }

        const daily = findRowData('Current session');
        if (daily) {
            result.percentage = daily.percentage;
            result.resetTime = daily.resetTime;
        }

        const weekly = findRowData('All models');
        if (weekly) {
            result.weeklyPercentage = weekly.percentage;
            result.weeklyResetTime = weekly.resetTime;
        }

        const sonnet = findRowData('Sonnet only');
        if (sonnet) {
            result.sonnetWeeklyPercentage = sonnet.percentage;
            result.sonnetWeeklyResetTime = sonnet.resetTime;
        }

        const design = findRowData('Claude Design');
        if (design) {
            result.designWeeklyPercentage = design.percentage;
            result.designWeeklyResetTime = design.resetTime;
        }

        const allProgressbars = Array.from(document.querySelectorAll('[role="progressbar"]'));

        // Global fallback if labels failed but % used exists
        if (result.percentage === null) {
            const allText = document.body.innerText;
            const percentMatches = [...allText.matchAll(/(\\d+)\\s*%\\s*used/gi)];
            if (percentMatches.length > 0) {
                logs.push(`Fallback: Found ${percentMatches.length} percentages via global search`);
                result.percentage = parseInt(percentMatches[0][1], 10);
                if (percentMatches[1]) result.weeklyPercentage = parseInt(percentMatches[1][1], 10);
                if (percentMatches[2]) result.sonnetWeeklyPercentage = parseInt(percentMatches[2][1], 10);
            }
        }

        // Ordered-progressbar fallback: when label matching finds nothing but progressbars exist,
        // assume historic order (daily, weekly, sonnet weekly, design weekly). Better than "--".
        if (result.percentage === null && allProgressbars.length > 0) {
            const ordered = allProgressbars
                .map(pb => getProgressPercentage(pb))
                .filter(p => p !== null);
            if (ordered.length > 0) {
                logs.push(`Fallback: Using ${ordered.length} progressbars in document order`);
                result.percentage = ordered[0] ?? null;
                if (ordered[1] !== undefined) result.weeklyPercentage = ordered[1];
                if (ordered[2] !== undefined) result.sonnetWeeklyPercentage = ordered[2];
                if (ordered[3] !== undefined) result.designWeeklyPercentage = ordered[3];
            }
        }

        const progressbarDiagnostics = allProgressbars.slice(0, 10).map((pb, i) => ({
            index: i,
            ariaValueNow: pb.getAttribute('aria-valuenow'),
            ariaValueText: pb.getAttribute('aria-valuetext'),
            ariaLabel: pb.getAttribute('aria-label'),
            nearbyText: normalizeText(pb.parentElement?.parentElement?.textContent || pb.parentElement?.textContent || '').substring(0, 200)
        }));

        const headingDiagnostics = Array.from(document.querySelectorAll('h1, h2, h3, h4'))
            .map(h => normalizeText(h.textContent))
            .filter(Boolean)
            .slice(0, 30);

        const percentUsedMatches = [...((document.body.innerText || '').matchAll(/[^\\n]{0,40}\\d+\\s*%\\s*used[^\\n]{0,40}/gi))]
            .map(m => normalizeText(m[0]))
            .slice(0, 10);

        result.debug = JSON.stringify({
            daily, weekly, sonnet, design,
            planName: result.planName,
            cacheHasAccount: cacheHasAccount(cache),
            usageHeadingFound: !!findHeading(),
            progressbarCount: allProgressbars.length,
            progressbars: progressbarDiagnostics,
            headings: headingDiagnostics,
            percentUsedMatches,
            logs,
            url: location.href
        }, null, 2);

        result.success = result.percentage !== null || result.email !== null;
        if (!result.success) result.error = 'No usage data found. Logs: ' + logs.join(' | ');

    } catch (e) {
        result.error = 'Script error: ' + e.message;
        result.debug += '\\nException: ' + e.stack;
    }

    return result;
    """
}
