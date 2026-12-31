#!/usr/bin/env python3
"""Vision's app-managed, local-only voice runtime.

Setup is the only command allowed to use the network. Inference is run with the Hugging Face
hub in offline mode and NeuTTS telemetry explicitly disabled. The wire protocol is JSON Lines on
stdout/stdin; speech and text never go in a command-line argument or a log message.
"""
from __future__ import annotations

import argparse
import array
import base64
import ctypes as C
import gzip
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
import wave

NEUTTS_VERSION = "2.1.0"
NEUTTS_REPO = "neuphonic/neutts-mini-1"
NEUTTS_REVISION = "63e0677cc343cc022d7ed74c61530c768868de39"
KITTEN_REVISION = "f0282f0198d497b7256535b755f9f3e339c1baa7"
KITTEN_REPO = "KittenML/kitten-tts-nano-0.8-int8"
KITTEN_MODEL_REVISION = "84781d74e29ee25217551556398b42f80593a813"
KITTEN_FILES = ("config.json", "kitten_tts_nano_v0_8.onnx", "voices.npz")
TINYASR_REVISION = "c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
TINYASR_MODEL_REVISION = "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239"
UV_VERSION = "0.14.0"
UV_HASHES = {
    "arm64": "9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1",
    "x86_64": "07fdb9ee2c47f75a690aa112499a47795d16f4d4c6003e1fb039d129a7f75f45",
}

# One model can cover several languages. English deliberately uses the en-ru-uk model, which has
# tinyASR's end-of-turn head. Codes with script variants are normalized by tiny_language().
TINY_MODELS = {
    "en-ru-uk": ("en", "ru", "uk"), "en-es-it-pt": ("es", "it", "pt"),
    "en-fa": ("fa",), "en-km": ("km",), "fr-de": ("fr", "de"),
    "bg-sr-hr-bs-sl-mk": ("bg", "sr", "hr", "bs", "sl", "mk"),
    "gu-bn-pa-si-or-as": ("gu", "bn", "pa", "si", "or", "as"),
    "hi-mr-ur": ("hi", "mr", "ur"), "hu-fi-et": ("hu", "fi", "et"),
    "id-ms": ("id", "ms"), "ka-hy": ("ka", "hy"), "kk-ky": ("kk", "ky"),
    "lt-lv": ("lt", "lv"), "nl-sv-no-da-is-af": ("nl", "sv", "no", "nb", "nn", "da", "is", "af"),
    "pl-cs-sk": ("pl", "cs", "sk"), "ro-sq": ("ro", "sq"),
    "ta-te-kn-ml": ("ta", "te", "kn", "ml"), "th-lo": ("th", "lo"),
    "tr-az": ("tr", "az"), "tt-ba": ("tt", "ba"),
}
TINY_SINGLE = ("am ar be bn el ja ko ku mn my tg tk uz vi yue zh".split())


