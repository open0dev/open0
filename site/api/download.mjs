// SPDX-License-Identifier: Apache-2.0
// /download/mac and /download/windows send people to the newest stable release's
// file, so the site never needs a version bump. Drafts and pre-releases are skipped.
const REPO = "open0dev/open0";
const FALLBACK = `https://github.com/${REPO}/releases/latest`;
const KINDS = {
  mac: { tag: /^v\d/, asset: /^Open0-\d+(\.\d+)*\.dmg$/ },
  windows: { tag: /^windows-v\d/, asset: /^Open0-Setup-\d+(\.\d+)*\.exe$/ },
};

export async function GET(request) {
  const kind = KINDS[new URL(request.url).searchParams.get("os")];
  let url = FALLBACK;
  if (kind) {
    try {
      const r = await fetch(`https://api.github.com/repos/${REPO}/releases?per_page=50`, {
        headers: { Accept: "application/vnd.github+json", "User-Agent": "open0-site" },
      });
      if (r.ok) {
        for (const rel of await r.json()) {
          if (rel.draft || rel.prerelease || !kind.tag.test(rel.tag_name)) continue;
          const asset = (rel.assets || []).find((a) => kind.asset.test(a.name));
          if (asset) { url = asset.browser_download_url; break; }
        }
      }
    } catch {}
  }
  return new Response(null, {
    status: 302,
    headers: {
      Location: url,
      // The CDN keeps the answer 5 minutes, so GitHub's rate limit is never near.
      "Cache-Control": url === FALLBACK ? "no-store" : "public, s-maxage=300, stale-while-revalidate=3600",
    },
  });
}
