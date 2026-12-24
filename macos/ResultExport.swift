import Foundation

/// CSV and JSON renderings of a result. PostgreSQL NULL arrives as the text
/// "NULL", which becomes an empty CSV field and a JSON null.
enum ResultExport {
    static func csv(headers: [String], rows: [[String]]) -> String {
        func field(_ value: String) -> String {
            value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" })
                ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
        }
        let lines = [headers.map(field).joined(separator: ",")]
            + rows.map { row in headers.indices.map { $0 < row.count && row[$0] != "NULL" ? field(row[$0]) : "" }.joined(separator: ",") }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Array of objects with the columns in query order.
    static func json(headers: [String], rows: [[String]]) -> String {
        func quoted(_ value: String) -> String {
            (try? JSONEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        }
        let objects = rows.map { row in
            "  {\n" + headers.indices.map { index in
                let value = index < row.count && row[index] != "NULL" ? quoted(row[index]) : "null"
                return "    \(quoted(headers[index])): \(value)"
            }.joined(separator: ",\n") + "\n  }"
        }
        return objects.isEmpty ? "[]" : "[\n" + objects.joined(separator: ",\n") + "\n]"
    }
}
