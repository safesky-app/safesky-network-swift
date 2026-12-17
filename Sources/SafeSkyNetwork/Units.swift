/// Unit conversions between the units of the Network API and the units pilots read.
///
/// The API speaks metres for altitude, metres per second for ground speed and vertical rate, and metres for
/// distance; a cockpit shows feet, knots, feet per minute and nautical miles. Each function converts one way,
/// exactly, with no rounding: round only when you display.
///
/// ```swift
/// Position(..., altitude: Units.feetToMetres(2500), groundSpeed: Units.knotsToMetresPerSecond(90))
/// ```
public enum Units {
    private static let metresPerFoot = 0.3048
    private static let metresPerSecondPerKnot = 1852.0 / 3600.0
    private static let metresPerSecondPerFootPerMinute = 0.3048 / 60.0
    private static let kilometresPerNauticalMile = 1.852

    /// Feet to metres, for an altitude.
    public static func feetToMetres(_ feet: Double) -> Double { feet * metresPerFoot }

    /// Metres to feet, for an altitude.
    public static func metresToFeet(_ metres: Double) -> Double { metres / metresPerFoot }

    /// Knots to metres per second, for a ground speed.
    public static func knotsToMetresPerSecond(_ knots: Double) -> Double { knots * metresPerSecondPerKnot }

    /// Metres per second to knots, for a ground speed.
    public static func metresPerSecondToKnots(_ metresPerSecond: Double) -> Double {
        metresPerSecond / metresPerSecondPerKnot
    }

    /// Feet per minute to metres per second, for a vertical rate.
    public static func feetPerMinuteToMetresPerSecond(_ feetPerMinute: Double) -> Double {
        feetPerMinute * metresPerSecondPerFootPerMinute
    }

    /// Metres per second to feet per minute, for a vertical rate.
    public static func metresPerSecondToFeetPerMinute(_ metresPerSecond: Double) -> Double {
        metresPerSecond / metresPerSecondPerFootPerMinute
    }

    /// Kilometres to nautical miles, for a distance.
    public static func kilometresToNauticalMiles(_ kilometres: Double) -> Double {
        kilometres / kilometresPerNauticalMile
    }

    /// Nautical miles to kilometres, for a distance.
    public static func nauticalMilesToKilometres(_ nauticalMiles: Double) -> Double {
        nauticalMiles * kilometresPerNauticalMile
    }
}
