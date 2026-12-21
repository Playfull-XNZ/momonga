"""Run the bundled worker protocol with deterministic model and GPU adapters."""
import json
import pathlib
import subprocess
import sys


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

    def transcribe(audio, **options):
        if audio == "error":
            raise ValueError("test transcription error")
        return {"text": f'{options["initial_prompt"]} | {options.get("language", "detected")}'}

    def heard(audio, repetition_penalty, context=""):
        if audio == "error":
            raise ValueError("test transcription error")
        if repetition_penalty != 1:
            text = "penalized"
        else:
            text = "一遍又一遍" * 99 if audio == "loop" else context or "transcribed"
        return types.SimpleNamespace(text=text)

    class Sizes(types.SimpleNamespace):
        """A config of qwen3-asr-mlx 0.1.0: sizes it doesn't find are 1.7B's."""
        @classmethod
        def audio(cls, d):
            return cls(size=f'{d.get("encoder_layers", 24)}x{d.get("d_model", 1024)}')

        @classmethod
        def text(cls, d):
            return cls(size=str(d.get("hidden_size", 2048)))

        @classmethod
        def from_pretrained(cls, path):  # looks only at the top of config.json
            top = json.loads((pathlib.Path(path) / "config.json").read_text())
            return cls(audio_encoder=cls.audio(top), text_decoder=cls.text(top))

    class Layers:
        def __init__(self, config):
            self.size = config.size

        def load_weights(self, _):
            pass

        def parameters(self):
            return {}

    class Qwen3ASR:
        """One transcribe() signature per run, the way a pinned or later package may declare it."""
        def __init__(self, config=None, encoder=None, decoder=None, tokenizer=None):
            self.parts = encoder, decoder

        @classmethod
        def from_pretrained(cls, _):
            return cls()

        if variant == "quantized":  # answers with the sizes it was built with
            def transcribe(self, audio, repetition_penalty=1.2):
                return heard(audio, repetition_penalty, " ".join(part.size for part in self.parts))
        elif variant == "pinned":  # qwen3-asr-mlx 0.1.0 has no `context`
            def transcribe(self, audio, repetition_penalty=1.2):
                return heard(audio, repetition_penalty)
        elif variant == "named":
            def transcribe(self, audio, repetition_penalty=1.2, context=""):
                return heard(audio, repetition_penalty, context)
        else:  # **options alone is no promise: here it reaches code that rejects `context`
            def transcribe(self, audio, repetition_penalty=1.2, **options):
                if options:
                    raise TypeError(f"generate() got an unexpected keyword argument {next(iter(options))!r}")
                return heard(audio, repetition_penalty)

    options = {"metal": types.SimpleNamespace(clear_cache=clear)} if legacy else {"clear_cache": clear}
    options.update(eval=lambda *_: None)
    module("mlx", core=module("mlx.core", **options),
           nn=module("mlx.nn", quantize=lambda *_, **__: None, QuantizedEmbedding=object))
    module("mlx_whisper", transcribe=transcribe)
    module("qwen3_asr_mlx", Qwen3ASR=Qwen3ASR)
    module("qwen3_asr_mlx.config", ModelConfig=Sizes, AudioEncoderConfig=types.SimpleNamespace(from_dict=Sizes.audio),
           TextDecoderConfig=types.SimpleNamespace(from_dict=Sizes.text))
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
    # Every request carries personal words. Qwen gets them only through a `context` parameter
    # its transcribe() names, and transcribes all the same when it has none.
    cases = [("mlxWhisper", "-", "中文 2D | detected"), ("qwen3ASR", "pinned", "transcribed"),
             ("qwen3ASR", "named", "中文 2D"), ("qwen3ASR", "kwargs", "transcribed"),
             ("qwen3ASR", "quantized", "18x896 1024")]
    for family, variant, expected in cases:
        for legacy in ("yes", "no"):
            requests = [json.dumps({"audio": "fixture", "context": "中文 2D", "language": "zh"}),
                        "{", json.dumps({"audio": "error"}), json.dumps({"audio": "loop"})] * 6
            result = subprocess.run([sys.executable, "-I", "-S", __file__, str(root), family, legacy, variant],
                                    input="\n".join(requests), capture_output=True, timeout=8, check=True, text=True)
            outputs = [json.loads(line) for line in result.stdout.splitlines()]
            assert outputs[0] == {"ready": True} and len(outputs) == 1 + len(requests)
            # Neither model is told the language, even by a request that names one: Whisper
            # detects it from the audio, so English stays English, and Qwen3-ASR per word.
            for n, response in enumerate(outputs[1:]):
                if n % 4 == 0:
                    assert response == {"text": expected}, (family, variant, response)
                elif n % 4 == 3:  # Qwen looped without its penalty, so it gets another try with it
                    assert family != "qwen3ASR" or response == {"text": "penalized"}, (variant, response)
                else:
                    assert "error" in response, (family, variant, response)
            # Each loop says so on stderr, for the developer edition's log.
            loops = sum(1 for n in range(len(requests)) if n % 4 == 3) if family == "qwen3ASR" else 0
            lines = result.stderr.splitlines()
            assert [l for l in lines if l != "release"] == ["looped, trying again with the default penalty"] * loops, lines
            assert lines.count("release") == 1 + len(requests)
    print("MLX worker loaded quantized models at their own sizes, let Whisper detect the language, used Qwen's "
          "repetition penalty only after a loop, gave it personal words only through a context parameter it names, "
          "and cleared cache after load, transcription, parse errors and inference errors")


if len(sys.argv) == 2:
    check(pathlib.Path(sys.argv[1]))
else:
    run_worker(pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3] == "yes", sys.argv[4])
