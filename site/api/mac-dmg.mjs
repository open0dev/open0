// SPDX-License-Identifier: Apache-2.0
// Sends /download/mac to the DMG of the newest Mac release, so the site never
// needs a version bump. Windows releases (windows-v*) and pre-releases are skipped.
const REPO = "open0dev/open0";
const FALLBACK = `https://github.com/${REPO}/releases/latest`;
const DMG = /^Open0-\d+(\.\d+)*\.dmg$/;

export async function GET() {
  let url = FALLBACK;
  try {
    const r = await fetch(`https://api.github.com/repos/${REPO}/releases?per_page=30`, {
      headers: { Accept: "application/vnd.github+json", "User-Agent": "open0-site" },
    });
    if (r.ok) {
      for (const rel of await r.json()) {
        if (rel.draft || rel.prerelease || !/^v\d/.test(rel.tag_name)) continue;
        const asset = (rel.assets || []).find((a) => DMG.test(a.name));
        if (asset) { url = asset.browser_download_url; break; }
      }
    }
  } catch {}
  return new Response(null, {
    status: 302,
    headers: {
      Location: url,
      // The CDN keeps the answer 5 minutes, so GitHub's rate limit is never near.
      "Cache-Control": url === FALLBACK ? "no-store" : "public, s-maxage=300, stale-while-revalidate=3600",
    },
  });
}
