package main

import (
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	pollEvery   = 2 * time.Second
	stableFor   = 5 * time.Second  // size and mtime must hold this long
	retryAfter  = 30 * time.Second // after a failed attempt
	maxAttempts = 10
	sweepEvery  = time.Minute // how often expired clips are looked for
	watchPrefix = "b-loom "   // the recorder names its files "b-loom <date>.mp4"
)

// seen is what the watcher remembers about a file between polls.
type seen struct {
	size     int64
	mtime    time.Time
	since    time.Time // when this size and mtime were first observed
	attempts int
	nextTry  time.Time
}

// cmdWatch polls the folder for the recorder's files. One is uploaded once its size and mtime have
// stopped changing and ffprobe can read it; files already in the log (same
// path, size and mtime) are skipped, so restarts do not upload twice and a
// removed or expired clip is not uploaded again. It also deletes expired clips.
func cmdWatch() error {
	if err := os.MkdirAll(watchDir, 0o755); err != nil {
		return err
	}
	if _, err := os.ReadDir(watchDir); err != nil {
		notify("b-loom cannot read "+watchDir, "Grant Full Disk Access to the b-loom binary.")
		return err
	}
	c, err := client()
	if err != nil {
		notify("b-loom is not set up", "R2 credentials are missing from the Keychain.")
		return err
	}
	log.Printf("watching %s", watchDir)

	files := map[string]*seen{}
	var swept time.Time
	for ; ; time.Sleep(pollEvery) {
		if time.Since(swept) >= sweepEvery {
			sweep(c)
			swept = time.Now()
		}
		dir, err := os.ReadDir(watchDir)
		if err != nil {
			log.Printf("read %s: %v", watchDir, err)
			continue
		}
		done := uploaded()
		present := map[string]bool{}
		now := time.Now()
		for _, d := range dir {
			name := d.Name()
			// Only the recorder's own files. The folder is Downloads, and a
			// video that merely landed there must never be published.
			if d.IsDir() || !strings.HasPrefix(name, watchPrefix) || !strings.EqualFold(filepath.Ext(name), ".mp4") {
				continue
			}
			st, err := d.Info()
			if err != nil || st.Size() == 0 {
				continue
			}
			path := filepath.Join(watchDir, name)
			present[path] = true
			if done[fileKey(path, st.Size(), st.ModTime())] {
				continue
			}
			s := files[path]
			if s == nil || s.size != st.Size() || !s.mtime.Equal(st.ModTime()) {
				files[path] = &seen{size: st.Size(), mtime: st.ModTime(), since: now}
				continue
			}
			if now.Sub(s.since) < stableFor || s.attempts >= maxAttempts || now.Before(s.nextTry) {
				continue
			}
			// An mp4 whose index is not written yet is still being exported:
			// wait without counting it as a failed attempt.
			if _, err := probe(path); err != nil {
				s.nextTry = now.Add(pollEvery * 2)
				continue
			}
			log.Printf("uploading %s (%d bytes)", name, st.Size())
			e, err := upload(c, path, defaultLifetime, nil)
			if err != nil {
				s.attempts++
				s.nextTry = time.Now().Add(retryAfter)
				log.Printf("upload %s failed (attempt %d): %v", name, s.attempts, err)
				if s.attempts == 1 || s.attempts == maxAttempts {
					notify("b-loom upload failed", name+": "+err.Error())
				}
				continue
			}
			delete(files, path)
			log.Printf("uploaded %s -> %s", name, e.Link)
			if err := copyToClipboard(e.Link); err != nil {
				log.Printf("clipboard: %v", err)
			}
			notify("b-loom link copied", e.Link)
		}
		for path := range files {
			if !present[path] {
				delete(files, path)
			}
		}
	}
}

func fileKey(path string, size int64, mtime time.Time) string {
	return path + "\x00" + mtime.UTC().Format(time.RFC3339Nano) + "\x00" + strconv.FormatInt(size, 10)
}

func uploaded() map[string]bool {
	entries, err := readLog()
	if err != nil {
		log.Printf("read log: %v", err)
	}
	m := make(map[string]bool, len(entries))
	for _, e := range entries {
		m[fileKey(e.Path, e.Size, e.ModTime)] = true
	}
	return m
}

func copyToClipboard(s string) error {
	cmd := exec.Command("/usr/bin/pbcopy")
	cmd.Stdin = strings.NewReader(s)
	return cmd.Run()
}

func notify(title, body string) {
	q := func(s string) string {
		return `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(s) + `"`
	}
	script := "display notification " + q(body) + " with title " + q(title)
	if err := exec.Command("/usr/bin/osascript", "-e", script).Run(); err != nil {
		log.Printf("notification: %v", err)
	}
}
