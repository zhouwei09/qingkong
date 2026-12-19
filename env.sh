# Source from the project root. All builds and tests are offline.
mkdir -p build/tmp build/linktmp
if [[ ! -x build/go/bin/go ]]; then
  echo 'fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0  Vendor/go1.27.5.darwin-arm64.tar.gz' | shasum -a 256 -c -
  tar xzf Vendor/go1.27.5.darwin-arm64.tar.gz -C build
fi
if [[ ! -d build/vendor || ! -d build/node_modules/playwright-core ]]; then
  tar xzf Vendor/deps.tar.gz -C build
fi
export PATH="$PWD/build/go/bin:$PATH" GOCACHE="$PWD/build/gocache" GOPROXY=off GOSUMDB=off
export GOPATH="$PWD/build/gopath" GOTELEMETRY=off GOTOOLCHAIN=local
export CLANG_MODULE_CACHE_PATH="$PWD/build/modules" SWIFT_MODULECACHE_PATH="$PWD/build/modules"
export TMPDIR=build/tmp/

# Rust toolchain on /Volumes/2T/dev/rust
export RUSTUP_HOME="/Volumes/2T/dev/rust/rustup"
export CARGO_HOME="/Volumes/2T/dev/rust/cargo"
if [[ -d "$CARGO_HOME/bin" ]]; then
  export PATH="$CARGO_HOME/bin:$PATH"
fi

# Android SDK / NDK / JDK17 / CMake / Gradle on /Volumes/2T/dev/android
if [[ -d "/Volumes/2T/dev/android" ]]; then
  if [[ -d "/Volumes/2T/dev/android/jdk-17/Contents/Home" ]]; then
    export JAVA_HOME="/Volumes/2T/dev/android/jdk-17/Contents/Home"
    export PATH="$JAVA_HOME/bin:$PATH"
  fi
  if [[ -d "/Volumes/2T/dev/android/sdk" ]]; then
    export ANDROID_HOME="/Volumes/2T/dev/android/sdk"
    export ANDROID_SDK_ROOT="$ANDROID_HOME"
    if [[ -d "$ANDROID_HOME/ndk/23.2.8568313" ]]; then
      export ANDROID_NDK_ROOT="$ANDROID_HOME/ndk/23.2.8568313"
      export NDK_ROOT="$ANDROID_NDK_ROOT"
    fi
    if [[ -d "$ANDROID_HOME/cmake/3.22.1/bin" ]]; then
      export PATH="$ANDROID_HOME/cmake/3.22.1/bin:$PATH"
    fi
    if [[ -d "$ANDROID_HOME/build-tools/34.0.0" ]]; then
      export PATH="$ANDROID_HOME/build-tools/34.0.0:$PATH"
    fi
    if [[ -d "$ANDROID_HOME/platform-tools" ]]; then
      export PATH="$ANDROID_HOME/platform-tools:$PATH"
    fi
  fi
  if [[ -d "/Volumes/2T/dev/android/gradle-home" ]]; then
    export GRADLE_USER_HOME="/Volumes/2T/dev/android/gradle-home"
  fi
fi

bridge=(-swift-version 5 -target arm64-apple-macos26.0 -I build -I Vendor/opus/include -import-objc-header Sources/Bridge.h)
libs=(build/link.a Vendor/opus/libopus.a -framework Security -framework CoreFoundation -framework SystemConfiguration)
prepare_link(){
  # Build a disposable copy so the original Go module stays free of generated dependencies.
  mkdir -p build/link
  /usr/bin/rsync -a --delete --exclude=vendor Link/ build/link/
  if [[ ! -L build/link/vendor ]]; then ln -s ../vendor build/link/vendor; fi
}
build_link(){
  prepare_link
  local temp="$PWD/build/linktmp"
  (cd build/link && TMPDIR="$temp" go build -mod=vendor -trimpath -buildmode=c-archive "$@" -o ../link.a .)
}
