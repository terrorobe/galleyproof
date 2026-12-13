import Foundation

@MainActor
final class PostingMonitor {
  static let hotDuration: TimeInterval = 10 * 60
  static let hotPollInterval: TimeInterval = 60
  static let slowPollInterval: TimeInterval = 15 * 60
  static let autoCloseAge: TimeInterval = 60 * 60
  static let unpostedAutoCloseAge: TimeInterval = 48 * 60 * 60
  static let autoCloseFocusGrace: TimeInterval = 5

  var canAutoClose: ((UUID) -> Bool)?
  var onAutoClose: ((UUID) -> Void)?

  private final class WeakTab {
    weak var value: DocumentTab?

    init(_ value: DocumentTab) {
      self.value = value
    }
  }

  private let api: any GitHubPostingAPIProtocol
  private let stateStore: PostingStateStore
  private let now: () -> Date
  private let calendar: Calendar
  nonisolated(unsafe) private var timer: Timer?
  private var tabs: [UUID: WeakTab] = [:]
  private var pathsByTabID: [UUID: String] = [:]
  private var generationsByTabID: [UUID: Int] = [:]
  private var documents: [String: PersistedDocumentPostingState]
  private var hosts: [String: PersistedHostPostingState]
  private var activeHostTasks = Set<String>()
  private var activeNumberedRenameTasks = Set<UUID>()
  private var verifiedLoginHosts = Set<String>()
  private var activeAutoCloseTasks = Set<UUID>()

