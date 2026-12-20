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
        for header in ["#!/bin/python3", "#!/usr/bin/env python3"] {
            let python = Data((header + "\nimport violet\n").utf8)
            try ReleasedAppDownload.validate(python, expectedSize: python.count, python: true)
            do { try ReleasedAppDownload.validate(python, expectedSize: python.count); fatalError("Python accepted as native") }
            catch is ReleasedAppDownload.Failure {}
        }
        var manifested = Data("#!/bin/python3\nimport violet\n".utf8)
        let manifest = Data("net: https://example.org\n".utf8)
        manifested.append(manifest)
        manifested.append(contentsOf: [UInt8(manifest.count), 0])
        manifested.append(Data("VMF1".utf8))
        try ReleasedAppDownload.validate(manifested, expectedSize: manifested.count, python: true)
        manifested[manifested.count - 6] = 255
        do { try ReleasedAppDownload.validate(manifested, expectedSize: manifested.count, python: true); fatalError("Bad manifest length") }
        catch is ReleasedAppDownload.Failure {}
        for source in ["#!/bin/python3-evil\n", "#!/bin/sh\n", "<html>Oops</html>", "#!/bin/python3\n\0", "print(1)"] {
            let data = Data(source.utf8)
            do { try ReleasedAppDownload.validate(data, expectedSize: data.count, python: true); fatalError("Bad Python admitted") }
            catch is ReleasedAppDownload.Failure {}
        }
        if CommandLine.arguments.count > 1 {
            let actual = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
            try ReleasedAppDownload.validate(actual, expectedSize: actual.count, python: true)
            print("Actual Python build accepted")
        }
        print("ReleasedAppDownloadHost: ALL PASSED")
    }
}
