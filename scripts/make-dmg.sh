#!/bin/sh
# Сборка DMG с приложением для раздачи.
#
# Собирает приложение (scripts/build.sh), кладёт бандл в образ вместе со ссылкой
# на /Applications и пишет build/Onvifr-<версия>.dmg.
#
# Подпись ad-hoc, как и у самого бандла: при первом запуске скачанного образа
# macOS покажет «Разработчик не подтверждён» — обходить правым кликом → «Открыть».
set -eu

cd "$(dirname "$0")/.."

APP=build/Onvifr.app
STAGE=build/dmg
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
DMG="build/Onvifr-$VERSION.dmg"

./scripts/build.sh

echo "== Образ"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/Onvifr.app"
ln -s /Applications "$STAGE/Applications"

hdiutil create -volname "Onvifr $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"

echo "Готово: $DMG"
