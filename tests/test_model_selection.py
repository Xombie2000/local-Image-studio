"""Discovery and explicit helper routing, without loading inference models."""
import io
import json
import os
import sys
import unittest
from unittest import mock
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import backend_v2 as backend


class ModelSelectionTests(unittest.TestCase):
    def test_lm_studio_runtime_starts_and_stops_only_owned_processes(self):
        runtime = backend.LMStudioRuntime(Path("/fake/lms"))
        endpoint_states = iter([False, False, True])
        with patch.object(runtime, "endpoint_available", side_effect=lambda: next(endpoint_states)), \
             patch.object(runtime, "status", return_value=False), \
             patch.object(runtime, "action", return_value=True) as action, \
             patch.object(Path, "is_file", return_value=True), \
             patch.object(os, "access", return_value=True):
            self.assertTrue(runtime.ensure_started("lms"))
            self.assertTrue(runtime.started_daemon)
            self.assertTrue(runtime.started_server)
            runtime.shutdown()
        self.assertEqual(action.call_args_list, [
            mock.call("daemon", "up", "--json"),
            mock.call("server", "start", "--port", "1234", "--bind", "127.0.0.1"),
            mock.call("server", "stop", timeout=8),
            mock.call("daemon", "down", timeout=8),
        ])

    def test_lm_studio_runtime_leaves_existing_server_running(self):
        runtime = backend.LMStudioRuntime(Path("/fake/lms"))
        with patch.object(runtime, "endpoint_available", return_value=True), \
             patch.object(runtime, "action") as action:
            self.assertTrue(runtime.ensure_started())
            runtime.shutdown()
        action.assert_not_called()

    def test_running_external_provider_prevents_lm_studio_launch(self):
        runtime = backend.LMStudioRuntime(Path("/fake/lms"))
        with patch.object(runtime, "provider_available", side_effect=lambda provider: provider == "ollama"), \
             patch.object(runtime, "action") as action:
            self.assertTrue(runtime.ensure_started())
            self.assertTrue(runtime.ensure_started("ollama"))
        action.assert_not_called()

    def test_unavailable_external_preference_does_not_launch_lm_studio(self):
        runtime = backend.LMStudioRuntime(Path("/fake/lms"))
        with patch.object(runtime, "provider_available", return_value=False), \
             patch.object(runtime, "ensure_omlx_started", return_value=False) as omlx_start, \
             patch.object(runtime, "action") as action:
            self.assertFalse(runtime.ensure_started("omlx"))
        omlx_start.assert_called_once_with()
        action.assert_not_called()

    def test_omlx_start_uses_its_managed_cli(self):
        runtime = backend.LMStudioRuntime(Path("/fake/lms"))
        with patch.object(runtime, "provider_available", side_effect=[False, True]), \
             patch.object(Path, "is_file", return_value=True), patch.object(os, "access", return_value=True), \
             patch.object(backend.subprocess, "run") as run:
            self.assertTrue(runtime.ensure_started("omlx"))
            runtime.shutdown()
        self.assertEqual(run.call_args.args[0], [str(backend.OMLX_CLI), "start", "--timeout", "15"])
        self.assertEqual(run.call_count, 1)

    def test_healthy_omlx_is_reused_without_starting_again(self):
        runtime = backend.LMStudioRuntime(Path("/fake/lms"))
        with patch.object(runtime, "provider_available", return_value=True), \
             patch.object(runtime, "ensure_omlx_started") as start:
            self.assertTrue(runtime.ensure_started("omlx"))
        start.assert_not_called()

    def test_authentication_header_is_local_to_omlx(self):
        with patch.object(Path, "read_text", return_value=json.dumps({"auth": {"api_key": "test-key"}})):
            omlx = backend.local_openai_request("http://127.0.0.1:8000/v1/models")
            lms = backend.local_openai_request("http://127.0.0.1:1234/v1/models")
        self.assertEqual(omlx.get_header("Authorization"), "Bearer test-key")
        self.assertNotIn("Authorization", omlx.headers)
        self.assertIsNone(lms.get_header("Authorization"))

    def test_parent_watchdog_requests_shutdown_after_reparenting(self):
        backend.SHUTTING_DOWN.clear()
        with mock.patch.object(backend.os, "getppid", return_value=999), mock.patch.object(
            backend, "request_shutdown"
        ) as shutdown:
            backend.watch_parent(parent_pid=123, poll_interval=0)
        shutdown.assert_called_once_with()

    def test_discovery_merges_providers_filters_non_chat_and_keeps_duplicate_ids(self):
        lms_items = [{"id": name} for name in ["qwen/qwen3-4b-2507", "flux2", "text-embedding-nomic", "qwen/qwen3-4b-2507"]]
        lms_items += [{"id": "unknown", "type": "embedding"}, {"id": "custom-chat", "capabilities": ["chat"]}]
        omlx_items = [{"id": "qwen/qwen3-4b-2507"}, {"id": "google/gemma-4"}, {"id": "audio", "capabilities": ["audio"]}]
        ollama_items = [{"id": "qwen3:8b"}, {"id": "nomic-embed-text"}]

        def response_for(url, *_args, **_kwargs):
            items = lms_items if ":1234/" in url else omlx_items if ":8000/" in url else ollama_items
            return io.BytesIO(json.dumps({"data": items}).encode())

        with patch.object(backend.LMStudioPromptHelper, "request", side_effect=response_for):
            self.assertEqual(backend.LMStudioPromptHelper.available_models(), [
                "lms::qwen/qwen3-4b-2507",
                "lms::custom-chat",
                "omlx::qwen/qwen3-4b-2507",
                "omlx::google/gemma-4",
                "ollama::qwen3:8b",
            ])

    def test_discovery_tolerates_either_server_being_offline(self):
        payload = io.BytesIO(json.dumps({"data": [{"id": "local-chat"}]}).encode())

        def only_omlx(url, *_args, **_kwargs):
            if ":8000/" not in url:
                raise OSError("Other provider is offline")
            return payload

        with patch.object(backend.LMStudioPromptHelper, "request", side_effect=only_omlx):
            self.assertEqual(backend.LMStudioPromptHelper.available_models(), ["omlx::local-chat"])

    def test_ollama_selection_routes_through_openai_compatible_endpoint(self):
        helper = backend.LMStudioPromptHelper()
        payload = {"choices": [{"message": {"content": "A cat on a fence."}, "finish_reason": "stop"}]}
        selection = "ollama::qwen3:8b"
        with patch.object(helper, "available_models", return_value=[selection]), \
             patch.object(helper, "request", return_value=io.BytesIO(json.dumps(payload).encode())) as request:
            result = helper.improve("cat", "normal", model_id=selection)
        self.assertEqual(request.call_args.args[0], "http://127.0.0.1:11434/v1/chat/completions")
        self.assertEqual(json.loads(request.call_args.args[1])["model"], "qwen3:8b")
        self.assertEqual(result.model, selection)

    def test_preferred_model_uses_discovered_exact_id(self):
        self.assertEqual(backend.LMStudioPromptHelper.choose_model(["qwen3.6-35b-a3b-mlx", "qwen/qwen3-4b-2507"]), "qwen/qwen3-4b-2507")

    def test_explicit_model_reaches_completion(self):
        helper = backend.LMStudioPromptHelper()
        payload = {"choices": [{"message": {"content": "A cat on a fence."}, "finish_reason": "stop"}], "usage": {"completion_tokens": 8}}
        with patch.object(helper, "available_models", return_value=["qwen/qwen3-4b-2507", "google/gemma-4"]), patch.object(helper, "request", return_value=io.BytesIO(json.dumps(payload).encode())) as request:
            result = helper.improve("cat", "normal", model_id="google/gemma-4")
        self.assertEqual(json.loads(request.call_args.args[1])["model"], "google/gemma-4")
        self.assertEqual(result.model, "google/gemma-4")
        self.assertEqual(result.token_count, 8)

    def test_lms_qwen35_reserves_completion_budget_for_prompt(self):
        helper = backend.LMStudioPromptHelper()
        selection = "lms::qwen/qwen3.5-4b"
        payload = {"choices": [{"message": {"content": "A cat on a fence."}, "finish_reason": "stop"}]}
        with patch.object(helper, "available_models", return_value=[selection]), \
             patch.object(helper, "request", return_value=io.BytesIO(json.dumps(payload).encode())) as request:
            result = helper.improve("cat", "normal", model_id=selection)
        sent = json.loads(request.call_args.args[1])
        self.assertEqual(sent["reasoning_effort"], "none")
        self.assertEqual(sent["max_tokens"], 350)
        self.assertEqual(result.model, selection)

    def test_japanese_translation_protects_terms_and_signage(self):
        helper = backend.LMStudioPromptHelper()
        original = 'シマエナガの隣に「東京駅」と書かれた看板'
        answered = '[[LIS_TEXT_0]] beside a sign reading [[LIS_TEXT_1]].'
        payload = {"choices": [{"message": {"content": answered}, "finish_reason": "stop"}]}
        with patch.object(helper, "available_models", return_value=[backend.JAPANESE_TRANSLATION_MODEL]), \
             patch.object(helper, "request", return_value=io.BytesIO(json.dumps(payload).encode())) as request:
            result = helper.translate_japanese(original)
        sent = json.loads(request.call_args.args[1])
        self.assertEqual(sent["model"], "Qwen3.5-4B-MLX-4bit")
        self.assertEqual(request.call_args.args[0], "http://127.0.0.1:8000/v1/chat/completions")
        self.assertEqual(sent["reasoning_effort"], "none")
        self.assertEqual(sent["messages"][1]["content"], '[[LIS_TEXT_0]]の隣に[[LIS_TEXT_1]]と書かれた看板')
        self.assertIn("Hokkaido long-tailed tit", result.prompt)
        self.assertIn("「東京駅」", result.prompt)
        self.assertEqual(result.model, backend.JAPANESE_TRANSLATION_MODEL)

    def test_japanese_translation_respects_explicit_lm_studio_provider(self):
        helper = backend.LMStudioPromptHelper()
        selection = backend.JAPANESE_TRANSLATION_MODELS["lms"]
        payload = {"choices": [{"message": {"content": "A cool blue bird."}, "finish_reason": "stop"}]}
        with patch.object(helper, "available_models", return_value=[backend.JAPANESE_TRANSLATION_MODEL, selection]), \
             patch.object(helper, "request", return_value=io.BytesIO(json.dumps(payload).encode())) as request:
            result = helper.translate_japanese("青いカッコいい鳥", model_id=selection)
        self.assertEqual(request.call_args.args[0], "http://127.0.0.1:1234/v1/chat/completions")
        self.assertEqual(result.model, selection)

    def test_japanese_translation_rejects_lost_signage(self):
        helper = backend.LMStudioPromptHelper()
        payload = {"choices": [{"message": {"content": 'A sign reading Tokyo Station.'}, "finish_reason": "stop"}]}
        with patch.object(helper, "available_models", return_value=[backend.JAPANESE_TRANSLATION_MODEL]), \
             patch.object(helper, "request", return_value=io.BytesIO(json.dumps(payload).encode())):
            with self.assertRaisesRegex(RuntimeError, "Japanese translation failed"):
                helper.translate_japanese('「東京駅」と書かれた看板')

    def test_detect_japanese_description_but_not_quoted_artwork_text(self):
        self.assertTrue(backend.needs_japanese_translation("シマエナガ"))
        self.assertTrue(backend.needs_japanese_translation("東京駅"))
        self.assertFalse(backend.needs_japanese_translation('A blue bird next to a sign reading "東京駅"'))
        self.assertFalse(backend.needs_japanese_translation("A blue bird"))

    def test_omlx_selection_routes_raw_model_id_to_omlx(self):
        helper = backend.LMStudioPromptHelper()
        payload = {"choices": [{"message": {"content": "A cat on a fence."}, "finish_reason": "stop"}]}
        selection = "omlx::qwen/local-chat"
        with patch.object(helper, "available_models", return_value=[selection]), \
             patch.object(helper, "request", return_value=io.BytesIO(json.dumps(payload).encode())) as request:
            result = helper.improve("cat", "normal", model_id=selection)
        self.assertEqual(request.call_args.args[0], "http://127.0.0.1:8000/v1/chat/completions")
        self.assertEqual(json.loads(request.call_args.args[1])["model"], "qwen/local-chat")
        self.assertEqual(result.model, selection)

    def test_omlx_enhancement_recovers_after_server_stops(self):
        helper = backend.LMStudioPromptHelper()
        selection = backend.JAPANESE_TRANSLATION_MODEL
        payload = {"choices": [{"message": {"content": "A cat on a fence."}, "finish_reason": "stop"}]}
        with patch.object(helper, "available_models", side_effect=[[], [selection]]), \
             patch.object(backend.PROMPT_HELPER_RUNTIME, "ensure_started", return_value=True) as start, \
             patch.object(helper, "request", return_value=io.BytesIO(json.dumps(payload).encode())) as request:
            result = helper.improve("cat", "normal", model_id=selection)
        start.assert_called_once_with("omlx")
        self.assertEqual(result.model, selection)
        request.assert_called_once()

    def test_omlx_completion_recovers_if_server_stops_after_discovery(self):
        helper = backend.LMStudioPromptHelper()
        selection = backend.JAPANESE_TRANSLATION_MODEL
        payload = {"choices": [{"message": {"content": "A cat on a fence."}, "finish_reason": "stop"}]}
        refused = backend.urllib.error.URLError(ConnectionRefusedError("server stopped"))
        with patch.object(helper, "available_models", return_value=[selection]), \
             patch.object(backend.PROMPT_HELPER_RUNTIME, "ensure_started", return_value=True) as start, \
             patch.object(helper, "request", side_effect=[refused, io.BytesIO(json.dumps(payload).encode())]) as request:
            result = helper.improve("cat", "normal", model_id=selection)
        start.assert_called_once_with("omlx")
        self.assertEqual(request.call_count, 2)
        self.assertEqual(result.prompt, "A cat on a fence.")

    def test_automatic_japanese_translation_starts_omlx_when_enhancement_off(self):
        helper = backend.LMStudioPromptHelper()
        selection = backend.JAPANESE_TRANSLATION_MODEL
        payload = {"choices": [{"message": {"content": "A cool blue bird."}, "finish_reason": "stop"}]}
        with patch.object(helper, "available_models", side_effect=[[], [selection]]), \
             patch.object(backend.PROMPT_HELPER_RUNTIME, "ensure_started", return_value=True) as start, \
             patch.object(helper, "request", return_value=io.BytesIO(json.dumps(payload).encode())):
            result = helper.translate_japanese("青いカッコいい鳥", model_id="off")
        start.assert_called_once_with("omlx")
        self.assertEqual(result.model, selection)

    def test_missing_selection_does_not_silently_switch_models(self):
        helper = backend.LMStudioPromptHelper()
        with patch.object(helper, "available_models", return_value=["some-other-model"]), patch.object(helper, "request") as request:
            result = helper.improve("exactly eight wheels, no visible weapons", "normal", model_id="missing")
        self.assertEqual(result.prompt, "exactly eight wheels, no visible weapons")
        self.assertIsNotNone(result.notice)
        request.assert_not_called()

    def test_off_does_not_contact_server(self):
        helper = backend.LMStudioPromptHelper()
        with patch.object(helper, "request") as request:
            result = helper.improve("original", "normal", model_id="off")
        self.assertEqual(result.prompt, "original")
        self.assertIsNone(result.notice)
        request.assert_not_called()

    def test_payload_preserves_each_image_and_helper_selection(self):
        with patch.object(backend.v1, "model_is_installed", return_value=True):
            for model in ("flux2_klein_4b", "flux2_klein_9b"):
                value = backend.validate_v2_payload({"prompt": "cat", "model_id": model, "prompt_helper_model": "chosen-chat"})
                self.assertEqual(value["model_id"], model)
                self.assertEqual(value["prompt_helper_model"], "chosen-chat")
