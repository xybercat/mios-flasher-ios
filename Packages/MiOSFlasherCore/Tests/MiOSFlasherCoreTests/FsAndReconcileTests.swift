import XCTest
import Foundation
@testable import MiOSFlasherCore

/// v1.6.5 同步时新增的回归用例：`/data` 文件系统三件套（FS_STAT / FS_LIST /
/// FS_DELETE）、目录条目 `verified` 位、切换应答丢失后的目录对账，以及
/// status 8 / 9 的致命错误文案。
final class FsAndReconcileTests: XCTestCase {

    // MARK: - 目录条目 verified 位（[试跑未转正]）

    func testCatalogParsesVerifiedFlag() throws {
        let channel = ScriptedChannel()
        channel.slots = [
            Slot(slot: 0, used: true, verified: true, size: 1000, crc: 0x1111_1111, slug: "xiaomi_os", title: "小米澎湃 OS · 光域"),
            Slot(slot: 1, used: true, verified: false, size: 2000, crc: 0x2222_2222, slug: "bmw_id8", title: "BMW iDrive 8"),
        ]
        let client = MthClient(channel: channel)
        let catalog = try client.catalog()
        XCTAssertTrue(catalog.slots[0].verified)
        XCTAssertFalse(catalog.slots[1].verified, "listRsp[base+3] & 1 == 0 应标记为试跑未转正")
        XCTAssertEqual(catalog.slots[1].slug, "bmw_id8")
    }

    // MARK: - FS_STAT

    func testCatalogWithFsStatParsesCapacity() throws {
        let channel = ScriptedChannel()
        channel.fsStatBody = (total: 2_621_440, free: 1_048_576, used: 1_572_864,
                              mios: 900_000, orphan: 40_000, blockSize: 4096,
                              miosFiles: 4, orphanFiles: 2)
        let client = MthClient(channel: channel)
        let snapshot = try client.catalogWithFsStat()
        let stat = try XCTUnwrap(snapshot.fsStat)
        XCTAssertEqual(stat.totalBytes, 2_621_440)
        XCTAssertEqual(stat.freeBytes, 1_048_576)
        XCTAssertEqual(stat.usedBytes, 1_572_864)
        XCTAssertEqual(stat.miosBytes, 900_000)
        XCTAssertEqual(stat.orphanBytes, 40_000)
        XCTAssertEqual(stat.blockSize, 4096)
        XCTAssertEqual(stat.miosFiles, 4)
        XCTAssertEqual(stat.orphanFiles, 2)
        XCTAssertEqual(stat.reclaimedBytes, 0, "非清理模式不应回填回收量")
        XCTAssertTrue(channel.calls.contains(MthClient.Op.fsStat.rawValue))
    }

    /// 旧固件对 FS_STAT 回 `badRequest`：容量为 nil，目录照常可用。
    func testCatalogWithFsStatToleratesUnsupportedFirmware() throws {
        let channel = ScriptedChannel()
        channel.fsStatStatus = MthStatus.badRequest.rawValue
        let client = MthClient(channel: channel)
        let snapshot = try client.catalogWithFsStat()
        XCTAssertNil(snapshot.fsStat)
        XCTAssertEqual(snapshot.catalog.slots.count, 8)
    }

    func testFsStatCleanOrphansReportsReclaim() throws {
        let channel = ScriptedChannel()
        channel.fsStatBody = (total: 2_621_440, free: 1_048_576, used: 1_572_864,
                              mios: 900_000, orphan: 0, blockSize: 4096,
                              miosFiles: 4, orphanFiles: 0)
        channel.reclaimBytes = 40_000
        channel.reclaimFiles = 2
        let client = MthClient(channel: channel)
        let stat = try XCTUnwrap(try client.fsStat(cleanOrphans: true))
        XCTAssertEqual(stat.reclaimedBytes, 40_000)
        XCTAssertEqual(stat.reclaimedFiles, 2)
        XCTAssertEqual(channel.lastFsStatSlot, 1, "清理模式 slot 字段必须为 1")
    }

    func testFsStatCleanOrphansOnOldFirmwareThrows() {
        let channel = ScriptedChannel()
        channel.fsStatStatus = MthStatus.badRequest.rawValue
        let client = MthClient(channel: channel)
        XCTAssertThrowsError(try client.fsStat(cleanOrphans: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("/data 容量与残留清理接口"), error.localizedDescription)
        }
    }

