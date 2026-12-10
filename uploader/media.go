package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"strings"
)

type mediaInfo struct {
	Duration float64
	Width    int
	Height   int
	Codec    string
	Audio    int   // number of audio streams
	Bitrate  int64 // of the whole file, bits per second
}

// compressAbove is the bitrate past which a file is re-encoded before upload.
// Screen recordings come out of the recorder at around 15 Mbit/s; re-encoding
// brings them down by roughly ten times.
const compressAbove = 4_000_000

func (m mediaInfo) compress() bool { return m.Bitrate > compressAbove }

// tool finds ffmpeg or ffprobe. launchd starts agents with a bare PATH, so
// the Homebrew locations are checked explicitly.
func tool(name string) (string, error) {
	if p, err := exec.LookPath(name); err == nil {
		return p, nil
	}
	for _, dir := range []string{"/opt/homebrew/bin", "/usr/local/bin"} {
		if p, err := exec.LookPath(dir + "/" + name); err == nil {
			return p, nil
		}
	}
	return "", fmt.Errorf("%s not found; install it with: brew install ffmpeg", name)
}

// probe reads the video stream's size and the duration. It fails on an mp4
// that is still being written, because the index is written last.
func probe(path string) (mediaInfo, error) {
	bin, err := tool("ffprobe")
	if err != nil {
		return mediaInfo{}, err
	}
	var stderr bytes.Buffer
	cmd := exec.Command(bin, "-v", "error",
		"-show_entries", "stream=codec_type,width,height,codec_name:format=duration,bit_rate", "-of", "json", path)
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return mediaInfo{}, fmt.Errorf("ffprobe %s: %s", path, strings.TrimSpace(stderr.String()))
	}
	var r struct {
		Streams []struct {
			Type   string `json:"codec_type"`
			Width  int    `json:"width"`
			Height int    `json:"height"`
			Codec  string `json:"codec_name"`
		} `json:"streams"`
		Format struct {
			Duration string `json:"duration"`
			Bitrate  string `json:"bit_rate"`
		} `json:"format"`
	}
	if err := json.Unmarshal(out, &r); err != nil {
		return mediaInfo{}, err
	}
	var info mediaInfo
	for _, st := range r.Streams {
		switch {
		case st.Type == "audio":
			info.Audio++
		case st.Type == "video" && info.Width == 0:
			info.Width, info.Height, info.Codec = st.Width, st.Height, st.Codec
		}
	}
	if info.Width == 0 {
		return mediaInfo{}, fmt.Errorf("%s: no video stream", path)
	}
	info.Duration, _ = strconv.ParseFloat(r.Format.Duration, 64)
	info.Bitrate, _ = strconv.ParseInt(r.Format.Bitrate, 10, 64)
	return info, nil
}

// thumbnail returns a JPEG of the frame one second in (the first frame of a
// shorter clip), at most 1280 pixels wide.
func thumbnail(path string, duration float64) ([]byte, error) {
	bin, err := tool("ffmpeg")
	if err != nil {
		return nil, err
	}
	at := "1"
	if duration <= 1 {
		at = "0"
	}
	var stderr bytes.Buffer
	cmd := exec.Command(bin, "-v", "error", "-ss", at, "-i", path, "-frames:v", "1",
		"-vf", "scale='min(1280,iw)':-2", "-q:v", "3", "-f", "image2", "-c:v", "mjpeg", "pipe:1")
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil || len(out) == 0 {
		return nil, fmt.Errorf("ffmpeg thumbnail for %s: %s", path, strings.TrimSpace(stderr.String()))
	}
	return out, nil
}

// prepare writes path as a temporary mp4 with its index at the front, and
// returns the temporary file's path. Video is re-encoded if the file is over
// compressAbove and copied otherwise. One audio stream is copied as it is;
// several (system audio and microphone recorded as separate tracks) are
// mixed into one, because browsers only play the first.
func prepare(path string, info mediaInfo) (string, error) {
	bin, err := tool("ffmpeg")
	if err != nil {
		return "", err
	}
	tmp, err := os.CreateTemp("", "b-loom-*.mp4")
	if err != nil {
		return "", err
	}
	tmp.Close()
	args := []string{"-v", "error", "-y", "-i", path}
	if info.Audio > 1 {
		var inputs strings.Builder
		for i := 0; i < info.Audio; i++ {
			fmt.Fprintf(&inputs, "[0:a:%d]", i)
		}
		mix := fmt.Sprintf("%samix=inputs=%d:duration=longest:normalize=0[a]", inputs.String(), info.Audio)
		args = append(args, "-filter_complex", mix, "-map", "0:v:0", "-map", "[a]",
			"-c:a", "aac", "-b:a", "160k")
	} else {
		args = append(args, "-map", "0:v:0", "-map", "0:a?", "-c:a", "copy")
	}
	if info.compress() {
		args = append(args, "-c:v", "libx264", "-preset", "veryfast", "-crf", "26", "-pix_fmt", "yuv420p")
	} else {
		args = append(args, "-c:v", "copy")
	}
	if info.Codec == "hevc" && !info.compress() {
		args = append(args, "-tag:v", "hvc1") // Safari only plays HEVC tagged this way
	}
	args = append(args, "-movflags", "+faststart", "-f", "mp4", tmp.Name())
	var stderr bytes.Buffer
	cmd := exec.Command(bin, args...)
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		os.Remove(tmp.Name())
		return "", fmt.Errorf("ffmpeg %s: %s", path, strings.TrimSpace(stderr.String()))
	}
	return tmp.Name(), nil
}
