#!/usr/bin/env bash
# Builds LocalVQE (neural echo canceller, Apache-2.0, https://github.com/localai-org/LocalVQE) and fetches its model
# into OpenOats/Vendor/localvqe. Does nothing when both are there. Needs git, cmake and network the first time.
set -euo pipefail

cd "$(dirname "$0")/.."
OUT="$(pwd)/OpenOats/Vendor/localvqe"
COMMIT=cf5bac96b3b1b49d6b0ca2ca2d75534785fc038c
MODEL=localvqe-v1.3-4.8M-f32.gguf

# The library refuses a model whose SHA-256 isn't on its released list.
[[ -f "$OUT/liblocalvqe.dylib" && -f "$OUT/$MODEL" ]] && exit 0
mkdir -p "$OUT"
if [[ ! -d "$OUT/src/.git" ]]; then
  git clone --quiet https://github.com/localai-org/LocalVQE.git "$OUT/src"
fi
git -C "$OUT/src" checkout --quiet "$COMMIT"
git -C "$OUT/src" submodule update --quiet --init --recursive
cmake -S "$OUT/src/ggml" -B "$OUT/build" -DCMAKE_BUILD_TYPE=Release -DLOCALVQE_BUILD_SHARED=ON \
  -DGGML_METAL=OFF -DGGML_BLAS=OFF -DGGML_OPENMP=OFF -DGGML_NATIVE=OFF \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.2
cmake --build "$OUT/build" -j8 --target localvqe_shared
cp -L "$OUT/build/liblocalvqe.dylib" "$OUT/liblocalvqe.dylib"
cp "$OUT/src/LICENSE" "$OUT/LocalVQE-LICENSE"
cp "$OUT/src/ggml/vendor/ggml/LICENSE" "$OUT/ggml-LICENSE"
[[ -f "$OUT/$MODEL" ]] || curl -sSLf -o "$OUT/$MODEL" "https://huggingface.co/LocalAI-io/LocalVQE/resolve/main/$MODEL"