    // MARK: - FS_LIST

    func testListDirectorySortsMiosFirstAndSkipsDots() throws {
        let channel = ScriptedChannel()
        channel.fsEntries = [
            (name: ".", isDir: true, size: 0, tag: 0),
            (name: "..", isDir: true, size: 0, tag: 0),
            (name: "zeta.bin", isDir: false, size: 12, tag: 3),
            (name: "mios", isDir: true, size: 0, tag: 1),
            (name: "stage.tmp", isDir: false, size: 99, tag: 2),
        ]
        let client = MthClient(channel: channel)
        let entries = try client.listDirectory("/data")
        XCTAssertEqual(entries.map(\.name), ["mios", "stage.tmp", "zeta.bin"])
        XCTAssertEqual(entries[0].fullPath, "/data/mios")
        XCTAssertEqual(entries[0].fsTag, .miosProtected)
        XCTAssertFalse(entries[0].isDeletable, "使用中的 MiOS 目录不可删")
        XCTAssertTrue(entries[1].isDeletable, "残留文件可回收")
    }

    func testListDirectoryPaginates() throws {
        let channel = ScriptedChannel()
        channel.fsEntries = (0..<6).map { (name: "f\($0).ntm", isDir: false, size: $0, tag: 3) }
        channel.pageSize = 4
        let client = MthClient(channel: channel)
        let entries = try client.listDirectory("/data/mios")
        XCTAssertEqual(entries.count, 6, "6 条应分两页取回")
        XCTAssertEqual(entries.first?.fullPath, "/data/mios/f0.ntm")
    }

    func testListDirectoryRejectsPathOutsideData() {
        let channel = ScriptedChannel()
        let client = MthClient(channel: channel)
        XCTAssertThrowsError(try client.listDirectory("/etc/passwd"))
        XCTAssertThrowsError(try client.listDirectory("/data/../etc"))
    }

    // MARK: - FS_DELETE

    func testDeleteEntryUsesTokenAndRefusesThemeRoot() throws {
        let channel = ScriptedChannel()
        channel.freedBytes = 4096
        let client = MthClient(channel: channel)
        let freed = try client.deleteEntry("/data/mios/stage.tmp")
        XCTAssertEqual(freed, 4096)
        XCTAssertEqual(channel.lastFsDeleteToken, 0)
        XCTAssertEqual(channel.lastFsDeletePath, "/data/mios/stage.tmp")

        XCTAssertThrowsError(try client.deleteEntry("/data/mios")) { error in
            XCTAssertTrue(error.localizedDescription.contains("禁止删除 /data/mios"), error.localizedDescription)
        }

        _ = try client.deleteEntry("/data/system.cfg", allowSystemDanger: true)
        XCTAssertEqual(channel.lastFsDeleteToken, MthClient.fsDeleteSystemToken)
    }

    func testDeleteEntryMapsFirmwareRefusal() {
        let channel = ScriptedChannel()
        channel.fsDeleteStatus = MthStatus.badRequest.rawValue
        let client = MthClient(channel: channel)
        XCTAssertThrowsError(try client.deleteEntry("/data/mios/x.ntm")) { error in
            XCTAssertTrue(error.localizedDescription.contains("车机拒绝删除"), error.localizedDescription)
        }
    }

    // MARK: - SELECT 目录对账

    /// 切换请求已下发但应答丢失（Poll timed out）：重连后目录显示已激活目标槽位，
    /// 应回填 reconciled=true 而不是整体失败。
    func testSelectReconcilesWhenResponseLost() throws {
        let channel = ScriptedChannel()
        channel.slots = [Slot(slot: 2, used: true, verified: true, size: 10, crc: 0xABCD_1234, slug: "eva_system01", title: "EVA")]
        channel.selectThrows = true
        channel.activeSlot = 2          // 车机其实已经切过去了
        let client = MthClient(channel: channel)
        client.channelFactory = { channel }   // 同一条假通道当作「重连后的会话」
        let result = try client.select(slot: 2, expectedSeq: 7, expectedCrc: 0xABCD_1234, enforceIdentity: true)
        XCTAssertEqual(result.activeSlot, 2)
        XCTAssertTrue(result.reconciled)
    }

