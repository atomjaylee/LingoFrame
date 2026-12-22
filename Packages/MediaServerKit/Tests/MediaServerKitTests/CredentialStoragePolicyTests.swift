import Foundation
import Security
import Testing
@testable import MediaServerKit

@Test func localBuildsKeepPrivateCredentialsAcrossBuildConfigurations() {
    let adHoc = SecCodeSignatureFlags.adhoc.rawValue
    #expect(CredentialStoragePolicy.usesPrivateFiles(isDebugBuild: true, signingFlags: adHoc))
    #expect(CredentialStoragePolicy.usesPrivateFiles(isDebugBuild: false, signingFlags: adHoc))
    #expect(CredentialStoragePolicy.usesPrivateFiles(isDebugBuild: false, signingFlags: adHoc | 0x10000))
}

@Test func distributionBuildsKeepUsingKeychain() {
    #expect(!CredentialStoragePolicy.usesPrivateFiles(isDebugBuild: false, signingFlags: 0))
    #expect(!CredentialStoragePolicy.usesPrivateFiles(isDebugBuild: false, signingFlags: 0x10000))
}

@Test func unknownReleaseSignatureDoesNotFallBackToFiles() {
    #expect(!CredentialStoragePolicy.usesPrivateFiles(isDebugBuild: false, signingFlags: nil))
}

@Test func debugBuildsRetainTheirExistingCredentialLocation() {
    #expect(CredentialStoragePolicy.usesPrivateFiles(isDebugBuild: true, signingFlags: nil))
    #expect(CredentialStoragePolicy.usesPrivateFiles(isDebugBuild: true, signingFlags: 0))
}

@Test func localOnlyStoresSurviveRebuildAndStayEmptyAfterLogout() throws {
    let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let accounts = ["one", "two"].map {
        EmbyAccount(serverURL: URL(string: "https://\($0).test")!, serverID: nil, serverName: nil,
                    userID: $0, userName: $0, accessToken: "test")
    }
    let release = CredentialStoragePolicy.stores(in: support, isDebugBuild: false, localOnly: true)
    #expect(release.tmdb is FileSecretStore)
    try release.accounts.save(accounts)
    try release.tmdb.write(Data("test".utf8))

    let local = support.appendingPathComponent("LocalCredentials")
    for (url, mode) in [(local, 0o700), (local.appendingPathComponent("accounts.json"), 0o600),
                        (local.appendingPathComponent("tmdb.txt"), 0o600)] {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == mode)
    }

    let debug = CredentialStoragePolicy.stores(in: support, isDebugBuild: true, localOnly: true)
    #expect(debug.accounts.load() == accounts)
    #expect(debug.tmdb.read() == Data("test".utf8))
    let previous = CredentialStoragePolicy.stores(in: support, isDebugBuild: true, localOnly: false)
    try previous.accounts.save(accounts)
    try debug.accounts.save([])
    debug.tmdb.delete()
    let reopened = CredentialStoragePolicy.stores(in: support, isDebugBuild: false, localOnly: true)
    #expect(reopened.accounts.load().isEmpty)
    #expect(reopened.tmdb.read() == nil)
    #expect(previous.accounts.load() == accounts)
}
