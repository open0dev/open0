// SPDX-License-Identifier: Apache-2.0
// open0.dev/pair#v=1&name=…&port=…&t=…&tc=… → porthole://pair?<the same>
// The part after # never reaches the server. Nothing here is stored or sent anywhere.
(function () {
  "use strict";
  // A second link opened in this same tab only changes the hash: start over so it's read (and removed) too.
  window.addEventListener("hashchange", function () { if (location.hash.length > 1) location.reload(); });
  var raw = location.hash.slice(1);
  // Take the code out of the address bar and this history entry.
  if (raw && history.replaceState) history.replaceState(null, "", location.pathname);

  // Read it the way the app does (URLComponents): "+" stays "+", only %XX is decoded.
  var pairs = [], ok = true;
  raw.split("&").forEach(function (part) {
    if (!part) return;
    var i = part.indexOf("="), key = i < 0 ? part : part.slice(0, i), value = i < 0 ? "" : part.slice(i + 1);
    try { key = decodeURIComponent(key); value = decodeURIComponent(value); } catch (e) { ok = false; return; }
    if (!/^[A-Za-z0-9_]{1,16}$/.test(key) || value.length > 512) ok = false;
    else pairs.push([key, value]);
  });
  function get(k) { for (var j = 0; j < pairs.length; j++) if (pairs[j][0] === k) return pairs[j][1]; return null; }
  // Same rule as PairingInvite: Tailcat (tc) needs the one-time token t; Tailscale-only (ts) has none.
  ok = ok && get("v") === "1" && /^[0-9]{1,5}$/.test(get("port") || "") && (get("tc") ? !!get("t") : !!get("ts"));
  if (!ok) return;

  var app = "porthole://pair?" + pairs.map(function (p) {
    return encodeURIComponent(p[0]) + "=" + encodeURIComponent(p[1]);
  }).join("&");
  var name = (get("name") || "").slice(0, 60);
  document.getElementById("bad").hidden = true;
  document.getElementById("ok").hidden = false;
  if (name) document.getElementById("title").textContent = "Connect to " + name + " in Open0";
  var open = document.getElementById("open");
  open.href = app;

  // If Open0 opens, this page goes to the background. If it's still showing, offer the download.
  var left = false;
  document.addEventListener("visibilitychange", function () { if (document.hidden) left = true; });
  setTimeout(function () { if (!left) document.getElementById("get").hidden = false; }, 2500);
  open.addEventListener("click", function () {
    setTimeout(function () { if (!document.hidden) document.getElementById("get").hidden = false; }, 2500);
  });

  document.getElementById("copy").addEventListener("click", function () {
    var said = document.getElementById("copied");
    if (!navigator.clipboard) { said.textContent = "Copying isn't available in this browser."; return; }
    navigator.clipboard.writeText(app).then(function () {
      said.textContent = "Copied. In Open0, choose Add a Mac and paste it.";
    }, function () {
      said.textContent = "Couldn't copy.";
    });
  });

  // Try once on its own; the button stays for when the browser asks first or blocks it.
  location.href = app;
})();
