import Foundation

extension WebPageArchiveService {
    static let richCaptureScript = #"""
const sleep = ms => new Promise(r => setTimeout(r, ms));
const MAX_BLOCKS = 1500, MAX_IMAGES = 220, MAX_DATA = 2500000;
const doc = document;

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
const keyOf = u => u.startsWith('data:') ? u.slice(0, 120) + u.length : u.split('?')[0].replace(/_(\d+x\d*|x\d+)(?=\.\w+$)/, '').replace(/-\d+x\d+(?=\.\w+$)/, '');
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
    if (n !== root && junkEl(n) && !n.contains(root)) continue;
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
    if (t === 'IMG') { if (usableImg(n)) addImage(bestSrc(n), n.alt, null, n.naturalWidth, n.naturalHeight, n.getBoundingClientRect().width); continue; }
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
let product = null;
const isProd = o => typeOf(o).some(t => /^Product(Group)?$/.test(t));
// Some shops publish a plain Product (sale price) and a ProductGroup (variants) side by side: use the group, keep the plain Product's offers.
const prodLD = ld.find(o => isProd(o) && o.hasVariant) || ld.find(isProd);
const plainLD = ld.find(o => o !== prodLD && isProd(o) && !o.hasVariant && norm(o.name) === norm(prodLD && prodLD.name));
const variantsOf = o => o ? [o.hasVariant].flat(Infinity).filter(v => v && typeof v === 'object') : [];
const availText = a => { const t = String(a).split('/').pop(); const k = t.replace(/\s+/g, '').toLowerCase(); const map = { instock: 'In Stock', outofstock: 'Out Of Stock', soldout: 'Sold Out', preorder: 'Pre-Order', backorder: 'Backorder', limitedavailability: 'Limited Availability', discontinued: 'Discontinued', instoreonly: 'In Store Only', onlineonly: 'Online Only' }; return map[k] || t.replace(/([a-z])([A-Z])/g, '$1 $2'); };
if (prodLD) {
  // A ProductGroup carries no offers of its own: price, stock and photos live on each variant.
  const group = variantsOf(prodLD);
  const offers = [plainLD && plainLD.offers, prodLD.offers].concat(group.map(v => v.offers)).flatMap(x => [].concat(x || [])).flatMap(o => o && o.offers ? [].concat(o.offers) : [o]).filter(Boolean);
  const specOf = o => [].concat(o.priceSpecification || []).filter(Boolean);
  const livePrice = o => { if (o.price != null && o.price !== '') return o.price; if (o.lowPrice != null) return o.lowPrice; const sp = specOf(o).find(x => !/Strikethrough|ListPrice|SRP|MSRP/i.test(String(x.priceType || '')) && x.price != null); return sp ? sp.price : null; };
  const o = offers.find(x => livePrice(x) != null && /InStock|LimitedAvailability|PreOrder/i.test(String(x.availability || ''))) || offers.find(x => livePrice(x) != null) || offers[0] || {};
  const imgOf = i => typeof i === 'string' ? i : (i && (i.url || i.contentUrl));
  const imgs = [].concat(prodLD.image || [], ...group.slice(0, 12).map(v => v.image || [])).map(imgOf).map(abs).filter(Boolean);
  const prices = offers.map(x => parseFloat(livePrice(x))).filter(x => !isNaN(x));
  const rating = prodLD.aggregateRating;
  const inStock = offers.some(x => /InStock|LimitedAvailability/i.test(String(x.availability || '')));
  const availOffer = inStock ? offers.find(x => /InStock|LimitedAvailability/i.test(String(x.availability || ''))) : o;
  product = { name: norm(prodLD.name), brand: str(prodLD.brand), sku: str(prodLD.sku) || str(prodLD.mpn) || str(prodLD.productGroupID), description: norm(prodLD.description) || null,
    price: livePrice(o), high: prices.length > 1 ? Math.max(...prices) : null, low: prices.length > 1 ? Math.min(...prices) : null, currency: o.priceCurrency || (specOf(o)[0] || {}).priceCurrency || null,
    availability: (availOffer && availOffer.availability ? availText(availOffer.availability) : null), images: [...new Set(imgs)].map(u => u.replace(/_(\d+)x(?=\.\w+(\?|$))/, '_1600x')),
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
  if (item && prop(item, 'price')) product = { name: prop(item, 'name'), brand: prop(item, 'brand'), price: prop(item, 'price'), currency: prop(item, 'priceCurrency'), availability: (prop(item, 'availability') || '').split('/').pop().replace(/([a-z])([A-Z])/g, '$1 $2') || null, images: [abs(prop(item, 'image'))].filter(Boolean) };
}
if (product) {
  // Shopping details a listing card shows: variant sizes and colours, any
  // sold-out sizes, the struck-through original price, material, category.
  const cleanOpt = s => norm(s).replace(/\s*[-–(]\s*(sold out|out of stock|unavailable|notify me)\)?\s*$/i, '');
  const uniq = a => [...new Set(a.map(cleanOpt).filter(x => x && x.length <= 40 && !/^(select|choose|pick)\b/i.test(x)))];
  const soldOut = [];
  const declared = variantsOf(prodLD);
  const variants = prodLD ? declared.concat(ld.filter(o => o !== prodLD && o.isVariantOf && typeOf(o).includes('Product') && !declared.includes(o))) : [];
  const ldValues = k => [].concat(prodLD ? prodLD[k] || [] : [], ...variants.map(v => [].concat(v[k] || []))).map(str).filter(Boolean);
  let sizes = uniq(ldValues('size')), colors = uniq(ldValues('color'));
  for (const v of variants) {
    const vo = [].concat(v.offers || [])[0];
    if (v.size && vo && /Out\s*of\s*Stock|SoldOut|Discontinued/i.test(String(vo.availability || ''))) soldOut.push(str(v.size));
  }
  let compareAt = null;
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
      if (ci >= 0 && !colors.length) colors = uniq(p.variants.map(v => valueOf(v, ci)));
      const v0 = p.variants.find(v => v.available !== false) || p.variants[0];
      if (v0 && v0.compare_at_price && v0.price && +v0.compare_at_price > +v0.price) {
        // Theme product JSON carries prices in cents; JSON-LD carries units.
        const cents = product.price != null && Math.abs(+v0.price / 100 - +product.price) < 0.01;
        compareAt = String(cents ? +v0.compare_at_price / 100 : +v0.compare_at_price);
      }
      if (sizes.length || colors.length) break;
    }
  } catch (e) {}
  const textOf = el => el ? (el.innerText || el.textContent || '') : '';
  const domOptions = re => {
    const out = [];
    for (const s of doc.querySelectorAll('select')) {
      const label = [s.name, s.id, s.getAttribute('aria-label'), s.labels && textOf(s.labels[0])].join(' ');
      if (!re.test(label)) continue;
      for (const o of s.options) { if (!o.value) continue; out.push(o.text); if (o.disabled || /sold out|out of stock|unavailable/i.test(o.text)) soldOut.push(o.text); }
    }
    for (const i of doc.querySelectorAll('input[type="radio"]')) {
      if (!re.test(i.name || '') && !re.test(textOf(i.closest('fieldset') && i.closest('fieldset').querySelector('legend')))) continue;
      const text = (i.labels && textOf(i.labels[0])) || i.value; out.push(text);
      if (i.disabled || /disabled|unavailable|sold/i.test(i.className + ' ' + ((i.labels && i.labels[0] && i.labels[0].className) || ''))) soldOut.push(text);
    }
    return uniq(out);
  };
  if (!sizes.length) sizes = domOptions(/size/i);
  if (!colors.length) colors = domOptions(/colou?r/i);
  if (!compareAt && prodLD) {
    const everyOffer = [prodLD.offers, plainLD && plainLD.offers].concat(variantsOf(prodLD).map(v => v && v.offers)).flatMap(x => [].concat(x || [])).flatMap(o => o && o.offers ? [].concat(o.offers) : [o]);
    const specs = everyOffer.flatMap(o => [].concat((o && o.priceSpecification) || []));
    const list = specs.find(p => p && /Strikethrough|ListPrice|SRP|MSRP/i.test(String(p.priceType || '')));
    if (list && list.price != null && +list.price > +product.price) compareAt = String(list.price);
  }
  if (!compareAt) {
    // Shops that publish only the sale price in structured data show the old one in the price block: two amounts, the second equal to the live price (or a struck-through one).
    try {
      const amt = t => [...String(t).matchAll(/(?:US\s?)?[$\u20ac\u00a3\u00a5]\s?(\d{1,3}(?:,\d{3})*(?:\.\d{1,2})?|\d+(?:\.\d{1,2})?)/g)].map(m => parseFloat(m[1].replace(/,/g, '')));
      const live = parseFloat(product.price);
      for (const el of doc.querySelectorAll('[class*="rice" i],[data-test*="price" i],[data-testid*="price" i]')) {
        if (isHidden(el) || el.closest('[class*="ecommend" i],[class*="arousel" i],[class*="imilar" i]')) continue;
        const nums = amt(el.innerText || el.textContent);
        if (nums.length >= 2 && nums.length <= 3 && Math.abs(nums[nums.length - 1] - live) < 0.01 && nums[0] > live) { compareAt = String(nums[0]); break; }
        const struck = [...el.querySelectorAll('s,del,strike,[style*="line-through"]')].map(e => amt(e.textContent)[0]).find(n => n > live);
        if (struck) { compareAt = String(struck); break; }
      }
    } catch (e) {}
  }
  if (!compareAt) { const m = meta('product:original_price:amount', 'og:original_price:amount'); if (m && +m > +product.price) compareAt = m; }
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

await walk(root, { product: !!product });

if (product && product.images) {
  const gallery = [];
  for (const u of product.images.slice(0, 8)) { const k = keyOf(u); if (!seenImg.has(k)) { seenImg.add(k); gallery.push({ t: 'img', u }); } }
  blocks.unshift(...gallery);
}

return JSON.stringify({
  title: meta('og:title', 'twitter:title') || norm(doc.title) || norm((doc.querySelector('h1') || {}).innerText),
  siteName: meta('og:site_name', 'application-name'), byline: byline && !/^https?:/.test(byline) ? byline : null, published, description: meta('og:description', 'description', 'twitter:description'),
  lead: abs(meta('og:image:secure_url', 'og:image', 'twitter:image', 'twitter:image:src')), canonical: abs((doc.querySelector('link[rel="canonical"]') || {}).href),
  product, blocks, rootTag: root.tagName + (root.className && typeof root.className === 'string' ? '.' + root.className.split(' ')[0] : ''), textLength: (root.innerText || '').length
});

"""#
}
