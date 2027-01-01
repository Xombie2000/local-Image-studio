"""Storage, migration, cancellation, workload and media integration regressions.

No inference/models/downloads. Media tests use the existing local FFmpeg, if present.
"""
import contextlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import backend_v2 as host
import video_backend as video


class VideoLibraryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        self.addCleanup(self.temp.cleanup)
        self.stack.enter_context(patch.dict(os.environ, {'LIS_TEST_MODE': '1'}))
        paths = {'APP_SUPPORT': self.root/'support', 'GENERATIONS_DIR': self.root/'pictures',
                 'THUMBNAILS_DIR': self.root/'support/thumbs', 'REFERENCES_DIR': self.root/'support/references',
                 'LORAS_DIR': self.root/'support/loras', 'DATABASE_PATH': self.root/'support/history.sqlite3'}
        for module in (host, host.v1):
            for key, value in paths.items():
                self.stack.enter_context(patch.object(module, key, value))
        self.stack.enter_context(patch.object(host, 'PROJECT_ARCHIVES_DIR', self.root/'pictures/Archives'))
        self.stack.enter_context(patch.object(host, 'MFLUX_PYTHON', Path(sys.executable)))
        self.stack.enter_context(patch.object(host, 'JOBS', {}))
        self.stack.enter_context(patch.object(host, 'ACTIVE_JOB_ID', None))
        self.stack.enter_context(patch.object(host, 'WORKER', host.PersistentWorker()))
        self.library = video.VideoLibrary(host)
        self.stack.enter_context(patch.object(host, 'VIDEOS', self.library))
        host.ensure_directories()
        host.v1.initialize_database()
        host.initialize_database()
        self.addCleanup(self.library.shutdown)

    def test_backed_up_additive_migration_is_idempotent(self):
        backups = list((host.APP_SUPPORT/'Backups').glob('*.sqlite3'))
        self.assertEqual(len(backups), 1)
        with sqlite3.connect(backups[0]) as db:
            self.assertEqual(db.execute('PRAGMA integrity_check').fetchone()[0], 'ok')
            self.assertFalse(db.execute("SELECT 1 FROM sqlite_master WHERE name='videos'").fetchone())
        host.initialize_database()
        self.assertEqual(len(list((host.APP_SUPPORT/'Backups').glob('*.sqlite3'))), 1)
        with host.database() as db:
            self.assertEqual(db.execute('PRAGMA user_version').fetchone()[0], 4)
            self.assertTrue(db.execute("SELECT 1 FROM sqlite_master WHERE name='generations'").fetchone())

    def test_atomic_reservation_and_shutdown_rejection(self):
        results = []
        def reserve():
            try: results.append(host.reserve_job('video'))
            except RuntimeError: results.append(None)
        threads = [threading.Thread(target=reserve) for _ in range(12)]
        for thread in threads: thread.start()
        for thread in threads: thread.join()
        self.assertEqual(sum(result is not None for result in results), 1)
        host.release_job(next(result['id'] for result in results if result))
        self.assertIsNone(host.active_job())
        with patch.object(host, 'SHUTTING_DOWN', threading.Event()) as shutdown:
            shutdown.set()
            with self.assertRaises(RuntimeError): host.reserve_job('image')

    def test_validation_covers_portrait_frames_seed_and_bad_inputs(self):
        with patch.object(self.library, 'capabilities', return_value={'available': True}):
            result = self.library.validate({'prompt': 'A bird', 'width': 512, 'height': 960, 'duration': 1, 'seed': 42})
            self.assertEqual((result['width'], result['height'], result['frames'], result['seed']), (512,960,25,42))
            for extra in ({'width': 513}, {'duration': float('nan')}, {'duration': 21}, {'seed': -2},
                          {'width': 1280, 'height': 1280}, {'project_id': 'missing'}, {'reference_path': '/missing'}):
                with self.subTest(extra=extra), self.assertRaises(ValueError):
                    self.library.validate(dict({'prompt': 'A bird'}, **extra))

    def test_cancel_reaps_child_process_and_does_not_release_slot_early(self):
        job = host.reserve_job('video')
        failures = []
        def run():
            try: self.library.run_process([sys.executable, '-c', 'import time; time.sleep(60)'], os.environ.copy(), job['id'])
            except InterruptedError: failures.append('cancelled')
        thread = threading.Thread(target=run)
        thread.start()
        for _ in range(100):
            if self.library.process: break
            time.sleep(.01)
        process = self.library.process
        self.assertIsNotNone(process)
        self.library.cancel(job['id'])
        thread.join(5)
        self.assertFalse(thread.is_alive())
        self.assertIsNotNone(process.poll())
        self.assertEqual(failures, ['cancelled'])
        self.assertIsNotNone(host.active_job())  # run() owns cleanup/release, never cancel().
        host.release_job(job['id'])

    def test_memory_pressure_rejects_inference_before_reservation(self):
        with patch.object(self.library, 'capabilities', return_value={'available': True}), \
             patch.object(video, 'memory_pressure_level', return_value=2):
            with self.assertRaisesRegex(RuntimeError, 'memory pressure'):
                self.library.start({'prompt': 'Test'})
        self.assertIsNone(host.active_job())

    def test_short_clip_tiling_and_offline_runtime_are_explicit(self):
        for duration, tiles in ((1, '1'), (2, '2'), (10, '2')):
            captured = []
            def record(command, environment, identity):
                captured.append((command, environment))
                raise RuntimeError('Stop before inference')
            with patch.object(self.library, 'capabilities', return_value={'available': True}), \
                 patch.object(video, 'memory_pressure_level', return_value=1), \
                 patch.object(self.library, 'run_process', side_effect=record):
                self.library.start({'prompt': 'Test', 'duration': duration})
                self.library.thread.join(5)
            command, environment = captured[0]
            self.assertEqual(command[command.index('--tile-frames')+1], tiles)
            self.assertEqual(command[0], str(video.PYTHON))
            self.assertIn('--low-ram', command)
            self.assertEqual(environment['HF_HUB_OFFLINE'], '1')
            self.assertEqual(environment['TRANSFORMERS_OFFLINE'], '1')
            self.assertIsNone(host.active_job())

    def test_output_directory_failure_releases_reserved_job(self):
        with patch.object(self.library, 'capabilities', return_value={'available': True}), \
             patch.object(video, 'memory_pressure_level', return_value=1), \
             patch.object(self.library, 'directory', side_effect=[self.root, OSError('Disk unavailable')]):
            job = self.library.start({'prompt': 'Test'})
            self.library.thread.join(5)
        self.assertEqual(host.JOBS[job['id']]['state'], 'error')
        self.assertIsNone(host.active_job())

    def test_supervisor_stops_inference_when_backend_is_killed(self):
        pid_file = self.root/'child.pid'
        supervisor = str(Path(video.__file__).with_name('video_process.py'))
        child_code = f"import os,time; from pathlib import Path; Path({str(pid_file)!r}).write_text(str(os.getpid())); time.sleep(60)"
        parent_code = f"import os,subprocess,sys,time; p=subprocess.Popen([sys.executable,{supervisor!r},str(os.getpid()),sys.executable,'-c',{child_code!r}],start_new_session=True); print(p.pid,flush=True); time.sleep(60)"
        parent = subprocess.Popen([sys.executable,'-c',parent_code],stdout=subprocess.PIPE,text=True)
        supervisor_pid = int(parent.stdout.readline())
        try:
            for _ in range(100):
                if pid_file.exists(): break
                time.sleep(.02)
            self.assertTrue(pid_file.exists())
            child_pid = int(pid_file.read_text())
            parent.kill();parent.wait()
            for _ in range(100):
                try: os.kill(child_pid,0)
                except ProcessLookupError: break
                time.sleep(.05)
            else: self.fail('Inference child survived backend death')
        finally:
            if parent.poll() is None: parent.kill();parent.wait()
            parent.stdout.close()
            with contextlib.suppress(ProcessLookupError): os.killpg(supervisor_pid,9)

    def test_image_worker_exits_when_owner_disappears(self):
        worker = Path(host.__file__).with_name('mflux_worker.py')
        process = subprocess.Popen([sys.executable,str(worker)],stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE,env=dict(os.environ,LIS_BACKEND_PID='999999999'))
        try:
            self.assertEqual(process.wait(timeout=5), 0)
        finally:
            if process.poll() is None: process.kill();process.wait()
            for stream in (process.stdin, process.stdout, process.stderr): stream.close()


    def fixture(self):
        if not video.FFMPEG.is_file(): self.skipTest('Existing LTX FFmpeg not installed')
        original = self.root/'original.mp4'
        subprocess.run([str(video.FFMPEG), '-v', 'error', '-f', 'lavfi', '-i',
                        'color=c=teal:s=256x256:r=24:d=0.5', '-c:v', 'libx264',
                        '-pix_fmt', 'yuv420p', str(original)], check=True, capture_output=True)
        return original

    def test_import_copy_dedup_restart_and_project_lifecycle(self):
        original = self.fixture()
        before = original.read_bytes()
        project = host.create_project('Video project')
        item = self.library.import_video({'path': str(original), 'project_id': project['id']})
        self.assertEqual(self.library.import_video({'path': str(original)})['id'], item['id'])
        self.assertEqual(original.read_bytes(), before)
        self.assertEqual(host.public_project(host.project_row(project['id']))['video_count'], 1)
        host.rename_project(project['id'], 'Renamed video project')
        item = self.library.public(self.library.row(item['id']))
        self.assertIn('Renamed video project.lisproject', item['video_path'])
        host.archive_project(project['id'])
        self.assertTrue(self.library.history()[0]['archived'])
        host.restore_project(project['id'])
        self.assertTrue(Path(self.library.history()[0]['video_path']).is_file())
        restarted = video.VideoLibrary(host)
        restarted.initialize()
        self.assertEqual(restarted.history()[0]['id'], item['id'])
        host.delete_project(project['id'])
        self.assertEqual(self.library.history(), [])
        self.assertEqual(original.read_bytes(), before)

    def test_ffmpeg_upscale_preserves_lineage_and_decodes(self):
        original = self.fixture()
        item = self.library.import_video({'path': str(original)})
        job = self.library.start({'video_id': item['id']}, upscale=True)
        self.library.thread.join(20)
        self.assertFalse(self.library.thread.is_alive())
        result = host.JOBS[job['id']]
        self.assertEqual(result['state'], 'complete', result)
        child = result['video']
        self.assertEqual((child['width'], child['height'], child['parent_id']), (512,512,item['id']))
        self.assertIn('non-AI', child['upscale_method'])
        subprocess.run([str(video.FFMPEG), '-v','error','-i',child['video_path'],'-f','null','-'],check=True,capture_output=True)
        self.assertIsNone(host.active_job())

    def test_failure_cleans_only_new_output_and_releases_slot(self):
        self.fixture()
        with patch.object(self.library, 'capabilities', return_value={'available': True}), \
             patch.object(self.library, 'run_process', side_effect=RuntimeError('simulated failure')):
            job = self.library.start({'prompt': 'Test'})
            self.library.thread.join(5)
        self.assertEqual(host.JOBS[job['id']]['state'], 'error')
        self.assertIsNone(host.active_job())
        self.assertTrue((self.root/'original.mp4').is_file())
        self.assertEqual(list((host.GENERATIONS_DIR/'Videos').glob('*.mp4')), [])


if __name__ == '__main__': unittest.main()
