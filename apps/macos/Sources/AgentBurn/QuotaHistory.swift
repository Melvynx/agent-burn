import CryptoKit
import Darwin
import Foundation
import os

struct QuotaReading: Codable, Sendable {
  let agent: String
  let observedAt: Double
  let window: QuotaWindow
  var date: Date { Date(timeIntervalSince1970: observedAt / 1000) }
  /// Start of the limit window this reading belongs to, derived from the
  /// provider-reported elapsed percent. Readings from the same cycle share
  /// the same start; a provider hiccup can briefly replay a superseded
  /// cycle (same old start, new timestamp), which must not rewind the chart.
  var windowStart: Date {
    date.addingTimeInterval(-window.elapsedPercent / 100 * max(1, window.windowMinutes * 60))
  }
}

struct QuotaReset: Equatable {
  let date: Date
  let scheduled: Bool
}

struct QuotaHistory: Codable {
  var version = 1
  var readings: [String: [String: [QuotaReading]]] = [:]
  var failures: [String: [String: String]] = [:]

  @discardableResult
  mutating func record(_ reading: QuotaReading, source: String) -> Bool {
    guard reading.observedAt.isFinite, reading.window.isValid,
      reading.observedAt > (latest(agent: reading.agent, source: source)?.observedAt ?? 0)
    else { return false }
    readings[source, default: [:]][reading.agent, default: []].append(reading)
    failures[source]?[reading.agent] = nil
    return true
  }

  mutating func fail(agent: String, source: String, message: String) {
    failures[source, default: [:]][agent] = message
  }

  mutating func apply(_ failures: [String: String?], source: String) {
    for (agent, message) in failures {
      if let message {
        fail(agent: agent, source: source, message: message)
      } else {
        self.failures[source]?[agent] = nil
      }
    }
  }

  func latest(agent: String, source: String) -> QuotaReading? {
    readings[source]?[agent]?.last
  }

  /// The newest reading safe to show as the live meter. On a weekly window a
  /// reading far above the lowest one of the last half hour is an unconfirmed
  /// provider over-count, so the latest plausible reading stands in for it.
  func current(agent: String, source: String) -> QuotaReading? {
    guard let all = readings[source]?[agent], let newest = all.last else { return nil }
    let recent = all.reversed().prefix { Self.isRecent($0, to: newest) }
    guard let floor = recent.map(\.window.usedPercent).min() else { return newest }
    return recent.first { !Self.isOverCount($0, floor: floor) } ?? newest
  }

  /// Weekly usage cannot roughly double within half an hour of one window.
  private static func isRecent(_ reading: QuotaReading, to newest: QuotaReading) -> Bool {
    newest.date.timeIntervalSince(reading.date) <= 1800
      && abs(reading.windowStart.timeIntervalSince(newest.windowStart)) <= 300
  }

  private static func isOverCount(_ reading: QuotaReading, floor: Double) -> Bool {
    reading.window.windowMinutes >= 2 * 24 * 60 && reading.window.usedPercent > floor * 1.5 + 3
  }

  /// Readings with stale replays and over-counts removed. A new window start
  /// means a genuine reset and starts a new segment, but a reading whose window
  /// start matches an older, superseded segment is a provider replay of that old
  /// cycle and is skipped so it cannot carve a dip into the chart. Usage never
  /// falls within one window, so a later, lower reading of the same segment
  /// proves the higher ones before it were provider over-counts (Codex served
  /// 99% while enforcing 49%); those are skipped too, and a trailing jump is
  /// held back the same way `current` holds it.
  func cycleConsistentReadings(agent: String, source: String) -> [QuotaReading] {
    let rows = readings[source]?[agent] ?? []
    var kept: [(index: Int, segment: Int)] = []
    kept.reserveCapacity(rows.count)
    var segmentStarts: [Date] = []
    for (index, reading) in rows.enumerated() {
      let start = reading.windowStart
      if let last = segmentStarts.last, abs(start.timeIntervalSince(last)) <= 300 {
        kept.append((index, segmentStarts.count - 1))
      } else if segmentStarts.contains(where: { abs(start.timeIntervalSince($0)) <= 300 }) {
        continue
      } else {
        segmentStarts.append(start)
        kept.append((index, segmentStarts.count - 1))
      }
    }
    var lowestLater: [Int: Double] = [:]
    var consistent: [Int] = []
    consistent.reserveCapacity(kept.count)
    for (index, segment) in kept.reversed() {
      let reading = rows[index]
      let used = reading.window.usedPercent
      if let floor = lowestLater[segment], used > floor + 1 { continue }
      lowestLater[segment] = min(used, lowestLater[segment] ?? used)
      consistent.append(index)
    }
    var chronological = consistent.reversed().map { rows[$0] }
    if let newest = chronological.last,
      let floor = chronological.reversed().prefix(while: { Self.isRecent($0, to: newest) })
        .map(\.window.usedPercent).min()
    {
      while let last = chronological.last, Self.isOverCount(last, floor: floor) {
        chronological.removeLast()
      }
    }
    return chronological
  }

