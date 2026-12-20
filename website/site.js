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

  // A synthetic waveform only. No microphone, media or network APIs.
  const wave = $('#wave');
  const phrases = [
    ['Canopy, scroll down.', 'कैनोपी, नीचे स्क्रॉल करो।'],
    ['Canopy, open Calculator.', 'कैनोपी, कैलकुलेटर खोलो।'],
    ['Canopy, zoom out.', 'कैनोपी, ज़ूम आउट।']
  ];
  let phrase = 0, language = 0;
  function drawVoice() {
    $('#phrase').lang = language ? 'hi' : 'en';
    $('#phrase').textContent = '“' + phrases[phrase][language] + '”';
    const seed = phrase * 3 + language;
    const bars = document.createDocumentFragment();
    for (let i = -92; i <= 92; i++) {
      const bar = document.createElement('i');
      const x = Math.abs(i) / 92;
      const volume = Math.abs(Math.sin(i * 2.12 + seed) * Math.cos(i * .22 - seed));
      bar.style.height = (3 + (1 - x) * (12 + volume * 91)) + '%';
      bar.style.background = 'hsl(' + (22 - x * 175) + ' 92% ' + (76 + 10 * x) + '%)';
      bar.style.animationDelay = (x * .44) + 's';
      bars.append(bar);
    }
    wave.replaceChildren(bars);
  }
  selector('.lang', index => { language = index; drawVoice(); });
  function step(delta) {
    phrase = (phrase + delta + phrases.length) % phrases.length;
    drawVoice();
  }
  $('#previous').onclick = () => step(-1);
  $('#next').onclick = () => step(1);
  drawVoice();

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

  const effects = [
    'Pip previews a scroll. The article stays where you left it.',
    'Pip points out the scrollbar in the active window. You move it yourself.',
    'Canopy scrolls the selected article through Accessibility if the app supports it. Focus stays put.',
    'Canopy can focus the window and scroll using input. Drive requires explicit consent and a working input monitor.'
  ];
  selector('.modes', (index, button) => {
    const label = document.createElement('b');
    label.textContent = button.querySelector('strong').textContent + '.';
    $('#effect').replaceChildren(label, ' ' + effects[index]);
  });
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
