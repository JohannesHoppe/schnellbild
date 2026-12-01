# Upscale experiment

A standalone comparison of local 4x upscalers for photos. It is not part of the app target and nothing here ships.

- **Lanczos**: Core Image's `CILanczosScaleTransform`, the baseline.
- **Apple**: `VTSuperResolutionScaler` (VideoToolbox, macOS 26 and later), input type image. The header limits an image to 1920 x 1920 on macOS; on the Mac tested it offers scale factor 4 only and pixel format `RGhA` (`kCVPixelFormatType_64RGBAHalf`). The system downloads its model on first use (`downloadConfigurationModel`).
- **Real-ESRGAN**: `RealESRGAN_x4plus` converted to Core ML by `convert_realesrgan.py` (fixed 256 x 256 tiles, float16), run tile by tile with a 16 px overlap on each side.

All processing runs on the Mac. Apple's scaler fetches its model through the system once; nothing else goes over the network.

## Files

- `convert_realesrgan.py`: RRDBNet written out (num_feat 64, num_block 23, num_grow_ch 32, scale 4), loads `params_ema` from the `.pth`, writes an `.mlpackage` with an RGB image in and out. Needs only `torch` and `coremltools` in a throwaway venv.
- `Upscale.swift`: the tool (`prepare`, `run <method>`, `sheet`).
- `run.sh <work folder> <model.mlpackage> <photo>...`: builds the tool, reduces each photo to 512 px wide, upscales it 4x with each method and makes one comparison sheet per photo (overviews with PSNR against the photo, plus 100 % crops of the square with the most detail).

## Licence of the weights

The Real-ESRGAN code is BSD-3-Clause, but `RealESRGAN_x4plus` was trained on DIV2K, whose images are for academic research only. The weights and any model converted from them stay out of this repository and out of the app.

## Running it

```bash
python3 -m venv /path/venv
/path/venv/bin/pip install torch==2.7.0 coremltools==9.0
gh release download v0.1.0 --repo xinntao/Real-ESRGAN --pattern RealESRGAN_x4plus.pth   # 67 040 989 bytes
/path/venv/bin/python -I convert_realesrgan.py RealESRGAN_x4plus.pth RealESRGAN_x4plus_256.mlpackage 256
./run.sh /path/work /path/RealESRGAN_x4plus_256.mlpackage photo1.jpg photo2.jpg
```

The photos used were the screenshots' world trip (`Scripts/fetch_world_photos.sh`, 2048 px wide), so the photo itself is the reference for the 4x result.
