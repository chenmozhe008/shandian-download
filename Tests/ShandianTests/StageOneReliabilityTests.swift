import Foundation
import Testing
@testable import Shandian

struct StageOneReliabilityTests {
    private final class FakeVault: SubtitleSecretVault {
        var secrets = [String: String]()
        var reads = [String]()
        var writes = [String]()
        var removals = [String]()
        var calls: Int { reads.count + writes.count + removals.count }
        var badRead = false
        var denyRead = false
        var denyWrite = false
        var denyRemoval = false
        func put(_ value: String, account: String) throws {
            writes.append(account)
            if denyWrite { throw CocoaError(.fileWriteNoPermission) }
            secrets[account] = value
        }
        func read(_ account: String) throws -> String {
            reads.append(account)
            guard !denyRead, let value = secrets[account] else { throw CocoaError(.fileReadNoPermission) }
            return badRead ? "wrong" : value
        }
        func remove(_ account: String) throws {
            removals.append(account)
            if denyRemoval { throw CocoaError(.fileWriteNoPermission) }
            secrets[account] = nil
        }
    }

    private func fixture() throws -> (String, UserDefaults, FakeVault, SubtitleCredentialStore) {
        let suite = "shandian.test.keys." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let vault = FakeVault()
        return (suite, defaults, vault, SubtitleCredentialStore(defaults: defaults, vault: vault))
    }

    @MainActor @Test func serviceKeysAreEnabledOnlyByExplicitActions() throws {
        let (suite, defaults, vault, store) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        var choice = SubtitlePolishConfig()
        choice.aiEnabled = true
        #expect(store.save(choice))
        let controls = SubtitleKeyControls(store: store)
        let ignore: (SubtitlePolishConfig) -> Void = { _ in }
        #expect(SubtitleKeyControls.state(store.load()) == .empty && vault.calls == 0)
        controls.reset(to: .edit)
        #expect(!controls.remember && controls.input.isEmpty)
        controls.input = "one-time-placeholder"
        controls.activate(store.load(), saved: false, update: ignore)
        let first = store.load()
        #expect(SubtitleKeyControls.state(first) == .enabled && vault.calls == 0)
        #expect(!first.hasStoredKey && controls.input.isEmpty)
        controls.pause(first, update: ignore)
        #expect(store.sessionKey(first) == nil && !store.load().isConfiguredForAI)
        #expect(!store.offerOnce(store.load()))
        controls.reset(to: .edit)
        controls.input = "fake-stored-only"
        controls.remember = true
        controls.activate(store.load(), saved: false, update: ignore)
        #expect(vault.calls == 2 && vault.secrets.count == 1 && !controls.remember)
        let saved = store.load()
        controls.pause(saved, update: ignore)
        #expect(SubtitleKeyControls.state(store.load()) == .remembered && vault.calls == 2)
        #expect(store.sessionKey(saved) == nil)
        vault.denyRead = true
        controls.activate(store.load(), saved: true, update: ignore)
        #expect(vault.calls == 3 && controls.status?.ok == false && store.load().canUseSavedKey)
        vault.denyRead = false
        controls.activate(store.load(), saved: true, update: ignore)
        #expect(vault.calls == 4 && store.load().isConfiguredForAI)
        controls.forget(store.load(), confirm: { false }, update: ignore)
        #expect(vault.calls == 4 && store.load().isConfiguredForAI)
        controls.forget(store.load(), confirm: { true }, update: ignore)
        #expect(vault.calls == 5 && !store.load().hasStoredKey && vault.secrets.isEmpty)
        choice.provider = .ollama
        #expect(store.save(choice))
        #expect(SubtitleKeyControls.state(store.load()) == .hidden)
        choice.provider = .custom
        choice.baseURL = "http://localhost:1234/v1"
        #expect(store.save(choice))
        #expect(SubtitleKeyControls.state(store.load()) == .local && store.load().isConfiguredForAI)
        choice.baseURL = "http://untrusted.invalid/v1"
        #expect(store.save(choice))
        #expect(SubtitleKeyControls.state(store.load()) == .invalid && vault.calls == 5)
    }

