#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
STUB_DIR="${ROOT}/Tests/ObjCStubHeaders"
IOS_RN_DIR="${ROOT}/ios/KioskReactNative"

if ! command -v clang++ >/dev/null 2>&1; then
  echo "Error: clang++ not found on PATH" >&2
  exit 1
fi

if [[ ! -d "${STUB_DIR}" ]]; then
  echo "Error: ObjC stub headers directory missing: ${STUB_DIR}" >&2
  exit 1
fi

if [[ ! -d "${IOS_RN_DIR}" ]]; then
  echo "Error: ios/KioskReactNative directory missing: ${IOS_RN_DIR}" >&2
  exit 1
fi

mapfile -t HEADERS < <(find "${IOS_RN_DIR}" -type f -name '*.h' | sort)
mapfile -t SOURCES < <(find "${IOS_RN_DIR}" -type f -name '*.mm' | sort)

if [[ ${#HEADERS[@]} -eq 0 ]]; then
  echo "Error: No .h files found under ${IOS_RN_DIR}" >&2
  exit 1
fi

if [[ ${#SOURCES[@]} -eq 0 ]]; then
  echo "Error: No .mm files found under ${IOS_RN_DIR}" >&2
  exit 1
fi

echo "==> Verifying ${#HEADERS[@]} pure Objective-C headers (.h) with zero C++/Folly leakage..."
for header in "${HEADERS[@]}"; do
  rel="${header#${ROOT}/}"
  clang++ \
    --target=arm64-apple-ios16.0 \
    -x objective-c \
    -fobjc-arc \
    -Wall -Wextra -Werror \
    -fsyntax-only \
    -I "${STUB_DIR}" \
    "${header}"
  echo "  [OK] ${rel}"
done

echo "==> Verifying ${#SOURCES[@]} Objective-C++20 ARC implementation files (.mm) with -DRCT_NEW_ARCH_ENABLED=1..."
for src in "${SOURCES[@]}"; do
  rel="${src#${ROOT}/}"
  clang++ \
    --target=arm64-apple-ios16.0 \
    -x objective-c++ \
    -std=c++20 \
    -fobjc-arc \
    -DRCT_NEW_ARCH_ENABLED=1 \
    -Wall -Wextra -Werror \
    -fsyntax-only \
    -I "${STUB_DIR}" \
    "${src}"
  echo "  [OK] ${rel} (RCT_NEW_ARCH_ENABLED=1)"
done

echo "==> Verifying ${#SOURCES[@]} Objective-C++20 ARC implementation files (.mm) without -DRCT_NEW_ARCH_ENABLED..."
for src in "${SOURCES[@]}"; do
  rel="${src#${ROOT}/}"
  clang++ \
    --target=arm64-apple-ios16.0 \
    -x objective-c++ \
    -std=c++20 \
    -fobjc-arc \
    -Wall -Wextra -Werror \
    -fsyntax-only \
    -I "${STUB_DIR}" \
    "${src}"
  echo "  [OK] ${rel} (default)"
done

echo "PASS: Verified ${#HEADERS[@]} pure ObjC headers and ${#SOURCES[@]} ObjC++20 ARC sources (both New Arch and default)."
