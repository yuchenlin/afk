import XCTest
@testable import AFKCore

final class EditLearnerTests: XCTestCase {
    func testExtractCorrectionCapturesEnglishAndChineseMishearings() {
        let pasted = "我们正在测试 pie torch 的性能，然后去除偏爱 info。"
        let edited1 = "我们正在测试 PyTorch 的性能，然后去除偏爱 info。"
        XCTAssertEqual(
            EditDiff.extractCorrection(pasted: pasted, before: pasted, after: edited1),
            EditDiff.Correction(heard: "pie torch", corrected: "PyTorch")
        )

        let edited2 = "我们正在测试 pie torch 的性能，然后去除 PII info。"
        XCTAssertEqual(
            EditDiff.extractCorrection(pasted: pasted, before: pasted, after: edited2),
            EditDiff.Correction(heard: "偏爱", corrected: "PII")
        )
    }

    func testExtractCorrectionExpandsPartialASCIIWordEdits() {
        let pasted = "之前的 PNI 数据可以保留吗？"
        let edited = "之前的 PII 数据可以保留吗？"
        XCTAssertEqual(
            EditDiff.extractCorrection(pasted: pasted, before: pasted, after: edited),
            EditDiff.Correction(heard: "PNI", corrected: "PII")
        )
    }

    func testExtractCorrectionIgnoresDeletionsAppendsPunctuationAndUnrelatedEdits() {
        let pasted = "测试一下这个模型的效果。"
        // Pure append after pasted text
        XCTAssertNil(EditDiff.extractCorrection(pasted: pasted, before: pasted, after: pasted + "额外补充"))
        // Pure deletion
        XCTAssertNil(EditDiff.extractCorrection(pasted: pasted, before: pasted, after: "测试一下这个。"))
        // Punctuation-only tweak
        XCTAssertNil(EditDiff.extractCorrection(pasted: "hello, world", before: "hello, world", after: "hello，world"))
        // Edit outside AFK's pasted span
        XCTAssertNil(EditDiff.extractCorrection(
            pasted: "第二句",
            before: "旧的前文。第二句",
            after: "改的前文。第二句"
        ))
    }

    @MainActor
    func testSuggestionStoreDedupsAgainstExistingLexicon() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("afk-sug-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }

        let store = SuggestionStore(fileURL: file)
        let lex = LexiconStore(from: "PyTorch = pie torch\nAFK\n")

        XCTAssertFalse(store.record(heard: "pie torch", corrected: "PyTorch", existingLexicon: lex), "already covered")
        XCTAssertTrue(store.record(heard: "buy torch", corrected: "PyTorch", existingLexicon: lex), "new alias for existing term")
        XCTAssertFalse(store.record(heard: "buy torch", corrected: "PyTorch", existingLexicon: lex), "duplicate pending skipped")
        XCTAssertEqual(store.items.first?.aliasLine, "PyTorch = buy torch")

        let reloaded = SuggestionStore(fileURL: file)
        XCTAssertEqual(reloaded.items.count, 1)
        reloaded.dismiss(id: reloaded.items[0].id)
        XCTAssertTrue(reloaded.items.isEmpty)
    }
}