def emit(value):
    sys.stdout.write(json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def log(message):
    emit({"type": "log", "message": message})


def fail(message):
    emit({"type": "error", "message": str(message)})
    raise SystemExit(1)


def engine_dir(root, engine):
    return Path(root).expanduser().resolve() / "engines" / engine


def model_dir(root, engine):
    return engine_dir(root, engine) / "models"


def venv_python(root, engine):
    return engine_dir(root, engine) / "venv" / "bin" / "python"


def tiny_library(root):
    return engine_dir(root, "tinyasr") / "lib" / "libtinyasr.dylib"


def tiny_language(raw):
    value = (raw or "en").replace("_", "-").lower()
    base = value.split("-")[0]
    if base == "zh":
        return "zh-Hant" if "hant" in value or value in ("zh-tw", "zh-hk", "zh-mo") else "zh-Hans"
    if base == "uz":
        if "cyrl" in value: return "uz-Cyrl"
        if "latn" in value: return "uz-Latn"
        return "uz"
    if base == "ku":
        return "ku-Sorani" if "arab" in value or "sorani" in value or "ckb" in value else "ku-Kurmanji"
    if base == "sr":
        return "sr-Cyrl" if "cyrl" in value else "sr-Latn"
    if base in ("nb", "nn"):
        return "no"
    return base


def tiny_model(language):
    code = tiny_language(language)
    base = code.split("-")[0]
    if base == "en": name = "en-ru-uk"
    else:
        name = next((name for name, languages in TINY_MODELS.items() if base in languages), None)
        if name is None and base in TINY_SINGLE: name = base
    if name is None:
        raise ValueError(f"tinyASR has no configured model for '{language}'. Choose Apple dictation or another language.")
    return name, code


def engine_status(root, engine, language="en"):
    root = str(Path(root).expanduser().resolve())
    missing, notes = [], []
    if engine in ("neutts", "kitten"):
        py = venv_python(root, engine)
        if not py.is_file(): missing.append("Python environment")
        models = model_dir(root, engine)
        names = ("neutts-backbone-q8_0.gguf", "neutts-decoder-q8_0.gguf") if engine == "neutts" else KITTEN_FILES
        for name in names:
            path = models / name
            if not path.is_file() or path.stat().st_size == 0: missing.append(name)
        if engine == "neutts" and any(name.endswith(".gguf") for name in missing):
            notes.append("Accept the NeuTTS Mini terms and save a Hugging Face READ token, then set up again.")
        label = "NeuTTS Mini 1 (CPU, ~80 MB models)" if engine == "neutts" else "KittenTTS Nano 0.8 int8 (ONNX, ~25 MB model)"
    elif engine == "tinyasr":
        if not tiny_library(root).is_file(): missing.append("Rust dynamic library")
        try:
            name, code = tiny_model(language)
            for filename in (name + ".tzf", "silero_vad.onnx"):
                path = model_dir(root, engine) / filename
                if not path.is_file() or path.stat().st_size == 0: missing.append(filename)
            notes.append(f"Language {code}; model {name}.")
        except ValueError as error:
            missing.append(str(error))
        label = "tinyASR (local streaming, ~32–38 MiB model plus Rust build)"
    else:
        raise ValueError(f"Unknown engine {engine}")
    ready = not missing
    detail = f"{label} — ready. Inference is local and offline." if ready else f"{label} — missing: {', '.join(missing)}."
    if notes: detail += " " + " ".join(notes)
    return {"engine": engine, "ready": ready, "missing": missing, "detail": detail}


def offline_environment(root):
    env = os.environ.copy()
    env.update({
        "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1",
        "DO_NOT_TRACK": "1", "NEUTTS_TELEMETRY": "0", "TOKENIZERS_PARALLELISM": "false",
        "PYTHONNOUSERSITE": "1", "HF_HOME": str(Path(root) / "cache" / "huggingface"),
    })
    # A token is needed only by setup. Never leave it in an inference child's environment.
    env.pop("HF_TOKEN", None)
    env.pop("HUGGING_FACE_HUB_TOKEN", None)
    return env


def run_checked(command, *, env=None, cwd=None, scrub=()):
    log("$ " + " ".join(command[:2]) + " …")
    result = subprocess.run(command, cwd=cwd, env=env, text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT)
    output = result.stdout or ""
    for secret in scrub:
        if secret: output = output.replace(secret, "••••")
    if output.strip():
        for line in output.strip().splitlines()[-12:]: log(line)
    if result.returncode:
        raise RuntimeError(f"Command failed ({result.returncode}): {Path(command[0]).name}. See the setup log above.")
    return output


def download(url, destination, *, headers=()):
    destination = Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    partial = destination.with_name(destination.name + ".part")
    request = urllib.request.Request(url, headers=dict(headers))
    log(f"Downloading {destination.name}")
    try:
        with urllib.request.urlopen(request, timeout=90) as response, partial.open("wb") as output:
            total = int(response.headers.get("Content-Length", "0"))
            done, last = 0, 0
            while True:
                block = response.read(1024 * 1024)
                if not block: break
                output.write(block)
                done += len(block)
                if total and done - last >= max(8 * 1024 * 1024, total // 5):
                    log(f"  {done / 1048576:.0f} / {total / 1048576:.0f} MiB")
                    last = done
        os.replace(partial, destination)
    except Exception:
        # Keeping .part is not useful to urlopen; a retry starts cleanly and never looks ready.
        try: partial.unlink()
        except FileNotFoundError: pass
        raise


def sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""): digest.update(block)
    return digest.hexdigest()


def find_uv(root):
    candidates = [Path(root) / "bin" / "uv", Path.home() / ".local" / "bin" / "uv",
                  Path("/opt/homebrew/bin/uv"), Path("/usr/local/bin/uv")]
    which = shutil.which("uv")
    if which: candidates.append(Path(which))
    return next((str(path) for path in candidates if path.is_file() and os.access(path, os.X_OK)), None)


def install_uv(root):
    machine = platform.machine()
    if sys.platform != "darwin" or machine not in UV_HASHES:
        raise RuntimeError("Automatic Python setup needs Python 3.10–3.13 or uv on this platform.")
    asset_machine = "aarch64" if machine == "arm64" else "x86_64"
    asset = f"uv-{asset_machine}-apple-darwin.tar.gz"
    url = f"https://github.com/astral-sh/uv/releases/download/{UV_VERSION}/{asset}"
    archive = Path(root) / "downloads" / asset
    download(url, archive)
    if sha256(archive) != UV_HASHES[machine]: raise RuntimeError("The uv download failed its SHA-256 check.")
    target = Path(root) / "downloads" / "uv-extract"
    if target.exists(): shutil.rmtree(target)
    target.mkdir(parents=True)
    with tarfile.open(archive, "r:gz") as tar:
        for member in tar.getmembers():
            path = Path(member.name)
            if path.is_absolute() or ".." in path.parts or member.issym() or member.islnk():
                raise RuntimeError("Unsafe path in the uv archive.")
        tar.extractall(target)
    binary = next(target.rglob("uv"), None)
    if binary is None: raise RuntimeError("The uv archive did not contain uv.")
    destination = Path(root) / "bin" / "uv"
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(binary, destination)
    destination.chmod(destination.stat().st_mode | stat.S_IXUSR)
    return str(destination)


def suitable_python():
    candidates = [sys.executable]
    for version in ("3.12", "3.11", "3.13", "3.10"):
        candidates += [f"/opt/homebrew/bin/python{version}", f"/usr/local/bin/python{version}"]
        found = shutil.which("python" + version)
        if found: candidates.append(found)
    for candidate in candidates:
        if not candidate or not Path(candidate).is_file(): continue
        try:
            result = subprocess.run([candidate, "-c", "import sys; print(sys.version_info >= (3,10) and sys.version_info < (3,14))"],
                                    text=True, capture_output=True, timeout=10)
            if result.returncode == 0 and result.stdout.strip() == "True": return candidate
        except (OSError, subprocess.TimeoutExpired): pass
    return None


def ensure_venv(root, engine):
    python = venv_python(root, engine)
    if python.is_file(): return str(python)
    base = suitable_python()
    uv = find_uv(root)
    if base is None and uv is None: uv = install_uv(root)
    env = os.environ.copy()
    env["UV_PYTHON_INSTALL_DIR"] = str(Path(root) / "python")
    env["UV_CACHE_DIR"] = str(Path(root) / "cache" / "uv")
    environment = python.parent.parent  # .../venv/bin/python -> .../venv
    environment.parent.mkdir(parents=True, exist_ok=True)
    if uv:
        args = [uv, "venv", "--python", base or "3.12", str(environment)]
        run_checked(args, env=env)
    elif base:
        run_checked([base, "-m", "venv", str(environment)])
    else:
        raise RuntimeError("Python 3.10–3.13 and uv were not found; automatic uv setup did not produce a runtime.")
    return str(python)


def uv_pip(root, python, package):
    uv = find_uv(root)
    env = os.environ.copy()
    env["UV_CACHE_DIR"] = str(Path(root) / "cache" / "uv")
    if uv:
        run_checked([uv, "pip", "install", "--python", python, package], env=env)
    else:
        run_checked([python, "-m", "pip", "install", package], env=env)


def setup_neutts(root):
    python = ensure_venv(root, "neutts")
    uv_pip(root, python, f"neutts=={NEUTTS_VERSION}")
    models = model_dir(root, "neutts")
    names = ("neutts-backbone-q8_0.gguf", "neutts-decoder-q8_0.gguf")
    if all((models / name).is_file() for name in names):
        log("NeuTTS model files are already present.")
        return
    token = os.environ.get("HF_TOKEN", "").strip()
    if not token:
        raise RuntimeError("NeuTTS Mini is account-gated. Open the model page and accept its terms, then save a Hugging Face READ token in Voice settings and run setup again. No token is needed after the model is downloaded.")
    models.mkdir(parents=True, exist_ok=True)
    code = r'''
import os, sys
from huggingface_hub import snapshot_download
snapshot_download(repo_id=sys.argv[1], revision=sys.argv[2], local_dir=sys.argv[3],
                  allow_patterns=["config.json", "neutts-backbone-q8_0.gguf", "neutts-decoder-q8_0.gguf", "LICENSE", "SHA256SUMS"],
                  token=os.environ.get("HF_TOKEN"))
'''
    env = os.environ.copy()
    env.update({"HF_HOME": str(Path(root) / "cache" / "huggingface"), "HF_HUB_DISABLE_TELEMETRY": "1",
                "DO_NOT_TRACK": "1", "NEUTTS_TELEMETRY": "0"})
    log("Downloading the two NeuTTS CPU model files (about 80 MB; no Neural Engine files).")
    run_checked([python, "-c", code, NEUTTS_REPO, NEUTTS_REVISION, str(models)], env=env, scrub=(token,))
    for name in names:
        if not (models / name).is_file(): raise RuntimeError(f"The NeuTTS download did not contain {name}.")
    sums = models / "SHA256SUMS"
    if sums.is_file():
        expected = {}
        for line in sums.read_text().splitlines():
            fields = line.split()
            if len(fields) >= 2: expected[fields[-1].lstrip("*")] = fields[0]
        for name in names:
            if name in expected and sha256(models / name) != expected[name]:
                raise RuntimeError(f"{name} failed its SHA-256 check; delete it and run setup again.")
    log("NeuTTS model download verified.")


def setup_kitten(root):
    python = ensure_venv(root, "kitten")
    package = f"kittentts @ https://github.com/KittenML/KittenTTS/archive/{KITTEN_REVISION}.zip"
    uv_pip(root, python, package)
    models = model_dir(root, "kitten")
    for name in KITTEN_FILES:
        path = models / name
        if path.is_file() and path.stat().st_size: continue
        url = f"https://huggingface.co/{KITTEN_REPO}/resolve/{KITTEN_MODEL_REVISION}/{name}"
        download(url, path)
    log("KittenTTS runtime and ONNX model are ready.")


def find_cargo(root):
    candidates = [Path(root) / "rust" / "cargo" / "bin" / "cargo", Path.home() / ".cargo" / "bin" / "cargo"]
    which = shutil.which("cargo")
    if which: candidates.append(Path(which))
    return next((str(path) for path in candidates if path.is_file() and os.access(path, os.X_OK)), None)


def install_rust(root):
    machine = platform.machine()
    if sys.platform != "darwin" or machine not in ("arm64", "x86_64"):
        raise RuntimeError("Install Rust with rustup, then run tinyASR setup again.")
    triple = ("aarch64" if machine == "arm64" else "x86_64") + "-apple-darwin"
    base = f"https://static.rust-lang.org/rustup/dist/{triple}/rustup-init"
    binary = Path(root) / "downloads" / "rustup-init"
    checksum = Path(root) / "downloads" / "rustup-init.sha256"
    download(base, binary)
    download(base + ".sha256", checksum)
    if sha256(binary) != checksum.read_text().split()[0]: raise RuntimeError("rustup-init failed its SHA-256 check.")
    binary.chmod(binary.stat().st_mode | stat.S_IXUSR)
    env = os.environ.copy()
    cargo_home = Path(root) / "rust" / "cargo"
    rustup_home = Path(root) / "rust" / "rustup"
    env.update({"CARGO_HOME": str(cargo_home), "RUSTUP_HOME": str(rustup_home)})
    log("Installing a minimal app-owned Rust toolchain (no shell profile changes).")
    run_checked([str(binary), "-y", "--no-modify-path", "--profile", "minimal", "--default-toolchain", "stable"], env=env)
    return str(cargo_home / "bin" / "cargo")


def setup_tinyasr(root, language):
    name, code = tiny_model(language)
    models = model_dir(root, "tinyasr")
    for stem in (name + ".tzf", "silero_vad.onnx"):
        output = models / stem
        if output.is_file() and output.stat().st_size: continue
        compressed = Path(root) / "downloads" / (stem + ".gz")
        url = f"https://huggingface.co/TelegramMessenger/TinyASR/resolve/{TINYASR_MODEL_REVISION}/models/{stem}.gz"
        download(url, compressed)
        temporary = output.with_suffix(output.suffix + ".tmp")
        output.parent.mkdir(parents=True, exist_ok=True)
        with gzip.open(compressed, "rb") as source, temporary.open("wb") as destination:
            shutil.copyfileobj(source, destination, 1024 * 1024)
        os.replace(temporary, output)
        log(f"Unpacked {output.name}")
    library = tiny_library(root)
    if not library.is_file():
        cargo = find_cargo(root) or install_rust(root)
        archive = Path(root) / "downloads" / f"tinyasr-{TINYASR_REVISION}.tar.gz"
        if not archive.is_file():
            download(f"https://github.com/dkaraush/tinyasr/archive/{TINYASR_REVISION}.tar.gz", archive)
        source = engine_dir(root, "tinyasr") / "source"
        if source.exists(): shutil.rmtree(source)
        source.parent.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive, "r:gz") as tar:
            for member in tar.getmembers():
                path = Path(member.name)
                if path.is_absolute() or ".." in path.parts or member.issym() or member.islnk():
                    raise RuntimeError("Unsafe path in the tinyASR source archive.")
            tar.extractall(source.parent)
        extracted = next(source.parent.glob("tinyasr-*"))
        os.replace(extracted, source)
        manifest = source / "Cargo.toml"
        text = manifest.read_text()
        if '"cdylib"' not in text:
            text = text.replace('crate-type = ["rlib", "staticlib"]', 'crate-type = ["rlib", "staticlib", "cdylib"]')
            manifest.write_text(text)
        env = os.environ.copy()
        env.update({"CARGO_HOME": str(Path(root) / "rust" / "cargo"),
                    "RUSTUP_HOME": str(Path(root) / "rust" / "rustup"), "MACOSX_DEPLOYMENT_TARGET": "14.0"})
        # Use the discovered toolchain's own homes when it is not the app-owned one.
        if Path(cargo) != Path(root) / "rust" / "cargo" / "bin" / "cargo":
            env.pop("CARGO_HOME", None); env.pop("RUSTUP_HOME", None)
        log("Building libtinyasr.dylib from the pinned upstream Rust source.")
        run_checked([cargo, "build", "--release", "--features", "c-api"], env=env, cwd=source)
        built = source / "target" / "release" / "libtinyasr.dylib"
        if not built.is_file(): raise RuntimeError("Cargo finished without producing libtinyasr.dylib.")
        library.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(built, library)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(library)], capture_output=True)
    log(f"tinyASR is ready for {code}.")


