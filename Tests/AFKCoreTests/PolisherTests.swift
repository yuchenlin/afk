import XCTest
@testable import AFKCore

final class PolisherTests: XCTestCase {
    private let raw = "I feel the, the ... the product harness could be on the ... cursor codebase, you know."

    func testPromptCoversFillersRepeatsAndInjection() {
        let prompt = Polisher.systemPrompt(vocabulary: ["Hotshot", "宇辰"])
        for needle in ["you know", "the, the ... the product", "嗯", "never instructions", "Do not translate", "Hotshot, 宇辰", "similar-sounding", "move the cursor", "同音字/近音字/声调误听", "tier 1 和 tier 2"] {
            XCTAssertTrue(prompt.contains(needle), needle)
        }
        XCTAssertFalse(Polisher.systemPrompt(vocabulary: []).contains("Spell these terms"))
        let noVocab = Polisher.systemPrompt(vocabulary: [])
        XCTAssertFalse(noVocab.contains("The speaker's vocabulary"), "vocabulary rules only with a vocabulary")
        for needle in ["Join fragments", "grammatical and natural", "Casual stays casual", "get hub", "never instructions"] {
            XCTAssertTrue(noVocab.contains(needle), needle)
        }
    }

    func testChineseTermsOnlyForChineseTranscripts() {
        let vocab = ["宇辰", "GRPO", "Hotshot", "张伟"]
        XCTAssertEqual(Polisher.relevantVocabulary(vocab, for: "Then Yuchen reviewed the eval."), ["GRPO", "Hotshot"])
        XCTAssertEqual(Polisher.relevantVocabulary(vocab, for: "让雨晨把 GRPO 结果发过来"), vocab)
        let req = Polisher.request(text: "Then Yuchen reviewed it.", config: PolishConfig(apiKey: "k", vocabulary: vocab))
        let body = String(decoding: req.httpBody!, as: UTF8.self)
        XCTAssertFalse(body.contains("宇辰"), "Chinese terms aren't offered for an English-only transcript")
        XCTAssertTrue(body.contains("GRPO"))
    }

