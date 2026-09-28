import CryptoKit
import Foundation

/// Content digests that identify an exact file snapshot (preimage checks, source revisions).
public enum ContentDigest {
    public static func sha256(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
