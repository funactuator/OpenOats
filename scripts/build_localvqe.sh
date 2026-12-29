#!/usr/bin/env bash
# Builds LocalVQE (neural echo canceller, Apache-2.0, https://github.com/localai-org/LocalVQE) and fetches its models
# into OpenOats/Vendor/localvqe. Does nothing when they are there. Needs git, cmake and network the first time.
set -euo pipefail

cd "$(dirname "$0")/.."
OUT="$(pwd)/OpenOats/Vendor/localvqe"
COMMIT=cf5bac96b3b1b49d6b0ca2ca2d75534785fc038c
MODELS="localvqe-v1.3-4.8M-f32.gguf:c4f7912485c32cfc206c536f2f050b52513f2f613fdbc616391f6b26ab1d51ec
localvqe-v1.4-aec-200K-f32.gguf:b6e43138588a83bfe903ab5e143b4020b91c1e1629f5a575ac5855ff0003c731"

mkdir -p "$OUT"
if [[ ! -f "$OUT/liblocalvqe.dylib" ]]; then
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
fi
# The library, too, refuses a model whose SHA-256 isn't on its released list.
for entry in $MODELS; do
  model="${entry%%:*}"
  [[ -f "$OUT/$model" ]] && continue
  curl -sSLf -o "$OUT/$model.partial" "https://huggingface.co/LocalAI-io/LocalVQE/resolve/main/$model"
  echo "${entry##*:}  $OUT/$model.partial" | shasum -a 256 -c - >/dev/null
  mv "$OUT/$model.partial" "$OUT/$model"
done
