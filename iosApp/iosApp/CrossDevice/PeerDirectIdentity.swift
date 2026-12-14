import CryptoKit
import Foundation
import Security

// MARK: - §1 & §2 Peer Direct Identity DTO

struct PeerDirectIdentityInfo: Codable, Equatable, Hashable, Sendable {
    var v: Int
    var spkiSha256: String

    static let supportedVersion = 1

    var isValid: Bool {
        v == Self.supportedVersion && Self.isValidSpkiSha256(spkiSha256)
    }

    static func isValidSpkiSha256(_ value: String) -> Bool {
        guard value.count == 44, value.last == "=" else { return false }
        for scalar in value.unicodeScalars.dropLast() {
            let v = scalar.value
            let ok = (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 43 || v == 47
            if !ok { return false }
        }
        guard let decoded = Data(base64Encoded: value), decoded.count == 32 else { return false }
        return decoded.base64EncodedString() == value
    }
}

// MARK: - §2 Trust Domain & Peer Records

struct PeerDirectTrustDomain: Codable, Equatable, Hashable, Sendable {
    let cloudInstanceId: String
    let selfDeviceId: String

    var storageKeySuffix: String {
        let raw = "\(cloudInstanceId):\(selfDeviceId)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.compactMap { String(format: "%02x", $0) }.joined()
    }
}

struct PeerDirectTrustedPeer: Codable, Equatable, Hashable, Sendable {
    var deviceId: String
    var name: String
    var platform: String
    var spkiSha256: String
    var tools: [String]
    var consent: [String: Bool]
    var toolSpecs: [CrossDeviceToolSpec]?
    var updatedAtMs: Int64
}

// MARK: - §2 Minimal DER & Self-Signed P-256 X.509 Certificate Builder / Parser

enum PeerDirectX509Error: Error, Equatable, Sendable {
    case keyGenerationFailed
    case invalidPublicKey
    case signingFailed
    case certificateCreationFailed
    case invalidDER
    case certificateExpired
    case certificateNotYetValid
    case selfSignatureInvalid
    case unsupportedKeyAlgorithm
    case untrustedPeer
}

enum PeerDirectCrypto {
    /// Exact DER prefix of EC P-256 SubjectPublicKeyInfo (26 bytes), matching `MacGatewayPinningDelegate.p256SPKIPrefix`.
    static let p256SPKIPrefix: [UInt8] = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ]

    static let handshakeDomainSeparator = Data("amber-peer/1".utf8) + Data([0x00])

    /// §2 SPKI SHA-256 fingerprint for a P-256 public key (RFC 4648 standard Base64 with padding).
    static func spkiFingerprint(publicKey: P256.Signing.PublicKey) -> String {
        let spki = Data(p256SPKIPrefix) + publicKey.x963Representation
        return Data(SHA256.hash(data: spki)).base64EncodedString()
    }

    static func spkiFingerprint(certificate: SecCertificate) -> String? {
        MacGatewayPinningDelegate.spkiFingerprint(of: certificate)
    }

    /// §2 Exact signing input: `ASCII("amber-peer/1") || 0x00 || SHA256(signerHelloRawUTF8) || SHA256(peerHelloRawUTF8)`
    static func handshakeSigningInput(signerHelloRawUTF8: Data, peerHelloRawUTF8: Data) -> Data {
        let signerHash = Data(SHA256.hash(data: signerHelloRawUTF8))
        let peerHash = Data(SHA256.hash(data: peerHelloRawUTF8))
        var out = Data(capacity: handshakeDomainSeparator.count + 64)
        out.append(handshakeDomainSeparator)
        out.append(signerHash)
        out.append(peerHash)
        return out
    }

    /// Signs §2 handshake input with ECDSA SHA-256 (hashing input once internally) -> DER sequence Base64.
    static func signHandshake(
        privateKey: P256.Signing.PrivateKey,
        signerHelloRawUTF8: Data,
        peerHelloRawUTF8: Data
    ) throws -> String {
        let input = handshakeSigningInput(signerHelloRawUTF8: signerHelloRawUTF8, peerHelloRawUTF8: peerHelloRawUTF8)
        let sig = try privateKey.signature(for: input)
        return sig.derRepresentation.base64EncodedString()
    }

