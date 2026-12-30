import XCTest
import Foundation
@testable import MiOSFlasherCore

/// v1.7.1 同步新增：智能续航 v2（`RANGE_GET(64)` / `RANGE_SET(65)`）的报文解析、
/// 老固件容错、容量范围校验与会话行为。
final class SmartRangeTests: XCTestCase {

    // MARK: - RANGE_GET 解析

    func testSmartRangeParsesEnabledStatus() throws {
        let channel = RangeChannel()
        channel.status = RangeChannel.Status(capacityDah: 1400, state: 2, flags: 0b11111,
                                             qEffMah: 9800, cEffDah: 1234,
                                             fullRangeDkm: 725,
                                             displayRangeDkm: 512, targetRangeDkm: 700,
                                             stockRangeDkm: 560, learnedMaturityDkm: 980,
                                             ambientTempC: 18, lifetimeKm: 1234,
                                             voltCv: 4867, reservePctX4: 20,
                                             coldWeightPct: 86, seq: 42)
        let client = MthClient(channel: channel)
        let status = try XCTUnwrap(try client.smartRange())
        XCTAssertEqual(status.capacityDah, 1400, "容量单位是 0.1 Ah")
        XCTAssertEqual(status.cEffDah, 1234)
        XCTAssertEqual(status.displayRangeDkm, 512)
        XCTAssertEqual(status.fullRangeDkm, 725)
        XCTAssertEqual(status.learnedMaturityDkm, 980)
        XCTAssertEqual(status.ambientTempC, 18)
        XCTAssertEqual(status.lifetimeKm, 1234)
        XCTAssertEqual(status.liveVoltCv, 4867)
        XCTAssertEqual(status.reservePctX4, 20)
        XCTAssertEqual(status.coldWeightPct, 86)
        XCTAssertEqual(status.seq, 42)
        XCTAssertTrue(status.isEnabled)
        XCTAssertTrue(status.isLiveCurrOk)
        XCTAssertTrue(status.isLiveVoltOk)
        XCTAssertTrue(status.isCharging)
        XCTAssertTrue(status.isProxyPV)
        XCTAssertTrue(status.isTempValid)
        XCTAssertEqual(status.stateLabel, "已收敛稳态")
    }

    func testSmartRangeAmbientTemperatureIsSigned() throws {
        let channel = RangeChannel()
        channel.status = RangeChannel.Status(capacityDah: 570, state: 1, flags: 0b0010,
                                             qEffMah: 100, cEffDah: 500,
                                             fullRangeDkm: 400, displayRangeDkm: 350,
                                             targetRangeDkm: 390, stockRangeDkm: 380,
                                             learnedMaturityDkm: 30, ambientTempC: -8,
                                             lifetimeKm: 20, voltCv: 4800, reservePctX4: 16,
                                             coldWeightPct: 72, seq: 9)
        let client = MthClient(channel: channel)
        let status = try XCTUnwrap(try client.smartRange())
        XCTAssertEqual(status.ambientTempC, -8, "环境温度是 s16，负温必须正确解析")
        XCTAssertTrue(status.isTempValid)
        XCTAssertFalse(status.isCharging)
        XCTAssertEqual(status.stateLabel, "初始收敛中")
    }

    /// 容量为 0 / state 为 0 时应判为未启用（回落到原厂续航）。
    func testSmartRangeDisabledWhenCapacityZero() throws {
        let channel = RangeChannel()
        channel.status = RangeChannel.Status(capacityDah: 0, state: 0, flags: 0,
                                             qEffMah: 0, cEffDah: 0,
                                             fullRangeDkm: 0, displayRangeDkm: 0,
                                             targetRangeDkm: 0, stockRangeDkm: 560,
                                             learnedMaturityDkm: 0, ambientTempC: 20,
                                             lifetimeKm: 0, voltCv: 0, reservePctX4: 0,
                                             coldWeightPct: 0, seq: 1)
        let client = MthClient(channel: channel)
        let status = try XCTUnwrap(try client.smartRange())
        XCTAssertFalse(status.isEnabled)
        XCTAssertEqual(status.stockRangeDkm, 560, "未启用时仍能读回原厂续航")
    }

    // MARK: - 老固件容错

    func testSmartRangeUnsupportedFirmwareReturnsNil() throws {
        let channel = RangeChannel()
        channel.rangeStatus = MthStatus.badRequest.rawValue
        let client = MthClient(channel: channel)
        XCTAssertNil(try client.smartRange())
    }

