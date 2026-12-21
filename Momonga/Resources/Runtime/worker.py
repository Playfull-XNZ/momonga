import sys, json, os, contextlib, inspect, zlib

# Reserve a dedicated protocol stream on a duplicated stdout FD and redirect
# POSIX FD 1 -> FD 2 so native C++/Metal/Rust library output cannot corrupt JSON framing.
_proto_fd = os.dup(1)
os.dup2(2, 1)
proto_out = os.fdopen(_proto_fd, "w", encoding="utf-8", buffering=1)
sys.stdout = sys.stderr

def emit(obj):
    print(json.dumps(obj, ensure_ascii=False), file=proto_out, flush=True)

model_path = sys.argv[1]
family = sys.argv[2] if len(sys.argv) > 2 else "qwen3ASR"

if not os.path.isdir(model_path):
    emit({"error": f"Local model folder not found: {model_path}"})
    sys.exit(1)

model = None
mlx_whisper_mod = None
mx = None
qwen_context = False

def _names_keyword(fn, name):
    """True only if fn declares this keyword itself. **kwargs promises nothing: it may hand the
    option to code that rejects it, and then every transcription fails."""
    try:
        param = inspect.signature(fn).parameters.get(name)
    except (TypeError, ValueError):
        return False
    return param is not None and param.kind in (param.POSITIONAL_OR_KEYWORD, param.KEYWORD_ONLY)

def _clear_mlx_cache():
    if mx is not None:
        try:
            mx.clear_cache()
        except AttributeError:
            try:
                mx.metal.clear_cache()
            except Exception:
                pass
        except Exception:
            pass

def _loops(text):
    """True for the same few words over and over. Speech compresses to no less than half its size,
    even with words really repeated."""
    data = text.encode()
    return len(data) > 3 * len(zlib.compress(data))

def _hear(audio, **options):
    """Qwen's text for a recording. By default the package holds back every word of the last 100
    tokens. That drops the punctuation and swaps a repeated word for a homophone, more so in longer
    recordings. Without it the model now and then loops, and only then is the default used."""
    for penalty in ({"repetition_penalty": 1.0}, {}):
        res = model.transcribe(audio, **penalty, **options)
        text = getattr(res, "text", str(res))
        if not _loops(text):
            break
        if penalty:
            # The developer edition's log shows when the second try was used.
            print("looped, trying again with the default penalty", file=sys.stderr, flush=True)
    return text

if family == "qwen3ASR":
    try:
        with contextlib.redirect_stdout(sys.stderr):
            from pathlib import Path
            import mlx.core as mx
            import mlx.nn as nn
            from qwen3_asr_mlx import Qwen3ASR
            from qwen3_asr_mlx.config import ModelConfig, AudioEncoderConfig, TextDecoderConfig
            from qwen3_asr_mlx.encoder import AudioEncoder
            from qwen3_asr_mlx.decoder import TextDecoder
            from qwen3_asr_mlx.tokenizer import Tokenizer
    except Exception as e:
        emit({"error": f"Local runtime missing: {e}"})
        sys.exit(1)
    try:
        with contextlib.redirect_stdout(sys.stderr):
            p = Path(model_path)
            cfg_json = json.loads((p / "config.json").read_text(encoding="utf-8"))
            q = cfg_json.get("quantization") or cfg_json.get("quantization_config")
            if q:
                class _QuantizedTextDecoder(TextDecoder):
                    def __call__(self, inputs, cache=None, *, is_embeds=False):
                        h = inputs if is_embeds else self.embed_tokens(inputs)
                        for i, layer in enumerate(self.layers):
                            h = layer(h, cache, layer_idx=i)
                        h = self.norm(h)
                        if isinstance(self.embed_tokens, nn.QuantizedEmbedding):
                            return self.embed_tokens.as_linear(h)
                        return h @ self.embed_tokens.weight.T

                # The pinned 0.1.0 looks for the sizes at the top of config.json, but these models
                # keep them in thinker_config. Its defaults are 1.7B's sizes, so 0.6B never loaded.
                sizes = cfg_json.get("thinker_config", {})
                config = ModelConfig(
                    audio_encoder=AudioEncoderConfig.from_dict(sizes.get("audio_config", cfg_json)),
                    text_decoder=TextDecoderConfig.from_dict(sizes.get("text_config", cfg_json)),
                )
                raw = {}
                for sf in sorted(p.glob("*.safetensors")):
                    raw.update(mx.load(str(sf)))

                def _load_q(mod, prefix):
                    mapped = [(k[len(prefix):], v) for k, v in raw.items() if k.startswith(prefix)]
                    key_set = {k for k, _ in mapped}
                    nn.quantize(
                        mod,
                        group_size=int(q.get("group_size", 64)),
                        bits=int(q.get("bits", 4)),
                        class_predicate=lambda path_key, m: f"{path_key}.scales" in key_set,
                    )
                    mod.load_weights(mapped)
                    mx.eval(mod.parameters())

                encoder = AudioEncoder(config.audio_encoder)
                _load_q(encoder, "audio_tower.")
                decoder = _QuantizedTextDecoder(config.text_decoder)
                _load_q(decoder, "model.")
                del raw
                tokenizer = Tokenizer(p)
                model = Qwen3ASR(config, encoder, decoder, tokenizer)
            else:
                model = Qwen3ASR.from_pretrained(model_path)
            # The pinned qwen3-asr-mlx 0.1.0 has no `context`, and sending it failed every request.
            # Decide once, so the personal words reach Qwen only through a parameter it names.
            qwen_context = _names_keyword(model.transcribe, "context")
    except Exception as e:
        emit({"error": f"Failed to load local model: {e}"})
        sys.exit(1)
elif family == "mlxWhisper":
    try:
        with contextlib.redirect_stdout(sys.stderr):
            import mlx.core as mx
            import mlx_whisper
            mlx_whisper_mod = mlx_whisper
    except Exception as e:
        emit({"error": f"Local runtime missing: {e}"})
        sys.exit(1)
else:
    emit({"error": f"Unsupported local model type: {family}"})
    sys.exit(1)

_clear_mlx_cache()
emit({"ready": True})

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        req = json.loads(raw)
        if family == "qwen3ASR":
            kwargs = {"context": req["context"]} if qwen_context and req.get("context") else {}
            with contextlib.redirect_stdout(sys.stderr):
                txt = _hear(req["audio"], **kwargs)
        else:
            audio_input = req["audio"]
            try:
                import wave, numpy as np
                with wave.open(req["audio"], "rb") as wf:
                    if wf.getnchannels() == 1 and wf.getsampwidth() == 2 and wf.getframerate() == 16000:
                        pcm = wf.readframes(wf.getnframes())
                        audio_input = np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0
            except Exception:
                audio_input = req["audio"]
            with contextlib.redirect_stdout(sys.stderr):
                res = mlx_whisper_mod.transcribe(
                    audio_input,
                    path_or_hf_repo=model_path,
                    initial_prompt=req.get("context") or None,
                )
            txt = res.get("text", "") if isinstance(res, dict) else str(res)
        emit({"text": txt})
    except Exception as e:
        emit({"error": str(e)})
    finally:
        _clear_mlx_cache()