  struct ChartSeries {
    let samples: [QuotaSample]
    let resets: [QuotaReset]
  }

  func samples(agent: String, source: String) -> [QuotaSample] {
    chartSeries(agent: agent, source: source).samples
  }

  func resets(agent: String, source: String) -> [QuotaReset] {
    chartSeries(agent: agent, source: source).resets
  }

  func chartSeries(agent: String, source: String) -> ChartSeries {
    let points = cycleConsistentReadings(agent: agent, source: source)
    let samples = points.map { QuotaSample(date: $0.date, remaining: 100 - $0.window.usedPercent) }
    var found: [QuotaReset] = []
    for (index, reading) in points.enumerated() {
      guard index > 0 else { continue }
      let previous = points[index - 1]
      let remaining = 100 - reading.window.usedPercent
      let previousRemaining = 100 - previous.window.usedPercent
      guard remaining > previousRemaining + 1 else { continue }
      found.append(
        QuotaReset(
          date: reading.date,
          scheduled: previous.window.elapsedPercent >= 80 && reading.window.elapsedPercent <= 20
        ))
    }
    return ChartSeries(samples: samples, resets: found)
  }
}

/// Derived, disposable copy of the JSON checkpoint. Store five doubles per
/// reading, sharing the source and agent names across each series. No Swift
/// struct layout or pointer values are serialized.
private struct PackedQuotas: Codable {
  let series: [String: [String: Data]]
  let failures: [String: [String: String]]

  init(_ history: QuotaHistory) {
    failures = history.failures
    series = history.readings.mapValues { agents in
      agents.mapValues { rows in
        var bytes = Data(capacity: rows.count * 40)
        for row in rows {
          let w = row.window
          for number in [
            row.observedAt, w.windowMinutes, w.usedPercent, w.elapsedPercent, w.apiEquivalentSpent,
          ] {
            withUnsafeBytes(of: number.bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
          }
        }
        return bytes
      }
    }
  }

  func unpack() throws -> QuotaHistory {
    var result = QuotaHistory()
    result.failures = failures
    for (source, agents) in series {
      for (agent, data) in agents {
        guard data.count.isMultiple(of: 40) else { throw CocoaError(.fileReadCorruptFile) }
        result.readings[source, default: [:]][agent] = data.withUnsafeBytes { bytes in
          func number(_ offset: Int) -> Double {
            Double(
              bitPattern: UInt64(
                littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)))
          }
          return stride(from: 0, to: bytes.count, by: 40).map { i in
            QuotaReading(
              agent: agent, observedAt: number(i),
              window: QuotaWindow(
                windowMinutes: number(i + 8), usedPercent: number(i + 16),
                elapsedPercent: number(i + 24), apiEquivalentSpent: number(i + 32)))
          }
        }
      }
    }
    return result
  }
}

struct QuotaHistoryFile {
  let directory: URL
  var url: URL { directory.appendingPathComponent("quota-archive.json") }
  private var backup: URL { url.appendingPathExtension("bak") }

  fileprivate var pending: URL { directory.appendingPathComponent("quota-pending.json") }

  struct Revision: Equatable, Sendable {
    var archive: Date?
    var pending: Date?
  }

  var revision: Revision {
    func date(_ path: URL) -> Date? {
      try? path.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
    return Revision(archive: date(url), pending: date(pending))
  }

  var checkpointCache: URL { directory.appendingPathComponent("quota-cache-v1.bin") }

  private func digest(_ json: Data, _ payload: Data) -> Data {
    var hash = SHA256()
    hash.update(data: json)
    hash.update(data: payload)
    return Data(hash.finalize())
  }

  private func cache(_ history: QuotaHistory, json: Data) throws {
    var payload = try PropertyListEncoder().encode(PackedQuotas(history))
    let checksum = digest(json, payload)
    payload.append(checksum)
    try payload.write(to: checkpointCache, options: .atomic)
  }

  private func checkpoint(_ json: Data) throws -> QuotaHistory {
    if let data = try? Data(contentsOf: checkpointCache, options: .mappedIfSafe), data.count > 32 {
      let payload = data.dropLast(32)
      if digest(json, payload) == data.suffix(32),
        let history = try? PropertyListDecoder().decode(PackedQuotas.self, from: payload).unpack()
      {
        return history
      }
    }
    // Release the decoder's large scratch buffers after a cold start.
    defer { malloc_zone_pressure_relief(nil, 0) }
    let history = try decode(json)
    try? cache(history, json: json)
    return history
  }

  private func decode(_ data: Data) throws -> QuotaHistory {
    let history = try JSONDecoder().decode(QuotaHistory.self, from: data)
    guard history.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
    return history
  }

  var journal: QuotaJournal { QuotaJournal(directory: directory) }

  /// Archive, then its backup, then a rebuild from the append-only CSV journal.
  func load() throws -> QuotaHistory? { try loadWithOrigin()?.history }

  fileprivate func merged(_ base: QuotaHistory) throws -> QuotaHistory {
    guard FileManager.default.fileExists(atPath: pending.path) else { return base }
    let delta: QuotaHistory
    do { delta = try decode(Data(contentsOf: pending)) } catch {
      guard let recovered = try journal.load() else { throw error }
      delta = recovered
    }
    var result = base
    for (source, agents) in delta.readings {
      for rows in agents.values {
        for row in rows { result.record(row, source: source) }
      }
    }
    result.failures = delta.failures
    return result
  }

  /// One small, atomically replaced batch between checkpoints. Seed each series
  /// with its latest reading so even a fresh collector can reject duplicates.
  func append(
    _ readings: [QuotaReading], source: String, failures: [String: String?] = [:]
  ) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let descriptor = open(
      directory.appendingPathComponent("quota-write.lock").path,
      O_CREAT | O_RDWR, 0o600)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }

