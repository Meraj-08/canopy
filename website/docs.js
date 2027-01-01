(() => {
  const $ = selector => document.querySelector(selector);
  const root = document.documentElement;
  const articles = [...document.querySelectorAll('article')];
  const topics = $('#topics');
  const topicLinks = [...topics.querySelectorAll(':scope > a')];
  const element = (tag, props, ...children) => {
    const node = Object.assign(document.createElement(tag), props);
    node.append(...children);
    return node;
  };

  // Index the written text before adding controls to it. One entry per section.
  const words = text => text.replace(/\s+/g, ' ').trim();
  const index = articles.flatMap(article => {
    const title = words(article.querySelector('h1').textContent);
    const entries = [{id:article.id, title, heading:title, text:''}];
    const walk = document.createTreeWalker(article, NodeFilter.SHOW_TEXT);
    while (walk.nextNode()) {
      const parent = walk.currentNode.parentElement;
      const h2 = parent.closest('h2');
      if (h2 && entries.at(-1).id !== h2.id) entries.push({id:h2.id, title, heading:words(h2.textContent), text:''});
      if (!parent.closest('h1, h2')) entries.at(-1).text += walk.currentNode.data;
    }
    return entries.map(entry => ({...entry, text:words(entry.text)}));
  });

  // Copy buttons, section links and scrollable tables.
  async function copy(code, button) {
    let copied = true;
    try {
      await navigator.clipboard.writeText(code.textContent);
    } catch {
      // File previews and sandboxed frames may disallow the async clipboard API.
      getSelection().selectAllChildren(code);
      try { copied = document.execCommand('copy'); } catch { copied = false; }
      button.focus({preventScroll:true});
    }
    button.textContent = copied ? 'Copied' : 'Selected';
    $('#status').textContent = copied ? 'Copied' : 'Selected. Copy it with your keyboard.';
    clearTimeout(button.timer);
    button.timer = setTimeout(() => { button.textContent = 'Copy'; $('#status').textContent = ''; }, 2500);
  }
  document.querySelectorAll('article pre').forEach(pre => {
    const button = element('button', {type:'button', className:'copy', textContent:'Copy'});
    button.onclick = () => copy(pre.querySelector('code') || pre, button);
    const block = element('div', {className:'block'});
    pre.replaceWith(block);
    block.append(pre, button);
  });
  // Without JavaScript the command sets are listed one after another.
  document.querySelectorAll('.terminal').forEach((terminal, n) => {
    const panels = [...terminal.querySelectorAll('section')];
    const bar = element('div', {className:'tabs', role:'tablist', ariaLabel:'Ways to install'});
    const tabs = panels.map((panel, i) => {
      const tab = element('button', {type:'button', role:'tab', id:`tab-${n}-${i}`, textContent:panel.ariaLabel});
      panel.id = `panel-${n}-${i}`;
      panel.setAttribute('role', 'tabpanel');
      panel.setAttribute('aria-labelledby', tab.id);
      tab.setAttribute('aria-controls', panel.id);
      tab.onclick = () => pick(i);
      return tab;
    });
    function pick(at) {
      tabs.forEach((tab, i) => {
        tab.setAttribute('aria-selected', String(i === at));
        tab.tabIndex = i === at ? 0 : -1;
        panels[i].classList.toggle('on', i === at);
      });
    }
    bar.onkeydown = event => {
      const at = tabs.indexOf(document.activeElement);
      const to = {ArrowRight:at + 1, ArrowLeft:at - 1, Home:0, End:tabs.length - 1}[event.key];
      if (to === undefined) return;
      event.preventDefault();
      const next = (to + tabs.length) % tabs.length;
      pick(next);
      tabs[next].focus();
    };
    bar.append(...tabs);
    terminal.prepend(bar);
    pick(0);
  });
  document.querySelectorAll('article table').forEach(table => {
    const scroll = element('div', {className:'scroll', tabIndex:0, role:'region', ariaLabel:'Table'});
    table.replaceWith(scroll);
    scroll.append(table);
  });
  document.querySelectorAll('article h2').forEach(h2 => {
    h2.append(element('a', {className:'anchor', href:'#' + h2.id, textContent:'#', ariaLabel:'Link to this section'}));
  });

  // One topic is open at a time. The address is #topic or #topic-section.
  const nested = element('div', {className:'sections'});
  const sectionLists = [$('.toc .sections'), nested];
  let current;
  function focus(heading) {
    heading.tabIndex = -1;
    heading.focus({preventScroll:true});
  }
  function open(article) {
    current = article;
    for (const item of articles) item.classList.toggle('open', item === article);
    const at = topicLinks.findIndex(link => link.hash === '#' + article.id);
    topicLinks.forEach((link, i) => i === at ? link.setAttribute('aria-current', 'page') : link.removeAttribute('aria-current'));
    topicLinks[at].after(nested);
    const sections = index.filter(entry => entry.id !== article.id && article.contains(document.getElementById(entry.id)));
    for (const list of sectionLists) {
      list.replaceChildren(...sections.map(({id, heading}) => element('a', {href:'#' + id, textContent:heading})));
    }
    $('.pager').replaceChildren(...[[at - 1, 'Previous', 'previous'], [at + 1, 'Next', 'next']]
      .filter(([i]) => topicLinks[i])
      .map(([i, label, className]) => element('a', {className, href:topicLinks[i].hash},
        element('span', {textContent:label}), topicLinks[i].textContent)));
    document.title = index.find(entry => entry.id === article.id).title + ' — Canopy docs';
  }
  function linked() {
    let id = '';
    try { id = decodeURIComponent(location.hash.slice(1)); } catch { /* A malformed address opens the first topic. */ }
    return document.getElementById(id);
  }
  function route() {
    const target = linked();
    const article = target?.closest('article') || articles[0];
    const first = !current;
    const changed = article !== current;
    if (changed) open(article);
    const saved = history.state?.y;
    if (saved !== undefined) {
      const restore = () => scrollTo({top:saved, behavior:'instant'});
      restore();
      if (first) document.fonts.ready.then(restore); // The font can change line breaks.
    }
    else if (changed && target && target !== article) target.scrollIntoView({behavior:'instant'});
    else if (changed) scrollTo({top:0, behavior:'instant'});
    // In the same topic the browser has already followed the link.
    if (changed && !first) focus(target && target !== article ? target : article.querySelector('h1'));
    spy();
  }
  // Topics replace each other, so the browser cannot restore the old position alone.
  function remember() {
    try { history.replaceState({y:scrollY}, ''); } catch { /* Some embedded previews block history. */ }
  }
  try { history.scrollRestoration = 'manual'; } catch { /* Same. */ }

  function spy() {
    const headings = [...current.querySelectorAll('h2')];
    const line = $('.bar').offsetHeight + 60;
    let active = headings.findLast(h2 => h2.getBoundingClientRect().top <= line);
    // Short last sections never reach the line. At the end, prefer the one that was chosen.
    if (scrollY > 0 && innerHeight + scrollY >= root.scrollHeight - 2) {
      const chosen = linked();
      active = headings.includes(chosen) && chosen.getBoundingClientRect().top > 0 ? chosen : headings.at(-1);
    }
    for (const link of document.querySelectorAll('.sections a')) {
      if (active && link.hash === '#' + active.id) link.setAttribute('aria-current', 'location');
      else link.removeAttribute('aria-current');
    }
  }
  let frame, settle;
  addEventListener('scroll', () => {
    cancelAnimationFrame(frame);
    frame = requestAnimationFrame(spy);
    clearTimeout(settle);
    settle = setTimeout(remember, 150);
  }, {passive:true});
  addEventListener('resize', spy);
  addEventListener('hashchange', () => { clearTimeout(settle); route(); });
  document.addEventListener('click', event => {
    if (event.target.closest('a')) { clearTimeout(settle); remember(); }
  }, true);
  // Previews that inject this page resolve # links against their own address.
  if (location.protocol === 'about:') document.addEventListener('click', event => {
    const link = event.target.closest('a[href^="#"]');
    if (link && !event.defaultPrevented) { event.preventDefault(); location.hash = link.hash; }
  });
  $('.skip').onclick = event => {
    event.preventDefault();
    focus(current.querySelector('h1'));
  };

  const menu = $('.menu');
  function expandMenu(expand) {
    topics.classList.toggle('open', expand);
    menu.setAttribute('aria-expanded', String(expand));
    $('main').inert = expand;
  }
  menu.onclick = () => {
    const expand = !topics.classList.contains('open');
    expandMenu(expand);
    if (!expand) return;
    topics.scrollTop = 0;
    const link = topics.querySelector('[aria-current=page]');
    link.focus({preventScroll:true});
    if (link.getBoundingClientRect().bottom > innerHeight) link.scrollIntoView({block:'center', behavior:'instant'});
  };
  topics.addEventListener('click', event => { if (event.target.closest('a')) expandMenu(false); });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && topics.classList.contains('open')) { expandMenu(false); menu.focus(); }
  });
  matchMedia('(min-width:821px)').addEventListener('change', () => expandMenu(false));

  const theme = $('.theme');
  function paint(name) {
    root.dataset.theme = name;
    theme.setAttribute('aria-pressed', String(name === 'dark'));
  }
  paint(root.dataset.theme);
  theme.onclick = () => {
    paint(root.dataset.theme === 'dark' ? 'light' : 'dark');
    try { localStorage.setItem('canopy-theme', root.dataset.theme); } catch { /* Lasts for this visit. */ }
  };

  const search = $('#search');
  const input = search.querySelector('input');
  const results = $('#results');
  const common = new Set('a an and are can do does for how i in is it my of on or the to what where why with'.split(' '));
  const plain = text => text.toLowerCase().replace(/[’‘]/g, "'");
  function highlight(text, terms) {
    const pattern = terms.map(term => term.replace(/[.*+?^${}()|[\]\\]/g, '\\$&').replaceAll("'", "['’‘]")).join('|');
    return pattern ? text.split(new RegExp('(' + pattern + ')', 'i')).map((part, i) => i % 2 ? element('mark', {textContent:part}) : part) : [text];
  }
  function excerpt(text, terms) {
    const found = terms.map(term => plain(text).indexOf(term)).filter(at => at >= 0);
    let from = Math.max(0, (found.length ? Math.min(...found) : 0) - 32);
    if (from) from = text.indexOf(' ', from) + 1;
    return (from ? '… ' : '') + text.slice(from, from + 130);
  }
  function choose(option) {
    for (const item of results.children) item.setAttribute('aria-selected', String(item === option));
    if (option) {
      input.setAttribute('aria-activedescendant', option.id);
      option.scrollIntoView({block:'nearest', behavior:'instant'});
    } else input.removeAttribute('aria-activedescendant');
  }
  function look() {
    const typed = plain(input.value).split(/\s+/).filter(Boolean);
    const useful = typed.filter(term => !common.has(term));
    const terms = useful.length ? useful : typed;
    const matches = terms.length
      ? index.map(entry => {
          const heading = plain(entry.heading), all = plain(entry.title + ' ' + entry.heading + ' ' + entry.text);
          const score = terms.every(term => all.includes(term)) &&
            terms.reduce((sum, term) => sum + (heading.startsWith(term) ? 12 : heading.includes(term) ? 8 :
              plain(entry.title).includes(term) ? 3 : 1), entry.heading === entry.title ? 2 : 0);
          return {...entry, score};
        }).filter(entry => entry.score).sort((a, b) => b.score - a.score).slice(0, 8)
      : index.filter(entry => entry.heading === entry.title);
    results.replaceChildren(...matches.map((entry, i) => {
      const option = element('a', {id:'result-' + i, href:'#' + entry.id, role:'option', tabIndex:-1});
      if (entry.heading !== entry.title) option.append(element('small', {textContent:entry.title}));
      option.append(element('b', {}, ...highlight(entry.heading, terms)),
        element('span', {}, ...highlight(excerpt(entry.text, terms), terms)));
      return option;
    }));
    results.scrollTop = 0;
    input.setAttribute('aria-expanded', String(matches.length > 0));
    $('.empty').textContent = matches.length ? '' : 'Nothing found for “' + input.value.trim() + '”. Try another word.';
    choose(results.firstElementChild);
  }
  function startSearch() {
    if (search.open) return;
    expandMenu(false);
    input.value = '';
    look();
    search.showModal();
    input.focus();
  }
  $('.find').onclick = startSearch;
  search.querySelector('.field button').onclick = () => search.close();
  search.addEventListener('click', event => { if (event.target === search) search.close(); });
  input.oninput = look;
  input.onkeydown = event => {
    if (event.isComposing) return;
    const step = {ArrowDown:1, ArrowUp:-1}[event.key];
    const options = [...results.children];
    const at = options.findIndex(option => option.getAttribute('aria-selected') === 'true');
    if (step && options.length) {
      event.preventDefault();
      choose(options[(at + step + options.length) % options.length]);
    } else if (event.key === 'Enter') {
      event.preventDefault();
      options[at]?.click();
    }
  };
  results.addEventListener('pointermove', event => {
    const option = event.target.closest('a');
    if (option && option.getAttribute('aria-selected') !== 'true') choose(option);
  });
  results.addEventListener('click', event => {
    const option = event.target.closest('a');
    if (!option || event.metaKey || event.ctrlKey || event.shiftKey) return;
    search.close();
    // Closing returns focus to the page. Move it to the section that was picked.
    const target = document.getElementById(option.hash.slice(1));
    setTimeout(() => focus(target.matches('article') ? target.querySelector('h1') : target));
  });
  if (!/Mac|iPhone|iPad/.test(navigator.platform)) $('.find kbd').textContent = 'Ctrl K';
  document.addEventListener('keydown', event => {
    const typing = event.target.closest?.('input, textarea, [contenteditable]');
    if ((event.metaKey || event.ctrlKey) && !event.altKey && !event.shiftKey && event.key.toLowerCase() === 'k') {
      event.preventDefault();
      if (search.open) search.close(); else startSearch();
    } else if (event.key === '/' && !typing && !event.metaKey && !event.ctrlKey && !event.altKey) {
      event.preventDefault();
      startSearch();
    }
  });

  route();
})();
