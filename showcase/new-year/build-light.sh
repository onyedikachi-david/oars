#!/bin/bash
# Makes the light film's folder from this one: same script and shots, pictures from light/src.
cd "$(dirname "$0")" && mkdir -p light/src
sed 's/^const THEME = "dark";/const THEME = "light";/' film.js > light/film.js
sed 's/background:#060607/background:#f6f8fc/' page.html > light/page.html
sed 's/"scheme": "dark"/"scheme": "light"/; s/New Year launch/New Year launch, light/' capture.json > light/capture.json
cp src/geist.woff2 src/logo.svg src/site-dark.webp src/site-light.webp light/src/
cd light && python3 ../bake.py "$@"
