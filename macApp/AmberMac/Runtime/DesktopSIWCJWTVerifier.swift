import CryptoKit
import Foundation
import Security

// MARK: - JWT & JWKS Verification

struct DesktopSIWCVerifiedIDToken: Equatable, Sendable {
    let subject: String
    let email: String?
    let name: String?
    let planType: String?
}

struct DesktopSIWCJWK: Codable, Equatable, Sendable {
    let kty: String
    let kid: String?
    let alg: String?
    let use: String?
    let n: String?
    let e: String?
    let crv: String?
    let x: String?
    let y: String?
}

struct DesktopSIWCJWKS: Codable, Equatable, Sendable {
    let keys: [DesktopSIWCJWK]
}

enum DesktopSIWCJWTVerifier {
    static func verify(
        idToken: String,
        expectedIssuer: String = DesktopChatGPTSIWCConstants.issuer,
        expectedClientID: String,
        expectedNonce: String?,
        jwks: DesktopSIWCJWKS,
        nowSeconds: TimeInterval = Date().timeIntervalSince1970
    ) throws -> DesktopSIWCVerifiedIDToken {
        let segments = idToken.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3 else {
            throw DesktopSIWCError.idTokenVerificationFailed("JWT 格式无效。")
        }
        guard let headerData = base64URLDecode(String(segments[0])),
              let payloadData = base64URLDecode(String(segments[1])),
              let signatureData = base64URLDecode(String(segments[2])),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            throw DesktopSIWCError.idTokenVerificationFailed("无法解码 JWT 头或载荷。")
        }

        guard let alg = header["alg"] as? String, !alg.isEmpty, alg.lowercased() != "none" else {
            throw DesktopSIWCError.idTokenVerificationFailed("不支持或缺失的签名算法（alg）。")
        }
        let kid = header["kid"] as? String
        let signingInput = Data("\(segments[0]).\(segments[1])".utf8)
        try verifySignature(signingInput: signingInput, signature: signatureData, alg: alg, kid: kid, jwks: jwks)

