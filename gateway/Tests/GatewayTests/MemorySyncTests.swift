import Foundation
import Testing
@testable import GatewayCore

@Suite("MemorySyncContract")
struct MemorySyncTests {
    @Test func wireModelsRoundTripAndDefaultMissingFields() throws {
        let minimalJSON = """
        {"items":[{"uid":"u1","scope":"long_term","kind":"user","content":"喜欢手冲咖啡"}],"nextRev":7,"hasMore":false}
        """
        let decoded = try JSONDecoder().decode(MemoryChangesResponse.self, from: Data(minimalJSON.utf8))
        #expect(decoded.nextRev == 7)
        #expect(decoded.hasMore == false)
        #expect(decoded.resetRequired == false)
        #expect(decoded.items.count == 1)
        #expect(decoded.items[0].uid == "u1")
        #expect(decoded.items[0].rev == 0)
        #expect(decoded.items[0].deleted == false)
        #expect(decoded.items[0].confidence == 1.0)

        let batch = MemoryBatchRequest(ops: [
            MemoryBatchOp(
                opId: "op-1",
                uid: "u1",
                baseRev: 0,
                op: "upsert",
                record: SyncMemoryRecord(uid: "u1", scope: "core", kind: "user", content: "常住上海", pinned: true)
            ),
            MemoryBatchOp(opId: "op-2", uid: "u2", baseRev: 3, op: "delete"),
        ])
        let data = try JSONEncoder().encode(batch)
        let roundTrip = try JSONDecoder().decode(MemoryBatchRequest.self, from: data)
        #expect(roundTrip == batch)
    }

    @Test func sensitiveAndEligibilityPolicyFiltersSecretsLocalOnlyAndShortTerm() {
        #expect(MemorySyncContract.isSensitiveMemoryContent("我的密码是 123456"))
        #expect(MemorySyncContract.isSensitiveMemoryContent("api_key = sk-ant-api03-abcdefghijklmno"))
        #expect(MemorySyncContract.isSensitiveMemoryContent("token: <redacted>"))
        #expect(!MemorySyncContract.isSensitiveMemoryContent("用户偏好简洁中文回答"))

        #expect(MemorySyncContract.isEligible(scope: "long_term", kind: "user", localOnly: false, content: "喜欢美式咖啡"))
        #expect(!MemorySyncContract.isEligible(scope: "long_term", kind: "user", localOnly: true, content: "喜欢美式咖啡"))
        #expect(!MemorySyncContract.isEligible(scope: "short_term", kind: "project", localOnly: false, content: "今天要买牛奶"))
        #expect(!MemorySyncContract.isEligible(scope: "long_term", kind: "topic", localOnly: false, content: "咖啡主题"))
        #expect(!MemorySyncContract.isEligible(scope: "long_term", kind: "note", localOnly: false, content: "银行卡尾号 1234"))
    }
}
