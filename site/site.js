(function () {
  'use strict';

  var REPO = 'Vyrnexis/AppGlider';
  var API = 'https://api.github.com/repos/' + REPO + '/releases/latest';
  var CACHE_KEY = 'appglider-latest-release';

  // Keep the tour and installer independent. Without JS both install methods are visible.
  document.querySelectorAll('[role="tablist"]').forEach(function (list) {
    var tabs = Array.from(list.querySelectorAll('[role="tab"]'));
    var vertical = list.getAttribute('aria-orientation') === 'vertical';

    function select(tab) {
      tabs.forEach(function (item) {
        var active = item === tab;
        item.setAttribute('aria-selected', String(active));
        item.tabIndex = active ? 0 : -1;
        if (item.dataset.guide) document.getElementById(item.dataset.guide).hidden = !active;
        document.getElementById(item.getAttribute('aria-controls')).hidden = !active;
      });
    }

    tabs.forEach(function (tab, i) {
      var panel = document.getElementById(tab.getAttribute('aria-controls'));
      panel.setAttribute('role', 'tabpanel');
      panel.setAttribute('aria-labelledby', tab.id);
      panel.tabIndex = 0;
      tab.addEventListener('click', function () { select(tab); });
      tab.addEventListener('keydown', function (event) {
        var next;
        if (event.key === (vertical ? 'ArrowDown' : 'ArrowRight')) next = (i + 1) % tabs.length;
        else if (event.key === (vertical ? 'ArrowUp' : 'ArrowLeft')) next = (i + tabs.length - 1) % tabs.length;
        else if (event.key === 'Home') next = 0;
        else if (event.key === 'End') next = tabs.length - 1;
        else return;
        event.preventDefault();
        select(tabs[next]);
        tabs[next].focus();
      });
    });
    select(tabs[0]);
    list.hidden = false;
  });

  // Copy buttons: shown only when scripting is available.
  var status = document.createElement('div');
  status.className = 'sr-status';
  status.setAttribute('role', 'status');
  document.body.appendChild(status);

  function copyText(text) {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      return navigator.clipboard.writeText(text);
    }
    return new Promise(function (resolve, reject) {
      var area = document.createElement('textarea');
      area.value = text;
      area.setAttribute('readonly', '');
      area.className = 'sr-status';
      document.body.appendChild(area);
      area.select();
      var ok = false;
      try { ok = document.execCommand('copy'); } catch (err) { ok = false; }
      document.body.removeChild(area);
      if (ok) resolve(); else reject(new Error('copy failed'));
    });
  }

  Array.prototype.forEach.call(document.querySelectorAll('.copy'), function (button) {
    button.hidden = false;
    var label = button.textContent;
    button.addEventListener('click', function () {
      var code = document.getElementById(button.getAttribute('data-copy'));
      if (!code) return;
      copyText(code.textContent).then(function () {
        button.textContent = 'Copied';
        status.textContent = 'Copied to the clipboard.';
      }, function () {
        button.textContent = 'Press Ctrl+C';
        status.textContent = 'Could not copy. Select the text and copy it.';
      });
      window.setTimeout(function () { button.textContent = label; status.textContent = ''; }, 2000);
    });
  });

  // Version & asset info: taken from the latest release when it can be read.
  var downloads = document.querySelectorAll('[data-download]');
  var sums = document.querySelector('[data-sums]');
  var releasePage = document.querySelector('[data-release-page]');
  var versionLine = document.querySelector('[data-version-line]');
  var codeChmod = document.getElementById('code-chmod');
  var codeRun = document.getElementById('code-run');

  function formatMb(bytes) {
    if (typeof bytes !== 'number' || bytes <= 0) return '';
    return (bytes / (1024 * 1024)).toFixed(1) + ' MB';
  }

  function show(version, appImageUrl, appImageName, sizeBytes, sumsUrl, pageUrl) {
    var sizeText = formatMb(sizeBytes);
    Array.prototype.forEach.call(downloads, function (a) {
      if (appImageUrl) a.href = appImageUrl;
    });
    if (appImageName && /^[A-Za-z0-9._-]+$/.test(appImageName)) {
      if (codeChmod) codeChmod.textContent = 'chmod +x ' + appImageName;
      if (codeRun) codeRun.textContent = './' + appImageName;
    }
    if (sums && sumsUrl) sums.href = sumsUrl;
    if (releasePage && pageUrl) releasePage.href = pageUrl;
    if (versionLine) {
      versionLine.textContent = 'v' + version + (sizeText ? ' · ' + sizeText : '');
    }
  }

  function apply(release) {
    var version = String(release.tag_name || '').replace(/^v/, '');
    var appImage = null;
    var sumsAsset = null;
    (release.assets || []).forEach(function (asset) {
      if (!appImage && /^AppGlider-.*-x86_64\.AppImage$/.test(asset.name)) appImage = asset;
      if (!sumsAsset && asset.name === 'SHA256SUMS.txt') sumsAsset = asset;
    });
    var prefix = 'https://github.com/' + REPO + '/';
    function ok(asset) { return asset && typeof asset.browser_download_url === 'string' && asset.browser_download_url.indexOf(prefix) === 0; }
    var page = typeof release.html_url === 'string' && release.html_url.indexOf(prefix) === 0 ? release.html_url : null;
    if (!version || !ok(appImage)) return false;
    show(version, appImage.browser_download_url, appImage.name, appImage.size,
      ok(sumsAsset) ? sumsAsset.browser_download_url : page, page);
    return true;
  }

  var cached = null;
  try { cached = JSON.parse(sessionStorage.getItem(CACHE_KEY) || 'null'); } catch (err) { cached = null; }
  if (cached && apply(cached)) return;

  if (!window.fetch) return;
  fetch(API, { headers: { Accept: 'application/vnd.github+json' } })
    .then(function (response) { if (!response.ok) throw new Error('HTTP ' + response.status); return response.json(); })
    .then(function (release) {
      if (apply(release)) {
        try {
          sessionStorage.setItem(CACHE_KEY, JSON.stringify({
            tag_name: release.tag_name,
            html_url: release.html_url,
            assets: (release.assets || []).map(function (a) {
              return { name: a.name, size: a.size, browser_download_url: a.browser_download_url };
            })
          }));
        } catch (err) { /* storage unavailable */ }
      }
    })
    .catch(function () { /* keep the fallback links */ });
}());