    func testCatalogSnapshotToleratesUnsupportedSmartRange() throws {
        let channel = RangeChannel()
        channel.rangeStatus = MthStatus.badRequest.rawValue
        let client = MthClient(channel: channel)
        let snapshot = try client.catalogWithFsStat()
        XCTAssertNil(snapshot.smartRange, "老固件 RANGE_GET 回 badRequest 时只能置空，不能打断目录")
        XCTAssertEqual(snapshot.catalog.slots.count, 8)
    }

    func testCatalogSnapshotCarriesSmartRange() throws {
        let channel = RangeChannel()
        channel.status = RangeChannel.Status(capacityDah: 570, state: 2, flags: 0b1000,
                                             qEffMah: 5000, cEffDah: 560,
                                             fullRangeDkm: 420, displayRangeDkm: 400,
                                             targetRangeDkm: 415, stockRangeDkm: 390,
                                             learnedMaturityDkm: 700, ambientTempC: 22,
                                             lifetimeKm: 700, voltCv: 4820, reservePctX4: 18,
                                             coldWeightPct: 92, seq: 11)
        let client = MthClient(channel: channel)
        let snapshot = try client.catalogWithFsStat()
        XCTAssertEqual(snapshot.smartRange?.capacityDah, 570)
        XCTAssertTrue(channel.calls.contains(MthClient.Op.rangeGet.rawValue))
    }

    // MARK: - RANGE_SET

    func testConfigureSmartRangeSendsCapacityAndResetFlag() throws {
        let channel = RangeChannel()
        channel.status = RangeChannel.Status(capacityDah: 1400, state: 1, flags: 0,
                                             qEffMah: 0, cEffDah: 1400,
                                             fullRangeDkm: 700, displayRangeDkm: 690,
                                             targetRangeDkm: 700, stockRangeDkm: 560,
                                             learnedMaturityDkm: 0, ambientTempC: 20,
                                             lifetimeKm: 0, voltCv: 4800, reservePctX4: 18,
                                             coldWeightPct: 100, seq: 3)
        let client = MthClient(channel: channel)
        _ = try client.configureSmartRange(capacityDah: 1400, resetLearning: true)
        XCTAssertEqual(channel.lastRangeSetSlot, 1, "resetLearning 走 slot 字段 = 1")
        XCTAssertEqual(channel.lastRangeSetOffset, 1400, "容量写在 offset 字段（0.1 Ah）")

        _ = try client.configureSmartRange(capacityDah: 570, resetLearning: false)
        XCTAssertEqual(channel.lastRangeSetSlot, 0)
        XCTAssertEqual(channel.lastRangeSetOffset, 570)
    }

    func testConfigureSmartRangeDisablesWithZero() throws {
        let channel = RangeChannel()
        let client = MthClient(channel: channel)
        _ = try client.configureSmartRange(capacityDah: 0, resetLearning: false)
        XCTAssertEqual(channel.lastRangeSetOffset, 0, "写入 0 表示关闭并恢复原厂续航")
    }

    func testConfigureSmartRangeRejectsOutOfRangeCapacity() {
        let channel = RangeChannel()
        let client = MthClient(channel: channel)
        XCTAssertThrowsError(try client.configureSmartRange(capacityDah: 99, resetLearning: false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("10.0 ~ 250.0 Ah"), error.localizedDescription)
        }
        XCTAssertThrowsError(try client.configureSmartRange(capacityDah: 2501, resetLearning: false))
        XCTAssertTrue(channel.calls.isEmpty, "参数不合法时不应发包")
    }

    func testConfigureSmartRangeOnOldFirmwareExplainsUpgrade() {
        let channel = RangeChannel()
        channel.rangeStatus = MthStatus.badRequest.rawValue
        let client = MthClient(channel: channel)
        XCTAssertThrowsError(try client.configureSmartRange(capacityDah: 570, resetLearning: false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("智能续航 v2"), error.localizedDescription)
        }
    }

    func testSmartRangeReturnedLengthTooShortThrows() {
        let channel = RangeChannel()
        channel.truncateRangeResponse = true
        let client = MthClient(channel: channel)
        XCTAssertThrowsError(try client.smartRange()) { error in
            XCTAssertTrue(error.localizedDescription.contains("智能续航"), error.localizedDescription)
        }
    }

    // MARK: - 超时归类

