#!/bin/zsh
set -eu
res=$1
# Build only with synthetic stills included in macOS; no profile or archive inputs.
mkdir "$res/Samples"
names=('Big Sur Coastline' 'The Desert Light' 'Big Sur Aerial' 'Dome Light' 'Catalina Sunset' 'The Lake Light')
for n in {1..6}; do
 jpg="$res/Samples/$n.jpg"
 sips -s format jpeg "/System/Library/Desktop Pictures/.thumbnails/$names[$n].heic" --out "$jpg" >/dev/null
 ffmpeg -v error -nostdin -framerate 6 -loop 1 -i "$jpg" -vf 'scale=640:360:force_original_aspect_ratio=increase,crop=640:360' -t $((30+n*3)) -c:v libx264 -threads 2 -g 12 -pix_fmt yuv420p -crf 22 -preset faster -an -movflags +faststart -f mp4 "$res/Samples/$n.bin"
done
# One synthetic narration and embedded subtitle fixture for the consent screen.
wav="$res/Samples/narration.aiff"
say -v Samantha -o "$wav" 'This is a short video about the ocean, the moon, and a small boat on the water.'
printf '1\n00:00:00,000 --> 00:00:04,000\nMoon and ocean\n' > "$res/Samples/sub.srt"
ffmpeg -v error -nostdin -i "$res/Samples/6.bin" -i "$wav" -i "$res/Samples/sub.srt" \
 -map 0:v -map 1:a -map 2:s -c:v copy -c:a aac -c:s mov_text -movflags +faststart -f mp4 "$res/Samples/story.bin"
mv -f "$res/Samples/story.bin" "$res/Samples/6.bin"
rm "$wav" "$res/Samples/sub.srt"
