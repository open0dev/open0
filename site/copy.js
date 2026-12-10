// SPDX-License-Identifier: Apache-2.0
// "Copy install command" buttons on the home page.
for (const b of document.querySelectorAll("[data-copy]")) {
  const label = b.textContent;
  b.addEventListener("click", async () => {
    try { await navigator.clipboard.writeText(b.dataset.copy); b.textContent = "Copied"; }
    catch { b.textContent = "Select the command below"; }
    setTimeout(() => { b.textContent = label; }, 1800);
  });
}
