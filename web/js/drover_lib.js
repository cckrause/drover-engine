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

  drover_images_keep__deps: ['$UTF8ToString'],
  drover_images_keep: (paths, length) => {
    Module.drover.imagesKeep(UTF8ToString(paths, length).split('\n').filter((path) => path));
  },

  // Disc images live in the page's storage, which answers later; the engine
  // waits for these, and the browser keeps running meanwhile.
  drover_image_open__deps: ['$UTF8ToString'],
  drover_image_open__async: 'auto',
  drover_image_open: (path, length, sizeOut) => {
    return Module.drover.imageOpen(UTF8ToString(path, length)).then((image) => {
      if (image.id > 0) HEAPU64[sizeOut >> 3] = BigInt(image.size);
      return image.id;
    });
  },

  drover_image_read__async: 'auto',
  drover_image_read: (id, offset, dest, length) => {
    return Module.drover.imageRead(id, Number(offset), length).then((bytes) => {
      if (!bytes) return -1;
      HEAPU8.set(bytes, dest);
      return bytes.length;
    });
  },

  drover_image_close: (id) => {
    Module.drover.imageClose(id);
  },
});
