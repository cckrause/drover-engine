// The functions the engine calls in the browser. They only pass data to and
// from `Module.drover`, which the page provides (web/page.js).

addToLibrary({
  drover_installer_show__deps: ['$UTF8ToString'],
  drover_installer_show: (html, length) => {
    Module.drover.installerShow(UTF8ToString(html, length));
  },

  drover_installer_hide: () => {
    Module.drover.installerHide();
  },

  drover_installer_state__deps: ['$UTF8ToString'],
  drover_installer_state: (json, length) => {
    Module.drover.installerState(JSON.parse(UTF8ToString(json, length)));
  },

  // Returns the event's kind and writes its text; a text longer than
  // `capacity` reports its full length so the engine can refuse it.
  drover_installer_poll: (text, capacity, lengthOut) => {
    const event = Module.drover.installerPoll();
    const bytes = new TextEncoder().encode(event ? event.text : '');

    HEAPU8.set(bytes.subarray(0, capacity), text);
    HEAPU32[lengthOut >> 2] = bytes.length;

    return event ? event.kind : 0;
  },

  drover_installer_download: () => {
    Module.drover.installerDownload();
  },

  drover_storage_flush: () => {
    Module.drover.storageFlush();
  },
});
