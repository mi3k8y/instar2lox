# Third-party notices

instar2lox itself is MIT licensed (see `LICENSE`). The optional Local AI feature ships the
following third-party components in `bin/detect/`.

## Detector binaries `bin/detect/<arch>/i2l-detect`

Built from `detector/detect.cpp` with `detector/build.sh` and statically linked with:

| Component | Version | License | Source |
|---|---|---|---|
| ncnn (neural network inference) | tag 20261020 | BSD-3-Clause, see `licenses/ncnn-BSD-3-Clause.txt` | https://github.com/Tencent/ncnn |
| stb_image (JPEG decoder, bundled with ncnn) | 2.28 | public domain / MIT | https://github.com/nothings/stb |
| musl libc | bundled with Zig 0.17 | MIT | https://musl.libc.org |
| LLVM libc++, libc++abi, compiler-rt | bundled with Zig 0.17 | Apache-2.0 with LLVM exceptions | https://llvm.org |

The detection post-processing in `detector/detect.cpp` follows the NanoDet example of ncnn
(Copyright 2020 Tencent, BSD-3-Clause).

## Model `bin/detect/model/nanodet_m.param`, `nanodet_m.bin`

NanoDet-m (320 x 320, trained on the COCO 2017 dataset), unmodified.

- Author: RangiLyu, https://github.com/RangiLyu/nanodet - Apache-2.0, see `licenses/Apache-2.0.txt`
- ncnn conversion taken from https://github.com/nihui/ncnn-assets (`models/nanodet_m.*`)
