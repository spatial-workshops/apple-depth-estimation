# apple-depth-estimation — DepthCam

**DepthCam** is a macOS SwiftUI app that runs Apple's
[Depth Pro 2](https://github.com/apple-aiml-research/ml-depth-pro-2) on a live webcam and shows metric depth
(in meters) next to the camera image. It also tracks bodies with Vision and gives each person's distance from
the depth map. You download and switch between the model variants that Apple publishes on Hugging Face from
inside the app.

- Swift 6 toolchain and SwiftUI, built with Swift Package Manager. No Xcode project is needed.
- Requires macOS 15 Sequoia or later on Apple silicon.
- Pick any connected camera and any of its resolutions. The app asks for 1920×1080 first and falls back when the camera doesn't offer it.
- Models: the app lists, downloads, updates and deletes the Core ML packages in
  [`apple/DepthPro2-coreml`](https://huggingface.co/apple/DepthPro2-coreml) or another repository you name, at any branch or tag. You can also import packages you exported yourself.
- Body tracking: draws a 2D skeleton (`VNDetectHumanBodyPoseRequest`) with joints colored by depth and labels each person with their distance.
- Hover over the image to read the depth under the pointer.

## Requirements

| | |
|---|---|
| Mac | Apple silicon (M1 or later). Depth Pro 2's Core ML packages need it. |
| macOS | 15 Sequoia or later |
| Tools | Xcode 16 or later, or its Command Line Tools (`xcode-select --install`), for Swift 6 |
| Disk | About 100 MB (S) to 3.5 GB (H+) per model, plus the same again for the compiled copy |
| Memory | The S model needs about 1.5 GB at 854×480. L and H+ need much more (see below). |

## Build and run

```bash
git clone https://github.com/spatial-workshops/apple-depth-estimation.git
```

```bash
cd apple-depth-estimation
```

```bash
scripts/run.sh
```

`scripts/run.sh` builds a release version, packages it as `build/DepthCam.app` and starts it in the terminal so you can see its log. Press ctrl-C to quit. On first start, macOS asks for camera access for your terminal app.

Other ways to build and run:

```bash
scripts/build.sh            # release build → build/DepthCam.app
scripts/build.sh --debug    # debug build
scripts/run.sh --open       # build, then open the .app like a double click (camera permission goes to DepthCam)
scripts/run.sh --no-build   # run the existing build
swift run -c release        # plain SwiftPM, without the .app wrapper
```

The app is ad-hoc signed by default. macOS may ask for camera permission again after a rebuild. To keep the permission across rebuilds, sign with your own identity:

```bash
CODESIGN_IDENTITY="Apple Development: Your Name (TEAMID)" scripts/build.sh
```

To work in Xcode instead, open `Package.swift` (`xed .`) and run the `DepthCam` scheme.

## Getting a model

1. Start the app and choose **Manage Models…** (in the sidebar, or ⇧⌘M).
2. The window lists the packages in `apple/DepthPro2-coreml` at `main`. Click **Download** on one. Start with the **S** model, which runs in real time on most Macs.
3. Optionally, also download the **field-of-view** package (`depthpro2-fov…`). The app uses it automatically to estimate the focal length of cameras that don't report one, which is most external webcams.
4. Back in the main window, pick the model under **Depth model**. If the package has several input sizes, choose one under **Input size**.

You can also manage models from the command line. The script uses the same folder as the app:

```bash
scripts/models.sh list                                   # what the repository offers
scripts/models.sh download depthpro2-s_w4.mlpackage      # use a name exactly as `list` prints it
scripts/models.sh installed
scripts/models.sh remove depthpro2-s_w4.mlpackage
scripts/models.sh --revision some-tag list               # another branch or tag
scripts/models.sh --repo you/your-exports list           # another repository
```

Models live in `~/Library/Application Support/DepthCam/Models/<owner>__<repo>/<revision>/`. Compiled copies are cached in `~/Library/Caches/DepthCam/Compiled/`, so a model compiles only the first time it loads.

### Exporting your own packages

Apple's exporter can produce sizes or windows that the Hugging Face repository doesn't have. It needs [uv](https://docs.astral.sh/uv/) and downloads the PyTorch weights:

```bash
scripts/models.sh export depthpro2-s 480x854 360x640 720x1280   # one package with three input sizes (H×W)
scripts/models.sh --window 1 export depthpro2-b 480x854          # single-frame model
scripts/models.sh export fov                                     # field-of-view package
```

Exports go to `…/Models/Exported/`. The app lists them after you click **Rescan** in the Models window. To add a package from anywhere else, use **Import Package…**.

### Private or gated repositories

If a repository needs authentication, the app and `models.sh` send the token from `$HF_TOKEN`, or from `~/.cache/huggingface/token` (written by `hf auth login`).

## Using the app

| Control | What it does |
|---|---|
| Camera / Resolution | Any connected camera, including external and Continuity cameras. The resolution defaults to 1920×1080; if the camera lacks it or refuses it, the app falls back to the next size (16:9 first). Choices are remembered per camera. |
| Depth model / Input size | The installed depth packages. Multi-size packages (`res_<W>x<H>` functions) can switch size at any time. |
| Run on | GPU (default), Neural Engine, or All. The packages are exported for the GPU, and the largest sizes may not build on the Neural Engine. |
| View | Side by side, depth only, camera only, or a blend of the two. |
| Automatic depth range | Fits the color scale (log scale, red = near, blue = far) to the scene's 5th–95th percentile depth. Turn it off to set the near and far limits yourself. |
| Focal length | Automatic uses the focal length the camera reports (Apple's built-in cameras do). If there is none, it uses the field-of-view model's estimate, and if that isn't installed, the fallback field of view. Manual always uses the field of view you set. Metric depth is only as accurate as this focal length. |
| Body tracking | 2D pose per person. The label shows the median depth of the torso joints. |
| Restart stream | Clears the model's temporal window, focal length estimate and depth range. |

The camera frame is scaled to cover the model's input size and center-cropped. That crop is what the model, the body tracker and the display all see.

### Performance

Apple's numbers for an M4 Max on the GPU with a 4-frame window, in milliseconds per frame:

| Model | 640×360 | 854×480 | 1280×720 |
|---|---|---|---|
| S | 13 | 26 | 88 |
| B | 32 | 60 | 211 |
| L | 96 | 188 | 648 |
| H+ | 197 | 375 | 1233 |

Memory grows quickly with input size. S needs about 1.5 GB at 854×480 and 5 GB at 1280×720. L needs about 4 GB at 854×480 and 18 GB at 1280×720. On a 16 GB Mac, use S or B. The camera resolution matters less, because each frame is scaled down to the model's input size.

## How it works

```
AVCaptureSession (BGRA, chosen format) ──► DepthPipeline (serial queue; drops frames while busy)
   ├─ Core Image: center crop + Lanczos scale to the model size ──► float16 (1,3,H,W) RGB in [0,1]
   ├─ Core ML: Depth Pro 2 stream step (MLState holds the temporal window) ──► inverse_depth (1,H,W)
   ├─ meters = f_px / (W · inverse_depth),  f_px = camera focal length × scale
   ├─ Field-of-view package (if no reported focal length): median of 8 frames
   ├─ Vision body pose on the same crop, joints sampled in the depth map
   └─ Turbo colormap on a log scale ──► SwiftUI
```

| Path | Contents |
|---|---|
| `Sources/DepthCam/App/` | App entry point, `AppModel` (state, camera and model selection) |
| `Sources/DepthCam/Camera/` | Camera discovery, format selection with fallback, capture |
| `Sources/DepthCam/Inference/` | Preprocessing, the depth and field-of-view models, the pipeline, the colormap |
| `Sources/DepthCam/Models/` | Hugging Face listing and downloads, the installed model store |
| `Sources/DepthCam/Tracking/` | Vision body pose |
| `Sources/DepthCam/Views/` | SwiftUI views |
| `Support/Info.plist` | Bundle info and the camera usage description |
| `scripts/` | `build.sh`, `run.sh`, `models.sh` |

## Troubleshooting

- **Black window, or "Camera access is denied".** Allow the camera in System Settings › Privacy & Security › Camera for your terminal (with `scripts/run.sh`) or for DepthCam (with `--open`). Then relaunch.
- **The Models window says "Cannot list …".** Check the network and the repository name, or download with `scripts/models.sh`. You can also import a package you already have.
- **Depth looks right but the meters are off.** The focal length is wrong. Install the field-of-view package, or set the camera's field of view under Focal length › Manual.
- **Out of memory or very slow.** Pick a smaller model or input size, or switch Run on to GPU.

## License

This app's code is in this repository. Depth Pro 2's code and weights are Apple's: the weights are licensed for
**research purposes only** (see `LICENSE_MODEL` in Apple's repository). The colormap is Google's Turbo
(Apache-2.0). Downloaded models aren't stored in this repository.
