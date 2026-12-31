#!/usr/bin/env python3
"""Vision's app-managed Pocket TTS setup and persistent local speech service.

Setup is the only command that uses the network. It installs exact package versions and
checksum-verified, immutable public model/voice assets below the supplied LocalVoice root.
The service reads bounded JSON Lines requests from stdin and writes JSON Lines events and
16-bit PCM WAV files. Text is never an argv entry or a log message.

This deliberately uses Kyutai's public model without voice cloning. No Hugging Face token is
needed or read. "butler" is Vision's honest presentation preset for the pretrained Charles
voice, not a celebrity impression or a claim of affiliation with any fictional AI.
"""
from __future__ import annotations

import argparse
import base64
import contextlib
import hashlib
import json
import os
from pathlib import Path
import platform
import queue
import re
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.request
import wave

POCKET_VERSION = "4.0.1"
POCKET_SOURCE_REVISION = "a922b912dfa366975294afb568d815b305acde5d"  # v4.0.1
POCKET_WHEEL = "pocket_tts-4.0.1-py3-none-any.whl"
POCKET_WHEEL_SHA256 = "a6baf5fd9195399a632d7ef1cb75d4ee772b8d3534c85b90164b39c687a69961"
MODEL_REPOSITORY = "kyutai/pocket-tts-without-voice-cloning"
MODEL_REVISION = "a7056f505a4a8ca72d8b5fb1440071d6f1a35739"
MODEL_NAME = "english_2026-10"
MODEL_CONFIG_SHA256 = "8d0995b68708db77558b1a385df1fca7fd2f3d240da7619f864a9d37a7154af6"
UV_VERSION = "0.14.0"
UV_HASHES = {
    "arm64": "9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1",
    "x86_64": "07fdb9ee2c47f75a690aa112499a47795d16f4d4c6003e1fb039d129a7f75f45",
}

# Resolved on macOS ARM64 / CPython 3.12 from pocket-tts==4.0.1. Exact transitive pins keep
# retries and future installations reproducible. Tokenizers 0.23.3 retains the API tested in the
# upstream 0.23.2 lockfile while permitting the current hub 2.x (1.0 removed get_vocab_size).
# Binary-only installation avoids source builds. The Pocket wheel has a mandatory SHA-256 check.
PACKAGE_PINS = (
    "Jinja2==3.1.6", "MarkupSafe==3.0.4", "PyYAML==6.0.5", "Pygments==2.21.1",
    "annotated-doc==0.0.7", "annotated-types==0.9.0", "anyio==4.17.0",
    "certifi==2026.11.20", "charset-normalizer==3.5.3", "click==8.5.1",
    "einops==0.8.2", "fastapi==0.170.8", "filelock==4.7.0", "fsspec==2026.9.0",
    "h11==0.16.0", "hf-xet==1.8.2", "httpcore2==2.18.4", "httpx2==2.18.4",
    "huggingface_hub==2.9.0", "idna==3.22", "markdown-it-py==4.4.0", "mdurl==0.1.2",
    "mpmath==1.3.0", "networkx==3.7", "numpy==2.6.0", "opentelemetry-api==1.46.2",
    "packaging==26.4", "pydantic==2.14.4", "pydantic_core==2.50.5",
    "python-multipart==0.0.37", "requests==2.34.2", "rich==15.0.0",
    "safetensors==0.8.0", "scipy==1.18.1", "sentencepiece==0.2.3",
    "setuptools==84.2.1", "shellingham==1.5.4", "starlette==1.11.2", "sympy==1.14.0",
    "tokenizers==0.23.3", "torch==2.16.0", "tqdm==4.70.2", "truststore==0.10.5",
    "typer==0.35.0", "typing-inspection==0.4.5", "typing_extensions==4.16.0",
    "urllib3==2.8.1", "uvicorn==0.58.0",
)

