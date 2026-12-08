import Foundation

// MARK: - SHA-1 (нужен для ONVIF PasswordDigest)

func testSHA1() {
    func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    t.equal(hex(SHA1.hash(Data())), "da39a3ee5e6b4b0d3255bfef95601890afd80709", "SHA1 пустой строки")
    t.equal(hex(SHA1.hash(Data("abc".utf8))), "a9993e364706816aba3e25717850c26c9cd0d89d", "SHA1 «abc»")
    t.equal(
        hex(SHA1.hash(Data("The quick brown fox jumps over the lazy dog".utf8))),
        "2fd4e1c67a2d28fced849ee1bb76e7391b93eb12",
        "SHA1 панграммы"
    )
    // 55/56/64 байта — границы блока дополнения.
    t.equal(
        hex(SHA1.hash(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))),
        "84983e441c3bd26ebaae4aa1f95129e5e54670f1",
        "SHA1 56 байт"
    )
    t.equal(
        hex(SHA1.hash(Data(repeating: UInt8(ascii: "a"), count: 1_000_000))),
        "34aa973cd4c4daa4f61eeb2bdbad27316534016f",
        "SHA1 миллиона «a»"
    )
}
