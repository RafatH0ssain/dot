import XCTest

@testable import DotCore

/// What the system JSON parsers do with a body nested a hundred thousand deep.
///
/// The providers hand the bytes of a stream event and of an error body straight
/// to `JSONSerialization` and `JSONDecoder` (the SSE error reader, the model
/// catalog, and the OpenAI and Anthropic stream loops), outside
/// `JSONValue.parse` and its own nesting ceiling. A body that nests a hundred
/// thousand arrays must be refused by Foundation itself, and quickly: if it
/// were read, the recursion that follows would be Dot's stack, not memory it
/// can fail to allocate.
///
/// This is a measurement of the system, not a ceiling of Dot's own: what
/// Foundation refuses is the OS's business. The assertion is only that each
/// entry point throws inside two seconds, so the call sites keep the parsers
/// they have. If a future OS reads such a body, this test fails and the call
/// sites need a depth check of their own before the parse.
final class FoundationJSONDepthTests: XCTestCase {
    /// The nesting depth of the body every test here feeds the parsers.
    private static let depth = 100_000

    /// The longest either entry point may take to refuse the body.
    private static let budget: TimeInterval = 2

    /// `[[[...0...]]]`, a hundred thousand brackets each way.
    private func deeplyNestedBody() -> Data {
        let text = String(repeating: "[", count: Self.depth)
            + "0"
            + String(repeating: "]", count: Self.depth)
        return Data(text.utf8)
    }

    /// `JSONSerialization.jsonObject` refuses the body instead of crashing.
    func testJSONSerializationRefusesADeeplyNestedBody() {
        let data = deeplyNestedBody()
        let started = Date()
        XCTAssertThrowsError(
            try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
            "JSONSerialization read a body nested \(Self.depth) deep"
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(
            elapsed,
            Self.budget,
            "JSONSerialization took \(elapsed)s to refuse a body nested \(Self.depth) deep"
        )
    }

    /// `JSONDecoder` refuses the body instead of recursing through it.
    ///
    /// The type is the shape the providers decode: a value that is either an
    /// array of itself or a number, so a body the decoder accepted would be
    /// walked to the bottom of the nesting.
    func testJSONDecoderRefusesADeeplyNestedBody() {
        let data = deeplyNestedBody()
        let started = Date()
        XCTAssertThrowsError(
            try JSONDecoder().decode(NestedValue.self, from: data),
            "JSONDecoder decoded a body nested \(Self.depth) deep"
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(
            elapsed,
            Self.budget,
            "JSONDecoder took \(elapsed)s to refuse a body nested \(Self.depth) deep"
        )
    }

    /// The refusal is the depth, not the type: the same decoder reads a body
    /// as deep as an argument really is.
    func testTheDecoderReadsAShallowBodyOfTheSameShape() throws {
        let value = try JSONDecoder().decode(NestedValue.self, from: Data("[[[0]]]".utf8))
        XCTAssertEqual(value.depth, 3)
    }

    /// The nested body is the text it claims to be, so the tests above measure
    /// the depth they say they do.
    func testTheNestedBodyIsTheDepthItClaims() {
        let text = String(decoding: deeplyNestedBody(), as: UTF8.self)
        XCTAssertEqual(text.utf8.count, Self.depth * 2 + 1)
        XCTAssertEqual(String(text.prefix(Self.depth)), String(repeating: "[", count: Self.depth))
        XCTAssertEqual(String(text.suffix(Self.depth)), String(repeating: "]", count: Self.depth))
        XCTAssertTrue(text.contains("0"))
    }
}

/// A JSON value nested as deep as the text it was decoded from.
///
/// This is the shape the providers' bodies have: an array of the same value,
/// or a number. An indirect enum keeps the recursion in the type, so a parser
/// that accepted the nesting would be walked to the bottom of it.
private indirect enum NestedValue: Decodable {
    case number(Int)
    case array([NestedValue])

    init(from decoder: Decoder) throws {
        if var container = try? decoder.unkeyedContainer() {
            var items: [NestedValue] = []
            while !container.isAtEnd {
                items.append(try container.decode(NestedValue.self))
            }
            self = .array(items)
            return
        }
        self = .number(try decoder.singleValueContainer().decode(Int.self))
    }

    /// How many arrays stand between this value and its number.
    var depth: Int {
        switch self {
        case .number: 0
        case .array(let items): 1 + (items.first?.depth ?? 0)
        }
    }
}
