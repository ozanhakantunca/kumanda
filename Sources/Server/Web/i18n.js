// UI strings. Turkish when navigator.language starts with "tr", English otherwise.
export const lang = (navigator.language || '').toLowerCase().startsWith('tr') ? 'tr' : 'en';

const S = {
  en: {
    title: 'Kumanda',
    connecting: 'Connecting to the Mac…',
    reconnecting: 'Connection lost. Reconnecting…',
    reconnectingIn: (s) => `Connection lost. Reconnecting in ${s} s…`,
    waitingVideo: 'Connected. Waiting for the screen…',
    expiredTitle: 'Link expired or revoked',
    expiredBody: 'This link is no longer valid. Ask for a new link on the Mac: Kumanda menu → Create Link, or run kumanda link.',
    forbiddenTitle: 'Access denied',
    forbiddenBody: 'This Tailscale account is not allowed to use Kumanda on this Mac.',
    viewOnly: 'View only',
    capturePermission: 'Screen Recording permission missing on the Mac',
    captureFailed: 'Screen capture stopped on the Mac. Retrying…',
    inputUnavailable: 'Control unavailable: Accessibility permission missing',
    viewers: (n) => `${n} viewers`,
    noWebCodecs: (secure) => `This browser cannot decode the stream (no WebCodecs VideoDecoder${secure ? '' : '; the page is not a secure context'}).\nUse a current Chrome, Edge or Safari.`,
    codecUnsupported: (codec, w, h) => `This browser cannot decode H.264 ${codec} at ${w}×${h}.`,
    keyboard: 'Keyboard',
    escape: 'Escape',
    enter: 'Return',
    tab: 'Tab',
    command: 'Command (applies to the next key)',
    fit: 'Reset zoom',
    fitLabel: 'Fit',
    sendPlaceholder: 'Send text…',
    send: 'Send',
    stats: 'Stats',
    keyboardInput: 'Keyboard input',
  },
  tr: {
    title: 'Kumanda',
    connecting: 'Mac\'e bağlanılıyor…',
    reconnecting: 'Bağlantı koptu. Yeniden bağlanılıyor…',
    reconnectingIn: (s) => `Bağlantı koptu. ${s} sn sonra yeniden bağlanılacak…`,
    waitingVideo: 'Bağlandı. Ekran bekleniyor…',
    expiredTitle: 'Bağlantının süresi doldu ya da iptal edildi',
    expiredBody: 'Bu bağlantı artık geçerli değil. Mac\'ten yeni bir bağlantı isteyin: Kumanda menüsü → Link oluştur ya da kumanda link komutu.',
    forbiddenTitle: 'Erişim reddedildi',
    forbiddenBody: 'Bu Tailscale hesabının bu Mac\'te Kumanda\'yı kullanma izni yok.',
    viewOnly: 'Yalnızca izleme',
    capturePermission: 'Mac\'te Ekran Kaydı izni eksik',
    captureFailed: 'Mac\'te ekran yakalama durdu. Yeniden deneniyor…',
    inputUnavailable: 'Kontrol kullanılamıyor: Erişilebilirlik izni eksik',
    viewers: (n) => `${n} izleyici`,
    noWebCodecs: (secure) => `Bu tarayıcı yayını çözemiyor (WebCodecs VideoDecoder yok${secure ? '' : '; sayfa güvenli bağlamda değil'}).\nGüncel bir Chrome, Edge ya da Safari kullanın.`,
    codecUnsupported: (codec, w, h) => `Bu tarayıcı ${w}×${h} H.264 ${codec} yayınını çözemiyor.`,
    keyboard: 'Klavye',
    escape: 'Escape',
    enter: 'Return',
    tab: 'Tab',
    command: 'Command (bir sonraki tuşa uygulanır)',
    fit: 'Yakınlaştırmayı sıfırla',
    fitLabel: 'Sığdır',
    sendPlaceholder: 'Metin gönder…',
    send: 'Gönder',
    stats: 'İstatistikler',
    keyboardInput: 'Klavye girişi',
  },
};

export function t(key, ...args) {
  const v = S[lang][key] ?? S.en[key] ?? key;
  return typeof v === 'function' ? v(...args) : v;
}

/// Fills [data-i18n] (text), [data-i18n-title] (title + aria-label) and [data-i18n-placeholder].
export function applyI18n(root = document) {
  document.documentElement.lang = lang;
  for (const el of root.querySelectorAll('[data-i18n]')) el.textContent = t(el.dataset.i18n);
  for (const el of root.querySelectorAll('[data-i18n-title]')) {
    el.title = t(el.dataset.i18nTitle);
    el.setAttribute('aria-label', el.title);
  }
  for (const el of root.querySelectorAll('[data-i18n-placeholder]')) el.placeholder = t(el.dataset.i18nPlaceholder);
}