    /// Verifies §2 handshake signature using the TLS peer leaf P-256 public key.
    static func verifyHandshake(
        signatureBase64: String,
        publicKey: P256.Signing.PublicKey,
        signerHelloRawUTF8: Data,
        peerHelloRawUTF8: Data
    ) -> Bool {
        guard !signatureBase64.isEmpty, signatureBase64.count <= 96,
              let sigData = Data(base64Encoded: signatureBase64),
              sigData.base64EncodedString() == signatureBase64,
              let sig = try? P256.Signing.ECDSASignature(derRepresentation: sigData) else {
            return false
        }
        let input = handshakeSigningInput(signerHelloRawUTF8: signerHelloRawUTF8, peerHelloRawUTF8: peerHelloRawUTF8)
        return publicKey.isValidSignature(sig, for: input)
    }

    /// Generates 32-byte CSPRNG nonce encoded as RFC 4648 standard Base64 (44 chars ending with '=').
    static func generateNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return Data(bytes).base64EncodedString()
    }

    // MARK: - Self-Signed X.509 v3 Certificate Generation (P-256, serverAuth + clientAuth + digitalSignature)

    static func makeSelfSignedCertificateDER(
        privateKey: P256.Signing.PrivateKey,
        commonName: String = "amber-peer",
        notBefore: Date,
        notAfter: Date
    ) throws -> Data {
        var serialBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, serialBytes.count, &serialBytes)
        serialBytes[0] = (serialBytes[0] & 0x7F) | 0x01 // positive non-zero serial

        // Version: [0] EXPLICIT INTEGER 2 (v3)
        let version = derExplicit(tag: 0xA0, content: derInteger(Data([0x02])))
        let serial = derInteger(Data(serialBytes))
        // ecdsa-with-SHA256: 1.2.840.10045.4.3.2
        let sigAlgOID: [UInt8] = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]
        let sigAlg = derSequence(Data(sigAlgOID))

        // Subject / Issuer: CN=<commonName>
        let cnOID: [UInt8] = [0x06, 0x03, 0x55, 0x04, 0x03]
        let cnValue = derUTF8String(commonName)
        let atv = derSequence(Data(cnOID) + cnValue)
        let rdn = derSet(atv)
        let name = derSequence(rdn)

        let validity = derSequence(derTime(notBefore) + derTime(notAfter))
        let spki = Data(p256SPKIPrefix) + privateKey.publicKey.x963Representation

        // Extensions:
        // 1. BasicConstraints (2.5.29.19), critical, CA:FALSE (empty SEQUENCE)
        let bcExt = derExtension(oid: [0x55, 0x1D, 0x13], critical: true, value: derSequence(Data()))
        // 2. KeyUsage (2.5.29.15), critical, digitalSignature (bit 0 = 0x80, 7 unused bits)
        let kuExt = derExtension(oid: [0x55, 0x1D, 0x0F], critical: true, value: derBitString(Data([0x80]), unusedBits: 7))
        // 3. ExtendedKeyUsage (2.5.29.37), serverAuth (1.3.6.1.5.5.7.3.1) + clientAuth (1.3.6.1.5.5.7.3.2)
        let serverAuthOID = derOID([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01])
        let clientAuthOID = derOID([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02])
        let ekuExt = derExtension(oid: [0x55, 0x1D, 0x25], critical: false, value: derSequence(serverAuthOID + clientAuthOID))

        let extensions = derExplicit(tag: 0xA3, content: derSequence(bcExt + kuExt + ekuExt))

        let tbsCertificate = derSequence(version + serial + sigAlg + name + validity + name + spki + extensions)
        let signature: P256.Signing.ECDSASignature
        do {
            signature = try privateKey.signature(for: tbsCertificate)
        } catch {
            throw PeerDirectX509Error.signingFailed
        }
        let signatureBitString = derBitString(signature.derRepresentation, unusedBits: 0)
        return derSequence(tbsCertificate + sigAlg + signatureBitString)
    }

    // MARK: - Strict Peer Leaf Certificate Verification (§2)

    struct VerifiedPeerCertificate: Sendable {
        let spkiSha256: String
        let publicKey: P256.Signing.PublicKey
        let notBefore: Date
        let notAfter: Date
    }

    /// Validates a peer's X.509 DER certificate:
    /// - Valid DER structure
    /// - Validity window (`notBefore <= now <= notAfter`)
    /// - P-256 SubjectPublicKeyInfo (exact curve & uncompressed point)
    /// - Valid self-signature over TBSCertificate with its own P-256 public key
    static func verifySelfSignedP256Certificate(der: Data, now: Date = Date()) throws -> VerifiedPeerCertificate {
        var root = DERReader(data: der)
        guard let certSeq = root.readTLV(expectedTag: 0x30), root.isAtEnd else {
            throw PeerDirectX509Error.invalidDER
        }
        var certReader = DERReader(data: certSeq.value)
        guard let tbs = certReader.readTLV(expectedTag: 0x30),
              let sigAlg = certReader.readTLV(expectedTag: 0x30),
              let sigBitString = certReader.readTLV(expectedTag: 0x03),
              certReader.isAtEnd else {
            throw PeerDirectX509Error.invalidDER
        }
        // Require ecdsa-with-SHA256 (1.2.840.10045.4.3.2)
        let expectedSigAlgOID = Data([0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])
        guard sigAlg.value.starts(with: expectedSigAlgOID) else {
            throw PeerDirectX509Error.unsupportedKeyAlgorithm
        }
        guard sigBitString.value.count > 1, sigBitString.value[sigBitString.value.startIndex] == 0x00 else {
            throw PeerDirectX509Error.invalidDER
        }
        let sigDER = sigBitString.value.dropFirst()

        // Parse TBSCertificate fields
        var tbsReader = DERReader(data: tbs.raw)
        guard let tbsInner = tbsReader.readTLV(expectedTag: 0x30) else { throw PeerDirectX509Error.invalidDER }
        var fields = DERReader(data: tbsInner.value)
        // Optional version [0]
        if fields.peekTag() == 0xA0 {
            _ = fields.readTLV(expectedTag: 0xA0)
        }
        guard fields.readTLV(expectedTag: 0x02) != nil, // serial
              fields.readTLV(expectedTag: 0x30) != nil, // signature alg
              fields.readTLV(expectedTag: 0x30) != nil, // issuer
              let validity = fields.readTLV(expectedTag: 0x30),
              fields.readTLV(expectedTag: 0x30) != nil, // subject
              let spki = fields.readTLV(expectedTag: 0x30) else {
            throw PeerDirectX509Error.invalidDER
        }

        // Parse validity dates
        var valReader = DERReader(data: validity.value)
        guard let notBeforeTLV = valReader.readAnyTLV(),
              let notAfterTLV = valReader.readAnyTLV(),
              valReader.isAtEnd,
              let notBefore = parseASN1Time(tag: notBeforeTLV.tag, bytes: notBeforeTLV.value),
              let notAfter = parseASN1Time(tag: notAfterTLV.tag, bytes: notAfterTLV.value) else {
            throw PeerDirectX509Error.invalidDER
        }
        if now < notBefore { throw PeerDirectX509Error.certificateNotYetValid }
        if now > notAfter { throw PeerDirectX509Error.certificateExpired }

        // Require exact P-256 SPKI prefix + 65-byte uncompressed point
        let spkiRaw = spki.raw
        guard spkiRaw.count == p256SPKIPrefix.count + 65,
              spkiRaw.starts(with: p256SPKIPrefix) else {
            throw PeerDirectX509Error.unsupportedKeyAlgorithm
        }
        let point = Data(spkiRaw.dropFirst(p256SPKIPrefix.count))
        guard let publicKey = try? P256.Signing.PublicKey(x963Representation: point) else {
            throw PeerDirectX509Error.invalidPublicKey
        }
        // Verify self-signature over TBSCertificate DER bytes
        guard let signature = try? P256.Signing.ECDSASignature(derRepresentation: Data(sigDER)),
              publicKey.isValidSignature(signature, for: tbs.raw) else {
            throw PeerDirectX509Error.selfSignatureInvalid
        }

        let spkiSha256 = Data(SHA256.hash(data: spkiRaw)).base64EncodedString()
        return VerifiedPeerCertificate(
            spkiSha256: spkiSha256,
            publicKey: publicKey,
            notBefore: notBefore,
            notAfter: notAfter
        )
    }

    static func verifySelfSignedP256Certificate(_ certificate: SecCertificate, now: Date = Date()) throws -> VerifiedPeerCertificate {
        let der = SecCertificateCopyData(certificate) as Data
        let verified = try verifySelfSignedP256Certificate(der: der, now: now)
        if let secFp = MacGatewayPinningDelegate.spkiFingerprint(of: certificate), secFp != verified.spkiSha256 {
            throw PeerDirectX509Error.invalidPublicKey
        }
        return verified
    }

    // MARK: - DER Helpers

    private static func derLength(_ count: Int) -> Data {
        if count < 0x80 {
            return Data([UInt8(count)])
        }
        var len = count
        var bytes: [UInt8] = []
        while len > 0 {
            bytes.insert(UInt8(len & 0xFF), at: 0)
            len >>= 8
        }
        return Data([UInt8(0x80 | bytes.count)] + bytes)
    }

    private static func derTLV(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        out.append(derLength(content.count))
        out.append(content)
        return out
    }

    private static func derSequence(_ content: Data) -> Data { derTLV(tag: 0x30, content: content) }
    private static func derSet(_ content: Data) -> Data { derTLV(tag: 0x31, content: content) }
    private static func derExplicit(tag: UInt8, content: Data) -> Data { derTLV(tag: tag, content: content) }
    private static func derOID(_ encodedBytes: [UInt8]) -> Data { derTLV(tag: 0x06, content: Data(encodedBytes)) }
    private static func derUTF8String(_ text: String) -> Data { derTLV(tag: 0x0C, content: Data(text.utf8)) }
    private static func derOctetString(_ data: Data) -> Data { derTLV(tag: 0x04, content: data) }

    private static func derInteger(_ raw: Data) -> Data {
        var bytes = [UInt8](raw)
        while bytes.count > 1 && bytes[0] == 0x00 && (bytes[1] & 0x80) == 0 {
            bytes.removeFirst()
        }
        if let first = bytes.first, (first & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        return derTLV(tag: 0x02, content: Data(bytes))
    }

    private static func derBitString(_ data: Data, unusedBits: UInt8) -> Data {
        var content = Data([unusedBits])
        content.append(data)
        return derTLV(tag: 0x03, content: content)
    }

    private static func derExtension(oid: [UInt8], critical: Bool, value: Data) -> Data {
        var body = derOID(oid)
        if critical {
            body.append(Data([0x01, 0x01, 0xFF]))
        }
        body.append(derOctetString(value))
        return derSequence(body)
    }

    private static func derTime(_ date: Date) -> Data {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents(in: TimeZone(secondsFromGMT: 0)!, from: date)
        let year = comps.year ?? 2026
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let second = comps.second ?? 0
        if year >= 1950 && year <= 2049 {
            let yy = year % 100
            let s = String(format: "%02d%02d%02d%02d%02d%02dZ", yy, month, day, hour, minute, second)
            return derTLV(tag: 0x17, content: Data(s.utf8))
        } else {
            let s = String(format: "%04d%02d%02d%02d%02d%02dZ", year, month, day, hour, minute, second)
            return derTLV(tag: 0x18, content: Data(s.utf8))
        }
    }

    private static func parseASN1Time(tag: UInt8, bytes: Data) -> Date? {
        guard let str = String(data: bytes, encoding: .ascii), str.hasSuffix("Z") else { return nil }
        let digits = String(str.dropLast())
        let year: Int
        let rest: Substring
        if tag == 0x17, digits.count == 12, let yy = Int(digits.prefix(2)) {
            year = yy >= 50 ? (1900 + yy) : (2000 + yy)
            rest = digits.dropFirst(2)
        } else if tag == 0x18, digits.count == 14, let yyyy = Int(digits.prefix(4)) {
            year = yyyy
            rest = digits.dropFirst(4)
        } else {
            return nil
        }
        let s = String(rest)
        guard s.count == 10,
              let month = Int(s.prefix(2)),
              let day = Int(s.dropFirst(2).prefix(2)),
              let hour = Int(s.dropFirst(4).prefix(2)),
              let minute = Int(s.dropFirst(6).prefix(2)),
              let second = Int(s.dropFirst(8).prefix(2)) else { return nil }
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return comps.date
    }

    private struct DERReader {
        let data: Data
        var index: Data.Index

        init(data: Data) {
            self.data = data
            self.index = data.startIndex
        }

        var isAtEnd: Bool { index >= data.endIndex }

        func peekTag() -> UInt8? {
            guard index < data.endIndex else { return nil }
            return data[index]
        }

        mutating func readTLV(expectedTag: UInt8) -> (tag: UInt8, value: Data, raw: Data)? {
            guard peekTag() == expectedTag else { return nil }
            return readAnyTLV()
        }

        mutating func readAnyTLV() -> (tag: UInt8, value: Data, raw: Data)? {
            guard index < data.endIndex else { return nil }
            let start = index
            let tag = data[index]
            index = data.index(after: index)
            guard index < data.endIndex else { return nil }
            let firstLen = data[index]
            index = data.index(after: index)
            let length: Int
            if firstLen < 0x80 {
                length = Int(firstLen)
            } else {
                let countBytes = Int(firstLen & 0x7F)
                guard countBytes > 0 && countBytes <= 4 else { return nil }
                var acc = 0
                for _ in 0..<countBytes {
                    guard index < data.endIndex else { return nil }
                    acc = (acc << 8) | Int(data[index])
                    index = data.index(after: index)
                }
                length = acc
            }
            guard let end = data.index(index, offsetBy: length, limitedBy: data.endIndex) else {
                return nil
            }
            let value = Data(data[index..<end])
            let raw = Data(data[start..<end])
            index = end
            return (tag, value, raw)
        }
    }
}