    private actor SuspendedProbe {
        var requests = 0
        private var pending: CheckedContinuation<Void, Never>?
        func call() async -> SubtitleKeyControls.Response {
            requests += 1
            await withCheckedContinuation { pending = $0 }
            return (true, ["late-result"], "old probe")
        }
        func finish() { pending?.resume(); pending = nil }
    }

    @MainActor @Test func lateTestsCannotReapplyToTheSameModelAfterSwitchingBack() async throws {
        let (suite, defaults, vault, store) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        var choice = SubtitlePolishConfig()
        choice.aiEnabled = true
        #expect(store.save(choice))
        let controls = SubtitleKeyControls(store: store)
        controls.reset(to: .edit)
        controls.input = "one-time-placeholder"
        controls.activate(store.load(), saved: false) { _ in }
        for situation in ["model", "provider", "pause"] {
            let suspended = SuspendedProbe()
            var updates = 0
            let start = store.load()
            for _ in 0..<2 {
                controls.test(start, run: { _ in await suspended.call() }) { _ in updates += 1 }
            }
            for _ in 0..<1000 {
                if await suspended.requests > 0 { break }
                await Task.yield()
            }
            let requests = await suspended.requests
            #expect(requests == 1)
            if situation == "pause" {
                controls.pause(start) { _ in }
            } else {
                var changed = start
                if situation == "model" { changed.model = "alternate" }
                else { changed.provider = .kimi }
                controls.reset()
                #expect(store.save(changed) && store.save(start))
            }
            await suspended.finish()
            for _ in 0..<1000 {
                if !controls.busy { break }
                await Task.yield()
            }
            #expect(!controls.busy && updates == 0 && store.load().fetchedModels.isEmpty)
            #expect(controls.connection == nil)
            #expect(vault.calls == 0)
        }
        #expect(!store.load().isConfiguredForAI)
    }

    @MainActor @Test func connectionFeedbackDescribesOnlyTheLatestExplicitProbe() async throws {
        let (suite, defaults, vault, store) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        #expect(store.save(config))
        let controls = SubtitleKeyControls(store: store)
        controls.reset(to: .edit)
        controls.input = "not-a-real-key"
        controls.activate(store.load(), saved: false) { _ in }
        let active = store.load()
        #expect(controls.connection == nil)
        controls.test(active, run: { _ in (true, [], "ignored") }) { _ in }
        #expect(controls.connection == .testing)
        for _ in 0..<1000 {
            if !controls.busy { break }
            await Task.yield()
        }
        #expect(controls.connection == .passed(active.model))
        #expect(controls.connection?.spoken.contains(active.model) == true)
        controls.test(active, run: { _ in (false, [], L("账户余额不足（402）。请在服务商处检查余额与用量限额。")) }) { _ in }
        #expect(controls.connection == .testing)
        for _ in 0..<1000 {
            if !controls.busy { break }
            await Task.yield()
        }
        #expect(controls.connection?.title == L("连接测试失败"))
        #expect(controls.connection?.detail == L("账户余额不足（402）。请在服务商处检查余额与用量限额。"))
        controls.pause(active) { _ in }
        #expect(controls.connection == nil && !controls.busy && vault.calls == 0)
    }

    @Test func passiveAndLocalPathsNeverOpenTheVault() throws {
        let (suite, defaults, vault, store) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        var old = SubtitlePolishConfig()
        old.aiEnabled = true
        old.provider = .ollama
        old.model = "local-model"
        old.apiKeys["kimi"] = "legacy-B-only"
        old.secureKeyRefs = ["deepseek": "deepseek." + UUID().uuidString]
        old.apiKey = "unassigned-token"
        let original = try JSONEncoder().encode(old)
        defaults.set(original, forKey: SubtitleCredentialStore.key)
        for _ in 0..<8 {
            let state = store.load()
            #expect(state.apiKeys.isEmpty && state.apiKey.isEmpty)
            #expect(state.hasKey(for: .deepseek) && state.hasKey(for: .kimi))
            #expect(state.isConfiguredForAI && state.menuServiceLabel == L("本机模型"))
            #expect(state.forServiceRequest(using: store)?.apiKeys.isEmpty == true)
            var options = VideoOptions()
            #expect(!options.runConfig(state).isConfiguredForAI)
            options.subtitleMode = .original
            #expect(!options.runConfig(state).isConfiguredForAI)
        }
        var changed = store.load()
        changed.bilingual = false
        changed.apiKeys["deepseek"] = "must-not-save"
        #expect(store.save(changed))
        #expect(!store.load().bilingual && store.load().hasKey(for: .deepseek))
        #expect(defaults.data(forKey: SubtitleCredentialStore.key) == original)
        let overlay = try #require(defaults.data(forKey: SubtitleCredentialStore.preferencesKey))
        let text = String(decoding: overlay, as: UTF8.self)
        #expect(!text.contains("must-not-save") && !text.contains("legacy-B-only") && !text.contains("unassigned-token"))
        #expect(vault.calls == 0)
    }

