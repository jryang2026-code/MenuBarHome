import Foundation
import Testing
@testable import MijiaCore

/// Coverage baseline for the deterministic zh-CN command parser (`LocalIntentParser`).
///
/// 只跑不判 — every utterance in `Tests/Fixtures/intent_coverage_corpus.json` is pushed through the
/// same local parser pipeline the command bar uses and its fate is recorded. A miss is data, never a
/// failure: the only assertions are corpus hygiene (it loads, totals add up, every category is
/// declared). Set `RECORD_INTENT_COVERAGE=1` to write a markdown report to the system temp directory.
struct IntentCoverageBaselineTests {
    // MARK: - Corpus

    private struct Corpus: Decodable {
        let meta: Meta
        let devices: [GoldenCorpusTests.CorpusDevice]
        let scenes: [Scene]
        let utterances: [Utterance]

        enum CodingKeys: String, CodingKey {
            case meta = "_meta"
            case devices, scenes, utterances
        }

        struct Meta: Decodable {
            let title: String
            let categories: [String]
        }

        struct Scene: Decodable {
            let id: String
            let name: String
            let entityId: String

            func toHomeScene() -> HomeScene {
                HomeScene(id: id, name: name, entityId: entityId)
            }
        }

        struct Utterance: Decodable {
            let category: String
            let text: String
        }
    }

    /// Where a local command ends up: snapshot state query → `LocalIntentParser`.
    private enum Outcome: String, CaseIterable {
        /// `LocalIntentParser` answered with a state query reply or device command. Zero network.
        case local
        /// `LocalIntentParser` did not match the utterance.
        case unmatched
        /// Recognized as a read-only state query, but the fixed home had no matching data to answer it.
        case none
    }

    private struct Row {
        let category: String
        let text: String
        let outcome: Outcome
    }

    private static func classify(_ text: String, devices: [SmartDevice], scenes: [HomeScene]) -> Outcome {
        if let query = LocalIntentParser.stateQuery(in: text) {
            return query.answer(devices: devices) != nil ? .local : .none
        }
        return LocalIntentParser.parse(text, devices: devices, scenes: scenes) == nil ? .unmatched : .local
    }