// MARK: - §2 Local Device Identity (Keychain ThisDeviceOnly + Auto-Renewing Self-Signed Cert)

struct PeerDirectLocalIdentity: Sendable {
    let domain: PeerDirectTrustDomain
    let privateKey: P256.Signing.PrivateKey
    let certificateDER: Data
    let spkiSha256: String
    let notAfter: Date

    var identityInfo: PeerDirectIdentityInfo {
        PeerDirectIdentityInfo(v: PeerDirectIdentityInfo.supportedVersion, spkiSha256: spkiSha256)
    }

    var secCertificate: SecCertificate? {
        SecCertificateCreateWithData(nil, certificateDER as CFData)
    }

    /// Exports a `SecIdentity` suitable for `NWProtocolTLS.Options` (`sec_protocol_options_set_local_identity`).
    /// Uses Keychain ThisDeviceOnly scoped by domain so the private key never leaves the device.
    func makeSecIdentity(keychainService: String = "app.amber.ios.peerDirect.tls") -> SecIdentity? {
        guard let cert = secCertificate else { return nil }
        let label = "\(keychainService).\(domain.storageKeySuffix)"
        let rawKeyData = privateKey.x963Representation // 0x04 || X || Y || K
        let keyAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
        ]
        guard let secKey = SecKeyCreateWithData(rawKeyData as CFData, keyAttrs as CFDictionary, nil) else {
            return nil
        }

