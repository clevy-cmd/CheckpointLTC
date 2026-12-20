(() => {
  const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  const finePointer = window.matchMedia("(pointer: fine)").matches;
  const animated = !reduced && finePointer && window.matchMedia("(min-width: 901px)").matches;
  const NS = "http://www.w3.org/2000/svg";

  const main = document.querySelector("main");
  const svg = main.querySelector(".track");
  const road = svg.querySelector(".road");
  const lit = svg.querySelector(".lit");
  const padHolder = svg.querySelector(".pads");
  const runner = svg.querySelector(".runner");
  const sections = [...main.querySelectorAll(":scope > section")];
  const shots = [...document.querySelectorAll(".shot, .code-card")].map((el) => ({ el, depth: Number(el.dataset.depth) || 0, rot: el.dataset.rot || "0deg" }));
  for (const shot of shots) shot.el.style.setProperty("--rot", shot.rot);

  let samples = [];
  let total = 0;
  let pads = [];
  let mainTop = 0;
  let shown = 0;
  let mouseX = 0;
  let mouseY = 0;
  let tiltX = 0;
  let tiltY = 0;

  const lengthAtY = (y) => {
    if (!samples.length) return 0;
    if (y <= samples[0].y) return 0;
    if (y >= samples[samples.length - 1].y) return total;
    let low = 0;
    let high = samples.length - 1;
    while (high - low > 1) {
      const mid = (low + high) >> 1;
      if (samples[mid].y < y) low = mid;
      else high = mid;
    }
    const a = samples[low];
    const b = samples[high];
    const t = b.y === a.y ? 0 : (y - a.y) / (b.y - a.y);
    return a.len + (b.len - a.len) * t;
  };

  const build = () => {
    const width = main.clientWidth;
    const height = main.offsetHeight;
    svg.setAttribute("viewBox", `0 0 ${width} ${height}`);
    mainTop = main.getBoundingClientRect().top + window.scrollY;
    const pad = parseFloat(getComputedStyle(sections[0]).paddingLeft) || 30;
    const edge = Math.max(0, (width - 1240) / 2);
    const xs = { l: edge + pad / 2, r: width - edge - pad / 2 };
    const anchors = [];
    let d = "";
    sections.forEach((section, index) => {
      const top = section.offsetTop;
      const x = xs[section.dataset.side] ?? xs.l;
      const heading = section.querySelector("h1, h2");
      const padY = top + (heading ? heading.offsetTop + Math.min(heading.offsetHeight / 2, 34) : 60);
      if (index === 0) d = `M ${x} ${top + 30}`;
      anchors.push({ x, y: padY, end: index === sections.length - 1 });
      const next = sections[index + 1];
      if (next) {
        const nextX = xs[next.dataset.side] ?? xs.l;
        const nextTop = next.offsetTop;
        const room = parseFloat(getComputedStyle(next).paddingTop) || 120;
        const y1 = nextTop + 6;
        const y2 = nextTop + Math.min(110, room - 24);
        const bend = (y2 - y1) * 0.62;
        d += ` L ${x} ${y1} C ${x} ${y1 + bend} ${nextX} ${y2 - bend} ${nextX} ${y2}`;
      } else {
        d += ` L ${x} ${top + section.offsetHeight - 70}`;
      }
    });
    road.setAttribute("d", d);
    lit.setAttribute("d", d);
    if (!animated) {
      padHolder.replaceChildren();
      for (const anchor of anchors) {
        const el = document.createElementNS(NS, "rect");
        el.setAttribute("x", String(anchor.x - 8));
        el.setAttribute("y", String(anchor.y - 8));
        el.setAttribute("width", "16");
        el.setAttribute("height", "16");
        if (anchor.end) el.classList.add("end");
        padHolder.append(el);
      }
      return;
    }
    total = road.getTotalLength();
    lit.style.strokeDasharray = `${total} ${total}`;
    samples = [];
    for (let len = 0; len <= total; len += 6) samples.push({ len, y: road.getPointAtLength(len).y });
    samples.push({ len: total, y: road.getPointAtLength(total).y });
    padHolder.replaceChildren();
    pads = anchors.map((anchor) => {
      const el = document.createElementNS(NS, "rect");
      el.setAttribute("x", String(anchor.x - 8));
      el.setAttribute("y", String(anchor.y - 8));
      el.setAttribute("width", "16");
      el.setAttribute("height", "16");
      if (anchor.end) el.classList.add("end");
      padHolder.append(el);
      return { el, len: lengthAtY(anchor.y) };
    });
    shown = Math.min(shown, total);
  };

  const place = () => {
    if (!animated) return;
    lit.style.strokeDashoffset = String(total - shown);
    const p = road.getPointAtLength(shown);
    const q = road.getPointAtLength(Math.min(total, shown + 2));
    const angle = (Math.atan2(q.y - p.y, q.x - p.x) * 180) / Math.PI;
    runner.setAttribute("transform", `translate(${p.x} ${p.y}) rotate(${angle + 45})`);
    for (const pad of pads) pad.el.classList.toggle("on", shown >= pad.len - 4);
  };

  const frame = () => {
    if (!animated) return;
    const atBottom = window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 4;
    const target = atBottom ? total : lengthAtY(window.scrollY - mainTop + window.innerHeight * 0.62);
    const step = reduced ? target - shown : (target - shown) * 0.075;
    if (Math.abs(target - shown) > 0.2) {
      shown += step;
      place();
    }
    tiltX += (mouseX - tiltX) * 0.06;
    tiltY += (mouseY - tiltY) * 0.06;
    if (!reduced) {
      const middle = window.innerHeight / 2;
      for (const shot of shots) {
        const box = shot.el.getBoundingClientRect();
        if (box.bottom < -100 || box.top > window.innerHeight + 100) continue;
        const offset = (box.top + box.height / 2 - middle) * -shot.depth;
        const lean = finePointer ? ` perspective(1400px) rotateX(${(-tiltY * 3).toFixed(2)}deg) rotateY(${(tiltX * 4).toFixed(2)}deg)` : "";
        shot.el.style.transform = `translate3d(0, ${offset.toFixed(1)}px, 0)${lean} rotate(${shot.rot})`;
      }
    }
    requestAnimationFrame(frame);
  };

  if (animated) {
    window.addEventListener("pointermove", (event) => {
      mouseX = event.clientX / window.innerWidth - 0.5;
      mouseY = event.clientY / window.innerHeight - 0.5;
    }, { passive: true });
  }

  let pending = false;
  const rebuild = () => {
    if (pending) return;
    pending = true;
    requestAnimationFrame(() => { pending = false; build(); place(); });
  };
  new ResizeObserver(rebuild).observe(main);
  window.addEventListener("resize", rebuild);
  if (document.fonts) document.fonts.ready.then(rebuild);
  build();
  shown = animated ? lengthAtY(window.scrollY - mainTop + window.innerHeight * 0.62) : 0;
  place();
  if (animated) requestAnimationFrame(frame);

  const observer = new IntersectionObserver(
    (entries) => {
      for (const entry of entries) if (entry.isIntersecting) entry.target.classList.add("in");
    },
    { threshold: 0, rootMargin: "0px 0px -18% 0px" },
  );
  for (const section of sections) observer.observe(section);

  const live = document.querySelector(".live");
  if (live) {
    const rows = [...live.querySelectorAll("li")];
    const count = live.querySelector(".live-count");
    const who = live.querySelector(".live-who");
    const names = ["Maya", "Devon", "Kai", "Jordan", "Sam"];
    let step = 0;
    const paint = () => {
      const done = rows.filter((row) => row.classList.contains("done")).length;
      count.textContent = `${done} of ${rows.length}`;
      live.style.setProperty("--done", `${(done / rows.length) * 100}%`);
    };
    const advance = () => {
      if (step < rows.length) {
        rows[step].classList.add("done");
        who.innerHTML = "";
        who.append(Object.assign(document.createElement("b"), { textContent: names[step] }), " checked off a task");
        step += 1;
      } else {
        rows.forEach((row) => row.classList.remove("done"));
        who.textContent = "New sprint, fresh list";
        step = 0;
      }
      paint();
    };
    paint();
    if (animated) {
      let visible = false;
      new IntersectionObserver((entries) => { visible = entries.some((entry) => entry.isIntersecting); }).observe(live);
      setInterval(() => { if (visible && !document.hidden) advance(); }, 2600);
    }
    else {
      rows.slice(0, 3).forEach((row) => row.classList.add("done"));
      paint();
    }
  }

  const chat = document.querySelector(".chat");
  if (chat) {
    const feed = chat.querySelector(".chat-feed");
    const typing = chat.querySelector(".chat-typing");
    const typingName = typing.querySelector("span");
    const channelLabel = chat.querySelector(".chat-channel");
    const channels = [...chat.querySelectorAll(".chat-side span")];
    const colors = { Dev: "#29b9e8", Kai: "#c0283b", Jordan: "#8b6fd6", Sam: "#e8833a", Riley: "#3ba55d" };
    const lines = [
      ["announcements", "Dev", "Version 1.0.0 is live! TODO scanning, player reports and a brand new guide 🎉"],
      ["help", "Kai", "how do I link a task to a script line?"],
      ["help", "Dev", "Select the script, open the task and press Link my selection. Or write a TODO comment and scan 👍"],
      ["ideas", "Jordan", "could tasks have little checklists inside them?"],
      ["ideas", "Dev", "Ooh, good one. Adding it to my list"],
      ["sneakpeeks", "Dev", "Sneak peeks of what I'm working on next always land here first 👀"],
      ["help", "Sam", "can my whole team share one list?"],
      ["help", "Dev", "Yep! Open People and press Add a person with their username or UserId"],
      ["help", "Riley", "just set it up for my studio, where do I start?"],
      ["help", "Dev", "Try the Game launch checklist template, then check the guide. Ask here anytime"],
    ];
    const node = (tag, className, text) => {
      const el = document.createElement(tag);
      if (className) el.className = className;
      if (text) el.textContent = text;
      return el;
    };
    const message = ([channel, who, text]) => {
      const avatar = node("span", "av", who[0]);
      avatar.style.background = colors[who] ?? "#5b606a";
      const head = node("div");
      head.append(node("span", "who", who));
      if (who === "Dev") head.append(node("span", "badge", "CREATOR"));
      head.append(node("span", "where", `#${channel}`));
      const body = node("div");
      body.append(head, node("p", "", text));
      const row = node("div", "msg");
      row.append(avatar, body);
      return row;
    };
    const focus = (channel) => {
      for (const item of channels) item.classList.toggle("on", item.dataset.ch === channel);
      channelLabel.textContent = `# ${channel}`;
    };

    if (!animated) {
      for (const line of lines.slice(0, 4)) feed.append(message(line));
      focus(lines[3][0]);
    } else {
      let index = 0;
      let visible = false;
      let started = false;
      const post = () => {
        if (!visible) {
          setTimeout(post, 800);
          return;
        }
        const line = lines[index % lines.length];
        index += 1;
        focus(line[0]);
        feed.append(message(line));
        while (feed.children.length > 4) feed.firstElementChild.remove();
        const used = () => [...feed.children].reduce((total, child) => total + child.offsetHeight + 16, 6);
        while (feed.children.length > 1 && used() > feed.clientHeight) feed.firstElementChild.remove();
        const next = lines[index % lines.length];
        setTimeout(() => {
          typingName.textContent = `${next[1]} is typing`;
          typing.classList.add("show");
        }, 1500);
        setTimeout(() => {
          typing.classList.remove("show");
          post();
        }, 3700);
      };
      new IntersectionObserver((entries) => {
        visible = entries.some((entry) => entry.isIntersecting);
        if (visible && !started) {
          started = true;
          post();
        }
      }, { threshold: 0.2 }).observe(chat);
    }
  }

  const track = document.querySelector(".track-imgs");
  if (track) {
    if (animated) track.append(...[...track.children].map((img) => img.cloneNode(true)));
    new IntersectionObserver((entries, watcher) => {
      if (!entries.some((entry) => entry.isIntersecting)) return;
      for (const img of track.querySelectorAll("img")) img.loading = "eager";
      watcher.disconnect();
    }, { rootMargin: "800px 0px" }).observe(track);
  }

  const early = new IntersectionObserver((entries) => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue;
      entry.target.loading = "eager";
      early.unobserve(entry.target);
    }
  }, { rootMargin: `${Math.round(window.innerHeight * 1.5)}px 0px` });
  for (const img of document.querySelectorAll('img[loading="lazy"]')) early.observe(img);


})();

document.querySelectorAll(".menu").forEach((menu) => {
  menu.querySelectorAll("a").forEach((a) => a.addEventListener("click", () => menu.removeAttribute("open")));
  document.addEventListener("click", (e) => { if (menu.open && !menu.contains(e.target)) menu.removeAttribute("open"); });
});
