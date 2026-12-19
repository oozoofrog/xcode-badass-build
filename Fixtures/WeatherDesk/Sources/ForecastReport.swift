import Foundation

struct ForecastReport {
    var summary: String {
        let stations = [
            Station01.hourlyTemperatures,
            Station02.hourlyTemperatures,
            Station03.hourlyTemperatures,
            Station04.hourlyTemperatures,
            Station05.hourlyTemperatures,
            Station06.hourlyTemperatures,
            Station07.hourlyTemperatures,
            Station08.hourlyTemperatures,
            Station09.hourlyTemperatures,
            Station10.hourlyTemperatures,
            Station11.hourlyTemperatures,
            Station12.hourlyTemperatures,
            Station13.hourlyTemperatures,
            Station14.hourlyTemperatures,
            Station15.hourlyTemperatures,
            Station16.hourlyTemperatures,
            Station17.hourlyTemperatures,
            Station18.hourlyTemperatures,
            Station19.hourlyTemperatures,
            Station20.hourlyTemperatures
        ]
        let readings = stations.flatMap { $0 }
        let label = Bundle.main.url(forResource: "Forecast", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "missing forecast"
        let identifier = Bundle.main.bundleIdentifier ?? "missing identifier"
        return "\(identifier) | \(label) | \(readings.count) samples | sum=\(readings.reduce(0, +)) | revision=\(ForecastRevision.value)"
    }
}
