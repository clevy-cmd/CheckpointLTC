(() => {
  const story = document.querySelector('.ai-story');
  if (!story) return;
  const buttons = [...story.querySelectorAll('[data-ai-show]')];
  const panels = [...story.querySelectorAll('[data-ai-panel]')];
  const steps = [...story.querySelectorAll('[data-ai-step]')];
  const automatic = window.matchMedia('(min-width: 651px) and (prefers-reduced-motion: no-preference)');
  let manual = false;
  let active = 'plan';
  let scheduled = false;
  const show = (key) => {
    if (key === active) return;
    active = key;
    for (const panel of panels) panel.hidden = panel.dataset.aiPanel !== key;
    for (const button of buttons) button.setAttribute('aria-pressed', String(button.dataset.aiShow === key));
  };
  for (const button of buttons) button.addEventListener('click', () => { manual = true; show(button.dataset.aiShow); });
  const update = () => {
    scheduled = false;
    if (manual || !automatic.matches || !steps.length) return;
    const line = window.innerHeight * 0.4;
    let current = steps[0];
    for (const step of steps) {
      if (step.getBoundingClientRect().top > line) break;
      current = step;
    }
    show(current.dataset.aiStep);
  };
  const schedule = () => {
    if (scheduled || !automatic.matches) return;
    scheduled = true;
    requestAnimationFrame(update);
  };
  window.addEventListener('scroll', () => { manual = false; schedule(); }, { passive: true });
  window.addEventListener('resize', schedule);
  automatic.addEventListener('change', schedule);
  new ResizeObserver(schedule).observe(story);
  if (document.fonts) document.fonts.ready.then(schedule);
  schedule();
})();
