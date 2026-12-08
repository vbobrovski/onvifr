#!/bin/sh
# Сборка приложения «Onvifr» и запуск тестов ядра.
#
# SwiftPM в этой установке Command Line Tools не работает (нет PackageDescription.swiftmodule),
# поэтому всё собирается напрямую через swiftc. Никаких внешних зависимостей.
set -eu

cd "$(dirname "$0")/.."

SDK=$(xcrun --show-sdk-path)
ARCH=$(uname -m)
BUILD=build
APP="$BUILD/Onvifr.app"

SWIFT_FLAGS="-O -swift-version 5 -sdk $SDK -target $ARCH-apple-macosx12.0"

mkdir -p "$BUILD"

if [ "${1:-}" = "test" ] || [ "${1:-}" = "test-only" ]; then
    echo "== Тесты"
    swiftc $SWIFT_FLAGS -o "$BUILD/tests" \
        Sources/OnvifKit/*.swift \
        Tests/OnvifKitTests/*.swift
    "$BUILD/tests"
    [ "${1:-}" = "test-only" ] && exit 0
fi

echo "== Приложение"
swiftc $SWIFT_FLAGS -parse-as-library -o "$BUILD/Onvifr" \
    Sources/OnvifKit/*.swift \
    Sources/Onvifr/*.swift

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/Onvifr" "$APP/Contents/MacOS/Onvifr"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [ -f Resources/AppIcon.icns ]; then
    cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
else
    echo "  (иконка не найдена — соберите её: python3 scripts/make-icon.py)"
fi

# Ad-hoc подпись: без неё macOS может ругаться на неподписанный бандл с сетью.
codesign --force --sign - --timestamp=none "$APP" 2>/dev/null || echo "  (codesign пропущен — приложение всё равно запустится)"

echo "Готово: $APP"
echo "Запуск: open \"$APP\""