        // Remove any prior temporary TLS entries for this domain label before storing matching key+cert pair.
        let deleteKeyQuery: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationLabel as String: Data(label.utf8),
        ]
        SecItemDelete(deleteKeyQuery as CFDictionary)
        let deleteCertQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label,
        ]
        SecItemDelete(deleteCertQuery as CFDictionary)

        let addKeyQuery: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecValueRef as String: secKey,
            kSecAttrApplicationLabel as String: Data(label.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let keyStatus = SecItemAdd(addKeyQuery as CFDictionary, nil)
        guard keyStatus == errSecSuccess || keyStatus == errSecDuplicateItem else { return nil }

        let addCertQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: cert,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let certStatus = SecItemAdd(addCertQuery as CFDictionary, nil)
        guard certStatus == errSecSuccess || certStatus == errSecDuplicateItem else { return nil }

        let identityQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: label,
            kSecReturnRef as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(identityQuery as CFDictionary, &result) == errSecSuccess,
              let item = result else {
            return nil
        }
        return (item as! SecIdentity)
    }

    static func ephemeralForTesting(
        domain: PeerDirectTrustDomain,
        privateKey: P256.Signing.PrivateKey = P256.Signing.PrivateKey(),
        now: Date = Date()
    ) throws -> PeerDirectLocalIdentity {
        let notBefore = now.addingTimeInterval(-300)
        let notAfter = now.addingTimeInterval(365 * 86_400)
        let der = try PeerDirectCrypto.makeSelfSignedCertificateDER(
            privateKey: privateKey,
            notBefore: notBefore,
            notAfter: notAfter
        )
        let fp = PeerDirectCrypto.spkiFingerprint(publicKey: privateKey.publicKey)
        return PeerDirectLocalIdentity(
            domain: domain,
            privateKey: privateKey,
            certificateDER: der,
            spkiSha256: fp,
            notAfter: notAfter
        )
    }
}

