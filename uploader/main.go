// b-loom uploads screen recordings to R2 and hands back a share link.
//
//	b-loom [--expires 30d|never] <file>   upload one file and print its link
//	b-loom watch                          upload every new "b-loom ….mp4" in Downloads, delete expired clips
//	b-loom ls                             list uploads
//	b-loom rm <id>                        delete a clip from R2
//	b-loom expire <id> <30d|never>        change when a clip expires, counted from now
package main

import (
	"bufio"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"text/tabwriter"
	"time"
)

// Settings come from the environment, then from the .env file that
// install.sh puts in ~/.config/b-loom. The first three have no default: they
// name one person's bucket and domain, so they are kept out of the source.
var (
	endpoint  = env("BLOOM_ENDPOINT", "") // https://<account>.r2.cloudflarestorage.com
	bucket    = env("BLOOM_BUCKET", "")
	shareBase = strings.TrimRight(env("BLOOM_SHARE_BASE", ""), "/") // https://<share page host>
	watchDir  = env("BLOOM_WATCH_DIR", filepath.Join(home(), "Downloads"))
	dataDir   = env("BLOOM_DATA_DIR", filepath.Join(home(), "Library", "Application Support", "b-loom"))
)

const (
	keychainService = "clip-r2" // named before the tool was renamed; kept so the stored credentials still resolve
	immutable       = "public, max-age=31536000, immutable"
	idAlphabet      = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
	idLength        = 10

	// defaultLifetime applies to watched uploads and to one-off uploads
	// without --expires.
	defaultLifetime = 30 * 24 * time.Hour
)

var envFile = sync.OnceValue(readEnvFile)

func env(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	if v := envFile()[name]; v != "" {
		return v
	}
	return fallback
}

// readEnvFile parses KEY=value lines; blank lines and # comments are skipped.
func readEnvFile() map[string]string {
	path := os.Getenv("BLOOM_ENV_FILE")
	if path == "" {
		path = filepath.Join(home(), ".config", "b-loom", ".env")
	}
	vars := map[string]string{}
	data, err := os.ReadFile(path)
	if err != nil {
		return vars
	}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		key, value, ok := strings.Cut(line, "=")
		if !ok || strings.HasPrefix(line, "#") {
			continue
		}
		vars[strings.TrimSpace(key)] = strings.Trim(strings.TrimSpace(value), `"'`)
	}
	return vars
}

func home() string {
	h, err := os.UserHomeDir()
	if err != nil {
		log.Fatal(err)
	}
	return h
}

// entry is one line of the upload log.
type entry struct {
	ID      string    `json:"id"`
	File    string    `json:"file"` // original filename
	Path    string    `json:"path"` // where it was uploaded from
	Size    int64     `json:"size"`
	ModTime time.Time `json:"mtime"`
	Date    time.Time `json:"date"` // when it was uploaded
	Link    string    `json:"link"`
	// Expires is when the clip is deleted; nil means never.
	Expires *time.Time `json:"expires,omitempty"`
	// Removed marks a clip deleted from R2. The line stays in the log so the
	// watcher does not upload the same local file again.
	Removed *time.Time `json:"removed,omitempty"`
}

// parseLifetime reads "30d", "12h", "2w" or "never" (zero).
func parseLifetime(s string) (time.Duration, error) {
	if s == "never" {
		return 0, nil
	}
	units := map[byte]time.Duration{'h': time.Hour, 'd': 24 * time.Hour, 'w': 7 * 24 * time.Hour}
	if len(s) >= 2 {
		if unit, ok := units[s[len(s)-1]]; ok {
			if n, err := strconv.Atoi(s[:len(s)-1]); err == nil && n > 0 {
				return time.Duration(n) * unit, nil
			}
		}
	}
	return 0, fmt.Errorf("invalid lifetime %q: use a number with h, d or w (for example 30d), or never", s)
}

// expiry turns a lifetime into a point in time; zero means never.
func expiry(from time.Time, lifetime time.Duration) *time.Time {
	if lifetime == 0 {
		return nil
	}
	t := from.Add(lifetime).Truncate(time.Second)
	return &t
}

func logPath() string { return filepath.Join(dataDir, "uploads.jsonl") }

