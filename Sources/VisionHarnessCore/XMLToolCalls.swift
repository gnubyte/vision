import Foundation

// MARK: - XML tool-call parser (Qwen / DeepSeek / Cline compatibility)
//
// Not every OpenAI-compatible backend (Ollama, LM Studio, some vLLM + Qwen
// setups) returns native `tool_calls`. Many Qwen-class models instead emit
// tool calls inline in the text using an XML convention such as:
//
//     <function=read_file>
//       <parameter=file_path>src/main.swift</parameter>
//       <parameter>start_line>1</parameter>
//     </function>
//
// or the Cline style:
//
//     <tool_name>read_file</tool_name>
//     <parameter_name>file_path</parameter_name>
//     src/main.swift
//     </tool_name>
//
// or the Hermes convention of Qwen's general chat models (the Coder models
// write the `<function=…>` form above), which reaches the text when the
// server's tool-call parser is off (llama.cpp without --jinja, vLLM without
// --enable-auto-tool-choice, some LM Studio and Ollama builds):
//
//     <tool_call>
//     {"name": "mouse", "arguments": {"x": 512, "y": 300}}
//     </tool_call>
//
// `OpenAIClient` runs the completed assistant text through this parser whenever
// the stream finished with zero native `tool_calls` but the text contains a
// recognizable block, so the same model can drive tools on either convention.
// Before this read the Hermes form, such a reply ran no tool at all and the run
// ended as if the model had finished — a model that "stops in the middle".
// Text inside <think>…</think> is never read as a call. Values written as text
// (`<parameter=x>512</parameter>`) are typed by the tool's own schema
// (`calls(in:tools:)`), so `x` arrives as the number the tool expects.
//
// NOTE: tag strings are assembled from angle-bracket characters built at
// runtime (LT/GT). This keeps the source free of literal `<tag>...</tag>`
// sequences and matches the idiom already used in `WebFetchTool.htmlToText`.

/// One tool call recovered from text.
public struct ParsedXMLToolCall: Sendable, Hashable {
    public let name: String
    /// Decoded key/value arguments (stringified).
    public let arguments: [String: String]
    /// The arguments as the model wrote them, when it wrote them as a JSON object (the `<tool_call>` form): typed
    /// already, so they are passed on as they are.
    public var json: String? = nil

    /// JSON object of the arguments, ready to hand to a `ToolCall`.
    public var argumentsJSON: JSONString {
        if let json { return JSONString(json) }
        guard !arguments.isEmpty else { return JSONString("{}") }
        do {
            let obj = arguments.mapValues { $0 as Any }
            let data = try JSONSerialization.data(withJSONObject: [String: Any].init(uniqueKeysWithValues: obj.map { ($0, $1) }), options: [.sortedKeys])
            return JSONString(String(decoding: data, as: UTF8.self))
        } catch {
            return JSONString("{}")
        }
    }
}

public enum XMLToolCalls {
    /// Angle brackets, built at runtime.
    static let LT = String(UnicodeScalar(60))   // <
    static let GT = String(UnicodeScalar(62))   // >

    /// Parse every tool block out of `text`. Returns `[]` when nothing matches.
    /// The `<function=name>...<parameter=k>v</parameter>...</function>`,
    /// the `<tool_name>NAME</tool_name><parameter_name>KEY</parameter_name>VALUE</tool_name>`
    /// and the `<tool_call>{"name": …, "arguments": {…}}</tool_call>` conventions are understood.
    /// Thinking (`<think>…</think>`) is skipped: a call the model only considered is not made.
    public static func parse(_ text: String) -> [ParsedXMLToolCall] {
        let text = withoutThinking(text)
        var out: [ParsedXMLToolCall] = []
        out.append(contentsOf: parseFunctionStyle(text))
        out.append(contentsOf: parseToolNameStyle(text))
        out.append(contentsOf: parseHermesStyle(text))
        return out
    }

    /// Quick check: does `text` carry at least one recognizable tool block?
    public static func containsBlock(_ text: String) -> Bool {
        !parse(text).isEmpty
    }

    /// The calls in a reply, ready for the engine: every tagged block `parse` finds — or, when there is none, a reply
    /// that is nothing but one JSON call (`{"name": "screenshot", "arguments": {}}`) naming one of `tools` — with
    /// arguments written as text typed by that tool's schema ("512" becomes 512 for an integer, `["cmd+s"]` an array).
    public static func calls(in text: String, tools: [ToolSpec]) -> [(name: String, arguments: JSONString)] {
        var parsed = parse(text)
        if parsed.isEmpty, let bare = bareJSONCall(text), tools.contains(where: { $0.name == bare.name }) {
            parsed = [bare]
        }
        return parsed.map { call in
            if call.json != nil { return (call.name, call.argumentsJSON) }
            let schema = tools.first { $0.name == call.name }?.parameters
            return (call.name, typedArguments(call.arguments, schema: schema))
        }
    }

