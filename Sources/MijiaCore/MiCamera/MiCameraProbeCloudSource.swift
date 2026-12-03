import Foundation

/// Stage 1 and 2 through the existing signed RC4 client of each signed-in account. Adds no login
/// flow and stores nothing.
public struct MiCloudCameraProbeSource: MiCameraProbeCloud {
    private let accounts: [(region: String, client: MiCloudClient)]

    public init(sessions: [MiSession]) {
        accounts = sessions.map { ($0.region.isEmpty ? "cn" : $0.region.lowercased(), MiCloudClient(session: $0)) }
    }

    public func cameras() async throws -> [MiCameraProbeCamera] {
        var cameras: [MiCameraProbeCamera] = []
        for (index, account) in accounts.enumerated() {
            let result = try await account.client.request("home/device_list", data: .object([
                "getVirtualModel": .bool(true),
                "getHuamiDevices": .number(1),
                "get_split_device": .bool(false),
                "support_smart_home": .bool(true),
            ]))
            cameras += Self.parseCameras(result, region: account.region, account: index)
        }
        return cameras
    }

    static func parseCameras(_ result: JSONValue, region: String, account: Int) -> [MiCameraProbeCamera] {
        (result["list"]?.arrayValue ?? []).compactMap { item in
            guard let did = item["did"]?.idString, let model = item["model"]?.stringValue, model.contains(".camera.") else { return nil }
            let ip = item["localip"]?.stringValue
            return MiCameraProbeCamera(
                did: did,
                name: item["name"]?.stringValue ?? model,
                model: model,
                isOnline: item["isOnline"]?.boolValue ?? false,
                localIP: ip?.isEmpty == false ? ip : nil,
                firmware: item["extra"]?["fw_version"]?.stringValue,
                region: region,
                account: account
            )
        }
    }

    public func missGetVendor(camera: MiCameraProbeCamera, appPublicKey: Data) async throws -> MissProtocol.VendorGrant {
        guard accounts.indices.contains(camera.account) else { throw MiCloudError.notLoggedIn }
        let result: JSONValue
        do {
            // `apiBaseURL` already ends in `/app`, so this is `POST /app/v2/device/miss_get_vendor`.
            result = try await accounts[camera.account].client.request("v2/device/miss_get_vendor", data: .object([
                "app_pubkey": .string(MissCrypto.encodeHex(appPublicKey)),
                "did": .string(camera.did),
                "support_vendors": .string("TUTK_CS2_MTP"),
            ]))
        } catch let error as MiCloudError {
            if Self.isNoVendorSupport(error) { throw MiCameraProbeError.noVendorSupport }
            throw error
        }
        let object = try JSONSerialization.jsonObject(with: Data(result.compactJSONString.utf8))
        return try MissProtocol.VendorGrant(result: object as? [String: Any] ?? [:])
    }

    static func isNoVendorSupport(_ error: MiCloudError) -> Bool {
        switch error {
        case .api(_, let message), .deviceError(_, let message), .badResponse(let message):
            message.lowercased().contains("no available vendor support")
        default:
            false
        }
    }
}
