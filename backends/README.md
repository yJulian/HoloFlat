# Backends

Every `*.toml` file here is loaded as a compute backend at startup. HoloFlat starts the program, hands
it a dataset and expects a splat PLY. Switching between CUDA, Vulkan and ROCm therefore needs no change
to the PC program. `preview` is built in and runs on the CPU. The files of this folder are also part of the
program, which uses them when it runs somewhere else.

```toml
id = "my-trainer"
label = "Display name"
compute = "cuda"            # only for display: cuda, vulkan, rocm, cpu
program = "C:/path/trainer.exe"  # or a name in the path; .exe may be left out
args = ["{dataset}", "--out", "{out}", "--splats", "{max_splats}", "--steps", "{steps}"]
result = "scan.ply"         # relative to {out}
probe_args = ["--help"]     # must end with exit code 0 if the backend is usable
env = { NAME = "value" }    # optional: environment variables for the computation
step_prefix = "Step "       # optional: text right before the number of the finished step
```

`{growth_steps}` is the number of steps in which splats may be added; the remaining ones are for refining
them.

`{dataset}` contains `transforms.json` (nerfstudio), `images/` and, if there is depth data, `init.ply`
as the starting point cloud. For scans that are too big for the headset the program is started a second
time with more splats: then `init.ply` holds the finished version for the headset, and the program should
continue from it. The PLY must stay in the same coordinate system. The program reports its progress with
lines of the form `HOLO_PROGRESS 0.42 text`, or HoloFlat reads it from the output using
`step_prefix`.

`transforms_val.json` contains a tiny extra view that is not part of the training. Brush evaluates it
every few steps and waits for the graphics card while doing so. Without these pauses, Windows keeps
freezing for seconds during the computation. A new backend that freezes the screen needs something
comparable.