class SpeechSynthesizer:
    """A warm local model. The service keeps this alive across short conversational chunks."""
    def __init__(self, root, engine):
        self.root = str(Path(root).expanduser().resolve())
        self.engine = engine
        os.environ.update(offline_environment(self.root))
        import numpy as np
        import soundfile as sf
        self.np, self.sf = np, sf
        if engine == "kitten":
            models = model_dir(self.root, "kitten")
            config = json.loads((models / "config.json").read_text())
            from kittentts.onnx_model import KittenTTS_1_Onnx
            self.model = KittenTTS_1_Onnx(model_path=str(models / config["model_file"]),
                                          voices_path=str(models / config["voices"]),
                                          speed_priors=config.get("speed_priors", {}),
                                          voice_aliases=config.get("voice_aliases", {}))
            self.sample_rate = 24_000
        elif engine == "neutts":
            from neutts import NeuTTSMini
            self.model = NeuTTSMini(str(model_dir(self.root, "neutts")), language="en", seed=0,
                                    neural_engine="off", watermark=False, telemetry=False)
            self.sample_rate = self.model.sample_rate
        else:
            raise ValueError(f"{engine} is not a speech engine.")

    def generate(self, text, voice, language, speed, output):
        text = str(text).strip()
        if not text: raise ValueError("There is no text to speak.")
        if len(text) > 200_000: raise ValueError("Read Aloud text is too long (200,000 character limit).")
        speed = float(speed)
        if not 0.5 <= speed <= 2.0: raise ValueError("Speech speed must be between 0.5 and 2.0.")
        output = Path(output)
        if output.suffix.lower() != ".wav": raise ValueError("Local speech output must be a .wav file.")
        output.parent.mkdir(parents=True, exist_ok=True)
        if self.engine == "kitten":
            audio = self.model.generate(text, voice=voice or "Leo", speed=speed, clean_text=True)
        else:
            language = language or "en"
            chunks = list(self.model.infer_stream(text, speaker=voice or "arthur", language=language,
                                                  sentences=True))
            if not chunks: raise RuntimeError("NeuTTS produced no audio.")
            audio = self.np.concatenate(chunks)
        if not isinstance(audio, self.np.ndarray) or audio.size == 0 or not self.np.isfinite(audio).all():
            raise RuntimeError("The local speech engine produced invalid audio.")
        self.sf.write(str(output), audio, self.sample_rate, subtype="PCM_16")
        return output, self.sample_rate