final class PeerDirectIdentityStore: @unchecked Sendable {
    private static let keyService = "app.amber.ios.peerDirect.identityKey"
    private static let certService = "app.amber.ios.peerDirect.identityCert"
    private static let tlsService = "app.amber.ios.peerDirect.tls"
    private static let renewalLeadSeconds: TimeInterval = 30 * 86_400
    private static let certLifetimeSeconds: TimeInterval = 365 * 86_400

    private let lock = NSLock()
    private let inMemoryOnly: Bool
    private let nowProvider: @Sendable () -> Date
    private var memoryKeys: [String: Data] = [:]
    private var memoryCerts: [String: Data] = [:]

    init(inMemoryOnly: Bool = false, nowProvider: @escaping @Sendable () -> Date = { Date() }) {
        self.inMemoryOnly = inMemoryOnly
        self.nowProvider = nowProvider
    }

    func loadOrCreateIdentity(for domain: PeerDirectTrustDomain) throws -> PeerDirectLocalIdentity {
        lock.lock()
        defer { lock.unlock() }

        let account = domain.storageKeySuffix
        let now = nowProvider()

        let privateKey: P256.Signing.PrivateKey
        if let existingKeyData = readSecret(service: Self.keyService, account: account),
           let loaded = try? P256.Signing.PrivateKey(rawRepresentation: existingKeyData) {
            privateKey = loaded
        } else {
            let created = P256.Signing.PrivateKey()
            writeSecret(created.rawRepresentation, service: Self.keyService, account: account)
            privateKey = created
        }

        let spkiSha256 = PeerDirectCrypto.spkiFingerprint(publicKey: privateKey.publicKey)

        if let existingCert = readSecret(service: Self.certService, account: account),
           let verified = try? PeerDirectCrypto.verifySelfSignedP256Certificate(der: existingCert, now: now),
           verified.spkiSha256 == spkiSha256,
           verified.notAfter.timeIntervalSince(now) > Self.renewalLeadSeconds {
            return PeerDirectLocalIdentity(
                domain: domain,
                privateKey: privateKey,
                certificateDER: existingCert,
                spkiSha256: spkiSha256,
                notAfter: verified.notAfter
            )
        }

        // Renew certificate using the SAME private key so SPKI fingerprint never changes.
        let notBefore = now.addingTimeInterval(-300)
        let notAfter = now.addingTimeInterval(Self.certLifetimeSeconds)
        let renewedDER = try PeerDirectCrypto.makeSelfSignedCertificateDER(
            privateKey: privateKey,
            notBefore: notBefore,
            notAfter: notAfter
        )
        writeSecret(renewedDER, service: Self.certService, account: account)
        return PeerDirectLocalIdentity(
            domain: domain,
            privateKey: privateKey,
            certificateDER: renewedDER,
            spkiSha256: spkiSha256,
            notAfter: notAfter
        )
    }

