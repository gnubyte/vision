import XCTest
@testable import VisionHarnessCore

final class ContextWindowTests: XCTestCase {
    func testExactOllamaTags() {
        XCTAssertEqual(FallbackContextWindow.limit(for: "qwen3:8b"), 32_768)
        XCTAssertEqual(FallbackContextWindow.limit(for: "llama3.1:70b"), 131_072)
    }

    func testVendorPrefixesStripDown() {
        // "meta-llama/Llama-3.3-70B-Instruct" → base "Llama-3.3-70B-Instruct"
        // → lowercased → prefix "llama-3.3-" → 128k.
        XCTAssertEqual(FallbackContextWindow.limit(for: "meta-llama/Llama-3.3-70B-Instruct"), 131_072)
        XCTAssertEqual(FallbackContextWindow.limit(for: "openai/gpt-4o"), 128_000)
        XCTAssertEqual(FallbackContextWindow.limit(for: "gpt-4o-mini"), 128_000)
    }

    func testUnknownModelReturnsNil() {
        XCTAssertNil(FallbackContextWindow.limit(for: "my-custom-fine-tune-xyz"))
    }

    func testOllamaTagStrippedForPrefixMatch() {
        // "deepseek-r1:32b" is in the exact table; "deepseek-r1:14b" too.
        XCTAssertEqual(FallbackContextWindow.limit(for: "deepseek-r1:32b"), 65_536)
        // A tag not in the exact table should still match the family prefix.
        XCTAssertEqual(FallbackContextWindow.limit(for: "qwen3:60b"), 32_768)
    }

    func testQwen4IsA256kWindowNotTheDefault() {
        // Qwen 4 35B-A3B on the Spark: 256K native on every engine the Swapper runs it with. Before this entry an
        // unreported window fell to the 32K default.
        XCTAssertEqual(FallbackContextWindow.limit(for: "qwen4-35b-a3b"), 262_144)
        XCTAssertEqual(FallbackContextWindow.limit(for: "Qwen/Qwen4-35B-A3B-FP8"), 262_144)
        XCTAssertEqual(FallbackContextWindow.limit(for: "qwen4:35b"), 262_144)
        // Qwen3 keeps its own figure.
        XCTAssertEqual(FallbackContextWindow.limit(for: "qwen3-30b-a3b"), 32_768)
    }

    func testLlamaCppOnTheSparkReportsItsServedWindow() throws {
        // What the Spark's llama.cpp serve of qwen4-35b-a3b answered on /v1/models (2026-12-08): n_ctx is the 256K it
        // serves, n_ctx_train the 1M it was trained to.
        let json = #"""
            {"id":"qwen4-35b-a3b","aliases":["qwen4-35b-a3b"],"object":"model","owned_by":"llamacpp",
             "meta":{"vocab_type":2,"n_vocab":248320,"n_ctx":262144,"n_ctx_train":1048576,"n_embd":2048}}
            """#
        let entry = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(OpenAIClient.contextWindow(from: entry), 262_144)
        // Only the trained figure: not a window the server has room for.
        XCTAssertNil(OpenAIClient.contextWindow(from: ["meta": ["n_ctx_train": 1_048_576]]))
        XCTAssertNil(OpenAIClient.contextWindow(from: ["meta": ["n_ctx": 0]]))
    }

    func testMatchesModelToleratesVendorAndTags() {
        XCTAssertTrue(OpenAIClient.matchesModel("qwen3:8b", "qwen3:8b"))
        XCTAssertTrue(OpenAIClient.matchesModel("meta-llama/Llama-3.3-70B-Instruct",
                                                "Llama-3.3-70B-Instruct"))
        XCTAssertTrue(OpenAIClient.matchesModel("Llama-3.3-70B-Instruct",
                                                "meta-llama/Llama-3.3-70B-Instruct"))
        XCTAssertFalse(OpenAIClient.matchesModel("gpt-4o", "gpt-4o-mini"))
    }

    func testContextWindowFieldExtraction() {
        XCTAssertEqual(OpenAIClient.contextWindow(from: ["context": 131072]), 131_072)
        XCTAssertEqual(OpenAIClient.contextWindow(from: ["context_length": 32768]), 32_768)
        XCTAssertEqual(OpenAIClient.contextWindow(from: ["max_context_length": 128000]), 128_000)
        XCTAssertEqual(OpenAIClient.contextWindow(from: ["context_window": 200000]), 200_000)
        // SGLang's `/v1/models` reports this field (not `/get_model_info`'s
        // `context_len`) when the model was served behind a proxy that only
        // forwards the `/v1/*` surface.
        XCTAssertEqual(OpenAIClient.contextWindow(from: ["max_model_len": 1_000_000]), 1_000_000)
        XCTAssertNil(OpenAIClient.contextWindow(from: ["max_total_tokens": 262_144]))  // KV pool, not a window
        XCTAssertNil(OpenAIClient.contextWindow(from: ["id": "gpt-4o"]))
        // Zero / negative should be ignored, so a bogus 0 doesn't win.
        XCTAssertNil(OpenAIClient.contextWindow(from: ["context": 0]))
    }
}