    func testSelectKeepsOriginalErrorWhenCatalogDisagrees() {
        let channel = ScriptedChannel()
        channel.slots = [Slot(slot: 2, used: true, verified: true, size: 10, crc: 0xABCD_1234, slug: "eva_system01", title: "EVA")]
        channel.selectThrows = true
        channel.activeSlot = 0
        let client = MthClient(channel: channel)
        client.channelFactory = { channel }
        XCTAssertThrowsError(try client.select(slot: 2, expectedSeq: 7, expectedCrc: 0xABCD_1234, enforceIdentity: true))
    }

    // MARK: - 新增状态码文案

    func testNoSpaceStatusMessageCarriesRemainingBytes() {
        let error = MthStatusError(status: MthStatus.noSpace.rawValue, responseSlot: 0, responseOffset: 2048)
        XCTAssertTrue(error.localizedDescription.contains("剩余 2.0 KB"), error.localizedDescription)
        XCTAssertTrue(MthStatus.noSpace.isFatal)
        XCTAssertTrue(MthStatus.noMemory.isFatal)
        XCTAssertTrue(MthStatus.noMemory.message.contains("运行内存不足"))
    }

    /// v1.6.5 把 /data 三件套也按 flash 操作计时（20 s RPC / 4 s UDP 单次）。
    func testFsOpsUseFlashTimeouts() {
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.fsStat.rawValue))
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.fsList.rawValue))
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.fsDelete.rawValue))
        XCTAssertFalse(MthHeader.isFlashOp(MthClient.Op.begin.rawValue))
    }
}

// MARK: - 假通道

private struct Slot {
    let slot: Int
    let used: Bool
    let verified: Bool
    let size: Int
    let crc: UInt32
    let slug: String
    let title: String
}

/// 可编排的 MTH1 车机，覆盖目录、FS_STAT / FS_LIST / FS_DELETE 与切换丢包。
private final class ScriptedChannel: RpcChannel {
    let label = "UDP 16869"

    var slots: [Slot] = []
    var activeSlot = 0
    var catalogSeq: UInt32 = 7
    var maxThemeBytes = 1_048_576

    var fsStatBody: (total: Int, free: Int, used: Int, mios: Int, orphan: Int,
                     blockSize: Int, miosFiles: Int, orphanFiles: Int)?
    var fsStatStatus = 0
    var reclaimBytes = 0
    var reclaimFiles = 0
    var lastFsStatSlot = 0

    var fsEntries: [(name: String, isDir: Bool, size: Int, tag: Int)] = []
    var pageSize = 4
    var freedBytes = 0
    var lastFsDeleteToken = -1
    var lastFsDeletePath = ""
    var fsDeleteStatus = 0

    var selectThrows = false
    var calls: [UInt8] = []

    private func header(op: UInt8, slot: Int, status: Int, reqId: UInt32, offset: Int = 0, length: Int = 0, crc: UInt32 = 0) -> [UInt8] {
        var out = LE.u32(Int(MthClient.magic))
        out.append(1)
        out.append(op | 0x80)
        out.append(UInt8(slot & 0xFF))
        out.append(UInt8(status & 0xFF))
        out.append(contentsOf: LE.u32(Int(reqId)))
        out.append(contentsOf: LE.u32(offset))
        out.append(contentsOf: LE.u32(length))
        out.append(contentsOf: LE.u32(Int(crc)))
        return out
    }

    private func catalogBody() -> [UInt8] {
        var body = [UInt8](repeating: 0, count: 512)
        for entry in slots {
            let base = entry.slot * 64
            body[base] = entry.used ? 1 : 0
            body[base + 3] = entry.verified ? 1 : 0
            let size = LE.u32(entry.size)
            for i in 0..<4 { body[base + 4 + i] = size[i] }
            let crc = LE.u32(Int(entry.crc))
            for i in 0..<4 { body[base + 8 + i] = crc[i] }
            let slug = [UInt8](entry.slug.utf8)
            for i in 0..<Swift.min(20, slug.count) { body[base + 12 + i] = slug[i] }
            let title = [UInt8](entry.title.utf8)
            for i in 0..<Swift.min(32, title.count) { body[base + 32 + i] = title[i] }
        }
        return body
    }