    // MARK: <tool_call>{json}</tool_call>

    private static func parseHermesStyle(_ text: String) -> [ParsedXMLToolCall] {
        let open = LT + "tool_call" + GT          // <tool_call>
        let close = LT + "/tool_call" + GT        // </tool_call>
        var result: [ParsedXMLToolCall] = []
        var searchFrom = text.startIndex
        while let start = text.range(of: open, range: searchFrom..<text.endIndex) {
            // No closing tag: the reply was cut off mid-call, and half a call is not run.
            guard let end = text.range(of: close, range: start.upperBound..<text.endIndex) else { break }
            if let call = jsonCall(String(text[start.upperBound..<end.lowerBound])) { result.append(call) }
            searchFrom = end.upperBound
        }
        return result
    }

    /// The whole reply (thinking aside) as one JSON call, or nil. JSON in a code fence is something shown, not a call.
    static func bareJSONCall(_ text: String) -> ParsedXMLToolCall? {
        let reply = withoutThinking(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return reply.hasPrefix("{") ? jsonCall(reply) : nil
    }

    /// `{"name": …, "arguments": {…}}` — also with "parameters" for "arguments", arguments sent as a JSON string, and
    /// the object inside a ```json fence. Nil for anything else.
    static func jsonCall(_ body: String) -> ParsedXMLToolCall? {
        var trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("```") {
            trimmed = trimmed.components(separatedBy: "\n").dropFirst().joined(separator: "\n")
            if trimmed.hasSuffix("```") { trimmed = String(trimmed.dropLast(3)) }
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any],
              let name = (object["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty
        else { return nil }
        var arguments: Any = object["arguments"] ?? object["parameters"] ?? [String: Any]()
        if let text = arguments as? String {
            let inner = text.trimmingCharacters(in: .whitespacesAndNewlines)
            arguments = inner.isEmpty ? [String: Any]() : ((try? JSONSerialization.jsonObject(with: Data(inner.utf8))) as Any)
        }
        guard let fields = arguments as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return nil }
        return ParsedXMLToolCall(name: name, arguments: fields.mapValues(Self.text(of:)),
                                 json: String(decoding: data, as: UTF8.self))
    }

    /// A JSON value as text: strings as they are, everything else as JSON.
    private static func text(of value: Any) -> String {
        if let string = value as? String { return string }
        #if canImport(Darwin)
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? "true" : "false"
        }
        #else
        if let flag = value as? Bool { return flag ? "true" : "false" }
        #endif
        if let number = value as? NSNumber { return number.stringValue }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            return String(decoding: data, as: UTF8.self)
        }
        return "\(value)"
    }

    // MARK: Typing text values by the tool's schema

    /// Arguments written as text, as the JSON object the tool expects: a value is converted only when the schema
    /// names a non-string type for it and the text really is one; anything else stays the text it was.
    static func typedArguments(_ arguments: [String: String], schema: String?) -> JSONString {
        guard !arguments.isEmpty else { return JSONString("{}") }
        let types = propertyTypes(schema)
        var fields: [String: Any] = [:]
        for (key, value) in arguments { fields[key] = typedValue(value, type: types[key]) }
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else {
            return ParsedXMLToolCall(name: "", arguments: arguments).argumentsJSON
        }
        return JSONString(String(decoding: data, as: UTF8.self))
    }

    /// Property name → JSON type, from a tool's parameter schema (`"type": ["integer", "null"]` reads as integer).
    static func propertyTypes(_ schema: String?) -> [String: String] {
        guard let schema,
              let object = (try? JSONSerialization.jsonObject(with: Data(schema.utf8))) as? [String: Any],
              let properties = object["properties"] as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (key, value) in properties {
            guard let property = value as? [String: Any] else { continue }
            if let type = property["type"] as? String {
                out[key] = type
            } else if let types = property["type"] as? [String], let type = types.first(where: { $0 != "null" }) {
                out[key] = type
            }
        }
        return out
    }

