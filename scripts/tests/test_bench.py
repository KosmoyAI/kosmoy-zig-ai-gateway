import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from bench import bench_settings, parse_wrk  # noqa: E402
from bench_support import invalid_reasons, request_body, validate_response  # noqa: E402
from unittest.mock import patch  # noqa: E402


class ProtocolTests(unittest.TestCase):
    def test_rust_exception_only_allows_absent_buffered_object(self):
        event = {"model": "mock-chat", "choices": [{"index": 0,
                 "message": {"content": "OK"}, "finish_reason": "stop"}],
                 "usage": {"prompt_tokens": 3, "completion_tokens": 1, "total_tokens": 4}}
        def validate(value, allow=True):
            return validate_response(json.dumps(value).encode(), "application/json", False,
                                     {"mock-chat"}, allow_missing_object=allow)
        self.assertEqual(validate(event)["content"], "OK")
        with self.assertRaises(ValueError):
            validate(event, False)
        for change in ({"object": "wrong"}, {"object": None}, {"model": "wrong"},
                       {"error": "failed"}, {"choices": []}, {"usage": {"total_tokens": 99}}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                validate(dict(event, **change))
        chunk = self.event()
        chunk.pop("object")
        with self.assertRaises(ValueError):
            validate_response(self.stream(chunk), "text/event-stream", True, {"mock-chat"}, allow_missing_object=True)

    def event(self, **updates):
        return {"model": "mock-chat", "object": "chat.completion.chunk",
                "choices": [{"index": 0, "delta": {"content": "OK"}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 3, "completion_tokens": 1, "total_tokens": 4}, **updates}

    def stream(self, event=None):
        return ("data: " + json.dumps(event or self.event()) + "\n\ndata: [DONE]\n\n").encode()

    def validate(self, data):
        return validate_response(data, "text/event-stream", True, {"mock-chat"})

    def test_stream_requires_completion_and_terminal_event(self):
        self.assertEqual(self.validate(self.stream())["content"], "OK")
        for invalid in (self.stream().replace(b"data: [DONE]\n\n", b""),
                        self.stream()[:-1], self.stream() + b'data: {}\n\n',
                        self.stream(self.event(choices=[]))):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.validate(invalid)

    def test_200_error_wrong_model_and_usage_are_rejected(self):
        for event in ({"error": "upstream failed"}, self.event(model="wrong"),
                      self.event(usage={"prompt_tokens": 3, "completion_tokens": 1, "total_tokens": 99})):
            with self.subTest(event=event), self.assertRaises(ValueError):
                self.validate(self.stream(event))
        with self.assertRaises(ValueError):
            validate_response(b"<html>OK</html>", "text/html", False, {"mock-chat"})

    def test_body_is_valid_json_above_inline_threshold(self):
        body = request_body('quoted"model', 50, True, 16384)
        self.assertGreater(len(json.dumps(body)), 8192)
        self.assertEqual(body["stream_options"], {"include_usage": True})

    def test_mock_key_is_derived_without_real_provider_settings(self):
        with patch.dict("os.environ", {"KOSMOY_BENCH_UPSTREAM": "mock", "KOSMOY_BENCH_MOCK_API_KEY": "fixture-only"}, clear=True):
            self.assertEqual(bench_settings()["KOSMOY_BENCH_PROVIDER_API_KEY"], "fixture-only")

    def test_timeouts_and_missing_validation_invalidate_load(self):
        raw = "  100 requests in 1.00s, 1MB read\nRequests/sec: 100\n 50% 1ms\n 99% 2ms\n"
        self.assertIn("response validation count mismatch", invalid_reasons(parse_wrk(raw)))
        raw += "Bench validation: responses 100, http 0, protocol 0\n"
        self.assertEqual(invalid_reasons(parse_wrk(raw)), [])
        raw += "Socket errors: connect 0, read 0, write 0, timeout 100\n"
        self.assertIn("socket errors/timeouts", invalid_reasons(parse_wrk(raw)))

    def test_bifrost_workload_cannot_silently_change_token_count(self):
        with patch.dict("os.environ", {"KOSMOY_BENCH_UPSTREAM": "mock", "KOSMOY_BENCH_COMPARE": "bifrost"}, clear=True):
            self.assertEqual(bench_settings()["KOSMOY_BENCH_MAX_TOKENS"], "16")
            with patch.dict("os.environ", {"KOSMOY_BENCH_MAX_TOKENS": "1"}), self.assertRaises(SystemExit):
                bench_settings()


if __name__ == "__main__":
    unittest.main()
