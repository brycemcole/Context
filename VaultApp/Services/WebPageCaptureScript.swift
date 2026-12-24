import Foundation

extension WebPageArchiveService {
    static let richCaptureScript = #"""
const sleep = ms => new Promise(r => setTimeout(r, ms));
const MAX_BLOCKS = 1500, MAX_IMAGES = 220, MAX_DATA = 2500000;
const doc = document;
const originalURL = typeof sharedURL === 'string' ? sharedURL : location.href;
const colorControl = '[class*="swatch" i],[class*="colorway-picker" i],[class*="colorway-link" i],[class~="colors-list"],[class*="color-picker" i],[class*="colour-picker" i],[role="radiogroup"],label';
const colorCode = value => /^(?:[a-z]*\d[a-z0-9]{2,}|[0-9]+)$/i.test(value);
const colorText = value => norm(value).replace(/^selected\s+/i, '').replace(/\s+[$£€]\s*[\d,.]+.*$/, '').trim();
const checkoutUI = '[class*="payment" i],[id*="payment" i],[data-testid*="payment" i],[name*="payment" i],[aria-label*="payment" i],[class*="express-checkout" i],[class*="wallet-button" i]';
const paymentLabel = value => /^(?:visa(?:card|credit|debit)?|mastercard(?:credit|debit)?|mastercardcard|americanexpress(?:card)?|amex|discover(?:card)?|paypal|applepay|googlepay|shoppay|amazonpay|klarna|afterpay|affirm|dinersclub|unionpay|jcb|venmo)$/i.test(value.replace(/[^a-z]/gi, ''));
const validColor = value => value && !colorCode(value) && !paymentLabel(value);

doc.querySelectorAll('img[loading="lazy"]').forEach(i => { i.loading = 'eager'; });
try {
  const total = Math.min(doc.documentElement.scrollHeight, 60000);
  const step = Math.max(300, window.innerHeight * 0.8);
  for (let y = 0, n = 0; y < total && n < 45; y += step, n++) { window.scrollTo(0, y); await sleep(160); }
  window.scrollTo(0, 0); await sleep(500);
} catch (e) {}

const norm = s => (s || '').replace(/[\u00a0\s]+/g, ' ').trim();
const abs = (u) => { try { if (!u) return null; if (u.startsWith('data:')) return u; const r = new URL(u, doc.baseURI); return /^https?:$/.test(r.protocol) ? r.href : null; } catch (e) { return null; } };
const meta = (...keys) => { for (const k of keys) { const m = doc.querySelector(`meta[property="${k}" i],meta[name="${k}" i]`); const c = m && norm(m.content); if (c) return c; } return null; };

const SKIP = new Set(['SCRIPT','STYLE','NOSCRIPT','TEMPLATE','NAV','ASIDE','FOOTER','FORM','BUTTON','SELECT','OPTION','DIALOG','INPUT','TEXTAREA','LINK','META','HEAD','AUDIO','MAP','OBJECT']);
const INLINE = new Set(['A','SPAN','STRONG','B','EM','I','U','CODE','SUP','SUB','SMALL','MARK','ABBR','TIME','CITE','Q','S','DEL','INS','LABEL','KBD','VAR','SAMP','BDI','BDO','DFN','WBR','FONT','BR']);
const BLOCKISH = 'p,div,figure,h1,h2,h3,h4,h5,h6,ul,ol,table,img,svg,canvas,pre,blockquote,picture,video,iframe,section,article,hr';
const JUNK_TOKENS = /^(related|related-posts?|recommended|recommendations?|newsletter|subscribe|subscription|comments?|comment-list|share|sharing|share-buttons?|social|social-links|cookie|cookies|cookie-banner|consent|advert|advertisement|ads?|sidebar|breadcrumbs?|breadcrumb|skip-link|screen-reader-text|sr-only|visually-hidden|visuallyhidden|modal|popup|toast|pagination|site-header|site-footer|announcement-bar|search-form)$/i;
const STOP_HEADING = /^(you may also like|you might also like|recommended for you|related (products|articles|posts|stories|reading)|more from|customers also (viewed|bought)|recently viewed|similar (products|items)|read next|more articles|keep reading|comments|leave a (comment|reply))\b/i;

const isHidden = el => { try { if (el.hasAttribute('hidden') || el.getAttribute('aria-hidden') === 'true') return true; if (el.checkVisibility) return !el.checkVisibility({ checkVisibilityCSS: true, checkOpacity: false }); const s = getComputedStyle(el); return s.display === 'none' || s.visibility === 'hidden'; } catch (e) { return false; } };
const junkEl = el => { const id = el.id || ''; if (id && JUNK_TOKENS.test(id)) return true; for (const t of (el.classList || [])) if (JUNK_TOKENS.test(t)) return true; const role = el.getAttribute('role'); return role === 'navigation' || role === 'banner' || role === 'contentinfo' || role === 'dialog' || role === 'search'; };

function pickRoot() {
  const cands = [...doc.querySelectorAll('article,main,[role="main"],[itemprop="articleBody"],.post-content,.entry-content,.article-body,.article-content,.prose,.markdown-body,#content')];
  let best = null, bestLen = 0;
  for (const c of cands) { const len = (c.innerText || '').length; if (len > bestLen) { best = c; bestLen = len; } }
  const bodyLen = (doc.body.innerText || '').length;
  if (best && bestLen > 300 && bestLen > bodyLen * 0.25) return best;
  let top = null, topScore = 0;
  for (const d of doc.body.querySelectorAll('div,section')) {
    let s = 0; for (const p of d.children) if (p.tagName === 'P') s += (p.innerText || '').length;
    if (s > topScore) { top = d; topScore = s; }
  }
  return topScore > 400 ? top : (best || doc.body);
}
const siteToken = (norm(meta('og:site_name')).split(/[\s|–—-]/)[0] || location.hostname.replace(/^www\./, '').split('.')[0]).toLowerCase().replace(/[^a-z0-9]/g, '');
const fileOf = u => { try { return decodeURIComponent(new URL(u, doc.baseURI).pathname.split('/').pop() || ''); } catch (e) { return ''; } };
const paymentAsset = /payjustnow|paypal|klarna|afterpay|clearpay|payflex|mobicred|affirm|sezzle|zip-?pay|laybuy|shop-?pay|apple-?pay|google-?pay|payment-(?:icon|logo|method)|trust-?badge/i;
const logoAsset = u => { if (!u || u.startsWith('data:')) return false; const f = fileOf(u).toLowerCase(); return /logo/.test(f) && ((siteToken.length > 2 && f.replace(/[^a-z0-9]/g, '').includes(siteToken)) || /cropped-|site-?logo|header|footer|brand-?logo|^logo|^\d*\.?logo/.test(f)); };
const brandingImage = (u, alt) => paymentAsset.test((u || '') + ' ' + (alt || '')) || logoAsset(u);
let pageHasProduct = false;
try { pageHasProduct = [...doc.querySelectorAll('script[type="application/ld+json"]')].some(s => /"@type"\s*:\s*"?\[?\s*"?Product/.test(s.textContent)) || meta('og:type') === 'product'; } catch (e) {}
const root = pageHasProduct ? (doc.querySelector('main,[role="main"]') || doc.body) : pickRoot();

const mdEsc = s => s.replace(/([\\`*_\[\]])/g, '\\$1');
function inline(node, ctx = {}) {
  let out = '';
  for (const n of node.childNodes) {
    if (n.nodeType === 3) { out += mdEsc(n.nodeValue.replace(/[\n\r\t ]+/g, ' ')); continue; }
    if (n.nodeType !== 1) continue;
    const t = n.tagName;
    if (SKIP.has(t) || (!ctx.ignoreVis && isHidden(n))) continue;
    if (t === 'BR') { out += '\n'; continue; }
    if (t === 'IMG' || t.toLowerCase() === 'svg') continue;
    const inner = inline(n, ctx);
    if (!inner.trim()) { out += inner; continue; }
    if (t === 'A') { const raw = n.getAttribute('href') || ''; const h = abs(raw); out += h && !h.startsWith('data:') && !raw.startsWith('#') ? `[${inner.trim()}](${h.replace(/\)/g, '%29')})` : inner; }
    else if (t === 'STRONG' || t === 'B') out += `**${inner.trim()}** `.replace(/\s+$/, ' ');
    else if (t === 'EM' || t === 'I' || t === 'CITE') out += `*${inner.trim()}* `.replace(/\s+$/, ' ');
    else if (t === 'CODE' || t === 'KBD' || t === 'SAMP') out += '`' + n.textContent.replace(/`/g, "'") + '`';
    else out += inner;
  }
  return out;
}
const plainOf = md => md.replace(/\\([\\`*_\[\]])/g, '$1').replace(/\[([^\]]*)\]\([^)]*\)/g, '$1').replace(/\*\*|\*|`/g, '');
const cleanMd = s => s.replace(/[ \t]+/g, ' ').replace(/ *\n */g, '\n').trim();

for (const im of doc.querySelectorAll('img')) {
  try {
    const cs = im.currentSrc || im.src || '';
    if (/\.svg(\?|#|$)/i.test(cs) && im.complete && im.naturalWidth > 0) {
      const w = Math.min(Math.max(im.naturalWidth, im.getBoundingClientRect().width), 1200), h = w * (im.naturalHeight || 1) / im.naturalWidth;
      const c = doc.createElement('canvas'); c.width = Math.round(w * 2); c.height = Math.round(h * 2);
      const g = c.getContext('2d'); g.fillStyle = '#ffffff'; g.fillRect(0, 0, c.width, c.height); g.drawImage(im, 0, 0, c.width, c.height);
      im.dataset.ctxRaster = c.toDataURL('image/png');
    }
  } catch (e) {}
}
const blocks = []; const seenImg = new Set(); const seenText = new Map(); let imageCount = 0; let stop = false;
const keyOf = u => {
  if (u.startsWith('data:')) return u.slice(0, 120) + u.length;
  const base = u.split('?')[0].replace(/_(\d+x\d*|x\d+)(?=\.\w+$)/, '').replace(/-\d+x\d+(?=\.\w+$)/, '');
  const nikeAsset = base.match(/^https:\/\/static\.nike\.com\/a\/images\/.*\/([a-f0-9-]{36})\/[^/]+$/i);
  if (nikeAsset) return nikeAsset[1];
  const version = u.match(/[?&]v=(\d+)/)?.[1];
  const shopifyFile = base.match(/(?:\/cdn\/shop\/files\/|\/s\/files\/(?:\d+\/)+files\/)([^/]+)$/);
  return version && shopifyFile ? shopifyFile[1] + '?v=' + version : base;
};
function bestSrc(img) {
  if (img.dataset && img.dataset.ctxRaster) return img.dataset.ctxRaster;
  let src = img.currentSrc || img.getAttribute('src') || '';
  for (const k of ['data-src', 'data-lazy-src', 'data-original', 'data-srcset', 'data-lazy']) { const v = img.getAttribute(k); if ((!src || src.startsWith('data:image/gif') || /placeholder|blank|spacer/i.test(src)) && v) { src = v.split(',')[0].trim().split(' ')[0]; } }
  const ss = img.getAttribute('srcset') || img.getAttribute('data-srcset');
  if (ss) { let best = null, bw = -1; for (const part of ss.split(/,\s+(?=\S)/)) { const [u, d] = part.trim().split(/\s+/); const w = parseFloat(d) || 1; const val = d && d.endsWith('x') ? w * 1000 : w; if (u && val > bw) { best = u; bw = val; } } if (best && (!img.currentSrc || bw > (img.naturalWidth || 0))) src = best; }
  return abs(src);
}
function addImage(src, alt, caption, w, h, dw) {
  if (!src || imageCount >= MAX_IMAGES) return;
  if (product && brandingImage(src, alt)) return;
  const k = keyOf(src); if (seenImg.has(k)) return; seenImg.add(k);
  if (src.startsWith('data:') && src.length > MAX_DATA * 1.4) return;
  imageCount++;
  blocks.push({ t: 'img', u: src, a: norm(alt) || undefined, c: caption || undefined, iw: w || undefined, ih: h || undefined, dw: dw ? Math.round(dw) : undefined });
}
let snapCount = 0;
function snapTarget(el) {
  let t = el; const base = el.getBoundingClientRect();
  for (let i = 0; i < 3; i++) {
    const p = t.parentElement; if (!p || p === root || p === doc.body) break;
    const pr = p.getBoundingClientRect();
    if (p.querySelector('p,li,h1,h2,h3,h4,h5,h6,pre,blockquote,table,img[src]:not([src^="data:"])') && !p.querySelector('svg,canvas')) break;
    if (p.querySelectorAll('p,li,h1,h2,h3,h4,h5,h6,pre,blockquote,table').length) break;
    if (pr.height > base.height * 3 + 200 || pr.width > window.innerWidth + 2) break;
    t = p;
  }
  return t;
}
async function emitGraphic(el, caption) {
  try {
    const tag = el.tagName.toLowerCase();
    const r0 = el.getBoundingClientRect();
    if (r0.width < 140 || r0.height < 90) return;
    const t = snapTarget(el); const r = t.getBoundingClientRect();
    const key = 'snap:' + Math.round(r.left) + ':' + Math.round(r.top + window.scrollY) + ':' + Math.round(r.width) + ':' + Math.round(r.height);
    if (seenImg.has(key) || imageCount >= MAX_IMAGES) return; seenImg.add(key); imageCount++;
    const label = el.getAttribute('aria-label') || (el.querySelector && el.querySelector('title') && el.querySelector('title').textContent) || (tag === 'canvas' ? 'Chart' : 'Diagram');
    blocks.push({ t: 'img', s: snapCount++, sx: r.left + window.scrollX, sy: r.top + window.scrollY, sw: r.width, sh: r.height, a: norm(label), c: caption || undefined, iw: Math.round(r.width), ih: Math.round(r.height), dw: Math.round(r.width) });
  } catch (e) {}
}
function usableImg(img) {
  const r = img.getBoundingClientRect(); const nw = img.naturalWidth || 0, nh = img.naturalHeight || 0;
  const w = Math.max(r.width, nw && !r.width ? nw : 0), h = Math.max(r.height, nh && !r.height ? nh : 0);
  if ((w && w < 64) || (h && h < 48)) return false;
  if (nw && nw < 64) return false;
  const s = (img.currentSrc || img.src || '') + ' ' + (img.className || '') + ' ' + (img.alt || '');
  if (/(avatar|gravatar|emoji|sprite|pixel|tracking|badge|logo|icon|favicon|spacer|1x1)/i.test(s) && !(nw >= 400)) return false;
  return true;
}

function pushText(t, x, md, extra) {
  x = norm(x); if (!x) return;
  const key = t + x; if (seenText.has(key) && x.length > 24) return; seenText.set(key, 1);
  const b = { t, x, ...extra }; if (md && md !== x && md !== mdEsc(x)) b.m = md; blocks.push(b);
}
function figCaption(fig) { const c = fig && fig.querySelector('figcaption'); return c ? norm(c.innerText) : null; }
function listItems(list, depth, out, ctx) {
  for (const li of list.children) {
    if (li.tagName !== 'LI') continue;
    const clone = li.cloneNode(true); clone.querySelectorAll('ul,ol').forEach(n => n.remove());
    const md = cleanMd(inline(clone, ctx)); if (md) out.push(' '.repeat(depth * 2) + md);
    for (const sub of li.children) if (sub.tagName === 'UL' || sub.tagName === 'OL') listItems(sub, depth + 1, out, ctx);
  }
}
async function walk(el, ctx) {
  if (stop || blocks.length >= MAX_BLOCKS) return;
  let run = '';
  const flush = () => { const md = cleanMd(run); run = ''; if (md) { const p = plainOf(md); if (p.length > 1) pushText('p', p, md); } };
  for (const n of el.childNodes) {
    if (stop) break;
    if (n.nodeType === 3) { run += mdEsc(n.nodeValue.replace(/[\n\r\t ]+/g, ' ')); continue; }
    if (n.nodeType !== 1) continue;
    const t = n.tagName, tl = t.toLowerCase();
    if (SKIP.has(t)) continue;
    if (!ctx.ignoreVis && isHidden(n)) continue;
    if (n.matches(checkoutUI) || (n !== root && junkEl(n) && !n.contains(root))) continue;
    if (t === 'HEADER' && !n.closest('article') && root.tagName !== 'ARTICLE') continue;
    const isInline = (INLINE.has(t) || (!n.matches(BLOCKISH) && getComputedStyle(n).display.startsWith('inline'))) && !n.querySelector(BLOCKISH);
    if (isInline) { run += inline({ childNodes: [n] }, ctx); continue; }
    flush();
    if (/^H[1-6]$/.test(t)) {
      const x = norm(n.innerText); if (!x) continue;
      if (ctx.product && STOP_HEADING.test(x)) { stop = true; break; }
      pushText('h', x, null, { l: +t[1] }); continue;
    }
    if (t === 'P') {
      const imgs = n.querySelectorAll('img');
      if (imgs.length && !norm(n.innerText)) { for (const im of imgs) if (usableImg(im)) addImage(bestSrc(im), im.alt, null, im.naturalWidth, im.naturalHeight, im.getBoundingClientRect().width); continue; }
      const md = cleanMd(inline(n, ctx)); const p = plainOf(md); if (p.length > 0) pushText('p', p, md);
      for (const im of imgs) if (usableImg(im)) addImage(bestSrc(im), im.alt, null, im.naturalWidth, im.naturalHeight, im.getBoundingClientRect().width);
      continue;
    }
    if (t === 'UL' || t === 'OL') { const items = []; listItems(n, 0, items, ctx); if (items.length) { const key = 'l' + items.join('|'); if (!seenText.has(key)) { seenText.set(key, 1); blocks.push({ t: t === 'OL' ? 'ol' : 'ul', i: items.slice(0, 200) }); } } continue; }
    if (t === 'BLOCKQUOTE') {
      const parts = []; for (const p of n.querySelectorAll('p')) { const m = cleanMd(inline(p, ctx)); if (m) parts.push(m); }
      const md = parts.length ? parts.join('\n\n') : cleanMd(inline(n, ctx)); const p = plainOf(md);
      if (p) pushText('q', p, md);
      for (const im of n.querySelectorAll('img')) if (usableImg(im)) addImage(bestSrc(im), im.alt, null, im.naturalWidth, im.naturalHeight, im.getBoundingClientRect().width);
      continue;
    }
    if (t === 'PRE') { const code = n.innerText.replace(/\s+$/, ''); if (code.trim()) { const cls = (n.className + ' ' + ((n.querySelector('code') || {}).className || '')); const lang = (cls.match(/language-([\w+-]+)/) || [])[1]; blocks.push({ t: 'code', x: code.slice(0, 20000), lang }); } continue; }
    if (t === 'TABLE') {
      if (n.querySelector('table')) { await walk(n, ctx); continue; }
      const rows = []; for (const tr of n.rows) { const cells = [...tr.cells].map(c => norm(c.innerText)); if (cells.some(Boolean)) rows.push(cells.slice(0, 12)); if (rows.length >= 80) break; }
      if (rows.length) { const head = !!(n.tHead || (n.rows[0] && [...n.rows[0].cells].every(c => c.tagName === 'TH'))); blocks.push({ t: 'table', r: rows, th: head }); }
      continue;
    }
    if (t === 'FIGURE') {
      const cap = figCaption(n); let did = false;
      for (const g of n.querySelectorAll('img,svg,canvas,video,iframe')) {
        if (g.closest('svg') && g.tagName.toLowerCase() !== 'svg') continue;
        const before = blocks.length;
        if (g.tagName === 'IMG') { if (usableImg(g)) addImage(bestSrc(g), g.alt, cap, g.naturalWidth, g.naturalHeight, g.getBoundingClientRect().width); }
        else if (g.tagName === 'VIDEO') { const p = abs(g.poster); if (p) addImage(p, 'Video', cap); }
        else if (g.tagName === 'IFRAME') { const u = abs(g.src); if (u && !isHidden(g)) blocks.push({ t: 'embed', u, x: norm(g.title) || new URL(u).hostname }); }
        else await emitGraphic(g, cap);
        if (blocks.length > before) did = true;
      }
      if (!did && cap) pushText('p', cap, null);
      if (!n.querySelector('img,svg,canvas,video,iframe')) await walk(n, ctx);
      continue;
    }
    if (t === 'PICTURE') { const im = n.querySelector('img'); if (im && usableImg(im)) addImage(bestSrc(im), im.alt, null, im.naturalWidth, im.naturalHeight, im.getBoundingClientRect().width); continue; }
    if (t === 'IMG') { if ((!ctx.product || !n.closest(colorControl)) && usableImg(n)) addImage(bestSrc(n), n.alt, null, n.naturalWidth, n.naturalHeight, n.getBoundingClientRect().width); continue; }
    if (tl === 'svg') { await emitGraphic(n, null); continue; }
    if (t === 'CANVAS') { await emitGraphic(n, null); continue; }
    if (t === 'VIDEO') { const p = abs(n.poster); if (p) addImage(p, 'Video'); continue; }
    if (t === 'IFRAME') { const u = abs(n.src); const r = n.getBoundingClientRect(); if (u && r.width > 200 && r.height > 120) blocks.push({ t: 'embed', u, x: norm(n.title) || new URL(u).hostname }); continue; }
    if (t === 'HR') { blocks.push({ t: 'hr' }); continue; }
    if (t === 'DETAILS') { const sum = n.querySelector('summary'); if (sum) pushText('h', sum.innerText, null, { l: 4 }); await walk(n, { ...ctx, ignoreVis: true }); continue; }
    if (t === 'SUMMARY') continue;
    await walk(n, ctx);
  }
  flush();
}

function jsonld() {
  const out = [];
  for (const s of doc.querySelectorAll('script[type="application/ld+json"]')) { try { const j = JSON.parse(s.textContent); const stack = [j]; while (stack.length) { const v = stack.pop(); if (Array.isArray(v)) stack.push(...v); else if (v && typeof v === 'object') { out.push(v); if (v['@graph']) stack.push(v['@graph']); if (v.hasVariant) stack.push(v.hasVariant); if (v.mainEntity) stack.push(v.mainEntity); } } } catch (e) {} }
  return out;
}
const ld = jsonld();
const typeOf = o => [].concat(o['@type'] || []).map(String);
const str = v => v == null ? null : (typeof v === 'object' ? (v.name || v['@id'] || null) : String(v));
const imageURL = image => { const raw = typeof image === 'string' ? image : image && (image.src || image.url || image.contentUrl); return typeof raw === 'string' && /^https?:(?!\/\/)/i.test(raw.trim()) ? null : abs(raw); };
const sharedProductURL = new URL(originalURL);
const variantKeys = ['variant', 'variantid', 'sku', 'color', 'colour', 'colorid', 'colorway', 'swatch', 'size'];
const selectors = url => [...url.searchParams, ...new URLSearchParams(url.hash.slice(1))]
  .filter(([key, value]) => value && variantKeys.includes(key.toLowerCase()));
const requestedOptions = selectors(sharedProductURL);
const variantID = requestedOptions.find(([k]) => k.toLowerCase() === 'variant')?.[1];
const matchesVariantURL = value => {
  const url = abs(value);
  if (!url) return false;
  const candidate = new URL(url);
  return candidate.origin === sharedProductURL.origin &&
    candidate.pathname.replace(/\/$/, '') === sharedProductURL.pathname.replace(/\/$/, '') &&
    requestedOptions.every(([key, value]) => selectors(candidate).some(([k, v]) => k.toLowerCase() === key.toLowerCase() && v === value));
};
let linkedVariant = null;
let product = null;
// Some shops put the sale price on a standalone Product and the options on
// a separate ProductGroup. Keep explicit variant links ahead of either.
const products = ld.filter(o => typeOf(o).some(t => /^Product(Group)?$/.test(t)));
const prodLD = products.find(o => o.hasVariant) || products[0];
const declared = [prodLD?.hasVariant].flat(Infinity).filter(v => v && typeof v === 'object');
const declaredSet = new Set(declared);
const plainLD = prodLD?.hasVariant && products.find(o => !o.hasVariant && !o.isVariantOf &&
  !declaredSet.has(o) && o.name && norm(o.name) === norm(prodLD.name));
const offers = [plainLD?.offers, prodLD?.offers, ...declared.map(v => v.offers)]
  .flat(Infinity).flatMap(o => o?.offers || o).filter(Boolean);
function availabilityText(value) {
  const text = String(value || '').split('/').pop();
  const names = { instock: 'In Stock', outofstock: 'Out Of Stock', soldout: 'Sold Out', preorder: 'Pre-Order',
    backorder: 'Backorder', limitedavailability: 'Limited Availability', discontinued: 'Discontinued',
    instoreonly: 'In Store Only', onlineonly: 'Online Only' };
  return names[text.replace(/\s+/g, '').toLowerCase()] || text.replace(/([a-z])([A-Z])/g, '$1 $2') || null;
}
if (prodLD) {
  const specOf = o => [].concat(o.priceSpecification || []).filter(Boolean);
  const livePrice = o => { if (o.price != null && o.price !== '') return o.price; if (o.lowPrice != null) return o.lowPrice; const sp = specOf(o).find(x => !/Strikethrough|ListPrice|SRP|MSRP/i.test(String(x.priceType || '')) && x.price != null); return sp ? sp.price : null; };
  const exactOffer = requestedOptions.length && (offers.find(x => matchesVariantURL(x.url)) ||
    [].concat(declared.find(v => matchesVariantURL(v.url))?.offers || [])[0]);
  const o = exactOffer || offers.find(x => livePrice(x) != null && /InStock|LimitedAvailability|PreOrder/i.test(String(x.availability || ''))) || offers.find(x => livePrice(x) != null) || offers[0] || {};
  const imgs = [].concat(prodLD.image || [], plainLD?.image || [], ...declared.slice(0, 12).map(v => v.image || [])).map(imageURL).filter(Boolean);
  const prices = offers.map(x => parseFloat(livePrice(x))).filter(x => !isNaN(x));
  const rating = prodLD.aggregateRating || plainLD?.aggregateRating;
  const inStock = offers.some(x => /InStock|LimitedAvailability/i.test(String(x.availability || '')));
  const availOffer = exactOffer || (inStock ? offers.find(x => /InStock|LimitedAvailability/i.test(String(x.availability || ''))) : o);
  if (exactOffer) {
    const exactProduct = declared.find(v => matchesVariantURL(v.url) || [].concat(v.offers || []).includes(exactOffer));
    let variant;
    for (const script of doc.querySelectorAll('script[type="application/json"],script[data-product-json]')) {
      if (!variantID || !script.textContent.includes(variantID)) continue;
      try {
        const json = JSON.parse(script.textContent);
        const rows = json?.product?.variants || json?.variants || [].concat(json || []);
        variant = rows.find(row => String(row?.id) === variantID);
        if (variant) break;
      } catch (e) {}
    }
    const photos = [].concat(variant?.featured_image || [], exactProduct?.image || [], o.image || []).map(imageURL).filter(Boolean);
    linkedVariant = { title: str(variant?.title) || str(o.name), color: str(exactProduct?.color),
      photos: distinctImages(photos).map(u => ({ t: 'img', u })),
      price: livePrice(o), currency: o.priceCurrency || (specOf(o)[0] || {}).priceCurrency,
      originalPrice: specOf(o).find(p => /Strikethrough|ListPrice|SRP|MSRP/i.test(String(p.priceType || '')) && +p.price > +livePrice(o))?.price };
    linkedVariant.sku = str(o.sku) || str(exactProduct?.sku) || str(variant?.sku);
  }
  product = { name: norm(prodLD.name), brand: str(prodLD.brand), sku: linkedVariant ? linkedVariant.sku : str(prodLD.sku) || str(prodLD.mpn) || str(prodLD.productGroupID), description: norm(prodLD.description) || null,
    price: livePrice(o), high: prices.length > 1 ? Math.max(...prices) : null, low: prices.length > 1 ? Math.min(...prices) : null, currency: o.priceCurrency || (specOf(o)[0] || {}).priceCurrency || null,
    availability: availabilityText(availOffer?.availability), images: [...new Set(imgs)].map(u => u.replace(/_(\d+)x(?=\.\w+(\?|$))/, '_1600x')),
    rating: rating ? { value: rating.ratingValue, count: rating.reviewCount || rating.ratingCount } : null, url: abs(o.url) };
} else if (meta('og:type') === 'product' || meta('product:price:amount', 'og:price:amount')) {
  product = { name: meta('og:title'), brand: meta('product:brand'), price: meta('product:price:amount', 'og:price:amount'), currency: meta('product:price:currency', 'og:price:currency'), availability: meta('product:availability', 'og:availability'), description: meta('og:description'), images: [abs(meta('og:image'))].filter(Boolean) };
}
if (product) {
  // Clean the brand: a bare URL is not a brand, "Gymshark | We Do Gym" is Gymshark, and a brand equal to the product name is the line, not the maker.
  if (product.brand) { let b = norm(String(product.brand)); if (/^https?:/i.test(b)) b = ''; else b = norm(b.split(/\s[|\u2013\u2014]\s/)[0]); product.brand = b && b !== norm(product.name || '') ? b : null; }
  // Shops that publish the price only in their Open Graph tags (common on ProductGroup pages).
  if (product.price == null) product.price = meta('product:price:amount', 'og:price:amount', 'product:sale_price:amount');
  if (product.currency == null) product.currency = meta('product:price:currency', 'og:price:currency', 'product:sale_price:currency');
  if (!product.images || !product.images.length) { const im = abs(meta('og:image:secure_url', 'og:image', 'twitter:image')); if (im) product.images = [im]; }
  if (!product.brand) product.brand = meta('product:brand', 'og:brand');
}
if (!product) {
  // Last resort: schema.org microdata on shops that publish no JSON-LD.
  const item = doc.querySelector('[itemtype*="schema.org/Product" i]');
  const prop = (root0, k) => { const e = root0 && root0.querySelector(`[itemprop="${k}"]`); return e ? norm(e.getAttribute('content') || e.getAttribute('href') || e.textContent) : null; };
  if (item && prop(item, 'price')) product = { name: prop(item, 'name'), brand: prop(item, 'brand'), price: prop(item, 'price'), currency: prop(item, 'priceCurrency'), availability: availabilityText(prop(item, 'availability')), images: [abs(prop(item, 'image'))].filter(Boolean) };
}
const vis = e => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 && !isHidden(e); };
const symbols = { '£': 'GBP', '€': 'EUR', '円': 'JPY', 'US$': 'USD', 'CA$': 'CAD', 'A$': 'AUD', 'CN¥': 'CNY', 'JP¥': 'JPY', 'HK$': 'HKD', 'NZ$': 'NZD' };
const priceRe = /(US\$|CA\$|HK\$|NZ\$|A\$|CN¥|JP¥|[$£€¥￥]|\b[A-Z]{3}\b)\s?([\d][\d,]*(?:\.\d{1,2})?)|([\d][\d,]*(?:\.\d{1,2})?)\s?(円|\b[A-Z]{3}\b)/;
const currencyCodes = new Set(Intl.supportedValuesOf?.('currency') || ['USD','CAD','GBP','EUR','CNY','JPY','AUD','HKD','NZD']);
const pageCurrency = meta('product:price:currency', 'og:price:currency') || window.Shopify?.currency?.active;
const parsePrice = (text, declared = pageCurrency) => {
  const match = String(text || '').match(priceRe);
  if (!match) return null;
  const marker = match[1] || match[4];
  if (/^[A-Z]{3}$/.test(marker) && !currencyCodes.has(marker)) return null;
  const amount = Number((match[2] || match[3]).replaceAll(',', ''));
  const currency = symbols[marker] || (currencyCodes.has(marker) ? marker : declared || null);
  return Number.isFinite(amount) ? { amount, currency } : null;
};
// A generated currency sign is absent from innerText. Read it only on the price node itself.
function nodePrice(el, text, declared) {
  const explicit = parsePrice(text, declared);
  if (explicit) return explicit;
  if (!/^(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?$/.test(text)) return null;
  const marker = pseudo => getComputedStyle(el, pseudo).content.replace(/^["']|["']$/g, '').trim();
  const generated = parsePrice(marker('::before') + text, declared) || parsePrice(text + marker('::after'), declared);
  if (generated) return generated;
  return declared || el.matches('[itemprop="price"],[data-price],.cur-price,.money')
    ? { amount: Number(text.replaceAll(',', '')), currency: declared || null } : null;
}
const priceSelector = '[itemprop="price"],.money,[class*="price" i],[id*="price" i],[data-testid*="price" i],[data-test*="price" i]';
function pricePair(value) {
  const amounts = Array.from(value.matchAll(new RegExp(priceRe.source, 'g')), m => parsePrice(m[0]));
  if (amounts.some(x => !x) || amounts.length < 2 || amounts.length > 3) return null;
  const first = amounts[0], last = amounts.at(-1);
  if (first.currency !== last.currency || first.amount <= last.amount) return null;
  return { live: last, original: first };
}
const struck = e => { for (let n = e; n && n !== doc.body; n = n.parentElement) { if (/^(S|DEL|STRIKE)$/.test(n.tagName) || /line-through/.test(getComputedStyle(n).textDecorationLine || '')) return true; } return false; };

const buyLabel = /add to (cart|bag|basket|my bag)|buy now|カートに入れる|買い物かごに入れる|加入購物車|加入购物车/i;
const sizeLabel = /size|サイズ/i;
const colorLabel = /^(?:(?:pa|attribute|attribute_pa|product)[\s_-]+)?(?:colou?rs?|カラー|色)(?:$|[-\s_:\[]|code$|name$)/i;
const colorGroup = 'fieldset,[role="radiogroup"],[role="listbox"],[data-option-name],[data-attribute_name]';
const colorSource = el => {
  const group = el.closest(colorGroup);
  return [el.name, el.getAttribute('data-attribute_name'), el.getAttribute('data-option-name'), el.getAttribute('aria-label'),
    group?.getAttribute('data-attribute_name'), group?.getAttribute('data-option-name'), group?.getAttribute('aria-label'),
    group?.getAttribute('aria-labelledby')?.split(/\s+/).map(id => doc.getElementById(id)?.textContent).join(' '),
    group?.querySelector('legend')?.textContent].some(label => colorLabel.test(norm(label)));
};
const accessibleName = el => {
  const namedBy = (el.getAttribute('aria-labelledby') || '').split(/\s+/).filter(Boolean)
    .map(id => doc.getElementById(id)?.textContent).filter(Boolean).join(' ');
  const labelText = label => norm(label.textContent) ||
    [...label.querySelectorAll('img[alt],img[title]')].map(img => img.title || img.alt).join(' ');
  const labels = [...(el.labels || [])].map(labelText).join(' ');
  return norm(namedBy || el.getAttribute('aria-label') || labels || el.innerText || el.getAttribute('title') || labelText(el)).slice(0, 160);
};
const disabled = el => el.matches(':disabled,[aria-disabled="true"]') || !!el.closest('fieldset[disabled]');
const unavailable = el => disabled(el) || [el, el.parentElement, ...(el.labels || [])].some(node =>
  node && (node.matches('[data-available="false"],[data-in-stock="false"],.sold-out,.soldout,.out-of-stock,.unavailable,[aria-disabled="true"]') ||
    /\b(sold out|out of stock|unavailable)\b/i.test(node === el.parentElement ? '' : accessibleName(node)))
);

function captureProductRegion() {
  const heading = [...doc.querySelectorAll('h1')].find(vis);
  if (!heading) return null;
  const formSelector = 'form[action*="/cart/add"],form.cart,form[data-product-form]';
  let form = heading.closest(formSelector);
  for (let region = heading.parentElement; !form && region && region !== doc.body; region = region.parentElement) {
    const forms = [...region.querySelectorAll(formSelector)].filter(vis);
    if (forms.length === 1) form = forms[0];
    if (forms.length > 1 || region.matches('main,[role="main"]')) break;
  }
  const purchaseControl = region => [...region.querySelectorAll('button,input[type="submit"],[role="button"]')]
    .find(el => vis(el) && (buyLabel.test(accessibleName(el) || el.value || '') || /^(add|add-to-cart)$/i.test(el.getAttribute('name') || '')));
  let panel = form;
  let buy = panel && purchaseControl(panel);
  for (let region = heading.parentElement; !panel && region && region !== doc.body; region = region.parentElement) {
    if (region.matches('main,[role="main"]') && !pageHasProduct && !product) break;
    buy = purchaseControl(region);
    if (buy) panel = region;
    if (region.matches('main,[role="main"]')) break;
  }
  if (!panel) return null;
  const name = accessibleName(heading);
  const declaredCurrency = meta('product:price:currency', 'og:price:currency') ||
    panel.querySelector('[itemprop="priceCurrency"]')?.getAttribute('content') || window.Shopify?.currency?.active;
  const currency = /^[A-Z]{3}$/.test(declaredCurrency || '') ? declaredCurrency : null;
  const prices = [...panel.querySelectorAll(priceSelector)]
    .filter(el => (vis(el) || el.hasAttribute('content')) && !el.querySelector(priceSelector))
    .flatMap(el => {
      const value = norm(el.getAttribute('content') || el.innerText);
      if (!value || value.length > 36) return [];
      const pair = pricePair(value);
      if (pair) return [pair.live, { ...pair.original, original: true }];
      const parsed = nodePrice(el, value, currency);
      return parsed ? [{ ...parsed, original: struck(el) }] : [];
    });
  const live = prices.find(p => !p.original);
  const original = live && prices.find(p => p.original && p.amount > live.amount && p.currency === live.currency);
  if (!name || (!buy && !live)) return null;

  const nodes = [{ role: 'heading', name }];
  if (live) nodes.push({ role: 'price', name: 'Current price', value: String(live.amount) + ' ' + live.currency });
  if (original) nodes.push({ role: 'price', name: 'Original price', value: String(original.amount) + ' ' + original.currency });
  const options = new Map();
  for (const control of panel.querySelectorAll('input[type="radio"],select,[role="radio"],[role="option"],[aria-pressed],fieldset button,[class*="size" i] button')) {
    if (control.closest(checkoutUI)) continue;
    const group = control.parentElement?.closest('fieldset,[role="radiogroup"],[role="listbox"],[class*="size" i],[class*="color" i],[class*="colour" i],[class*="option" i],[data-testid*="size" i]');
    const groupLabel = [control.getAttribute('name'), group?.getAttribute('aria-label'),
      group?.querySelector('legend,[class*="title" i],[class*="label" i]')?.textContent, group?.className, group?.getAttribute('data-testid')].join(' ');
    const add = (el, label, selected) => {
      const labelText = norm(label).replace(/\s*[-–(]?\s*(sold out|out of stock|unavailable)\)?\s*$/i, '');
      if (!labelText || labelText.length > 32 || /^(select|choose|size chart|size guide|notify me)\b/i.test(labelText)) return;
      const regionalSize = /^(EU|US|UK)(?=\s*\d)/i;
      const shoeSize = /^[MW]\s*\d+(?:\.\d+)?\s*\/\s*[MW]\s*\d+(?:\.\d+)?$/i;
      const kind = colorSource(control) ? 'Colour' : sizeLabel.test(groupLabel) || regionalSize.test(labelText) || shoeSize.test(labelText) ? 'Size' : null;
      const value = kind === 'Size' ? labelText.replace(regionalSize, prefix => prefix.toUpperCase()) : colorText(labelText);
      if (!kind || !value || (kind === 'Colour' && !validColor(value)) || options.size >= 64) return;
      const key = kind + ':' + value.toLowerCase();
      const out = unavailable(el);
      const previous = options.get(key);
      if (!previous || out || selected) options.set(key, {
        role: 'option', name: kind, value, unavailable: out || !!previous?.unavailable, selected: selected || !!previous?.selected
      });
    };
    if (control.tagName === 'SELECT') {
      if (control.name === 'id') continue;
      for (const option of control.options) if (option.value) add(option, option.text, option.selected && vis(control));
    } else {
      const label = accessibleName(control) || (control.tagName === 'INPUT' ? control.value : '');
      add(control, label, control.checked === true || ['aria-checked','aria-selected','aria-pressed'].some(attr => control.getAttribute(attr) === 'true'));
    }
  }
  nodes.push(...options.values());
  if (!nodes.some(node => node.role === 'option' && node.name === 'Colour') && panel.parentElement) {
    const colorScope = form ? panel.parentElement : panel;
    const colorName = [...colorScope.querySelectorAll('[itemprop="color"],[data-selected-color],[class*="product-color" i][class*="name" i],[class*="product-colour" i][class*="name" i]')].find(vis);
    const value = colorName && colorText(colorName.getAttribute('content') || colorName.getAttribute('data-selected-color') || accessibleName(colorName));
    if (validColor(value) && value.length <= 32 && !colorName.closest(checkoutUI)) nodes.push({ role: 'option', name: 'Colour', value, selected: true });
  }
  const action = buy && (accessibleName(buy) || norm(buy.value));
  if (action) nodes.push({ role: 'button', name: action, unavailable: disabled(buy) });
  const scope = panel.closest('[id="product"],[itemtype$="/Product" i],[class~="product"],[data-product-section],[class~="pdp-grid"]');
  return { nodes, scope, name, currency: live?.currency, price: live?.amount, originalPrice: original?.amount,
    availability: action && !disabled(buy) && /\b(?:only\s+)?\d+\s+remaining\b/i.test(action) ? 'In stock' : null };
}

const productRegion = captureProductRegion();
if (productRegion) {
  if (!product) product = { name: productRegion.name, brand: meta('product:brand', 'og:site_name'),
    description: meta('og:description', 'description'), images: [abs(meta('og:image:secure_url', 'og:image', 'twitter:image'))].filter(Boolean) };
  product.name ||= productRegion.name;
  if (product.price == null && productRegion.price != null) {
    product.price = productRegion.price;
    product.currency ||= productRegion.currency;
  }
  product.availability ||= productRegion.availability;
}

// Fall back to a single pass over visible prices. Only associate an old
// price with the current product when the amounts share a price block.
function domPrices(knownPrice, currency) {
  const scope = productRegion?.scope || root;
  let live = null, original = null;
  for (const el of scope.querySelectorAll(priceSelector)) {
    if (el.closest('[class*="recommend" i],[class*="carousel" i],[class*="similar" i],[class*="upsell" i]') || !vis(el)) continue;
    const value = norm(el.innerText || '');
    if (value.length > 60) continue;
    const pair = pricePair(value);
    const current = pair?.live || nodePrice(el, value, currency || pageCurrency) ||
      nodePrice(el, norm(el.getAttribute('content')), currency || pageCurrency);
    if (!current || (currency && current.currency !== currency) || struck(el)) continue;
    if (knownPrice != null && Math.abs(current.amount - Number(knownPrice)) >= 0.01) continue;
    if (live && current.amount > live.amount) continue;
    if (!live || current.amount < live.amount) original = null;
    live = current;
    if (pair) original = pair.original.amount;
    if (!original) {
      const old = el.querySelector('s,del,strike,[style*="line-through"]');
      const amount = old && vis(old) && parsePrice(old.textContent);
      if (amount && amount.currency === live.currency && amount.amount > live.amount) original = amount.amount;
    }
    if (original && knownPrice != null) break;
  }
  return { live, original };
}
const weidianItem = /(^|\.)weidian\.com$/i.test(sharedProductURL.hostname) && sharedProductURL.pathname === '/item.html';
if (weidianItem) {
  const priceNode = doc.querySelector('.cur-price, [class*="current-price"], [class*="curPrice"]');
  const priceText = norm(priceNode?.textContent) || doc.body.innerText.match(/[¥￥]\s*\d+(?:\.\d+)?/)?.[0];
  const amount = priceText?.replace(/^[¥￥]\s*/, '');
  const name = norm(doc.querySelector('.item-name')?.textContent) || meta('og:title') || norm(doc.title);
  if (name && amount && /^\d+(?:\.\d+)?$/.test(amount)) {
    product ||= { name, images: [abs(meta('og:image'))].filter(Boolean) };
    product.price = amount;
    product.currency = 'CNY';
  }
}
if (!product) {
  // Shops with no structured data at all (script-rendered storefronts): a visible price beside a buy button is a product page.
  try {
    const buy = [...doc.querySelectorAll('button,[role="button"],input[type="submit"],a[class*="cart" i],a[class*="bag" i]')].some(b => buyLabel.test(accessibleName(b) || b.value || ''));
    const h1 = doc.querySelector('h1');
    const prices = buy && h1 && domPrices();
    if (prices?.live) {
      product = { name: norm(h1.innerText) || meta('og:title'), brand: meta('product:brand', 'og:brand'), price: String(prices.live.amount), currency: prices.live.currency,
        availability: null, description: meta('og:description'), images: [abs(meta('og:image:secure_url', 'og:image', 'twitter:image'))].filter(Boolean),
        originalPrice: prices.original ? String(prices.original) : null };
      const gal = [...doc.querySelectorAll('[class*="gallery" i] img,[class*="carousel" i] img,[class*="slider" i] img,[class*="swiper" i] img,[class*="pdp" i] img,[class*="product" i] img')]
        .map(i => { const set = (i.getAttribute('srcset') || '').split(',').map(x => x.trim().split(/\s+/)).filter(x => x[0]); const big = set.length ? set[set.length - 1][0] : (i.currentSrc || i.src); return { u: abs(big), w: i.naturalWidth || 0 }; })
        .filter(x => x.u && x.w >= 300 && !/logo|icon|sprite|badge/i.test(x.u)).map(x => x.u);
      product.images = [...new Set(product.images.concat(gal))].slice(0, 12);
    }
  } catch (e) {}
}
const sizeOptionName = /size|taglia|gr(?:ö|oe|o)(?:ss|ß)e|taille|talla|tamanho|maat|サイズ|尺码|尺寸/i;
const colorOptionName = /colou?r|colore|farbe|couleur|kleur|カラー|色/i;
async function storefrontData() {
  const variantParam = () => { for (const u of [originalURL, location.href]) { try { const v = new URL(u).searchParams.get('variant'); if (v) return v; } catch (e) {} } return null; };
  const handle = location.pathname.match(/^(.*\/products\/[^/?#.]+)/);
  if (handle && (window.Shopify || doc.querySelector('link[href*="cdn.shopify.com"],script[src*="cdn.shopify.com"],link[href*="/cdn/shop/"]'))) {
    try {
      const ctl = new AbortController(); const timer = setTimeout(() => ctl.abort(), 5000);
      const res = await fetch(handle[1] + '.js', { credentials: 'same-origin', signal: ctl.signal, headers: { Accept: 'application/json' } });
      const text = res.ok ? await res.text() : ''; clearTimeout(timer);
      const j = text.trim().startsWith('{') ? JSON.parse(text) : null;
      if (j && Array.isArray(j.variants) && j.variants.length && Array.isArray(j.options)) {
        const names = j.options.map(o => String(typeof o === 'string' ? o : (o && o.name) || ''));
        const si = names.findIndex(n => sizeOptionName.test(n)), ci = names.findIndex(n => colorOptionName.test(n));
        const val = (v, i) => i < 0 ? null : (v['option' + (i + 1)] ?? (Array.isArray(v.options) ? v.options[i] : null));
        const valuesAt = i => i < 0 ? [] : [...new Set((Array.isArray(j.options[i].values) ? j.options[i].values : j.variants.map(v => val(v, i))).filter(Boolean).map(String))];
        const vid = variantID || requestedOptions.find(([k]) => k.toLowerCase() === 'variantid')?.[1] || (!requestedOptions.length && variantParam());
        const relevant = requestedOptions.filter(([key]) => !['variant','variantid'].includes(key.toLowerCase()));
        const requested = j.variants.find(v => String(v.id) === vid) || (relevant.length && j.variants.find(v =>
          relevant.every(([key, value]) => {
            const field = key.toLowerCase();
            const actual = field === 'sku' ? v.sku : val(v, field === 'size' ? si : ci);
            return actual != null && String(actual).toLowerCase() === value.toLowerCase();
          })));
        const selectedID = doc.querySelector('form[action*="/cart/add"] [name="id"]')?.value;
        const sel = requested || j.variants.find(v => String(v.id) === selectedID) || j.variants.find(v => v.available) || j.variants[0];
        const color = val(sel, ci);
        const sizes = valuesAt(si), colors = valuesAt(ci);
        const soldOut = sizes.filter(size => !j.variants.some(v => v.available && val(v, si) === size && (ci < 0 || val(v, ci) === color)));
        const images = distinctImages([].concat(j.images || []).map(u => abs(typeof u === 'string' ? u : u && u.src)).filter(Boolean));
        const featured = v => v && v.featured_image && abs(v.featured_image.src || v.featured_image);
        let photos = images;
        if (ci >= 0 && colors.length > 1) {
          const indexOf = u => u ? images.findIndex(x => keyOf(x) === keyOf(u)) : -1;
          const starts = colors.map(c => indexOf(featured(j.variants.find(v => val(v, ci) === c && featured(v)))));
          const mine = starts[colors.indexOf(color)];
          const later = starts.filter(i => i > mine);
          if (mine >= 0 && starts.filter(i => i >= 0).length > 1) photos = images.slice(mine, later.length ? Math.min(...later) : images.length);
          else if (featured(sel)) photos = distinctImages([featured(sel), ...images]);
        }
        const cents = n => n == null || n === '' ? null : +n / 100;
        return { platform: 'shopify', requested: !!requested, variantTitle: sel.title, sizes, colors, soldOut, photos, images, selectedColor: color, sku: sel.sku || null,
          price: cents(sel.price), compareAt: cents(sel.compare_at_price) > cents(sel.price) ? cents(sel.compare_at_price) : null,
          available: !!sel.available, anyAvailable: j.variants.some(v => v.available), currency: window.Shopify?.currency?.active || null, title: j.title, vendor: j.vendor };
      }
    } catch (e) {}
  }
  const woo = doc.querySelector('form.variations_form');
  if (woo) {
    try {
      const selects = [...woo.querySelectorAll('select[name^="attribute_"]')];
      const labelOf = sel => [sel.name, sel.id, sel.getAttribute('data-attribute_name'), sel.id && doc.querySelector(`label[for="${CSS.escape(sel.id)}"]`)?.textContent].join(' ');
      const sizeSel = selects.find(x => sizeOptionName.test(labelOf(x))), colorSel = selects.find(x => colorOptionName.test(labelOf(x)));
      const optionsOf = sel => sel ? [...sel.options].filter(o => o.value).map(o => ({ value: o.value, text: norm(o.text) })) : [];
      let rows = null; try { rows = JSON.parse(woo.getAttribute('data-product_variations') || 'null'); } catch (e) {}
      const sizeOpts = optionsOf(sizeSel);
      const soldOut = Array.isArray(rows) && sizeSel ? sizeOpts.filter(o => !rows.some(r => r.is_in_stock !== false && r.is_purchasable !== false &&
        [o.value, ''].includes(String((r.attributes || {})[sizeSel.getAttribute('data-attribute_name') || sizeSel.name] ?? '')))).map(o => o.text) : [];
      const images = Array.isArray(rows) ? distinctImages(rows.map(r => r.image && abs(r.image.full_src || r.image.url || r.image.src)).filter(Boolean)) : [];
      return { platform: 'woocommerce', sizes: sizeOpts.map(o => o.text), colors: optionsOf(colorSel).map(o => o.text), soldOut, photos: [], images };
    } catch (e) {}
  }
  return null;
}
const storefront = await storefrontData();
if (!product && storefront?.platform === 'shopify' && storefront.title && storefront.price != null) {
  product = { name: norm(storefront.title), brand: storefront.vendor, price: String(storefront.price), currency: storefront.currency,
    description: meta('og:description'), images: storefront.images.slice() };
}
if (product && storefront) {
  if (product.price == null && storefront.price != null) { product.price = String(storefront.price); product.currency ||= storefront.currency; }
  if (storefront.anyAvailable === false) product.availability = 'Out Of Stock';
  else if (!product.availability && storefront.available != null) product.availability = storefront.available ? 'In Stock' : 'Out Of Stock';
}
const declaredImages = product?.images || [];
if (product) {
  // Shopping details a listing card shows: variant sizes and colours, any
  // sold-out sizes, the struck-through original price, material, category.
  const cleanOpt = s => norm(s).replace(/\s*[-–(]\s*(sold out|out of stock|unavailable|notify me)\)?\s*$/i, '');
  const uniq = a => [...new Set(a.map(cleanOpt).filter(x => x && x.length <= 40 && !/^(select|choose|pick)\b/i.test(x)))];
  const soldOut = [];
  const groupIDs = new Set([prodLD?.['@id'], prodLD?.productGroupID, prodLD?.isVariantOf?.['@id'],
    prodLD?.isVariantOf?.productGroupID, typeof prodLD?.isVariantOf === 'string' && prodLD.isVariantOf].filter(Boolean));
  const variants = declared.concat(products.filter(o => o !== prodLD && !declaredSet.has(o) &&
    [o.isVariantOf?.['@id'], o.isVariantOf?.productGroupID, o.isVariantOf, o.inProductGroupWithID].some(id => groupIDs.has(id))));
  const ldValues = k => [].concat(prodLD ? prodLD[k] || [] : [], ...variants.map(v => [].concat(v[k] || []))).map(str).filter(Boolean);
  let sizes = uniq(ldValues('size')), colors = uniq(ldValues('color'));
  for (const v of variants) {
    const vo = [].concat(v.offers || [])[0];
    if (v.size && vo && /Out\s*of\s*Stock|Sold\s*Out|Discontinued/i.test(String(vo.availability || ''))) soldOut.push(str(v.size));
  }
  let compareAt = product.originalPrice || null;
  try {
    for (const s of doc.querySelectorAll('script[type="application/json"],script[data-product-json]')) {
      if (!/"variants"\s*:/.test(s.textContent) || !/"options"\s*:/.test(s.textContent)) continue;
      const j = JSON.parse(s.textContent); const p = j && j.product && j.product.variants ? j.product : j;
      if (!p || !Array.isArray(p.variants) || !Array.isArray(p.options)) continue;
      const names = p.options.map(o => String(typeof o === 'string' ? o : (o && o.name) || ''));
      const at = re => names.findIndex(n => re.test(n));
      const si = at(/size/i), ci = at(/colou?r/i);
      const valueOf = (v, i) => v['option' + (i + 1)] || (Array.isArray(v.options) ? v.options[i] : null);
      if (si >= 0 && !sizes.length) { sizes = uniq(p.variants.map(v => valueOf(v, si))); for (const v of p.variants) if (v.available === false) soldOut.push(valueOf(v, si)); }
      if (ci >= 0 && (!colors.length || p.handle === location.pathname.split('/').filter(Boolean).pop() ||
          p.variants.some(v => variantID && String(v.id) === variantID))) {
        colors = uniq([...colors, ...p.variants.map(v => valueOf(v, ci))]);
      }
      const v0 = p.variants.find(v => v.available !== false) || p.variants[0];
      if (v0 && v0.compare_at_price && v0.price && +v0.compare_at_price > +v0.price) {
        // Theme product JSON carries prices in cents; JSON-LD carries units.
        const cents = product.price != null && Math.abs(+v0.price / 100 - +product.price) < 0.01;
        compareAt = String(cents ? +v0.compare_at_price / 100 : +v0.compare_at_price);
      }
      if (sizes.length || colors.length) break;
    }
  } catch (e) {}
  if (storefront) {
    if (storefront.sizes.length) sizes = uniq(storefront.sizes);
    if (storefront.colors.length) colors = uniq([...storefront.colors, ...colors]);
    soldOut.push(...storefront.soldOut);
    if (!compareAt && storefront.compareAt) compareAt = String(storefront.compareAt);
  }
  const textOf = el => el ? (el.innerText || el.textContent || '') : '';
  const junkOption = t => /^(user ?name|e-?mail( address)?|pass ?word|log ?in|log ?out|sign ?in|sign ?up|sign ?out|register|search|subscribe|submit|cart|bag|basket|menu|account|my account|close|cancel|continue|checkout|forgot.*|remember me|apply|go|ok|yes|no|select|choose.*|select (a )?(size|colou?r)|please select.*|add to .*|buy now|share|wishlist|help|contact.*|country|language|currency)$/i.test(String(t).trim());
  const junkGroup = g => !!(g.closest(checkoutUI) || g.closest('nav,header,footer,dialog,[role="dialog"],[role="navigation"],[role="banner"],[class*="login" i],[class*="signin" i],[class*="sign-in" i],[class*="account" i],[class*="newsletter" i],[class*="search" i],[id*="login" i],[id*="signin" i]') || g.querySelector('input[type="password"],input[type="email"],input[type="text"],input[type="search"],input:not([type]),textarea'));
  const domOptions = re => {
    const out = [];
    for (const s of doc.querySelectorAll('select')) {
      const label = [s.name, s.id, s.getAttribute('aria-label'), s.labels && textOf(s.labels[0])].join(' ');
      if (!re.test(label) || junkGroup(s)) continue;
      for (const o of s.options) { if (!o.value || junkOption(o.text)) continue; out.push(o.text); if (o.disabled || /sold out|out of stock|unavailable/i.test(o.text)) soldOut.push(o.text); }
    }
    for (const i of doc.querySelectorAll('input[type="radio"]')) {
      if (!re.test(i.name || '') && !re.test(textOf(i.closest('fieldset') && i.closest('fieldset').querySelector('legend')))) continue;
      if (junkGroup(i)) continue;
      const text = accessibleName(i) || i.value; if (junkOption(text)) continue; out.push(text);
      if (i.disabled || /disabled|unavailable|sold/i.test(i.className + ' ' + ((i.labels && i.labels[0] && i.labels[0].className) || ''))) soldOut.push(text);
    }
    return uniq(out);
  };
  if (productRegion) {
    const options = productRegion.nodes.filter(node => node.role === 'option');
    const scopedSizes = options.filter(node => node.name === 'Size');
    const scopedColors = options.filter(node => node.name === 'Colour');
    if (!sizes.length) sizes = uniq(scopedSizes.map(node => node.value));
    colors = uniq([...colors, ...scopedColors.map(node => node.value)]);
    soldOut.push(...scopedSizes.filter(node => node.unavailable).map(node => node.value));
  }
  if (!sizes.length) sizes = domOptions(/size/i);
  colors = colors.map(colorText).filter(validColor);
  if (!colors.length) {
    const rows = doc.querySelectorAll('table.woocommerce-product-attributes tr,table[aria-label="Product Details" i] tr');
    colors = uniq([...rows].flatMap(row => {
      const label = norm(row.querySelector('th')?.textContent);
      const value = colorText(row.querySelector('td')?.textContent);
      return /^(colou?r|カラー|色)$/i.test(label) && validColor(value) && !row.closest(checkoutUI) ? [value] : [];
    }));
  }
  if (!colors.length || productRegion?.scope) {
    const scope = productRegion?.scope || root;
    const colorControls = [...scope.querySelectorAll('select,input[type="radio"],[role="radio"],[role="option"],button[data-color],a[data-color],[data-swatch-color]')];
    colors = uniq(colors.concat(colorControls.flatMap(control => {
      if (junkGroup(control)) return [];
      const swatch = control.getAttribute('data-color') || control.getAttribute('data-swatch-color');
      if (swatch && !/^#|^rgb/i.test(swatch) && validColor(swatch)) return [swatch];
      if (!colorSource(control)) return [];
      if (control.tagName === 'SELECT') return [...control.options].filter(option => option.value).map(option => option.text);
      const label = accessibleName(control);
      return label ? [label] : [];
    })));
  }
  const domSizeChips = () => {
    const out = [];
    const groups = [...doc.querySelectorAll('[class*="size" i],[id*="size" i],[aria-label*="size" i],[data-testid*="size" i],[role="radiogroup"],fieldset')]
      .filter(g => /size|サイズ/i.test([g.className, g.id, g.getAttribute('aria-label'), g.getAttribute('data-testid'), textOf(g.querySelector('legend,h2,h3,h4,label,[class*="title" i]'))].join(' ')));
    const selector = 'button,[role="radio"],[role="option"],li,label';
    for (const g of groups) {
      if (g.querySelectorAll(selector).length > 60 || junkGroup(g)) continue;
      for (const c of g.querySelectorAll(selector)) {
        if (c.closest(checkoutUI) || c.querySelector(selector)) continue;
        const text = accessibleName(c);
        if (!text || text.length > 24 || junkOption(text)) continue;
        const flat = text.replace(/\s*[-–(,]?\s*(sold out|out of stock|unavailable|notify me|入荷通知|在庫なし)\)?\s*$/i, '');
        out.push(flat);
        if (unavailable(c) || /sold|disabled|unavailable|out-of-stock|soldout/i.test(c.className + ' ' + text)) soldOut.push(flat);
      }
      if (out.length) break;
    }
    return uniq(out);
  };
  if (!sizes.length) sizes = domSizeChips();
  sizes = sizes.filter(x => !junkOption(x) && !/^\s*(colou?r|shade|finish)\s*:/i.test(x));
  colors = colors.map(colorText).filter(x => validColor(x) && !junkOption(x));
  try {
    const galleryScope = productRegion?.scope || doc;
    const gallerySelector = '[class*="gallery" i],[class*="carousel" i],[class*="slider" i],[class*="swiper" i],[class*="product-image" i],[class*="productimage" i],[class*="pdp-image" i],[class*="media" i],[class*="thumb" i],[data-testid*="gallery" i],[data-testid*="image" i],[class*="slick" i]';
    const galleryRoots = [...galleryScope.querySelectorAll(gallerySelector)]
      .filter(g => !g.closest('nav,header,footer,dialog,[role="dialog"],[class*="recommend" i],[class*="related" i],[class*="recently" i],[class*="upsell" i],[class*="cross" i],[class*="carousel-recs" i]'));
    const found = galleryImages(galleryRoots.slice(0, 12), !!productRegion?.scope);
    product.images = distinctImages([...(product.images || []), ...found.map(image => image.u), ...(storefront?.images || [])]).filter(u => !brandingImage(u));
  } catch (e) {}
  if (!product.rating) {
    const rv = doc.querySelector('[itemprop="ratingValue"]'); const rc = doc.querySelector('[itemprop="reviewCount"],[itemprop="ratingCount"]');
    let value = rv && (rv.getAttribute('content') || textOf(rv)), count = rc && (rc.getAttribute('content') || textOf(rc));
    if (!value) { const a = [...doc.querySelectorAll('[aria-label]')].map(e => e.getAttribute('aria-label')).find(l => /\b[0-5](\.\d)?\s*(out of|\/)\s*5/i.test(l) || /\b[0-5](\.\d)?\s*stars?\b/i.test(l)); const m = a && a.match(/([0-5](?:\.\d)?)/); if (m) value = m[1]; }
    if (value) product.rating = { value: norm(String(value)), count: count ? norm(String(count)).replace(/[^\d,]/g, '') || null : null };
  }
  if (!product.brand) product.brand = storefront?.vendor || meta('og:site_name');
  if (product.brand) { const b = norm(String(product.brand).split(/\s[|\u2013\u2014-]\s|:\s/)[0]); product.brand = b && !/^https?:/i.test(b) && b.toLowerCase() !== norm(product.name || '').toLowerCase() ? b : null; }
  if (!compareAt && prodLD) {
    const specs = offers.flatMap(o => [].concat(o.priceSpecification || []));
    const list = specs.find(p => p && /Strikethrough|ListPrice|SRP|MSRP/i.test(String(p.priceType || '')));
    if (list && list.price != null && +list.price > +product.price) compareAt = String(list.price);
  }
  if (productRegion?.originalPrice != null && product.currency === productRegion.currency &&
      Math.abs(+product.price - productRegion.price) < 0.01) compareAt = String(productRegion.originalPrice);
  if (!compareAt) { const m = meta('product:original_price:amount', 'og:original_price:amount'); if (m && +m > +product.price) compareAt = m; }
  if (!linkedVariant && (!compareAt || product.price == null)) {
    const { live, original } = domPrices(product.price, product.currency);
    if (live && product.price == null) {
      product.price = String(live.amount);
      product.currency ||= live.currency;
    }
    if (original) compareAt = String(original);
  }
  const category = prodLD && str(prodLD.category);
  Object.assign(product, {
    sizes: sizes.slice(0, 40), soldOutSizes: uniq(soldOut).filter(s => sizes.includes(s)), colors: colors.slice(0, 24),
    material: prodLD ? str(prodLD.material) : null, category: category ? category.split('>').pop().trim() : null, originalPrice: compareAt,
  });
  for (const k of Object.keys(product)) if (product[k] == null || product[k] === '' || (Array.isArray(product[k]) && !product[k].length)) delete product[k];
}

const article = ld.find(o => typeOf(o).some(t => /Article|BlogPosting|NewsArticle|TechArticle/.test(t)));
const authorOf = a => { const arr = [].concat(a || []).map(x => typeof x === 'string' ? x : x && x.name).filter(Boolean); return arr.length ? [...new Set(arr)].join(', ') : null; };
const authorEl = doc.querySelector('[rel="author"],[itemprop="author"],.byline,.author');
const byline = meta('author', 'article:author', 'parsely-author') || authorOf(article && article.author) || (authorEl ? norm(authorEl.innerText) : null) || null;
const timeEl = doc.querySelector('time[datetime]');
const published = meta('article:published_time', 'og:article:published_time', 'date', 'datePublished', 'pubdate') || (article && article.datePublished) || (timeEl ? timeEl.getAttribute('datetime') : null) || null;

function distinctImages(urls) {
  const seen = new Set();
  return urls.filter(url => {
    const key = keyOf(url);
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  }).slice(0, 24);
}

function galleryImages(regions, includeLazy) {
  const photos = [];
  const seen = new Set();
  for (const region of regions) {
    for (const img of region.querySelectorAll('img')) {
      if (img.closest(colorControl)) continue;
      const zoom = img.getAttribute('data-zoom') || img.getAttribute('data-zoom-image') || img.getAttribute('data-large') ||
        img.getAttribute('data-hires') || img.getAttribute('data-full');
      const lazy = includeLazy && (img.getAttribute('data-src') || img.getAttribute('data-original'));
      const url = abs(zoom || lazy || bestSrc(img));
      if (!url || url.startsWith('data:') || /(sprite|logo|icon|badge|placeholder|spacer|1x1|swatch|\.svg)/i.test(url) || brandingImage(url, img.alt) || img.closest(checkoutUI)) continue;
      const width = img.getBoundingClientRect().width;
      if (!lazy && !zoom && ((img.naturalWidth && img.naturalWidth < 120) || (width && width < 40))) continue;
      const key = keyOf(url);
      if (seen.has(key)) continue;
      seen.add(key);
      photos.push({ t: 'img', u: url, a: norm(img.alt) || undefined });
    }
  }
  return photos.slice(0, 24);
}

function selectedGallery() {
  const host = location.hostname;
  const isJCrew = /(^|\.)jcrew\.com$/i.test(host);
  const isNike = /(^|\.)nike\.com$/i.test(host);
  const isNordstrom = /(^|\.)nordstrom\.com$/i.test(host);
  if (isNike) {
    const color = product.colors?.[0];
    const gallery = galleryImages(doc.querySelectorAll('.AdaptableGallery,[class~="product-imagery"],[data-testid="pdp-image-gallery"]'), true);
    const exact = gallery.filter(photo => !color || photo.a?.toLowerCase().endsWith(' - ' + color.toLowerCase()));
    const angles = exact.length ? exact : gallery;
    const photos = angles.length ? angles : distinctImages(declaredImages).map(u => ({ t: 'img', u }));
    const label = angles.find(photo => photo.a?.includes(' - '))?.a.split(' - ').pop();
    return photos.length ? { photos, color: color || label } : null;
  }
  if (isNordstrom) {
    const color = productRegion?.nodes.find(node => node.name === 'Colour' && node.selected)?.value;
    if (!color) return null;
    const suffix = ', color, ' + color.toLowerCase();
    const images = [...doc.images].filter(img => img.alt.toLowerCase().endsWith(suffix) && !img.closest(colorControl));
    const urls = distinctImages(images.map(bestSrc).filter(Boolean));
    return { color, photos: urls.length ? urls.map(u => ({ t: 'img', u })) : null };
  }
  if (!isJCrew) return null;
  const params = new URL(originalURL).searchParams;
  const active = doc.querySelector('[class*="ProductPriceSwatches__color"][aria-checked="true"]');
  const activeCode = active?.className.match(/colors-list__item-([a-z0-9]+)/i)?.[1];
  const code = params.get('colorCode') || new URL(location.href).searchParams.get('colorCode') || activeCode;
  if (!code || !/^[a-z0-9]+$/i.test(code)) return null;
  const swatch = [...doc.querySelectorAll('[class*="ProductPriceSwatches__color"][aria-label]')]
    .find(el => el.classList.contains('colors-list__item-' + code));
  const item = params.get('colorProductCode') || swatch?.querySelector('img')?.src.match(/\/s7-img-facade\/([a-z0-9]+)_/i)?.[1] ||
    location.pathname.split('/').pop();
  if (!item || !/^[a-z0-9]+$/i.test(item)) return null;
  const asset = new RegExp('^' + item + '_' + code + '(?:_(?!sw(?:$|_))[^/]+)?$', 'i');
  const file = url => new URL(url).pathname.split('/').pop();
  const photos = galleryImages(doc.querySelectorAll('[class*="ProductGallery"][class*="slide" i],[class*="ProductGallery"][class*="image-container" i]'), true)
    .filter(photo => asset.test(file(photo.u)));
  const declared = (product.images || []).filter(url => asset.test(file(url)));
  const urls = distinctImages([...photos.map(photo => photo.u), ...declared]);
  const swatchImage = swatch?.querySelector('img');
  if (!urls.length && swatchImage) {
    const source = new URL(swatchImage.src);
    if (source.hostname === host && source.pathname.endsWith('_sw')) {
      source.pathname = source.pathname.slice(0, -3);
      source.search = '$crop1254$';
      urls.push(source.href);
    }
  }
  const color = colorText(swatch?.getAttribute('aria-label') || '');
  const renderedSKU = product.sku?.toLowerCase();
  const mismatched = activeCode ? activeCode.toLowerCase() !== code.toLowerCase() :
    !!renderedSKU && renderedSKU !== (item + '-' + code).toLowerCase();
  return { color, photos: urls.map(u => ({ t: 'img', u })), sku: item + '-' + code, mismatched };
}

const contentRoot = productRegion?.scope || root;
await walk(contentRoot, { product: !!product });

let selectedColor = productRegion?.nodes.find(node => node.name === 'Colour' && node.selected)?.value || null;
let lead = abs(meta('og:image:secure_url', 'og:image', 'twitter:image', 'twitter:image:src'));
if (product) {
  const storeSelection = storefront?.photos?.length && (!linkedVariant || storefront.requested) ? { photos: storefront.photos.map(u => ({ t: 'img', u })), color: storefront.selectedColor, sku: storefront.sku } : null;
  if (storefront?.requested && !linkedVariant) {
    product.variantTitle = storefront.variantTitle;
    product.sku = storefront.sku || product.sku;
    if (storefront.price != null) {
      product.price = String(storefront.price);
      product.originalPrice = storefront.compareAt;
      product.currency = storefront.currency || product.currency;
      delete product.high;
      delete product.low;
    }
    product.availability = storefront.available ? 'In Stock' : 'Out Of Stock';
  }
  if (linkedVariant && linkedVariant.photos.length) linkedVariant.photos = distinctImages([...linkedVariant.photos.map(p => p.u), ...(product.images || [])]).map(u => ({ t: 'img', u }));
  const selection = storeSelection || (linkedVariant?.photos.length ? linkedVariant : null) || selectedGallery();
  selectedColor = linkedVariant?.color || storefront?.selectedColor || selection?.color || selectedColor;
  if (selectedColor && !validColor(selectedColor)) selectedColor = null;
  if (selectedColor) {
    product.selectedColor = selectedColor;
    product.colors = [...new Map([selectedColor, ...(product.colors || [])].map(value => [value.toLowerCase(), value])).values()];
  }
  if (selection?.sku && !linkedVariant?.sku) product.sku = selection.sku;
  if (linkedVariant) {
    product.variantTitle = linkedVariant.title;
    product.price = linkedVariant.price;
    product.currency = linkedVariant.currency || product.currency;
    product.originalPrice = linkedVariant.originalPrice;
    delete product.high;
    delete product.low;
  }
  product.currency ||= storefront?.currency || pageCurrency || (productRegion?.price === Number(product.price) ? productRegion.currency : null);
  if (weidianItem) product.currency = 'CNY';
  if (selection?.mismatched) {
    for (const key of ['price', 'originalPrice', 'currency', 'availability', 'sizes', 'soldOutSizes']) delete product[key];
    if (!product.colors?.length) product.colors = selectedColor ? [selectedColor] : [];
    productRegion?.nodes.splice(1, productRegion.nodes.length - 1);
  }
  if (selection?.photos?.length) {
    const textBlocks = selection.mismatched
      ? [{ t: 'h', x: product.name, l: 1 }, ...(product.description ? [{ t: 'p', x: product.description }] : [])]
      : blocks.filter(block => block.t !== 'img');
    blocks.length = 0;
    blocks.push(...selection.photos, ...textBlocks);
    product.images = selection.photos.map(photo => photo.u);
    lead = product.images[0] || null;
  } else if (product.images) {
    const gallery = [];
    for (const url of product.images.slice(0, 24)) {
      const key = keyOf(url);
      const existing = productRegion?.scope ? blocks.findIndex(block => block.t === 'img' && keyOf(block.u || '') === key) : -1;
      if (existing >= 0) gallery.push(blocks.splice(existing, 1)[0]);
      else if (!seenImg.has(key)) { seenImg.add(key); gallery.push({ t: 'img', u: url }); }
    }
    blocks.unshift(...gallery);
  }
  if (selectedColor && productRegion && !productRegion.nodes.some(node => node.selected && node.value?.toLowerCase() === selectedColor.toLowerCase())) {
    productRegion.nodes.splice(1, 0, { role: 'option', name: 'Colour', value: selectedColor, selected: true });
  }
}

if (product?.images?.length) lead = product.images[0];
else if (lead && brandingImage(lead)) lead = null;
const capturedLead = lead && blocks.find(block => block.t === 'img' && keyOf(block.u || '') === keyOf(lead));
return JSON.stringify({
  selectedColor, title: meta('og:title', 'twitter:title') || norm(doc.title) || norm((doc.querySelector('h1') || {}).innerText),
  siteName: meta('og:site_name', 'application-name'), byline: byline && !/^https?:/.test(byline) ? byline : null, published, description: meta('og:description', 'description', 'twitter:description'),
  lead: capturedLead?.u || lead, canonical: abs((doc.querySelector('link[rel="canonical"]') || {}).href),
  product, productRegion: productRegion?.nodes, blocks, rootTag: contentRoot.tagName + (contentRoot.className && typeof contentRoot.className === 'string' ? '.' + contentRoot.className.split(' ')[0] : ''), textLength: (contentRoot.innerText || '').length
});

"""#
}
