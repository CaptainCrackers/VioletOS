import Foundation
@main enum Test {
    static func main() throws {
        var elf = Data(repeating: 0, count: 64)
        elf.replaceSubrange(0..<6, with: [0x7f, 0x45, 0x4c, 0x46, 2, 1])
        elf[18] = 183
        try ReleasedAppDownload.validate(elf, expectedSize: 64)
        let bad: [(Data, Int)] = [(Data("VBDL1".utf8),5),(Data("#!/usr/bin/python".utf8),17),(elf,63),(elf,0),(elf,33 << 20)]
        for (bytes,size) in bad {
            do { try ReleasedAppDownload.validate(bytes, expectedSize:size); fatalError("Accepted invalid release") }
            catch is ReleasedAppDownload.Failure {}
        }
        elf[18] = 62
        do { try ReleasedAppDownload.validate(elf, expectedSize:64); fatalError("Accepted x86 ELF") }
        catch is ReleasedAppDownload.Failure {}
        print("ReleasedAppDownloadHost: ALL PASSED")
    }
}