    func exchange(_ packet: [UInt8], timeout: TimeInterval) throws -> [UInt8] {
        let op = packet[5]
        calls.append(op)
        let reqId = packet.u32le(at: 8)
        let slot = Int(packet[6])
        let offset = Int(packet.i32le(at: 12))
        let length = Int(packet.i32le(at: 16))
        let payload = packet.count > 24 ? Array(packet[24...]) : []

        switch MthClient.Op(rawValue: op) {
        case .hello:
            return header(op: op, slot: 0, status: 0, reqId: reqId, offset: maxThemeBytes, length: 1)
        case .list:
            return header(op: op, slot: activeSlot, status: 0, reqId: reqId,
                          length: 512, crc: catalogSeq) + catalogBody()
        case .select:
            if selectThrows {
                throw NinebotError.transport("UDP 16869 未收到匹配应答（Poll timed out）")
            }
            activeSlot = slot
            return header(op: op, slot: slot, status: 0, reqId: reqId, crc: catalogSeq)
        case .fsStat:
            lastFsStatSlot = slot
            guard fsStatStatus == 0 else {
                return header(op: op, slot: slot, status: fsStatStatus, reqId: reqId)
            }
            guard let body = fsStatBody else {
                return header(op: op, slot: slot, status: 0, reqId: reqId, offset: 40, length: 24)
                    + [UInt8](repeating: 0, count: 24)
            }
            var extra = [UInt8](repeating: 0, count: 24)
            let u32s = [body.total, body.free, body.used, body.mios, body.orphan]
            for (index, value) in u32s.enumerated() {
                let bytes = LE.u32(value)
                for i in 0..<4 { extra[index * 4 + i] = bytes[i] }
            }
            extra[20] = UInt8(body.blockSize & 0xFF)
            extra[21] = UInt8((body.blockSize >> 8) & 0xFF)
            extra[22] = UInt8(body.miosFiles & 0xFF)
            extra[23] = UInt8(body.orphanFiles & 0xFF)
            // 清理模式：slot 回填回收文件数，offset 回填回收字节数（Android 布局）
            return header(op: op, slot: slot == 1 ? reclaimFiles : slot, status: 0, reqId: reqId,
                          offset: slot == 1 ? reclaimBytes : 40, length: 24) + extra
        case .fsList:
            guard fsStatStatus == 0 else {
                return header(op: op, slot: slot, status: MthStatus.badRequest.rawValue, reqId: reqId)
            }
            let page = Array(fsEntries.dropFirst(offset).prefix(pageSize))
            var body = [UInt8](repeating: 0, count: page.count * 72)
            for (index, entry) in page.enumerated() {
                let base = index * 72
                let size = LE.u32(entry.size)
                for i in 0..<4 { body[base + i] = size[i] }
                body[base + 4] = entry.isDir ? 1 : 0
                body[base + 5] = UInt8(entry.tag & 0xFF)
                let name = [UInt8](entry.name.utf8)
                for i in 0..<Swift.min(63, name.count) { body[base + 8 + i] = name[i] }
            }
            let hasMore = (offset + page.count) < fsEntries.count ? 1 : 0
            // 分页应答：slot 字节 = hasMore，offset 字段 = 本页条数，length = 本页字节数
            return header(op: op, slot: hasMore, status: 0, reqId: reqId,
                          offset: page.count, length: page.count * 72) + body
        case .fsDelete:
            lastFsDeleteToken = slot
            lastFsDeletePath = String(decoding: payload.dropLast(), as: UTF8.self)
            guard fsDeleteStatus == 0 else {
                return header(op: op, slot: slot, status: fsDeleteStatus, reqId: reqId)
            }
            return header(op: op, slot: slot, status: 0, reqId: reqId, offset: freedBytes)
        case .rangeGet, .rangeSet:
            return header(op: op, slot: slot, status: MthStatus.badRequest.rawValue, reqId: reqId)
        case .delete, .abort, .begin, .data, .commit, .none:
            return header(op: op, slot: slot, status: 0, reqId: reqId)
        }
    }

    func close() {}
}
