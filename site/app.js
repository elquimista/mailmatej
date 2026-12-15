(() => {
  /* ========================================================================
     1. macOS Light / Dark Appearance Toggle & Screenshot Switcher
     ======================================================================== */
  const root = document.documentElement;
  root.classList.add('has-js');

  const themeBtn = document.querySelector('[data-theme-toggle]');
  const themeLabel = document.querySelector('[data-theme-label]');
  const sunIcon = document.querySelector('[data-icon-sun]');
  const moonIcon = document.querySelector('[data-icon-moon]');
  const segButtons = document.querySelectorAll('[data-set-theme]');
  const mediaDark = window.matchMedia('(prefers-color-scheme: dark)');

  function currentTheme() {
    const forced = root.getAttribute('data-theme');
    if (forced === 'light' || forced === 'dark') return forced;
    return mediaDark.matches ? 'dark' : 'light';
  }

  function applyTheme(next) {
    root.setAttribute('data-theme', next);
    try { localStorage.setItem('mmj-theme', next); } catch (_) {}
    syncThemeUI();
  }

  function syncThemeUI() {
    const theme = currentTheme();
    if (themeLabel) themeLabel.textContent = theme === 'dark' ? 'Dark' : 'Light';
    if (sunIcon) sunIcon.style.display = theme === 'dark' ? 'block' : 'none';
    if (moonIcon) moonIcon.style.display = theme === 'dark' ? 'none' : 'block';
    if (themeBtn) {
      themeBtn.setAttribute(
        'aria-label',
        theme === 'dark' ? 'Switch to Light appearance' : 'Switch to Dark appearance'
      );
    }
    segButtons.forEach(btn => {
      const active = btn.getAttribute('data-set-theme') === theme;
      btn.classList.toggle('is-active', active);
      btn.setAttribute('aria-pressed', String(active));
    });
  }

  try {
    const saved = localStorage.getItem('mmj-theme');
    if (saved === 'light' || saved === 'dark') {
      root.setAttribute('data-theme', saved);
    }
  } catch (_) {}

  syncThemeUI();

  if (themeBtn) {
    themeBtn.addEventListener('click', () => {
      applyTheme(currentTheme() === 'dark' ? 'light' : 'dark');
    });
  }

  segButtons.forEach(btn => {
    btn.addEventListener('click', () => {
      const target = btn.getAttribute('data-set-theme');
      if (target === 'light' || target === 'dark') applyTheme(target);
    });
  });

  mediaDark.addEventListener('change', () => {
    if (!root.getAttribute('data-theme')) syncThemeUI();
  });

  /* ========================================================================
     2. Gentle Scroll Reveal
     ======================================================================== */
  const revealEls = document.querySelectorAll('.reveal');
  if ('IntersectionObserver' in window && !window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
    const observer = new IntersectionObserver(
      entries => {
        entries.forEach(entry => {
          if (entry.isIntersecting) {
            entry.target.classList.add('is-visible');
            observer.unobserve(entry.target);
          }
        });
      },
      { threshold: 0.1, rootMargin: '0px 0px -30px 0px' }
    );
    revealEls.forEach(el => observer.observe(el));
  } else {
    revealEls.forEach(el => el.classList.add('is-visible'));
  }
})();
