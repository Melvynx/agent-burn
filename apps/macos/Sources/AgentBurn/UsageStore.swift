import SwiftUI

enum UsagePeriod: String, CaseIterable, Identifiable {
  case today, yesterday, rtd, wtd, mtd, week, month, ytd, all
  var id: String { rawValue }
  var arguments: [String] {
    ["summary"] + (self == .all || self == .rtd ? [] : [rawValue]) + ["--value"]
  }
  var label: String {
    switch self {
    case .today: "Today"
    case .all: "All time"
    case .yesterday: "Yesterday"
    case .rtd: "Reset to date"
    case .wtd: "Week to date"
    case .ytd: "Year to date"
    case .week: "Last 7 days"
    case .mtd: "This month"
    case .month: "Last 30 days"
    }
  }
}

@MainActor
@Observable
final class UsageStore {
  var summary: SummaryReport?
  var reports: [String: HarnessReport] = [:]
  var updated: [String: Date] = [:]
  var errors: [String: String] = [:]
  var isLoading: Bool { isRefreshing || summaryTask != nil }
  private var isRefreshing = false
  private var summaryTask: Task<Void, Never>?
  private var pendingSummary: (query: SummaryQuery, force: Bool)?
  private var pendingHistory: SummaryQuery?
  private var summaryErrors: [String: String] = [:]
  private var currentQuery: SummaryQuery {
    SummaryQuery(
      period: period == .rtd ? .all : period,
      agent: selection == "summary" ? nil : selection)
  }
  var hasPeriodDetails: Bool { savedSummary(for: currentQuery) != nil }
  var period = UsagePeriod.mtd {
    didSet {
      guard oldValue != period else { return }
      changePeriod()
    }
  }
  var selection = "summary" {
    didSet {
      guard oldValue != selection else { return }
      changePeriod()
    }
  }
  var customPath: String { didSet { defaults.set(customPath, forKey: "cliPath") } }
  var codexHomes: String { didSet { defaults.set(codexHomes, forKey: "codexHomes") } }
  var offline: Bool { didSet { defaults.set(offline, forKey: "offline") } }
  var refreshMinutes: Int { didSet { defaults.set(refreshMinutes, forKey: "refreshMinutes") } }
  var quotaSource: QuotaSource {
    didSet { defaults.set(quotaSource.rawValue, forKey: "quotaSource") }
  }
  var quotaChartRange: QuotaChartRange {
    didSet { defaults.set(quotaChartRange.rawValue, forKey: "quotaChartRange") }
  }
  var cursorQuotaChartRange = QuotaChartRange.rtd
  private var history: [String: [QuotaSample]] = [:]
  @ObservationIgnored private var chartCache: [String: QuotaHistory.ChartSeries] = [:]
  private var quotaHistory = QuotaHistory() {
    didSet { chartCache.removeAll() }
  }
  private var quotaSourceKey: String { customPath + "|" + codexHomes }
  private var quotaFileDate: QuotaHistoryFile.Revision?
  private let quotaReader: QuotaArchiveReader
  private var configuredQuotaSource: String?
  private var collectedQuotaSource: String?
  private var lastProbe: [String: Date] = [:]
  private var isCollectingQuotas = false
  private var pendingForcedCollection = false
  var quotaCheckDate = Date.now
  private let defaults: UserDefaults
  private let historyURL: URL
  private let cacheURL: URL
  private var cache: ReportCache?
  private var storedClaudeAccount: ClaudeAccount?
  private var archive = MetricsArchive()
  private var archiveWritable = true
  var archiveURL: URL {
    cacheURL.deletingLastPathComponent().appendingPathComponent("metrics-history.json")
  }
  var recoveredCursor: AgentUsage? {
    cache?.summaries["cursor-recovered"]?.report.agents.first { $0.agent == "cursor" }
  }
  var knownAgents: [String] {
    Set(
      (summary?.agents.map(\.agent) ?? []) + (cache?.agentNames ?? []) + Array(archive.agents.keys)
    ).sorted()
  }
  private var sourceKey: String { customPath + "|" + codexHomes + "|" + String(offline) }
  private var started = false

