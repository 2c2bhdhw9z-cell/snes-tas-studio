// Each operation gets a new local worker with a network-blocking CSP.
// wasm_bindgen is included by build.py. Never return raw errors to the UI.
const errors = {
  ZSIGN_INVALID_PASSWORD: 'The P12 did not unlock. Check the password.',
  ZSIGN_INVALID_CERTIFICATE: 'Use a current Apple signing identity with its private key and certificate chain.',
  ZSIGN_MISSING_CREDENTIALS: 'The certificate and private key are both required.',
  ZSIGN_ENCRYPTED_BINARY: 'This build is encrypted. Use your original developer export.',
  ZSIGN_INVALID_PROFILE: 'Check the profile’s signature, expiry, team and app ID.',
  ZSIGN_VERIFICATION: 'Verification failed. Use the original matching Apple profile.',
  ZSIGN_INVALID_PLIST: 'This build has invalid app metadata.',
  ZSIGN_INVALID_MACHO: 'The app executable is not supported.',
  ZSIGN_INPUT_TOO_LARGE: 'The app or one of its files is too large for this tool.',
  ZSIGN_SIGNING_FAILED: 'Signing failed. Check the IPA and its allowed bundle IDs.'
};

self.onmessage = async ({ data }) => {
  let signer, key, profile, input;
  let failure = 'Signing engine unavailable. Open this page in a current browser.';
  try {
    await wasm_bindgen({ module_or_path: data.engine });
    const sign = data.action === 'sign';
    failure = 'Choose the original files from your device.';
    if (!sign && data.action !== 'check') throw Error();
    if (!data.key?.size || data.key.size > 4 * 1024 ** 2) throw Error();
    if (sign && (!data.profile?.size || data.profile.size > 16 * 1024 ** 2 ||
        !data.ipa?.size || data.ipa.size > 64 * 1024 ** 2)) throw Error();
    key = new Uint8Array(await data.key.arrayBuffer());
    if (sign) profile = new Uint8Array(await data.profile.arrayBuffer());
    failure = 'Unable to open the identity. Check your P12 and password.';
    signer = new wasm_bindgen.WasmSigner(key, data.passphrase, profile, false);
    data.passphrase = '';
    if (!sign) {
      self.postMessage({ type: 'checked' });
      return;
    }
    failure = 'The identity must include a signing team.';
    if (!signer.team_id()) throw Error();
    failure = 'Unable to sign this build. Try a smaller, compatible developer export.';
    self.postMessage({ type: 'working' });
    input = new Uint8Array(await data.ipa.arrayBuffer());
    const output = signer.sign_ipa(input);
    if (!output?.byteLength) throw Error();
    self.postMessage({ type: 'signed', output }, [output.buffer]);
  } catch (error) {
    const message = Object.hasOwn(errors, error?.code) ? errors[error.code] : failure;
    self.postMessage({ type: 'failed', message });
  } finally {
    data.passphrase = '';
    for (const bytes of [key, profile, input]) bytes?.fill(0);
    signer?.free();
    self.close();
  }
};
