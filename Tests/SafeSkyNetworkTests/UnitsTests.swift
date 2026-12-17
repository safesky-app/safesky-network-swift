// The unit conversions: the reference values every library checks, and the round trips.

import XCTest
import SafeSkyNetwork

final class UnitsTests: XCTestCase {

    func testReferenceValues() {
        XCTAssertEqual(Units.feetToMetres(1000), 304.8, accuracy: 1e-9)
        XCTAssertEqual(Units.metresToFeet(304.8), 1000, accuracy: 1e-9)
        XCTAssertEqual(Units.knotsToMetresPerSecond(100), 51.444444444, accuracy: 1e-6)
        XCTAssertEqual(Units.metresPerSecondToKnots(51.444444444), 100, accuracy: 1e-6)
        XCTAssertEqual(Units.feetPerMinuteToMetresPerSecond(500), 2.54, accuracy: 1e-9)
        XCTAssertEqual(Units.metresPerSecondToFeetPerMinute(2.54), 500, accuracy: 1e-9)
        XCTAssertEqual(Units.kilometresToNauticalMiles(1.852), 1, accuracy: 1e-9)
        XCTAssertEqual(Units.nauticalMilesToKilometres(10), 18.52, accuracy: 1e-9)
    }

    func testRoundTripsZeroAndNegativeIncluded() {
        for value in [0.0, 1.0, 2500.0, -3.5] {
            XCTAssertEqual(Units.metresToFeet(Units.feetToMetres(value)), value, accuracy: 1e-9)
            XCTAssertEqual(Units.metresPerSecondToKnots(Units.knotsToMetresPerSecond(value)), value, accuracy: 1e-9)
            XCTAssertEqual(Units.metresPerSecondToFeetPerMinute(Units.feetPerMinuteToMetresPerSecond(value)), value,
                           accuracy: 1e-9)
            XCTAssertEqual(Units.nauticalMilesToKilometres(Units.kilometresToNauticalMiles(value)), value,
                           accuracy: 1e-9)
        }
    }
}