    @Test func sessionOnlyIsTheDefaultEvenWithStoredCredentials() throws {
        let (suite, defaults, vault, store) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.secureKeyRefs = ["deepseek":"deepseek." + UUID().uuidString, "kimi":"kimi." + UUID().uuidString]
        let prior = try JSONEncoder().encode(config)
        defaults.set(prior, forKey: SubtitleCredentialStore.key)
        let cold = store.load()
        #expect(cold.canUseSavedKey && !cold.isConfiguredForAI)
        #expect(cold.forServiceRequest(using: store) == nil)
        #expect(store.offerOnce(cold))
        store.skip(cold)
        for _ in 0..<8 { #expect(!store.offerOnce(cold)) }
        #expect(store.offerOnce(cold, manual: true))
        #expect(store.use(cold, source: .typed("temporary-A")))
        let active = store.load()
        #expect(active.isConfiguredForAI && active.effectiveAPIKey.isEmpty)
        #expect(cold.forServiceRequest(using: store) == nil)
        let request = try #require(active.forServiceRequest(using: store))
        #expect(request.effectiveAPIKey == "temporary-A" && request.apiKeys.isEmpty)
        var crossed = request
        crossed.provider = .kimi
        #expect(crossed.effectiveAPIKey.isEmpty)
        #expect(request.verifiesPublicSubtitleTerms == false && request.allowsDeepSeekSubtitleReview == false)
        let bytes = try JSONEncoder().encode(request)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("temporary-A"))
        #expect(defaults.data(forKey: SubtitleCredentialStore.key) == prior)
        #expect(store.save(active))
        let persisted = try #require(defaults.data(forKey: SubtitleCredentialStore.key))
        let contents = String(decoding: persisted, as: UTF8.self)
        #expect(!contents.contains("temporary-A") && !contents.contains("sessionTokens"))
        #expect(store.load().secureKeyRefs == config.secureKeyRefs)
        let reboot = SubtitleCredentialStore(defaults: defaults, vault: vault)
        #expect(!reboot.load().isConfiguredForAI && reboot.load().canUseSavedKey)
        #expect(active.forServiceRequest(using: reboot) == nil)
        #expect(store.use(active, source: .typed("temporary-B")))
        #expect(active.forServiceRequest(using: store) == nil)
        #expect(store.load().forServiceRequest(using: store)?.effectiveAPIKey == "temporary-B")
        store.skip(store.load())
        #expect(!store.load().isConfiguredForAI && vault.calls == 0)
        #expect(store.use(store.load(), source: .typed("temporary-C")))
        let pending = store.load()
        var disabled = pending
        disabled.aiEnabled = false
        #expect(store.save(disabled))
        #expect(pending.forServiceRequest(using: store) == nil && vault.calls == 0)
    }

