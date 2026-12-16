// Время фоновой синхронизации по расписанию клиринга (docs/10, пп. 3.1, 4.5; этап E9).
import XCTest
@testable import ClientNetwork

final class BackgroundSyncPlanTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var nowSeconds: Int64 { Int64(now.timeIntervalSince1970) }

    func testWithoutScheduleEveryThirtyMinutes() {
        let next = BackgroundSyncPlan.next(now: now, nextClearingAt: nil, lastSuccessAt: now)
        XCTAssertEqual(next, .init(date: now.addingTimeInterval(1_800), trigger: .background))
        XCTAssertNil(BackgroundSyncPlan.delayUntilClearing(now: now, nextClearingAt: nil))
    }

    func testClearingSoonTwoMinutesAfterIt() {
        // Клиринг через 10 минут: забрать отчет через 12 минут, раньше периодической.
        let next = BackgroundSyncPlan.next(now: now, nextClearingAt: nowSeconds + 600, lastSuccessAt: now)
        XCTAssertEqual(next, .init(date: now.addingTimeInterval(720), trigger: .afterClearing))
        XCTAssertEqual(BackgroundSyncPlan.delayUntilClearing(now: now, nextClearingAt: nowSeconds + 600), 720)
    }

    func testClearingLaterPeriodicFirst() {
        // Клиринг через 3 часа: сначала периодическая, к клирингу задача переназначится.
        let next = BackgroundSyncPlan.next(now: now, nextClearingAt: nowSeconds + 10_800, lastSuccessAt: now)
        XCTAssertEqual(next, .init(date: now.addingTimeInterval(1_800), trigger: .background))
        let later = now.addingTimeInterval(10_000)
        XCTAssertEqual(BackgroundSyncPlan.next(now: later, nextClearingAt: nowSeconds + 10_800, lastSuccessAt: later),
                       .init(date: now.addingTimeInterval(10_920), trigger: .afterClearing))
    }

    func testMissedClearingAsSoonAsPossible() {
        // Клиринг прошел час назад, а синхронизация была до него: забрать отчет сразу.
        let clearingAt = nowSeconds - 3_600
        let before = now.addingTimeInterval(-7_200)
        let next = BackgroundSyncPlan.next(now: now, nextClearingAt: clearingAt, lastSuccessAt: before)
        XCTAssertEqual(next, .init(date: now, trigger: .afterClearing))
        XCTAssertEqual(BackgroundSyncPlan.trigger(now: now, nextClearingAt: clearingAt, lastSuccessAt: before),
                       .afterClearing)
        XCTAssertEqual(BackgroundSyncPlan.next(now: now, nextClearingAt: clearingAt, lastSuccessAt: nil).trigger,
                       .afterClearing)
        XCTAssertNil(BackgroundSyncPlan.delayUntilClearing(now: now, nextClearingAt: clearingAt))
    }

    func testClearingCollectedAlreadyPeriodic() {
        // Синхронизация после клиринга была, а нового времени узел не прислал (расписание выключили).
        let clearingAt = nowSeconds - 3_600
        let next = BackgroundSyncPlan.next(now: now, nextClearingAt: clearingAt, lastSuccessAt: now.addingTimeInterval(-60))
        XCTAssertEqual(next, .init(date: now.addingTimeInterval(1_800), trigger: .background))
        XCTAssertEqual(BackgroundSyncPlan.trigger(now: now, nextClearingAt: clearingAt,
                                                  lastSuccessAt: now.addingTimeInterval(-60)), .background)
    }

    func testTriggerBeforeCollectTimeIsBackground() {
        XCTAssertEqual(BackgroundSyncPlan.trigger(now: now, nextClearingAt: nowSeconds + 60, lastSuccessAt: nil),
                       .background)
        // Ровно в момент «клиринг + 2 минуты».
        let collect = now.addingTimeInterval(180)
        XCTAssertEqual(BackgroundSyncPlan.trigger(now: collect, nextClearingAt: nowSeconds + 60, lastSuccessAt: now),
                       .afterClearing)
    }

    func testClearingText() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 1, minute: 30))!
        func at(_ day: Int, _ hour: Int, _ minute: Int, year: Int = 2026, month: Int = 12) -> Int64 {
            Int64(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour,
                                                     minute: minute))!.timeIntervalSince1970)
        }
        XCTAssertNil(BackgroundSyncPlan.clearingText(nil, now: now, calendar: calendar))
        XCTAssertEqual(BackgroundSyncPlan.clearingText(at(16, 15, 0), now: now, calendar: calendar), "сегодня в 15:00")
        XCTAssertEqual(BackgroundSyncPlan.clearingText(at(17, 9, 30), now: now, calendar: calendar), "завтра в 9:30")
        XCTAssertEqual(BackgroundSyncPlan.clearingText(at(18, 15, 0), now: now, calendar: calendar), "18 декабря в 15:00")
        XCTAssertEqual(BackgroundSyncPlan.clearingText(at(1, 0, 5, year: 2027, month: 1), now: now, calendar: calendar),
                       "1 января 2027 в 0:05")
    }
}
