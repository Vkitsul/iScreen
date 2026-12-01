// LAN discovery check, run on the Mac with iScreen running on the PC:
//   swiftc -O -parse-as-library Tests/DiscoveryTest.swift Sources/iScreen/Discovery.swift Sources/iScreen/Protocol.swift -o /tmp/disc && /tmp/disc
// Prints the PCs that answered, then checks which one the client would pick.
import Foundation

@main
enum DiscoveryTest {
    static func main() {
        let start = Date()
        let found = Discovery.find()
        print("\(found.count) PC(s) answered in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        for pc in found { print("  \(pc.name) at \(pc.address) (protocol v\(pc.version))") }

        let pc = FoundPC(address: "192.168.1.59", name: "CASA-PC", version: Proto.version)
        let other = FoundPC(address: "192.168.1.70", name: "ALTRO-PC", version: Proto.version)
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            print((ok ? "ok    " : "FAIL  ") + what)
            if !ok { failures += 1 }
        }
        check(Discovery.choose([pc], typed: "192.168.1.57", rememberedName: "") == pc, "stale address, no name yet: the only PC")
        check(Discovery.choose([pc], typed: "192.168.1.57", rememberedName: "casa-pc") == pc, "stale address: the PC with our name")
        check(Discovery.choose([pc], typed: "", rememberedName: "") == pc, "empty field: the PC that answered")
        check(Discovery.choose([other, pc], typed: "", rememberedName: "CASA-PC") == pc, "two PCs: ours by name")
        check(Discovery.choose([other], typed: "10.0.0.5", rememberedName: "CASA-PC") == nil, "only a stranger answers: keep the typed address")
        check(Discovery.choose([other, pc], typed: "192.168.1.70", rememberedName: "CASA-PC") == other, "typed address answers: that one")
        check(Discovery.choose([], typed: "192.168.1.59", rememberedName: "CASA-PC") == nil, "nobody answers: keep the typed address")

        var addr = in_addr()
        inet_pton(AF_INET, "192.168.1.59", &addr)
        let truncated: [UInt8] = [0x83] + Array("iScreen".utf8) + [2, 0, 0x6C, 0xCD, 5] + Array("PC-π".utf8).prefix(4)
        check(Discovery.parse(truncated, from: addr) == nil, "truncated answer: ignored")
        let good: [UInt8] = [0x83] + Array("iScreen".utf8) + [2, 0, 0x6C, 0xCD, 5] + Array("PC-π".utf8)
        check(Discovery.parse(good, from: addr) == FoundPC(address: "192.168.1.59", name: "PC-π", version: 2), "answer with a UTF-8 name")
        check(Discovery.parse([0x83] + Array("iScreem".utf8) + [2, 0, 0x6C, 0xCD, 0], from: addr) == nil, "wrong magic: ignored")

        print(failures == 0 && !found.isEmpty ? "SWIFT DISCOVERY OK" : "SWIFT DISCOVERY FAILED")
        exit(failures == 0 && !found.isEmpty ? 0 : 1)
    }
}
