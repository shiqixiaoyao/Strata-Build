#!/usr/bin/env bash
set -euo pipefail

mkdir -p Dependencies

if [ ! -d Dependencies/OpenSSL.xcframework ]; then
  curl -fsSL -o OpenSSL.xcframework.zip https://github.com/krzyzanowskim/OpenSSL/releases/download/3.6.5000/OpenSSL.xcframework.zip
  unzip -q -o OpenSSL.xcframework.zip
  rm -f OpenSSL.xcframework.zip
  mv OpenSSL.xcframework Dependencies/OpenSSL.xcframework
fi

if [ ! -d Dependencies/StikJIT.xcframework ]; then
  curl -fsSL -o StikJIT.xcframework.zip https://github.com/StikDebug/StikJIT/releases/download/2.0.1/StikJIT.xcframework.zip
  unzip -q -o StikJIT.xcframework.zip
  rm -f StikJIT.xcframework.zip
  mv StikJIT.xcframework Dependencies/StikJIT.xcframework
fi

# Strata/StikJIT engine: prebuilt idevice FFI static library (upstream ships it in the
# revision-11 source archive; it is far too large to keep in this repository).
if [ ! -f Vendor/StikJIT/idevice/libidevice_ffi.a ]; then
  curl -fsSL -o strata-r11-source.zip https://github.com/huzaifahshahid71-ops/Strata/releases/download/v3.8.11-r11/Strata-r11-source.zip
  unzip -q -o -j strata-r11-source.zip "Strata/Vendor/StikJIT/idevice/libidevice_ffi.a" -d Vendor/StikJIT/idevice
  rm -f strata-r11-source.zip
  ls -l Vendor/StikJIT/idevice/libidevice_ffi.a
fi