def synthesize(args):
    text = Path(args.text_file).read_text(encoding="utf-8")
    engine = SpeechSynthesizer(args.root, args.engine)
    output, rate = engine.generate(text, args.voice, args.language, args.speed, args.output)
    emit({"type": "done", "output": str(output), "bytes": output.stat().st_size, "sampleRate": rate})


def tts_service(args):
    """JSONL requests, one warm model. Text is never put in argv or the service log."""
    engine = SpeechSynthesizer(args.root, args.engine)
    requests = Path(args.root).expanduser().resolve() / "requests"
    requests.mkdir(parents=True, exist_ok=True)
    emit({"type": "ready", "engine": args.engine})
    for line in sys.stdin:
        request_id = ""
        try:
            request = json.loads(line)
            request_id = str(request.get("id", ""))
            if request.get("op") == "stop": return
            if request.get("op") != "synthesize": raise ValueError("Expected op 'synthesize' or 'stop'.")
            if not request_id or len(request_id) > 64 or not all(c.isalnum() or c in "-_" for c in request_id):
                raise ValueError("A speech request needs a short alphanumeric id.")
            output = requests / (request_id + ".wav")
            output, rate = engine.generate(request.get("text", ""), request.get("voice", ""),
                                           request.get("language", "en"), request.get("speed", 1), output)
            emit({"type": "audio", "id": request_id, "output": str(output),
                  "bytes": output.stat().st_size, "sampleRate": rate})
        except Exception as error:
            emit({"type": "error", "id": request_id, "message": str(error)})


