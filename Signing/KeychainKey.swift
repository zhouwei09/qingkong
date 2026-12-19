import Foundation
import CryptoKit

// Keep the unlock material bound to this Mac. No developer secrets go into the app.
guard CommandLine.arguments.count == 3, SecureEnclave.isAvailable else {
    FileHandle.standardError.write(Data("Secure Enclave unavailable\n".utf8))
    exit(1)
}
let url=URL(fileURLWithPath:CommandLine.arguments[2])
let key:SecureEnclave.P256.KeyAgreement.PrivateKey
if CommandLine.arguments[1]=="init" {
    key=try SecureEnclave.P256.KeyAgreement.PrivateKey()
    try key.dataRepresentation.write(to:url,options:.withoutOverwriting)
} else {
    key=try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation:Data(contentsOf:url))
}
let secret=try key.sharedSecretFromKeyAgreement(with:key.publicKey)
let password=secret.hkdfDerivedSymmetricKey(using:SHA256.self,salt:Data("local.zhou.qingkong".utf8),sharedInfo:Data("build keychain".utf8),outputByteCount:32)
guard isatty(STDOUT_FILENO) == 0 else {exit(1)}
FileHandle.standardOutput.write(Data(password.withUnsafeBytes{$0.map{String(format:"%02x",$0)}.joined()}.utf8))
