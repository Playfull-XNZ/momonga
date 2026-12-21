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

    def heard(audio, context=""):
        if audio == "error":
            raise ValueError("test transcription error")
        return types.SimpleNamespace(text=context or "transcribed")

    class Qwen3ASR:
        """One transcribe() signature per run, the way a pinned or later package may declare it."""
        @classmethod
        def from_pretrained(cls, _):
            return cls()

        if variant == "pinned":  # qwen3-asr-mlx 0.1.0 has no `context`
            def transcribe(self, audio):
                return heard(audio)
        elif variant == "named":
            def transcribe(self, audio, context=""):
                return heard(audio, context)
        else:  # **options alone is no promise: here it reaches code that rejects `context`
            def transcribe(self, audio, **options):
                if options:
                    raise TypeError(f"generate() got an unexpected keyword argument {next(iter(options))!r}")
                return heard(audio)

    options = {"metal": types.SimpleNamespace(clear_cache=clear)} if legacy else {"clear_cache": clear}
    module("mlx", core=module("mlx.core", **options), nn=module("mlx.nn"))
    module("mlx_whisper", transcribe=transcribe)
    module("qwen3_asr_mlx", Qwen3ASR=Qwen3ASR)
    for name, kind in [("config", "ModelConfig"), ("encoder", "AudioEncoder"),
                       ("decoder", "TextDecoder"), ("tokenizer", "Tokenizer")]:
        module("qwen3_asr_mlx." + name, **{kind: object})
    sys.argv = ["worker.py", str(root), family]
    runpy.run_path(str(root / "Runtime" / "worker.py"), run_name="__main__")


def check(root):
    (root / "config.json").write_text("{}")
    # Every request carries personal words. Qwen gets them only through a `context` parameter
    # its transcribe() names, and transcribes all the same when it has none.
    cases = [("mlxWhisper", "-", "中文 2D | detected"), ("qwen3ASR", "pinned", "transcribed"),
             ("qwen3ASR", "named", "中文 2D"), ("qwen3ASR", "kwargs", "transcribed")]
    for family, variant, expected in cases:
        for legacy in ("yes", "no"):
            requests = [json.dumps({"audio": "fixture", "context": "中文 2D", "language": "zh"}),
                        "{", json.dumps({"audio": "error"})] * 8
            result = subprocess.run([sys.executable, "-I", "-S", __file__, str(root), family, legacy, variant],
                                    input="\n".join(requests), capture_output=True, timeout=8, check=True, text=True)
            outputs = [json.loads(line) for line in result.stdout.splitlines()]
            assert outputs[0] == {"ready": True} and len(outputs) == 1 + len(requests)
            # Neither model is told the language, even by a request that names one: Whisper
            # detects it from the audio, so English stays English, and Qwen3-ASR per word.
            for n, response in enumerate(outputs[1:]):
                if n % 3 == 0:
                    assert response == {"text": expected}, (family, variant, response)
                else:
                    assert "error" in response, (family, variant, response)
            assert result.stderr.splitlines() == ["release"] * (1 + len(requests))
    print("MLX worker let Whisper detect the language, gave Qwen personal words only through a context "
          "parameter it names, and cleared cache after load, transcription, parse errors and inference errors")


if len(sys.argv) == 2:
    check(pathlib.Path(sys.argv[1]))
else:
    run_worker(pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3] == "yes", sys.argv[4])
