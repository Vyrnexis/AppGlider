// Use Graphite on first visit and share the reader's choice across the site.
(function () {
  'use strict';

  var key = 'appglider-theme';
  var button = document.getElementById('theme-toggle');

  function apply(light) {
    var mode = light ? 'light' : 'dark';
    var next = light ? 'Dark' : 'Light';
    document.documentElement.setAttribute('data-theme', mode);
    document.querySelector('meta[name="theme-color"]').content = light ? '#f5f6ef' : '#14191b';
    var logo = document.querySelector('.brand img');
    var url = new URL(logo.src);
    url.pathname = light ? '/assets/appglider-icon-light.svg' : '/assets/appglider-icon.svg';
    logo.src = url.href;
    document.querySelectorAll('.panels img').forEach(function (img) {
      img.src = img.dataset[mode];
    });
    button.textContent = next;
    button.setAttribute('aria-label', 'Switch to ' + next.toLowerCase() + ' theme');
  }

  var saved;
  try { saved = localStorage.getItem(key); } catch (err) { /* storage unavailable */ }
  apply(saved === 'light');
  button.hidden = false;
  button.addEventListener('click', function () {
    apply(document.documentElement.dataset.theme !== 'light');
    try { localStorage.setItem(key, document.documentElement.dataset.theme); } catch (err) { /* private browsing */ }
  });
}());
