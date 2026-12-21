// No network capability. Dispose of the Swift instance and its memory after every job.
self.onmessage = async ({data}) => {
  let key, profile;
  let failure = 'SignKit could not start. Open the Mini App in a current browser.';
  try {
    const sign = data.action === 'sign';
    demand(sign || data.action === 'check', 'Unknown action.');
    demand(data.key?.size && data.key.size <= 4 * MiB, 'Select a P12 or PFX up to 4 MiB.');
    if (sign) {
      demand(data.ipa?.size && data.ipa.size <= ipaLimit * MiB, `Select an IPA up to ${ipaLimit} MiB.`);
      demand(data.profile?.size && data.profile.size <= 16 * MiB, 'Select a provisioning profile up to 16 MiB.');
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
    profile = await read(data.profile);
    kit.authorize(profile);
    failure = 'The browser couldn’t process this IPA. Use a current Safari version and keep the page open.';
    notify('Reading the IPA…');
    const output = await signArchive(kit, data.ipa, profile, notify);
    self.postMessage({type:'signed',output});
  } catch (error) {
    self.postMessage({type:'failed',message:error instanceof UserError ? error.message : failure});
  } finally {
    data.passphrase = '';
    key?.fill(0); profile?.fill(0);
    self.close();
  }
};
