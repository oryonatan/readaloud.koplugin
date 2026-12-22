#!/bin/sh
# Make the two files of a release in dist/.
set -e
cd "$(dirname "$0")/.." && rm -rf dist && mkdir dist
zip -qr dist/readaloud.koplugin.zip readaloud.koplugin -x '*/readaloud-audio' '*.DS_Store'
mkdir dist/readaloud-server
cp server/run.sh server/run.bat server/run.ps1 server/kokoro_server.py LICENSE dist/readaloud-server/
(cd dist && zip -qr readaloud-server.zip readaloud-server && rm -r readaloud-server)
ls -l dist
