/**
 * "Look up metadata" support for the Add Song and Add Song Catalog forms.
 *
 * Fills empty fields only: the user's own entries are never overwritten.
 * Musical key is not supplied by the key-less providers, so it is left alone.
 */
(function () {
  'use strict';

  var LOOKUP_URL = '/api/lookup_song';
  var REQUEST_TIMEOUT_MS = 10000;
  var FIELDS = [
    { name: 'artist', label: 'Artist' },
    { name: 'album', label: 'Album' },
    { name: 'year', label: 'Year' },
    { name: 'genre', label: 'Genre' },
    { name: 'duration', label: 'Duration' },
    { name: 'tempo', label: 'BPM' }
  ];

  var SOURCE_NAMES = { itunes: 'iTunes', deezer: 'Deezer' };

  function describeSources(sources) {
    return (sources || []).map(function (source) {
      return SOURCE_NAMES[source] || source;
    }).join(' + ');
  }

  function inputFor(form, fieldName) {
    return form.querySelector('[name$="[' + fieldName + ']"]');
  }

  function setStatus(form, text, type) {
    var status = form.querySelector('[data-lookup-status]');
    if (!status) return;

    status.textContent = '';
    status.className = 'lookup-status' + (type ? ' lookup-status-' + type : '');
    status.appendChild(document.createTextNode(text));
  }

  function clearStatus(form) {
    var status = form.querySelector('[data-lookup-status]');
    if (!status) return;

    status.textContent = '';
    status.className = 'lookup-status';
  }

  function fillIfEmpty(input, value) {
    if (!input || value === null || value === undefined) return false;
    if (String(value).trim() === '') return false;
    if (input.value.trim() !== '') return false;

    input.value = value;
    input.dispatchEvent(new Event('input', { bubbles: true }));
    input.dispatchEvent(new Event('change', { bubbles: true }));
    return true;
  }

  function applyCandidate(form, candidate) {
    var filled = [];

    FIELDS.forEach(function (field) {
      if (fillIfEmpty(inputFor(form, field.name), candidate[field.name])) {
        filled.push(field.label);
      }
    });

    return filled;
  }

  function describeCandidate(candidate) {
    var parts = [candidate.title || 'Untitled'];
    if (candidate.artist) parts.push(candidate.artist);
    if (candidate.album) parts.push(candidate.album);
    return parts.join(' — ');
  }

  function renderAlternatives(form, candidates, applyAndReport) {
    var status = form.querySelector('[data-lookup-status]');
    if (!status || candidates.length === 0) return;

    var wrapper = document.createElement('div');
    wrapper.className = 'lookup-alternatives';

    var label = document.createElement('span');
    label.className = 'lookup-alternatives-label';
    label.textContent = 'Other matches:';
    wrapper.appendChild(label);

    candidates.forEach(function (candidate) {
      var button = document.createElement('button');
      button.type = 'button';
      button.className = 'lookup-alternative';
      button.textContent = describeCandidate(candidate);
      button.addEventListener('click', function () {
        applyAndReport(form, candidate);
      });
      wrapper.appendChild(button);
    });

    status.appendChild(wrapper);
  }

  function reportCandidate(form, candidate, remaining) {
    var filled = applyCandidate(form, candidate);
    var message;

    if (filled.length > 0) {
      message = 'Filled from ' + describeSources(candidate.sources) + ': ' + filled.join(', ') + '.';
    } else {
      message = 'Song found, but every available field is already filled.';
    }

    message += ' Key is not available from this lookup — enter it manually.';

    setStatus(form, message, 'success');
    renderAlternatives(form, remaining || [], reportCandidate);
  }

  function lookup(form, button) {
    var titleInput = inputFor(form, 'title');
    var artistInput = inputFor(form, 'artist');
    var title = titleInput ? titleInput.value.trim() : '';
    var artist = artistInput ? artistInput.value.trim() : '';

    if (!title) {
      setStatus(form, 'Enter a song title first.', 'error');
      if (titleInput) titleInput.focus();
      return;
    }

    var originalLabel = button.textContent;
    var params = new URLSearchParams({ title: title });
    if (artist) params.append('artist', artist);

    var controller = new AbortController();
    var timer = setTimeout(function () { controller.abort(); }, REQUEST_TIMEOUT_MS);

    button.disabled = true;
    button.textContent = 'Looking up…';
    setStatus(form, 'Searching Deezer and iTunes…', 'info');

    fetch(LOOKUP_URL + '?' + params.toString(), {
      headers: { 'Accept': 'application/json' },
      credentials: 'same-origin',
      signal: controller.signal
    })
      .then(function (response) {
        return response.json().then(function (body) {
          return { ok: response.ok, body: body };
        });
      })
      .then(function (result) {
        var candidates = (result.body && result.body.candidates) || [];

        if (!result.ok || candidates.length === 0) {
          var error = (result.body && result.body.error) || 'No matching song found. Enter the details manually.';
          setStatus(form, error, 'error');
          return;
        }

        reportCandidate(form, candidates[0], candidates.slice(1));
      })
      .catch(function (error) {
        if (error && error.name === 'AbortError') {
          setStatus(form, 'Lookup timed out. Please try again.', 'error');
        } else {
          setStatus(form, 'Lookup failed. Please try again.', 'error');
        }
      })
      .finally(function () {
        clearTimeout(timer);
        button.disabled = false;
        button.textContent = originalLabel;
      });
  }

  function init() {
    var buttons = document.querySelectorAll('[data-song-lookup]');

    Array.prototype.forEach.call(buttons, function (button) {
      button.addEventListener('click', function (event) {
        event.preventDefault();
        var form = button.closest('form');
        if (!form) return;

        clearStatus(form);
        lookup(form, button);
      });
    });
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init);
  } else {
    init();
  }
})();
