"""Video storage and isolated offline LTX/FFmpeg jobs for the existing native backend.

No MLX imports: the validated LTX environment owns all video inference dependencies.
"""
from __future__ import annotations

import contextlib
import datetime as dt
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import sqlite3
import subprocess
import threading
import time
import uuid

from PIL import Image

LTX_ROOT = Path(os.environ.get('LIS_LTX_ROOT', Path.home() / 'LTX25-MLX'))
MODEL = LTX_ROOT / 'models/ltx-2.5-mlx-q8'
PYTHON = LTX_ROOT / '.venv/bin/python'
FFMPEG = LTX_ROOT / '.venv/bin/ffmpeg'
FFPROBE = LTX_ROOT / '.venv/bin/ffprobe'
REQUIRED = ('transformer-distilled.safetensors', 'text_encoder.safetensors',
            'connector.safetensors', 'vae_encoder_conv.safetensors',
            'vae_decoder_conv.safetensors', 'audio_vae.safetensors',
            'vocoder.safetensors', 'spatial_upscaler_x2_v1_0.safetensors')


def memory_pressure_level():
    if not Path('/usr/sbin/sysctl').is_file():
        return 1
    try:
        return int(subprocess.check_output(['/usr/sbin/sysctl', '-n', 'kern.memorystatus_vm_pressure_level'],
                                          text=True, stderr=subprocess.DEVNULL, timeout=2).strip())
    except (ValueError, OSError, subprocess.SubprocessError):
        return 1


def backup_before_migration(path):
    """Online SQLite backup includes committed WAL data, before any schema change."""
    path = Path(path)
    if not path.exists():
        return
    with contextlib.closing(sqlite3.connect(path)) as source:
        if source.execute("SELECT 1 FROM sqlite_master WHERE name='videos'").fetchone():
            return
        folder = path.parent / 'Backups'
        folder.mkdir(exist_ok=True)
        target = folder / ('before-video-' + dt.datetime.now().strftime('%Y%m%d-%H%M%S-%f') + '.sqlite3')
        with contextlib.closing(sqlite3.connect(target)) as destination:
            source.backup(destination)
            if destination.execute('PRAGMA integrity_check').fetchone()[0] != 'ok':
                raise RuntimeError('Database backup verification failed; migration was not started.')


