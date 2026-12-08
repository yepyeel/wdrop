import Core
import Foundation
import Testing

struct ContentFingerprintTests {
    /// CB-05：共享算法必须保留历史记录的编码，不能因移动代码而让已有指纹全部失效。
    @Test func preservesExistingClipboardFingerprintEncoding() {
        #expect(
            ContentFingerprint.hash(filePaths: ["/Documents/alpha.txt", "/Documents/beta.txt"])
                == "57bb14e68968e65dcce4daff596d575108dc9911961913d6b549f2619b71461f")
        #expect(
            ContentFingerprint.hash([.init(itemIndex: 0, type: "public.utf8-plain-text", data: Data("hello".utf8))])
                == "539adcd0b42dce6ff6dd76d7ee11948ae553eaf4ab265ed05a4f6e4c3bdb03c3")
    }
}
