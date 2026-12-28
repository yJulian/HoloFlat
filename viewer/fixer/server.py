"""NVIDIA Fixer for the viewer: repairs streaks, blur and holes in pictures of splats. See ../fixer.gd, which starts it.

server.py install <folder>   loads the model from NVIDIA and keeps only what is needed
server.py serve <folder>     takes pictures on stdin and returns them repaired on stdout, until stdin is closed

NVIDIA describes Fixer only for Linux in a container. What it needs from there are a few functions that PyTorch has as
well, see replace_linux_packages().
"""
import hashlib, os, struct, sys, time, types, urllib.request

# Where from, how many bytes and their SHA-256
MODEL = "https://huggingface.co/nvidia/Fixer/resolve/ca20a25b55baa15dfc557db4c9b99168da8c2e14/"
CODE = ("https://files.pythonhosted.org/packages/3f/bb/dacd1a7f612a4b4f5640722e3eb0343ba31c2ff6ca7800cc5312cb96f5d8/"
        "cosmos_predict2-1.0.9-py3-none-any.whl", 536047, "e1abd1fe85a4550a8259551cd38a3ecb1e2a8c4da4280a3813919ded261d074a")
CODER = (MODEL + "base/tokenizer_fast.pth", 230994532, "6a667c56e9f04022a90966e8715935a83e2cd1ecf8a433db6b1e3ce56ae40282")
WEIGHTS = (MODEL + "pretrained/pretrained_fixer.pkl", 4054204517, "9d37e016764ca991d1b2b75cd2893564b2a3a57ba5d8363442e5cb2ea37cd079")
MAGIC = b"HFIX"
READY, PICTURE, PROBLEM, PROGRESS = range(4)
SIGMA = 0.25 # how strongly Fixer changes pictures: "--timestep 250", as NVIDIA recommends

out = None


def send(kind, a, b, data):
    out.write(MAGIC + struct.pack("<III", kind, a, b) + data)
    out.flush()


def say(kind, text, share=0.0):
    data = text.encode()
    send(kind, len(data), int(share * 1000), data)


# --- the model


def replace_linux_packages():
    """TransformerEngine and Megatron exist only for Linux. Fixer uses them for three things that PyTorch can do too.
    The conditioner is about texts, which Fixer has none of, and needs many more packages."""
    import enum, torch

    class RMSNorm(torch.nn.RMSNorm):
        def __init__(self, size, eps=1e-5, **_):
            super().__init__(size, eps=eps)

    class Attention(torch.nn.Module):
        def __init__(self, heads, channels, qkv_format, attn_mask_type, **_):
            super().__init__()
            assert qkv_format == "bshd" and attn_mask_type == "no_mask"

        def forward(self, q, k, v):
            y = torch.nn.functional.scaled_dot_product_attention(q.transpose(1, 2), k.transpose(1, 2), v.transpose(1, 2))
            return y.transpose(1, 2).flatten(2)

    def turn(t, angles, tensor_format, fused):
        assert tensor_format == "bshd"
        angles = angles[: t.shape[1]].transpose(0, 1)
        a, b = t.unflatten(-1, (2, -1)).unbind(-2)
        return t * angles.cos().to(t.dtype) + torch.cat((-b, a), -1) * angles.sin().to(t.dtype)

    def module(name, **names):
        m = types.ModuleType(name)
        m.__dict__.update(names)
        m.__path__ = []
        sys.modules[name] = m
        if name.rpartition(".")[0] in sys.modules:
            setattr(sys.modules[name.rpartition(".")[0]], name.rpartition(".")[2], m)

    module("transformer_engine")
    module("transformer_engine.pytorch", RMSNorm=RMSNorm)
    module("transformer_engine.pytorch.attention", DotProductAttention=Attention, apply_rotary_pos_emb=turn)
    module("transformer_engine.pytorch.distributed", get_all_rng_states=dict, graph_safe_rng_available=lambda: False)
    module("transformer_engine.pytorch.module")
    module("transformer_engine.pytorch.module.base", TransformerEngineBaseModule=torch.nn.Module)
    module("megatron")
    module("megatron.core")
    module("megatron.core.parallel_state", is_initialized=lambda: False)
    module("cosmos_predict2.conditioner", DataType=enum.Enum("DataType", {"IMAGE": "image", "VIDEO": "video"}))


