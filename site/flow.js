// SPDX-License-Identifier: Apache-2.0
// The connection diagram in the Security section: switches between the two ways in
// and walks through the steps, lighting up the matching part of the drawing.
const flow = document.querySelector(".flow");
if (flow) {
  const svg = flow.querySelector("svg");
  const still = matchMedia("(prefers-reduced-motion: reduce)");
  let mode = "tailscale", at = 0, timer = 0, auto = true, seen = false;

  const steps = () => [...flow.querySelectorAll(`.steps[data-for="${mode}"] li`)];
  const show = (i) => {
    const list = steps();
    at = (i + list.length) % list.length;
    list.forEach((li, n) => { li.classList.toggle("on", n === at); li.classList.toggle("done", n < at); });
    const lit = list[at].dataset.hl.split(" ");
    for (const g of svg.querySelectorAll(".hl, .pk")) {
      g.classList.toggle("lit", lit.some((c) => g.classList.contains(c)));
    }
  };
  const stop = () => { clearInterval(timer); timer = 0; };
  const play = () => {
    stop();
    if (auto && seen && !still.matches && !document.hidden) timer = setInterval(() => show(at + 1), 3400);
  };
  const motion = () => {
    if (still.matches || !seen || document.hidden) svg.pauseAnimations(); else svg.unpauseAnimations();
  };

  for (const b of flow.querySelectorAll(".modes button")) {
    b.addEventListener("click", () => {
      mode = b.dataset.mode;
      flow.dataset.mode = mode;
      for (const o of flow.querySelectorAll(".modes button")) o.setAttribute("aria-pressed", String(o === b));
      for (const ol of flow.querySelectorAll(".steps")) ol.hidden = ol.dataset.for !== mode;
      for (const el of flow.querySelectorAll("[data-ts]")) el.textContent = mode === "tailcat" ? el.dataset.tc : el.dataset.ts;
      auto = true; show(0); play();
    });
  }
  for (const li of flow.querySelectorAll(".steps li")) {
    li.tabIndex = 0;
    const pick = () => { auto = false; stop(); show(steps().indexOf(li)); };
    li.addEventListener("click", pick);
    li.addEventListener("keydown", (e) => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); pick(); } });
  }
  new IntersectionObserver(([e]) => { seen = e.isIntersecting; motion(); play(); }, { threshold: 0.25 }).observe(flow);
  document.addEventListener("visibilitychange", () => { motion(); play(); });
  still.addEventListener("change", () => { motion(); play(); });
  show(0); motion();
}
