"""Check an exported MOV with ffprobe and ffmpeg. Designed for short test takes."""
import argparse
from fractions import Fraction
import json
from pathlib import Path
import re
import subprocess
import sys


def inspect(path, fps, dimensions=None, duration=None, muted=False):
    source = str(path.resolve())
    probe = subprocess.run([
        "ffprobe", "-v", "error", "-count_packets", "-show_streams",
        "-of", "json", source
    ], check=True, capture_output=True, text=True)
    streams = json.loads(probe.stdout)["streams"]
    video = next((s for s in streams if s["codec_type"] == "video"
                  and not s.get("disposition", {}).get("attached_pic")), None)
    audio = next((s for s in streams if s["codec_type"] == "audio"), None)
    if video is None:
        return ["Missing video track"]
    errors = []
    size = (video["width"], video["height"])
    seconds = float(video["duration"])
    frames = int(video["nb_read_packets"])
    if seconds <= 0 or frames < 2:
        return ["No measurable video"]
    measured = frames / seconds
    nominal = float(Fraction(video["avg_frame_rate"]))
    print(f"{size[0]}x{size[1]} · {seconds:.3f}s · {measured:.2f} packets/s · {nominal:.2f} fps")
    if dimensions and sorted(size) != sorted(dimensions):
        errors.append("Unexpected dimensions")
    if abs(measured - fps) > max(1.0 / seconds, fps * .03) or abs(nominal - fps) > fps * .03:
        errors.append("Unexpected frame rate")
    if duration is not None and abs(duration - seconds) > max(.15, .01 * duration):
        errors.append("Unexpected playback duration")
    if muted:
        if audio is not None:
            errors.append("Expected a muted clip without an audio track")
        return errors
    if audio is None:
        return errors + ["Missing audio track"]
    start = float(audio["start_time"]) - float(video["start_time"])
    end = start + float(audio["duration"]) - seconds
    print(f"Audio start/end offsets · {start:.3f}s / {end:.3f}s")
    if max(abs(start), abs(end)) > .15:
        errors.append("Audio/video track boundaries differ by over 150 ms")
    levels = subprocess.run([
        "ffmpeg", "-nostdin", "-hide_banner", "-nostats", "-i", source, "-map", "0:a:0",
        "-af", "volumedetect", "-f", "null", "-"
    ], capture_output=True, text=True, check=True).stderr
    peak = re.search(r"max_volume:\s*([-\.0-9]+) dB", levels)
    if not peak or float(peak[1]) <= -90:
        errors.append("No measurable microphone signal")
    else:
        print(f"Peak · {peak[1]} dBFS")
    return errors


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path)
    parser.add_argument("--fps", type=float, required=True, help="Playback rate, e.g. 30 for a retimed slow-motion clip")
    parser.add_argument("--size", type=int, nargs=2, help="Expected width and height in either orientation")
    parser.add_argument("--duration", type=float, help="Expected playback length in seconds")
    parser.add_argument("--muted", action="store_true", help="Expect explicit silent capture")
    args = parser.parse_args()
    issues = inspect(args.path, args.fps, args.size, args.duration, args.muted)
    for issue in issues:
        print(issue, file=sys.stderr)
    sys.exit(1 if issues else 0)