  init(defaults: UserDefaults = .standard, period: UsagePeriod = .all, storageDirectory: URL? = nil)
  {
    self.period = period
    self.defaults = defaults
    customPath = defaults.string(forKey: "cliPath") ?? ""
    codexHomes =
      defaults.string(forKey: "codexHomes")
      ?? SourcePaths.codexHomes(
        home: FileManager.default.homeDirectoryForCurrentUser.path,
        inherited: ProcessInfo.processInfo.environment["CODEX_HOME"])
    offline = defaults.bool(forKey: "offline")
    // Each refresh rescans every agent log, so short intervals are opt-in, not the default.
    refreshMinutes =
      defaults.object(forKey: "refreshMinutes") == nil
      ? 15 : max(1, defaults.integer(forKey: "refreshMinutes"))
    quotaSource = QuotaSource(rawValue: defaults.string(forKey: "quotaSource") ?? "") ?? .codex
    quotaChartRange =
      QuotaChartRange(rawValue: defaults.string(forKey: "quotaChartRange") ?? "") ?? .rte
    cursorQuotaChartRange = .rtd
    historyURL =
      (storageDirectory
      ?? FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/Agent Burn"))
      .appendingPathComponent("quota-history.json")
    cacheURL = historyURL.deletingLastPathComponent().appendingPathComponent("report-cache.json")
    quotaReader = QuotaArchiveReader(
      file: QuotaHistoryFile(directory: historyURL.deletingLastPathComponent()))
    defaults.set(codexHomes, forKey: "codexHomes")
    if let data = try? Data(contentsOf: historyURL),
      let decoded = try? JSONDecoder().decode([String: [QuotaSample]].self, from: data)
    {
      history = decoded
    }
    if let decoded = try? ReportCacheFile(directory: cacheURL.deletingLastPathComponent())
      .load(source: sourceKey)
    {
      cache = decoded
      summary = decoded.summaries[period.rawValue]?.report ?? decoded.summaries["all"]?.report
      updated["summary"] =
        decoded.summaries[period.rawValue]?.date
        ?? decoded.summaries["all"]?.date
      for (agent, saved) in decoded.harnesses {
        reports[agent] = saved.report
        updated[agent] = saved.date
      }
    }
    storedClaudeAccount = ClaudeAccountFile(directory: cacheURL.deletingLastPathComponent()).load()
    rememberClaudeAccount(
      latestClaudeAccount(cache?.summaries.values.compactMap(\.report.claudeAccount) ?? []))
    do {
      archive = try MetricsArchiveFile(url: archiveURL).load() ?? MetricsArchive()
      for (key, saved) in (cache?.summaries ?? [:]).sorted(by: { lhs, rhs in
        metricsIngestOrder((lhs.key, lhs.value.date), (rhs.key, rhs.value.date))
      }) {
        archive.ingest(saved.report, policy: metricsIngestPolicy(for: key))
      }
      if !archive.agents.isEmpty {
        try MetricsArchiveFile(url: archiveURL).save(archive)
      }
    } catch {
      archiveWritable = false
      errors["archive"] =
        "Metrics history could not be read or saved. Existing files have been preserved."
    }
    if storageDirectory != nil { reloadQuotas() }
    publishSummary()
  }

  /// Same as `reloadQuotas`, but decodes the multi-megabyte archive off the main
  /// thread so the window never stops responding while the collector writes it.
  func reloadQuotasInBackground() async {
    let reader = quotaReader
    let date = reader.file.revision
    if date == quotaFileDate { return }
    let loaded = await Task.detached(priority: .utility) { Result { try reader.load() } }.value
    guard date == reader.file.revision else { return }
    switch loaded {
    case .success(let saved):
      if let saved { quotaHistory = saved }
      quotaFileDate = date
      errors["quotaHistory"] = nil
    case .failure:
      errors["quotaHistory"] =
        "Quota history could not be read. The last available readings are preserved."
    }
  }

  func reloadQuotas() {
    do {
      let reader = quotaReader
      let date = reader.file.revision
      if date == quotaFileDate { return }
      if let saved = try reader.load() {
        quotaHistory = saved
      }
      quotaFileDate = date
      errors["quotaHistory"] = nil
    } catch {
      errors["quotaHistory"] =
        "Quota history could not be read. The last available readings are preserved."
    }
  }

  func start() async {
    guard !started else { return }
    started = true
    configureQuotaCollector()
    if defaults.object(forKey: "backgroundQuotas") as? Bool != false {
      do { try await QuotaService.registerForCurrentBundle() } catch {
        errors["quotaService"] =
          "Background collection could not start. Enable it in Settings → Background quota history."
      }
    }
    async let quotas: () = watchQuotas()
    async let reports: () = refreshReports()
    _ = await (quotas, reports)
    started = false
  }

  private func configureQuotaCollector() {
    guard configuredQuotaSource != quotaSourceKey else { return }
    do {
      try QuotaCollectorConfig(customPath: customPath, codexHomes: codexHomes)
        .save(directory: cacheURL.deletingLastPathComponent())
      configuredQuotaSource = quotaSourceKey
      errors["quotaConfig"] = nil
    } catch {
      errors["quotaConfig"] = "Background quota settings could not be saved."
    }
  }

  private func watchQuotas() async {
    while !Task.isCancelled {
      configureQuotaCollector()
      let backgroundEnabled = defaults.object(forKey: "backgroundQuotas") as? Bool != false
      let status = QuotaService.service.status
      let serviceError: String?
      if status != .enabled && backgroundEnabled {
        serviceError =
          status == .requiresApproval
          ? "Allow Agent Burn background activity in System Settings. Quotas are collected while this app is open."
          : "Background collection is unavailable. Enable it in Settings to continue collecting after quitting."
      } else {
        serviceError = nil
      }
      if errors["quotaService"] != serviceError { errors["quotaService"] = serviceError }
      await refreshQuotasIfNeeded(backgroundAvailable: status == .enabled)
      try? await Task.sleep(for: .seconds(5))
    }
  }

  func refreshQuotasIfNeeded(backgroundAvailable: Bool, now: Date = .now) async {
    let previous = quotaFileDate
    await reloadQuotasInBackground()
    let changed = quotaFileDate != previous
    let sourceChanged = collectedQuotaSource != nil && collectedQuotaSource != quotaSourceKey
    var agents = ["codex", "claude"]
    if cursorHasPromotionalCredits(summary?.cursorAccount) { agents.append("cursor") }

    // Poll for new readings without invalidating the dashboard every five seconds.
    // Keep the live/stale boundary exact even when the collector is offline.
    let elapsed = now.timeIntervalSince(quotaCheckDate)
    if changed || sourceChanged || elapsed >= 60 || elapsed < 0
      || quotaIsStale(at: now) != quotaIsStale(at: quotaCheckDate)
      || (agents + [claudeSessionQuotaAgent]).contains(where: { agent in
        guard let meter = forecast(for: agent) else { return false }
        return meter.isFresh(at: now) != meter.isFresh(at: quotaCheckDate)
      })
    {
      quotaCheckDate = now
    }

    // A normal launchd run can finish a few seconds after the minute mark.
    // Allow 15s for it, leaving another 15s before readings become stale.
    if sourceChanged {
      await collectQuotasNow()
      return
    }
    let providers = backgroundAvailable ? Set(agents) : QuotaCollector.providers
    let eligible = providers.filter { now.timeIntervalSince(lastProbe[$0] ?? .distantPast) >= 60 }
    func age(_ agent: String) -> TimeInterval {
      guard let reading = quotaHistory.latest(agent: agent, source: quotaSourceKey) else {
        return .infinity
      }
      return now.timeIntervalSince(reading.date)
    }
    let needsRecovery = eligible.contains {
      age($0) >= 75 || age($0) < -5 || quotaError(for: $0) != nil
    }
    if backgroundAvailable && !needsRecovery {
      collectedQuotaSource = quotaSourceKey
      return
    }
    // A failing provider must not cause a duplicate request for a fresh one,
    // or hold back another provider's recovery for a full minute.
    let due = eligible.filter {
      !backgroundAvailable || age($0) >= 60 || age($0) < -5 || quotaError(for: $0) != nil
    }
    if !due.isEmpty { await collectQuotasNow(agents: due) }
  }

  var isCheckingQuotas: Bool { isCollectingQuotas }

  /// `force` is a hard refresh. One requested during a running collection runs
  /// right after it rather than being dropped.
  func collectQuotasNow(force: Bool = false, agents: Set<String> = QuotaCollector.providers) async {
    guard !isCollectingQuotas else {
      if force { pendingForcedCollection = true }
      return
    }
    isCollectingQuotas = true
    defer { isCollectingQuotas = false }
    var force = force
    repeat {
      pendingForcedCollection = false
      configureQuotaCollector()
      collectedQuotaSource = quotaSourceKey
      let requested = force ? QuotaCollector.providers : agents
      for agent in requested { lastProbe[agent] = .now }
      do {
        try await QuotaCollector.collect(
          directory: cacheURL.deletingLastPathComponent(), force: force, agents: requested)
        errors["quotaCollector"] = nil
      } catch {
        errors["quotaCollector"] =
          "Quota collection could not save its readings. Existing history is preserved."
      }
      await reloadQuotasInBackground()
      quotaCheckDate = .now
      force = pendingForcedCollection
    } while force
  }

  /// Reopening the app must not restart the full refresh interval or rescan
  /// fresh reports. A missing, future-dated or previous-day report is due now.
  func reportDelay(at now: Date) -> TimeInterval {
    guard let summary = savedSummary(for: currentQuery) else { return 0 }
    var dates = [summary.date]
    for agent in ["codex", "claude"] where currentQuery.agent == nil || currentQuery.agent == agent
    {
      guard let date = cache?.harnesses[agent]?.date else { return 0 }
      dates.append(date)
    }
    let calendar = Calendar.current
    guard dates.allSatisfy({ $0 <= now && calendar.isDate($0, inSameDayAs: now) }),
      let oldest = dates.min()
    else { return 0 }
    return max(0, Double(refreshMinutes * 60) - now.timeIntervalSince(oldest))
  }

  private func refreshReports() async {
    while !Task.isCancelled {
      let delay = reportDelay(at: .now)
      if delay > 0 {
        try? await Task.sleep(for: .seconds(delay))
        continue
      }
      await refresh()
      // A failed scan must not put the refresh loop into a busy retry.
      try? await Task.sleep(for: .seconds(refreshMinutes * 60))
    }
  }

  func quotaError(for agent: String) -> String? {
    errors["quotaHistory"] ?? errors["quotaConfig"] ?? errors["quotaCollector"]
      ?? quotaHistory.failures[quotaSourceKey]?[agent]
  }

  /// Reports and live quotas together. `hard` re-reads every live meter now,
  /// bypassing shared readings and retrying each provider fallback.
  func refreshAll(hard: Bool = false) async {
    async let quotas: () = collectQuotasNow(force: hard)
    await refresh()
    await quotas
  }

  func refresh() async {
    guard !isRefreshing else { return }
    isRefreshing = true
    defer { isRefreshing = false }
    queueSummary(force: true, includeHistory: true)
    let summaries = summaryTask
    let selectedAgent = currentQuery.agent
    do {
      let executable = try CLIClient.executable(customPath: customPath)
      let useOffline = offline
      // Quota collection is independent; these reports provide spend details.
      // Every report rescans all agent logs, so run them one after another, never at once:
      // parallel scans used several gigabytes of RAM and every core, freezing the Mac.
      await summaries?.value
      for agent in ["codex", "claude"] where selectedAgent == nil || selectedAgent == agent {
        await loadHarness(agent, executable: executable, offline: useOffline)
      }
    } catch {
      for agent in ["codex", "claude"] where selectedAgent == nil || selectedAgent == agent {
        errors[agent] = error.localizedDescription
      }
    }
    await summaries?.value
  }

  private func savedSummary(for query: SummaryQuery) -> CachedReport<SummaryReport>? {
    guard cache?.source == sourceKey else { return nil }
    // An all-harness report can satisfy a focused request, never the reverse.
    return [cache?.summaries[query.cacheKey], cache?.summaries[query.period.rawValue]]
      .compactMap { $0 }.max { $0.date < $1.date }
  }

  private func isFresh(_ query: SummaryQuery, interval: TimeInterval? = nil) -> Bool {
    guard let saved = savedSummary(for: query) else { return false }
    return Calendar.current.isDateInToday(saved.date)
      && Date.now.timeIntervalSince(saved.date) < (interval ?? Double(refreshMinutes * 60))
  }

  private func publishSummary() {
    let saved = savedSummary(for: currentQuery)
    var report =
      archive.agents.isEmpty
      ? saved?.report
      : archive.report(period: period, live: saved?.report, resetStart: resetStartDate)
    // Publish once after incorporating the most recent account readings.
    let recent = cache?.summaries.values.sorted { $0.date > $1.date }.map(\.report) ?? []
    report?.cursorAccount = recent.lazy.compactMap(\.cursorAccount).first
    let claudeReports = recent.filter { $0.claudeAccount != nil || $0.claudeAccountStatus != nil }
    report?.claudeAccount = latestClaudeAccount(
      claudeReports.compactMap(\.claudeAccount) + [storedClaudeAccount].compactMap { $0 })
    report?.claudeAccountStatus = claudeReports.first?.claudeAccountStatus
    summary = report
    updated["summary"] = saved?.date
    errors["summary"] = summaryErrors[currentQuery.cacheKey]
  }

  private func queueSummary(force: Bool = false, includeHistory: Bool = false) {
    if cache?.source != sourceKey {
      cache = ReportCache(source: sourceKey, summaries: [:], harnesses: [:])
      reports = [:]
      updated = [:]
      summaryErrors = [:]
      publishSummary()
    }
    let query = currentQuery
    pendingSummary = force || !isFresh(query) ? (query, force) : nil
    if pendingHistory?.agent != query.agent { pendingHistory = nil }
    if includeHistory, query.period != .all {
      let history = SummaryQuery(period: .all, agent: query.agent)
      // Historic days need a daily backfill, not a rescan on every picker change.
      if !isFresh(history, interval: 86400) { pendingHistory = history }
    }
    guard summaryTask == nil, pendingSummary != nil || pendingHistory != nil else { return }
    summaryTask = Task {
      defer { summaryTask = nil }
      while pendingSummary != nil || pendingHistory != nil {
        // Coalesce quick selections before starting another expensive process.
        try? await Task.sleep(for: .milliseconds(200))
        if let pending = pendingSummary {
          pendingSummary = nil
          if pending.force || !isFresh(pending.query) { await loadSummary(pending.query) }
        } else if let history = pendingHistory {
          pendingHistory = nil
          if !isFresh(history, interval: 86400) { await loadSummary(history) }
        }
      }
    }
  }

  private func loadSummary(_ query: SummaryQuery) async {
    let source = sourceKey
    do {
      let executable = try CLIClient.executable(customPath: customPath)
      let report = try await CLIClient.read(
        SummaryReport.self, executable: executable,
        arguments: query.arguments, offline: offline, environment: ["CODEX_HOME": codexHomes])
      guard source == sourceKey else { return }
      cache?.summaries[query.cacheKey] = CachedReport(report: report, date: .now)
      saveCache()
      rememberClaudeAccount(report.claudeAccount)
      await recordAccountQuotas(report)
      guard source == sourceKey else { return }
      archive.ingest(report, policy: metricsIngestPolicy(for: query.cacheKey))
      if archiveWritable {
        do {
          try MetricsArchiveFile(url: archiveURL).save(archive)
          errors["archive"] = nil
        } catch {
          errors["archive"] = "Daily metrics could not be saved. Check the history file location."
        }
      }
      summaryErrors[query.cacheKey] = nil
      publishSummary()
    } catch {
      guard source == sourceKey else { return }
      summaryErrors[query.cacheKey] = error.localizedDescription
      if query == currentQuery { errors["summary"] = error.localizedDescription }
    }
  }

  private func loadHarness(_ agent: String, executable: URL, offline: Bool) async {
    do {
      let source = sourceKey
      let report = try await CLIClient.read(
        HarnessReport.self, executable: executable,
        arguments: ["harness", agent], offline: offline, environment: ["CODEX_HOME": codexHomes])
      guard source == sourceKey else { return }
      let date = Date.now
      cache?.harnesses[agent] = CachedReport(report: report, date: date)
      saveCache()
      reports[agent] = report
      updated[agent] = date
      errors[agent] = nil
    } catch { errors[agent] = error.localizedDescription }
  }

  func changePeriod() {
    publishSummary()
    queueSummary()
  }

  private func saveCache() {
    do {
      if let cache {
        try ReportCacheFile(directory: cacheURL.deletingLastPathComponent()).save(cache)
      }
      errors["cache"] = nil
    } catch { errors["cache"] = "Unable to save report history on this Mac." }
  }

  var chartDomain: ClosedRange<Date>? {
    guard period == .all else {
      return activityChartDomain(period: period, knownDates: [], resetStart: resetStartDate)
    }
    var dates = Set(summary?.daily?.map(\.date) ?? [])
    for days in archive.agents.values { dates.formUnion(days.keys) }
    return activityChartDomain(
      period: period, knownDates: Array(dates), resetStart: resetStartDate)
  }

  var remainingPercent: Double? {
    remainingQuota(
      for: quotaSource, forecast: forecast(for: quotaSource.rawValue),
      cursorAccount: summary?.cursorAccount, claudeAccount: summary?.claudeAccount)
  }

  func archivedDaily(for agent: String) -> [DailyUsage] {
    Array(archive.agents[agent, default: [:]].values).sorted { $0.date < $1.date }
  }

  func blendRates(for agent: String) -> QuotaBlendRates? {
    guard let forecast = forecast(for: agent) else { return nil }
    return quotaBlendRates(
      forecast: forecast, report: reports[agent], daily: archivedDaily(for: agent))
  }

  func forecast(for agent: String) -> Forecast? {
    if agent == "cursor" { return cursorForecast() }
    if let reading = quotaHistory.current(agent: agent, source: quotaSourceKey) {
      return Forecast(window: reading.window, observedAt: reading.date, isLive: true)
    }
    guard let window = reports[agent]?.window, window.isValid, let date = updated[agent] else {
      return nil
    }
    return Forecast(window: window, observedAt: date)
  }

  private func cursorForecast() -> Forecast? {
    cursorMeterForecast(
      account: summary?.cursorAccount, now: quotaCheckDate,
      stored: quotaHistory.current(agent: "cursor", source: quotaSourceKey).map {
        Forecast(window: $0.window, observedAt: $0.date, isLive: true)
      })
  }

  private func recordAccountQuotas(_ report: SummaryReport) async {
    let readings = [
      report.cursorAccount.flatMap { cursorQuotaReading($0) },
      report.claudeAccount.flatMap { claudeSessionReading($0) },
      report.claudeAccount.flatMap { claudeWeeklyReading($0) },
    ].compactMap { $0 }
    guard !readings.isEmpty else { return }
    do {
      let file = quotaReader.file
      let source = quotaSourceKey
      try await Task.detached(priority: .utility) {
        try file.append(readings, source: source)
      }.value
      await reloadQuotasInBackground()
    } catch {
      errors["quotaHistory"] =
        "Quota history could not be saved. Existing readings are preserved."
    }
  }

  private func rememberClaudeAccount(_ account: ClaudeAccount?) {
    guard let account,
      (account.observedAtMs ?? 0) >= (storedClaudeAccount?.observedAtMs ?? 0)
    else { return }
    storedClaudeAccount = account
    do {
      try ClaudeAccountFile(directory: cacheURL.deletingLastPathComponent()).save(account)
      errors["claudeAccount"] = nil
    } catch {
      errors["claudeAccount"] =
        "Claude account meters could not be saved. The last saved reading is preserved."
    }
  }

  private func chartSeries(for agent: String) -> QuotaHistory.ChartSeries {
    let history = quotaHistory
    let key = quotaSourceKey + "|" + agent
    if let cached = chartCache[key] { return cached }
    let result = history.chartSeries(agent: agent, source: quotaSourceKey)
    chartCache[key] = result
    return result
  }

  func archivedSamples(for agent: String) -> [QuotaSample] {
    quotaHistory.latest(agent: agent, source: quotaSourceKey) == nil
      ? history[agent] ?? [] : chartSeries(for: agent).samples
  }

  func chartRange(for agent: String) -> QuotaChartRange {
    agent == "cursor" ? cursorQuotaChartRange : quotaChartRange
  }

  func samples(for agent: String, range: QuotaChartRange = .rte, now: Date = .now) -> [QuotaSample]
  {
    guard let forecast = forecast(for: agent) else { return [] }
    let ordered = quotaHistory.latest(agent: agent, source: quotaSourceKey) != nil
    return quotaChartSamples(
      archivedSamples(for: agent), range: range, forecast: forecast, now: now, ordered: ordered)
  }

  func resets(for agent: String) -> [QuotaReset] {
    chartSeries(for: agent).resets
  }

  var resetStartDate: Date? {
    guard period == .rtd else { return nil }
    let agent = selection == "summary" ? quotaSource.rawValue : selection
    return resets(for: agent).last?.date ?? forecast(for: agent)?.start
  }

}