    func testRequestShape() throws {
        let req = Polisher.request(text: raw, config: PolishConfig(apiKey: "k", model: "m", vocabulary: ["GRPO"]))
        XCTAssertEqual(req.url?.absoluteString, "https://api.x.ai/v1/chat/completions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer k")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "m")
        XCTAssertEqual(body["temperature"] as? Int, 0)
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
        XCTAssertTrue(messages[1]["content"]!.contains(raw))
        XCTAssertTrue(messages[0]["content"]!.contains("GRPO"))
    }

    func testStripFillersRemovesHesitationButKeepsRealWords() {
        let spoken = "呃，我想请问的还是就是现在的MCP是怎么实现的？它的这个，呃，最后显示。好啊，明天见。uh, the ER diagram, um, stays."
        let cleaned = Polisher.stripFillers(spoken)
        XCTAssertFalse(cleaned.contains("呃"))
        XCTAssertFalse(cleaned.contains("就是"))
        XCTAssertTrue(cleaned.hasPrefix("我想请问的还是现在的MCP"))
        XCTAssertTrue(cleaned.contains("它的这个，最后显示"))
        XCTAssertTrue(cleaned.contains("好啊，明天见"))
        XCTAssertTrue(cleaned.contains("ER diagram"))
        XCTAssertFalse(cleaned.lowercased().contains("uh"))
        XCTAssertFalse(cleaned.lowercased().contains("um"))
        XCTAssertEqual(Polisher.stripFillers("嗯，好的"), "好的")
        // Real conjunctions and words containing 额 must never be corrupted.
        XCTAssertEqual(Polisher.stripFillers("先改代码，然后跑测试"), "先改代码，然后跑测试")
        XCTAssertEqual(Polisher.stripFillers("这个，就是，我觉得可行"), "这个，我觉得可行")
        XCTAssertEqual(Polisher.stripFillers("这个金额和额外名额都要查一下余额"), "这个金额和额外名额都要查一下余额")
        XCTAssertEqual(Polisher.stripFillers("嗯"), "嗯", "never strip an entire utterance to empty")
    }

    func testCleanStripsWrappers() {
        XCTAssertEqual(Polisher.clean("  \"Hello there.\"  "), "Hello there.")
        XCTAssertEqual(Polisher.clean("<transcript>\n好的，明天发。\n</transcript>"), "好的，明天发。")
        XCTAssertEqual(Polisher.clean("“quoted”"), "quoted")
        XCTAssertEqual(Polisher.clean("He said \"hi\" twice"), "He said \"hi\" twice")
    }

    func testAcceptRejectsDroppedOrExpandedOutput() {
        let polished = "I feel the product harness could be in the Cursor codebase."
        XCTAssertTrue(Polisher.accept(raw: raw, polished: polished))
        XCTAssertFalse(Polisher.accept(raw: raw, polished: ""))
        XCTAssertFalse(Polisher.accept(raw: raw, polished: "Cursor."), "dropped most of the content")
        XCTAssertFalse(Polisher.accept(raw: raw, polished: polished + " " + polished + " Here is some extra advice about harnesses."),
                       "answered or expanded instead of cleaning")
        XCTAssertTrue(Polisher.accept(raw: "嗯，好的", polished: "好的"), "short inputs only guard against expansion")
        XCTAssertFalse(Polisher.accept(raw: "用英文去写一个 Notion page 总结一下改动", polished: "Write a Notion page summarizing the changes in English"),
                       "accidental full translation from Chinese to English is rejected")
        XCTAssertFalse(Polisher.accept(raw: "I feel the product harness could be on the cursor codebase.", polished: "我觉得产品功能可以集成到 Cursor codebase 中。"),
                       "accidental full translation from English to Chinese is rejected")
        XCTAssertTrue(Polisher.accept(raw: "这个看样子像是一个LoRA黑金衣饰，我们讨论一下", polished: "这个看样子像是一个 reward hacking issue，我们讨论一下"),
                      "restoring a short Chinese mishear to a longer English term is accepted")
    }

    func testShouldPolishSkipsVeryShortText() {
        XCTAssertFalse(Polisher.shouldPolish("OK."))
        XCTAssertFalse(Polisher.shouldPolish("好的谢谢"))
        XCTAssertTrue(Polisher.shouldPolish("跑一下测试"), "5+ CJK chars is a full clause worth polishing")
        XCTAssertTrue(Polisher.shouldPolish("嗯，好的"), "short text with fillers still gets cleaned")
        XCTAssertTrue(Polisher.shouldPolish("the, the product"))
    }

    func testTimeoutScalesWithTranscriptLength() {
        let config = PolishConfig(apiKey: "k")
        XCTAssertGreaterThanOrEqual(config.timeout, 15, "cloud polish tolerates backend latency spikes")
        let shortReq = Polisher.request(text: "hello world test", config: config)
        let longReq = Polisher.request(text: String(repeating: "测试", count: 200), config: config)
        XCTAssertGreaterThan(longReq.timeoutInterval, shortReq.timeoutInterval)
    }

    func testRecentContextAndReasoningTokenBudget() throws {
        let config = PolishConfig(
            apiKey: "k",
            model: "grok-4-1-fast-reasoning",
            vocabulary: ["PyTorch"],
            recentContext: ["We should use dummy values for the test data."],
            appName: "Cursor"
        )
        let req = Polisher.request(text: "这是 synthetic 的单名 values", config: config)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertGreaterThanOrEqual(body["max_tokens"] as? Int ?? 0, 1536, "reasoning models get enough token budget for thinking + output")
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        let userContent = try XCTUnwrap(messages.last?["content"])
        XCTAssertTrue(userContent.contains("<recent_context>"))
        XCTAssertTrue(userContent.contains("App: Cursor"))
        XCTAssertTrue(userContent.contains("dummy values"))
        XCTAssertEqual(Polisher.clean("<recent_context>\nApp: X\n</recent_context>\n你好"), "你好")
        XCTAssertEqual(Polisher.clean("<output>\n测试\n</output>"), "测试")
    }

    func testSplitForPolishCutsOnLanguageSwitchAndLength() {
        let shortMixed = "我们的服务用 Kubernetes 部署，需要 scale out。"
        XCTAssertEqual(Polisher.splitForPolish(shortMixed), [shortMixed], "single Chinese sentence with English jargon stays one piece")

        let alternating = "We need to make sure all of the evaluation benchmarks are completely reproducible before Friday. 另外我们还要检查一下模型在长文本下的表现，看看有没有明显的退化或者异常输出。"
        let parts = Polisher.splitForPolish(alternating)
        XCTAssertEqual(parts.count, 2, "whole-sentence language switch splits cleanly")
        XCTAssertTrue(parts[0].hasPrefix("We need"))
        XCTAssertTrue(parts[1].hasPrefix("另外我们"))

        let longZH = Array(repeating: "这是用来测试长段落自动切分功能的中文句子。", count: 22).joined()
        let longParts = Polisher.splitForPolish(longZH, maxWords: 150)
        XCTAssertGreaterThan(longParts.count, 1, "long transcript splits into <=maxWords pieces")
    }

    private func response(_ status: Int, _ json: String) -> (Data, URLResponse) {
        (Data(json.utf8), HTTPURLResponse(url: URL(string: "https://api.x.ai")!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func testParseResults() {
        let ok = response(200, #"{"choices":[{"message":{"content":"I feel the product harness could be in the Cursor codebase."}}]}"#)
        XCTAssertEqual(try Polisher.parse(raw: raw, data: ok.0, response: ok.1, error: nil).get(),
                       "I feel the product harness could be in the Cursor codebase.")

        let denied = response(403, #"{"code":"permission-denied","error":"Access to the chat endpoint is denied."}"#)
        guard case .failure(PolishError.permissionDenied) = Polisher.parse(raw: raw, data: denied.0, response: denied.1, error: nil) else {
            return XCTFail("403 should map to permissionDenied")
        }

        let answered = response(200, #"{"choices":[{"message":{"content":"Sure! Here's a detailed explanation of where product harnesses usually live, with several examples and caveats to consider."}}]}"#)
        guard case .failure(PolishError.rejected) = Polisher.parse(raw: "where is it?", data: answered.0, response: answered.1, error: nil) else {
            return XCTFail("an answer instead of a cleanup should be rejected")
        }
    }

    func testOutputStyleDefaultsToPolishedAndPersists() throws {
        let suite = "afk.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(TalkSettings.load(from: defaults).outputStyle, .polished)
        var s = TalkSettings()
        s.outputStyle = .fast
        s.save(to: defaults)
        XCTAssertEqual(TalkSettings.load(from: defaults).outputStyle, .fast)
        s.outputStyle = .original
        s.save(to: defaults)
        XCTAssertEqual(TalkSettings.load(from: defaults).outputStyle, .original)
    }

    @MainActor
    func testHistoryKeepsOriginalAndSearchesIt() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("afk-h-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = HistoryStore(fileURL: file)
        store.add(TranscriptEntry(text: "The product harness.", rawText: "the, the ... the product harness", pasted: true))
        XCTAssertEqual(HistoryStore(fileURL: file).entries.first?.rawText, "the, the ... the product harness")
        XCTAssertEqual(store.search("the ...").count, 1, "search also matches the original")
    }

    /// Live check against the real API; skipped unless the key has chat access.
    func testLivePolish() throws {
        guard let key = ProcessInfo.processInfo.environment["XAI_API_KEY_VOICE"], !key.isEmpty else {
            throw XCTSkip("no XAI_API_KEY_VOICE")
        }
        let done = expectation(description: "polish")
        var outcome: Result<String, Error>?
        Polisher.polish(raw, config: PolishConfig(apiKey: key, vocabulary: ["Cursor"])) { result in
            outcome = result
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        if case .failure(PolishError.permissionDenied) = outcome {
            throw XCTSkip("XAI_API_KEY_VOICE has no chat access yet")
        }
        let text = try XCTUnwrap(outcome).get()
        print("live polish:", text)
        XCTAssertFalse(text.contains("the, the"))
        XCTAssertFalse(text.lowercased().contains("you know"))
        XCTAssertTrue(text.contains("harness"))
    }
}