class Fixer:
    def __init__(self, folder, device):
        import io, torch
        sys.path.insert(0, os.path.join(folder, "cosmos.whl")) # Python reads packages from archives
        replace_linux_packages()
        from cosmos_predict2.conditioner import DataType
        from cosmos_predict2.models.text2image_dit import MiniTrainDIT
        self.torch, self.device, self.image = torch, device, DataType.IMAGE
        # The processor only imitates 16 bits, which takes minutes. For tests.
        self.type = torch.bfloat16 if device == "cuda" else torch.float32
        coder = torch.load(os.path.join(folder, "coder.pth"), map_location="cpu")
        weights = torch.load(os.path.join(folder, "fixer.pth"), map_location="cpu", mmap=True)
        self.mean, self.spread = [v.view(1, 16, 1, 1).to(device, torch.float32) for v in coder["mean_std"]]
        self.encoder, self.decoder = [torch.jit.load(io.BytesIO(coder[k]), map_location="cpu") for k in ("encoder", "decoder")]
        with torch.device("meta"):
            # Cosmos-Predict2 0.6B, as in cosmos_predict2/configs/base/config_text2image.py
            self.net = MiniTrainDIT(
                max_img_h=240, max_img_w=240, max_frames=128, in_channels=16, out_channels=16, patch_spatial=2,
                patch_temporal=1, concat_padding_mask=True, model_channels=1280, num_blocks=20, num_heads=20, mlp_ratio=4.0,
                atten_backend="transformer_engine", crossattn_emb_channels=1024, pos_emb_cls="rope3d",
                pos_emb_learnable=True, pos_emb_interpolation="crop", min_fps=1, max_fps=30, use_adaln_lora=True,
                adaln_lora_dim=256, rope_h_extrapolation_ratio=4.0, rope_w_extrapolation_ratio=4.0,
                rope_t_extrapolation_ratio=1.0, rope_enable_fps_modulation=False)
        self.net.to_empty(device="cpu")
        self.net.init_weights()
        for part, name in ((self.net, "net"), (self.encoder, "encoder"), (self.decoder, "decoder")):
            missing, unknown = part.load_state_dict(weights[name], strict=False)
            if [k for k in missing if not k.startswith("pos_embedder.")] or unknown:
                raise RuntimeError(f"The model does not fit: {missing[:3]} {unknown[:3]}")
            part.to(device, self.type).eval()
        if self.type != torch.bfloat16:
            self._unfix_type(torch)
        self.text = torch.zeros(1, 512, 1024, device=device, dtype=self.type)

    def _unfix_type(self, torch):
        """The coder is a recording of its computation, in which 16 bits (15) are written down. Here it becomes 32 (6)."""
        for part in [*self.encoder.modules(), *self.decoder.modules()]:
            try:
                nodes = part.graph.findAllNodes("aten::to")
            except (AttributeError, RuntimeError):
                continue
            for v in [v for n in nodes for v in n.inputs()]:
                if v.node().kind() == "prim::Constant" and type(v.toIValue()) is int and v.toIValue() == 15:
                    v.node().i_("value", 6)

    def fix(self, w, h, data):
        """`data` holds RGB with 8 bits. Width and height must be multiples of 16; the model was trained with 1024x576."""
        torch = self.torch
        with torch.inference_mode():
            x = torch.frombuffer(bytearray(data), dtype=torch.uint8).to(self.device).view(h, w, 3).permute(2, 0, 1)[None]
            z = (self.encoder((x.float() / 127.5 - 1.0).to(self.type))[0].float() - self.mean) / self.spread
            t = SIGMA / (1.0 + SIGMA)
            y = self.net((z * (1.0 - t))[:, :, None].to(self.type), torch.full((1, 1), t, device=self.device, dtype=self.type),
                         crossattn_emb=self.text, fps=torch.full((1,), 24.0, device=self.device),
                         padding_mask=torch.zeros(1, 1, h, w, device=self.device, dtype=self.type), data_type=self.image)
            z = (z * (1.0 - t) - t * y[:, :, 0].float()) * self.spread + self.mean
            y = self.decoder(z.to(self.type))[0].float()
            return ((y * 0.5 + 0.5).clamp(0.0, 1.0) * 255.0 + 0.5).byte().permute(1, 2, 0).contiguous().cpu().numpy().tobytes()


