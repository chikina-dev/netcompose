import Domain
import Foundation

struct Variables {
    var values: [String: String]

    func expand(_ input: String, depth: Int = 0) throws -> String {
        guard depth < 24 else { throw Problem("Too many nested substitutions") }

        var text = input[...]
        var result = ""

        while let ch = text.popFirst() {
            guard ch == "$" else {
                result.append(ch)
                continue
            }
            if text.first == "$" {
                result.append("$")
                text.removeFirst()
                continue
            }

            let braced = text.first == "{"
            if braced { text.removeFirst() }
            guard let match = text.prefixMatch(of: /[a-zA-Z_][a-zA-Z_0-9]*/) else {
                if braced { throw Problem("Expected variable name") }
                result.append("$")
                continue
            }

            let name = String(match.0)
            text = text[match.range.upperBound...]
            let value = values[name]
            guard braced else {
                result += value ?? ""
                continue
            }

            var nested = 0
            let body = text.prefix { char in
                if char == "}" && nested == 0 { return false }
                if char == "{" { nested += 1 }
                if char == "}" { nested -= 1 }
                return true
            }

            text = text[body.endIndex...]
            guard text.popFirst() == "}" else { throw Problem("Unclosed variable \(name)") }
            if body.isEmpty {
                result += value ?? ""
                continue
            }

            var fallback = body
            let checkEmpty = fallback.first == ":"
            if checkEmpty { fallback.removeFirst() }
            let missing = value == nil || (checkEmpty && value == "")

            switch fallback.popFirst() {
            case "-": result += missing ? try expand(String(fallback), depth: depth + 1) : (value ?? "")
            case "+": result += missing ? "" : try expand(String(fallback), depth: depth + 1)

            case "?":
                guard !missing else { throw Problem("Missing required variable \(name): \(fallback)") }
                result += value ?? ""

            default: throw Problem("Unsupported substitution for \(name)")
            }
        }

        return result
    }


    static func load(from file: URL, environment: [String: String]) throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return environment }

        var vars = Variables(values: environment)
        for (i, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            .enumerated()
        {
            var raw = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty || raw.hasPrefix("#") { continue }
            if raw.hasPrefix("export ") { raw.removeFirst(7) }

            guard let split = raw.firstIndex(of: "=") else {
                throw Problem(".env:\(i+1): expected NAME=value")
            }
            let key = raw[..<split].trimmingCharacters(in: .whitespaces)
            guard key.wholeMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) != nil else {
                throw Problem(".env:\(i+1): invalid key")
            }
            if environment[key] != nil { continue }

            var val = raw[raw.index(after: split)...].trimmingCharacters(in: .whitespaces)
            if let quote = val.first, quote == "'" || quote == "\"" {
                guard let end = val.lastIndex(of: quote), end != val.startIndex else {
                    throw Problem(".env:\(i+1): unclosed quote")
                }

                val = String(val[val.index(after: val.startIndex)..<end])
                if quote == "'" {
                    vars.values[key] = val
                    continue
                }
                val = val.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(
                    of: "\\\"",
                    with: "\""
                )
            } else if let comment = val.range(of: " #") {
                val = val[..<comment.lowerBound].trimmingCharacters(in: .whitespaces)
            }

            vars.values[key] = try vars.expand(val)
        }

        return vars.values
    }
}


/// Compose string commands are tokenized, never executed by a host shell.
func words(_ line: String) throws -> [String] {
    var args = [String]()
    var word = ""
    var quote: Character?
    var escaped = false
    var started = false

    for c in line {
        if escaped {
            word.append(c)
            escaped = false
        } else if c == "\\" && quote != "'" {
            escaped = true
            started = true
        } else if let delimiter = quote {
            if c == delimiter {
                quote = nil
            } else {
                word.append(c)
            }
        } else if c == "\"" || c == "'" {
            quote = c
            started = true
        } else if c.isWhitespace {
            if started {
                args.append(word)
                word = ""
                started = false
            }
        } else {
            started = true
            word.append(c)
        }
    }

    guard !escaped, quote == nil else { throw Problem("Unclosed quote or escape") }
    if started { args.append(word) }
    return args
}