    var batch = QuotaHistory()
    if !FileManager.default.fileExists(atPath: url.path) {
      try commit(readings, source: source, failures: failures)
      return
    }
    if FileManager.default.fileExists(atPath: pending.path) {
      guard let decoded = try? decode(Data(contentsOf: pending)) else {
        try commit(readings, source: source, failures: failures)
        return
      }
      batch = decoded
      if batch.readings.values.reduce(0, { $0 + $1.values.reduce(0) { $0 + $1.count } }) >= 2048 {
        try commit(readings, source: source, failures: failures)
        return
      }
    } else if let base = try load() {
      try journal.seedIfMissing(from: base)
      batch.failures = base.failures
      batch.readings = base.readings.mapValues { $0.mapValues { Array($0.suffix(1)) } }
    }
    let accepted = readings.filter { batch.record($0, source: source) }
    let previous = batch.failures
    batch.apply(failures, source: source)
    guard !accepted.isEmpty || previous != batch.failures else { return }
    try journal.append(accepted.map { (source, $0) })
    try JSONEncoder().encode(batch).write(to: pending, options: .atomic)
  }

  /// `fromArchive` tells whether the primary archive itself decoded, so a save
  /// can back it up without reading and decoding it a second time.
  private func loadWithOrigin() throws -> (history: QuotaHistory, fromArchive: Bool)? {
    var failure: Error?
    for candidate in [url, backup] where FileManager.default.fileExists(atPath: candidate.path) {
      do {
        let json = try Data(contentsOf: candidate, options: .mappedIfSafe)
        let base = try candidate == url ? checkpoint(json) : decode(json)
        return (try merged(base), candidate == url)
      } catch {
        failure = failure ?? error
      }
    }
    if let rebuilt = try? journal.load() { return (rebuilt, false) }
    if let failure { throw failure }
    return nil
  }

  /// Merges readings into the latest archive on disk so concurrent writers
  /// (the app and the background collector) never drop each other's rows.
  @discardableResult
  func commit(
    _ readings: [QuotaReading], source: String,
    failures: [String: String?] = [:]
  ) throws -> QuotaHistory {
    let loaded = try loadWithOrigin()
    var history = loaded?.history ?? QuotaHistory()
    try journal.seedIfMissing(from: history)
    let accepted = readings.filter { history.record($0, source: source) }
    history.apply(failures, source: source)
    try journal.append(accepted.map { (source, $0) })
    try save(history, archiveIsValid: loaded?.fromArchive ?? false)
    return history
  }

  func save(_ history: QuotaHistory) throws { try save(history, archiveIsValid: nil) }

  private func save(_ history: QuotaHistory, archiveIsValid: Bool?) throws {
    let manager = FileManager.default
    try manager.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let valid =
      archiveIsValid ?? ((try? Data(contentsOf: url)).flatMap { try? decode($0) } != nil)
    if valid, manager.fileExists(atPath: url.path) {
      // copyItem clones on APFS: the backup shares blocks instead of rewriting the archive.
      let staged = backup.appendingPathExtension("tmp")
      try? manager.removeItem(at: staged)
      try manager.copyItem(at: url, to: staged)
      guard rename(staged.path, backup.path) == 0 else {
        try? manager.removeItem(at: staged)
        throw CocoaError(.fileWriteUnknown)
      }
    }
    let json = try JSONEncoder().encode(history)
    try json.write(to: url, options: .atomic)
    try? cache(history, json: json)
    if manager.fileExists(atPath: pending.path) { try manager.removeItem(at: pending) }
  }
}

/// Keep the decoded checkpoint across ticks. A new checkpoint invalidates
/// the cache, while a new batch only requires decoding recent readings.
final class QuotaArchiveReader: Sendable {
  let file: QuotaHistoryFile
  private let checkpoint = OSAllocatedUnfairLock(initialState: (Date?.none, QuotaHistory?.none))

  init(file: QuotaHistoryFile) { self.file = file }

  func load() throws -> QuotaHistory? {
    try checkpoint.withLock { saved in
      let date = file.revision.archive
      if let date, date == saved.0, let base = saved.1 {
        return try file.merged(base)
      }
      let history = try file.load()
      saved = (date, history)
      return history
    }
  }
}
