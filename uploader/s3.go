package main

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

// A minimal S3 client for R2: SigV4 with an unsigned payload (the transport is
// HTTPS), path-style addressing, and only the calls the uploader needs.

const partSize = 16 << 20 // every part but the last must be the same size on R2

type s3Client struct {
	endpoint  string // https://<account>.r2.cloudflarestorage.com
	bucket    string
	accessKey string
	secretKey string
	http      *http.Client
}

func newS3(endpoint, bucket, accessKey, secretKey string) *s3Client {
	return &s3Client{
		endpoint:  strings.TrimRight(endpoint, "/"),
		bucket:    bucket,
		accessKey: accessKey,
		secretKey: secretKey,
		http:      &http.Client{Timeout: 10 * time.Minute},
	}
}

func hmacSHA256(key []byte, data string) []byte {
	h := hmac.New(sha256.New, key)
	h.Write([]byte(data))
	return h.Sum(nil)
}

func sha256Hex(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

// uriEncode encodes per SigV4: everything except unreserved characters.
func uriEncode(s string, keepSlash bool) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c >= 'A' && c <= 'Z', c >= 'a' && c <= 'z', c >= '0' && c <= '9',
			c == '-', c == '_', c == '.', c == '~':
			b.WriteByte(c)
		case c == '/' && keepSlash:
			b.WriteByte(c)
		default:
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return b.String()
}

func canonicalQuery(q url.Values) string {
	keys := make([]string, 0, len(q))
	for k := range q {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, uriEncode(k, false)+"="+uriEncode(q.Get(k), false))
	}
	return strings.Join(parts, "&")
}

// do signs and sends one request. body may be nil; size is its length.
func (c *s3Client) do(method, key string, q url.Values, headers map[string]string, body io.Reader, size int64) (*http.Response, error) {
	u, err := url.Parse(c.endpoint)
	if err != nil {
		return nil, err
	}
	path := "/" + c.bucket + "/" + key
	query := canonicalQuery(q)
	full := c.endpoint + uriEncode(path, true)
	if query != "" {
		full += "?" + query
	}
	req, err := http.NewRequest(method, full, body)
	if err != nil {
		return nil, err
	}
	req.ContentLength = size
	if body == nil {
		req.Body = http.NoBody
	}

	const payload = "UNSIGNED-PAYLOAD"
	now := time.Now().UTC()
	amzDate := now.Format("20060102T150405Z")
	day := now.Format("20060102")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	req.Header.Set("x-amz-date", amzDate)
	req.Header.Set("x-amz-content-sha256", payload)

	const signed = "host;x-amz-content-sha256;x-amz-date"
	canonical := strings.Join([]string{
		method,
		uriEncode(path, true),
		query,
		"host:" + u.Host + "\nx-amz-content-sha256:" + payload + "\nx-amz-date:" + amzDate + "\n",
		signed,
		payload,
	}, "\n")
	scope := day + "/auto/s3/aws4_request"
	toSign := "AWS4-HMAC-SHA256\n" + amzDate + "\n" + scope + "\n" + sha256Hex(canonical)
	k := hmacSHA256([]byte("AWS4"+c.secretKey), day)
	k = hmacSHA256(k, "auto")
	k = hmacSHA256(k, "s3")
	k = hmacSHA256(k, "aws4_request")
	sig := hex.EncodeToString(hmacSHA256(k, toSign))
	req.Header.Set("Authorization", fmt.Sprintf(
		"AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s",
		c.accessKey, scope, signed, sig))

	resp, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode/100 != 2 {
		defer resp.Body.Close()
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
		return nil, fmt.Errorf("%s %s: %s: %s", method, key, resp.Status, strings.TrimSpace(string(msg)))
	}
	return resp, nil
}

func (c *s3Client) call(method, key string, q url.Values, headers map[string]string, body []byte) ([]byte, error) {
	var r io.Reader
	if body != nil {
		r = bytes.NewReader(body)
	}
	resp, err := c.do(method, key, q, headers, r, int64(len(body)))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	return io.ReadAll(resp.Body)
}