class TinyASR:
    def __init__(self, root, language):
        name, code = tiny_model(language)
        self.code = code
        library = tiny_library(root)
        models = model_dir(root, "tinyasr")
        self.lib = C.CDLL(str(library))
        err = C.create_string_buffer(4096)
        self.lib.tinyasr_load_file.argtypes = [C.c_char_p, C.c_char_p, C.c_char_p, C.c_size_t]
        self.lib.tinyasr_load_file.restype = C.c_void_p
        self.model = self.lib.tinyasr_load_file(os.fsencode(models / (name + ".tzf")),
                                                os.fsencode(models / "silero_vad.onnx"), err, len(err))
        if not self.model: raise RuntimeError("tinyASR couldn't load its model: " + err.value.decode(errors="replace"))
        self.lib.tinyasr_set_threads.argtypes = [C.c_void_p, C.c_uint32]
        self.lib.tinyasr_set_threads(self.model, min(4, os.cpu_count() or 1))
        self.lib.tinyasr_session_new.argtypes = [C.c_void_p, C.c_char_p, C.c_void_p, C.c_uint32, C.c_int,
                                                  C.c_char_p, C.c_size_t]
        self.lib.tinyasr_session_new.restype = C.c_void_p
        self.session = None
        self.open_session()
        self.lib.tinyasr_session_push.argtypes = [C.c_void_p, C.POINTER(C.c_float), C.c_size_t]
        self.lib.tinyasr_session_push.restype = C.c_char_p
        self.lib.tinyasr_session_finish.argtypes = [C.c_void_p]
        self.lib.tinyasr_session_finish.restype = C.c_char_p
        self.lib.tinyasr_session_free.argtypes = [C.c_void_p]
        self.lib.tinyasr_free.argtypes = [C.c_void_p]
        self.committed, self.partial = "", ""
        self.eou_pending_at = None
        self.turn_ready = False

    def open_session(self):
        err = C.create_string_buffer(4096)
        self.session = self.lib.tinyasr_session_new(self.model, self.code.encode(), None, 4, 0, err, len(err))
        if not self.session:
            self.lib.tinyasr_free(self.model)
            self.model = None
            raise RuntimeError("tinyASR couldn't start: " + err.value.decode(errors="replace"))

    def reset_session(self):
        # A transcript-only clear is insufficient: the native session can still commit buffered words from the previous
        # utterance. Re-create only the lightweight acoustic session; the much larger language model stays loaded.
        if self.session: self.lib.tinyasr_session_free(self.session)
        self.session = None
        self.open_session()

    @staticmethod
    def join(left, words):
        right = TinyASR.words(words)
        if not right: return left
        if not left or left.endswith(("\n", " ")) or (words and words[0].get("join")): return left + right
        return left + " " + right

    @staticmethod
    def words(words):
        result = ""
        for word in words or []:
            text = str(word.get("text", ""))
            if result and not word.get("join") and not result.endswith(("\n", " ")): result += " "
            result += text
        return result

    def consume(self, raw):
        events = json.loads(raw.decode()) if raw else []
        for event in events:
            kind = event.get("type")
            if kind == "commit":
                self.committed = self.join(self.committed, event.get("words"))
                # The English head proposes an ending at 0.24 s and tinyASR commits it at 0.48 s. Emitting only after
                # that commit lets Vision checkpoint safely without the native session repeating words next turn.
                if self.eou_pending_at is not None and time.monotonic() - self.eou_pending_at < 1.0:
                    self.turn_ready = True
                    self.eou_pending_at = None
            elif kind == "eou":
                if float(event.get("p", 0)) > 0.5: self.eou_pending_at = time.monotonic()
            elif kind == "replace":
                self.committed, self.partial = self.words(event.get("words")), ""
            elif kind == "partial": self.partial = self.words((event.get("open") or []) + (event.get("tail") or []))
        if self.eou_pending_at is not None and time.monotonic() - self.eou_pending_at >= 1.0:
            self.eou_pending_at = None
        return self.committed + ((" " if self.committed and self.partial else "") + self.partial)

    def take_turn_ready(self):
        ready = self.turn_ready
        self.turn_ready = False
        return ready

    def push(self, raw):
        if len(raw) % 4: raise ValueError("Audio data must contain little-endian float32 samples.")
        samples = array.array("f")
        samples.frombytes(raw)
        if sys.byteorder != "little": samples.byteswap()
        if not samples: return self.committed + ((" " if self.committed and self.partial else "") + self.partial)
        buffer = (C.c_float * len(samples)).from_buffer_copy(samples)
        return self.consume(self.lib.tinyasr_session_push(self.session, buffer, len(samples)))

    def finish(self):
        return self.consume(self.lib.tinyasr_session_finish(self.session))

    def close(self):
        if self.session: self.lib.tinyasr_session_free(self.session); self.session = None
        if self.model: self.lib.tinyasr_free(self.model); self.model = None