# Immutable public assets. SHA-256 values for LFS files are the repository's LFS object ids;
# the two non-LFS digests were calculated from their exact pinned contents.
ASSETS = {
    "model.safetensors": (
        "languages/english/model.safetensors", 219029196,
        "4c56cbd171c63e8a26ea61f5d48b8a0cd8f3c51f4652c0ab9a19bfcced8c931d"),
    "tokenizer.json": (
        "languages/english/tokenizer.json", 245020,
        "f498428e1eafee50492f7be13dc9bfafcfc12e508cd0eb1b01c92ecd5d8c6687"),
    "tokenizer.model": (
        "languages/english/tokenizer.model", 59339,
        "d461765ae179566678c93091c5fa6f2984c31bbe990bf1aa62d92c64d91bc3f6"),
}
VOICES = {
    "butler": {
        "source": "charles", "label": "Butler · original assistant preset", "gender": "male",
        "license": "CC BY 4.0 (VCTK p254)",
        "description": "Vision's courteous AI-butler preset using the pretrained Charles voice; not an imitation of Paul Bettany or Jarvis.",
    },
    "charles": {
        "source": "charles", "label": "Charles · English male", "gender": "male",
        "license": "CC BY 4.0 (VCTK p254)", "description": "Kyutai pretrained Charles voice.",
    },
    "george": {
        "source": "george", "label": "George · English male", "gender": "male",
        "license": "CC BY 4.0 (VCTK p315)", "description": "Kyutai pretrained George voice.",
    },
    "michael": {
        "source": "michael", "label": "Michael · English male", "gender": "male",
        "license": "CC BY 4.0 (VCTK p360)", "description": "Kyutai pretrained Michael voice.",
    },
    "marius": {
        "source": "marius", "label": "Marius · English male", "gender": "male",
        "license": "CC0 (Kyutai voice donation)", "description": "Kyutai pretrained donated Marius voice.",
    },
    "alba": {
        "source": "alba", "label": "Alba · English female", "gender": "female",
        "license": "CC BY 4.0 (Alba MacKenna)", "description": "Kyutai pretrained casual Alba voice.",
    },
    "anna": {
        "source": "anna", "label": "Anna · English female", "gender": "female",
        "license": "CC BY 4.0 (VCTK p228)", "description": "Kyutai pretrained Anna voice.",
    },
    "mary": {
        "source": "mary", "label": "Mary · English female", "gender": "female",
        "license": "CC BY 4.0 (VCTK p333)", "description": "Kyutai pretrained Mary voice.",
    },
}
VOICE_ASSETS = {
    "charles.safetensors": (6195000, "007c66f069aa3a564139974e5d4e1e1902ae95d91e76963bee64f4309a75cf8f"),
    "george.safetensors": (5900088, "566330f66e20f95efd4fbea1e399e26dd84cf8e3ab1606e0114604e473dbc9fd"),
    "michael.safetensors": (7128888, "9f6538650ed3b664ab847d05244f51f04db22ce7ea00e2b285f51d91d6308ce0"),
    "marius.safetensors": (6244152, "05621a1fa88bfe110063dd6fd206d0262891e374a36a04edc309317e961f14c9"),
    "alba.safetensors": (6244152, "5850f417028fb2bf6de31e5e395e56ee7a21ac0e52ef31aebd4a6a2847d72e9c"),
    "anna.safetensors": (7620408, "626a19a37e3cbf5cac1e6893748c3f0dd2081b26b1ce787ae0deb42cb1ddb7f6"),
    "mary.safetensors": (5949240, "fc75f7c7cefa8c0b1957ac564037dfaac053dd067ceeffff27982f87314b5a35"),
}

MAX_TEXT_CHARACTERS = 4000
MAX_TEXT_UTF8 = 16_000
MAX_LINE_BYTES = 20_000
MAX_PENDING_REQUESTS = 8
REQUEST_ID = re.compile(r"^[A-Za-z0-9._-]{1,80}$")
PROTOCOL_STDOUT = sys.stdout


