"""Run the bundled worker protocol with deterministic model and GPU adapters."""
import json
import pathlib
import subprocess
import sys


def run_worker(root, family, legacy):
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
        if family == "mlxWhisper":
            return {"text": f'{options["initial_prompt"]} | {options.get("language", "detected")}'}
        return options["context"]

    options = {"metal": types.SimpleNamespace(clear_cache=clear)} if legacy else {"clear_cache": clear}
    module("mlx", core=module("mlx.core", **options), nn=module("mlx.nn"))
    module("mlx_whisper", transcribe=transcribe)
    model = types.SimpleNamespace(transcribe=transcribe)
    module("qwen3_asr_mlx", Qwen3ASR=types.SimpleNamespace(from_pretrained=lambda _: model))
    for name, kind in [("config", "ModelConfig"), ("encoder", "AudioEncoder"),
                       ("decoder", "TextDecoder"), ("tokenizer", "Tokenizer")]:
        module("qwen3_asr_mlx." + name, **{kind: object})
    sys.argv = ["worker.py", str(root), family]
    runpy.run_path(str(root / "Runtime" / "worker.py"), run_name="__main__")


def check(root):
    (root / "config.json").write_text("{}")
    for family in ("mlxWhisper", "qwen3ASR"):
        for legacy in ("yes", "no"):
            requests = [json.dumps({"audio": "fixture", "context": "中文 2D", "language": "zh"}),
                        "{", json.dumps({"audio": "error"})] * 8
            result = subprocess.run([sys.executable, "-I", "-S", __file__, str(root), family, legacy],
                                    input="\n".join(requests), capture_output=True, timeout=8, check=True, text=True)
            outputs = [json.loads(line) for line in result.stdout.splitlines()]
            assert outputs[0] == {"ready": True} and len(outputs) == 1 + len(requests)
            # Neither model is told the language, even by a request that names one: Whisper
            # detects it from the audio, so English stays English, and Qwen3-ASR per word.
            expected = "中文 2D | detected" if family == "mlxWhisper" else "中文 2D"
            for n, response in enumerate(outputs[1:]):
                assert response == {"text": expected} if n % 3 == 0 else "error" in response
            assert result.stderr.splitlines() == ["release"] * (1 + len(requests))
    print("MLX worker let Whisper detect the language and cleared cache after load, transcription, parse errors and inference errors")


if len(sys.argv) == 2:
    check(pathlib.Path(sys.argv[1]))
else:
    run_worker(pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3] == "yes")