def asr_session(args):
    recognizer = TinyASR(args.root, args.language)
    emit({"type": "ready", "language": recognizer.code})
    try:
        for line in sys.stdin:
            try:
                request = json.loads(line)
                operation = request.get("op")
                if operation == "push":
                    raw = base64.b64decode(request.get("audio", ""), validate=True)
                    if len(raw) > 4 * 16000 * 30: raise ValueError("An audio chunk exceeds 30 seconds.")
                    text = recognizer.push(raw)
                    emit({"type": "text", "text": text, "final": False})
                    if recognizer.take_turn_ready():
                        emit({"type": "eou", "text": text, "final": True})
                elif operation == "checkpoint":
                    # Commit one utterance without closing the microphone or losing the acoustic session. The next
                    # partial starts from empty text; Vision keeps the audio engine and model warm throughout.
                    text = recognizer.committed + ((" " if recognizer.committed and recognizer.partial else "") + recognizer.partial)
                    recognizer.committed, recognizer.partial = "", ""
                    recognizer.eou_pending_at, recognizer.turn_ready = None, False
                    recognizer.reset_session()
                    emit({"type": "checkpoint", "text": text, "final": True})
                elif operation == "finish":
                    text = recognizer.finish()
                    emit({"type": "done", "text": text, "final": True})
                    return
                else:
                    raise ValueError("Expected op 'push', 'checkpoint' or 'finish'.")
            except Exception as error:
                emit({"type": "error", "message": str(error)})
                return
    finally:
        recognizer.close()