func thumbPath(id string) string { return filepath.Join(dataDir, "thumbs", id+".jpg") }

func readLog() ([]entry, error) {
	f, err := os.Open(logPath())
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var entries []entry
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for sc.Scan() {
		if strings.TrimSpace(sc.Text()) == "" {
			continue
		}
		var e entry
		if err := json.Unmarshal(sc.Bytes(), &e); err != nil {
			return nil, fmt.Errorf("%s: %w", logPath(), err)
		}
		entries = append(entries, e)
	}
	return entries, sc.Err()
}

func writeLog(entries []entry) error {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return err
	}
	var b strings.Builder
	for _, e := range entries {
		line, _ := json.Marshal(e)
		b.Write(line)
		b.WriteByte('\n')
	}
	tmp := logPath() + ".tmp"
	if err := os.WriteFile(tmp, []byte(b.String()), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, logPath())
}

func keychain(account string) (string, error) {
	out, err := exec.Command("/usr/bin/security", "find-generic-password",
		"-s", keychainService, "-a", account, "-w").Output()
	if err != nil {
		return "", fmt.Errorf("no Keychain item %q for service %q; add it with:\n  security add-generic-password -U -s %s -a %s -w",
			account, keychainService, keychainService, account)
	}
	return strings.TrimSpace(string(out)), nil
}

func client() (*s3Client, error) {
	if endpoint == "" || bucket == "" || shareBase == "" {
		return nil, errors.New("BLOOM_ENDPOINT, BLOOM_BUCKET and BLOOM_SHARE_BASE must be set in ~/.config/b-loom/.env (see .env.example)")
	}
	ak, err := keychain("access_key_id")
	if err != nil {
		return nil, err
	}
	sk, err := keychain("secret_access_key")
	if err != nil {
		return nil, err
	}
	return newS3(endpoint, bucket, ak, sk), nil
}

func newID() string {
	// Rejection sampling keeps the 62 characters equally likely.
	id := make([]byte, 0, idLength)
	buf := make([]byte, 1)
	for len(id) < idLength {
		if _, err := rand.Read(buf); err != nil {
			log.Fatal(err)
		}
		if buf[0] < 248 { // 248 = 4 * 62
			id = append(id, idAlphabet[buf[0]%62])
		}
	}
	return string(id)
}

// upload sends one recording and returns its log entry. The page looks for
// meta.json, so that goes last: a link never resolves to a half-uploaded clip.
func upload(c *s3Client, path string, lifetime time.Duration, progress func(sent, total int64)) (entry, error) {
	path, err := filepath.Abs(path)
	if err != nil {
		return entry{}, err
	}
	f, err := os.Open(path)
	if err != nil {
		return entry{}, err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return entry{}, err
	}
	if st.IsDir() || st.Size() == 0 {
		return entry{}, fmt.Errorf("%s: not a non-empty file", path)
	}

	info, err := probe(path)
	if err != nil {
		return entry{}, err
	}
	thumb, err := thumbnail(path, info.Duration)
	if err != nil {
		return entry{}, err
	}

	// Only a small mp4 with at most one audio track is uploaded as it is.
	// Anything else is compressed, mixed or repackaged first, and that copy
	// is uploaded.
	src, size := f, st.Size()
	if !strings.EqualFold(filepath.Ext(path), ".mp4") || info.Audio > 1 || info.compress() {
		tmp, err := prepare(path, info)
		if err != nil {
			return entry{}, err
		}
		defer os.Remove(tmp)
		mp4, err := os.Open(tmp)
		if err != nil {
			return entry{}, err
		}
		defer mp4.Close()
		mst, err := mp4.Stat()
		if err != nil {
			return entry{}, err
		}
		src, size = mp4, mst.Size()
	}

	id := newID()
	now := time.Now()
	name := filepath.Base(path)
	var p func(int64)
	if progress != nil {
		p = func(sent int64) { progress(sent, size) }
	}
	if err := c.putFile(id+"/video.mp4", "video/mp4", immutable, src, size, p); err != nil {
		return entry{}, err
	}
	if err := c.put(id+"/thumb.jpg", "image/jpeg", immutable, thumb); err != nil {
		return entry{}, err
	}
	expires := expiry(now, lifetime)
	fields := map[string]any{
		"title":    strings.TrimSuffix(name, filepath.Ext(name)),
		"created":  now.Format(time.RFC3339),
		"duration": info.Duration,
		"width":    info.Width,
		"height":   info.Height,
	}
	if expires != nil {
		fields["expires"] = expires.UTC().Format(time.RFC3339)
	}
	meta, _ := json.Marshal(fields)
	if err := c.put(id+"/meta.json", "application/json", "no-cache", meta); err != nil {
		return entry{}, err
	}

	// A local copy of the thumbnail, for the app's library window.
	if err := os.MkdirAll(filepath.Dir(thumbPath(id)), 0o700); err == nil {
		os.WriteFile(thumbPath(id), thumb, 0o600)
	}

	e := entry{
		ID: id, File: name, Path: path, Size: st.Size(), ModTime: st.ModTime(),
		Date: now, Link: shareBase + "/" + id, Expires: expires,
	}
	entries, err := readLog()
	if err != nil {
		return e, fmt.Errorf("uploaded as %s, but the log could not be read: %w", e.Link, err)
	}
	if err := writeLog(append(entries, e)); err != nil {
		return e, fmt.Errorf("uploaded as %s, but the log could not be written: %w", e.Link, err)
	}
	return e, nil
}