func (c *s3Client) put(key, contentType, cacheControl string, body []byte) error {
	_, err := c.call("PUT", key, nil, map[string]string{
		"Content-Type":  contentType,
		"Cache-Control": cacheControl,
	}, body)
	return err
}

func (c *s3Client) get(key string) ([]byte, error) {
	return c.call("GET", key, nil, nil, nil)
}

func (c *s3Client) delete(key string) error {
	_, err := c.call("DELETE", key, nil, nil, nil)
	return err
}

// putFile uploads a file with a multipart upload, four parts at a time.
// progress, if set, is called with the bytes sent so far.
func (c *s3Client) putFile(key, contentType, cacheControl string, f *os.File, size int64, progress func(sent int64)) error {
	out, err := c.call("POST", key, url.Values{"uploads": {""}}, map[string]string{
		"Content-Type":  contentType,
		"Cache-Control": cacheControl,
	}, nil)
	if err != nil {
		return err
	}
	var created struct {
		UploadID string `xml:"UploadId"`
	}
	if err := xml.Unmarshal(out, &created); err != nil || created.UploadID == "" {
		return fmt.Errorf("create multipart upload: unexpected response %q", out)
	}
	id := created.UploadID

	n := int((size + partSize - 1) / partSize)
	if n == 0 {
		n = 1
	}
	etags := make([]string, n)
	var (
		wg       sync.WaitGroup
		mu       sync.Mutex
		firstErr error
		sent     int64
	)
	jobs := make(chan int)
	for w := 0; w < 4; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range jobs {
				mu.Lock()
				failed := firstErr != nil
				mu.Unlock()
				if failed {
					continue
				}
				off := int64(i) * partSize
				length := min(partSize, size-off)
				etag, err := c.putPart(key, id, i+1, f, off, length)
				mu.Lock()
				if err != nil && firstErr == nil {
					firstErr = err
				}
				etags[i] = etag
				sent += length
				if progress != nil && err == nil {
					progress(sent)
				}
				mu.Unlock()
			}
		}()
	}
	for i := 0; i < n; i++ {
		jobs <- i
	}
	close(jobs)
	wg.Wait()

	if firstErr != nil {
		c.call("DELETE", key, url.Values{"uploadId": {id}}, nil, nil) // abort; best effort
		return firstErr
	}

	var b strings.Builder
	b.WriteString("<CompleteMultipartUpload>")
	for i, e := range etags {
		fmt.Fprintf(&b, "<Part><PartNumber>%d</PartNumber><ETag>%s</ETag></Part>", i+1, e)
	}
	b.WriteString("</CompleteMultipartUpload>")
	out, err = c.call("POST", key, url.Values{"uploadId": {id}}, nil, []byte(b.String()))
	if err != nil {
		c.call("DELETE", key, url.Values{"uploadId": {id}}, nil, nil)
		return err
	}
	// S3 can answer 200 with an error document in the body.
	if bytes.Contains(out, []byte("<Error>")) {
		return fmt.Errorf("complete multipart upload: %s", out)
	}
	return nil
}

func (c *s3Client) putPart(key, uploadID string, num int, f *os.File, off, length int64) (string, error) {
	q := url.Values{"partNumber": {fmt.Sprint(num)}, "uploadId": {uploadID}}
	var lastErr error
	for attempt := 0; attempt < 4; attempt++ {
		if attempt > 0 {
			time.Sleep(time.Duration(attempt*2) * time.Second)
		}
		resp, err := c.do("PUT", key, q, nil, io.NewSectionReader(f, off, length), length)
		if err != nil {
			lastErr = err
			continue
		}
		io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
		etag := resp.Header.Get("ETag")
		if etag == "" {
			lastErr = fmt.Errorf("part %d: no ETag in response", num)
			continue
		}
		return etag, nil
	}
	return "", fmt.Errorf("part %d: %w", num, lastErr)
}