    static func typedValue(_ text: String, type: String?) -> Any {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case "integer":
            if let int = Int(trimmed) { return int }
            if let double = Double(trimmed), double.isFinite, double == double.rounded(), abs(double) < 1e15 {
                return Int(double)
            }
        case "number":
            if let int = Int(trimmed) { return int }
            if let double = Double(trimmed), double.isFinite { return double }
        case "boolean":
            switch trimmed.lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: break
            }
        case "array":
            if let parsed = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)), parsed is [Any] { return parsed }
        case "object":
            if let parsed = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)), parsed is [String: Any] {
                return parsed
            }
        default:
            break
        }
        return text
    }

    // MARK: Thinking

    /// The text without `<think>…</think>` blocks — and without the reasoning before a lone `</think>`, which is how
    /// a reply reads when the chat template opened the block itself.
    static func withoutThinking(_ text: String) -> String {
        let open = LT + "think" + GT, close = LT + "/think" + GT
        var out = text
        while let end = out.range(of: close) {
            let start = out.range(of: open, range: out.startIndex..<end.lowerBound)?.lowerBound ?? out.startIndex
            out.removeSubrange(start..<end.upperBound)
        }
        return out
    }

    // MARK: <function=name> / <parameter=key>

    private static func parseFunctionStyle(_ text: String) -> [ParsedXMLToolCall] {
        let openPrefix = LT + "function="          // <function=
        let paramOpen = LT + "parameter="          // <parameter=
        let paramClose = LT + "/parameter" + GT    // </parameter>
        let blockClose = LT + "/function" + GT     // </function>

        var result: [ParsedXMLToolCall] = []
        var searchFrom = text.startIndex
        while let open = text.range(of: openPrefix, range: searchFrom..<text.endIndex) {
            // Tool name: from after "function=" to the next ">"
            guard let gtPos = text[open.upperBound...].firstIndex(of: GT.first!) else {
                searchFrom = open.upperBound; continue
            }
            let name = String(text[open.upperBound..<gtPos]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, let closePos = text.range(of: blockClose, range: gtPos..<text.endIndex) else {
                searchFrom = open.upperBound; continue
            }
            let body = String(text[text.index(after: gtPos)..<closePos.lowerBound])
            result.append(ParsedXMLToolCall(name: name, arguments: extractParams(body, paramOpen: paramOpen, paramClose: paramClose)))
            searchFrom = closePos.upperBound
        }
        return result
    }

    private static func extractParams(_ body: String, paramOpen: String, paramClose: String) -> [String: String] {
        var out: [String: String] = [:]
        var searchFrom = body.startIndex
        while let open = body.range(of: paramOpen, range: searchFrom..<body.endIndex) {
            guard let gtPos = body[open.upperBound...].firstIndex(of: GT.first!) else { break }
            let key = String(body[open.upperBound..<gtPos]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, let closePos = body.range(of: paramClose, range: gtPos..<body.endIndex) else {
                searchFrom = open.upperBound; continue
            }
            out[key] = String(body[body.index(after: gtPos)..<closePos.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            searchFrom = closePos.upperBound
        }
        return out
    }

    // MARK: <tool_name>NAME</tool_name> / <parameter_name>KEY</parameter_name>VALUE

    private static func parseToolNameStyle(_ text: String) -> [ParsedXMLToolCall] {
        let blockOpen = LT + "tool_name" + GT      // <tool_name>
        let blockClose = LT + "/tool_name" + GT    // </tool_name>
        let paramOpen = LT + "parameter_name" + GT // <parameter_name>
        let paramClose = LT + "/parameter_name" + GT

        var result: [ParsedXMLToolCall] = []
        var searchFrom = text.startIndex
        while let open = text.range(of: blockOpen, range: searchFrom..<text.endIndex) {
            guard let closePos = text.range(of: blockClose, range: open.upperBound..<text.endIndex) else { break }
            let body = String(text[open.upperBound..<closePos.lowerBound])
            // Tool name = first line(s) before the first <parameter_name>.
            let nameStart = body.startIndex
            let nameEnd = body.range(of: paramOpen)?.lowerBound ?? body.endIndex
            var name = String(body[nameStart..<nameEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            // The tool name itself may be wrapped: keep only the first token/line.
            if let firstNewline = name.firstIndex(of: "\n") {
                name = String(name[..<firstNewline]).trimmingCharacters(in: .whitespaces)
            }
            guard !name.isEmpty else { searchFrom = closePos.upperBound; continue }

            var args: [String: String] = [:]
            // Keys come from <parameter_name>K</parameter_name>; value is the
            // text after that, up to the next <parameter_name> (or block end).
            var argsFrom = nameEnd
            while let pOpen = body.range(of: paramOpen, range: argsFrom..<body.endIndex) {
                guard let pClose = body.range(of: paramClose, range: pOpen.upperBound..<body.endIndex) else { break }
                let key = String(body[pOpen.upperBound..<pClose.lowerBound]).trimmingCharacters(in: .whitespaces)
                let valStart = pClose.upperBound
                let valEnd = body.range(of: paramOpen, range: valStart..<body.endIndex)?.lowerBound ?? body.endIndex
                let value = String(body[valStart..<valEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !key.isEmpty { args[key] = value }
                argsFrom = valEnd
            }
            result.append(ParsedXMLToolCall(name: name, arguments: args))
            searchFrom = closePos.upperBound
        }
        return result
    }
}