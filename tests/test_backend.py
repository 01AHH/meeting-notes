import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import wave

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import meeting_notes as app
import agent_server as agent
import meeting_prep as prep


def analysis(title="Send launch brief"):
    return {"summary": ["One", "Two", "Three", "Four", "Five"], "decisions": ["Ship on Monday"],
            "enhanced_notes": "## Launch\nShip on Monday.", "action_items": [
                {"title": title, "owner": "Arthur", "due_date": "2026-12-07", "evidence": "Arthur will send the launch brief."}]}


class StorageTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.config = {"MEETING_NOTES_DIR": self.folder.name, "_env_path": "/test/.env"}
        self.store = app.Store(self.config)
        self.note = self.store.create("Planning", "meeting")

    def tearDown(self):
        self.folder.cleanup()

    def test_unique_names_and_path_confinement(self):
        other = self.store.create("Same minute")
        self.assertNotEqual(self.note["id"], other["id"])
        self.assertRegex(other["id"], r"^\d{4}-\d{2}-\d{2}-\d{4}-\d+$")
        for invalid in ("../private", "/etc/passwd", "2026-12-04-0900/../secret", None):
            with self.assertRaises(app.AppError):
                self.store.get(invalid)

    def test_note_files_cover_one_note_only_and_reindex_drops_deleted_tasks(self):
        other = self.store.create("Same minute")
        self.store.add_task(self.note["id"], {"title": "Send deck"})
        self.store.add_task(other["id"], {"title": "Book room"})
        root = Path(self.folder.name)
        (root / (self.note["id"] + ".wav")).write_bytes(b"audio")
        (root / (self.note["id"] + ".mic.caf")).write_bytes(b"audio")
        files = app.dispatch(self.config, "note-files", {"ids": [self.note["id"]]})[self.note["id"]]
        names = sorted(Path(f).name for f in files)
        self.assertEqual(names, sorted(self.note["id"] + suffix for suffix in (".json", ".md", ".wav", ".mic.caf")))
        self.assertFalse(any(Path(f).name.startswith(other["id"]) for f in files), "Must not include a same-minute note's files")
        for f in files:
            Path(f).unlink()
        app.dispatch(self.config, "reindex", {})
        tasks = json.loads((root / "tasks.json").read_text())
        self.assertEqual([t["title"] for t in tasks], ["Book room"])
        with self.assertRaises(app.AppError):
            app.dispatch(self.config, "note-files", {"ids": ["../secret"]})

    def test_noise_only_transcript_is_not_summarised(self):
        for noise in ("[crowd murmuring]", "(crowd murmuring)", "[BLANK_AUDIO]\n[Music]", "♪ ♪", "Thank you. Thanks for watching!",
                      " [ Crowd murmuring ] you"):
            self.assertFalse(app.has_speech(noise), noise)
        self.assertTrue(app.has_speech("[crowd murmuring] Let's ship the launch on Monday."))
        self.assertEqual(app.speech_only("[laughs] Ship it Monday. (applause)"), "Ship it Monday.")
        self.store.update(self.note["id"], {"transcript": "[crowd murmuring]"})
        with patch.object(app, "synthesize", return_value=analysis()) as synthesize:
            with self.assertRaises(app.AppError) as raised:
                app.process_note(self.config, self.store, self.note["id"], {})
        synthesize.assert_not_called()
        self.assertIn("No speech", str(raised.exception))
        self.assertEqual(self.store.get(self.note["id"])["summary"], [])

    def test_placeholder_notes_and_invented_tasks_do_not_survive_noise(self):
        made_up = {"title": "Research new coffee suppliers", "owner": "Unassigned", "due_date": None, "id": "x", "status": "todo",
                   "evidence": "we agreed to research more options before the next meeting."}
        self.store.update(self.note["id"], {"transcript": "(crowd murmuring)", "notes": "Notes",
                                            "summary": ["Discuss potential new coffee supplier"], "tasks": [made_up]})
        with patch.object(app, "synthesize") as synthesize, self.assertRaises(app.AppError):
            app.process_note(self.config, self.store, self.note["id"], {})
        synthesize.assert_not_called()
        saved = self.store.get(self.note["id"])
        self.assertEqual((saved["summary"], saved["tasks"]), ([], []))

    def test_tasks_must_quote_the_source(self):
        result = {"action_items": [{"title": "Send brief", "evidence": "Arthur will send the launch brief."},
                                   {"title": "Invented", "evidence": "We agreed to switch coffee suppliers."}]}
        kept = app.drop_ungrounded(result, "ok so Arthur will send the launch brief tomorrow")["action_items"]
        self.assertEqual([t["title"] for t in kept], ["Send brief"])

    def test_tasks_need_a_real_commitment_not_scattered_words(self):
        transcript = ("Them: we talked about coffee for a while and the weather.\n" + "Them: some other chat here. " * 50 +
                      "You: suppliers are interesting I guess.\nYou: I'll email Sam the contract by Friday.")
        result = {"action_items": [
            # Every word appears somewhere, but never together: made up.
            {"title": "Research coffee suppliers", "evidence": "research new coffee suppliers"},
            # A real quote, but the task isn't about it.
            {"title": "Book an offsite", "evidence": "I'll email Sam the contract by Friday"},
            # A one-word "quote" proves nothing.
            {"title": "Coffee", "evidence": "coffee"},
            {"title": "Email Sam the contract", "evidence": "I'll email Sam the contract by Friday"}]}
        kept = app.drop_ungrounded(result, transcript)["action_items"]
        self.assertEqual([t["title"] for t in kept], ["Email Sam the contract"])

    def test_short_typed_todo_counts_as_its_own_evidence(self):
        result = {"action_items": [{"title": "Email Sam", "evidence": "Email Sam"}]}
        self.assertEqual(len(app.drop_ungrounded(result, "Notes\n- Email Sam\n")["action_items"]), 1)

    def test_live_transcript_skips_whisper(self):
        Path(self.folder.name, self.note["id"] + ".mic.caf").write_bytes(b"x" * 256)
        live = "You: I'll send the pricing deck to Sarah by Friday.\nThem: Great, thanks."
        with patch.object(app, "prepare_audio", return_value=Path(self.folder.name) / "a.wav"), \
             patch.object(app, "transcribe") as whisper, \
             patch.object(app, "llm", return_value=app.validate_analysis(analysis())):
            app.process_note(self.config, self.store, self.note["id"], {"recording": True, "transcript": live})
        whisper.assert_not_called()
        note = self.store.get(self.note["id"])
        self.assertEqual(note["transcript"], live)
        self.assertEqual(note["transcription_engine"], "Apple on-device (live)")

    def test_empty_live_transcript_falls_back_to_whisper(self):
        Path(self.folder.name, self.note["id"] + ".mic.caf").write_bytes(b"x" * 256)
        with patch.object(app, "prepare_audio", return_value=Path(self.folder.name) / "a.wav"), \
             patch.object(app, "transcribe", return_value=("Let's ship the beta on Monday, says Sam.", "whisper")) as whisper, \
             patch.object(app, "llm", return_value=app.validate_analysis(analysis())):
            app.process_note(self.config, self.store, self.note["id"], {"recording": True, "transcript": "Them: (music)"})
        whisper.assert_called_once()

    def test_typed_notes_are_still_enhanced_when_audio_is_only_noise(self):
        self.store.update(self.note["id"], {"transcript": "[crowd murmuring]", "notes": "Pricing review with Sam"})
        seen = {}
        def fake_llm(config, source):
            seen.update(source)
            return app.validate_analysis(analysis())
        with patch.object(app, "llm", side_effect=fake_llm):
            app.process_note(self.config, self.store, self.note["id"], {})
        self.assertEqual(seen["transcript"], "", "Noise must not reach the model")

    def test_note_files_refuses_a_note_that_is_processing(self):
        lock = Path(self.folder.name) / (self.note["id"] + ".processing.lock")
        with lock.open("a") as handle:
            app.fcntl.flock(handle, app.fcntl.LOCK_EX)
            with self.assertRaises(app.AppError):
                app.dispatch(self.config, "note-files", {"ids": [self.note["id"]]})

    def test_calendar_context_is_saved_and_exported_without_calendar_writes(self):
        event = {"event_id": "occurrence", "title": "Team planning", "start": "2026-12-04T09:00:00Z",
                 "end": "2026-12-04T10:00:00Z", "calendar": "Work", "account": "Google"}
        result = app.dispatch(self.config, "attach-event", {"id": self.note["id"], "calendar": event})
        self.assertEqual(result["calendar"], event)
        self.assertIn("Calendar: Work · Google", Path(result["markdown_path"]).read_text())
        self.assertEqual(agent.call_tool(self.config, "get_meeting", {"note_id": self.note["id"]})["calendar"], event)

    def test_complete_transcript_is_preserved_in_all_outputs(self):
        transcript = "FULL TRANSCRIPT\n" + ("This entire conversation must remain available.\n" * 9000) + "FINAL SENTENCE"
        note = self.store.save(self.note["id"], {"notes": "My original notes", "transcript": transcript})
        self.assertEqual(self.store.get(note["id"])["transcript"], transcript)
        self.assertIn(transcript, Path(note["markdown_path"]).read_text())
        self.assertEqual(Path(note["original_transcript_path"]).read_text(), transcript)
        result = agent.call_tool(self.config, "get_meeting", {"note_id": note["id"]})
        self.assertEqual(result["transcript"], transcript)
        self.assertEqual(result["original_transcript"], transcript)
        self.store.save(note["id"], {"transcript": "A correction"})
        self.assertEqual(Path(note["original_transcript_path"]).read_text(), transcript)

    def test_summary_failure_preserves_transcript_and_retry_does_not_transcribe(self):
        self.store.save(self.note["id"], {"notes": "Typed notes", "transcript": "Complete transcript"})
        with patch.object(app, "synthesize", side_effect=app.AppError("Local model is not running")):
            with self.assertRaises(app.AppError):
                app.process_note(self.config, self.store, self.note["id"], {})
        failed = self.store.get(self.note["id"])
        self.assertEqual(failed["state"], "needs_attention")
        self.assertEqual(failed["transcript"], "Complete transcript")
        self.assertEqual(failed["notes"], "Typed notes")
        with patch.object(app, "synthesize", return_value=analysis()), patch.object(app, "transcribe") as transcribe:
            result = app.process_note(self.config, self.store, self.note["id"], {})
            transcribe.assert_not_called()
        self.assertEqual(result["state"], "ready")
        self.assertEqual(len(result["summary"]), 5)
        self.assertLess(app.markdown(result).index("## Summary"), app.markdown(result).index("## Full transcript"))

    def test_editing_during_enhancement_preserves_new_notepad_and_task_status(self):
        self.store.save(self.note["id"], {"notes": "Original"})
        task = self.store.add_task(self.note["id"], {"title": "Send launch brief"})["tasks"][0]
        def synthesize(config, note):
            self.store.save(note["id"], {"notes": "Edited while AI was working"})
            self.store.task(note["id"], task["id"], {"status": "done"})
            return analysis()
        with patch.object(app, "synthesize", side_effect=synthesize):
            result = app.process_note(self.config, self.store, self.note["id"], {})
        self.assertEqual(result["notes"], "Edited while AI was working")
        self.assertEqual(result["tasks"][0]["id"], task["id"])
        self.assertEqual(result["tasks"][0]["status"], "done")

    def test_tasks_export_filters_updates_and_no_external_mutations(self):
        task = self.store.add_task(self.note["id"], {"title": "Write the brief", "owner": "Arthur"})["tasks"][0]
        self.store.task(self.note["id"], task["id"], {"status": "doing", "due_date": "2026-12-10"})
        exported = json.loads((self.store.root / "tasks.json").read_text())
        self.assertEqual(exported[0]["note_id"], self.note["id"])
        self.assertEqual(exported[0]["status"], "doing")
        self.assertEqual(len(agent.call_tool(self.config, "list_tasks", {"owner": "arthur"})["tasks"]), 1)
        with self.assertRaises(app.AppError):
            self.store.task(self.note["id"], task["id"], {"due_date": "2026-02-30"})
        with self.assertRaises(app.AppError):
            agent.call_tool(self.config, "set_task_status", {"note_id": self.note["id"], "task_id": task["id"], "status": "done"})
        writable = {**self.config, "AGENT_ALLOW_WRITES": "true"}
        with patch.object(app, "request") as request:
            agent.call_tool(writable, "set_task_status", {"note_id": self.note["id"], "task_id": task["id"], "status": "done"})
            request.assert_not_called()

    def test_long_meeting_uses_every_chunk_and_keeps_last_task(self):
        note = self.store.save(self.note["id"], {"transcript": "context " * 9000 + "I will send the LAST_TASK_MARKER report"})
        observed = []
        def fake_llm(config, source):
            observed.append(source)
            result = analysis()
            if "LAST_TASK_MARKER" in source.get("source_fragment", ""):
                result["action_items"] = [{"title": "Send the report", "owner": "Unassigned", "due_date": None, "evidence": "I will send the LAST_TASK_MARKER report"}]
            return result
        with patch.object(app, "llm", side_effect=fake_llm):
            result = app.synthesize(self.config, note)
        self.assertTrue(any("LAST_TASK_MARKER" in x.get("source_fragment", "") for x in observed))
        self.assertIn("Send the report", [x["title"] for x in result["action_items"]])
        self.assertTrue(self.store.get(note["id"])["transcript"].endswith("LAST_TASK_MARKER report"))

    def test_reenhancing_retains_manual_completed_tasks(self):
        previous = [{"id": "task-1", "title": "Buy milk", "owner": "Me", "due_date": None, "status": "done"}]
        self.assertEqual(app.merge_tasks(previous, []), previous)
        merged = app.merge_tasks(previous, [{"title": "Buy milk!", "owner": "Me", "due_date": None, "evidence": "buy milk"}])
        self.assertEqual(merged[0]["id"], "task-1")
        self.assertEqual(merged[0]["status"], "done")


