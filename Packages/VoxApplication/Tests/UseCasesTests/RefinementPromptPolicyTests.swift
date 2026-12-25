import XCTest
import PlatformAdapters
import Persistence
import VoxRefine
@testable import UseCases

final class RefinementPromptPolicyTests: XCTestCase {
    private func context(onDevice: Bool, ax: Bool = true, hints: Bool = true) -> RefinementPromptContextPolicy.Context {
        RefinementPromptContextPolicy.effectiveContext(
            isOnDevice: onDevice,
            focusedContext: FocusedContextSnapshot(
                application: .init(bundleID: "example-editor", appName: "Example"),
                prefix: String(repeating: "a", count: 900), selected: "AX_CANARY", suffix: ""
            ),
            dictionaryEntries: Array(repeating: .init(source: "DICT_CANARY", replacement: "example", occurrences: 2), count: 20),
            focusedContextEnabled: ax, dictionaryHintsEnabled: hints
        )
    }

    func testRemoteProviderStripsFocusedAXContext() {
        XCTAssertNil(context(onDevice: false).focusedText)
    }

    func testRemoteProviderStripsPersonalDictionaryHints() {
        XCTAssertTrue(context(onDevice: false).dictionaryHints.isEmpty)
    }

    func testOnDeviceProviderPermitsBoundedContextAndDictionaryHints() {
        let allowed = context(onDevice: true)
        XCTAssertEqual(allowed.focusedText, String(repeating: "a", count: 256) + "AX_CANARY")
        XCTAssertEqual(allowed.dictionaryHints, Array(repeating: "DICT_CANARY → example", count: 12))
        XCTAssertNil(context(onDevice: true, ax: false).focusedText)
        XCTAssertTrue(context(onDevice: true, hints: false).dictionaryHints.isEmpty)
    }

    func testCanaryContextAndDictionaryNeverLeakIntoRemotePromptOrLogs() {
        let remote = context(onDevice: false)
        let fragments = [remote.focusedText].compactMap { $0 } + remote.dictionaryHints
        let prompt = RefinementPromptBuilder.build(text: "example transcript", customPrompt: fragments.isEmpty ? nil : fragments.joined(separator: "\n"))
        // Even a diagnostic description of the policy output contains no denied values.
        let diagnostic = String(reflecting: remote)
        for canary in ["AX_CANARY", "DICT_CANARY"] {
            XCTAssertFalse(prompt.contains(canary))
            XCTAssertFalse(diagnostic.contains(canary))
        }
    }

    func testStreamingWindowPromptIsKeptLocalOnly() {
        XCTAssertNil(
            RefinementPromptContextPolicy.streamingWindowPrompt(
                isOnDevice: false,
                precedingContext: "PRIVATE_EARLIER_TRANSCRIPT"
            )
        )
        let localPrompt = RefinementPromptContextPolicy.streamingWindowPrompt(
            isOnDevice: true,
            precedingContext: "Earlier sentence."
        )
        XCTAssertNotNil(localPrompt)
        XCTAssertTrue(localPrompt?.contains("Earlier sentence.") == true)
        XCTAssertNil(
            RefinementPromptContextPolicy.streamingWindowPrompt(
                isOnDevice: true,
                precedingContext: ""
            )
        )
        XCTAssertTrue(localPrompt?.contains("今晚哦不明晚") == true)
    }

    func testDefaultRefinementInstructionIncludesSelfCorrectionAndSentenceTerminatorRules() {
        let prompt = RefinementPromptContextPolicy.defaultRefinementInstruction
        XCTAssertTrue(prompt.contains("口语自我纠正"))
        XCTAssertTrue(prompt.contains("今晚哦不明晚"))
        XCTAssertTrue(prompt.contains("明晚。"))
        XCTAssertTrue(prompt.contains("保留技术术语"))
        XCTAssertTrue(prompt.contains("不将指令句改为敬语或请求句"))
        XCTAssertTrue(prompt.contains("仅输出修正后的文本"))
        XCTAssertTrue(prompt.contains("若文本末尾缺少句末标点，必须补充一个句末标点"))
        // 压缩后指令保持精简（< 240 字符，原版 507 字符 / ~512 tokens），减少每次请求的 prefill 体积。
        XCTAssertLessThan(prompt.count, 240)
        XCTAssertEqual(RefinementPromptContextPolicy.effectivePrompt(customPrompt: nil), prompt)
        XCTAssertEqual(RefinementPromptContextPolicy.effectivePrompt(customPrompt: "   \n"), prompt)
        XCTAssertEqual(RefinementPromptContextPolicy.effectivePrompt(customPrompt: "自定义指令"), "自定义指令")
    }

    func testCloudVocabularyHintsOptInAllowsDictionaryWithoutExposingFocusedAXContext() {
        let allowed = RefinementPromptContextPolicy.effectiveContext(
            isOnDevice: false,
            focusedContext: FocusedContextSnapshot(
                application: .init(bundleID: "example-editor", appName: "Example"),
                prefix: "SECRET_PREFIX", selected: "AX_CANARY", suffix: "SECRET_SUFFIX"
            ),
            dictionaryEntries: [
                .hotword(phrase: "VoxPocket", aliases: ["沃克斯"]),
                .manualCorrection(source: "斯威夫特数据", replacement: "SwiftData")
            ],
            focusedContextEnabled: true,
            dictionaryHintsEnabled: true,
            cloudVocabularyHintsEnabled: true
        )
        XCTAssertNil(allowed.focusedText)
        XCTAssertEqual(allowed.dictionaryHints, ["VoxPocket", "斯威夫特数据 → SwiftData"])

        let denied = RefinementPromptContextPolicy.refinementContext(
            isOnDevice: false,
            dictionaryEntries: [.hotword(phrase: "VoxPocket", aliases: ["沃克斯"])],
            cloudVocabularyHintsEnabled: false
        )
        XCTAssertNil(denied)

        let granted = RefinementPromptContextPolicy.refinementContext(
            isOnDevice: false,
            dictionaryEntries: [.hotword(phrase: "VoxPocket", aliases: ["沃克斯"])],
            cloudVocabularyHintsEnabled: true
        )
        XCTAssertEqual(granted?.matchedHotwords.map(\.phrase), ["VoxPocket"])
        XCTAssertEqual(granted?.recognitionHints?.hotwords.map(\.phrase), ["VoxPocket"])

        let onDeviceAlwaysAllowed = RefinementPromptContextPolicy.refinementContext(
            isOnDevice: true,
            dictionaryEntries: [.hotword(phrase: "VoxPocket", aliases: ["沃克斯"])],
            cloudVocabularyHintsEnabled: false
        )
        XCTAssertEqual(onDeviceAlwaysAllowed?.matchedHotwords.map(\.phrase), ["VoxPocket"])
    }
}
