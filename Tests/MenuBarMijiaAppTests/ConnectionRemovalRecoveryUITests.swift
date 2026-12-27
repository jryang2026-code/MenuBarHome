import Darwin
import Foundation
import Testing
@testable import MenuBarMijiaApp
@testable import MijiaCore

@MainActor
@Suite("Connection removal quarantine recovery UI guidance", .timeLimit(.minutes(1)))
struct ConnectionRemovalRecoveryUITests {
    @Test("Guidance distinguishes F_FULLFSYNC-unsupported volumes from transient/verification failures in zhHans and en")
    func guidanceDistinguishesFailureKinds() {
        let fullFsyncDefault = ConnectionRemovalQuarantineFailure(
            kind: .fullFsyncUnsupported,
            directoryPath: "/Volumes/NetworkHome/Application Support/MenuBarMijia-ConnectionRemovalQuarantine",
            errorCode: ENOTSUP,
            usedAlternateDirectory: false
        )
        let fullFsyncAlternate = ConnectionRemovalQuarantineFailure(
            kind: .fullFsyncUnsupported,
            directoryPath: "/Volumes/ExternalExFAT/MenuBarMijia-ConnectionRemovalQuarantine",
            errorCode: ENOTSUP,
            usedAlternateDirectory: true
        )
        let transient = ConnectionRemovalQuarantineFailure(
            kind: .transientOrVerificationFailed,
            directoryPath: "/tmp/quarantine",
            errorCode: EIO,
            usedAlternateDirectory: false
        )

        L10n.$overrideLanguage.withValue(.zhHans) {
            let copyDefault = CorruptRemovalRecoveryGuidance.resolve(failure: fullFsyncDefault)
            let copyAlt = CorruptRemovalRecoveryGuidance.resolve(failure: fullFsyncAlternate)
            let copyTransient = CorruptRemovalRecoveryGuidance.resolve(failure: transient)

            #expect(copyDefault.title.contains("无法安全保存数据"))
            #expect(!copyDefault.title.contains("F_FULLFSYNC"))
            #expect(copyDefault.detail.contains("NetworkHome"))
            #expect(copyDefault.detail.contains("换到 Mac 内置磁盘上的文件夹再试"))
            #expect(copyDefault.steps.count == 1)
            #expect(copyDefault.actions.primaryRetryTitle == "重试原位置")
            #expect(copyDefault.actions.showsChooseAlternateFolderButton)
            #expect(copyDefault.actions.chooseAlternateFolderTitle == "选择本地文件夹并重试…")

            #expect(copyAlt.title.contains("所选文件夹"))
            #expect(copyAlt.detail.contains("ExternalExFAT"))

            #expect(copyTransient.title != copyDefault.title)
            #expect(!copyTransient.title.contains("无法安全保存数据"))
            #expect(copyTransient.detail.contains("校验"))
            #expect(copyTransient.actions.primaryRetryTitle == "重试放弃记录")
            #expect(copyTransient.actions.showsChooseAlternateFolderButton)
        }

        L10n.$overrideLanguage.withValue(.en) {
            let copyDefault = CorruptRemovalRecoveryGuidance.resolve(failure: fullFsyncDefault)
            let copyAlt = CorruptRemovalRecoveryGuidance.resolve(failure: fullFsyncAlternate)
            let copyTransient = CorruptRemovalRecoveryGuidance.resolve(failure: transient)

            #expect(copyDefault.title.contains("cannot save data safely"))
            #expect(copyDefault.detail.contains("NetworkHome"))
            #expect(copyDefault.actions.primaryRetryTitle == "Retry Default Location")
            #expect(copyDefault.actions.chooseAlternateFolderTitle == "Choose Local Folder & Retry…")

            #expect(copyAlt.title.contains("selected folder"))
            #expect(copyTransient.title != copyDefault.title)
            #expect(copyTransient.detail.contains("verifying"))
            #expect(copyTransient.actions.primaryRetryTitle == "Retry Discard")
        }
    }
}