    private static func loadCorpus() throws -> Corpus {
        let url = try GoldenCorpusTests.locateGoldenFixture("Tests/Fixtures/intent_coverage_corpus.json")
        return try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: url))
    }

    // MARK: - Test

    @Test("Chinese command corpus loads, totals add up, and records where each utterance goes")
    func coverageBaseline() throws {
        let corpus = try Self.loadCorpus()
        let devices = corpus.devices.map { $0.toSmartDevice() }
        let scenes = corpus.scenes.map { $0.toHomeScene() }

        #expect(!devices.isEmpty, "the corpus needs a fixed home to parse against")
        #expect(!scenes.isEmpty, "the corpus needs scenes for the scene category")
        #expect((150...300).contains(corpus.utterances.count), "corpus size is outside the 150–300 brief")

        // Hygiene: no duplicated sentences (a duplicate would silently weight a category) and no
        // category the fixture header forgot to declare.
        #expect(Set(corpus.utterances.map(\.text)).count == corpus.utterances.count, "duplicate utterances in the corpus")
        let declared = corpus.meta.categories
        #expect(Set(declared).count == declared.count, "duplicate category in _meta.categories")
        let used = Set(corpus.utterances.map(\.category))
        #expect(used == Set(declared), "a category is used but not declared in _meta.categories, or vice versa")

        let rows = corpus.utterances.map { item in
            Row(category: item.category, text: item.text, outcome: Self.classify(item.text, devices: devices, scenes: scenes))
        }

        // Totals must add up — the one invariant a recording-only test can still assert.
        let buckets = Outcome.allCases.map { outcome in rows.filter { $0.outcome == outcome }.count }
        #expect(buckets.reduce(0, +) == rows.count, "every utterance lands in exactly one bucket")

        let report = Report(rows: rows, categories: declared, home: devices)
        print(report.consoleTable)

        if ProcessInfo.processInfo.environment["RECORD_INTENT_COVERAGE"] == "1" {
            let url = Self.baselineURL()
            try report.markdown.write(to: url, atomically: true, encoding: .utf8)
            print("Recorded intent coverage baseline to \(url.path)")
        }
    }

    private static func baselineURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("menubarhome-intent-coverage-baseline.md")
    }

    // MARK: - Report

    private struct Report {
        let rows: [Row]
        let categories: [String]
        let home: [SmartDevice]

        private func count(_ category: String, _ outcome: Outcome) -> Int {
            rows.filter { $0.category == category && $0.outcome == outcome }.count
        }

        private func total(_ category: String) -> Int {
            rows.filter { $0.category == category }.count
        }

        private func count(_ outcome: Outcome) -> Int {
            rows.filter { $0.outcome == outcome }.count
        }

        private func percent(_ part: Int, of whole: Int) -> String {
            guard whole > 0 else { return "—" }
            // Integer math on purpose: the rounded number in the baseline must not wobble between runs.
            let tenths = (part * 1000 + whole / 2) / whole
            return "\(tenths / 10).\(tenths % 10)%"
        }

        /// Fixed-width so the `swift test` output stays readable without a markdown renderer.
        var consoleTable: String {
            let nameWidth = max(categories.map(\.count).max() ?? 0, 8)
            func pad(_ text: String, _ width: Int, rightAligned: Bool = false) -> String {
                let missing = max(0, width - text.count)
                return rightAligned ? String(repeating: " ", count: missing) + text : text + String(repeating: " ", count: missing)
            }
            var lines = [
                "intent coverage — \(rows.count) utterances, \(home.count) devices",
                "\(pad("category", nameWidth))  \(pad("local", 5, rightAligned: true))  \(pad("unmatched", 9, rightAligned: true))  \(pad("none", 4, rightAligned: true))  \(pad("total", 5, rightAligned: true))  local%"
            ]
            for category in categories {
                lines.append(
                    "\(pad(category, nameWidth))  \(pad("\(count(category, .local))", 5, rightAligned: true))  \(pad("\(count(category, .unmatched))", 9, rightAligned: true))  \(pad("\(count(category, .none))", 4, rightAligned: true))  \(pad("\(total(category))", 5, rightAligned: true))  \(percent(count(category, .local), of: total(category)))"
                )
            }
            let all = rows.count
            lines.append(
                "\(pad("合计", nameWidth))  \(pad("\(count(.local))", 5, rightAligned: true))  \(pad("\(count(.unmatched))", 9, rightAligned: true))  \(pad("\(count(.none))", 4, rightAligned: true))  \(pad("\(all)", 5, rightAligned: true))  \(percent(count(.local), of: all))"
            )
            return lines.joined(separator: "\n")
        }

        var markdown: String {
            let stamp = ISO8601DateFormatter().string(from: Date())
            var out = """
            # 口令覆盖率基线（local / unmatched / none）

            > 本文件由测试生成，请勿手工编辑。
            > 语料 `Tests/Fixtures/intent_coverage_corpus.json`：\(rows.count) 条中文口令，\(categories.count) 类，\(home.count) 台设备的固定虚构家庭。
            > 生成：`RECORD_INTENT_COVERAGE=1 swift test --filter IntentCoverageBaseline`
            > 生成时间：\(stamp)

            ## 口径

            按本机口令管线顺序判：只读状态查询（`LocalIntentParser.stateQuery`）→ 指令解析（`LocalIntentParser.parse`）。

            - **local**：`LocalIntentParser` 给出了快照答复或设备指令。零网络、可复现。
            - **unmatched**：本机解析器未匹配（句式未覆盖、设备不支持该参数或目标有歧义）。
            - **none**：识别为只读状态查询，但固定虚构家庭中没有匹配的数据可供回答。

            只跑不判：表里没有“期望值”，也还没有对错。这些数字是基线，不是门槛。
            面板房间（`panelRoom`）留空，所以“打开灯”这类裸类别句按全屋判定。

            ## 汇总

            | 类别 | local | unmatched | none | 合计 | local 占比 |
            | --- | ---: | ---: | ---: | ---: | ---: |

            """
            for category in categories {
                out += "| `\(category)` | \(count(category, .local)) | \(count(category, .unmatched)) | \(count(category, .none)) | \(total(category)) | \(percent(count(category, .local), of: total(category))) |\n"
            }
            out += "| **合计** | **\(count(.local))** | **\(count(.unmatched))** | **\(count(.none))** | **\(rows.count)** | **\(percent(count(.local), of: rows.count))** |\n"
            out += """

            ## 固定家庭

            | 设备 | 房间 | 类型 |
            | --- | --- | --- |

            """
            for device in home {
                out += "| \(device.name) | \(device.roomName) | `\(IntentDeviceCategory(device).rawValue)` |\n"
            }
            out += "| 回家模式 / 观影模式 / 睡眠模式 | — | 场景 |\n"
            out += "\n\n## 逐句去向\n\n| 类别 | 口令 | 去向 |\n| --- | --- | --- |\n"
            for row in rows {
                out += "| `\(row.category)` | \(row.text) | \(row.outcome.rawValue) |\n"
            }
            return out
        }
    }
}