    @Test func legacyKeysNeedExplicitConsentAndVerifiedMigration() throws {
        let (suite, defaults, vault, store) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        var old = SubtitlePolishConfig()
        old.aiEnabled = true
        old.apiKeys = ["deepseek":"old-A","kimi":"old-B"]
        old.apiKey = "unassigned-only"
        let prior = try JSONEncoder().encode(old)
        let key = SubtitleCredentialStore.key
        defaults.set(prior, forKey: key)
        let state = store.load()
        #expect(state.isLegacyKey && !state.isConfiguredForAI)
        #expect(store.use(state, source: .saved))
        #expect(store.load().forServiceRequest(using: store)?.effectiveAPIKey == "old-A")
        #expect(defaults.data(forKey: key) == prior && vault.calls == 0)
        vault.denyWrite = true
        #expect(!store.use(store.load(), source: .saved, remember: true))
        #expect(!store.load().isConfiguredForAI && defaults.data(forKey: key) == prior)
        vault.denyWrite = false
        vault.badRead = true
        #expect(!store.use(store.load(), source: .saved, remember: true))
        #expect(defaults.data(forKey: key) == prior && vault.secrets.isEmpty)
        vault.badRead = false
        #expect(store.use(store.load(), source: .saved, remember: true))
        let a = try #require(defaults.data(forKey: key))
        let text = String(decoding: a, as: UTF8.self)
        #expect(!text.contains("old-A") && text.contains("old-B") && text.contains("unassigned-only"))
        #expect(vault.writes.allSatisfy { $0.hasPrefix("deepseek.") })
        #expect(vault.reads.allSatisfy { $0.hasPrefix("deepseek.") })
        #expect(vault.secrets.count == 1 && !store.load().isLegacyKey)
        let before = vault.calls
        var other = store.load()
        other.provider = .kimi
        other.baseURL = other.provider.defaultBaseURL
        #expect(store.save(other))
        #expect(!store.load().isConfiguredForAI && store.load().isLegacyKey)
        #expect(store.use(store.load(), source: .saved))
        #expect(store.load().forServiceRequest(using: store)?.effectiveAPIKey == "old-B")
        #expect(vault.calls == before && defaults.data(forKey: key) == a)
        other.provider = .anthropic
        #expect(store.save(other))
        #expect(!store.use(store.load(), source: .saved))
        #expect(vault.calls == before)
    }

