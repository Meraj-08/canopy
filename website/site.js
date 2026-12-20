(() => {
  const $ = selector => document.querySelector(selector);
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

  const wave = $('#wave');
  for (let i=0; i<57; i++) {
    const bar = document.createElement('i');
    const envelope = Math.sin(i * Math.PI / 56);
    const volume = Math.abs(Math.sin(i * 4.5) * Math.cos(i * .31));
    bar.style.setProperty('--bar', (6 + envelope * (14 + volume * 80)) + '%');
    bar.style.setProperty('--delay', (i * 9) + 'ms');
    wave.append(bar);
  }
  selector('.lang', index => {
    const text = $('#phrase');
    text.lang = index ? 'hi' : 'en';
    text.textContent = index ? '“कैनोपी, नीचे स्क्रॉल करो।”' : '“Canopy, scroll down.”';
    wave.classList.remove('active');
    requestAnimationFrame(() => requestAnimationFrame(() => wave.classList.add('active')));
  });
})();
