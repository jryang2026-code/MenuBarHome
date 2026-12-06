import Foundation

/// Read-only MIoT spec used when the released instance cannot be loaded (#185).
/// The canonical table is `Shared/fallbackSpecs.json` (shipped byte-identically in `Resources/fallbackSpecs.json`).
public enum MiotFallbackSpec {
    public static func infer(model: String, name: String) -> MiotDeviceSpec {
        let model = model.lowercased()
        let name = name.lowercased()
        let table = Table.current
        for rule in table.rules where matches(rule, model: model, name: name) {
            return rule.spec
        }
        return table.fallback.spec
    }

    /// The guessed spec for a model the table knows, or nil when it has no rule (#26).
    static func spec(for model: String) -> MiotDeviceSpec? {
        let model = model.lowercased()
        for rule in Table.current.rules where matches(rule, model: model, name: "") {
            return rule.spec
        }
        return nil
    }

    private static func matches(_ rule: Document.Rule, model: String, name: String) -> Bool {
        let matchesModel = rule.modelAny?.contains { model.contains($0) } ?? false
        let matchesSuffix = rule.modelSuffix?.contains { model.hasSuffix($0) } ?? false
        let matchesName = !name.isEmpty && (rule.nameAny?.contains { name.contains($0) } ?? false)
        return matchesModel || matchesSuffix || matchesName
    }

    /// Bytes of the bundled table, so a test can prove it matches `Shared/fallbackSpecs.json`.
    static func bundledData() -> Data? {
        BundledResourceData.load(named: "fallbackSpecs")
    }

    private struct Document: Decodable {
        struct Rule: Decodable {
            var modelAny: [String]?
            var modelSuffix: [String]?
            var nameAny: [String]?
            var spec: MiotDeviceSpec
        }

        struct Fallback: Decodable {
            var spec: MiotDeviceSpec
        }

        var rules: [Rule]
        var fallback: Fallback
    }

    private enum Table {
        static let current: Document = load()

        static func load() -> Document {
            if let data = MiotFallbackSpec.bundledData(),
               let document = try? JSONDecoder().decode(Document.self, from: data) {
                return document
            }
            return Document(rules: [], fallback: Document.Fallback(spec: outlet))
        }

        static let outlet = MiotDeviceSpec(
            type: "urn:miot-spec-v2:device:outlet:0000A002:fallback:1",
            services: [
                MiotService(
                    iid: 2,
                    type: "urn:miot-spec-v2:service:switch:0000780C:fallback:1",
                    properties: [
                        MiotProperty(iid: 1, type: "urn:miot-spec-v2:property:on:00000006:fallback:1", format: "bool", access: ["read"])
                    ]
                )
            ]
        )
    }
}
