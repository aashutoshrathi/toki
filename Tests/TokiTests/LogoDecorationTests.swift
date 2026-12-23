import XCTest
@testable import Toki

final class LogoDecorationTests: XCTestCase {
    private let kolkata = TimeZone(identifier: "Asia/Kolkata")!

    private func decorations(_ localTime: String) throws -> [LogoDecoration] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = kolkata
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return LogoDecoration.active(on: try XCTUnwrap(formatter.date(from: localTime)), timeZone: kolkata)
    }

    func testTheSantaHatRunsFromTheTwentyThirdToTheTwentyNinth() throws {
        XCTAssertEqual(try decorations("2026-12-22 23:59"), [])
        XCTAssertEqual(try decorations("2026-12-23 00:00"), [.santaHat])
        XCTAssertEqual(try decorations("2026-12-28 23:59"), [.santaHat])
    }

    func testBothDecorationsShowOnTheTwentyNinth() throws {
        XCTAssertEqual(try decorations("2026-12-29 00:00"), [.newYearLights, .santaHat])
        XCTAssertEqual(try decorations("2026-12-29 23:59"), [.newYearLights, .santaHat])
    }

    func testTheLightsCarryIntoTheNewYear() throws {
        XCTAssertEqual(try decorations("2026-12-30 00:00"), [.newYearLights])
        XCTAssertEqual(try decorations("2026-12-31 23:59"), [.newYearLights])
        XCTAssertEqual(try decorations("2027-01-02 23:59"), [.newYearLights])
        XCTAssertEqual(try decorations("2027-01-03 00:00"), [])
    }

    func testTurningOffTheFestiveLogoRemovesEveryDecoration() throws {
        let bothShow = Date(timeIntervalSince1970: 1_798_545_600)
        let visible: (Bool, Bool) -> [LogoDecoration] = { isEnabled, isDebugMode in
            LogoDecoration.visible(isEnabled: isEnabled, isDebugMode: isDebugMode, on: bothShow, timeZone: self.kolkata)
        }
        XCTAssertEqual(visible(true, false), [.newYearLights, .santaHat])
        XCTAssertEqual(visible(false, false), [])
        XCTAssertEqual(visible(false, true), [])
    }

    func testDebugModeShowsEveryDecorationOutsideTheHolidays() {
        let june = Date(timeIntervalSince1970: 1_781_913_600)
        XCTAssertEqual(LogoDecoration.visible(isEnabled: true, isDebugMode: false, on: june, timeZone: kolkata), [])
        XCTAssertEqual(LogoDecoration.visible(isEnabled: true, isDebugMode: true, on: june, timeZone: kolkata), LogoDecoration.allCases)
    }

    func testTheFestiveLogoCanBeTurnedOffFromTheCLI() throws {
        XCTAssertTrue(AppPreferences().festiveLogoEnabled)
        let off = try CLIPrefsHelper.apply(key: "festive-logo", rawValue: "off", to: AppPreferences()).get()
        XCTAssertFalse(off.festiveLogoEnabled)
        XCTAssertEqual(try CLIPrefsHelper.get(key: "festive-logo", from: off).get(), .bool(false))
    }

    func testNeighbouringBulbsTakeTurnsToDim() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let next = start.addingTimeInterval(NewYearLights.twinkleInterval * 1.5)
        let dimmed: (Date) -> [Bool] = { date in
            (0..<4).map { NewYearLights.isBulbDimmed($0, at: date, isTwinkling: true) }
        }
        XCTAssertEqual(dimmed(start), [true, false, true, false])
        XCTAssertEqual(dimmed(next), [false, true, false, true])
    }

    func testEveryBulbStaysLitWhileThePopoverIsClosed() {
        for index in 0..<12 {
            XCTAssertFalse(NewYearLights.isBulbDimmed(index, at: Date(), isTwinkling: false))
        }
    }

    func testTheDatesFollowTheLocalDay() throws {
        let instant = Date(timeIntervalSince1970: 1_797_965_400)
        XCTAssertEqual(LogoDecoration.active(on: instant, timeZone: kolkata), [.santaHat])
        XCTAssertEqual(LogoDecoration.active(on: instant, timeZone: try XCTUnwrap(TimeZone(identifier: "UTC"))), [])
    }
}
