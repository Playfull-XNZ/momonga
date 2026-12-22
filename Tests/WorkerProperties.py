"""Run the bundled worker protocol with deterministic model and GPU adapters."""
import json
import pathlib
import subprocess
import sys
import wave


def run_worker(root, family, legacy, variant):
    import runpy
    import types

    def module(name, **kwargs):
        value = types.ModuleType(name)
        value.__dict__.update(kwargs)
        sys.modules[name] = value
        return value

    def clear():
        print("release", file=sys.stderr, flush=True)

    cache = {"limit": None}  # MLX's default: no limit below the GPU's working set

    def limit(size):
        cache["limit"] = size
        print(f"cache limit {size}", file=sys.stderr, flush=True)

    def transcribe(audio, **options):
        if audio == "error":
            raise ValueError("test transcription error")
        return {"text": f'{options["initial_prompt"]} | {options.get("language", "detected")}'}

    def generate(need, max_tokens=8192):
        """Like the pinned package's generate(): at most max_tokens tokens."""
        return [0] * min(need, max_tokens)

    def heard(audio, repetition_penalty, max_tokens, context=""):
        """Speech takes as many tokens as its file's name says, a loop runs to the cap, and the
        package's own cap is 256 here. The answer ends with the number of tokens read."""
        if cache["limit"] != 0:
            raise RuntimeError(f"Qwen read with MLX's cache limit at {cache['limit']}")
        if audio == "error":
            raise ValueError("test transcription error")
        need = int(pathlib.Path(audio).stem) if audio.endswith(".wav") else 9999 if audio == "loop" else 5
        tokens = sys.modules["qwen3_asr_mlx.model"].generate(need, max_tokens=max_tokens or 256)
        if repetition_penalty != 1:
            text = "penalized"
        else:
            text = "一遍又一遍" * 99 if audio == "loop" else context or "transcribed"
        return types.SimpleNamespace(text=f"{text} ({len(tokens)})")

    class Sizes(types.SimpleNamespace):
        """A config of the pinned qwen3-asr-mlx 0.3.0: the sizes come from thinker_config when it is
        there, else from the top of config.json, and sizes it doesn't find are 1.7B's. (0.1.0 read
        only the top, so 0.6B was built at 1.7B's sizes and never loaded.)"""
        @classmethod
        def audio(cls, d):
            return cls(size=f'{d.get("encoder_layers", 24)}x{d.get("d_model", 1024)}')

        @classmethod
        def text(cls, d):
            return cls(size=str(d.get("hidden_size", 2048)))

        @classmethod
        def from_pretrained(cls, path):
            top = json.loads((pathlib.Path(path) / "config.json").read_text())
            thinker = top.get("thinker_config", {})
            return cls(audio_encoder=cls.audio(thinker.get("audio_config") or top),
                       text_decoder=cls.text(thinker.get("text_config") or top))

    class Layers:
        def __init__(self, config):
            self.size = config.size

        def load_weights(self, _):
            pass

        def parameters(self):
            return {}

    class Qwen3ASR:
        """One transcribe() signature per run, the way an older or the pinned package may declare it."""
        def __init__(self, config=None, encoder=None, decoder=None, tokenizer=None):
            self.parts = encoder, decoder

        @classmethod
        def from_pretrained(cls, _):
            return cls()

        if variant == "quantized":  # answers with the sizes it was built with
            def transcribe(self, audio, repetition_penalty=1.2, max_tokens=None):
                return heard(audio, repetition_penalty, max_tokens, " ".join(part.size for part in self.parts))
        elif variant == "older":  # qwen3-asr-mlx 0.1.0, pinned until 2.1, has no `context`
            def transcribe(self, audio, repetition_penalty=1.2, max_tokens=None):
                return heard(audio, repetition_penalty, max_tokens)
        elif variant == "named":  # 0.2.0 and later; 2.1 pins 0.3.0
            def transcribe(self, audio, repetition_penalty=1.2, max_tokens=None, context=""):
                return heard(audio, repetition_penalty, max_tokens, context)
        else:  # **options alone is no promise: here it reaches code that rejects `context`
            def transcribe(self, audio, repetition_penalty=1.2, max_tokens=None, **options):
                if options:
                    raise TypeError(f"generate() got an unexpected keyword argument {next(iter(options))!r}")
                return heard(audio, repetition_penalty, max_tokens)

    memory = {"clear_cache": clear, "set_cache_limit": limit}
    options = {"metal": types.SimpleNamespace(**memory)} if legacy else dict(memory)
    options.update(eval=lambda *_: None)
    module("mlx", core=module("mlx.core", **options),
           nn=module("mlx.nn", quantize=lambda *_, **__: None, QuantizedEmbedding=object))
    module("mlx_whisper", transcribe=transcribe)
    module("qwen3_asr_mlx", Qwen3ASR=Qwen3ASR, model=module("qwen3_asr_mlx.model", generate=generate))
    module("qwen3_asr_mlx.config", ModelConfig=Sizes)
    module("qwen3_asr_mlx.encoder", AudioEncoder=Layers)
    module("qwen3_asr_mlx.decoder", TextDecoder=Layers)
    module("qwen3_asr_mlx.tokenizer", Tokenizer=lambda _: None)
    sys.argv = ["worker.py", str(root / "quantized" if variant == "quantized" else root), family]
    runpy.run_path(str(root / "Runtime" / "worker.py"), run_name="__main__")


