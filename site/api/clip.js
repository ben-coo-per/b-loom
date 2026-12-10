// Share page: /<id> renders a player for the clip stored in R2 under that ID.
// The clip's meta.json is the only lookup; there is no database and no listing.

const R2 = (process.env.R2_PUBLIC_URL || '').replace(/\/+$/, '');
const ID = /^[0-9A-Za-z]{10}$/;

const esc = (s) =>
  String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);

const STYLE = `
  :root { color-scheme: light dark; }
  body { margin: 0; padding: 48px 24px; font: 15px/1.4 -apple-system, system-ui, sans-serif; }
  main { max-width: 960px; margin: 0 auto; }
  video { display: block; width: 100%; height: auto; background: #000; }
  h1 { margin: 20px 0 4px; font-size: 17px; font-weight: 600; }
  p { margin: 0; opacity: 0.6; }
`;

function notFound(res) {
  res.statusCode = 404;
  res.setHeader('Content-Type', 'text/html; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.setHeader('X-Robots-Tag', 'noindex');
  res.end(`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Not found</title>
<style>${STYLE}</style>
</head>
<body>
<main><h1>Not found</h1></main>
</body>
</html>
`);
}

// The date is shown as written at upload time, in the uploader's time zone.
function formatDate(created) {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(created || '');
  if (!m) return '';
  const months = ['January', 'February', 'March', 'April', 'May', 'June', 'July',
    'August', 'September', 'October', 'November', 'December'];
  return `${months[Number(m[2]) - 1]} ${Number(m[3])}, ${m[1]}`;
}

module.exports = async (req, res) => {
  const id = req.query.id;
  // The page's own address, so no domain is written into the source.
  const host = String(req.headers['x-forwarded-host'] || req.headers.host || '').split(',')[0].trim();
  const SITE = `https://${host}`;
  if (typeof id !== 'string' || !ID.test(id) || !R2) return notFound(res);

  let meta;
  try {
    const r = await fetch(`${R2}/${id}/meta.json`, { cache: 'no-store' });
    if (!r.ok) return notFound(res);
    meta = await r.json();
  } catch {
    return notFound(res);
  }

  // An expired clip stops resolving on time, even if the uploader has not
  // deleted its files yet.
  if (meta.expires && Date.parse(meta.expires) <= Date.now()) return notFound(res);

  const title = esc(meta.title || 'Clip');
  const date = esc(formatDate(meta.created));
  const width = Number(meta.width) || 1920;
  const height = Number(meta.height) || 1080;
  const video = `${R2}/${id}/video.mp4`;
  const thumb = `${R2}/${id}/thumb.jpg`;
  const thumbWidth = Math.min(width, 1280);
  const thumbHeight = 2 * Math.round((height * thumbWidth) / width / 2);

  res.statusCode = 200;
  res.setHeader('Content-Type', 'text/html; charset=utf-8');
  res.setHeader('Cache-Control', 'public, max-age=0, s-maxage=60');
  res.setHeader('X-Robots-Tag', 'noindex');
  res.end(`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>${title}</title>
<meta property="og:type" content="video.other">
<meta property="og:site_name" content="${esc(host)}">
<meta property="og:title" content="${title}">
<meta property="og:url" content="${esc(SITE)}/${id}">
<meta property="og:image" content="${thumb}">
<meta property="og:image:width" content="${thumbWidth}">
<meta property="og:image:height" content="${thumbHeight}">
<meta property="og:video" content="${video}">
<meta property="og:video:type" content="video/mp4">
<meta property="og:video:width" content="${width}">
<meta property="og:video:height" content="${height}">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="${title}">
<meta name="twitter:image" content="${thumb}">
<style>${STYLE}</style>
</head>
<body>
<main>
<video controls playsinline preload="metadata" width="${width}" height="${height}" poster="${thumb}" src="${video}"></video>
<h1>${title}</h1>
<p>${date}</p>
</main>
</body>
</html>
`);
};
