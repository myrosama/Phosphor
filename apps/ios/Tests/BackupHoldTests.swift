import XCTest
@testable import DCPhotos

/// D54: the reason the backup waits, in Apple's order; heat and no connection are never overridden.
final class BackupHoldTests: XCTestCase {
    typealias Hold = BackupEngine.Hold

    private func pick(warm: Bool = false, online: Bool = true, overriding: Bool = false, lowPower: Bool = false,
                      battery: Float = 0.8, plugged: Bool = false, lowData: Bool = false, wifiOnly: Bool = true,
                      onWiFi: Bool = true, chargingOnly: Bool = false) -> Hold? {
        Hold.pick(warm: warm, online: online, overriding: overriding, lowPower: lowPower, battery: battery, plugged: plugged,
                  lowData: lowData, wifiOnly: wifiOnly, onWiFi: onWiFi, chargingOnly: chargingOnly)
    }

    @MainActor func testTheOrderAndTheOverride() {
        XCTAssertNil(pick())
        XCTAssertEqual(pick(warm: true, online: false, lowPower: true), .tooWarm)
        XCTAssertEqual(pick(online: false, lowPower: true), .offline)
        XCTAssertEqual(pick(lowPower: true, battery: 0.1), .lowPower)
        XCTAssertEqual(pick(battery: 0.1), .lowBattery)
        XCTAssertNil(pick(battery: 0.1, plugged: true))          // charging: not low
        XCTAssertNil(pick(battery: -1))                          // unknown (Simulator)
        XCTAssertEqual(pick(lowData: true, onWiFi: false), .lowData)
        XCTAssertEqual(pick(onWiFi: false), .wifi)
        XCTAssertNil(pick(wifiOnly: false, onWiFi: false))
        XCTAssertEqual(pick(chargingOnly: true), .charger)
        // "Back up now": all but heat and no connection go ahead
        XCTAssertNil(pick(overriding: true, lowPower: true, battery: 0.1, lowData: true, onWiFi: false, chargingOnly: true))
        XCTAssertEqual(pick(warm: true, overriding: true), .tooWarm)
        XCTAssertEqual(pick(online: false, overriding: true), .offline)
        XCTAssertFalse(Hold.tooWarm.yields)
        XCTAssertTrue(Hold.lowPower.yields)
    }
}