func cmdUpload(path string, lifetime time.Duration) error {
	c, err := client()
	if err != nil {
		return err
	}
	tty := false
	if st, err := os.Stderr.Stat(); err == nil {
		tty = st.Mode()&os.ModeCharDevice != 0
	}
	var progress func(sent, total int64)
	if tty {
		progress = func(sent, total int64) {
			fmt.Fprintf(os.Stderr, "\ruploading %3d%%", sent*100/total)
		}
	}
	e, err := upload(c, path, lifetime, progress)
	if tty {
		fmt.Fprint(os.Stderr, "\r              \r")
	}
	if err != nil {
		return err
	}
	fmt.Println(e.Link)
	return nil
}

func cmdLs(asJSON bool) error {
	entries, err := readLog()
	if err != nil {
		return err
	}
	if asJSON {
		type row struct {
			ID      string `json:"id"`
			Title   string `json:"title"`
			Date    int64  `json:"date"`    // Unix seconds
			Expires *int64 `json:"expires"` // Unix seconds; null means never
			Link    string `json:"link"`
			Thumb   string `json:"thumb"`
		}
		rows := []row{}
		for _, e := range entries {
			if e.Removed != nil {
				continue
			}
			var expires *int64
			if e.Expires != nil {
				t := e.Expires.Unix()
				expires = &t
			}
			rows = append(rows, row{e.ID, strings.TrimSuffix(e.File, filepath.Ext(e.File)),
				e.Date.Unix(), expires, e.Link, thumbPath(e.ID)})
		}
		return json.NewEncoder(os.Stdout).Encode(rows)
	}
	w := tabwriter.NewWriter(os.Stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(w, "ID\tDATE\tEXPIRES\tFILE\tLINK")
	for _, e := range entries {
		if e.Removed != nil {
			continue
		}
		expires := "never"
		if e.Expires != nil {
			expires = e.Expires.Local().Format("2006-01-02")
		}
		fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\n", e.ID, e.Date.Local().Format("2006-01-02 15:04"), expires, e.File, e.Link)
	}
	return w.Flush()
}

// find returns the index of a clip that is still in R2.
func find(entries []entry, id string) (int, error) {
	for i, e := range entries {
		if e.ID == id && e.Removed == nil {
			return i, nil
		}
	}
	return 0, fmt.Errorf("no clip with ID %s in the log", id)
}

// removeClip deletes a clip's objects. meta.json goes first: the page stops
// resolving before the video is gone.
func removeClip(c *s3Client, id string) error {
	for _, name := range []string{"meta.json", "thumb.jpg", "video.mp4"} {
		if err := c.delete(id + "/" + name); err != nil {
			return err
		}
	}
	os.Remove(thumbPath(id))
	return nil
}

func cmdRm(id string) error {
	entries, err := readLog()
	if err != nil {
		return err
	}
	i, err := find(entries, id)
	if err != nil {
		return err
	}
	c, err := client()
	if err != nil {
		return err
	}
	if err := removeClip(c, id); err != nil {
		return err
	}
	now := time.Now()
	entries[i].Removed = &now
	if err := writeLog(entries); err != nil {
		return err
	}
	fmt.Println("removed", id)
	return nil
}

func cmdExpire(id, when string) error {
	lifetime, err := parseLifetime(when)
	if err != nil {
		return err
	}
	entries, err := readLog()
	if err != nil {
		return err
	}
	i, err := find(entries, id)
	if err != nil {
		return err
	}
	c, err := client()
	if err != nil {
		return err
	}
	raw, err := c.get(id + "/meta.json")
	if err != nil {
		return err
	}
	var fields map[string]any
	if err := json.Unmarshal(raw, &fields); err != nil {
		return fmt.Errorf("%s/meta.json: %w", id, err)
	}
	expires := expiry(time.Now(), lifetime)
	if expires == nil {
		delete(fields, "expires")
	} else {
		fields["expires"] = expires.UTC().Format(time.RFC3339)
	}
	meta, _ := json.Marshal(fields)
	if err := c.put(id+"/meta.json", "application/json", "no-cache", meta); err != nil {
		return err
	}
	entries[i].Expires = expires
	if err := writeLog(entries); err != nil {
		return err
	}
	if expires == nil {
		fmt.Println(id, "never expires")
	} else {
		fmt.Println(id, "expires", expires.Local().Format("2006-01-02 15:04"))
	}
	return nil
}

// sweep deletes every clip whose expiry has passed.
func sweep(c *s3Client) {
	entries, err := readLog()
	if err != nil {
		log.Printf("read log: %v", err)
		return
	}
	now := time.Now()
	changed := false
	for i, e := range entries {
		if e.Removed != nil || e.Expires == nil || e.Expires.After(now) {
			continue
		}
		if err := removeClip(c, e.ID); err != nil {
			log.Printf("expire %s: %v", e.ID, err)
			continue
		}
		entries[i].Removed = &now
		changed = true
		log.Printf("expired %s (%s)", e.ID, e.File)
	}
	if changed {
		if err := writeLog(entries); err != nil {
			log.Printf("write log: %v", err)
		}
	}
}

func usage() {
	fmt.Fprint(os.Stderr, `usage:
  b-loom [--expires 30d|never] <file>   upload a file and print its link (default: 30d)
  b-loom watch                          upload every new "b-loom ….mp4" in Downloads, delete expired clips
  b-loom ls                             list uploads
  b-loom rm <id>                        delete a clip
  b-loom expire <id> <30d|never>        change when a clip expires, counted from now
`)
	os.Exit(2)
}

func main() {
	log.SetFlags(log.LstdFlags)
	args := os.Args[1:]
	var err error
	lifetime := defaultLifetime
	for i := 0; i < len(args); i++ {
		if args[i] == "--expires" && i+1 < len(args) {
			if lifetime, err = parseLifetime(args[i+1]); err != nil {
				fmt.Fprintln(os.Stderr, "b-loom:", err)
				os.Exit(2)
			}
			args = append(args[:i:i], args[i+2:]...)
			if len(args) != 1 || args[0] == "watch" || args[0] == "ls" {
				usage() // --expires only goes with an upload
			}
			break
		}
	}
	switch {
	case len(args) == 1 && args[0] == "watch":
		err = cmdWatch()
	case len(args) == 1 && args[0] == "ls":
		err = cmdLs(false)
	case len(args) == 2 && args[0] == "ls" && args[1] == "--json":
		err = cmdLs(true)
	case len(args) == 2 && args[0] == "rm":
		err = cmdRm(args[1])
	case len(args) == 3 && args[0] == "expire":
		err = cmdExpire(args[1], args[2])
	case len(args) == 1 && !strings.HasPrefix(args[0], "-") && args[0] != "rm" && args[0] != "expire" && args[0] != "help":
		err = cmdUpload(args[0], lifetime)
	default:
		usage()
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "b-loom:", err)
		os.Exit(1)
	}
}