def emit(value):
    # Always use the original protocol stream, including while third-party stdout is redirected.
    PROTOCOL_STDOUT.write(json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n")
    PROTOCOL_STDOUT.flush()


def log(message):
    emit({"type": "log", "message": str(message)})


def fail(message):
    emit({"type": "error", "id": None, "code": "startup_failed", "message": str(message)})
    raise SystemExit(1)


def engine_dir(root):
    return Path(root).expanduser().resolve() / "engines" / "pocket"


def venv_python(root):
    return engine_dir(root) / "venv" / "bin" / "python"


def model_dir(root):
    return engine_dir(root) / "models"


def sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def atomic_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary, path)


def download(url, destination, expected_size, expected_sha256):
    """Download one immutable asset, checking size and SHA-256 before atomic publication."""
    destination = Path(destination)
    if destination.is_file():
        if destination.stat().st_size == expected_size and sha256(destination) == expected_sha256:
            return
        destination.unlink()
    destination.parent.mkdir(parents=True, exist_ok=True)
    partial = destination.with_name(destination.name + ".part")
    try:
        request = urllib.request.Request(url, headers={"User-Agent": "Vision-PocketVoice/1.0"})
        log("Downloading " + destination.name)
        digest = hashlib.sha256()
        done, last = 0, 0
        with urllib.request.urlopen(request, timeout=120) as response, partial.open("wb") as output:
            while True:
                block = response.read(1024 * 1024)
                if not block:
                    break
                done += len(block)
                if done > expected_size:
                    raise RuntimeError(destination.name + " exceeded its pinned size.")
                output.write(block)
                digest.update(block)
                if done - last >= 32 * 1024 * 1024:
                    log("  %d / %d MiB" % (done // 1048576, expected_size // 1048576))
                    last = done
        if done != expected_size or digest.hexdigest() != expected_sha256:
            raise RuntimeError(destination.name + " failed its pinned size/SHA-256 check.")
        os.replace(partial, destination)
    except Exception:
        try:
            partial.unlink()
        except FileNotFoundError:
            pass
        raise


def suitable_python():
    candidates = [sys.executable]
    for version in ("3.12", "3.13", "3.11", "3.10", "3.14"):
        candidates += ["/opt/homebrew/bin/python" + version, "/usr/local/bin/python" + version]
        found = shutil.which("python" + version)
        if found:
            candidates.append(found)
    seen = set()
    for candidate in candidates:
        if not candidate or candidate in seen or not Path(candidate).is_file():
            continue
        seen.add(candidate)
        try:
            result = subprocess.run(
                [candidate, "-c", "import sys; print(sys.version_info >= (3,10) and sys.version_info < (3,15))"],
                text=True, capture_output=True, timeout=10)
            if result.returncode == 0 and result.stdout.strip() == "True":
                return candidate
        except (OSError, subprocess.TimeoutExpired):
            pass
    return None


def find_uv(root):
    candidates = [Path(root) / "bin" / "uv", Path.home() / ".local" / "bin" / "uv",
                  Path("/opt/homebrew/bin/uv"), Path("/usr/local/bin/uv")]
    found = shutil.which("uv")
    if found:
        candidates.append(found)
    return next((str(path) for path in candidates if path.is_file() and os.access(path, os.X_OK)), None)


def install_uv(root):
    machine = platform.machine()
    if sys.platform != "darwin" or machine not in UV_HASHES:
        raise RuntimeError("Install Python 3.10–3.14; automatic Python bootstrap is unavailable on this platform.")
    asset_machine = "aarch64" if machine == "arm64" else "x86_64"
    asset = "uv-%s-apple-darwin.tar.gz" % asset_machine
    archive = Path(root) / "downloads" / asset
    # Use a size-bounded variant for uv while retaining mandatory digest verification.
    if not archive.is_file() or sha256(archive) != UV_HASHES[machine]:
        temporary = archive.with_suffix(".part")
        archive.parent.mkdir(parents=True, exist_ok=True)
        log("Downloading the pinned uv bootstrap")
        try:
            with urllib.request.urlopen("https://github.com/astral-sh/uv/releases/download/%s/%s" % (UV_VERSION, asset), timeout=120) as response, temporary.open("wb") as output:
                data = response.read(64 * 1024 * 1024 + 1)
                if len(data) > 64 * 1024 * 1024:
                    raise RuntimeError("The uv archive exceeded 64 MiB.")
                output.write(data)
            if sha256(temporary) != UV_HASHES[machine]:
                raise RuntimeError("The uv download failed its SHA-256 check.")
            os.replace(temporary, archive)
        except Exception:
            try:
                temporary.unlink()
            except FileNotFoundError:
                pass
            raise
    target = Path(root) / "downloads" / "uv-pocket-extract"
    if target.exists():
        shutil.rmtree(target)
    target.mkdir(parents=True)
    with tarfile.open(archive, "r:gz") as tar:
        for member in tar.getmembers():
            path = Path(member.name)
            if path.is_absolute() or ".." in path.parts or member.issym() or member.islnk():
                raise RuntimeError("Unsafe path in the uv archive.")
        tar.extractall(target)
    binary = next(target.rglob("uv"), None)
    if binary is None:
        raise RuntimeError("The uv archive did not contain uv.")
    destination = Path(root) / "bin" / "uv"
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(binary, destination)
    destination.chmod(destination.stat().st_mode | stat.S_IXUSR)
    return str(destination)


def run_checked(command, env=None):
    log("Running " + Path(command[0]).name + " " + command[1])
    result = subprocess.run(command, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    for line in (result.stdout or "").strip().splitlines()[-10:]:
        if line.strip():
            log(line)
    if result.returncode:
        raise RuntimeError("%s failed with status %d; see the JSONL setup log." % (Path(command[0]).name, result.returncode))
    return result.stdout


def ensure_packages(root):
    python = venv_python(root)
    uv = find_uv(root)
    base = suitable_python()
    if not python.is_file():
        if base is None and uv is None:
            uv = install_uv(root)
        env = os.environ.copy()
        env.update({"UV_PYTHON_INSTALL_DIR": str(Path(root) / "python"),
                    "UV_CACHE_DIR": str(Path(root) / "cache" / "uv")})
        log("Creating Pocket TTS's private Python environment")
        if uv:
            run_checked([uv, "venv", "--python", base or "3.12", str(python.parent.parent)], env)
        else:
            run_checked([base, "-m", "venv", str(python.parent.parent)], env)
    wheel = engine_dir(root) / "downloads" / POCKET_WHEEL
    wheel_url = "https://files.pythonhosted.org/packages/6c/33/e95df6d67fac720836b8240cb2512a253c0e64da85b9c485df31aad0ce71/" + POCKET_WHEEL
    if not wheel.is_file() or wheel.stat().st_size != 100708 or sha256(wheel) != POCKET_WHEEL_SHA256:
        download(wheel_url, wheel, 100708, POCKET_WHEEL_SHA256)
    args = list(PACKAGE_PINS) + [str(wheel)]
    env = os.environ.copy()
    env.update({"UV_CACHE_DIR": str(Path(root) / "cache" / "uv"), "PIP_DISABLE_PIP_VERSION_CHECK": "1"})
    log("Installing exact Pocket TTS package and dependency pins")
    if uv:
        run_checked([uv, "pip", "install", "--python", str(python), "--only-binary=:all:"] + args, env)
    else:
        run_checked([str(python), "-m", "pip", "install", "--only-binary=:all:"] + args, env)
    code = "import importlib.metadata as m; import pocket_tts, torch; assert m.version('pocket-tts')=='%s'; print('Pocket TTS %%s; torch %%s' %% (m.version('pocket-tts'),torch.__version__))" % POCKET_VERSION
    run_checked([str(python), "-c", code], env)


def write_runtime_config(root):
    upstream = model_dir(root) / "english.upstream.yaml"
    source = "https://raw.githubusercontent.com/kyutai-labs/pocket-tts/%s/pocket_tts/config/english.yaml" % POCKET_SOURCE_REVISION
    download(source, upstream, 1652, MODEL_CONFIG_SHA256)
    lines = []
    for line in upstream.read_text(encoding="utf-8").splitlines():
        stripped = line.lstrip()
        indent = line[:len(line) - len(stripped)]
        if stripped.startswith("weights_path:") or stripped.startswith("weights_path_without_voice_cloning:"):
            key = stripped.split(":", 1)[0]
            line = indent + key + ": " + json.dumps(str(model_dir(root) / "model.safetensors"))
        elif stripped.startswith("tokenizer_path:"):
            line = indent + "tokenizer_path: " + json.dumps(str(model_dir(root) / "tokenizer.json"))
        lines.append(line)
    destination = model_dir(root) / "english.yaml"
    temporary = destination.with_suffix(".tmp")
    temporary.write_text("\n".join(lines) + "\n", encoding="utf-8")
    os.replace(temporary, destination)


def setup(root):
    started = time.monotonic()
    engine_dir(root).mkdir(parents=True, exist_ok=True)
    # Setup never consumes credentials; the selected model and voices are intentionally ungated.
    os.environ.pop("HF_TOKEN", None)
    os.environ.pop("HUGGING_FACE_HUB_TOKEN", None)
    ensure_packages(root)
    write_runtime_config(root)
    for name, (remote, size, digest) in ASSETS.items():
        download("https://huggingface.co/%s/resolve/%s/%s" % (MODEL_REPOSITORY, MODEL_REVISION, remote),
                 model_dir(root) / name, size, digest)
    voices = model_dir(root) / "voices"
    for name, (size, digest) in VOICE_ASSETS.items():
        remote = "languages/english/embeddings/" + name
        download("https://huggingface.co/%s/resolve/%s/%s" % (MODEL_REPOSITORY, MODEL_REVISION, remote),
                 voices / name, size, digest)
    atomic_json(engine_dir(root) / "manifest.json", {
        "schema": 1, "packageVersion": POCKET_VERSION, "sourceRevision": POCKET_SOURCE_REVISION,
        "model": MODEL_NAME, "modelRepository": MODEL_REPOSITORY, "modelRevision": MODEL_REVISION,
        "voiceCloning": False, "voices": VOICES,
        "assets": {name: {"sha256": value[2], "bytes": value[1]} for name, value in ASSETS.items()},
        "voiceAssets": {name: {"sha256": value[1], "bytes": value[0]} for name, value in VOICE_ASSETS.items()},
    })
    log("Pocket TTS setup completed in %.2f s; inference needs no network or token." % (time.monotonic() - started))
    emit(status(root))


def status(root):
    directory = engine_dir(root)
    missing = []
    if not venv_python(root).is_file():
        missing.append("private Python environment")
    site_packages = list((directory / "venv" / "lib").glob("python*/site-packages")) if (directory / "venv" / "lib").is_dir() else []
    if not any((base / ("pocket_tts-%s.dist-info" % POCKET_VERSION)).is_dir() for base in site_packages):
        missing.append("Pocket TTS Python package")
    if not any(any(base.glob("torch-*.dist-info")) for base in site_packages):
        missing.append("PyTorch runtime")
    manifest_path = directory / "manifest.json"
    manifest = None
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        if manifest.get("packageVersion") != POCKET_VERSION or manifest.get("modelRevision") != MODEL_REVISION:
            missing.append("outdated installation manifest")
    except (OSError, ValueError):
        missing.append("installation manifest")
    expected = [(model_dir(root) / "english.yaml", None)]
    expected += [(model_dir(root) / name, value[1]) for name, value in ASSETS.items()]
    expected += [(model_dir(root) / "voices" / name, value[0]) for name, value in VOICE_ASSETS.items()]
    for path, size in expected:
        if not path.is_file() or path.stat().st_size == 0 or (size is not None and path.stat().st_size != size):
            missing.append(path.name)
    missing = list(dict.fromkeys(missing))
    ready = not missing
    detail = ("Pocket TTS %s · %s · %d pretrained voice options · ready for local offline inference; voice cloning disabled."
              % (POCKET_VERSION, MODEL_NAME, len(VOICES))) if ready else "Pocket TTS is not ready — missing: " + ", ".join(missing) + "."
    return {
        "type": "status", "engine": "pocket", "ready": ready, "missing": missing, "detail": detail,
        "packageVersion": POCKET_VERSION, "sourceRevision": POCKET_SOURCE_REVISION,
        "model": MODEL_NAME, "modelRepository": MODEL_REPOSITORY, "modelRevision": MODEL_REVISION,
        "voiceCloning": False, "voices": [{"id": name, **voice} for name, voice in VOICES.items()],
        "root": str(directory),
    }


def valid_request_id(value):
    return isinstance(value, str) and REQUEST_ID.fullmatch(value) is not None


def validate_speak(request):
    if not isinstance(request, dict) or request.get("op") != "speak":
        raise ValueError("Expected op 'speak'.")
    identifier = request.get("id")
    if not valid_request_id(identifier):
        raise ValueError("A request id must be 1–80 ASCII letters, digits, '.', '_' or '-'.")
    text = request.get("text")
    if not isinstance(text, str) or not text.strip():
        raise ValueError("There is no text to speak.")
    if len(text) > MAX_TEXT_CHARACTERS or len(text.encode("utf-8")) > MAX_TEXT_UTF8:
        raise ValueError("Pocket speech text exceeds the 4,000 character / 16,000 byte request limit.")
    voice = request.get("voice", "butler")
    if voice not in VOICES:
        raise ValueError("Choose a configured pretrained Pocket voice.")
    output = request.get("output")
    if output is not None:
        if not isinstance(output, str) or len(output) > 4096 or not Path(output).is_absolute() or Path(output).suffix.lower() != ".wav":
            raise ValueError("Speech output must be an absolute, non-existing .wav path.")
    return identifier, text, voice, output


class SpeechRequest:
    def __init__(self, identifier, text, voice, output):
        self.id = identifier
        self.text = text
        self.voice = voice
        self.output = output
        self.created_output = False
        self.cancel = threading.Event()


class PocketService:
    def __init__(self, root, default_voice):
        if default_voice not in VOICES:
            raise ValueError("Choose a configured pretrained Pocket voice.")
        self.root = str(Path(root).expanduser().resolve())
        os.environ.update({
            "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1",
            "DO_NOT_TRACK": "1", "TOKENIZERS_PARALLELISM": "false", "PYTHONNOUSERSITE": "1",
            "HF_HOME": str(Path(self.root) / "cache" / "huggingface"),
        })
        os.environ.pop("HF_TOKEN", None)
        os.environ.pop("HUGGING_FACE_HUB_TOKEN", None)
        self.pending = queue.Queue(maxsize=MAX_PENDING_REQUESTS)
        self.requests = {}
        self.lock = threading.Lock()
        self.stopping = False
        self.voice_states = {}
        started = time.monotonic()
        # Third-party stdout is never allowed to corrupt the JSONL protocol.
        with contextlib.redirect_stdout(sys.stderr):
            import numpy as np
            import torch
            from pocket_tts import TTSModel
            self.np = np
            threads = max(1, min(4, int(os.environ.get("POCKET_TTS_THREADS", "2"))))
            torch.set_num_threads(threads)
            torch.set_num_interop_threads(1)
            self.model = TTSModel.load_model(config=str(model_dir(self.root) / "english.yaml"))
        self.model_load_ms = (time.monotonic() - started) * 1000
        self.default_voice = default_voice
        voice_started = time.monotonic()
        self.voice_state(default_voice)
        self.voice_load_ms = (time.monotonic() - voice_started) * 1000
        self.sample_rate = int(self.model.sample_rate)

    def voice_state(self, voice):
        source = VOICES[voice]["source"]
        if source not in self.voice_states:
            path = model_dir(self.root) / "voices" / (source + ".safetensors")
            with contextlib.redirect_stdout(sys.stderr):
                self.voice_states[source] = self.model.get_state_for_audio_prompt(str(path))
        return self.voice_states[source]

    def serve(self):
        worker = threading.Thread(target=self.work, name="pocket-tts-worker", daemon=True)
        worker.start()
        emit({"type": "ready", "protocol": 1, "engine": "pocket", "packageVersion": POCKET_VERSION,
              "model": MODEL_NAME, "modelRevision": MODEL_REVISION, "voice": self.default_voice,
              "sampleRate": self.sample_rate, "voiceCloning": False,
              "modelLoadMs": round(self.model_load_ms, 3), "voiceLoadMs": round(self.voice_load_ms, 3),
              "voices": [{"id": name, **voice} for name, voice in VOICES.items()]})
        try:
            while True:
                line = sys.stdin.buffer.readline(MAX_LINE_BYTES + 1)
                if not line:
                    break
                if len(line) > MAX_LINE_BYTES or not line.endswith(b"\n"):
                    # Drain an overlong record without retaining it, then recover at the next JSONL boundary.
                    if not line.endswith(b"\n"):
                        while line and not line.endswith(b"\n"):
                            line = sys.stdin.buffer.readline(MAX_LINE_BYTES + 1)
                    emit({"type": "error", "id": None, "code": "request_too_large",
                          "message": "The request exceeds the 20,000 byte protocol limit."})
                    continue
                try:
                    request = None
                    request = json.loads(line.decode("utf-8"))
                    if not isinstance(request, dict):
                        raise ValueError("A request must be a JSON object.")
                    operation = request.get("op")
                    if operation == "speak":
                        identifier, text, voice, output = validate_speak(request)
                        item = SpeechRequest(identifier, text, voice, output)
                        with self.lock:
                            if self.stopping:
                                raise ValueError("The Pocket service is stopping.")
                            if identifier in self.requests:
                                raise ValueError("That request id is already active or queued.")
                            self.requests[identifier] = item
                        try:
                            self.pending.put_nowait(item)
                        except queue.Full:
                            with self.lock:
                                self.requests.pop(identifier, None)
                            raise ValueError("The Pocket request queue is full; retry after a request finishes.")
                    elif operation == "cancel":
                        identifier = request.get("id")
                        if not valid_request_id(identifier):
                            raise ValueError("cancel needs a valid request id.")
                        with self.lock:
                            item = self.requests.get(identifier)
                            if item:
                                item.cancel.set()
                    elif operation == "shutdown":
                        break
                    else:
                        raise ValueError("Expected op 'speak', 'cancel' or 'shutdown'.")
                except Exception as error:
                    identifier = None
                    try:
                        candidate = request.get("id")
                        if valid_request_id(candidate):
                            identifier = candidate
                    except Exception:
                        pass
                    emit({"type": "error", "id": identifier, "code": "invalid_request", "message": str(error)})
        finally:
            with self.lock:
                self.stopping = True
                for item in self.requests.values():
                    item.cancel.set()
            # Wake a worker blocked on an empty queue. A full queue drains promptly because every
            # outstanding item has its cancellation event set; never strand shutdown for 10 seconds.
            while worker.is_alive():
                try:
                    self.pending.put(None, timeout=0.1)
                    break
                except queue.Full:
                    continue
            worker.join(10)

    def work(self):
        while True:
            item = self.pending.get()
            if item is None:
                break
            if item.cancel.is_set():
                self.finish_cancelled(item)
                continue
            emit({"type": "started", "id": item.id})
            try:
                self.synthesize(item)
            except Exception as error:
                # Do not serialize arbitrary exception text: an upstream error could contain the private input.
                if item.cancel.is_set() or self.stopping:
                    self.finish_cancelled(item)
                else:
                    self.remove_output(item)
                    emit({"type": "error", "id": item.id, "code": "inference_failed",
                          "message": "Pocket TTS inference failed (%s)." % type(error).__name__})
                    self.complete(item)

    def remove_output(self, item):
        if item.created_output and item.output:
            try:
                Path(item.output).unlink()
            except FileNotFoundError:
                pass
        item.created_output = False

    def finish_cancelled(self, item):
        self.remove_output(item)
        emit({"type": "cancelled", "id": item.id})
        self.complete(item)

    def complete(self, item):
        with self.lock:
            self.requests.pop(item.id, None)

    def synthesize(self, item):
        started = time.monotonic()
        output = Path(item.output) if item.output else None
        if output is None:
            folder = engine_dir(self.root) / "requests"
            folder.mkdir(parents=True, exist_ok=True, mode=0o700)
            descriptor, name = tempfile.mkstemp(prefix="pocket-", suffix=".wav", dir=str(folder))
            output = Path(name)
        else:
            output.parent.mkdir(parents=True, exist_ok=True)
            descriptor = os.open(str(output), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        item.output = str(output)
        item.created_output = True
        frames = 0
        sequence = 0
        first_audio_ms = None
        try:
            with os.fdopen(descriptor, "wb") as raw, wave.open(raw, "wb") as wav:
                wav.setnchannels(1)
                wav.setsampwidth(2)
                wav.setframerate(self.sample_rate)
                with contextlib.redirect_stdout(sys.stderr):
                    stream = self.model.generate_audio_stream(self.voice_state(item.voice), item.text,
                                                               copy_state=True, stop=item.cancel)
                    for audio in stream:
                        if item.cancel.is_set():
                            break
                        values = audio.detach().cpu().numpy() if hasattr(audio, "detach") else self.np.asarray(audio)
                        values = self.np.asarray(values, dtype=self.np.float32).reshape(-1)
                        if values.size == 0:
                            continue
                        if not self.np.isfinite(values).all():
                            raise RuntimeError("non-finite audio")
                        pcm = self.np.clip(self.np.rint(values * 32767.0), -32768, 32767).astype("<i2").tobytes()
                        wav.writeframesraw(pcm)
                        count = len(pcm) // 2
                        frames += count
                        elapsed = (time.monotonic() - started) * 1000
                        if first_audio_ms is None:
                            first_audio_ms = elapsed
                        emit({"type": "audio", "id": item.id, "sequence": sequence, "sampleRate": self.sample_rate,
                              "pcm16": base64.b64encode(pcm).decode("ascii"), "frames": count,
                              "elapsedMs": round(elapsed, 3)})
                        sequence += 1
            if item.cancel.is_set():
                self.finish_cancelled(item)
                return
            if frames == 0:
                raise RuntimeError("empty audio")
            with wave.open(str(output), "rb") as check:
                if check.getnchannels() != 1 or check.getsampwidth() != 2 or check.getframerate() != self.sample_rate or check.getnframes() != frames:
                    raise RuntimeError("WAV verification failed")
            generation_ms = (time.monotonic() - started) * 1000
            audio_ms = frames * 1000.0 / self.sample_rate
            emit({"type": "done", "id": item.id, "output": str(output), "bytes": output.stat().st_size,
                  "frames": frames, "sampleRate": self.sample_rate, "voice": item.voice,
                  "firstAudioMs": round(first_audio_ms, 3) if first_audio_ms is not None else None,
                  "generationMs": round(generation_ms, 3), "audioMs": round(audio_ms, 3),
                  "realtimeFactor": round(audio_ms / generation_ms, 3) if generation_ms > 0 else None})
            self.complete(item)
        except Exception:
            # fdopen owns the descriptor after entry; if opening the WAV itself failed, close is harmless.
            try:
                os.close(descriptor)
            except OSError:
                pass
            raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("status", "setup", "tts-service"))
    parser.add_argument("--root", required=True)
    parser.add_argument("--voice", default="butler")
    args = parser.parse_args()
    root = str(Path(args.root).expanduser().resolve())
    try:
        if args.command == "status":
            emit(status(root))
        elif args.command == "setup":
            setup(root)
        else:
            current = status(root)
            if not current["ready"]:
                raise RuntimeError(current["detail"] + " Run setup first.")
            PocketService(root, args.voice).serve()
    except KeyboardInterrupt:
        raise SystemExit(130)
    except Exception as error:
        # No request text is in scope during startup/setup. Request errors are sanitized in work().
        fail(str(error))


if __name__ == "__main__":
    # LocalVoiceProcess.cancel() targets this group, stopping setup children as well as the service.
    if hasattr(os, "setpgid"):
        try:
            os.setpgid(0, 0)
        except OSError:
            pass
    main()
