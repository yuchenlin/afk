import XCTest
@testable import AFKCore

final class LexiconTests: XCTestCase {
    func testParsesLinesAndSkipsComments() {
        let text = """
        # comment
        LoRA
        Grok
        grok
        Xianying
        xianying
        """
        XCTAssertEqual(LexiconStore(from: text).terms, ["LoRA", "Grok", "Xianying"], "case-insensitive dedup keeps first casing")
    }
}

final class VocabularyTests: XCTestCase {
    func testLimitsMatchTheAPI() {
        let long = String(repeating: "x", count: 51)
        var lines = ["# comment", "GRPO", "宇辰", "GRPO", long, "  Hotshot  ", ""]
        lines += (1...105).map { "term\($0)" }
        let lexicon = LexiconStore(from: lines.joined(separator: "\n"))

        XCTAssertEqual(Array(lexicon.terms.prefix(3)), ["GRPO", "宇辰", long], "trimmed, deduped, comments skipped")
        XCTAssertEqual(lexicon.tooLongTerms, [long])
        XCTAssertEqual(lexicon.keyTermsForStt.count, 100)
        XCTAssertEqual(lexicon.termsForPolish.count, 109, "Polish receives terms beyond xAI STT's 100-term cap")
        XCTAssertFalse(lexicon.keyTermsForStt.contains(long))
        XCTAssertEqual(lexicon.keyTermsForStt.prefix(3), ["GRPO", "宇辰", "Hotshot"])
        XCTAssertEqual(lexicon.overLimitCount, 8, "3 named + 105 generated valid terms, 100 sent")
    }

    func testAliasReplacementsAndCanonicalExtraction() {
        let text = """
        BotBench = load bench, bot bench, bought bench
        tailpatch = tile patch, TilePad
        EvalDiff = eval diff
        DoorDash = 刀代市场
        """
        let lexicon = LexiconStore(from: text)
        XCTAssertEqual(lexicon.terms, ["BotBench", "tailpatch", "EvalDiff", "DoorDash"])
        XCTAssertEqual(lexicon.keyTermsForStt, ["BotBench", "tailpatch", "EvalDiff", "DoorDash"])
        XCTAssertEqual(
            lexicon.applyReplacements(to: "balancing elongation on load bench and re-running TilePad with eval diff"),
            "balancing elongation on BotBench and re-running tailpatch with EvalDiff"
        )
        XCTAssertEqual(
            lexicon.applyReplacements(to: "现在的 Chase CSR 在刀代市场有什么优惠，不要改 reload benching"),
            "现在的 Chase CSR 在DoorDash有什么优惠，不要改 reload benching",
            "word boundaries avoid corrupting substrings like reload benching"
        )
    }

    func testFiftyCharacterTermIsAllowed() {
        let exact = String(repeating: "字", count: 50)
        XCTAssertEqual(LexiconStore(terms: [exact]).keyTermsForStt, [exact])
    }

    func testSaveAndLoadRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("afk-vocab-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("nested/lexicon.txt")

        try VocabularyStore.save("GRPO\n宇辰\nrl-data", to: file)
        XCTAssertEqual(VocabularyStore.loadText(fileURL: file), "GRPO\n宇辰\nrl-data\n")
        XCTAssertEqual(VocabularyStore.load(fileURL: file).keyTermsForStt, ["GRPO", "宇辰", "rl-data"])
    }
}
