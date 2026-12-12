import Foundation

/// Loads a bundled JSON document (`Resources/<name>.json`) copied from `Shared/<name>.json`.
///
/// Resolved through runtime bundle paths only: a compile-time `#filePath` fallback would embed the
/// build machine's checkout path into the release binary, which `scripts/build_app.sh` rejects (#275).
enum BundledResourceData {
    static func load(named name: String, withExtension ext: String = "json") -> Data? {
        let filename = "\(name).\(ext)"
        #if !os(macOS)
        var moduleURLs: [URL] = []
        if let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Resources") {
            moduleURLs.append(url)
        }
        if let url = Bundle.module.url(forResource: name, withExtension: ext) {
            moduleURLs.append(url)
        }
        if let root = Bundle.module.resourceURL {
            moduleURLs.append(root.appendingPathComponent("Resources/\(filename)"))
            moduleURLs.append(root.appendingPathComponent(filename))
        }
        if let data = firstNonEmptyData(in: moduleURLs) { return data }
        #endif
        return firstNonEmptyData(in: candidates(for: filename, in: L10n.translationSearchBases))
    }

    /// Candidate locations in search order. Lazy on purpose: naming a base's resource bundles lists
    /// that directory, and the bases climb to `/Applications` and above. The packaged app finds the
    /// file in its first base, so building the whole list up front spent about 7 ms per document.
    static func candidates(
        for filename: String,
        in bases: some Sequence<URL>,
        bundleNames: @escaping (URL) -> [String] = L10n.resourceDirectoryNames(in:)
    ) -> some Sequence<URL> {
        bases.lazy.flatMap { base in
            [base.appendingPathComponent("Resources/\(filename)"), base.appendingPathComponent(filename)]
                + bundleNames(base).flatMap { name in
                    let bundle = base.appendingPathComponent(name)
                    return [
                        bundle.appendingPathComponent("Resources/\(filename)"),
                        bundle.appendingPathComponent("Contents/Resources/Resources/\(filename)"),
                        bundle.appendingPathComponent("Contents/Resources/\(filename)"),
                        bundle.appendingPathComponent(filename),
                    ]
                }
        }
    }

    static func firstNonEmptyData(in urls: some Sequence<URL>) -> Data? {
        for url in urls {
            if let data = try? Data(contentsOf: url), !data.isEmpty { return data }
        }
        return nil
    }
}
