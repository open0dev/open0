// SPDX-License-Identifier: Apache-2.0
// open0.dev/pair#v=1&name=…&t=… → porthole://pair?v=1&name=…&t=…
// The part after # never reaches the server. Nothing here is stored or sent anywhere.
(function () {
  "use strict";
  var raw = location.hash.slice(1);
  // Take the code out of the address bar and this history entry.
  if (raw && history.replaceState) history.replaceState(null, "", location.pathname);

  var params;
  try { params = new URLSearchParams(raw); } catch (e) { return; }
  var clean = new URLSearchParams();
  var ok = params.get("v") === "1" && !!params.get("t");
  params.forEach(function (value, key) {
    if (!/^[A-Za-z0-9_]{1,16}$/.test(key) || value.length > 512) ok = false;
    else clean.append(key, value);
  });
  if (!ok) return;

  var app = "porthole://pair?" + clean.toString();
  var name = (clean.get("name") || "").slice(0, 60);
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