    func deleteIdentity(for domain: PeerDirectTrustDomain) {
        lock.lock()
        defer { lock.unlock() }
        let account = domain.storageKeySuffix
        deleteSecret(service: Self.keyService, account: account)
        deleteSecret(service: Self.certService, account: account)
        if !inMemoryOnly {
            let label = "\(Self.tlsService).\(account)"
            SecItemDelete([kSecClass as String: kSecClassKey, kSecAttrApplicationLabel as String: Data(label.utf8)] as CFDictionary)
            SecItemDelete([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: label] as CFDictionary)
        }
    }

    private func readSecret(service: String, account: String) -> Data? {
        if inMemoryOnly {
            return service == Self.keyService ? memoryKeys[account] : memoryCerts[account]
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private func writeSecret(_ data: Data, service: String, account: String) {
        if inMemoryOnly {
            if service == Self.keyService { memoryKeys[account] = data }
            else { memoryCerts[account] = data }
            return
        }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    private func deleteSecret(service: String, account: String) {
        if inMemoryOnly {
            memoryKeys.removeValue(forKey: account)
            memoryCerts.removeValue(forKey: account)
            return
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - §2 Nonce Replay Cache (10 minutes per peer)

final class PeerDirectNonceReplayCache: @unchecked Sendable {
    static let retentionMs: Int64 = 10 * 60 * 1_000

    private let lock = NSLock()
    private var seenByPeer: [String: [String: Int64]] = [:]

    /// Records `nonce` for `peerKey` if unseen within the last 10 minutes. Returns `false` on replay.
    func consume(peerKey: String, nonce: String, nowMs: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var map = seenByPeer[peerKey] ?? [:]
        map = map.filter { nowMs - $0.value < Self.retentionMs }
        if map[nonce] != nil {
            seenByPeer[peerKey] = map
            return false
        }
        map[nonce] = nowMs
        if map.count > 512 {
            let sorted = map.sorted { $0.value > $1.value }.prefix(512)
            map = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
        }
        seenByPeer[peerKey] = map
        return true
    }

    func clear(peerKey: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let peerKey {
            seenByPeer.removeValue(forKey: peerKey)
        } else {
            seenByPeer.removeAll()
        }
    }
}

// MARK: - §2 Isolated Trust Store per (Cloud Instance, Self DeviceId)

final class PeerDirectTrustStore: @unchecked Sendable {
    struct SyncOutcome: Equatable, Sendable {
        let accepted: Bool
        let removedPeerIds: Set<String>
        let trustedPeers: [PeerDirectTrustedPeer]
    }

    private let lock = NSLock()
    private let defaults: UserDefaults?
    private var cache: [String: [PeerDirectTrustedPeer]] = [:]

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
    }

    private func storageKey(for domain: PeerDirectTrustDomain) -> String {
        "amber.peerDirect.trust.\(domain.storageKeySuffix).v1"
    }

    func trustedPeers(for domain: PeerDirectTrustDomain) -> [PeerDirectTrustedPeer] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked(domain: domain)
    }

    func peer(forDeviceId deviceId: String, in domain: PeerDirectTrustDomain) -> PeerDirectTrustedPeer? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked(domain: domain).first { $0.deviceId == deviceId }
    }

    func peer(forSpkiSha256 pin: String, in domain: PeerDirectTrustDomain) -> PeerDirectTrustedPeer? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked(domain: domain).first { $0.spkiSha256 == pin }
    }

    /// Atomically replaces the domain trust table ONLY on an authoritative Cloud full-list response
    /// (`X-Amber-Peer-Direct: 1`), validating self pin match, non-empty unique IDs, and 1-to-1 pin uniqueness.
    func replaceFromAuthoritativeCloudSync(
        domain: PeerDirectTrustDomain,
        selfSpkiSha256: String,
        snapshots: [IOSPairedDeviceCapabilitiesSnapshot],
        peerDirectHeaderPresent: Bool
    ) -> SyncOutcome {
        lock.lock()
        defer { lock.unlock() }

        let existing = loadLocked(domain: domain)
        guard peerDirectHeaderPresent else {
            // §1.2 & §2: Legacy servers without X-Amber-Peer-Direct: 1 MUST NOT cause trust deletion.
            return SyncOutcome(accepted: false, removedPeerIds: [], trustedPeers: existing)
        }

        var seenIds = Set<String>()
        var seenPins = Set<String>()
        var selfMatched = false
        var nextPeers: [PeerDirectTrustedPeer] = []

        for snap in snapshots {
            let trimmedId = snap.deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedId.isEmpty, seenIds.insert(trimmedId).inserted else {
                return SyncOutcome(accepted: false, removedPeerIds: [], trustedPeers: existing)
            }
            if let pd = snap.peerDirect {
                guard pd.isValid, seenPins.insert(pd.spkiSha256).inserted else {
                    return SyncOutcome(accepted: false, removedPeerIds: [], trustedPeers: existing)
                }
                if trimmedId == domain.selfDeviceId {
                    guard pd.spkiSha256 == selfSpkiSha256 else {
                        return SyncOutcome(accepted: false, removedPeerIds: [], trustedPeers: existing)
                    }
                    selfMatched = true
                } else {
                    nextPeers.append(
                        PeerDirectTrustedPeer(
                            deviceId: trimmedId,
                            name: snap.deviceName,
                            platform: snap.platform,
                            spkiSha256: pd.spkiSha256,
                            tools: snap.tools,
                            consent: snap.consent,
                            toolSpecs: snap.toolSpecs,
                            updatedAtMs: snap.updatedAtMs
                        )
                    )
                }
            } else if trimmedId == domain.selfDeviceId {
                // Self present without peerDirect yet: reject trust replacement until self pin is registered.
                return SyncOutcome(accepted: false, removedPeerIds: [], trustedPeers: existing)
            }
        }

        guard selfMatched else {
            return SyncOutcome(accepted: false, removedPeerIds: [], trustedPeers: existing)
        }

        let oldIds = Set(existing.map(\.deviceId))
        let newIds = Set(nextPeers.map(\.deviceId))
        let removed = oldIds.subtracting(newIds)
        // Also detect pin rotation on an existing deviceId so live connections get torn down.
        let oldPinById = Dictionary(uniqueKeysWithValues: existing.map { ($0.deviceId, $0.spkiSha256) })
        let pinChanged = Set(nextPeers.compactMap { peer in
            oldPinById[peer.deviceId].flatMap { $0 != peer.spkiSha256 ? peer.deviceId : nil }
        })

        saveLocked(nextPeers, domain: domain)
        return SyncOutcome(
            accepted: true,
            removedPeerIds: removed.union(pinChanged),
            trustedPeers: nextPeers
        )
    }

    func setPeersForTesting(_ peers: [PeerDirectTrustedPeer], domain: PeerDirectTrustDomain) {
        lock.lock()
        defer { lock.unlock() }
        saveLocked(peers, domain: domain)
    }

    func clearDomain(_ domain: PeerDirectTrustDomain) {
        lock.lock()
        defer { lock.unlock() }
        let key = storageKey(for: domain)
        cache.removeValue(forKey: key)
        defaults?.removeObject(forKey: key)
    }

    private func loadLocked(domain: PeerDirectTrustDomain) -> [PeerDirectTrustedPeer] {
        let key = storageKey(for: domain)
        if let cached = cache[key] { return cached }
        guard let data = defaults?.data(forKey: key),
              let decoded = try? JSONDecoder().decode([PeerDirectTrustedPeer].self, from: data) else {
            return []
        }
        cache[key] = decoded
        return decoded
    }

    private func saveLocked(_ peers: [PeerDirectTrustedPeer], domain: PeerDirectTrustDomain) {
        let key = storageKey(for: domain)
        cache[key] = peers
        if let data = try? JSONEncoder().encode(peers) {
            defaults?.set(data, forKey: key)
        }
    }
}