    func testRangeOpsUseFlashTimeout() {
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.rangeGet.rawValue))
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.rangeSet.rawValue))
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.rangeGet.rawValue | 0x80))
        XCTAssertFalse(MthHeader.isFlashOp(MthClient.Op.hello.rawValue))
    }
}

// MARK: - 假车机

private final class RangeChannel: RpcChannel {
    let label = "UDP 16869"

    struct Status {
        var capacityDah: Int
        var state: Int
        var flags: Int
        var qEffMah: Int
        var cEffDah: Int
        var fullRangeDkm: Int
        var displayRangeDkm: Int
        var targetRangeDkm: Int
        var stockRangeDkm: Int
        var learnedMaturityDkm: Int
        var ambientTempC: Int
        var lifetimeKm: UInt32
        var voltCv: Int
        var reservePctX4: Int
        var coldWeightPct: Int
        var seq: UInt32
    }

    var status = Status(capacityDah: 0, state: 0, flags: 0, qEffMah: 0, cEffDah: 0,
                        fullRangeDkm: 0, displayRangeDkm: 0, targetRangeDkm: 0,
                        stockRangeDkm: 0, learnedMaturityDkm: 0, ambientTempC: 0,
                        lifetimeKm: 0, voltCv: 0, reservePctX4: 0, coldWeightPct: 0, seq: 0)
    var rangeStatus = 0
    var truncateRangeResponse = false
    var maxThemeBytes = 1_048_576
    var lastRangeSetSlot = -1
    var lastRangeSetOffset = -1
    var calls: [UInt8] = []

    private func header(op: UInt8, slot: Int, status: Int, reqId: UInt32,
                        offset: Int = 0, length: Int = 0, crc: UInt32 = 0) -> [UInt8] {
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

    private func rangePayload() -> [UInt8] {
        var body = [UInt8](repeating: 0, count: 32)
        func putU16(_ value: Int, _ at: Int) {
            body[at] = UInt8(value & 0xFF)
            body[at + 1] = UInt8((value >> 8) & 0xFF)
        }
        func putU32(_ value: UInt32, _ at: Int) {
            let bytes = LE.u32(Int(value))
            for i in 0..<4 { body[at + i] = bytes[i] }
        }
        putU16(status.capacityDah, 0)
        body[2] = UInt8(status.state & 0xFF)
        body[3] = UInt8(status.flags & 0xFF)
        putU16(status.qEffMah, 4)
        putU16(status.cEffDah, 6)
        putU16(status.fullRangeDkm, 8)
        putU16(status.displayRangeDkm, 10)
        putU16(status.targetRangeDkm, 12)
        putU16(status.stockRangeDkm, 14)
        putU16(status.learnedMaturityDkm, 16)
        putU16(status.ambientTempC & 0xFFFF, 18)
        putU32(status.lifetimeKm, 20)
        putU16(status.voltCv, 24)
        body[26] = UInt8(status.reservePctX4 & 0xFF)
        body[27] = UInt8(status.coldWeightPct & 0xFF)
        putU32(status.seq, 28)
        return body
    }

    func exchange(_ packet: [UInt8], timeout: TimeInterval) throws -> [UInt8] {
        let op = packet[5]
        calls.append(op)
        let reqId = packet.u32le(at: 8)
        let slot = Int(packet[6])
        let offset = Int(packet.i32le(at: 12))

        switch MthClient.Op(rawValue: op) {
        case .hello:
            return header(op: op, slot: 0, status: 0, reqId: reqId, offset: maxThemeBytes, length: 1)
        case .list:
            var body = [UInt8](repeating: 0, count: 512)
            body[0] = 0   // 全部空槽位
            return header(op: op, slot: 0, status: 0, reqId: reqId, length: 512, crc: 1) + body
        case .fsStat:
            return header(op: op, slot: slot, status: MthStatus.badRequest.rawValue, reqId: reqId)
        case .rangeGet, .rangeSet:
            if op == MthClient.Op.rangeSet.rawValue {
                lastRangeSetSlot = slot
                lastRangeSetOffset = offset
            }
            guard rangeStatus == 0 else {
                return header(op: op, slot: slot, status: rangeStatus, reqId: reqId)
            }
            if truncateRangeResponse {
                return header(op: op, slot: slot, status: 0, reqId: reqId, length: 8)
                    + [UInt8](repeating: 0, count: 8)
            }
            return header(op: op, slot: slot, status: 0, reqId: reqId, length: 32) + rangePayload()
        default:
            return header(op: op, slot: slot, status: 0, reqId: reqId)
        }
    }

    func close() {}
}