class VideoLibrary:
    def __init__(self, host):
        self.h = host
        self.process = None
        self.process_lock = threading.Lock()
        self.cancel_event = threading.Event()
        self.thread = None

    def initialize(self):
        with self.h.database() as db:
            db.executescript('''
                CREATE TABLE IF NOT EXISTS videos (
                    id TEXT PRIMARY KEY,
                    project_id TEXT REFERENCES projects(id),
                    parent_id TEXT,
                    source_generation_id TEXT,
                    video_path TEXT NOT NULL,
                    thumbnail_path TEXT NOT NULL,
                    imported_from TEXT UNIQUE,
                    created_at TEXT NOT NULL,
                    metadata TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS videos_project ON videos(project_id);
                CREATE INDEX IF NOT EXISTS videos_created ON videos(created_at);
                PRAGMA user_version = 4;
            ''')

    def capabilities(self):
        missing = [name for name in REQUIRED if not (MODEL / name).is_file()]
        available = PYTHON.is_file() and FFMPEG.is_file() and FFPROBE.is_file() and not missing
        return {'available': available, 'model': 'LTX-2.5 distilled · Q8',
                'runtime': 'ltx-pipelines-mlx 0.16.3', 'model_path': str(MODEL),
                'notice': None if available else 'The existing LTX runtime, FFmpeg or local Q8 files are missing.',
                'ai_upscale_available': False,
                'ai_upscale_notice': 'AI video upscaling is not enabled: the installed SeedVR2 adapter processes still images; temporal quality has not been validated.'}

    def public(self, row):
        result = json.loads(row['metadata'])
        result.update({key: row[key] for key in ('id', 'project_id', 'parent_id', 'source_generation_id',
                      'video_path', 'thumbnail_path', 'imported_from', 'created_at')})
        project = self.h.project_row(row['project_id']) if row['project_id'] else None
        result['archived'] = bool(project and project['archived'])
        return result

    def history(self):
        with self.h.database() as db:
            rows = db.execute('SELECT * FROM videos ORDER BY created_at DESC').fetchall()
        return [self.public(row) for row in rows]

    def row(self, identity):
        with self.h.database() as db:
            row = db.execute('SELECT * FROM videos WHERE id=?', (identity,)).fetchone()
        if not row:
            raise ValueError('Video not found.')
        return row

    def directory(self, project_id):
        if project_id:
            project = self.h.project_row(project_id)
            if not project or project['archived']:
                raise ValueError('Restore or choose an active project first.')
            directory = Path(project['package_path']) / 'Videos'
        else:
            directory = self.h.GENERATIONS_DIR / 'Videos'
        directory.mkdir(parents=True, exist_ok=True)
        return directory

    def probe(self, path):
        result = subprocess.run([str(FFPROBE), '-v', 'error', '-show_streams', '-show_format',
                                 '-of', 'json', str(path)], capture_output=True, text=True, timeout=30)
        if result.returncode:
            raise ValueError('The video could not be read by FFprobe.')
        info = json.loads(result.stdout)
        stream = next((s for s in info.get('streams', []) if s.get('codec_type') == 'video'), None)
        if not stream:
            raise ValueError('No video stream was found.')
        rate = stream.get('avg_frame_rate', '24/1').split('/')
        fps = float(rate[0]) / max(float(rate[-1]), 1)
        duration = float(stream.get('duration') or info.get('format', {}).get('duration', 0))
        if not math.isfinite(duration) or not 0 < duration <= 3600:
            raise ValueError('Video duration must be between zero and one hour.')
        return {'width': int(stream['width']), 'height': int(stream['height']), 'duration': duration,
                'fps': fps, 'frames': int(stream.get('nb_frames') or round(duration * fps)),
                'has_audio': any(s.get('codec_type') == 'audio' for s in info['streams'])}

    def thumbnail(self, path, target):
        result = subprocess.run([str(FFMPEG), '-nostdin', '-v', 'error', '-y', '-i', str(path),
                                 '-frames:v', '1', '-vf', 'scale=480:480:force_original_aspect_ratio=decrease',
                                 str(target)], capture_output=True, timeout=30)
        if result.returncode or not target.is_file():
            raise RuntimeError('Video thumbnail creation failed.')

    def insert(self, identity, path, thumbnail, metadata, project_id=None, parent_id=None,
               source_generation_id=None, imported_from=None, created_at=None):
        now = self.h.iso_now()
        with self.h.database() as db:
            db.execute('INSERT INTO videos VALUES (?,?,?,?,?,?,?,?,?)',
                       (identity, project_id, parent_id, source_generation_id, str(path), str(thumbnail),
                        imported_from, created_at or now, json.dumps(metadata)))
            if project_id:
                db.execute('UPDATE projects SET updated_at=? WHERE id=?', (now, project_id))
        return self.public(self.row(identity))

    def import_video(self, payload):
        original = Path(str(payload.get('path', ''))).expanduser().resolve()
        if not original.is_file() or original.suffix.lower() not in ('.mp4', '.mov', '.m4v'):
            raise ValueError('Choose a local MP4, MOV or M4V video.')
        with self.h.database() as db:
            existing = db.execute('SELECT * FROM videos WHERE imported_from=?', (str(original),)).fetchone()
        if existing:
            return self.public(existing)
        metadata = {'prompt': '', 'seed': None, 'model': 'Imported video', 'quantization': None,
                    'generation_time': None, 'mode': 'import', 'source_image_path': None,
                    'settings': {}, 'upscale_method': None}
        # Recover metadata from the earlier local LTX tool without altering originals.
        sidecar = LTX_ROOT / 'ltx-studio/metadata' / (original.stem + '.json')
        created = dt.datetime.fromtimestamp(original.stat().st_mtime, dt.timezone.utc).isoformat()
        if original.parent == (LTX_ROOT / 'outputs').resolve() and sidecar.is_file():
            previous = json.loads(sidecar.read_text())
            for key in ('prompt', 'seed', 'generation_time', 'mode', 'model'):
                if key in previous:
                    metadata[key] = previous[key]
            metadata['quantization'] = 'Q8'
            metadata['settings'] = previous
            created = previous.get('completed') or created
            source = previous.get('source_image')
            if source and Path(source).name == source:
                candidate = LTX_ROOT / 'ltx-studio/uploads' / source
                if candidate.is_file():
                    metadata['source_image_path'] = str(self.copy_reference(candidate))
        metadata.update(self.probe(original))
        identity = str(uuid.uuid4())
        project_id = payload.get('project_id') or None
        destination = self.directory(project_id) / (identity + original.suffix.lower())
        thumbnail = self.h.THUMBNAILS_DIR / (identity + '.jpg')
        try:
            shutil.copy2(original, destination)
            self.thumbnail(destination, thumbnail)
            return self.insert(identity, destination, thumbnail, metadata, project_id,
                               imported_from=str(original), created_at=created)
        except Exception:
            destination.unlink(missing_ok=True)
            thumbnail.unlink(missing_ok=True)
            raise

    def copy_reference(self, path):
        target = self.h.REFERENCES_DIR / ('video-' + str(uuid.uuid4()) + '.png')
        with Image.open(path) as image:
            image.load()
            if image.width * image.height > 80_000_000:
                raise ValueError('Reference image is too large.')
            from PIL import ImageOps
            ImageOps.exif_transpose(image).convert('RGB').save(target)
        return target

    def validate(self, payload):
        if not self.capabilities()['available']:
            raise ValueError(self.capabilities()['notice'])
        prompt = str(payload.get('prompt', '')).strip()
        if not 1 <= len(prompt) <= 8000:
            raise ValueError('Enter a video prompt of up to 8,000 characters.')
        width, height = int(payload.get('width', 960)), int(payload.get('height', 512))
        if min(width, height) < 256 or max(width, height) > 1280 or width % 64 or height % 64 or width * height > 1280 * 704:
            raise ValueError('Video dimensions must be multiples of 64, from 256 to 1280, at most 1280 × 704 pixels.')
        seconds = float(payload.get('duration', 2))
        if not math.isfinite(seconds) or not 1 <= seconds <= 20:
            raise ValueError('Duration must be between 1 and 20 seconds.')
        frames = round(seconds * 24 / 8) * 8 + 1
        seed = int(payload.get('seed', -1))
        if seed == -1:
            seed = int.from_bytes(os.urandom(4), 'big')
        if not 0 <= seed <= 4294967295:
            raise ValueError('Seed must be between 0 and 4294967295, or -1 for random.')
        project_id = payload.get('project_id') or None
        self.directory(project_id)
        source_id = payload.get('source_generation_id') or None
        source_path = payload.get('reference_path') or None
        if source_id:
            row = self.h.generation_row(source_id)
            if not row:
                raise ValueError('Source image no longer exists.')
            source_path = row['image_path']
        if source_path and not Path(source_path).is_file():
            raise ValueError('Reference image is missing; restore its project or choose another image.')
        return {'prompt': prompt, 'width': width, 'height': height, 'requested_duration': seconds,
                'frames': frames, 'fps': 24, 'seed': seed, 'project_id': project_id,
                'source_generation_id': source_id, 'reference_path': source_path}

    def start(self, payload, upscale=False):
        if upscale:
            source = self.public(self.row(payload.get('video_id')))
            if source['archived'] or not Path(source['video_path']).is_file():
                raise ValueError('Restore this video before upscaling it.')
            if source['width'] * source['height'] > 3840 * 2160:
                raise ValueError('The source exceeds the supported 4K upscale input size.')
            project_id = payload.get('project_id', source['project_id']) or None
            self.directory(project_id)
            config = {'source': source, 'project_id': project_id}
        else:
            config = self.validate(payload)
        if not upscale and memory_pressure_level() > 1:
            raise RuntimeError('macOS is reporting memory pressure. Free memory before starting LTX.')
        job = self.h.reserve_job('video_upscale' if upscale else 'video')
        self.cancel_event.clear()
        self.thread = threading.Thread(target=self.run, args=(job['id'], config, upscale), daemon=True)
        self.thread.start()
        return job

    def update(self, identity, **changes):
        with self.h.JOBS_LOCK:
            self.h.JOBS[identity].update(changes)

    def run_process(self, command, environment, identity):
        log_path = self.h.APP_SUPPORT / ('video-job-' + identity + '.log')
        with log_path.open('a') as log:
            with self.process_lock:
                if self.cancel_event.is_set():
                    raise InterruptedError('Cancelled')
                self.process = subprocess.Popen([str(self.h.MFLUX_PYTHON), str(Path(__file__).with_name("video_process.py")), str(os.getpid()), *command], stdout=log, stderr=subprocess.STDOUT,
                    stdin=subprocess.DEVNULL, env=environment, start_new_session=True)
                process = self.process
            started = time.monotonic()
            pressure_check = started
            while process.poll() is None:
                if self.cancel_event.wait(0.3):
                    self.stop_process()
                    raise InterruptedError('Cancelled')
                if time.monotonic() - pressure_check >= 1:
                    pressure_check = time.monotonic()
                    if memory_pressure_level() > 1:
                        self.stop_process()
                        raise RuntimeError('Video processing stopped because macOS reported memory pressure. Free memory before trying again.')
                if time.monotonic() - started > 3600:
                    self.stop_process()
                    raise RuntimeError('Video processing exceeded the one-hour time limit.')
                # Log output includes pipeline stages and progress; do not invent percentages.
                with log_path.open('rb') as reader:
                    reader.seek(max(0, log_path.stat().st_size - 4096))
                    lines = re.split(r'[\r\n]+', reader.read().decode('utf-8', 'replace'))
                clean = [re.sub(r'\x1b\[[0-9;]*m', '', line).strip() for line in lines if line.strip()]
                self.update(identity, elapsed=time.monotonic() - started,
                            message=clean[-1][-200:] if clean else 'Loading LTX-2.5…')
            with self.process_lock:
                if self.process is process:
                    self.process = None
            if self.cancel_event.is_set():
                raise InterruptedError('Cancelled')
            if process.returncode:
                tail = log_path.read_text(errors='replace')[-2500:]
                raise RuntimeError('Video processing failed. ' + tail)

    def run(self, identity, config, upscale):
        path = None
        thumbnail = self.h.THUMBNAILS_DIR / (identity + '.jpg')
        reference = None
        committed = False
        started = time.monotonic()
        try:
            path = self.directory(config['project_id']) / (identity + '.mp4')
            self.update(identity, state='running', phase='loading', message='Releasing image model memory…')
            self.h.cancel_idle_timer()
            # Exit the process so Metal allocations are gone before LTX loads.
            with self.h.WORKER.command_lock:
                self.h.WORKER.shutdown()
            environment = dict(os.environ, HF_HOME=str(LTX_ROOT / '.hf'), HF_HUB_OFFLINE='1',
                               TRANSFORMERS_OFFLINE='1', HF_HUB_DISABLE_TELEMETRY='1',
                               DO_NOT_TRACK='1', LTX2_GEMMA_MAX_LENGTH='512', PYTHONUNBUFFERED='1', PYTHONDONTWRITEBYTECODE='1',
                               PATH=str(LTX_ROOT / '.venv/bin') + ':/usr/bin:/bin')
            if upscale:
                source = config['source']
                metadata = {key: source.get(key) for key in ('prompt', 'seed', 'model', 'quantization', 'source_image_path')}
                metadata.update(mode='upscale', upscale_method='FFmpeg Lanczos 2× (non-AI)',
                                settings={'scale': 2, 'filter': 'lanczos', 'source_width': source['width'], 'source_height': source['height']})
                command = [str(FFMPEG), '-nostdin', '-v', 'error', '-y', '-i', source['video_path'],
                           '-map', '0:v:0', '-map', '0:a?', '-vf', 'scale=iw*2:ih*2:flags=lanczos',
                           '-c:v', 'libx264', '-crf', '18', '-preset', 'medium', '-pix_fmt', 'yuv420p',
                           '-c:a', 'aac', '-movflags', '+faststart', str(path)]
                self.update(identity, phase='upscaling', message='FFmpeg Lanczos 2× · non-AI')
            else:
                if config['reference_path']:
                    reference = self.copy_reference(config['reference_path'])
                spatial = 2 if max(config['width'], config['height']) >= 1280 or min(config['width'], config['height']) >= 720 else 1
                temporal = 1 if config['frames'] <= 33 else 2
                command = [str(PYTHON), '-m', 'ltx_pipelines_mlx.cli', 'generate', '--model', str(MODEL),
                           '--prompt', config['prompt'], '--output', str(path), '--width', str(config['width']),
                           '--height', str(config['height']), '--frames', str(config['frames']),
                           '--frame-rate', '24', '--seed', str(config['seed']), '--distilled', '--low-ram',
                           '--tile-frames', str(temporal), '--tile-overlap', '4']
                if spatial > 1:
                    command += ['--tile-spatial', str(spatial)]
                if reference:
                    command += ['--image', str(reference), '0', '1.0']
                metadata = {'prompt': config['prompt'], 'seed': config['seed'], 'model': 'LTX-2.5 distilled',
                            'quantization': 'Q8', 'mode': 'i2v' if reference else 't2v',
                            'source_image_path': str(reference) if reference else None, 'upscale_method': None,
                            'settings': dict(config, runtime='0.16.3', model_path=str(MODEL), low_ram=True,
                                             tile_frames=temporal, tile_overlap=4, tile_spatial=spatial)}
                self.update(identity, phase='generating', message='Loading LTX-2.5 · Q8 · low RAM…')
            self.run_process(command, environment, identity)
            self.update(identity, phase='saving', message='Saving video and thumbnail…')
            metadata.update(self.probe(path))
            metadata['generation_time'] = time.monotonic() - started
            self.thumbnail(path, thumbnail)
            if self.cancel_event.is_set():
                raise InterruptedError('Cancelled')
            result = self.insert(identity, path, thumbnail, metadata, config['project_id'],
                config['source']['id'] if upscale else None,
                config['source'].get('source_generation_id') if upscale else config['source_generation_id'])
            committed = True
            self.update(identity, state='complete', phase='complete', message='Video ready', video=result,
                        model_status=self.h.WORKER.public_status())
        except InterruptedError:
            self.update(identity, state='cancelled', phase='cancelled', message='Video processing cancelled.')
        except Exception as error:
            self.update(identity, state='error', phase='error', message=str(error))
        finally:
            self.stop_process()
            if not committed:
                for item in (path, thumbnail, reference):
                    if item:
                        item.unlink(missing_ok=True)
            self.h.release_job(identity)

    def stop_process(self):
        with self.process_lock:
            process = self.process
            if process and process.poll() is None:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(process.pid, signal.SIGKILL)
                    process.wait(timeout=3)
            self.process = None

    def cancel(self, identity):
        with self.h.JOBS_LOCK:
            job = self.h.JOBS.get(identity)
            if not job or job.get('kind') not in ('video', 'video_upscale'):
                raise ValueError('No cancellable video job was found.')
            if job['state'] in ('complete', 'error', 'cancelled'):
                return {'ok': True}
            if self.h.ACTIVE_JOB_ID != identity:
                raise ValueError('This video job is no longer active.')
            self.cancel_event.set()
        self.stop_process()
        return {'ok': True}

    def shutdown(self):
        self.cancel_event.set()
        self.stop_process()
        if self.thread and self.thread is not threading.current_thread():
            self.thread.join(timeout=8)

    def rename_paths(self, db, project_id, old, new):
        for row in db.execute('SELECT id, video_path FROM videos WHERE project_id=?', (project_id,)).fetchall():
            path = Path(row['video_path'])
            if old in path.parents:
                db.execute('UPDATE videos SET video_path=? WHERE id=?', (str(new / path.relative_to(old)), row['id']))

    def delete(self, identity):
        row = self.row(identity)
        project = self.h.project_row(row['project_id']) if row['project_id'] else None
        if project and project['archived']:
            raise ValueError('Restore the project before deleting a video.')
        with self.h.database() as db:
            db.execute('UPDATE videos SET parent_id=NULL WHERE parent_id=?', (identity,))
            db.execute('DELETE FROM videos WHERE id=?', (identity,))
        for name in ('video_path', 'thumbnail_path'):
            Path(row[name]).unlink(missing_ok=True)

    def move(self, identity, project_id):
        row = self.row(identity)
        if self.public(row)['archived']:
            raise ValueError('Restore the project before moving a video.')
        path = Path(row['video_path'])
        destination = self.directory(project_id) / path.name
        if path.resolve() != destination.resolve():
            shutil.move(path, destination)
        with self.h.database() as db:
            db.execute('UPDATE videos SET project_id=?, video_path=? WHERE id=?', (project_id, str(destination), identity))
        return self.public(self.row(identity))