def check(root):
    (root / "config.json").write_text("{}")
    # The downloadable models are quantized and keep their sizes one level down. This is 0.6B's.
    (root / "quantized").mkdir()
    (root / "quantized" / "config.json").write_text(json.dumps({
        "quantization": {"bits": 4, "group_size": 64},
        "thinker_config": {"audio_config": {"encoder_layers": 18, "d_model": 896}, "text_config": {"hidden_size": 1024}}}))
    # Recordings of one and four seconds whose speech takes as many tokens as the file's name says.
    for seconds, names in ((1, ("63", "64")), (4, ("119", "120"))):
        for name in names:
            with wave.open(str(root / f"{name}.wav"), "wb") as f:
                f.setnchannels(1), f.setsampwidth(2), f.setframerate(16_000)
                f.writeframes(bytes(seconds * 32_000))
    # Every request carries personal words. Qwen gets them only through a `context` parameter
    # its transcribe() names, and transcribes all the same when it has none.
    cases = [("mlxWhisper", "-", "中文 2D | detected"), ("qwen3ASR", "older", "transcribed"),
             ("qwen3ASR", "named", "中文 2D"), ("qwen3ASR", "kwargs", "transcribed"),
             ("qwen3ASR", "quantized", "18x896 1024")]
    for family, variant, heard in cases:
        # Qwen's first reading stops at 30 tokens a second, 64 at least, and is read again with the
        # package's cap when it used them all. A file the worker can't measure keeps the package's cap.
        qwen = family == "qwen3ASR"
        words = {"context": "中文 2D"}
        expected = [({"audio": "fixture", "language": "zh", **words}, f"{heard} (5)" if qwen else heard),
                    ({"audio": str(root / "63.wav"), **words}, f"{heard} (63)" if qwen else heard),
                    ({"audio": str(root / "64.wav"), **words}, "penalized (64)" if qwen else heard),
                    ({"audio": str(root / "119.wav"), **words}, f"{heard} (119)" if qwen else heard),
                    ({"audio": str(root / "120.wav"), **words}, "penalized (120)" if qwen else heard),
                    # Qwen looped without its penalty, so it gets another try with it
                    ({"audio": "loop"}, "penalized (256)" if qwen else None),
                    ("{", "error"), ({"audio": "error"}, "error")] * 3
        for legacy in ("yes", "no"):
            requests = [item if isinstance(item, str) else json.dumps(item) for item, _ in expected]
            result = subprocess.run([sys.executable, "-I", "-S", __file__, str(root), family, legacy, variant],
                                    input="\n".join(requests), capture_output=True, timeout=8, check=True, text=True)
            outputs = [json.loads(line) for line in result.stdout.splitlines()]
            assert outputs[0] == {"ready": True} and len(outputs) == 1 + len(requests)
            # Neither model is told the language, even by a request that names one: Whisper
            # detects it from the audio, so English stays English, and Qwen3-ASR per word.
            for (request, answer), response in zip(expected, outputs[1:]):
                if answer == "error":
                    assert "error" in response, (family, variant, request, response)
                elif answer is not None:
                    assert response == {"text": answer}, (family, variant, request, response)
            # Each second reading says why on stderr, for the developer edition's log.
            tries = [f'{"looped" if item["audio"] == "loop" else "used its token cap"}, trying again with the default penalty'
                     for item, answer in expected if qwen and str(answer).startswith("penalized")]
            lines = result.stderr.splitlines()
            # Qwen's MLX cache is limited once, before anything else (each reading checks it is
            # still 0); Whisper keeps MLX's default.
            limits = ["cache limit 0"] if qwen else []
            assert [line for line in lines if line.startswith("cache limit")] == limits, (family, variant, lines)
            assert lines[:len(limits)] == limits, (family, variant, lines)
            assert [line for line in lines[len(limits):] if line != "release"] == tries, (family, variant, lines)
            assert lines.count("release") == 1 + len(requests)
    print("MLX worker loaded quantized models at their own sizes, let Whisper detect the language, used Qwen's "
          "repetition penalty only after a loop, stopped Qwen's first reading at 30 tokens a second and read again "
          "when it used them all, said why it read again, gave it personal words only through a context parameter it names, "
          "turned off MLX's buffer cache for Qwen before its first request, "
          "and cleared cache after load, transcription, parse errors and inference errors")


if len(sys.argv) == 2:
    check(pathlib.Path(sys.argv[1]))
else:
    run_worker(pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3] == "yes", sys.argv[4])
