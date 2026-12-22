// No network capability. Dispose of the Swift instance and its memory after every job.
self.onmessage = async ({data}) => {
  self.onmessage = null;
  let key;
  let failure = 'SignKit could not start. Open the Mini App in a current browser.';
  try {
    const sign = data.action === 'sign';
    demand(sign || data.action === 'check', 'Unknown action.');
    demand(data.key?.size && data.key.size <= 4 * MiB, 'Select a P12 or PFX up to 4 MiB.');
    if (sign) {
      demand(data.ipa?.size && data.ipa.size <= ipaLimit * MiB, `Select an IPA up to ${ipaLimit} MiB.`);
      demand(Array.isArray(data.profiles) && data.profiles.length && data.profiles.length <= 16 &&
        data.profiles.every(p => p?.size > 0) && data.profiles.reduce((sum,p) => sum+p.size,0) <= 16 * MiB,
        'Choose 1–16 provisioning profiles, up to 16 MiB total.');
    }
    const kit = await loadSignKit(data.engine);
    data.engine = null;
    failure = 'Unable to read this identity. Select the original P12 from Files.';
    key = await read(data.key);
    const expiry = kit.open(key, data.passphrase);
    data.passphrase = '';
    if (!sign) {
      self.postMessage({type:'checked', expiry});
      return;
    }
    const notify = message => self.postMessage({type:'working',message});
    notify('Checking the profile and Apple certificate chain…');
    failure = 'SignKit could not read the provisioning profile.';
    const profiles = [];
    for (const file of data.profiles) {
      const bytes = await read(file);
      try {
        const pattern = kit.authorize(bytes, profiles.length);
        demand(pattern === '*' || validID(pattern.replace(/\.\*$/, '')), 'Invalid profile bundle ID.');
        // Blob snapshots the authenticated bytes before the temporary buffer is cleared.
        profiles.push({pattern, entry:stored('embedded.mobileprovision', bytes)});
      } finally { bytes.fill(0); }
    }
    failure = 'The browser couldn’t process this IPA. Use a current Safari version and keep the page open.';
    notify('Reading the IPA…');
    const review = changes => new Promise(resolve => {
      self.onmessage = event => {
        self.onmessage = null;
        resolve(event.data?.action === 'approve');
      };
      self.postMessage({type:'review', changes});
    });
    const output = await signArchive(kit, data.ipa, profiles, notify, review);
    self.postMessage({type:'signed',output});
  } catch (error) {
    self.postMessage({type:'failed',message:error instanceof UserError ? error.message : failure});
  } finally {
    data.passphrase = '';
    key?.fill(0);
    self.close();
  }
};
