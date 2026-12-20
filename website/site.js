(() => {
  const $ = selector => document.querySelector(selector);
  const home = $('#home');
  const handbook = $('#handbook');
  const guides = [...handbook.querySelectorAll('article')];
  const homeTitle = document.title;
  function showPage() {
    const id = location.hash.slice(1);
    const page = guides.find(article => article.id === id);
    if (!page && !home.hidden) return; // Regular section links use browser scrolling.
    home.hidden = Boolean(page);
    handbook.hidden = !page;
    for (const article of guides) article.hidden = article !== page;
    if (page) {
      const heading = page.querySelector('h1');
      document.title = heading.textContent + ' — Canopy';
      heading.focus({preventScroll:true});
      window.scrollTo({top:0, behavior:'instant'});
    } else {
      document.title = homeTitle;
      // The section was hidden when the browser tried to follow this anchor.
      const target = document.getElementById(id);
      const section = home.contains(target) ? target : $('#top');
      if (!section.hasAttribute('tabindex')) section.tabIndex = -1;
      section.focus({preventScroll:true});
      section.scrollIntoView({behavior:'instant'});
    }
  }
  window.addEventListener('hashchange', showPage);
  showPage();

  const menu = $('#navigation');
  const burger = $('.burger');
  function expandMenu(open) {
    menu.classList.toggle('open', open);
    burger.setAttribute('aria-expanded', String(open));
  }
  burger.addEventListener('click', () => {
    const open = !menu.classList.contains('open');
    expandMenu(open);
    if (open) menu.querySelector('a').focus({preventScroll:true});
  });
  document.addEventListener('click', e => {
    if (!burger.contains(e.target)) expandMenu(false);
  });
  document.addEventListener('keydown', e => {
    if (e.key === 'Escape' && menu.classList.contains('open')) {
      expandMenu(false);
      burger.focus();
    }
  });
  document.addEventListener('focusin', e => {
    if (!menu.contains(e.target) && !burger.contains(e.target)) expandMenu(false);
  });

  function frameDemo() {
    const screen = $('#canopy-demo .cd-screen');
    const target = screen.offsetHeight > window.innerHeight ? $('.cd-panel') : screen;
    target.scrollIntoView({block:'center'});
  }
  $('#play-demo').addEventListener('click', () => {
    window.canopyDemo.play();
    frameDemo();
  });
  $('#demo').addEventListener('click', e => {
    if (e.target.closest('[data-next]')) frameDemo();
  });

  const dialog = $('#install');
  const copy = $('#copy');
  copy.setAttribute('aria-live','polite');
  let timer;
  let copyRequest = 0;
  document.querySelectorAll('[data-install]').forEach(button => button.addEventListener('click', () => {
    ++copyRequest;
    clearTimeout(timer);
    copy.textContent = 'Copy commands';
    const selection = window.getSelection();
    if ($('#cmd').contains(selection.anchorNode)) selection.removeAllRanges();
    dialog.showModal();
    dialog.scrollTop = 0;
  }));
  document.querySelectorAll('dialog').forEach(modal => {
    modal.querySelector('.dismiss').onclick = () => modal.close();
    modal.addEventListener('click', e => {
      const rect = modal.getBoundingClientRect();
      if (e.target === modal && (e.clientX < rect.left || e.clientX > rect.right ||
          e.clientY < rect.top || e.clientY > rect.bottom)) modal.close();
    });
  });
  copy.onclick = async () => {
    const request = ++copyRequest;
    const code = $('#cmd');
    try {
      await navigator.clipboard.writeText(code.textContent);
      if (!dialog.open || request !== copyRequest) return;
      copy.textContent = 'Copied';
    } catch {
      if (!dialog.open || request !== copyRequest) return;
      // File previews and sandboxed frames may disallow the async clipboard API.
      const selection = window.getSelection();
      selection.selectAllChildren(code);
      let copied = false;
      try { copied = document.execCommand('copy'); } catch { /* Keep commands selected. */ }
      copy.textContent = copied ? 'Copied' : 'Selected — copy manually';
    }
    clearTimeout(timer);
    timer = setTimeout(() => { copy.textContent = 'Copy commands'; }, 3000);
  };

  const captions = [
    $('figcaption span').textContent,
    'Open the Workspace to finish a draft you started with Pip, or return to a saved conversation in the sidebar.',
    'Look back at a request and its outcome. Check which steps were verified and which still need a closer look.'
  ];
  const shots = [...document.querySelectorAll('.shot img')];
  const shot = $('.shot');
  const zoom = $('#zoom');
  function selector(group, onPick) {
    const buttons = [...document.querySelectorAll(group+' button')];
    buttons.forEach((button, index) => {
      button.addEventListener('click', () => {
        buttons.forEach(item => item.setAttribute('aria-pressed', String(item === button)));
        onPick(index,button);
      });
    });
  }
  selector('.choices', (index,button) => {
    shots.forEach((img,i) => { img.hidden = index !== i; });
    shot.setAttribute('aria-label', 'Enlarge '+button.textContent+' preview');
    $('figcaption span').textContent = captions[index];
  });
  shot.addEventListener('click', () => {
    const img = shots.find(item => !item.hidden);
    const enlarged = zoom.querySelector('img');
    enlarged.src = img.src;
    enlarged.alt = img.alt;
    zoom.showModal();
  });

  const people = $('#people');
  const stories = [...people.querySelectorAll('article')];
  const pages = [...people.querySelectorAll('.pager [aria-pressed]')];
  let current = 0;
  const wrap = index => (index + stories.length) % stories.length;
  function showStory(index) {
    if (index !== current) people.style.setProperty('--slide', index > current ? '28px' : '-28px');
    current = wrap(index);
    stories.forEach((story, i) => {
      story.hidden = i !== current;
      pages[i].setAttribute('aria-pressed', String(i === current));
    });
    for (const delta of [-1, 1]) {
      const preview = delta < 0 ? $('#back-story') : $('#forward-story');
      const target = wrap(current + delta);
      preview.dataset.photo = target;
      preview.setAttribute('aria-label', 'Read ' + pages[target].getAttribute('aria-label'));
    }
  }
  pages.forEach((page, index) => page.onclick = () => showStory(index));
  $('#back-story').onclick = $('.pager button:first-child').onclick = () => showStory(current - 1);
  $('#forward-story').onclick = $('.pager button:last-child').onclick = () => showStory(current + 1);
  people.addEventListener('keydown', event => {
    if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return;
    event.preventDefault();
    showStory(current + (event.key === 'ArrowLeft' ? -1 : 1));
    if (pages.includes(event.target)) pages[current].focus({preventScroll:true});
  });
  const album = $('.portraits');
  let swipeStart;
  album.onpointerdown = event => {
    if (!event.isPrimary || event.button !== 0) return;
    album.setPointerCapture(event.pointerId);
    swipeStart = { x: event.clientX, y: event.clientY };
  };
  album.onpointercancel = () => { swipeStart = null; };
  album.onpointerup = event => {
    if (!swipeStart || !event.isPrimary) return;
    const dx = event.clientX - swipeStart.x;
    if (Math.abs(dx) > Math.max(36, Math.abs(event.clientY - swipeStart.y))) {
      showStory(current + (dx > 0 ? -1 : 1));
    }
    swipeStart = null;
  };
  showStory(0);

  const scenes = [
    ['“Open TextEdit left and Safari right.”', 'Put your packing list beside the trail guide.', 'Arrange windows', 'TextEdit and Safari now sit side by side.'],
    ['“Scroll down.”', 'Find the weather advice further down the trail guide.', 'Scroll down', 'The guide moved down to the lookout and weather tips.'],
    ['“Add rain jackets to the list.”', 'Inspect the exact text before it goes into TextEdit.', 'Review edit', 'Added “Rain jackets” to the sample packing list.']
  ];
  const desk = $('#desk'), run = $('#run'), decline = $('#decline');
  const reset = $('#reset-scene');
  const sceneButtons = [...document.querySelectorAll('.scenes button')];
  const nextLabels = ['Next: Scroll', 'Next: Edit', 'Start over'];
  function scene(index, state = 'ready') {
    const [request, hint, action, result] = scenes[index];
    const review = state === 'review', done = state === 'done';
    desk.dataset.scene = index;
    desk.dataset.state = state;
    $('#app').textContent = index === 1 ? 'Safari' : 'TextEdit';
    $('#added').hidden = !(index === 2 && done);
    $('#request').textContent = review ? 'Add “Rain jackets” to Lake day?' : request;
    $('#outcome').textContent = review ? 'TextEdit · One new line at the end of the list.' :
      done ? result : state === 'declined' ? 'Declined. Your sample note is unchanged.' : hint;
    decline.hidden = !review;
    reset.hidden = !done;
    run.textContent = review ? 'Approve edit' : done ? nextLabels[index] : action;
    if (review) decline.focus({preventScroll:true});
  }
  selector('.scenes', index => scene(index));
  run.onclick = () => {
    const index = Number(desk.dataset.scene);
    if (desk.dataset.state === 'done') {
      sceneButtons[(index + 1) % scenes.length].click();
    } else {
      scene(index, index === 2 && desk.dataset.state !== 'review' ? 'review' : 'done');
    }
    if (desk.getBoundingClientRect().top < 0 && desk.offsetHeight <= innerHeight) {
      desk.scrollIntoView({block:'center'});
    }
  };
  reset.onclick = () => { scene(Number(desk.dataset.scene)); run.focus({preventScroll:true}); };
  decline.onclick = () => { scene(2, 'declined'); run.focus({preventScroll:true}); };

  const modes = [...document.querySelectorAll('.modes button')];
  const selectMode = mode => {
    for (const button of modes) button.setAttribute('aria-pressed', String(button === mode));
  };
  let lastPointer;
  for (const mode of modes) {
    mode.onclick = () => selectMode(mode);
    // Scrolling or resizing can send pointerenter under a stationary mouse.
    // Only deliberate movement should replace a keyboard or touch selection.
    mode.onpointermove = event => {
      if (event.pointerType !== 'mouse') return;
      const {clientX:x, clientY:y} = event;
      if (lastPointer?.x === x && lastPointer.y === y && !event.movementX && !event.movementY) return;
      lastPointer = {x, y};
      if (mode.getAttribute('aria-pressed') !== 'true' && matchMedia('(min-width: 901px)').matches) {
        selectMode(mode);
      }
    };
    mode.onkeydown = event => {
      const step = {ArrowLeft:-1, ArrowRight:1, ArrowUp:-1, ArrowDown:1}[event.key];
      if (!step) return;
      event.preventDefault();
      const next = modes[(modes.indexOf(mode) + step + modes.length) % modes.length];
      next.focus();
      selectMode(next);
    };
  }
  const local = $('#local'), share = $('#share');
  const on = toggle => toggle.getAttribute('aria-checked') === 'true';
  for (const toggle of [local, share]) {
    toggle.onclick = () => {
      toggle.setAttribute('aria-checked', String(!on(toggle)));
      $('#route').textContent = on(local) ? 'Local planner' : 'Hosted planner example';
      $('#payload').textContent = (on(local)
        ? 'Your request and available app context stay on this Mac.'
        : 'A hosted planner may receive your request and sanitized control labels.') +
        (!on(share) ? ' No window image.' : on(local)
          ? ' A shared window image stays local too.'
          : ' It may also receive an image of the shared window.');
    };
  }
})();

(() => {
  const guide = document.querySelector('#guide');
  const frame = guide.querySelector('.gd-frame');
  const range = frame.querySelector('input');
  function reveal() {
    frame.style.setProperty('--reveal', range.value + '%');
    range.setAttribute('aria-valuetext', range.value === '0' ? 'Before, no guidance' : range.value + '% with Guide');
  }
  range.addEventListener('input', reveal);
  guide.querySelectorAll('[data-reveal]').forEach(button => {
    button.addEventListener('click', () => {
      range.value = button.dataset.reveal;
      reveal();
    });
  });
  reveal();
})();