def wav_floats(path):
    with wave.open(str(path), "rb") as source:
        channels, width, rate, frames = source.getnchannels(), source.getsampwidth(), source.getframerate(), source.getnframes()
        if channels not in (1, 2) or width != 2:
            raise ValueError("The test WAV must be mono/stereo 16-bit PCM (Read Aloud writes this format).")
        if rate <= 0 or frames <= 0 or frames > 16000 * 60 * 60: raise ValueError("The WAV has no usable audio (one hour maximum).")
        samples = array.array("h"); samples.frombytes(source.readframes(frames))
        if sys.byteorder != "little": samples.byteswap()
    mono = []
    for index in range(0, len(samples), channels):
        value = sum(samples[index:index + channels]) / channels / 32768.0
        mono.append(value)
    if rate == 16000: return mono
    # Deterministic linear resampling is sufficient for the local engine-check/transcribe command.
    count = int(len(mono) * 16000 / rate)
    result = []
    for index in range(count):
        position = index * rate / 16000.0
        left = min(int(position), len(mono) - 1)
        right = min(left + 1, len(mono) - 1)
        fraction = position - left
        result.append(mono[left] * (1 - fraction) + mono[right] * fraction)
    return result


def transcribe_file(args):
    samples = wav_floats(args.input)
    recognizer = TinyASR(args.root, args.language)
    try:
        for start in range(0, len(samples), 1600):
            chunk = array.array("f", samples[start:start + 1600])
            if sys.byteorder != "little": chunk.byteswap()
            recognizer.push(chunk.tobytes())
        text = recognizer.finish()
        emit({"type": "done", "text": text, "language": recognizer.code})
    finally:
        recognizer.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("status", "setup", "tts", "tts-service", "asr", "transcribe"))
    parser.add_argument("--root", required=True)
    parser.add_argument("--engine", choices=("neutts", "kitten", "tinyasr"))
    parser.add_argument("--language", default="en")
    parser.add_argument("--text-file")
    parser.add_argument("--output")
    parser.add_argument("--input")
    parser.add_argument("--voice")
    parser.add_argument("--speed", default="1.0")
    args = parser.parse_args()
    try:
        if args.command == "status":
            engines = (args.engine,) if args.engine else ("neutts", "kitten", "tinyasr")
            emit({"type": "status", "engines": {engine: engine_status(args.root, engine, args.language) for engine in engines}})
        elif args.command == "setup":
            if not args.engine: raise ValueError("setup needs --engine.")
            if args.engine == "neutts": setup_neutts(args.root)
            elif args.engine == "kitten": setup_kitten(args.root)
            else: setup_tinyasr(args.root, args.language)
            emit({"type": "status", **engine_status(args.root, args.engine, args.language)})
        elif args.command == "tts":
            if not args.engine or not args.text_file or not args.output: raise ValueError("tts needs --engine, --text-file and --output.")
            synthesize(args)
        elif args.command == "tts-service":
            if not args.engine: raise ValueError("tts-service needs --engine.")
            tts_service(args)
        elif args.command == "asr":
            asr_session(args)
        elif args.command == "transcribe":
            if not args.input: raise ValueError("transcribe needs --input.")
            transcribe_file(args)
    except KeyboardInterrupt:
        raise SystemExit(130)
    except Exception as error:
        token = os.environ.get("HF_TOKEN", "")
        message = str(error).replace(token, "••••") if token else str(error)
        fail(message)


if __name__ == "__main__":
    # Children made by setup inherit this process group, so Vision's Stop kills the whole job.
    if hasattr(os, "setpgid"):
        try: os.setpgid(0, 0)
        except OSError: pass
    main()