        // Standard OIDC claim verification
        guard let iss = payload["iss"] as? String, iss == expectedIssuer else {
            throw DesktopSIWCError.idTokenVerificationFailed("iss 发行方不匹配。")
        }
        let audiences = (payload["aud"] as? [String]) ?? (payload["aud"] as? String).map { [$0] } ?? []
        guard audiences.contains(expectedClientID),
              (audiences.count == 1 && payload["azp"] == nil) || payload["azp"] as? String == expectedClientID else {
            throw DesktopSIWCError.idTokenVerificationFailed("aud 未包含颁布的 client_id。")
        }
        guard let exp = numericTimestamp(payload["exp"]),
              exp > nowSeconds - DesktopChatGPTSIWCConstants.clockSkewSeconds else {
            throw DesktopSIWCError.idTokenVerificationFailed("ID Token 已过期（exp）。")
        }
        if let nbf = numericTimestamp(payload["nbf"]),
           nbf > nowSeconds + DesktopChatGPTSIWCConstants.clockSkewSeconds {
            throw DesktopSIWCError.idTokenVerificationFailed("ID Token 尚未生效（nbf）。")
        }
        if let expectedNonce {
            guard let actualNonce = payload["nonce"] as? String, actualNonce == expectedNonce else {
                throw DesktopSIWCError.idTokenVerificationFailed("nonce 不匹配。")
            }
        }
        guard let sub = (payload["sub"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sub.isEmpty else {
            throw DesktopSIWCError.idTokenVerificationFailed("缺少有效的 sub 主体标识。")
        }

        let authClaims = payload["https://api.openai.com/auth"] as? [String: Any]
        let profileClaims = payload["https://api.openai.com/profile"] as? [String: Any]
        let email = (payload["email"] as? String) ?? (profileClaims?["email"] as? String)
        let name = (payload["name"] as? String) ?? (profileClaims?["name"] as? String)
        let planType = authClaims?["chatgpt_plan_type"] as? String

        return DesktopSIWCVerifiedIDToken(subject: sub, email: email, name: name, planType: planType)
    }

    private static func numericTimestamp(_ raw: Any?) -> TimeInterval? {
        if let value = raw as? TimeInterval { return value }
        if let value = raw as? Int { return TimeInterval(value) }
        if let value = raw as? Int64 { return TimeInterval(value) }
        if let value = raw as? NSNumber { return value.doubleValue }
        return nil
    }

    private static func verifySignature(
        signingInput: Data,
        signature: Data,
        alg: String,
        kid: String?,
        jwks: DesktopSIWCJWKS
    ) throws {
        let matchingKeys: [DesktopSIWCJWK]
        if let kid, !kid.isEmpty {
            matchingKeys = jwks.keys.filter { $0.kid == kid && ($0.use == nil || $0.use == "sig") }
        } else {
            matchingKeys = jwks.keys.filter { $0.use == nil || $0.use == "sig" }
        }
        guard !matchingKeys.isEmpty else {
            throw DesktopSIWCError.idTokenVerificationFailed("JWKS 中未找到匹配的签名公钥（kid=\(kid ?? "none")）。")
        }

        var verified = false
        for key in matchingKeys {
            if try verifyWithKey(signingInput: signingInput, signature: signature, alg: alg, jwk: key) {
                verified = true
                break
            }
        }
        guard verified else {
            throw DesktopSIWCError.idTokenVerificationFailed("ID Token 签名校验未通过。")
        }
    }

    private static func verifyWithKey(
        signingInput: Data,
        signature: Data,
        alg: String,
        jwk: DesktopSIWCJWK
    ) throws -> Bool {
        guard jwk.alg == nil || jwk.alg == alg else { return false }
        switch alg {
        case "RS256", "RS384", "RS512":
            guard jwk.kty == "RSA",
                  let nStr = jwk.n, let eStr = jwk.e,
                  let modulus = base64URLDecode(nStr),
                  let exponent = base64URLDecode(eStr) else {
                return false
            }
            let derKey = rsaPublicKeyDER(modulus: modulus, exponent: exponent)
            let attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            ]
            guard let secKey = SecKeyCreateWithData(derKey as CFData, attributes as CFDictionary, nil) else {
                return false
            }
            let secAlg: SecKeyAlgorithm = switch alg {
            case "RS384": .rsaSignatureMessagePKCS1v15SHA384
            case "RS512": .rsaSignatureMessagePKCS1v15SHA512
            default: .rsaSignatureMessagePKCS1v15SHA256
            }
            return SecKeyVerifySignature(secKey, secAlg, signingInput as CFData, signature as CFData, nil)

        case "ES256":
            guard jwk.kty == "EC", jwk.crv == "P-256",
                  let xStr = jwk.x, let yStr = jwk.y,
                  let x = base64URLDecode(xStr), let y = base64URLDecode(yStr),
                  let rawPoint = paddedECPoint(x: x, y: y, coordinateSize: 32),
                  let publicKey = try? P256.Signing.PublicKey(rawRepresentation: rawPoint),
                  let ecdsaSig = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else {
                return false
            }
            return publicKey.isValidSignature(ecdsaSig, for: signingInput)

        case "ES384":
            guard jwk.kty == "EC", jwk.crv == "P-384",
                  let xStr = jwk.x, let yStr = jwk.y,
                  let x = base64URLDecode(xStr), let y = base64URLDecode(yStr),
                  let rawPoint = paddedECPoint(x: x, y: y, coordinateSize: 48),
                  let publicKey = try? P384.Signing.PublicKey(rawRepresentation: rawPoint),
                  let ecdsaSig = try? P384.Signing.ECDSASignature(rawRepresentation: signature) else {
                return false
            }
            return publicKey.isValidSignature(ecdsaSig, for: signingInput)

        case "ES512":
            guard jwk.kty == "EC", jwk.crv == "P-521",
                  let xStr = jwk.x, let yStr = jwk.y,
                  let x = base64URLDecode(xStr), let y = base64URLDecode(yStr),
                  let rawPoint = paddedECPoint(x: x, y: y, coordinateSize: 66),
                  let publicKey = try? P521.Signing.PublicKey(rawRepresentation: rawPoint),
                  let ecdsaSig = try? P521.Signing.ECDSASignature(rawRepresentation: signature) else {
                return false
            }
            return publicKey.isValidSignature(ecdsaSig, for: signingInput)

        default:
            throw DesktopSIWCError.idTokenVerificationFailed("不支持的 JWS 算法：\(alg)。")
        }
    }

    private static func paddedECPoint(x: Data, y: Data, coordinateSize: Int) -> Data? {
        guard x.count <= coordinateSize, y.count <= coordinateSize else { return nil }
        var result = Data(capacity: coordinateSize * 2)
        if x.count < coordinateSize { result.append(Data(repeating: 0, count: coordinateSize - x.count)) }
        result.append(x)
        if y.count < coordinateSize { result.append(Data(repeating: 0, count: coordinateSize - y.count)) }
        result.append(y)
        return result
    }

    /// Encodes PKCS#1 RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }
    private static func rsaPublicKeyDER(modulus: Data, exponent: Data) -> Data {
        let modBytes = derInteger(modulus)
        let expBytes = derInteger(exponent)
        return derSequence(modBytes + expBytes)
    }

    private static func derInteger(_ raw: Data) -> Data {
        var bytes = raw
        while bytes.count > 1, bytes.first == 0x00 { bytes.removeFirst() }
        if let first = bytes.first, first & 0x80 != 0 {
            bytes.insert(0x00, at: 0)
        }
        return Data([0x02]) + derLength(bytes.count) + bytes
    }

    private static func derSequence(_ body: Data) -> Data {
        Data([0x30]) + derLength(body.count) + body
    }

    private static func derLength(_ length: Int) -> Data {
        if length < 0x80 {
            return Data([UInt8(length)])
        }
        var value = length
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)]) + Data(bytes)
    }

    static func base64URLDecode(_ input: String) -> Data? {
        var base64 = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