# --- what the viewer asks for


def fetch(file, to, start, share):
    """Goes on where an earlier attempt ended."""
    url, size, digest = file
    have = os.path.getsize(to) if os.path.exists(to) else 0
    if have > size:
        os.remove(to)
        have = 0
    shown = 0.0
    while have < size:
        ask = urllib.request.Request(url, headers={"User-Agent": "Python", "Range": f"bytes={have}-"})
        with urllib.request.urlopen(ask, timeout=60) as r, open(to, "ab" if r.status == 206 else "wb") as f:
            have = f.tell()
            while block := r.read(1 << 20):
                f.write(block)
                have += len(block)
                if time.monotonic() > shown + 0.5:
                    shown = time.monotonic()
                    say(PROGRESS, "Loading the model", start + share * have / size)
    with open(to, "rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != digest:
            os.remove(to)
            raise RuntimeError("The model arrived damaged. Please try again")


def install(folder):
    import torch
    weights, done = [os.path.join(folder, n) for n in ("fixer.pth", "weights.part")]
    for file, name, start, share in ((CODE, "cosmos.whl", 0.0, 0.0), (CODER, "coder.pth", 0.0, 0.05)):
        to = os.path.join(folder, name)
        if not os.path.exists(to):
            fetch(file, to + ".part", start, share)
            os.replace(to + ".part", to)
    if not os.path.exists(weights):
        fetch(WEIGHTS, done, 0.05, 0.9)
        say(PROGRESS, "Unpacking the model", 0.96)
        # Two thirds of the file are only needed to go on training.
        all_ = torch.load(done, map_location="cpu", mmap=True, weights_only=True)
        small = lambda d: {k: v.to(torch.bfloat16) if v.is_floating_point() else v.clone() for k, v in d.items() if torch.is_tensor(v)}
        part = lambda d, start: {k[len(start):]: v for k, v in d.items() if k.startswith(start)}
        vae = small(all_["state_dict_vae"])
        torch.save({"net": small(part(all_["state_dict_unet"], "dit.")), "encoder": part(vae, "encoder."),
                    "decoder": part(vae, "decoder.")}, weights + ".part")
        del all_, vae
        os.replace(weights + ".part", weights)
        os.remove(done)


def serve(folder):
    import torch
    test = os.environ.get("HOLOFLAT_FIXER_CPU") == "1"
    if not test and not torch.cuda.is_available():
        raise RuntimeError("PyTorch finds no NVIDIA graphics card. Is its driver up to date?")
    fixer = Fixer(folder, "cpu" if test else "cuda")
    if not test: # the first pictures take longer
        for _ in range(3):
            fixer.fix(1024, 576, bytes(1024 * 576 * 3))
    say(READY, "processor" if test else torch.cuda.get_device_name(0))
    while len(head := sys.stdin.buffer.read(12)) == 12:
        magic, w, h = struct.unpack("<4sII", head)
        if magic != MAGIC or w % 16 or h % 16 or not 0 < w * h <= 4096 * 4096:
            raise RuntimeError("The viewer sent something else than a picture")
        data = sys.stdin.buffer.read(w * h * 3)
        if len(data) < w * h * 3:
            break
        t = time.perf_counter()
        fixed = fixer.fix(w, h, data)
        print(f"{w}x{h}: {(time.perf_counter() - t) * 1000:.0f} ms", file=sys.stderr, flush=True)
        send(PICTURE, w, h, fixed)


def main():
    global out
    what, folder = sys.argv[1:]
    sys.path.insert(0, os.path.join(folder, "env", "Lib", "site-packages"))
    # Only answers go to stdout. Whatever the packages print ends up in a file.
    out = os.fdopen(os.dup(1), "wb")
    log = open(os.path.join(folder, "log.txt"), "w", encoding="utf-8", errors="replace", buffering=1)
    os.dup2(log.fileno(), 1)
    os.dup2(log.fileno(), 2)
    sys.stdout = sys.stderr = log
    try:
        {"install": install, "serve": serve}[what](folder)
        if what == "install":
            say(READY, "")
    except Exception as e:
        import traceback
        traceback.print_exc()
        say(PROBLEM, str(e) or type(e).__name__)
        sys.exit(1)


if __name__ == "__main__":
    main()
