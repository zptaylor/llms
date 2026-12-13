# Inkling-2-Mini route image: the stock XPU base (same digest pin as the
# stock 27B row) plus the guide-pinned 0.34 dev wheel, torch/triton/kernels
# pins, the mgaruccio/vllm-inkling2-xpu plugin, and the PR #69186 lm_head
# fast path. Build context is assembled by ../build-image.sh (host side):
# ./plugin = the pinned plugin checkout, ./pr69186-logits-processor.patch
# vendored into this repo directory.
FROM docker.io/vllm/vllm-openai-xpu:v0.30.0@sha256:fc0e112afb64e3a06fe8daff34652435822a629412f38efce8f0f67a46636b8d

COPY plugin /opt/plugins/vllm-inkling2-xpu
COPY pr69186-logits-processor.patch /tmp/pr69186-logits-processor.patch

# Pins from the guide (INK.md "Primary one-card route"). --no-build: every
# wheel is prebuilt; --index-strategy so the xpu index wins for torch.
# The base venv (/opt/venv, python 3.12) is reused: the vllm wheel is
# cp38-abi3 and the torch 2.15.0+xpu wheel on that index is cp312.
RUN uv pip install --python /opt/venv/bin/python --no-build \
      --index https://download.pytorch.org/whl/xpu \
      --index-strategy unsafe-best-match \
      --find-links https://vllm-project.github.io/vllm-xpu-kernels/whl/vllm-xpu-kernels/ \
      "https://wheels.vllm.ai/647a76866b4559a74e27d1c6b55fbffe85c07ce4/vllm-0.34.0rc1.dev1133%2Bg647a76866.xpu-cp38-abi3-manylinux_2_34_x86_64.whl" \
      "torch==2.15.0+xpu" \
      "triton @ https://wheels.vllm.ai/647a76866b4559a74e27d1c6b55fbffe85c07ce4/triton-3.9.0%2Bxpu-py3-none-any.whl" \
      "vllm-xpu-kernels==0.1.17" \
 && uv pip install --python /opt/venv/bin/python --no-deps -e /opt/plugins/vllm-inkling2-xpu \
 && python3 - <<'PY'
# PR #69186-class XPU lm_head fast path (see the vendored patch). Idempotent
# and fail-closed: apply once, accept an already-patched wheel, die otherwise.
import glob, pathlib, sys
hits = glob.glob("/opt/venv/lib/python*/site-packages/vllm/model_executor/layers/logits_processor.py")
if len(hits) != 1:
    sys.exit("logits_processor.py not found uniquely in the venv: %r" % hits)
p = pathlib.Path(hits[0])
src = p.read_text()
old = (
    "            and (current_platform.is_cuda() or current_platform.is_rocm())\n"
    "            and hidden_states.is_cuda\n"
)
new = (
    "            and (current_platform.is_cuda_alike() or current_platform.is_xpu())\n"
    "            and hidden_states.device.type == current_platform.device_type\n"
)
if old in src:
    p.write_text(src.replace(old, new, 1))
    print("PR #69186 lm_head fast path applied")
elif new in src:
    print("PR #69186 lm_head fast path already in the wheel")
else:
    sys.exit("neither PR pattern found in logits_processor.py: file diverged, inspect")
PY

# The registry inspection subprocess runs `python -m vllm.model_executor.
# models.registry` with cwd /workspace/vllm, so the image's older source
# checkout would shadow the dev1133 wheel in site-packages and break the
# plugin import. Park it; the wheel is self-contained.
RUN mv /workspace/vllm/vllm /workspace/vllm/vllm-unused-source
# Upstream main's inkling2 configs.py is newer than the pinned dev1133
# wheel (which predates the configs/ split); the plugin imports it.
COPY vendor/configs.py /opt/venv/lib/python3.12/site-packages/vllm/models/inkling2/configs.py
