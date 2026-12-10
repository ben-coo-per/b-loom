# b-loom

A self-hosted replacement for Loom share links. Record the screen, and a few
seconds later a link to the recording is on the clipboard. The video lives in
your own Cloudflare R2 bucket; there is no server to keep running and no
database.

## Parts

| Folder | What it is |
| --- | --- |
| `recorder/` | `b-loom.app`, a macOS recorder (Swift, ScreenCaptureKit): screen, system audio, microphone, webcam bubble, and a library window to manage uploaded clips. |
| `uploader/` | `b-loom`, a Go command with no dependencies. It uploads a recording and prints its link; a launchd agent runs `b-loom agent`, which deletes clips when they expire. |
| `site/` | The share page: one Vercel function that renders a player for `/<id>`. |

Each clip is three objects in the bucket: `<id>/video.mp4`, `<id>/thumb.jpg`
and `<id>/meta.json`. The ID is 10 random characters, and the bucket is not
listable, so one link does not lead to another.

## Setup

Requirements: macOS 15, Go, Swift, `ffmpeg`, a Cloudflare R2 bucket with its
public URL enabled, and a Vercel account.

1. Copy `.env.example` to `.env` and fill it in.
2. Create an R2 API token with Object Read & Write on that bucket only, and
   store it in the Keychain:

   ```sh
   security add-generic-password -s clip-r2 -a access_key_id -w
   security add-generic-password -s clip-r2 -a secret_access_key -w
   ```

3. Deploy `site/` to Vercel with the environment variable `R2_PUBLIC_URL` set
   to the bucket's public URL, and point your share domain at it.
4. Run `uploader/install.sh`, then `recorder/build.sh`.

Both scripts sign with a `Developer ID Application` identity so macOS keeps
the granted permissions across rebuilds; set `BLOOM_SIGN_IDENTITY` to use
another one (`-` for ad hoc).

## Use

Open b-loom and press Record, or ⇧⌘R. Stopping saves
`b-loom <date>.mp4` to `~/Downloads` and offers two choices: keep it as a
local file, or upload it and get the share link on the clipboard.

```
b-loom [--expires 30d|never] <file>   upload a file and print its link
b-loom ls                             list uploads
b-loom rm <id>                        delete a clip
b-loom expire <id> <30d|never>        change when a clip expires
```

Clips expire after 30 days unless told otherwise.
