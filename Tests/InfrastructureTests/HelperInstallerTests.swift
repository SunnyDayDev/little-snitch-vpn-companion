import Foundation
import Testing

@Suite("Файлы helper")
struct HelperInstallerTests {
    @Test("Отсутствие plist и программы проверяется независимо")
    func missingBundleFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("Contents/Library/LaunchDaemons/dev.sunnyday.lsvpncompanion.helper.plist")
        let binary = root.appendingPathComponent("Contents/MacOS/dev.sunnyday.lsvpncompanion.helper")
        for file in [plist, binary] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        try Data().write(to: plist)
        #expect(HelperInstaller.missingBundleFiles(in: root))
        try Data().write(to: binary)
        #expect(!HelperInstaller.missingBundleFiles(in: root))
        try FileManager.default.removeItem(at: plist)
        #expect(HelperInstaller.missingBundleFiles(in: root))
    }
}