  init(
    api: any GitHubPostingAPIProtocol = GitHubPostingAPI(),
    stateStore: PostingStateStore = PostingStateStore(),
    now: @escaping () -> Date = Date.init,
    calendar: Calendar = .autoupdatingCurrent,
    startTimer: Bool = true
  ) {
    self.api = api
    self.stateStore = stateStore
    self.now = now
    self.calendar = calendar
    let restored = stateStore.load()
    documents = restored.documents
    hosts = restored.hosts

    if startTimer {
      let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
        Task { @MainActor in self?.tick() }
      }
      self.timer = timer
      RunLoop.main.add(timer, forMode: .common)
    }
  }

  deinit {
    timer?.invalidate()
  }

  func register(_ tab: DocumentTab) {
    guard let descriptor = DraftPostingDescriptor.parse(tab.fileURL) else {
      tab.setPostingStatus(nil)
      return
    }
    tabs[tab.id] = WeakTab(tab)
    pathsByTabID[tab.id] = tab.fileURL.path
    generationsByTabID[tab.id, default: 0] += 1
    let currentDate = now()
    let isNewRecord = documents[tab.fileURL.path] == nil
    var record =
      documents[tab.fileURL.path]
      ?? PersistedDocumentPostingState(
        binding: nil,
        matchedFingerprint: nil,
        state: .checking,
        firstObservedAt: min(
          tab.versions.first?.capturedAt ?? currentDate,
          min(tab.fileModificationDate ?? currentDate, currentDate)
        ),
        hotUntil: currentDate.addingTimeInterval(Self.hotDuration),
        nextFallbackAt: descriptor.artifactNumber == nil
          ? currentDate.addingTimeInterval(Self.slowPollInterval)
          : currentDate,
        upToDateSince: nil,
        staleSince: nil,
        lastCheckedAt: nil,
        lastFocusedAt: currentDate,
        deselectedAt: currentDate,
        detail: nil
      )

    if !isNewRecord {
      switch record.state {
      case .upToDate:
        record.upToDateSince = currentDate
      case .stale:
        record.staleSince = currentDate
      case .unposted:
        record.firstObservedAt = currentDate
      case .checking, .unableToVerify:
        break
      }
    }

    if let binding = record.binding, !bindingMatchesDescriptor(binding, descriptor: descriptor) {
      transition(&record, to: .unableToVerify, at: currentDate)
      record.detail = "The renamed file and matched GitHub target disagree."
      record.hotUntil = nil
      record.nextFallbackAt = nil
    } else if let currentFingerprint = tab.currentPostingSnapshot?.fingerprint,
      let matchedFingerprint = record.matchedFingerprint
    {
      // A stored mismatch described the previous local snapshot, not necessarily this one.
      record.detail = nil
      if currentFingerprint == matchedFingerprint, record.binding != nil {
        transition(&record, to: .upToDate, at: currentDate)
      } else if record.binding != nil {
        transition(&record, to: .stale, at: currentDate)
        record.hotUntil = currentDate.addingTimeInterval(Self.hotDuration)
        record.nextFallbackAt = currentDate
      }
    }
    documents[tab.fileURL.path] = record
    ensureHost(descriptor.repository.host, checkImmediately: isNewRecord)
    publish(path: tab.fileURL.path, tab: tab)
    persist()
  }

  func unregister(_ tab: DocumentTab) {
    tabs.removeValue(forKey: tab.id)
    pathsByTabID.removeValue(forKey: tab.id)
    generationsByTabID.removeValue(forKey: tab.id)
  }

  func documentDidChange(_ tab: DocumentTab, stable: Bool) {
    bumpGeneration(for: tab.id)
    guard
      let path = pathsByTabID[tab.id],
      var record = documents[path],
      let descriptor = DraftPostingDescriptor.parse(tab.fileURL)
    else { return }
    let currentDate = now()
    if let binding = record.binding, !bindingMatchesDescriptor(binding, descriptor: descriptor) {
      transition(&record, to: .unableToVerify, at: currentDate)
      record.detail = "The renamed file and matched GitHub target disagree."
      record.hotUntil = nil
      record.nextFallbackAt = nil
    } else if record.binding != nil,
      tab.currentPostingSnapshot?.fingerprint == record.matchedFingerprint
    {
      transition(&record, to: .upToDate, at: currentDate)
      record.detail = nil
    } else {
      let nextState: DraftPostingState = record.binding == nil ? .unposted : .stale
      transition(&record, to: nextState, at: currentDate)
      if stable, nextState == .stale {
        record.staleSince = currentDate
      }
      record.detail = nil
      if stable {
        record.hotUntil = currentDate.addingTimeInterval(Self.hotDuration)
        record.nextFallbackAt =
          record.binding == nil
          ? currentDate.addingTimeInterval(Self.slowPollInterval)
          : currentDate
        wakeHost(descriptor.repository.host)
      }
    }
    documents[path] = record
    publish(path: path, tab: tab)
    persist()
  }

  func documentActivityDidBegin(_ tab: DocumentTab) {
    bumpGeneration(for: tab.id)
  }

  func documentDidSettle(_ tab: DocumentTab) {
    documentDidChange(tab, stable: true)
  }

  func documentDidFocus(_ tab: DocumentTab) {
    bumpGeneration(for: tab.id)
    guard
      let path = pathsByTabID[tab.id],
      var record = documents[path],
      let descriptor = DraftPostingDescriptor.parse(tab.fileURL)
    else { return }
    let currentDate = now()
    record.lastFocusedAt = currentDate
    record.deselectedAt = nil
    documents[path] = record
    if record.state != .upToDate {
      wakeHost(descriptor.repository.host)
    }
    persist()
  }

  func documentDidSelect(_ tab: DocumentTab) {
    bumpGeneration(for: tab.id)
    guard let path = pathsByTabID[tab.id], var record = documents[path] else { return }
    record.deselectedAt = nil
    documents[path] = record
    persist()
  }

  func documentDidDeselect(_ tab: DocumentTab) {
    bumpGeneration(for: tab.id)
    guard let path = pathsByTabID[tab.id], var record = documents[path] else { return }
    record.deselectedAt = now()
    documents[path] = record
    persist()
  }

  func documentDidLoseFocus(_ tab: DocumentTab) {
    documentDidDeselect(tab)
  }

  func documentDidMove(_ tab: DocumentTab, from oldURL: URL, to newURL: URL) {
    let oldPath = oldURL.path
    let newPath = newURL.path
    var shouldVerifyNumberedTarget = false
    if var record = documents.removeValue(forKey: oldPath) {
      let previousDescriptor = DraftPostingDescriptor.parse(oldURL)
      let descriptor = DraftPostingDescriptor.parse(newURL)
      if let previousDescriptor, let descriptor,
        !descriptor.isCompatibleRenameContinuation(of: previousDescriptor)
      {
        record.binding = nil
        record.matchedFingerprint = nil
        transition(&record, to: .unableToVerify, at: now())
        record.detail = "The renamed file identifies a different GitHub target."
        record.hotUntil = now().addingTimeInterval(Self.hotDuration)
        record.nextFallbackAt =
          descriptor.artifactNumber == nil
          ? now().addingTimeInterval(Self.slowPollInterval)
          : now()
        wakeHost(descriptor.repository.host)
      } else if let previousDescriptor, let descriptor,
        previousDescriptor.artifactNumber == nil,
        descriptor.artifactNumber != nil,
        descriptor.contentKind == .body,
        record.binding == nil
      {
        record.nextFallbackAt = now()
        record.hotUntil = now().addingTimeInterval(Self.hotDuration)
        shouldVerifyNumberedTarget = true
        wakeHost(descriptor.repository.host)
      }
      documents[newPath] = record
    }
    pathsByTabID[tab.id] = newPath
    bumpGeneration(for: tab.id)
    register(tab)
    persist()
    if shouldVerifyNumberedTarget {
      verifyNumberedRename(tab)
    }
  }

  private func verifyNumberedRename(_ tab: DocumentTab) {
    guard
      !activeNumberedRenameTasks.contains(tab.id),
      let path = pathsByTabID[tab.id],
      let generation = generationsByTabID[tab.id],
      let descriptor = DraftPostingDescriptor.parse(tab.fileURL),
      descriptor.artifactNumber != nil,
      descriptor.contentKind == .body,
      var record = documents[path],
      record.binding == nil,
      hosts[descriptor.repository.host]?.retryNotBefore.map({ $0 <= now() }) ?? true
    else { return }

    transition(&record, to: .checking, at: now())
    record.detail = "Confirming the current GitHub content."
    documents[path] = record
    publish(path: path, tab: tab)
    persist()

    activeNumberedRenameTasks.insert(tab.id)
    Task { [weak self, weak tab] in
      guard let self, let tab else { return }
      defer { activeNumberedRenameTasks.remove(tab.id) }
      let result: Result<RemotePostingCandidate?, Error>
      do {
        result = .success(try await api.fetchNumbered(descriptor))
      } catch {
        result = .failure(error)
      }
      let checkedAt = now()
      guard
        pathsByTabID[tab.id] == path,
        generationsByTabID[tab.id] == generation,
        DraftPostingDescriptor.parse(tab.fileURL) == descriptor,
        var currentRecord = documents[path],
        currentRecord.binding == nil
      else { return }

      switch result {
      case .success(let candidate):
        if let candidate,
          candidateStructurallyMatches(candidate, descriptor: descriptor)
        {
          apply(candidate, to: &currentRecord, tab: tab, checkedAt: checkedAt)
        } else {
          transition(&currentRecord, to: .unposted, at: checkedAt)
          currentRecord.detail = nil
          currentRecord.lastCheckedAt = checkedAt
        }
      case .failure(let error):
        recordServerCooldown(host: descriptor.repository.host, from: error, at: checkedAt)
        transition(&currentRecord, to: .unableToVerify, at: checkedAt)
        currentRecord.detail = "GitHub could not be queried: \(error.localizedDescription)"
        currentRecord.lastCheckedAt = checkedAt
      }

      if currentRecord.state != .upToDate {
        currentRecord.nextFallbackAt = checkedAt.addingTimeInterval(Self.slowPollInterval)
      }
      documents[path] = currentRecord
      publish(path: path, tab: tab)
      persist()
    }
  }

  func tick() {
    tabs = tabs.filter { $0.value.value != nil }
    let currentDate = now()
    let activeHosts = Set(
      tabs.values.compactMap { tab in
        tab.value.flatMap { DraftPostingDescriptor.parse($0.fileURL)?.repository.host }
      })
    for host in activeHosts where hostIsDue(host, at: currentDate) {
      checkHost(host)
    }
    checkAutoCloseCandidates(at: currentDate)
  }

  private func checkHost(_ host: String) {
    guard activeHostTasks.insert(host).inserted else { return }
    Task { [weak self] in
      guard let self else { return }
      defer { activeHostTasks.remove(host) }
      let currentDate = now()
      var hostState = hosts[host] ?? Self.newHostState()
      let login: String
      do {
        if verifiedLoginHosts.contains(host), let existingLogin = hostState.login {
          login = existingLogin
        } else {
          login = try await api.authenticatedLogin(host: host)
          if let previousLogin = hostState.login,
            previousLogin.caseInsensitiveCompare(login) != .orderedSame
          {
            hostState.etag = nil
          }
          hostState.login = login
          verifiedLoginHosts.insert(host)
        }
      } catch {
        hostState.lastFeedCheckAt = currentDate
        hostState.consecutiveFailures = (hostState.consecutiveFailures ?? 0) + 1
        applyServerCooldown(from: error, to: &hostState, at: currentDate)
        hosts[host] = hostState
        markHostUnable(host, error: error, checkedAt: currentDate)
        hostState.nextFeedCheckAt = failureDeadline(
          host: host,
          state: hostState,
          error: error,
          after: currentDate
        )
        hosts[host] = hostState
        publishHost(host)
        persist()
        return
      }

      var feedError: Error?
      do {
        let feed = try await api.activityFeed(host: host, login: login, etag: hostState.etag)
        hostState.etag = feed.etag
        hostState.minimumPollInterval = max(
          Self.hotPollInterval, feed.minimumPollInterval)
        hostState.consecutiveFailures = 0
        hostState.retryNotBefore = nil
        apply(feed.candidates, host: host, login: login, checkedAt: currentDate)
      } catch {
        feedError = error
        if let requestError = error as? GitHubPostingAPIRequestError,
          let minimum = requestError.minimumPollInterval
        {
          hostState.minimumPollInterval = max(Self.hotPollInterval, minimum)
        }
        hostState.consecutiveFailures = (hostState.consecutiveFailures ?? 0) + 1
        applyServerCooldown(from: error, to: &hostState, at: currentDate)
        markHostUnable(host, error: error, checkedAt: currentDate)
      }

      hostState.lastFeedCheckAt = currentDate
      hosts[host] = hostState
      if hostState.retryNotBefore.map({ $0 <= currentDate }) ?? true {
        await runFallbackChecks(host: host, login: login, checkedAt: currentDate)
      }
      hostState = hosts[host] ?? hostState
      if let feedError {
        hostState.nextFeedCheckAt = failureDeadline(
          host: host,
          state: hostState,
          error: feedError,
          after: currentDate
        )
      } else {
        hostState.nextFeedCheckAt = nextFeedDate(host: host, after: currentDate)
      }
      hosts[host] = hostState
      publishHost(host)
      persist()
    }
  }

  private func applyServerCooldown(
    from error: Error,
    to state: inout PersistedHostPostingState,
    at date: Date
  ) {
    guard let delay = (error as? GitHubPostingAPIRequestError)?.retryAfter else { return }
    let deadline = date.addingTimeInterval(delay)
    state.retryNotBefore = state.retryNotBefore.map { max($0, deadline) } ?? deadline
  }

  private func recordServerCooldown(host: String, from error: Error, at date: Date) {
    var state = hosts[host] ?? Self.newHostState()
    applyServerCooldown(from: error, to: &state, at: date)
    hosts[host] = state
  }

  private func failureDeadline(
    host: String,
    state: PersistedHostPostingState,
    error: Error,
    after date: Date
  ) -> Date? {
    guard hostHasUnresolvedDocuments(host) else { return nil }
    let cadenceDeadline =
      nextFeedDate(host: host, after: date)
      ?? date.addingTimeInterval(Self.slowPollInterval)
    let failureCount = min(state.consecutiveFailures ?? 1, 5)
    let exponentialDelay = min(
      Self.slowPollInterval,
      Self.hotPollInterval * pow(2, Double(max(0, failureCount - 1)))
    )
    let requestDelay = max(
      (error as? GitHubPostingAPIRequestError)?.retryAfter ?? 0,
      state.retryNotBefore.map { max(0, $0.timeIntervalSince(date)) } ?? 0
    )
    let requiredDelay = max(
      state.minimumPollInterval,
      max(exponentialDelay, requestDelay)
    )
    return max(cadenceDeadline, date.addingTimeInterval(requiredDelay))
  }

  private func apply(
    _ candidates: [RemotePostingCandidate],
    host: String,
    login: String,
    checkedAt: Date
  ) {
    for (id, weakTab) in tabs {
      guard
        let tab = weakTab.value,
        DraftPostingDescriptor.parse(tab.fileURL)?.repository.host == host,
        let path = pathsByTabID[id],
        var record = documents[path],
        record.state != .upToDate,
        !tab.isSessionActivityActive,
        let descriptor = DraftPostingDescriptor.parse(tab.fileURL)
      else { continue }

      if let binding = record.binding,
        candidates.contains(where: {
          $0.htmlURL == binding.htmlURL
            && candidateStructurallyMatches($0, descriptor: descriptor)
        })
      {
        record.nextFallbackAt = checkedAt
        documents[path] = record
        continue
      }
      guard record.binding == nil else { continue }

      let matches = Dictionary(
        grouping: candidates.filter {
          candidateMatchesDescriptor($0, descriptor: descriptor, login: login)
            && candidateMatchesAnchor($0, descriptor: descriptor)
            && tab.postingSnapshots.contains($0.snapshot())
        },
        by: \RemotePostingCandidate.htmlURL
      ).values.compactMap(\.first)

      if !matches.isEmpty {
        transition(&record, to: .checking, at: checkedAt)
        record.detail = "Confirming the current GitHub content."
        record.nextFallbackAt = checkedAt
      } else if record.state == .checking {
        transition(&record, to: .unposted, at: checkedAt)
        record.lastCheckedAt = checkedAt
      }
      documents[path] = record
    }
  }

  private func runFallbackChecks(host: String, login: String, checkedAt: Date) async {
    let dueRequests = tabs.compactMap { id, weakTab -> FallbackRequest? in
      guard
        !activeNumberedRenameTasks.contains(id),
        let tab = weakTab.value,
        let path = pathsByTabID[id],
        let generation = generationsByTabID[id],
        let record = documents[path],
        record.state != .upToDate,
        record.nextFallbackAt.map({ $0 <= checkedAt }) ?? false,
        let descriptor = DraftPostingDescriptor.parse(tab.fileURL),
        descriptor.repository.host == host,
        !tab.isSessionActivityActive
      else { return nil }
      return FallbackRequest(
        tabID: id,
        path: path,
        generation: generation,
        descriptor: descriptor,
        record: record
      )
    }

    for request in dueRequests {
      let result: Result<[RemotePostingCandidate], Error>
      do {
        let candidates: [RemotePostingCandidate]
        if let binding = request.record.binding {
          candidates =
            try await api.fetch(binding: binding, descriptor: request.descriptor).map { [$0] }
            ?? []
        } else if request.descriptor.artifactNumber != nil,
          request.descriptor.contentKind == .body
        {
          candidates = try await api.fetchNumbered(request.descriptor).map { [$0] } ?? []
        } else {
          candidates = try await api.discover(
            request.descriptor,
            login: login,
            since: checkedAt.addingTimeInterval(
              -DocumentHistoryStore.defaultRetentionInterval)
          )
        }
        result = .success(candidates)
      } catch {
        result = .failure(error)
      }

      guard
        pathsByTabID[request.tabID] == request.path,
        generationsByTabID[request.tabID] == request.generation,
        let tab = tabs[request.tabID]?.value,
        !tab.isSessionActivityActive,
        DraftPostingDescriptor.parse(tab.fileURL) == request.descriptor,
        var record = documents[request.path],
        record.state != .upToDate,
        record.binding == request.record.binding
      else { continue }

      var shouldStopForServerCooldown = false
      switch result {
      case .success(let candidates):
        let matches = Dictionary(
          grouping: candidates.filter {
            candidateMatchesDescriptor($0, descriptor: request.descriptor, login: login)
              && candidateMatchesAnchor($0, descriptor: request.descriptor)
              && tab.postingSnapshots.contains($0.snapshot())
          },
          by: \RemotePostingCandidate.htmlURL
        ).values.compactMap(\.first)

        if record.binding != nil {
          if let candidate = candidates.first(where: {
            $0.htmlURL == record.binding?.htmlURL
              && candidateStructurallyMatches($0, descriptor: request.descriptor)
              && candidateMatchesAnchor($0, descriptor: request.descriptor)
          }) {
            apply(candidate, to: &record, tab: tab, checkedAt: checkedAt)
          } else {
            transition(&record, to: .unableToVerify, at: checkedAt)
            record.detail = "The previously matched GitHub post could not be found."
            record.lastCheckedAt = checkedAt
          }
        } else if request.descriptor.artifactNumber != nil,
          request.descriptor.contentKind == .body,
          let candidate = candidates.first,
          candidateStructurallyMatches(candidate, descriptor: request.descriptor)
        {
          apply(candidate, to: &record, tab: tab, checkedAt: checkedAt)
        } else if matches.count == 1, let candidate = matches.first {
          apply(candidate, to: &record, tab: tab, checkedAt: checkedAt)
        } else if matches.count > 1 {
          transition(&record, to: .unableToVerify, at: checkedAt)
          record.detail = "Multiple matching GitHub posts were found."
          record.lastCheckedAt = checkedAt
        } else {
          transition(&record, to: .unposted, at: checkedAt)
          record.detail = nil
          record.lastCheckedAt = checkedAt
        }
      case .failure(let error):
        recordServerCooldown(host: host, from: error, at: checkedAt)
        shouldStopForServerCooldown =
          (error as? GitHubPostingAPIRequestError)?.retryAfter != nil
        transition(&record, to: .unableToVerify, at: checkedAt)
        record.detail = "GitHub could not be queried: \(error.localizedDescription)"
        record.lastCheckedAt = checkedAt
      }

      if record.state != .upToDate {
        record.nextFallbackAt = checkedAt.addingTimeInterval(
          Self.slowPollInterval + fallbackSkew(path: request.path))
      }
      documents[request.path] = record
      if shouldStopForServerCooldown { break }
    }
  }

  private struct FallbackRequest {
    let tabID: UUID
    let path: String
    let generation: Int
    let descriptor: DraftPostingDescriptor
    let record: PersistedDocumentPostingState
  }

  private func apply(
    _ candidate: RemotePostingCandidate,
    to record: inout PersistedDocumentPostingState,
    tab: DocumentTab,
    checkedAt: Date
  ) {
    let local = tab.currentPostingSnapshot
    let remote = candidate.snapshot()
    record.binding = candidate.binding
    record.matchedFingerprint = remote.fingerprint
    record.lastCheckedAt = checkedAt
    record.detail = nil
    if local?.fingerprint == remote.fingerprint {
      transition(&record, to: .upToDate, at: checkedAt)
      record.hotUntil = nil
      record.nextFallbackAt = nil
    } else {
      transition(&record, to: .stale, at: checkedAt)
      if candidate.contentKind == .body, let local {
        let titleMatches = (local.title ?? "").utf8.elementsEqual((remote.title ?? "").utf8)
        let bodyMatches = local.body.utf8.elementsEqual(remote.body.utf8)
        record.detail =
          titleMatches ? "Body differs" : (bodyMatches ? "Title differs" : "Title and body differ")
      }
      record.hotUntil = record.hotUntil ?? checkedAt.addingTimeInterval(Self.hotDuration)
      let slowFallback = checkedAt.addingTimeInterval(Self.slowPollInterval)
      record.nextFallbackAt = record.nextFallbackAt.map { min($0, slowFallback) } ?? slowFallback
    }
  }

  private func checkAutoCloseCandidates(at currentDate: Date) {
    for (id, weakTab) in tabs {
      guard
        !activeAutoCloseTasks.contains(id),
        let tab = weakTab.value,
        let path = pathsByTabID[id],
        let record = documents[path],
        isAutoCloseEligible(record, at: currentDate),
        !tab.isSessionActivityActive,
        let deselectedAt = record.deselectedAt,
        currentDate.timeIntervalSince(deselectedAt) >= Self.autoCloseFocusGrace,
        canAutoClose?(id) == true,
        record.state == .unposted || record.binding != nil,
        let descriptor = DraftPostingDescriptor.parse(tab.fileURL),
        record.state == .unposted
          || (hosts[descriptor.repository.host]?.retryNotBefore.map({ $0 <= currentDate }) ?? true),
        let eligibilityGeneration = generationsByTabID[id]
      else { continue }

      let eligibleState = record.state
      let binding = record.binding
      activeAutoCloseTasks.insert(id)
      Task { [weak self, weak tab] in
        guard let self, let tab else { return }
        defer { activeAutoCloseTasks.remove(id) }
        do {
          var candidate: RemotePostingCandidate?
          if let binding {
            guard let fetched = try await api.fetch(binding: binding, descriptor: descriptor) else {
              throw AutoCloseError.remoteMissing
            }
            guard candidateStructurallyMatches(fetched, descriptor: descriptor),
              candidateMatchesAnchor(fetched, descriptor: descriptor),
              fetched.htmlURL == binding.htmlURL
            else { throw AutoCloseError.identityMismatch }
            candidate = fetched
          } else if eligibleState != .unposted {
            return
          }

          let recheckedAt = now()
          guard
            generationsByTabID[id] == eligibilityGeneration,
            pathsByTabID[id] == path,
            let currentTab = tabs[id]?.value,
            currentTab === tab,
            !tab.isSessionActivityActive,
            DraftPostingDescriptor.parse(tab.fileURL) == descriptor,
            let currentRecord = documents[path],
            currentRecord.state == eligibleState,
            currentRecord.binding == binding,
            isAutoCloseEligible(currentRecord, at: recheckedAt),
            let currentDeselectedAt = currentRecord.deselectedAt,
            recheckedAt.timeIntervalSince(currentDeselectedAt) >= Self.autoCloseFocusGrace,
            canAutoClose?(id) == true
          else { return }

          guard let freshData = try? Data(contentsOf: tab.fileURL) else {
            guard var changedRecord = documents[path] else { return }
            transition(&changedRecord, to: .unableToVerify, at: recheckedAt)
            changedRecord.detail = "The file could not be reread before closing."
            changedRecord.lastCheckedAt = recheckedAt
            changedRecord.nextFallbackAt = recheckedAt.addingTimeInterval(Self.slowPollInterval)
            documents[path] = changedRecord
            publish(path: path, tab: tab)
            persist()
            return
          }
          let freshSnapshot = DraftPostingSnapshot(data: freshData, descriptor: descriptor)
          guard freshSnapshot == tab.currentPostingSnapshot else {
            tab.forceRefresh()
            return
          }

          if let candidate {
            let remoteMatches = candidate.snapshot().fingerprint == freshSnapshot.fingerprint
            let postingStateChanged =
              (eligibleState == .upToDate && !remoteMatches)
              || (eligibleState == .stale && remoteMatches)
            if postingStateChanged {
              guard var changedRecord = documents[path] else { return }
              apply(candidate, to: &changedRecord, tab: tab, checkedAt: recheckedAt)
              documents[path] = changedRecord
              publish(path: path, tab: tab)
              persist()
              return
            }
          }
          onAutoClose?(id)
        } catch {
          recordServerCooldown(host: descriptor.repository.host, from: error, at: now())
          guard
            generationsByTabID[id] == eligibilityGeneration,
            pathsByTabID[id] == path,
            tabs[id]?.value === tab,
            var changedRecord = documents[path]
          else { return }
          let failedAt = now()
          transition(&changedRecord, to: .unableToVerify, at: failedAt)
          changedRecord.detail = "GitHub could not be rechecked before closing."
          changedRecord.lastCheckedAt = failedAt
          changedRecord.nextFallbackAt = failedAt.addingTimeInterval(Self.slowPollInterval)
          documents[path] = changedRecord
          publish(path: path, tab: tab)
          persist()
        }
      }
    }
  }

  private func isAutoCloseEligible(
    _ record: PersistedDocumentPostingState,
    at date: Date
  ) -> Bool {
    switch record.state {
    case .upToDate:
      return record.upToDateSince.map { date.timeIntervalSince($0) >= Self.autoCloseAge } ?? false
    case .stale:
      return record.staleSince.map { date.timeIntervalSince($0) >= Self.autoCloseAge } ?? false
    case .unposted:
      return weekdayElapsedTime(from: record.firstObservedAt, to: date)
        >= Self.unpostedAutoCloseAge
    case .checking, .unableToVerify:
      return false
    }
  }

  private func weekdayElapsedTime(from start: Date, to end: Date) -> TimeInterval {
    guard start < end else { return 0 }
    var elapsed: TimeInterval = 0
    var cursor = start
    while cursor < end {
      let dayStart = calendar.startOfDay(for: cursor)
      guard let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart),
        nextDay > cursor
      else { break }
      let segmentEnd = min(end, nextDay)
      let weekday = calendar.component(.weekday, from: cursor)
      if weekday != 1, weekday != 7 {
        elapsed += segmentEnd.timeIntervalSince(cursor)
      }
      cursor = segmentEnd
    }
    return elapsed
  }

  private func transition(
    _ record: inout PersistedDocumentPostingState,
    to state: DraftPostingState,
    at date: Date
  ) {
    let previousState = record.state
    record.state = state
    switch state {
    case .upToDate:
      if previousState != .upToDate || record.upToDateSince == nil {
        record.upToDateSince = date
      }
      record.staleSince = nil
    case .stale:
      if previousState != .stale || record.staleSince == nil {
        record.staleSince = date
      }
      record.upToDateSince = nil
    case .checking, .unposted, .unableToVerify:
      record.upToDateSince = nil
      record.staleSince = nil
    }
  }

  private enum AutoCloseError: Error {
    case remoteMissing
    case identityMismatch
  }

  private func ensureHost(_ host: String, checkImmediately: Bool) {
    var state = hosts[host] ?? Self.newHostState()
    let currentDate = now()
    if state.nextFeedCheckAt == nil {
      state.nextFeedCheckAt =
        checkImmediately
        ? currentDate
        : currentDate.addingTimeInterval(restartSkew(host: host))
    } else if state.nextFeedCheckAt! <= currentDate, !checkImmediately {
      state.nextFeedCheckAt = currentDate.addingTimeInterval(restartSkew(host: host))
    } else if checkImmediately {
      state.nextFeedCheckAt = earliestAllowedFeedDate(state, requested: currentDate)
    }
    if let retryNotBefore = state.retryNotBefore,
      state.nextFeedCheckAt.map({ $0 < retryNotBefore }) ?? true
    {
      state.nextFeedCheckAt = retryNotBefore
    }
    hosts[host] = state
  }

  private func wakeHost(_ host: String) {
    var state = hosts[host] ?? Self.newHostState()
    state.nextFeedCheckAt = earliestAllowedFeedDate(state, requested: now())
    hosts[host] = state
  }

  private func earliestAllowedFeedDate(
    _ state: PersistedHostPostingState,
    requested: Date
  ) -> Date {
    let pollDeadline =
      state.lastFeedCheckAt.map {
        $0.addingTimeInterval(max(Self.hotPollInterval, state.minimumPollInterval))
      } ?? requested
    return max(requested, max(pollDeadline, state.retryNotBefore ?? requested))
  }

  private func hostIsDue(_ host: String, at date: Date) -> Bool {
    guard !activeHostTasks.contains(host), hostHasUnresolvedDocuments(host) else { return false }
    let state = hosts[host] ?? Self.newHostState()
    guard state.retryNotBefore.map({ $0 <= date }) ?? true else { return false }
    return state.nextFeedCheckAt.map { $0 <= date } ?? true
  }

  private func hostHasUnresolvedDocuments(_ host: String) -> Bool {
    tabs.contains { id, weakTab in
      guard
        let tab = weakTab.value,
        DraftPostingDescriptor.parse(tab.fileURL)?.repository.host == host,
        let path = pathsByTabID[id],
        let record = documents[path]
      else { return false }
      return record.state != .upToDate && !tab.isSessionActivityActive
    }
  }

  private func nextFeedDate(host: String, after date: Date) -> Date? {
    let records = tabs.compactMap { id, weakTab -> PersistedDocumentPostingState? in
      guard
        let tab = weakTab.value,
        DraftPostingDescriptor.parse(tab.fileURL)?.repository.host == host,
        let path = pathsByTabID[id],
        let record = documents[path],
        record.state != .upToDate,
        !tab.isSessionActivityActive
      else { return nil }
      return record
    }
    guard !records.isEmpty else { return nil }
    let isHot = records.contains { $0.hotUntil.map { $0 > date } ?? false }
    let state = hosts[host] ?? Self.newHostState()
    let configuredInterval = isHot ? Self.hotPollInterval : Self.slowPollInterval
    let interval = max(configuredInterval, state.minimumPollInterval)
    return max(
      date.addingTimeInterval(interval),
      state.retryNotBefore ?? date
    )
  }

  private func markHostUnable(_ host: String, error: Error, checkedAt: Date) {
    for (id, weakTab) in tabs {
      guard
        let tab = weakTab.value,
        DraftPostingDescriptor.parse(tab.fileURL)?.repository.host == host,
        let path = pathsByTabID[id],
        var record = documents[path],
        record.state != .upToDate
      else { continue }
      transition(&record, to: .unableToVerify, at: checkedAt)
      record.detail = "GitHub could not be queried: \(error.localizedDescription)"
      record.lastCheckedAt = checkedAt
      documents[path] = record
    }
  }

  private func bindingMatchesDescriptor(
    _ binding: RemotePostingBinding,
    descriptor: DraftPostingDescriptor
  ) -> Bool {
    guard binding.kind == descriptor.contentKind,
      let url = URL(string: binding.htmlURL),
      url.host?.caseInsensitiveCompare(descriptor.repository.host) == .orderedSame
    else { return false }
    guard let expectedNumber = descriptor.artifactNumber else { return true }
    let components = url.pathComponents.filter { $0 != "/" }
    guard components.count >= 4,
      components[0].caseInsensitiveCompare(descriptor.repository.owner) == .orderedSame,
      components[1].caseInsensitiveCompare(descriptor.repository.repository) == .orderedSame,
      let actualNumber = Int(components[3])
    else { return false }
    let expectedTargetComponent = descriptor.artifactKind == .issue ? "issues" : "pull"
    return components[2] == expectedTargetComponent && actualNumber == expectedNumber
  }

  private func candidateMatchesAnchor(
    _ candidate: RemotePostingCandidate,
    descriptor: DraftPostingDescriptor
  ) -> Bool {
    guard let anchorCommentID = descriptor.anchorCommentID else { return true }
    switch descriptor.contentKind {
    case .reviewComment:
      return candidate.inReplyToID == anchorCommentID
    case .issueComment:
      return true
    case .body:
      return true
    }
  }

  private func candidateMatchesDescriptor(
    _ candidate: RemotePostingCandidate,
    descriptor: DraftPostingDescriptor,
    login: String
  ) -> Bool {
    candidateStructurallyMatches(candidate, descriptor: descriptor)
      && candidate.author.caseInsensitiveCompare(login) == .orderedSame
  }

  private func candidateStructurallyMatches(
    _ candidate: RemotePostingCandidate,
    descriptor: DraftPostingDescriptor
  ) -> Bool {
    candidate.repository.caseInsensitiveCompare(descriptor.repositoryNameWithOwner) == .orderedSame
      && candidate.artifactKind == descriptor.artifactKind
      && candidate.contentKind == descriptor.contentKind
      && descriptor.artifactNumber.map { $0 == candidate.artifactNumber } ?? true
  }

  private func publishHost(_ host: String) {
    for (id, weakTab) in tabs {
      guard
        let tab = weakTab.value,
        DraftPostingDescriptor.parse(tab.fileURL)?.repository.host == host,
        let path = pathsByTabID[id]
      else { continue }
      publish(path: path, tab: tab)
    }
  }

  private func publish(path: String, tab: DocumentTab) {
    guard let record = documents[path] else {
      tab.setPostingStatus(nil)
      return
    }
    let host = DraftPostingDescriptor.parse(tab.fileURL)?.repository.host
    let nextCheck =
      host.flatMap { hosts[$0]?.nextFeedCheckAt }
      .flatMap { feedDate in
        record.nextFallbackAt.map { min(feedDate, $0) } ?? feedDate
      } ?? record.nextFallbackAt
    tab.setPostingStatus(
      DraftPostingStatus(
        state: record.state,
        remoteURL: record.binding.flatMap { URL(string: $0.htmlURL) },
        detail: record.detail,
        lastCheckedAt: record.lastCheckedAt,
        nextCheckAt: record.state == .upToDate ? nil : nextCheck
      ))
  }

  private func bumpGeneration(for tabID: UUID) {
    generationsByTabID[tabID, default: 0] += 1
  }

  private func persist() {
    stateStore.save(documents: documents, hosts: hosts)
  }

  private func restartSkew(host: String) -> TimeInterval {
    TimeInterval(stableHash(host) % Int(Self.slowPollInterval))
  }

  private func fallbackSkew(path: String) -> TimeInterval {
    TimeInterval(stableHash(path) % 181)
  }

  private func stableHash(_ value: String) -> Int {
    value.utf8.reduce(5381) { (($0 << 5) &+ $0) &+ Int($1) } & Int.max
  }

  private static func newHostState() -> PersistedHostPostingState {
    PersistedHostPostingState(
      login: nil,
      etag: nil,
      minimumPollInterval: hotPollInterval,
      consecutiveFailures: nil,
      retryNotBefore: nil,
      lastFeedCheckAt: nil,
      nextFeedCheckAt: nil
    )
  }
}
