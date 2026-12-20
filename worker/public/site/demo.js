(() => {
  const app = document.getElementById('app');
  if (!app) return;
  const el = (tag, props = {}, children = []) => {
    const node = document.createElement(tag);
    for (const [key, value] of Object.entries(props)) {
      if (key === 'text') node.textContent = value;
      else if (key === 'class') node.className = value;
      else if (key.startsWith('on')) node.addEventListener(key.slice(2), value);
      else if (key.startsWith('aria-') || key === 'draggable') { if (value !== null) node.setAttribute(key, String(value)); }
      else if (value !== null && value !== false) node.setAttribute(key, value === true ? '' : String(value));
    }
    node.append(...children);
    return node;
  };
  const paths = {
    menu: 'M3 4h18v16H3z M9 4v16', search: 'M20 20l-5-5 M17 10a7 7 0 1 1-14 0 7 7 0 0 1 14 0',
    bell: 'M5 16h14l-2-3V9a5 5 0 0 0-10 0v4z M10 20h4', refresh: 'M20 7V3l-4 4 M20 7a8 8 0 1 0 0 10',
    settings: 'M12 3v3 M12 18v3 M3 12h3 M18 12h3 M5.6 5.6l2.1 2.1 M16.3 16.3l2.1 2.1 M5.6 18.4l2.1-2.1 M16.3 7.7l2.1-2.1 M16 12a4 4 0 1 1-8 0 4 4 0 0 1 8 0',
    board: 'M3 4h5v16H3z M10 4h5v10h-5z M17 4h4v13h-4z', people: 'M9 12a4 4 0 1 0 0-8 4 4 0 0 0 0 8 M2 21v-2a7 7 0 0 1 14 0v2 M17 5a4 4 0 0 1 0 7 M19 15a6 6 0 0 1 3 6',
    more: 'M4 12h1 M11 12h1 M18 12h1', close: 'M6 6l12 12 M18 6L6 18', plus: 'M12 5v14 M5 12h14',
    back: 'M15 5l-7 7 7 7', arrow: 'M5 12h14 M13 6l6 6-6 6', trash: 'M3 6h18 M9 6V3h6v3 M6 6l1 15h10l1-15 M10 10v7 M14 10v7',
  };
  const icon = (name) => {
    if (name === 'ai') return el('span', { class: 'pd-ai-glyph', text: 'AI', 'aria-hidden': 'true' });
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    for (const [k, v] of Object.entries({ viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', 'stroke-width': '1.6', 'stroke-linecap': 'round', 'stroke-linejoin': 'round', 'aria-hidden': 'true' })) svg.setAttribute(k, v);
    const path = document.createElementNS(svg.namespaceURI, 'path'); path.setAttribute('d', paths[name] || paths.more); svg.append(path); return svg;
  };
  const button = (text, run, cls = '', props = {}) => el('button', { type: 'button', class: `pd-button ${cls}`, text, onclick: run, ...props });
  const ib = (name, label, run, active = false) => el('button', { type: 'button', class: `pd-icon${active ? ' pd-on' : ''}`, title: label, 'aria-label': label, onclick: run }, [icon(name)]);
  let id = 100;
  const today = new Date();
  const date = (offset) => { const d = new Date(today); d.setDate(d.getDate() + offset); return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`; };
  const task = (title, extra = {}) => ({ id: id++, title, done: false, label: '', priority: 0, due: '', section: 'Gameplay', assignees: [], notes: '', comments: [], link: '', ...extra });
  const seed = () => ({
    lists: [
      { id: 1, title: 'Game launch checklist', sections: ['Gameplay', 'Polish'], tasks: [
        task('Full playtest with a fresh account', { label: 'Scripting', priority: 3, due: date(1), assignees: ['Maya', 'You'], notes: 'Use an alt so no saved data carries over.', comments: [{ who: 'Maya', text: 'I can test the mobile controls.' }] }),
        task('Check every badge and game pass', { label: 'UI', priority: 2, assignees: ['Kai'] }),
        task('Balance pass on rewards', { done: true, label: 'Scripting' }),
        task('Check the car wheel alignment', { section: 'Polish', label: 'Bug', priority: 3, link: 'Workspace.CarModel', assignees: ['You'], notes: 'Sample task: inspect how the wheels sit against the body, then run a short driving test.' }),
        task('Thumbnail and icon', { section: 'Polish', label: 'UI', due: date(4), assignees: ['Maya'] }),
        task('Check the lobby audio', { section: 'Polish', label: 'VFX' }),
        task('Game description and tags', { section: 'Polish', done: true }),
      ] },
      { id: 2, title: 'Bug triage', sections: ['Investigate', 'Fix', 'Verify'], tasks: [task('Reproduce the respawn bug', { section: 'Investigate', label: 'Bug', assignees: ['You'] }), task('Check the server output', { section: 'Investigate', label: 'Scripting' }), task('Test the fix with two players', { section: 'Verify' })] },
      { id: 3, title: 'Old playtest', sections: ['Notes'], tasks: [task('First lobby playtest', { section: 'Notes', done: true })] },
    ],
    current: 1, page: 'list', board: false, filter: '', hideDone: false, sort: 'manual', open: null, folds: [],
    trash: [], activity: ['You opened the browser demo.'], compact: false, offline: false,
    people: [{ name: 'You', role: 'Owner' }, { name: 'Maya', role: 'Admin' }, { name: 'Kai', role: 'Editor' }],
    ai: { connected: true, paused: false, read: true, write: true, studio: false, scope: '1', pending: false, added: false, reply: '' }, todoImported: [], notificationRead: false,
  });
  let state = seed();
  let history = [];
  let sidebar = false;
  let dragged = null;
  let lastFocus = null;
  const list = () => state.lists.find((l) => l.id === state.current) || state.lists[0];
  const findTask = (tid) => state.lists.flatMap((l) => l.tasks).find((t) => t.id === tid);
  const change = (label, run) => {
    history.push(structuredClone(state)); if (history.length > 20) history.shift();
    run(); state.activity.unshift(label); state.activity = state.activity.slice(0, 50); render();
  };
  const undo = () => { if (!history.length) return notify('Nothing to undo yet.'); state = history.pop(); render(); notify('Your last change was undone.'); };
  const head = el('div', { class: 'pd-titlebar' });
  const side = el('aside', { class: 'pd-sidebar', 'aria-label': 'Demo workspace' });
  const panel = el('div', { class: 'pd-main' });
  const drawer = el('aside', { class: 'pd-drawer', 'aria-label': 'Task details', 'data-scroll': 'details', hidden: true });
  const body = el('div', { class: 'pd-body' }, [side, panel, drawer]);
  const status = el('div', { class: 'pd-status' });
  const notices = el('div', { class: 'pd-notices', role: 'status', 'aria-live': 'polite', 'aria-atomic': 'true' });
  const dialog = el('dialog', { class: 'pd-dialog', 'aria-labelledby': 'pd-dialog-title' });
  app.replaceChildren(head, el('div', { class: 'pd-rule', 'aria-hidden': 'true' }), body, status, notices, dialog);
  const notify = (text) => { notices.textContent = text; notices.classList.add('pd-show'); clearTimeout(notify.timer); notify.timer = setTimeout(() => notices.classList.remove('pd-show'), 4200); };
  const openDialog = (title, nodes) => {
    if (dialog.open) dialog.close();
    lastFocus = document.activeElement;
    dialog.replaceChildren(el('div', { class: 'pd-dialog-head' }, [el('h3', { id: 'pd-dialog-title', text: title }), ib('close', 'Close dialog', () => dialog.close())]), ...nodes);
    dialog.showModal();
  };
  dialog.addEventListener('close', () => { if (lastFocus?.isConnected) lastFocus.focus({ preventScroll: true }); else app.focus({ preventScroll: true }); });
  dialog.addEventListener('click', (e) => { if (e.target !== dialog) return; const r = dialog.getBoundingClientRect(); if (e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom) dialog.close(); });
  const title = (text, hint = '') => el('div', { class: 'pd-page-heading' }, [el('h3', { text }), ...(hint ? [el('p', { class: 'pd-muted', text: hint })] : [])]);
  const field = (text, node) => el('label', { class: 'pd-field' }, [el('span', { text }), node]);
  const select = (label, values, value, onChange) => {
    const node = el('select', { 'aria-label': label, 'data-focus': label, onchange: () => onChange(node.value) });
    for (const entry of values) { const [v, text] = Array.isArray(entry) ? entry : [entry, entry]; const opt = el('option', { value: v, text }); opt.selected = String(v) === String(value); node.append(opt); } return node;
  };
  const textInput = (label, value, onChange, attrs = {}) => { const node = el('input', { type: 'text', maxlength: 240, 'aria-label': label, 'data-focus': label, onchange: () => onChange(node.value.trim()), ...attrs }); node.value = value; return node; };
  const go = (page) => { state.page = page; state.open = null; sidebar = false; render(); };
  const closeDrawer = () => { const key = state.open; state.open = null; render(); app.querySelector(`[data-task-open="${key}"]`)?.focus({ preventScroll: true }); };
  const showTask = (tid) => { state.open = tid; render(); drawer.querySelector('button')?.focus({ preventScroll: true }); };
  const toggle = (label, checked, run, hint = '') => {
    const input = el('input', { type: 'checkbox', 'data-focus': label, onchange: () => run(input.checked) }); input.checked = checked;
    return el('label', { class: 'pd-toggle' }, [el('span', {}, [el('strong', { text: label }), ...(hint ? [el('small', { text: hint })] : [])]), input]);
  };
  const dueText = (value) => value === date(0) ? 'Due today' : value === date(1) ? 'Due tomorrow' : `Due ${new Date(`${value}T12:00:00`).toLocaleDateString(undefined, { month: 'short', day: 'numeric' })}`;
  const move = (t, section) => change(`You moved ${t.title} to ${section}.`, () => { t.section = section; const owner = state.lists.find((l) => l.tasks.includes(t)); if (!owner.sections.includes(section)) owner.sections.push(section); });
  const row = (t, owner = list()) => {
    const checkbox = el('input', { type: 'checkbox', class: 'pd-check', 'aria-label': `Mark ${t.title} ${t.done ? 'not done' : 'done'}`, 'data-focus': `check-${t.id}`, onchange: () => change(`You ${t.done ? 'reopened' : 'completed'} ${t.title}.`, () => { t.done = !t.done; }) }); checkbox.checked = t.done;
    const meta = el('span', { class: 'pd-task-meta' });
    if (t.label) meta.append(el('span', { class: `pd-tag ${t.label}`, text: t.label }));
    if (t.priority) meta.append(el('span', { class: 'pd-priority', text: ['', '! Low', '!! Medium', '!!! High'][t.priority] }));
    if (t.due) meta.append(el('span', { class: 'pd-due', text: dueText(t.due) }));
    if (t.link) meta.append(el('span', { class: 'pd-link-hint', text: '↗ Studio link' }));
    if (t.comments.length) meta.append(el('span', { text: `◇ ${t.comments.length}`, 'aria-label': `${t.comments.length} comments` }));
    if (state.page === 'my') meta.append(el('span', { text: owner.title }));
    const open = el('button', { type: 'button', class: 'pd-task-open', 'data-task-open': t.id, 'data-focus': `task-${t.id}`, onclick: () => showTask(t.id) }, [el('span', { text: t.title }), meta]);
    const avatars = el('span', { class: 'pd-avatars', 'aria-label': t.assignees.join(', ') });
    for (const name of t.assignees.slice(0, 3)) avatars.append(el('span', { text: name === 'You' ? 'Y' : name[0], title: name }));
    const node = el('div', { class: `pd-task${t.done ? ' pd-done' : ''}${state.open === t.id ? ' pd-selected' : ''}`, draggable: state.page === 'list' && state.sort === 'manual', 'data-task': t.id }, [el('span', { class: 'pd-handle', text: '⠿', 'aria-hidden': 'true' }), checkbox, open, avatars, ib('more', `Actions for ${t.title}`, () => taskMenu(t, owner))]);
    node.addEventListener('dragstart', (e) => { if (e.target.closest('input,button')) { e.preventDefault(); return; } dragged = t.id; e.dataTransfer.setData('text/plain', String(t.id)); e.dataTransfer.effectAllowed = 'move'; node.classList.add('pd-dragging'); });
    node.addEventListener('dragend', () => { dragged = null; node.classList.remove('pd-dragging'); app.querySelectorAll('.pd-drag-over').forEach((n) => n.classList.remove('pd-drag-over')); });
    node.addEventListener('dragover', (e) => { if (dragged === null || state.sort !== 'manual') return; e.preventDefault(); e.stopPropagation(); node.classList.add('pd-drag-over'); });
    node.addEventListener('dragleave', () => node.classList.remove('pd-drag-over'));
    node.addEventListener('drop', (e) => { e.preventDefault(); e.stopPropagation(); const moving = owner.tasks.find((x) => x.id === dragged); if (!moving || moving === t) return; change(`You reordered ${moving.title}.`, () => { owner.tasks.splice(owner.tasks.indexOf(moving), 1); owner.tasks.splice(owner.tasks.indexOf(t), 0, moving); moving.section = t.section; }); dragged = null; });
    return node;
  };
  const trashTask = (t, owner) => change(`You moved ${t.title} to trash.`, () => { state.trash.push({ kind: 'task', item: structuredClone(t), listId: owner.id }); owner.tasks.splice(owner.tasks.indexOf(t), 1); state.open = null; });
  const taskMenu = (t, owner) => openDialog('Task actions', [
    el('p', { class: 'pd-muted', text: t.title }),
    field('Move to section', select('Move to section', owner.sections, t.section, (v) => { dialog.close(); move(t, v); })),
    button('Move up', () => { dialog.close(); const index = owner.tasks.indexOf(t); if (index > 0) change(`You moved ${t.title} up.`, () => { owner.tasks.splice(index, 1); owner.tasks.splice(index - 1, 0, t); }); }),
    button('Move down', () => { dialog.close(); const index = owner.tasks.indexOf(t); if (index < owner.tasks.length - 1) change(`You moved ${t.title} down.`, () => { owner.tasks.splice(index, 1); owner.tasks.splice(index + 1, 0, t); }); }),
    button('Duplicate task', () => { dialog.close(); change(`You duplicated ${t.title}.`, () => { owner.tasks.push({ ...structuredClone(t), id: id++, title: `${t.title} (copy)` }); }); }),
    button('Split into tasks', () => splitTask(t, owner)),
    button('Move to trash', () => { dialog.close(); trashTask(t, owner); }, 'pd-danger'),
  ]);
  const splitTask = (t, owner) => {
    const input = el('textarea', { rows: 4, placeholder: 'One new task per line', 'aria-label': 'New task titles', maxlength: 1500 });
    openDialog('Split into tasks', [el('p', { class: 'pd-muted', text: 'Add the smaller pieces below. The original task stays in your list.' }), input, button('Create tasks', () => {
      const names = input.value.split('\n').map((x) => x.trim()).filter(Boolean).slice(0, 10); if (!names.length) return input.focus();
      dialog.close(); change(`You split ${t.title} into ${names.length} new tasks.`, () => { owner.tasks.push(...names.map((name) => task(name.slice(0, 240), { section: t.section, label: t.label, assignees: [...t.assignees] }))); });
    }, 'pd-primary')]);
  };
  const renderDrawer = () => {
    const t = findTask(state.open); drawer.hidden = !t; app.classList.toggle('pd-detail-open', Boolean(t)); if (!t) return drawer.replaceChildren();
    const owner = state.lists.find((l) => l.tasks.includes(t));
    const update = (key, value) => change(`You updated ${t.title}.`, () => { t[key] = value; });
    const notes = el('textarea', { rows: 3, 'aria-label': 'Task notes', 'data-focus': 'Task notes', maxlength: 2000, onchange: () => update('notes', notes.value) }); notes.value = t.notes;
    const comment = el('input', { placeholder: 'Write a comment', 'aria-label': 'New comment', maxlength: 500 });
    const form = el('form', { class: 'pd-comment-form', onsubmit: (e) => { e.preventDefault(); if (!comment.value.trim()) return; change(`You commented on ${t.title}.`, () => { t.comments.push({ who: 'You', text: comment.value.trim() }); }); } }, [comment, el('button', { type: 'submit', class: 'pd-button', text: 'Post' })]);
    drawer.replaceChildren(
      el('div', { class: 'pd-drawer-heading' }, [el('span', { text: 'Task details' }), ib('close', 'Close task details', closeDrawer)]),
      field('Title', textInput('Task title', t.title, (v) => { if (v) update('title', v); else render(); })),
      button(t.done ? '✓ Done' : 'Mark done', () => update('done', !t.done), 'pd-primary'),
      field('Priority', select('Task priority', [[0, 'None'], [1, 'Low'], [2, 'Medium'], [3, 'High']], t.priority, (v) => update('priority', Number(v)))),
      field('Label', select('Task label', [['', 'None'], 'Scripting', 'UI', 'VFX', 'Bug'], t.label, (v) => update('label', v))),
      field('Due date', textInput('Task due date', t.due, (v) => update('due', v), { type: 'date', maxlength: null })),
      field('Section', select('Task section', owner.sections, t.section, (v) => move(t, v))),
      el('div', { class: 'pd-field' }, [el('span', { text: 'Assigned to' }), el('div', { class: 'pd-chip-row' }, state.people.map((p) => button(p.name, () => update('assignees', t.assignees.includes(p.name) ? t.assignees.filter((n) => n !== p.name) : [...t.assignees, p.name]), t.assignees.includes(p.name) ? 'pd-on' : '', { 'aria-pressed': t.assignees.includes(p.name) })))]),
      field('Studio link', select('Task Studio link', [['', 'None'], ['Workspace.CarModel', 'CarModel'], ['Workspace.Lobby.Door', 'Lobby door'], ['Workspace.Lobby.Checkpoint', 'Lobby checkpoint'], ['StarterPlayer.SprintBoost:13', 'SprintBoost · line 13']], t.link, (v) => update('link', v))),
      ...(t.link ? [button('Go to linked object ↗', () => openDialog('Studio link preview', [el('p', { text: t.link }), ...(t.link === 'Workspace.CarModel' ? [el('img', { class: 'pd-car-preview', src: '/site/shots/car-linked.webp', width: 670, height: 440, alt: 'CarModel highlighted in cyan in Roblox Studio' })] : []), el('p', { class: 'pd-muted', text: 'In Roblox Studio, this selects the linked object or opens the script at its saved line. This browser demo only previews the link.' }), button('Got it', () => dialog.close(), 'pd-primary')]))] : []),
      field('Notes', notes), el('h4', { text: 'Comments' }),
      ...t.comments.map((c) => el('div', { class: 'pd-comment' }, [el('strong', { text: c.who }), el('p', { text: c.text })])), form,
      button('More task actions', () => taskMenu(t, owner)), button('Move to trash', () => trashTask(t, owner), 'pd-danger'),
    );
  };
  const renderSidebar = () => {
    const nav = (text, page, extra = '') => button(text, () => go(page), `pd-nav${state.page === page ? ' pd-on' : ''}`, { 'aria-current': state.page === page ? 'page' : null });
    side.replaceChildren(button('New list', newList, 'pd-primary'), el('p', { class: 'pd-group', text: 'Workspace' }), nav('My tasks', 'my'), button('Search', command, 'pd-nav'), nav(`Trash${state.trash.length ? ` · ${state.trash.length}` : ''}`, 'trash'), el('p', { class: 'pd-group', text: 'My lists' }),
      ...state.lists.map((l) => el('button', { type: 'button', class: `pd-nav pd-list-link${l.id === state.current && state.page === 'list' ? ' pd-on' : ''}`, onclick: () => { state.current = l.id; state.filter = ''; go('list'); } }, [el('span', { text: l.title }), el('small', { text: `${l.tasks.filter((t) => t.done).length}/${l.tasks.length}` })])),
      el('div', { class: 'pd-sidebar-bottom' }, [button('AI connections', () => go('ai'), `pd-nav${state.page === 'ai' ? ' pd-on' : ''}`), button('Scan TODOs', () => go('todo'), 'pd-nav'), el('a', { class: 'pd-guide-link', href: '/guide', text: 'Read the guide ↗' }), el('span', { text: 'v1.2.2 · Browser demo' })]),
    );
    side.inert = window.matchMedia('(max-width: 900px)').matches && !sidebar;
  };
  const shownTasks = (l) => {
    let tasks = l.tasks.filter((t) => (!state.filter || t.label === state.filter) && (!state.hideDone || !t.done));
    if (state.sort === 'priority') tasks = tasks.toSorted((a, b) => b.priority - a.priority);
    if (state.sort === 'due') tasks = tasks.toSorted((a, b) => (a.due || '9999').localeCompare(b.due || '9999'));
    return tasks;
  };
  const sectionGroup = (name, tasks, l, board) => {
    const key = `${l.id}:${name}`;
    const folded = state.folds.includes(key);
    const group = el('div', { class: board ? 'pd-column' : 'pd-section' });
    const fold = button(`${folded ? '▸' : '▾'} ${name}  ${tasks.length}`, () => { state.folds = folded ? state.folds.filter((k) => k !== key) : [...state.folds, key]; render(); }, 'pd-section-name', { 'aria-expanded': !folded });
    group.append(fold);
    if (!folded) {
      for (const t of tasks.filter((x) => !x.done)) group.append(row(t, l));
      const done = tasks.filter((x) => x.done);
      if (done.length) {
        const dk = `${key}:done`; const hidden = state.folds.includes(dk);
        group.append(button(`${hidden ? '▸' : '▾'} Done · ${done.length}`, () => { state.folds = hidden ? state.folds.filter((k) => k !== dk) : [...state.folds, dk]; render(); }, 'pd-done-group', { 'aria-expanded': !hidden }));
        if (!hidden) for (const t of done) group.append(row(t, l));
      }
      if (!tasks.length) group.append(el('p', { class: 'pd-empty-small', text: 'No tasks here.' }));
      if (board) group.append(button('+ Add task', () => addTaskDialog(l, name), 'pd-add-column'));
    }
    group.addEventListener('dragover', (e) => { if (dragged === null || state.sort !== 'manual') return; e.preventDefault(); group.classList.add('pd-drag-over'); });
    group.addEventListener('dragleave', () => group.classList.remove('pd-drag-over'));
    group.addEventListener('drop', (e) => { e.preventDefault(); const t = l.tasks.find((x) => x.id === dragged); if (t) move(t, name); dragged = null; });
    return group;
  };
  const renderList = () => {
    const l = list(); if (!l) return;
    const done = l.tasks.filter((t) => t.done).length;
    const progress = el('progress', { max: Math.max(1, l.tasks.length), value: done, 'aria-label': `${done} of ${l.tasks.length} tasks done` });
    const content = el('div', { class: `pd-task-area${state.board ? ' pd-board' : ''}`, 'data-scroll': 'tasks' });
    const tasks = shownTasks(l);
    for (const section of l.sections) content.append(sectionGroup(section, tasks.filter((t) => t.section === section), l, state.board));
    const input = el('input', { placeholder: 'Add a task', 'aria-label': 'New task', maxlength: 240, autocomplete: 'off', required: true });
    const composer = el('form', { class: 'pd-composer', onsubmit: (e) => { e.preventDefault(); if (!input.value.trim()) return; change(`You added ${input.value.trim()}.`, () => { l.tasks.push(task(input.value.trim(), { label: state.filter, section: l.sections[0] })); }); panel.querySelector('.pd-composer input')?.focus({ preventScroll: true }); } }, [input, el('button', { type: 'submit', class: 'pd-button pd-primary', 'aria-label': 'Add task' }, [icon('arrow')]), ib('plus', 'Add a section', addSection)]);
    panel.replaceChildren(
      el('div', { class: 'pd-list-heading' }, [el('div', { class: 'pd-list-heading-copy' }, [el('h3', { text: l.title }), el('p', { class: 'pd-muted', text: `Owner · ${done} of ${l.tasks.length} done` }), progress]), el('div', { class: 'pd-head-actions' }, [ib('board', state.board ? 'Switch to list view' : 'Switch to board view', () => { state.board = !state.board; render(); }, state.board), ib('people', 'People', () => go('people')), ib('more', 'List actions', listMenu)])]),
      el('div', { class: 'pd-filters', 'aria-label': 'Filter tasks' }, [...['', 'Scripting', 'UI', 'VFX', 'Bug'].map((v) => button(v || 'All', () => { state.filter = v; render(); }, `pd-filter ${v}${state.filter === v ? ' pd-on' : ''}`, { 'aria-pressed': state.filter === v })), button(state.hideDone ? 'Show done' : 'Hide done', () => { state.hideDone = !state.hideDone; render(); }, `pd-filter${state.hideDone ? ' pd-on' : ''}`, { 'aria-pressed': state.hideDone })]),
      el('div', { class: 'pd-list-tools' }, [select('Sort tasks', [['manual', 'My order'], ['priority', 'Priority'], ['due', 'Due date']], state.sort, (v) => { state.sort = v; render(); }), el('span', { text: state.board ? 'Move tasks by section. Use ⋯ on touch or keyboard.' : 'Open a task to edit its details.' })]), content, composer,
    );
  };
  const addTaskDialog = (l, section) => {
    const input = textInput('New task title', '', () => {}, { placeholder: 'What needs doing?' });
    const form = el('form', { onsubmit: (e) => { e.preventDefault(); if (!input.value.trim()) return input.focus(); dialog.close(); change(`You added ${input.value.trim()}.`, () => l.tasks.push(task(input.value.trim(), { section }))); } }, [field('Task title', input), el('button', { type: 'submit', class: 'pd-button pd-primary', text: 'Add task' })]); openDialog('Add a task', [form]);
  };
  const addSection = () => {
    const input = textInput('Section name', '', () => {}, { placeholder: 'Section name', maxlength: 60 });
    openDialog('Add a section', [field('Name', input), button('Add section', () => { const name = input.value.trim(); if (!name) return input.focus(); if (list().sections.includes(name)) return notify('That section already exists.'); dialog.close(); change(`You added the ${name} section.`, () => list().sections.push(name)); }, 'pd-primary')]);
  };
  const newList = () => {
    const input = textInput('List name', '', () => {}, { placeholder: 'My new list', maxlength: 80 });
    const template = select('List template', [['blank', 'Blank list'], ['launch', 'Game launch checklist'], ['bug', 'Bug triage']], 'blank', () => {});
    openDialog('New list', [field('Name', input), field('Start from', template), button('Create list', () => {
      const name = input.value.trim() || (template.value === 'launch' ? 'Game launch checklist' : template.value === 'bug' ? 'Bug triage' : 'New list');
      dialog.close(); change(`You created ${name}.`, () => {
        const l = { id: id++, title: name, sections: template.value === 'bug' ? ['Investigate', 'Fix', 'Verify'] : ['Gameplay', 'Polish'], tasks: [] };
        if (template.value === 'launch') l.tasks = [task('Test the spawn points'), task('Run a team playtest'), task('Update the game thumbnail', { section: 'Polish', label: 'UI' })];
        if (template.value === 'bug') l.tasks = [task('Reproduce the bug', { section: 'Investigate', label: 'Bug' }), task('Write the fix', { section: 'Fix' }), task('Verify in a live server', { section: 'Verify' })];
        state.lists.push(l); state.current = l.id; state.page = 'list'; state.open = null; state.filter = ''; sidebar = false;
      });
    }, 'pd-primary')]);
  };
  const listMenu = () => openDialog('List actions', [
    field('List name', textInput('Rename list', list().title, (v) => { if (v) change(`You renamed the list to ${v}.`, () => { list().title = v; }); }, { maxlength: 80 })),
    button('Add a section', addSection), button('Scan example TODO comments', () => { dialog.close(); go('todo'); }),
    button('Activity', () => { dialog.close(); go('activity'); }),
    button('Duplicate list', () => { dialog.close(); change('You duplicated a list.', () => { const copy = structuredClone(list()); copy.id = id++; copy.title += ' (copy)'; copy.tasks.forEach((t) => { t.id = id++; }); state.lists.push(copy); state.current = copy.id; }); }),
    button('Export this example list as JSON', () => { const blob = new Blob([JSON.stringify(list(), null, 2)], { type: 'application/json' }); const url = URL.createObjectURL(blob); const a = el('a', { href: url, download: 'CheckpointLTC demo list.json' }); a.click(); setTimeout(() => URL.revokeObjectURL(url), 1000); dialog.close(); notify('Example list exported.'); }),
    button('Move list to trash', () => { if (state.lists.length === 1) return notify('Keep one list in the demo. Create another list first.'); dialog.close(); change(`You moved ${list().title} to trash.`, () => { state.trash.push({ kind: 'list', item: structuredClone(list()) }); state.lists = state.lists.filter((l) => l.id !== state.current); state.current = state.lists[0].id; state.open = null; }); }, 'pd-danger'),
  ]);
  const renderMy = () => {
    const tasks = state.lists.flatMap((l) => l.tasks.filter((t) => t.assignees.includes('You')).map((t) => row(t, l)));
    panel.replaceChildren(title('My tasks', 'Everything assigned to you across the example lists.'), el('div', { class: 'pd-scroll', 'data-scroll': 'my' }, tasks.length ? tasks : [el('p', { class: 'pd-muted', text: 'No tasks assigned to you. Open a task and choose You under Assigned to.' })]));
  };
  const renderTrash = () => panel.replaceChildren(title('Trash', 'Restore an example task or list. In the plugin, trash is kept for 30 days.'), el('div', { class: 'pd-scroll' }, state.trash.length ? state.trash.map((entry, index) => el('div', { class: 'pd-card-row' }, [el('span', {}, [el('strong', { text: entry.item.title }), el('small', { text: entry.kind === 'list' ? 'List' : 'Task' })]), button('Restore', () => change(`You restored ${entry.item.title}.`, () => {
    if (entry.kind === 'list') state.lists.push(entry.item);
    else { const target = state.lists.find((l) => l.id === entry.listId); if (!target) { notify('Restore the original list first.'); return; } target.tasks.push(entry.item); if (!target.sections.includes(entry.item.section)) target.sections.push(entry.item.section); }
    state.trash.splice(index, 1);
  }))])) : [el('p', { class: 'pd-muted', text: 'Trash is empty. Delete a task, then come back to restore it.' })]));
  const renderPeople = () => {
    const name = textInput('Example teammate name', '', () => {}, { placeholder: 'Example teammate name', maxlength: 24 });
    const form = el('form', { class: 'pd-inline-form', onsubmit: (e) => { e.preventDefault(); const n = name.value.trim(); if (!n) return; if (state.people.some((p) => p.name.toLowerCase() === n.toLowerCase())) return notify('That teammate is already here.'); change(`You added ${n} to the example team.`, () => state.people.push({ name: n, role: 'Editor' })); } }, [name, el('button', { type: 'submit', class: 'pd-button pd-primary', text: 'Add a person' })]);
    panel.replaceChildren(title('People', 'Demo teammates only. No invitation is sent.'), el('div', { class: 'pd-scroll' }, [...state.people.map((p) => el('div', { class: 'pd-card-row' }, [el('strong', { text: p.name }), p.name === 'You' ? el('span', { class: 'pd-muted', text: 'Owner' }) : select(`Role for ${p.name}`, ['Admin', 'Editor', 'Viewer'], p.role, (v) => change(`You changed ${p.name}'s role to ${v}.`, () => { p.role = v; }))])), form, el('p', { class: 'pd-note', text: 'The real plugin shares lists through Roblox usernames, UserIds or a share code. This demo uses example names.' })]));
  };
  const aiReady = (permission) => {
    if (!state.ai.connected) { notify('Add the example connection first.'); return false; }
    if (state.ai.paused) { notify('Resume the connection before trying a request.'); return false; }
    if (!state.ai[permission]) { notify(`Enable ${permission === 'write' ? 'Create and edit tasks' : 'Read Studio context'} first.`); return false; }
    return true;
  };
  const aiExample = (kind) => {
    if (!aiReady(kind === 'studio' ? 'studio' : 'write')) return;
    if (kind === 'plan' && state.ai.scope !== 'all' && state.ai.scope !== String(list().id)) return notify('This list is outside the connection’s access. Change its List access first.');
    if (kind === 'plan') {
      if (state.ai.added) return notify('The example tasks are already added. Reset the demo to try again.');
      change('The example AI connection added three launch tasks.', () => { list().tasks.push(task('Test the checkpoint after respawning', { section: list().sections[0], label: 'Scripting', priority: 2 }), task('Check touch controls on a phone', { section: list().sections[0], label: 'Bug', priority: 3 }), task('Review the lobby lighting', { section: 'Polish', label: 'VFX', assignees: ['Maya'] })); if (!list().sections.includes('Polish')) list().sections.push('Polish'); state.ai.added = true; state.ai.reply = `Added 3 example tasks to ${list().title}. Open the list to edit them.`; });
    } else if (kind === 'delete') {
      if (!state.lists.some((l) => l.id === 3)) return notify('The old playtest list is already gone.');
      change('The example AI requested approval to delete Old playtest.', () => { state.ai.pending = true; state.ai.reply = 'Waiting for you. Nothing has been deleted.'; });
    } else { state.ai.reply = 'Example context: Workspace.CarModel, the car shown in the website preview. In Studio this comes from the tools and selection you allow.'; render(); }
  };
  const renderAi = () => {
    const a = state.ai;
    const content = el('div', { class: 'pd-scroll', 'data-scroll': 'ai' });
    content.append(el('p', { class: 'pd-note', text: 'This is a simulation. These buttons only change the example data in this tab. No AI app is connected and no request is sent.' }));
    content.append(el('div', { class: 'pd-connection-heading' }, [el('div', {}, [el('h4', { text: 'Claude · Example connection' }), el('p', { class: 'pd-muted', text: a.connected ? a.paused ? 'Paused' : 'Active' : 'Revoked' })]), button(a.connected ? a.paused ? 'Resume' : 'Pause' : 'Add example connection', () => change('You changed the example AI connection.', () => { if (!a.connected) { a.connected = true; a.paused = false; } else a.paused = !a.paused; a.pending = false; }), a.connected ? '' : 'pd-primary')]));
    if (a.connected) {
      content.append(field('List access', select('AI list access', [...state.lists.map((l) => [String(l.id), `Only ${l.title}`]), ['all', 'All example lists']], a.scope, (v) => change('You changed example AI list access.', () => { a.scope = v; a.pending = false; }))),
        toggle('Read lists and tasks', a.read, (v) => change('You changed the read permission.', () => { a.read = v; })),
        toggle('Create and edit tasks', a.write, (v) => change('You changed the write permission.', () => { a.write = v; a.pending = false; })),
        toggle('Read Studio context', a.studio, (v) => change('You changed the Studio permission.', () => { a.studio = v; }), 'Off until you choose to allow it.'),
        el('h4', { class: 'pd-subheading', text: 'Try an example request' }),
        button(a.added ? '✓ Example launch tasks added' : 'Add three launch tasks', () => aiExample('plan')),
        button('Read the example Studio selection', () => aiExample('studio')),
        button('Request to delete Old playtest', () => { if (a.scope !== 'all') return notify('Old playtest is outside this connection’s list access. Choose All example lists to try this approval.'); aiExample('delete'); }),
      );
      if (a.pending) content.append(el('div', { class: 'pd-approval' }, [el('h4', { text: 'Waiting for you' }), el('p', { text: 'Delete Old playtest and its example task?' }), el('div', { class: 'pd-chip-row' }, [button('Review and approve', () => openDialog('Approve this request?', [el('p', { text: 'The example connection will move Old playtest and its task to trash. You can restore them from Trash.' }), button('Approve', () => { dialog.close(); if (!state.ai.connected || state.ai.paused || !state.ai.write || state.ai.scope !== 'all') return notify('Access changed. Try the request again.'); const target = state.lists.find((l) => l.id === 3); if (!target) return; change('You approved the example AI list deletion.', () => { state.trash.push({ kind: 'list', item: structuredClone(target) }); state.lists = state.lists.filter((l) => l.id !== 3); if (state.current === 3) state.current = state.lists[0].id; a.pending = false; a.reply = 'Approved. Old playtest is now in Trash.'; }); }, 'pd-primary'), button('Cancel', () => dialog.close())]), 'pd-primary'), button('Deny', () => change('You denied the example AI request.', () => { a.pending = false; a.reply = 'Denied. The list stays where it is.'; }))])]));
      if (a.reply) content.append(el('p', { class: 'pd-ai-reply', role: 'status', text: a.reply }));
      content.append(button('Open the task list', () => go('list'), 'pd-primary'), button('Revoke example connection', () => change('You revoked the example AI connection.', () => { a.connected = false; a.pending = false; a.reply = ''; }), 'pd-danger'));
    }
    content.append(el('a', { class: 'pd-help-link', href: '/ai-video', text: 'Connect your real AI app · Watch the setup video ↗' }));
    panel.replaceChildren(title('AI connections', 'Choose what each connection can access.'), content);
  };
  const renderTodo = () => {
    const examples = [{ key: 1, title: 'Add a stamina bar', link: 'StarterPlayer.SprintBoost:13', code: '-- TODO: add a stamina bar' }, { key: 2, title: 'Check the checkpoint on respawn', link: 'Workspace.Lobby.Checkpoint', code: '-- TODO: check the checkpoint on respawn' }];
    const selected = new Set(examples.filter((x) => !state.todoImported.includes(x.key)).map((x) => x.key));
    panel.replaceChildren(title('TODO comments', 'Example scan results. This browser does not read any scripts.'), el('div', { class: 'pd-scroll' }, [...examples.map((x) => {
      const input = el('input', { type: 'checkbox', 'aria-label': `Import ${x.title}`, disabled: state.todoImported.includes(x.key), onchange: () => { if (input.checked) selected.add(x.key); else selected.delete(x.key); } }); input.checked = !state.todoImported.includes(x.key);
      return el('label', { class: 'pd-todo-result' }, [input, el('span', {}, [el('code', { text: x.code }), el('small', { text: state.todoImported.includes(x.key) ? 'Already imported' : x.link })])]);
    }), button('Add selected TODOs to this list', () => { const items = examples.filter((x) => selected.has(x.key) && !state.todoImported.includes(x.key)); if (!items.length) return notify('Choose a TODO that has not been imported.'); change(`You imported ${items.length} example TODOs.`, () => { list().tasks.push(...items.map((x) => task(x.title, { section: list().sections[0], label: 'Scripting', link: x.link }))); state.todoImported.push(...items.map((x) => x.key)); }); notify('Tasks added with their example Studio links.'); }, 'pd-primary'), button('Open the task list', () => go('list'))]));
  };
  const renderPrefs = () => panel.replaceChildren(title('Preferences', 'Try the display settings. They reset when you reload.'), el('div', { class: 'pd-scroll' }, [toggle('Compact mode', state.compact, (v) => change('You changed compact mode.', () => { state.compact = v; })), toggle('Hide done', state.hideDone, (v) => change('You changed Hide done.', () => { state.hideDone = v; })), toggle('Preview offline mode', state.offline, (v) => change('You changed the offline preview.', () => { state.offline = v; }), 'Shows the offline status. This demo never saves data to your device.'), el('p', { class: 'pd-note', text: 'In the real plugin, optional offline mode keeps task changes on this computer until they sync. This demo always keeps its data in memory.' }), button('Back to the list', () => go('list'), 'pd-primary')]));
  const command = () => {
    const input = el('input', { placeholder: 'Find a list, a task or an action', 'aria-label': 'Search commands', autocomplete: 'off' });
    const results = el('div', { class: 'pd-command-results' });
    const commands = () => [...state.lists.map((l) => ({ title: l.title, kind: 'List', run: () => { state.current = l.id; go('list'); } })), ...state.lists.flatMap((l) => l.tasks.map((t) => ({ title: t.title, kind: 'Task', run: () => { state.current = l.id; state.page = 'list'; showTask(t.id); } }))), ...[['AI connections', () => go('ai')], ['Scan TODOs', () => go('todo')], ['New list', newList], ['My tasks', () => go('my')], ['Trash', () => go('trash')], ['Activity', () => go('activity')], ['Undo', undo]].map(([title, run]) => ({ title, kind: 'Action', run }))];
    let chosen = 0;
    let matches = [];
    const update = () => { matches = commands().filter((c) => c.title.toLowerCase().includes(input.value.toLowerCase())).slice(0, 9); chosen = Math.max(0, Math.min(chosen, matches.length - 1)); results.replaceChildren(...matches.map((c, index) => el('button', { type: 'button', class: index === chosen ? 'pd-command-selected' : '', onclick: () => { dialog.close(); c.run(); } }, [el('span', { text: c.title }), el('small', { text: c.kind })]))); if (!matches.length) results.append(el('p', { class: 'pd-muted', text: 'No results. Try a task name, list name or AI.' })); };
    input.addEventListener('input', () => { chosen = 0; update(); });
    input.addEventListener('keydown', (e) => { if (e.key === 'ArrowDown' || e.key === 'ArrowUp') { e.preventDefault(); chosen += e.key === 'ArrowDown' ? 1 : -1; update(); } else if (e.key === 'Enter' && matches[chosen]) { e.preventDefault(); const c = matches[chosen]; dialog.close(); c.run(); } });
    openDialog('Command bar', [input, results]); update(); input.focus();
  };
  const reset = () => { history = []; state = seed(); sidebar = false; if (dialog.open) dialog.close(); render(); notify('Demo reset. All example data is fresh.'); };
  const render = () => {
    const focusKey = document.activeElement?.dataset.focus;
    const scrolls = new Map([...app.querySelectorAll('[data-scroll]')].map((n) => [n.dataset.scroll, [n.scrollTop, n.scrollLeft]]));
    app.classList.toggle('pd-sidebar-open', sidebar); app.classList.toggle('pd-compact', state.compact);
    head.replaceChildren(ib('menu', sidebar ? 'Hide lists' : 'Show lists', () => { sidebar = !sidebar; render(); if (sidebar) side.querySelector('button')?.focus(); }, sidebar), el('span', { class: 'pd-product', text: 'CheckpointLTC' }), el('div', { class: 'pd-title-actions' }, [ib('search', 'Command bar /', command), ib('bell', 'Notifications', () => go('notifications'), state.page === 'notifications'), ib('refresh', 'Refresh example data', () => notify(state.offline ? 'Offline preview. Changes stay in this tab.' : 'Example data is up to date.')), ib('ai', 'AI connections', () => go('ai'), state.page === 'ai'), ib('settings', 'Preferences', () => go('preferences'), state.page === 'preferences')]));
    head.querySelector('.pd-icon').classList.add('pd-sidebar-toggle');
    renderSidebar();
    panel.classList.toggle('pd-page', state.page !== 'list');
    if (state.page === 'list') renderList();
    else if (state.page === 'my') renderMy();
    else if (state.page === 'trash') renderTrash();
    else if (state.page === 'people') renderPeople();
    else if (state.page === 'ai') renderAi();
    else if (state.page === 'todo') renderTodo();
    else if (state.page === 'preferences') renderPrefs();
    else if (state.page === 'activity') panel.replaceChildren(title('Activity', 'Changes made in this demo tab.'), el('div', { class: 'pd-scroll' }, state.activity.map((text) => el('p', { class: 'pd-activity', text }))));
    else if (state.page === 'notifications') panel.replaceChildren(title('Notifications', 'Example notifications from your team.'), el('div', { class: 'pd-scroll' }, [el('p', { class: 'pd-note', text: state.notificationRead ? 'All caught up.' : 'Maya mentioned you in Full playtest with a fresh account.' }), button('Open task', () => { state.page = 'list'; state.current = 1; const t = state.lists.find((l) => l.id === 1)?.tasks.find((t) => t.comments.length); if (t) showTask(t.id); else { render(); notify('The example task has been deleted. Check Trash.'); } }), button('Mark all read', () => { state.notificationRead = true; render(); })]));
    renderDrawer();
    panel.inert = (Boolean(state.open) && window.matchMedia('(max-width: 650px)').matches) || (sidebar && window.matchMedia('(max-width: 900px)').matches);
    drawer.inert = sidebar;
    body.querySelector('.pd-scrim')?.remove();
    if (sidebar) body.append(el('button', { type: 'button', class: 'pd-scrim', 'aria-label': 'Close lists', onclick: () => { sidebar = false; render(); head.querySelector('.pd-sidebar-toggle').focus(); } }));
    status.replaceChildren(el('span', { text: state.offline ? '◌ Offline preview · Changes stay in this tab' : 'Browser demo · Nothing saves' }), el('div', {}, [button('Undo', undo, '', { disabled: !history.length }), button('Activity', () => go('activity'))]));
    for (const node of app.querySelectorAll('[data-scroll]')) { const pos = scrolls.get(node.dataset.scroll); if (pos) { node.scrollTop = pos[0]; node.scrollLeft = pos[1]; } }
    if (focusKey) [...app.querySelectorAll('[data-focus]')].find((node) => node.dataset.focus === focusKey)?.focus({ preventScroll: true });
    for (const node of document.querySelectorAll('.demo-launchers [data-demo-start]')) node.setAttribute('aria-pressed', String(node.dataset.demoStart === 'board' ? state.page === 'list' && state.board : node.dataset.demoStart === 'list' ? state.page === 'list' && !state.board : node.dataset.demoStart === 'ai' ? state.page === 'ai' : state.page === 'todo'));
  };
  document.addEventListener('click', (e) => {
    const trigger = e.target.closest('[data-demo-start]'); if (!trigger) return;
    const action = trigger.dataset.demoStart;
    if (trigger.tagName === 'A') e.preventDefault();
    if (action === 'car') {
      const owner = state.lists.find((l) => l.tasks.some((t) => t.link === 'Workspace.CarModel'));
      if (owner) { state.current = owner.id; state.page = 'list'; state.filter = ''; state.board = false; sidebar = false; showTask(owner.tasks.find((t) => t.link === 'Workspace.CarModel').id); }
      else notify('The sample car task was removed. Reset the demo to bring it back.');
    }
    else if (action === 'reset') reset();
    else { if (action === 'board') state.board = true; if (action === 'list') state.board = false; go(action === 'ai' ? 'ai' : action === 'scan' ? 'todo' : 'list'); }
    if (!app.contains(trigger) && action !== 'reset') {
      app.scrollIntoView({ behavior: window.matchMedia('(prefers-reduced-motion: reduce)').matches ? 'instant' : 'smooth', block: 'center' });
      if (!app.contains(document.activeElement)) app.focus({ preventScroll: true });
    }
  });
  app.addEventListener('keydown', (e) => {
    const typing = /INPUT|TEXTAREA|SELECT/.test(document.activeElement?.tagName);
    if (e.key === '/' && !typing && !dialog.open) { e.preventDefault(); command(); }
    if (e.key === 'Escape' && !dialog.open) { if (sidebar) { sidebar = false; render(); head.querySelector('.pd-sidebar-toggle').focus(); } else if (state.open) closeDrawer(); }
    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'z' && !typing && !dialog.open) { e.preventDefault(); undo(); }
  });
  window.matchMedia('(max-width: 900px)').addEventListener('change', render);
  render();
})();