class ConfigurationTests(unittest.TestCase):
    def test_ai_setup_saves_locally_without_returning_keys_or_calling_provider(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / ".env"
            path.write_text("# keep this comment\nMEETING_NOTES_DIR=" + folder + "/notes\nOFFLINE=true\nNOTION_TOKEN=keep-notion\n")
            with patch.dict(os.environ, {}, clear=True), patch.object(app, "request") as request:
                result = app.configure_ai(app.load_config(path), {"mode": "openai", "api_key": "sk-test-private-value"})
                request.assert_not_called()
                self.assertTrue(result["openai_configured"])
                self.assertFalse(result["offline"])
                self.assertEqual(result["llm"], "openai")
                self.assertNotIn("sk-test-private-value", json.dumps(result))
                saved = app.load_config(path)
                self.assertEqual(saved["NOTION_TOKEN"], "keep-notion")
                self.assertEqual(saved["OPENAI_API_KEY"], "sk-test-private-value")
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                app.configure_ai(saved, {"mode": "local"})
                self.assertEqual(app.load_config(path)["LLM_PROVIDER"], "ollama")
                self.assertIn("# keep this comment", path.read_text())

    def test_cloud_setup_without_a_key_preserves_configuration(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / ".env"
            path.write_text("OFFLINE=true\n")
            config = {"_env_path": str(path)}
            with self.assertRaises(app.AppError): app.configure_ai(config, {"mode": "groq"})
            self.assertEqual(path.read_text(), "OFFLINE=true\n")

    def test_env_is_data_not_shell_code_and_does_not_leak_keys(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / ".env"
            path.write_text('OPENAI_API_KEY="secret-value"\nUSER_NAME=$(touch /tmp/never-run)\nOFFLINE=true\n')
            with patch.dict(os.environ, {}, clear=True):
                config = app.load_config(path)
            self.assertEqual(config["USER_NAME"], "$(touch /tmp/never-run)")
            status = app.status(config, app.Store({"MEETING_NOTES_DIR": folder}))
            self.assertNotIn("secret-value", json.dumps(status))
            self.assertEqual(status["transcription"], "local")

    def test_provider_selection_and_explicit_local_override(self):
        self.assertEqual(app.provider({"GROQ_API_KEY": "x"}, "TRANSCRIPTION"), "groq")
        self.assertEqual(app.provider({"OPENAI_API_KEY": "x", "GROQ_API_KEY": "y"}, "LLM"), "openai")
        self.assertEqual(app.provider({"TRANSCRIPTION_PROVIDER": "local", "OPENAI_API_KEY": "x"}, "TRANSCRIPTION"), "local")
        with self.assertRaises(app.AppError):
            app.provider({"OFFLINE": "true", "LLM_PROVIDER": "groq"}, "LLM")

    def test_offline_guard_rejects_cloud_and_notions_before_network(self):
        config = {"OFFLINE": "true", "NOTION_TOKEN": "secret"}
        with patch.object(app.urllib.request, "build_opener") as opener:
            for url in ("https://api.openai.com/v1", "https://evil.example", "http://127.0.0.1.evil.test", "http://user:pass@localhost"):
                with self.assertRaises(app.AppError):
                    app.request(config, url, {})
            opener.assert_not_called()
        with self.assertRaises(app.AppError):
            app.Notion(config)
        for url in ("http://127.0.0.1:11434", "http://localhost:8080/v1", "http://[::1]:11434"):
            app.require_local_url(url)

    def test_json_analysis_is_tidied_rather_than_rejected(self):
        value = analysis()
        value["action_items"][0]["due_date"] = "tomorrow maybe"
        self.assertIsNone(app.validate_analysis(value)["action_items"][0]["due_date"])
        value["summary"] = ["Only one", "No additional information recorded.", " "]
        self.assertEqual(app.validate_analysis(value)["summary"], ["Only one"])
        value["summary"] = [str(i) for i in range(8)]
        self.assertEqual(len(app.validate_analysis(value)["summary"]), 5)
        value["summary"] = []
        self.assertEqual(len(app.validate_analysis(value)["summary"]), 1, "A short source still gets a one-line summary")
        value["action_items"] = [{"title": ""}, "junk", {"title": "Send deck", "owner": None}]
        self.assertEqual([t["title"] for t in app.validate_analysis(value)["action_items"]], ["Send deck"])
        value["decisions"] = "not a list"
        self.assertEqual(app.validate_analysis(value)["decisions"], [])
        with self.assertRaises(app.AppError):
            app.validate_analysis(["not", "an", "object"])

    def test_chunk_join_preserves_content_without_duplicate_overlap(self):
        self.assertEqual(app.join_transcripts(["We should ship the launch", "the launch next week."]), "We should ship the launch next week.")


class AudioTests(unittest.TestCase):
    def test_real_ffmpeg_import_retains_original_and_normalizes_audio(self):
        try:
            ffmpeg = app.binary({}, "FFMPEG_BIN", "ffmpeg")
        except app.AppError:
            self.skipTest("ffmpeg is not installed")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            source = root / "voice source with spaces.wav"
            app.run_process([ffmpeg, "-nostdin", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:duration=0.5", "-ar", "48000", "-ac", "2", str(source)])
            config = {"MEETING_NOTES_DIR": str(root / "notes")}
            store = app.Store(config)
            note = store.create(kind="voice")
            target = app.prepare_audio(config, store, note["id"], {"source": str(source)})
            with wave.open(str(target)) as audio:
                self.assertEqual(audio.getframerate(), 16000)
                self.assertEqual(audio.getnchannels(), 1)
                self.assertAlmostEqual(audio.getnframes() / 16000, 0.5, places=2)
            self.assertEqual((store.root / (note["id"] + ".original.wav")).read_bytes(), source.read_bytes())

    def test_real_ffmpeg_mixes_two_recovery_tracks(self):
        try:
            ffmpeg = app.binary({}, "FFMPEG_BIN", "ffmpeg")
        except app.AppError:
            self.skipTest("ffmpeg is not installed")
        with tempfile.TemporaryDirectory() as folder:
            config = {"MEETING_NOTES_DIR": folder}
            store = app.Store(config)
            note = store.create()
            for track, tone in (("system", "440"), ("mic", "880")):
                app.run_process([ffmpeg, "-nostdin", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=" + tone + ":duration=0.5", "-c:a", "pcm_f32le", str(store.root / (note["id"] + "." + track + ".caf"))])
            result = app.prepare_audio(config, store, note["id"], {})
            with wave.open(str(result)) as audio:
                self.assertGreater(audio.getnframes(), 7500)
            self.assertTrue((store.root / (note["id"] + ".mic.caf")).exists())

    def test_local_whisper_contract_uses_model_and_preserves_text(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            model = root / "ggml-medium.bin"
            model.touch()
            binary = root / "fake-whisper"
            binary.write_text('#!/usr/bin/env python3\nimport sys\nfrom pathlib import Path\nargs=sys.argv\nassert "-otxt" in args\nassert "-m" in args\nPath(args[args.index("-of")+1]+".txt").write_text("All words including the last sentence.")\n')
            binary.chmod(0o700)
            text, engine = app.transcribe({"TRANSCRIPTION_PROVIDER": "local", "WHISPER_BIN": str(binary), "WHISPER_MODEL": str(model)}, root / "audio.wav")
            self.assertEqual(text, "All words including the last sentence.")
            self.assertIn("local", engine)


class NotionTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.config = {"MEETING_NOTES_DIR": self.folder.name, "NOTION_TOKEN": "secret",
                       "NOTION_PARENT_PAGE_ID": "11111111-1111-1111-1111-111111111111"}
        self.store = app.Store(self.config)
        self.note = self.store.create("Long meeting")

    def tearDown(self):
        self.folder.cleanup()

    def test_full_transcript_export_respects_notion_limits(self):
        transcript = "BEGIN " + ("word " * 10000) + "THE END"
        note = self.store.save(self.note["id"], {"transcript": transcript})
        blocks = app.notion_blocks(note)
        exported = []
        for block in blocks:
            for rich in block[block["type"]].get("rich_text", []):
                text = rich["text"]["content"]
                self.assertLessEqual(len(text), 1900)
                exported.append(text)
        self.assertIn(transcript, "".join(exported))

    def test_sync_checkpoints_and_unchanged_note_is_not_duplicated(self):
        self.store.save(self.note["id"], {"transcript": "A full transcript. " * 6000})
        calls = []
        def fake_call(client, method, path, payload=None):
            calls.append((method, path, payload))
            if path == "pages":
                return {"id": "notion-page", "url": "https://notion.so/note"}
            if payload and payload.get("children", [{}])[0].get("type") == "toggle":
                return {"results": [{"id": "container"}]}
            return {"results": []}
        with patch.object(app.Notion, "call", fake_call):
            result = app.sync_notion(self.config, self.store, self.note["id"])
            count = len(calls)
            app.sync_notion(self.config, self.store, self.note["id"])
            self.assertEqual(len(calls), count)
        self.assertEqual(result["notion"]["url"], "https://notion.so/note")
        for _, _, payload in calls:
            if payload and "children" in payload:
                self.assertLessEqual(len(payload["children"]), 40)

    def test_failed_export_resumes_after_last_completed_batch(self):
        self.store.save(self.note["id"], {"transcript": "word " * 40000})
        counter = [0]
        def fake_call(client, method, path, payload=None):
            if path == "pages":
                return {"id": "notion-page", "url": "https://notion.so/note"}
            if payload and payload.get("children", [{}])[0].get("type") == "toggle":
                return {"results": [{"id": "container"}]}
            counter[0] += 1
            if counter[0] == 2:
                raise app.AppError("Network unavailable")
            return {"results": []}
        with patch.object(app.Notion, "call", fake_call):
            with self.assertRaises(app.AppError):
                app.sync_notion(self.config, self.store, self.note["id"])
            self.assertEqual(self.store.get(self.note["id"])["notion"]["offset"], 40)
            app.sync_notion(self.config, self.store, self.note["id"])
        self.assertIsNone(self.store.get(self.note["id"])["notion"]["pending_digest"])


class ProtocolTests(unittest.TestCase):
    def test_real_stdio_process_negotiates_and_reads_full_note(self):
        with tempfile.TemporaryDirectory() as folder:
            config = {"MEETING_NOTES_DIR": folder}
            store = app.Store(config)
            note = store.create("MCP test")
            transcript = "complete words " * 6000 + "LAST WORD"
            store.save(note["id"], {"transcript": transcript})
            messages = [
                {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
                {"jsonrpc": "2.0", "method": "notifications/initialized"},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
                {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "get_meeting", "arguments": {"note_id": note["id"]}}},
            ]
            result = subprocess.run([sys.executable, str(Path(agent.__file__))],
                input="\n".join(json.dumps(x) for x in messages) + "\n", capture_output=True, text=True,
                env={**os.environ, "MEETING_NOTES_DIR": folder, "PYTHONDONTWRITEBYTECODE": "1"}, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
            replies = [json.loads(line) for line in result.stdout.splitlines()]
            self.assertEqual(len(replies), 3)
            self.assertEqual(replies[0]["result"]["protocolVersion"], "2025-06-18")
            names = [x["name"] for x in replies[1]["result"]["tools"]]
            self.assertNotIn("set_task_status", names)
            content = json.loads(replies[2]["result"]["content"][0]["text"])
            self.assertEqual(content["transcript"], transcript)
            self.assertEqual(content["original_transcript"], transcript)

    def test_protocol_rejects_invalid_arguments_and_unknown_methods(self):
        config = {}
        response = agent.handle(config, {"jsonrpc": "2.0", "id": 1, "method": "arbitrary"})
        self.assertEqual(response["error"]["code"], -32601)
        with self.assertRaises(app.AppError):
            agent.call_tool(config, "list_meetings", {"limit": 1000})
        with self.assertRaises(app.AppError):
            agent.call_tool(config, "list_tasks", {"status": "malicious"})


if __name__ == "__main__":
    unittest.main()


class MeetingPrepTests(unittest.TestCase):

    def test_invite_drops_call_boilerplate_and_email_only_guests_show_once(self):
        import meeting_prep
        text = meeting_prep.invite_text("Agenda: pricing for 2027\n\nJoin with Google Meet: https://meet.google.com/abc-defg-hij\n"
                                        "Or dial: (AU) +61 3 0000 0000 PIN: 123#\nLearn more about Meet at: https://support.google.com/x")
        self.assertEqual(text, "Agenda: pricing for 2027")
        self.assertEqual(meeting_prep.invite_text("Join Zoom Meeting\nhttps://zoom.us/j/1\nMeeting ID: 1"), "")
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.config = {"MEETING_NOTES_DIR": self.folder.name + "/notes", "GOOGLE_STATE_DIR": self.folder.name,
                       "_env_path": "/test/.env", "LLM_PROVIDER": "ollama"}
        self.store = app.Store(self.config)
        import datetime as dt
        soon = dt.datetime.now(dt.timezone.utc) + dt.timedelta(hours=2)
        self.event = {"id": "evt1", "title": "Coffee with Alex", "start": soon.isoformat(timespec="seconds"),
                      "end": (soon + dt.timedelta(minutes=30)).isoformat(timespec="seconds"), "calendar": "Work",
                      "account": "me@example.com", "description": "Internship chat",
                      "attendees": [{"name": "Alex Ho", "email": "alex@nomello.com"},
                                    {"name": "Sam Lee", "email": "sam@example.com"}]}
        Path(self.folder.name, "upcoming-cache.json").write_text(json.dumps([self.event]))

    def tearDown(self):
        self.folder.cleanup()

    def test_brief_lists_guests_invite_and_history_without_a_model(self):
        earlier = self.store.create("Nomello intro", "meeting")
        self.store.update(earlier["id"], {"summary": ["Alex built a music focus app"], "calendar": {"event_id": "old",
                          "attendees": [{"name": "Alex", "email": "alex@nomello.com"}]},
                          "tasks": [{"id": "t", "title": "Send Alex the deck", "owner": "Arthur", "status": "todo"}]})
        # Shares only my own company's domain: not history with Alex.
        internal = self.store.create("Team standup", "meeting")
        self.store.update(internal["id"], {"summary": ["Sprint"], "calendar": {"event_id": "x",
                          "attendees": [{"name": "Kim", "email": "kim@example.com"}]}})
        with patch.object(app, "llm_json") as model, patch.object(app, "request") as web:
            note = app.dispatch(self.config, "prep-event", {"event_id": "evt1"})
        model.assert_not_called()
        web.assert_not_called()
        self.assertIn("**Alex Ho** · alex@nomello.com (nomello.com)", note["prep"])
        self.assertNotIn("(example.com)", note["prep"])
        self.assertIn("Internship chat", note["prep"])
        self.assertIn("Nomello intro", note["prep"])
        self.assertIn("Open: Send Alex the deck (Arthur)", note["prep"])
        self.assertNotIn("Team standup", note["prep"])
        self.assertEqual(note["calendar"]["event_id"], "evt1")
        # Prepping again reuses the same note.
        again = app.dispatch(self.config, "prep-event", {"event_id": "evt1"})
        self.assertEqual(again["id"], note["id"])

    def test_assistant_research_is_saved_and_reaches_the_summary_only_as_background(self):
        tools = {t["name"] for t in agent.tools_for(self.config)}
        self.assertTrue({"upcoming_meetings", "save_meeting_prep"} <= tools)
        listed = agent.call_tool(self.config, "upcoming_meetings", {})
        self.assertEqual(listed["meetings"][0]["attendees"][0]["name"], "Alex Ho")
        saved = agent.call_tool(self.config, "save_meeting_prep", {"event_id": "evt1", "research": "### Alex Ho\n- Founded Nomello",
                                                                    "researched_by": "ChatGPT"})
        note = self.store.get(saved["note_id"])
        self.assertEqual(note["research"], "### Alex Ho\n- Founded Nomello")
        self.assertEqual(note["research_by"], "ChatGPT")
        self.assertIn("Who's coming", note["prep"])
        self.assertIn("Founded Nomello", app.markdown(note))
        seen = {}
        def fake_llm(config, source):
            seen.update(source)
            result = analysis()
            result["action_items"] = [{"title": "Invest in Nomello", "owner": "Unassigned", "evidence": "Founded Nomello"}]
            return result
        self.store.update(note["id"], {"transcript": "You: great to meet you Alex.\nThem: thanks for having me today."})
        with patch.object(app, "llm", side_effect=fake_llm):
            result = app.synthesize(self.config, self.store.get(note["id"]))
        self.assertIn("Founded Nomello", seen["background_before_meeting"])
        self.assertEqual(result["action_items"], [], "Research is background, never a source of tasks")

    def test_save_meeting_prep_rejects_unknown_meetings(self):
        with self.assertRaises(app.AppError):
            agent.call_tool(self.config, "save_meeting_prep", {"event_id": "nope", "research": "x"})
