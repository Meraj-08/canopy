#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
bundle=dist/Canopy.app/Contents
dir="$(mktemp -d)"
trap 'rm -f "$dir/sample.aiff" "$dir/sample.wav" "$dir/result.txt"; rmdir "$dir"' EXIT
pass=0
total=0
for phrase in 'कैलकुलेटर खोलो' 'सफारी खोलो' 'पोस्टर बनाओ' 'क्रोम खोलो' 'गेम खोलो' 'नोट्स खोलो'; do
    say -v Lekha -r 145 -o "$dir/sample.aiff" "$phrase"
    ffmpeg -y -loglevel error -i "$dir/sample.aiff" -ar 16000 -ac 1 -af 'adelay=300,apad=pad_dur=0.5' "$dir/sample.wav"
    "$bundle/MacOS/whisper-cli" -m "$bundle/Resources/ggml-base.bin" -l hi -f "$dir/sample.wav" \
        -otxt -of "$dir/result" -nt -np --grammar "$bundle/Resources/hindi.gbnf" --grammar-rule root \
        --prompt 'कैलकुलेटर, सफारी, क्रोम, गेम, पोस्टर, नोट्स, खोलो, बनाओ।' >/dev/null
    actual="$(sed -E 's/^ +//;s/[।.!? ]+$//' "$dir/result.txt")"
    total=$((total+1))
    if [[ "$actual" == "$phrase" ]]; then pass=$((pass+1)); fi
    printf '%s → %s\n' "$phrase" "$actual"
done
echo "Exact synthetic Hindi matches $pass/$total"
test "$pass" -eq "$total"
