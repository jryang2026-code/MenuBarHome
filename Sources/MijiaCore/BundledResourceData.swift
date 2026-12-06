import Foundation

/// Loads a bundled JSON document (`Resources/<name>.json`) copied from `Shared/<name>.json`.
///
/// Resolved through runtime bundle paths only: a compile-time `#filePath` fallback would embed the
/// build machine's checkout path into the release binary, which `scripts/build_app.sh` rejects (#275).
enum BundledResourceData {
    static func load(named name: String, withExtension ext: String = "json") -> Data? {
        let filename = "\(name).\(ext)"
        var urls: [URL] = []
        #if !os(macOS)
        if let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Resources") {
            urls.append(url)
        }
        if let url = Bundle.module.url(forResource: name, withExtension: ext) {
            urls.append(url)
        }
        if let root = Bundle.module.resourceURL {
            urls.append(root.appendingPathComponent("Resources/\(filename)"))
            urls.append(root.appendingPathComponent(filename))
        }
        #endif
        for base in L10n.translationSearchBases {
            urls.append(base.appendingPathComponent("Resources/\(filename)"))
            urls.append(base.appendingPathComponent(filename))
            for dirName in L10n.resourceDirectoryNames(in: base) {
                let bundle = base.appendingPathComponent(dirName)
                urls.append(bundle.appendingPathComponent("Resources/\(filename)"))
                urls.append(bundle.appendingPathComponent("Contents/Resources/Resources/\(filename)"))
                urls.append(bundle.appendingPathComponent("Contents/Resources/\(filename)"))
                urls.append(bundle.appendingPathComponent(filename))
            }
        }
        for url in urls {
            if let data = try? Data(contentsOf: url), !data.isEmpty { return data }
        }
        return nil
    }
}