    @Test func rememberedAccessOnlyOnAUserActionEvenAfterDenial() throws {
        let (suite, defaults, vault, store) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        var old = SubtitlePolishConfig()
        old.aiEnabled = true
        #expect(store.save(old))
        #expect(store.use(store.load(), source: .typed("selected-A"), remember: true))
        #expect(vault.writes.count == 1 && vault.reads.count == 1)
        #expect(store.load().isConfiguredForAI)
        let key = SubtitleCredentialStore.key
        let prior = try #require(defaults.data(forKey: key))
        #expect(!String(decoding: prior, as: UTF8.self).contains("selected-A"))
        let reopened = SubtitleCredentialStore(defaults: defaults, vault: vault)
        let saved = reopened.load()
        #expect(saved.canUseSavedKey && !saved.isConfiguredForAI && vault.calls == 2)
        vault.denyRead = true
        #expect(!reopened.use(saved, source: .saved))
        #expect(reopened.hasWarning(for: saved))
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            precondition(reopened.load().forServiceRequest(using: reopened) == nil)
            precondition(!reopened.offerOnce(saved))
        }
        #expect(vault.calls == 3 && defaults.data(forKey: key) == prior)
        let restarted = SubtitleCredentialStore(defaults: defaults, vault: vault)
        #expect(restarted.load().forServiceRequest(using: restarted) == nil && vault.calls == 3)
        vault.denyRead = false
        #expect(reopened.use(saved, source: .saved))
        #expect(!reopened.hasWarning(for: saved))
        let active = reopened.load()
        for _ in 0..<12 {
            #expect(active.forServiceRequest(using: reopened)?.effectiveAPIKey == "selected-A")
        }
        #expect(vault.calls == 4)
        vault.denyRemoval = true
        #expect(!reopened.forget(active))
        #expect(reopened.load().canUseSavedKey && defaults.data(forKey: key) == prior)
        vault.denyRemoval = false
        #expect(reopened.forget(active))
        #expect(!reopened.load().canUseSavedKey && vault.secrets.isEmpty)
        #expect(active.forServiceRequest(using: reopened) == nil)
    }

    @Test func customServiceIsBoundToTheConfirmedAddress() throws {
        let (suite, defaults, vault, store) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        var custom = SubtitlePolishConfig()
        custom.aiEnabled = true
        custom.provider = .custom
        custom.baseURL = "https://API.Example.org:443/v1/"
        #expect(custom.serviceName == "api.example.org" && custom.serviceEndpoint == "https://api.example.org/v1")
        #expect(store.save(custom))
        #expect(store.use(store.load(), source: .typed("custom-A"), remember: true))
        let snapshot = store.load()
        #expect(snapshot.canUseSavedKey && snapshot.isConfiguredForAI)
        let before = vault.calls
        var moved = snapshot
        moved.baseURL = "https://api.example.net/v1"
        #expect(!moved.canUseSavedKey && !moved.isConfiguredForAI)
        #expect(moved.forServiceRequest(using: store) == nil)
        #expect(store.save(moved))
        #expect(!store.use(store.load(), source: .saved))
        #expect(!store.use(store.load(), source: .typed("custom-B"), remember: true))
        #expect(store.use(store.load(), source: .typed("custom-B")))
        #expect(store.load().forServiceRequest(using: store)?.effectiveAPIKey == "custom-B")
        #expect(snapshot.forServiceRequest(using: store) == nil && vault.calls == before)
        for raw in ["https://user@api.example.org", "https://example.org/v1?key=wrong", "http://example.org", "https://example.org/#frag", "https://a.example.org:99999"] {
            moved.baseURL = raw
            #expect(moved.serviceEndpoint == nil)
        }
        moved.baseURL = "http://127.0.0.1:8080/v1"
        #expect(moved.serviceEndpoint == "http://127.0.0.1:8080/v1")
        let original = try #require(URL(string: "https://EXAMPLE.org:443/v1"))
        #expect(SubtitleOriginGuard.permits(original, URL(string: "https://example.org/v1/")!))
        for bad in ["http://example.org/v1","https://other.org/v1","https://example.org:7777/v1","https://user@example.org/"] {
            #expect(!SubtitleOriginGuard.permits(original, URL(string: bad)!))
        }
    }

    @Test func crossedReferencesAndCorruptionNeverTriggerAccess() throws {
        let (suite, defaults, vault, store) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = SubtitleCredentialStore.key
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.secureKeyRefs = ["deepseek":"kimi." + UUID().uuidString]
        defaults.set(try JSONEncoder().encode(config), forKey: key)
        #expect(!store.use(store.load(), source: .saved))
        #expect(!store.forget(store.load()) && vault.calls == 0)
        let corrupt = Data([0x20,0xFF])
        defaults.set(corrupt, forKey: key)
        _ = store.load()
        #expect(!store.save(config) && defaults.data(forKey: key) == corrupt)
        #expect(vault.calls == 0)
    }

    @Test func existingRecordsSurviveMalformedJSONAndConcurrentChange() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["removed", "pending", "cloud", "videos"] {
            let file = folder.appendingPathComponent(name + ".json")
            var records = VideoRecordFile(url: file, iso8601: name == "removed" || name == "cloud")
            #expect(try records.load(Date.self).isEmpty)
            let date = Date(timeIntervalSince1970: 1_600_000_000)
            let saved = try records.save([date])
            #expect(saved)
            #expect(try records.load(Date.self) == [date])
            let corrupt = Data("[damaged".utf8)
            try corrupt.write(to: file)
            let changed = try records.save([date])
            #expect(!changed)
            #expect(throws: (any Error).self) { try records.load(Date.self) }
            let overwritten = try records.save([date])
            #expect(!overwritten)
            #expect(try Data(contentsOf: file) == corrupt)
        }
    }

    @Test func originalOnlyNeverRestartsSpeechOrUsesTheTitleModel() {
        var options = VideoOptions(maxHeight: 1080).forSingleVideoSubtitles(.bilingual, allowed: true, downloadable: true)
        let original = options.forRetry(confirmedAI: false)
        #expect(original.subtitleMode == .original && original.subtitles && !original.needsBilingualASR && original.maxHeight == 1080)
        #expect(options.forRetry(confirmedAI: true) == options)
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.apiKeys["deepseek"] = "test-only"
        let offline = original.runConfig(config)
        #expect(!offline.isConfiguredForAI && offline.apiKeys.isEmpty)
        #expect(!VideoSmartNamer.shouldUseAI(rawTitle: String(repeating: "X", count: 100), config: offline))
        options.subtitles = false
        #expect(options.forRetry(confirmedAI: false).subtitleMode == nil)
        options.subtitleMode = .original
        #expect(!options.needsBilingualASR)
    }

    private actor Calls {
        var count = 0
        func mark() { count += 1 }
    }

    @Test func originalModeMakesZeroInjectedAIRequestsAndNoTranslationSound() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("1\n00:00:00,000 --> 00:00:03,000\nWhere is the station?\n".utf8)
            .write(to: folder.appendingPathComponent("Example.en.srt"))
        let calls = Calls()
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.apiKeys["deepseek"] = "fake"
        let result = await SubtitlePolisher.process(videoURL: folder.appendingPathComponent("Example.mp4"),
            config: config, mode: .original, movieSubtitleLookup: MovieSubtitleLookup(fetch: { _, _ in nil }),
            aiTranslator: { batch, _, _ in
                await calls.mark()
                return (batch, true)
            })
        #expect(await calls.count == 0)
        #expect(result?.status == .success)
        #expect(result?.playsTranslationSound == false)
    }

    @Test func cancellationDuringFirstModelRequestStopsFutureRequestsAndOutput() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Cancel.en.srt")
        let data = Data((1...27).map { i in
            let ts = String(format: "%02d", i)
            return "\(i)\n00:00:\(ts),000 --> 00:00:\(ts),900\nThis is sentence \(i).\n"
        }.joined(separator: "\n").utf8)
        try data.write(to: source)
        let calls = Calls()
        let signals = AsyncStream<Void>.makeStream()
        let job = Task {
            let result = await SubtitlePolisher.process(videoURL: folder.appendingPathComponent("Cancel.mp4"),
                config: SubtitlePolishConfig(), mode: .translate, movieSubtitleLookup: MovieSubtitleLookup(fetch: { _, _ in nil }),
                aiTranslator: { batch, _, _ in
                    await calls.mark()
                    signals.continuation.yield(())
                    try? await Task.sleep(for: .seconds(3))
                    return (batch.map { "示例\n" + $0 }, true)
                })
            signals.continuation.finish()
            return result
        }
        for await _ in signals.stream { job.cancel(); break }
        let result = await job.value
        #expect(result == nil)
        #expect(await calls.count == 1)
        #expect(try Data(contentsOf: source) == data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".ass") }.isEmpty)
    }

    @Test func transferLimitIncludesSubmissionsUntilTheyBecomeVisible() {
        var q = TransferAdmission()
        for i in 1...100 { q.enqueue(String(i)) }
        let first = q.next(limit: 3, active: 1)
        let second = q.next(limit: 3, active: 1)
        let blocked = q.next(limit: 3, active: 1)
        #expect(first == "1" && second == "2" && blocked == nil)
        q.release("1", receipt: "engine")
        let beforePoll = q.next(limit: 3, active: 1)
        #expect(beforePoll == nil)
        q.observed(["engine"])
        q.cancel("3")
        let after = q.next(limit: 3, active: 1)
        #expect(after == "4")
    }

    @Test func batchChimeOnlyOnceEvenWithFailureCancellationOrRepeatedCallbacks() {
        var tracker = BatchChime()
        let group = UUID()
        for i in 0..<100 { tracker.register(String(i), group: group) }
        tracker.accepted("99", as: "receipt")
        let signals = (0..<99).map { tracker.finish(String($0), succeeded: $0.isMultiple(of: 2)) }
        #expect(signals.allSatisfy { $0 == .none })
        let final = tracker.finish("receipt", succeeded: true)
        let repeated = tracker.finish("receipt", succeeded: true)
        #expect(final == .download && repeated == .none)
        tracker.register("all-failed", group: UUID())
        let failed = tracker.finish("all-failed", succeeded: false)
        #expect(failed == .none)
        tracker.register("trans", group: group)
        tracker.register("raw", group: group)
        let early = tracker.finish("trans", succeeded: true, translated: true)
        let translated = tracker.finish("raw", succeeded: true)
        #expect(early == .none && translated == .translation)
    }

    @MainActor @Test func cancellingDeferredUpdateDoesNotTouchSourceOrRunInstaller() async throws {
        let suite = "shandian.test.updates." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let updater = UpdateChecker(defaults: defaults, currentVersion: "0.99.2", mayCheckOnStartup: false, history: [])
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
        updater.hasBlockingWork = { true }
        updater.install(.init(version: "1.0.0", page: missing, asset: nil, digest: nil, notes: []), localFile: missing)
        for _ in 0..<100 where updater.phase != .waitingForTasks { try await Task.sleep(for: .milliseconds(5)) }
        #expect(updater.phase == .waitingForTasks)
        updater.cancelDownload()
        await Task.yield()
        #expect(updater.phase == .idle)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }
}
