import Foundation

// MARK: - Scripts the browser pane runs inside pages
//
// The pane is a WKWebView, which has no DevTools protocol to drive. So the tools work through two scripts:
//
// - `agent` runs in a content world of its own (the page's scripts can't see or change it), as the body of an async
//   function with one argument, `payload` (a JSON request {op, args}); WKWebView.callAsyncJavaScript runs it. It reads
//   the page into the tree `BrowserSnapshot` turns into the outline, and clicks, types, scrolls and reads the page the
//   way Ludworks Browser's in-page helpers (driver.js) do. It installs itself once per document; each answer is a JSON
//   text with the document's id, so refs from an earlier document are caught.
// - `pageHook` runs in the page's own world from the start of every document: it reports console messages, uncaught
//   errors, in-page navigations and title changes to the app.
//
// Events made here are synthetic (isTrusted is false): a page that insists on real input, or a menu opened by CSS
// :hover alone, may not react. The pane says so where it matters.

public enum BrowserScripts {
    /// The name of the content world `agent` runs in.
    public static let world = "vision-browser-agent"

    /// The message handler `pageHook` posts to.
    public static let messageHandler = "visionPage"

    public static let agent = #"""
if (!globalThis.__visionAgent) {
  globalThis.__visionAgent = (() => {
    const state = {
      doc: Math.random().toString(36).slice(2, 10) + Date.now().toString(36),
      next: 1,
      byId: new Map(),
      ids: new WeakMap(),
      focused: null,
      count: 0,
      truncated: false,
    };
    const MAX_NODES = 15000;
    const MAX_OPTIONS = 100;
    const SKIP_TAGS = new Set(['script', 'style', 'noscript', 'template', 'head', 'meta', 'link', 'base', 'title', 'param', 'source', 'track']);
    const FROM_CONTENT = new Set(['button', 'link', 'heading', 'checkbox', 'radio', 'menuitem', 'menuitemcheckbox', 'menuitemradio',
      'option', 'tab', 'treeitem', 'cell', 'columnheader', 'rowheader', 'switch', 'tooltip', 'DisclosureTriangle', 'LabelText',
      'Legend', 'caption', 'Figcaption', 'MenuListOption']);
    const TEXT_TYPES = new Set(['text', 'email', 'password', 'search', 'tel', 'url', 'number', '']);
    const VALUE_TYPES = new Set(['date', 'time', 'datetime-local', 'month', 'week', 'color', 'range']);
    const FOCUSABLE = 'a[href], area[href], button, input:not([type=hidden]), select, textarea, summary, iframe, [tabindex], ' +
      '[contenteditable=""], [contenteditable="true"], [contenteditable="plaintext-only"]';

    const collapse = (s) => String(s == null ? '' : s).replace(/\s+/g, ' ').trim();
    const cut = (s, n) => (s.length > n ? s.slice(0, n - 1) + '…' : s);
    const styleOf = (el) => {
      try {
        return (el.ownerDocument.defaultView || window).getComputedStyle(el);
      } catch (e) {
        return null;
      }
    };
    const attr = (el, name) => (el.getAttribute ? el.getAttribute(name) : null);

    // MARK: Elements and their numbers

    function idOf(el) {
      let id = state.ids.get(el);
      if (!id) {
        id = state.next++;
        state.ids.set(el, id);
        state.byId.set(id, new WeakRef(el));
      }
      return id;
    }

    function element(a) {
      if (a.doc && a.doc !== state.doc) throw new Error('stale');
      const ref = state.byId.get(a.nid);
      const el = ref ? ref.deref() : null;
      if (!el || !el.isConnected) throw new Error('stale');
      return el;
    }

    function childNodesOf(node) {
      if (node.nodeType === 1) {
        if (node.localName === 'slot' && typeof node.assignedNodes === 'function') {
          const assigned = node.assignedNodes({ flatten: true });
          if (assigned.length) return Array.from(assigned);
        }
        if (node.shadowRoot) return Array.from(node.shadowRoot.childNodes);
      }
      return Array.from(node.childNodes || []);
    }

    function deepActive(doc) {
      let a = doc.activeElement;
      for (let i = 0; a && i < 20; i++) {
        if (a.shadowRoot && a.shadowRoot.activeElement) {
          a = a.shadowRoot.activeElement;
          continue;
        }
        if (a.localName === 'iframe' || a.localName === 'frame') {
          let inner = null;
          try {
            inner = a.contentDocument ? a.contentDocument.activeElement : null;
          } catch (e) {
            inner = null;
          }
          if (inner && inner !== a.contentDocument.body) {
            a = inner;
            continue;
          }
        }
        break;
      }
      return a;
    }

    function isHidden(el, style) {
      if (attr(el, 'aria-hidden') === 'true') return true;
      if (!style) return false;
      return style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse';
    }

    function inSectioning(el) {
      return !!(el.parentElement && el.parentElement.closest('article, aside, main, nav, section'));
    }

    function hasLabel(el) {
      return !!(collapse(attr(el, 'aria-label')) || attr(el, 'aria-labelledby') || collapse(attr(el, 'title')));
    }

    // MARK: Roles, names, values and states

    function roleOf(el, tag) {
      const explicit = collapse(attr(el, 'role')).split(' ')[0].toLowerCase();
      if (explicit && explicit !== 'none' && explicit !== 'presentation') return explicit;
      if (explicit) return 'none';
      if (el.isContentEditable && el.parentElement && !el.parentElement.isContentEditable) return 'textbox';
      switch (tag) {
        case 'a':
        case 'area':
          return el.hasAttribute('href') ? 'link' : 'generic';
        case 'button':
          return 'button';
        case 'input': {
          const type = String(el.type || 'text').toLowerCase();
          switch (type) {
            case 'button': case 'submit': case 'reset': case 'image': case 'file': return 'button';
            case 'checkbox': return el.hasAttribute('switch') ? 'switch' : 'checkbox';
            case 'radio': return 'radio';
            case 'range': return 'slider';
            case 'number': return 'spinbutton';
            case 'search': return el.hasAttribute('list') ? 'combobox' : 'searchbox';
            case 'color': return 'ColorWell';
            case 'date': case 'month': case 'week': return 'Date';
            case 'datetime-local': return 'DateTime';
            case 'time': return 'InputTime';
            default: return el.hasAttribute('list') ? 'combobox' : 'textbox';
          }
        }
        case 'textarea': return 'textbox';
        case 'select': return el.multiple || el.size > 1 ? 'listbox' : 'combobox';
        case 'option': return 'option';
        case 'optgroup': return 'group';
        case 'h1': case 'h2': case 'h3': case 'h4': case 'h5': case 'h6': return 'heading';
        case 'img': return attr(el, 'alt') === '' && !hasLabel(el) ? 'none' : 'img';
        case 'svg': return hasLabel(el) || el.querySelector('title') ? 'img' : 'none';
        case 'nav': return 'navigation';
        case 'main': return 'main';
        case 'header': return inSectioning(el) ? 'generic' : 'banner';
        case 'footer': return inSectioning(el) ? 'generic' : 'contentinfo';
        case 'aside': return 'complementary';
        case 'section': return hasLabel(el) ? 'region' : 'generic';
        case 'article': return 'article';
        case 'form': return 'form';
        case 'search': return 'search';
        case 'dialog': return 'dialog';
        case 'ul': case 'ol': case 'menu': return 'list';
        case 'li': return 'listitem';
        case 'dl': return 'DescriptionList';
        case 'dt': return 'DescriptionListTerm';
        case 'dd': return 'DescriptionListDetail';
        case 'table': return 'table';
        case 'tr': return 'row';
        case 'td': return 'cell';
        case 'th': return 'columnheader';
        case 'caption': return 'caption';
        case 'p': return 'paragraph';
        case 'blockquote': return 'blockquote';
        case 'pre': return 'Pre';
        case 'hr': return 'separator';
        case 'figure': return 'figure';
        case 'figcaption': return 'Figcaption';
        case 'label': return 'LabelText';
        case 'fieldset': case 'details': return 'group';
        case 'legend': return 'Legend';
        case 'summary': return 'DisclosureTriangle';
        case 'progress': return 'progressbar';
        case 'meter': return 'meter';
        case 'iframe': case 'frame': return 'Iframe';
        case 'video': return 'Video';
        case 'audio': return 'Audio';
        case 'canvas': return 'Canvas';
        case 'strong': case 'b': return 'strong';
        case 'em': case 'i': return 'emphasis';
        case 'code': case 'kbd': case 'samp': return 'code';
        case 'mark': return 'mark';
        case 'time': return 'time';
        case 'sub': return 'subscript';
        case 'sup': return 'superscript';
        case 'del': case 's': return 'deletion';
        case 'ins': return 'insertion';
        case 'abbr': return 'Abbr';
        case 'br': return 'LineBreak';
        default: return 'generic';
      }
    }

    // The visible text inside a node, for names that come from content. Inline pieces join without a space.
    function textOf(node, depth) {
      if (depth > 30) return '';
      if (node.nodeType === 3) return node.nodeValue || '';
      if (node.nodeType !== 1 && node.nodeType !== 11) return '';
      if (node.nodeType === 1) {
        const tag = node.localName;
        if (SKIP_TAGS.has(tag)) return '';
        if (tag === 'img') return ' ' + (attr(node, 'alt') || '') + ' ';
        if (tag === 'input') {
          const type = String(node.type || '').toLowerCase();
          return type === 'button' || type === 'submit' || type === 'reset' ? ' ' + node.value + ' ' : '';
        }
        if (tag === 'select' || tag === 'textarea') return '';
        const style = styleOf(node);
        if (isHidden(node, style)) return '';
        const label = attr(node, 'aria-label');
        if (label && label.trim() && depth > 0) return ' ' + label + ' ';
        const block = !style || !String(style.display).startsWith('inline');
        let out = '';
        for (const c of childNodesOf(node)) out += textOf(c, depth + 1);
        return block ? ' ' + out + ' ' : out;
      }
      let out = '';
      for (const c of childNodesOf(node)) out += textOf(c, depth + 1);
      return out;
    }

    function labelledBy(el) {
      const ids = collapse(attr(el, 'aria-labelledby'));
      if (!ids) return '';
      const doc = el.ownerDocument;
      return collapse(ids.split(' ').map((id) => {
        const target = doc.getElementById(id);
        return target ? (collapse(attr(target, 'aria-label')) || textOf(target, 1)) : '';
      }).join(' '));
    }

    function nameOf(el, tag, role) {
      const by = labelledBy(el);
      if (by) return by;
      const aria = collapse(attr(el, 'aria-label'));
      if (aria) return aria;
      if (tag === 'input' || tag === 'textarea' || tag === 'select') {
        const type = String(el.type || '').toLowerCase();
        if (tag === 'input' && (type === 'button' || type === 'submit' || type === 'reset')) {
          return collapse(el.value || (type === 'submit' ? 'Submit' : type === 'reset' ? 'Reset' : ''));
        }
        if (tag === 'input' && type === 'image') return collapse(attr(el, 'alt') || el.value || 'Submit');
        const labels = el.labels ? Array.from(el.labels).map((l) => textOf(l, 1)).join(' ') : '';
        if (collapse(labels)) return collapse(labels);
        return collapse(attr(el, 'title') || attr(el, 'placeholder') || '');
      }
      if (tag === 'img' || tag === 'area') return collapse(attr(el, 'alt') || attr(el, 'title') || '');
      if (tag === 'svg') {
        const title = el.querySelector('title');
        return collapse(title ? title.textContent : attr(el, 'title'));
      }
      if (tag === 'iframe' || tag === 'frame') return collapse(attr(el, 'title') || attr(el, 'name') || '');
      const own = (selector) => {
        for (const c of el.children) if (c.matches(selector)) return collapse(textOf(c, 1));
        return '';
      };
      if (tag === 'fieldset') { const t = own('legend'); if (t) return t; }
      if (tag === 'table') { const t = own('caption'); if (t) return t; }
      if (tag === 'figure') { const t = own('figcaption'); if (t) return t; }
      if (FROM_CONTENT.has(role)) {
        const t = collapse(textOf(el, 0));
        if (t) return cut(t, 300);
      }
      return collapse(attr(el, 'title'));
    }

    function valueOf(el, tag, role) {
      if (tag === 'input') {
        const type = String(el.type || '').toLowerCase();
        if (['checkbox', 'radio', 'button', 'submit', 'reset', 'image', 'file', 'hidden'].includes(type)) return null;
        return el.value;
      }
      if (tag === 'textarea') return el.value;
      if (tag === 'select') {
        const o = el.selectedOptions && el.selectedOptions[0];
        return o ? collapse(o.label || o.text) : '';
      }
      if (tag === 'progress' || tag === 'meter') return String(el.value);
      if (role === 'textbox' && el.isContentEditable) return el.innerText;
      const now = attr(el, 'aria-valuenow');
      return now !== null ? now : null;
    }

    function propsOf(el, tag, role, style, parentCursor) {
      const p = {};
      if (role === 'heading') {
        const m = /^h([1-6])$/.exec(tag);
        p.level = m ? Number(m[1]) : Number(attr(el, 'aria-level')) || 2;
      }
      const type = tag === 'input' ? String(el.type || '').toLowerCase() : '';
      if (type === 'checkbox' || type === 'radio') p.checked = el.indeterminate ? 'mixed' : el.checked ? 'true' : 'false';
      else if (attr(el, 'aria-checked') !== null) p.checked = attr(el, 'aria-checked');
      if (attr(el, 'aria-pressed') !== null) p.pressed = attr(el, 'aria-pressed');
      if (tag === 'option') {
        if (el.selected) p.selected = true;
      } else if (attr(el, 'aria-selected') === 'true') p.selected = true;
      const expanded = attr(el, 'aria-expanded');
      if (expanded === 'true') p.expanded = true;
      else if (expanded === 'false') p.expanded = false;
      if (tag === 'summary' && el.parentElement && el.parentElement.localName === 'details') p.expanded = !!el.parentElement.open;
      let disabled = attr(el, 'aria-disabled') === 'true';
      try {
        disabled = disabled || el.matches(':disabled');
      } catch (e) { /* not a form control */ }
      if (disabled) p.disabled = true;
      if (el.readOnly === true || attr(el, 'aria-readonly') === 'true') p.readonly = true;
      if (el.required === true || attr(el, 'aria-required') === 'true') p.required = true;
      const invalid = attr(el, 'aria-invalid');
      if (invalid && invalid !== 'false') p.invalid = true;
      let modal = attr(el, 'aria-modal') === 'true';
      if (tag === 'dialog') {
        try {
          modal = modal || el.matches(':modal');
        } catch (e) { /* older engines */ }
      }
      if (modal) p.modal = true;
      if (el === state.focused) p.focused = true;
      if ((tag === 'a' || tag === 'area') && el.href) p.url = String(el.href);
      if (el.hasAttribute('tabindex') && el.tabIndex >= 0) p.focusable = true;
      const cursor = style ? style.cursor : '';
      if (typeof el.onclick === 'function' || el.hasAttribute('onclick') || (cursor === 'pointer' && parentCursor !== 'pointer')) p.clickable = true;
      if (type === 'password') p.password = true;
      const valuetext = attr(el, 'aria-valuetext');
      if (valuetext) p.valuetext = valuetext;
      return p;
    }

    // MARK: The page's tree

    function walkChildren(node, parentCursor, depth) {
      const out = [];
      for (const c of childNodesOf(node)) {
        if (state.count > MAX_NODES) {
          state.truncated = true;
          break;
        }
        const n = walk(c, parentCursor, depth);
        if (n) out.push(n);
      }
      return out;
    }

    function walk(node, parentCursor, depth) {
      if (depth > 200) return null;
      if (node.nodeType === 3) {
        const text = collapse(node.nodeValue);
        if (!text) return null;
        state.count++;
        return { r: 'StaticText', n: text };
      }
      if (node.nodeType !== 1) return null;
      const el = node;
      const tag = el.localName;
      if (SKIP_TAGS.has(tag)) return null;
      if (tag === 'input' && String(el.type).toLowerCase() === 'hidden') return null;
      const style = styleOf(el);
      if (isHidden(el, style)) return null;
      state.count++;
      const role = roleOf(el, tag);
      const out = { r: role, id: idOf(el) };
      const props = propsOf(el, tag, role, style, parentCursor);
      const plain = role === 'generic' || role === 'none';
      if (!plain || props.clickable || props.focusable) {
        const name = nameOf(el, tag, role);
        if (name) out.n = cut(name, 400);
        const description = collapse(attr(el, 'aria-description') || (name && attr(el, 'title') !== name ? '' : ''));
        if (description) out.d = description;
        const value = valueOf(el, tag, role);
        if (value !== null && value !== undefined && value !== '') out.v = cut(String(value), 2000);
      }
      if (Object.keys(props).length) out.p = props;
      const cursor = style ? style.cursor : parentCursor;
      if (tag === 'iframe' || tag === 'frame') {
        try {
          const inner = el.contentDocument;
          if (inner && inner.body) out.f = walkChildren(inner.body, '', depth + 1);
        } catch (e) { /* another site's frame */ }
        return out;
      }
      if (tag === 'svg' || tag === 'img' || tag === 'textarea' || tag === 'video' || tag === 'audio' || tag === 'canvas') return out;
      if (tag === 'select') {
        const options = Array.from(el.options || []);
        out.c = options.slice(0, MAX_OPTIONS).map((o) => ({
          r: 'option', id: idOf(o), n: collapse(o.label || o.text), p: o.selected ? { selected: true } : {},
        }));
        if (options.length > MAX_OPTIONS) out.c.push({ r: 'StaticText', n: '… ' + (options.length - MAX_OPTIONS) + ' more options' });
        return out;
      }
      if (tag === 'details' && !el.open) {
        out.c = [];
        for (const c of el.children) {
          if (c.localName === 'summary') {
            const n = walk(c, cursor, depth + 1);
            if (n) out.c.push(n);
          }
        }
        return out;
      }
      const kids = walkChildren(el, cursor, depth + 1);
      if (kids.length) out.c = kids;
      return out;
    }

    function snapshot() {
      state.focused = deepActive(document);
      state.count = 0;
      state.truncated = false;
      const body = document.body;
      const root = { r: 'RootWebArea', n: collapse(document.title), c: body ? walkChildren(body, '', 0) : [] };
      return { title: document.title, url: location.href, root, truncated: state.truncated };
    }

    // MARK: Where things are

    function frameOffset(el) {
      let x = 0;
      let y = 0;
      let win = el.ownerDocument.defaultView;
      for (let i = 0; win && win !== window && win.frameElement && i < 10; i++) {
        const frame = win.frameElement;
        const r = frame.getBoundingClientRect();
        x += r.left + frame.clientLeft;
        y += r.top + frame.clientTop;
        win = frame.ownerDocument.defaultView;
      }
      return { x, y };
    }

    function inView(r, win) {
      return r.top >= 0 && r.left >= 0 && r.bottom <= win.innerHeight && r.right <= win.innerWidth;
    }

    function scrollToCenter(el) {
      try {
        el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      } catch (e) {
        el.scrollIntoView({ block: 'center', inline: 'center' });
      }
    }

    // Scrolls the element into view when it isn't; its centre in its own document's coordinates.
    function bringIntoView(el) {
      const win = el.ownerDocument.defaultView || window;
      if (win !== window && win.frameElement) bringIntoView(win.frameElement);
      let r = el.getBoundingClientRect();
      if (!inView(r, win)) {
        scrollToCenter(el);
        r = el.getBoundingClientRect();
      }
      return { x: r.left + r.width / 2, y: r.top + r.height / 2, empty: r.width === 0 && r.height === 0 };
    }

    function related(hit, target) {
      const up = (n, t) => {
        for (let i = 0; n && i < 1000; i++) {
          if (n === t) return true;
          n = n.parentNode || n.host;
        }
        return false;
      };
      return up(hit, target) || up(target, hit);
    }

    function describeEl(el) {
      if (!el || el.nodeType !== 1) return 'the page';
      let s = el.localName;
      if (el.id) s += '#' + el.id;
      else if (typeof el.className === 'string' && el.className.trim()) s += '.' + el.className.trim().split(/\s+/).slice(0, 2).join('.');
      const t = cut(collapse(el.innerText || el.textContent || ''), 60);
      return t ? s + ' "' + t + '"' : s;
    }

    function hitIn(doc, x, y) {
      let hit = doc.elementFromPoint(x, y);
      for (let i = 0; hit && hit.shadowRoot && i < 20; i++) {
        const inner = hit.shadowRoot.elementFromPoint(x, y);
        if (!inner || inner === hit) break;
        hit = inner;
      }
      return hit;
    }

    // What covers the element at (x, y), or null when a click there reaches it.
    function coveredBy(el, x, y) {
      const hit = hitIn(el.ownerDocument, x, y);
      if (!hit) return 'nothing: it is outside the visible part of the page';
      if (related(hit, el)) return null;
      const label = hit.closest ? hit.closest('label') : null;
      if (label && el.labels && Array.from(el.labels).includes(label)) return null;
      return describeEl(hit);
    }

    // The element at (x, y) of the top page, into same-origin frames, with the point in its document's coordinates.
    function deepHit(x, y) {
      let doc = document;
      let hit = hitIn(doc, x, y);
      for (let i = 0; hit && (hit.localName === 'iframe' || hit.localName === 'frame') && i < 10; i++) {
        let inner = null;
        try {
          const r = hit.getBoundingClientRect();
          const d = hit.contentDocument;
          if (d) {
            x -= r.left + hit.clientLeft;
            y -= r.top + hit.clientTop;
            inner = hitIn(d, x, y);
            doc = d;
          }
        } catch (e) {
          inner = null;
        }
        if (!inner) break;
        hit = inner;
      }
      return { el: hit, x, y };
    }

    function target(a) {
      if (a.nid) {
        const el = element(a);
        const c = bringIntoView(el);
        if (!a.force && !c.empty) {
          const cover = coveredBy(el, c.x, c.y);
          if (cover) return { covered: cover };
          const top = hitIn(el.ownerDocument, c.x, c.y);
          return { el: top && el.contains(top) ? top : el, x: c.x, y: c.y };
        }
        return { el, x: c.x, y: c.y };
      }
      if (typeof a.x !== 'number' || typeof a.y !== 'number') throw new Error('Give ref (from a snapshot), or x and y.');
      const h = deepHit(a.x, a.y);
      if (!h.el) throw new Error('There is nothing at (' + a.x + ', ' + a.y + ') in the page.');
      return h;
    }

    // MARK: Input

    function modifierFlags(list) {
      const m = list || [];
      return { altKey: m.includes('Alt'), ctrlKey: m.includes('Control'), metaKey: m.includes('Meta'), shiftKey: m.includes('Shift') };
    }

    function focusFor(el) {
      const focusable = el.closest ? el.closest(FOCUSABLE) : null;
      if (focusable && typeof focusable.focus === 'function') {
        focusable.focus({ preventScroll: true });
      } else {
        const active = el.ownerDocument.activeElement;
        if (active && active !== el.ownerDocument.body && typeof active.blur === 'function') active.blur();
      }
    }

    function fireMouse(t, x, y, a) {
      const win = t.ownerDocument.defaultView || window;
      const button = a.button === 'right' ? 2 : a.button === 'middle' ? 1 : 0;
      const pressed = button === 2 ? 2 : button === 1 ? 4 : 1;
      const base = Object.assign({ bubbles: true, cancelable: true, composed: true, view: win, clientX: x, clientY: y, screenX: x, screenY: y, button },
        modifierFlags(a.modifiers));
      const pointer = typeof win.PointerEvent === 'function';
      const fire = (type, extra, kind) => {
        const init = Object.assign({}, base, extra);
        const Ctor = kind === 'pointer' && pointer ? win.PointerEvent : win.MouseEvent;
        if (kind === 'pointer') Object.assign(init, { pointerId: 1, pointerType: 'mouse', isPrimary: true });
        return t.dispatchEvent(new Ctor(type, init));
      };
      if (pointer) fire('pointerover', { buttons: 0 }, 'pointer');
      fire('mouseover', { buttons: 0 }, 'mouse');
      if (pointer) fire('pointermove', { buttons: 0 }, 'pointer');
      fire('mousemove', { buttons: 0 }, 'mouse');
      if (a.hover) return;
      const count = a.count || 1;
      const plain = button === 0 && count === 1 && !(a.modifiers || []).length;
      for (let i = 1; i <= count; i++) {
        if (pointer) fire('pointerdown', { buttons: pressed, detail: i }, 'pointer');
        const down = fire('mousedown', { buttons: pressed, detail: i }, 'mouse');
        if (down && i === 1) focusFor(t);
        if (pointer) fire('pointerup', { buttons: 0, detail: i }, 'pointer');
        fire('mouseup', { buttons: 0, detail: i }, 'mouse');
        if (button === 0) {
          if (plain && typeof t.click === 'function') t.click();
          else fire('click', { buttons: 0, detail: i }, 'mouse');
        } else if (button === 1) {
          fire('auxclick', { buttons: 0, detail: i }, 'mouse');
        }
      }
      if (button === 0 && count === 2) fire('dblclick', { buttons: 0, detail: 2 }, 'mouse');
      if (button === 2) fire('contextmenu', { buttons: 0 }, 'mouse');
    }

    function click(a) {
      const t = target(a);
      if (t.covered) return { covered: t.covered };
      const label = a.nid ? '' : describeEl(t.el);
      // Later, so a dialog the click opens doesn't hold up this answer.
      setTimeout(() => fireMouse(t.el, t.x, t.y, a), 0);
      return { ok: true, label };
    }

    function hover(a) {
      const t = target(Object.assign({}, a, { force: true }));
      t.el.dispatchEvent(new MouseEvent('mouseenter', { bubbles: false, clientX: t.x, clientY: t.y }));
      fireMouse(t.el, t.x, t.y, Object.assign({}, a, { hover: true }));
      return { ok: true, label: a.nid ? '' : describeEl(t.el) };
    }

    function infoOf(el) {
      const tag = el.tagName ? el.tagName.toLowerCase() : '';
      const type = tag === 'input' ? String(el.type || 'text').toLowerCase() : '';
      return {
        tag,
        type,
        role: String(attr(el, 'role') || '').toLowerCase(),
        editable: !!el.isContentEditable,
        checked: 'checked' in el ? !!el.checked : attr(el, 'aria-checked') === 'true',
        multiple: !!el.multiple,
        disabled: !!el.disabled,
        readOnly: !!el.readOnly,
      };
    }

    function isTextField(el) {
      if (!el || el.nodeType !== 1) return false;
      if (el.isContentEditable) return true;
      if (el.localName === 'textarea') return true;
      return el.localName === 'input' && TEXT_TYPES.has(String(el.type || '').toLowerCase());
    }

    function nativeSetter(el) {
      const win = el.ownerDocument.defaultView || window;
      const proto = el.localName === 'textarea' ? win.HTMLTextAreaElement.prototype
        : el.localName === 'select' ? win.HTMLSelectElement.prototype : win.HTMLInputElement.prototype;
      const d = Object.getOwnPropertyDescriptor(proto, 'value');
      return d && d.set ? d.set : null;
    }

    function setValue(el, value, inputType, data) {
      const setter = nativeSetter(el);
      if (setter) setter.call(el, value);
      else el.value = value;
      const win = el.ownerDocument.defaultView || window;
      el.dispatchEvent(new win.InputEvent('input', { bubbles: true, composed: true, inputType: inputType || 'insertText', data: data === undefined ? null : data }));
    }

    function fireChange(el) {
      el.dispatchEvent(new Event('change', { bubbles: true }));
    }

    function selection(el) {
      try {
        if (typeof el.selectionStart === 'number') return [el.selectionStart, el.selectionEnd];
      } catch (e) { /* email and number fields have no selection */ }
      return [el.value.length, el.value.length];
    }

    function insertText(el, text) {
      if (el.isContentEditable) {
        el.ownerDocument.execCommand('insertText', false, text);
        return;
      }
      const win = el.ownerDocument.defaultView || window;
      const [start, end] = selection(el);
      const before = new win.InputEvent('beforeinput', { bubbles: true, cancelable: true, composed: true, inputType: 'insertText', data: text });
      if (!el.dispatchEvent(before)) return;
      setValue(el, el.value.slice(0, start) + text + el.value.slice(end), 'insertText', text);
      try {
        el.setSelectionRange(start + text.length, start + text.length);
      } catch (e) { /* no selection */ }
    }

    function deleteText(el, direction) {
      if (el.isContentEditable) {
        el.ownerDocument.execCommand(direction < 0 ? 'delete' : 'forwardDelete', false);
        return;
      }
      let [start, end] = selection(el);
      if (start === end) {
        if (direction < 0 && start > 0) start -= 1;
        else if (direction > 0 && end < el.value.length) end += 1;
        else return;
      }
      setValue(el, el.value.slice(0, start) + el.value.slice(end), direction < 0 ? 'deleteContentBackward' : 'deleteContentForward');
      try {
        el.setSelectionRange(start, start);
      } catch (e) { /* no selection */ }
    }

    function clearField(el) {
      if (el.isContentEditable) {
        const doc = el.ownerDocument;
        const range = doc.createRange();
        range.selectNodeContents(el);
        const sel = doc.getSelection();
        sel.removeAllRanges();
        sel.addRange(range);
        doc.execCommand('delete', false);
        return;
      }
      if (el.value !== '') setValue(el, '', 'deleteContentBackward');
    }

    function editable(el) {
      // A field, or the editable element focus went to inside it.
      if (isTextField(el)) return el;
      const inner = el.querySelector ? el.querySelector('input, textarea, [contenteditable=""], [contenteditable="true"]') : null;
      return inner && isTextField(inner) ? inner : null;
    }

    function type(a) {
      let el = a.nid ? element(a) : deepActive(document);
      if (!el || el === document.body || el === document.documentElement) return { error: 'nothing-focused' };
      const field = editable(el);
      if (!field) return { error: 'not-text', info: infoOf(el) };
      el = field;
      const info = infoOf(el);
      if (info.disabled || info.readOnly) return { error: info.disabled ? 'disabled' : 'readonly', info };
      bringIntoView(el);
      el.focus({ preventScroll: true });
      if (a.clear !== false) clearField(el);
      if (a.slowly) {
        for (const ch of Array.from(a.text)) {
          const init = { key: ch, bubbles: true, cancelable: true, composed: true };
          const down = el.dispatchEvent(new KeyboardEvent('keydown', init));
          if (down) {
            el.dispatchEvent(new KeyboardEvent('keypress', Object.assign({ charCode: ch.charCodeAt(0) }, init)));
            insertText(el, ch);
          }
          el.dispatchEvent(new KeyboardEvent('keyup', init));
        }
      } else {
        insertText(el, a.text);
      }
      if (!el.isContentEditable) fireChange(el);
      if (a.submit) setTimeout(() => pressOnce(el, { key: 'Enter', code: 'Enter', keyCode: 13, modifiers: [] }), 0);
      return { ok: true, password: info.type === 'password', value: el.isContentEditable ? el.innerText : el.value };
    }

    function requestSubmit(form, submitter) {
      try {
        if (typeof form.requestSubmit === 'function') {
          form.requestSubmit(submitter || undefined);
          return;
        }
      } catch (e) { /* fall back */ }
      const button = form.querySelector('button:not([type]), button[type=submit], input[type=submit], input[type=image]');
      if (button) button.click();
      else form.submit();
    }

    function focusables(doc) {
      return Array.from(doc.querySelectorAll(FOCUSABLE)).filter((el) => {
        if (el.disabled || el.tabIndex < 0) return false;
        const r = el.getBoundingClientRect();
        const style = styleOf(el);
        return r.width > 0 && r.height > 0 && !isHidden(el, style);
      });
    }

    function moveFocus(el, step) {
      const list = focusables(el.ownerDocument);
      if (!list.length) return;
      const at = list.indexOf(el);
      const next = at < 0 ? (step > 0 ? list[0] : list[list.length - 1]) : list[(at + step + list.length) % list.length];
      next.focus();
    }

    function scrollPage(el, key, shift) {
      const doc = el.ownerDocument;
      const root = doc.scrollingElement || doc.documentElement;
      const win = doc.defaultView || window;
      const page = win.innerHeight * 0.875;
      const by = { ArrowDown: 40, ArrowUp: -40, PageDown: page, PageUp: -page, ' ': shift ? -page : page }[key];
      if (key === 'Home') root.scrollTo({ top: 0 });
      else if (key === 'End') root.scrollTo({ top: root.scrollHeight });
      else if (by) root.scrollBy({ top: by });
    }

    function activates(el) {
      const tag = el.localName;
      const role = String(attr(el, 'role') || '').toLowerCase();
      if (tag === 'button' || tag === 'summary' || tag === 'a') return true;
      if (tag === 'input' && ['button', 'submit', 'reset', 'checkbox', 'radio', 'image', 'file'].includes(String(el.type).toLowerCase())) return true;
      return ['button', 'checkbox', 'radio', 'switch', 'menuitem', 'tab', 'link', 'option'].includes(role);
    }

    function defaultAction(el, k) {
      const m = k.modifiers || [];
      const shortcut = m.includes('Control') || m.includes('Meta');
      if (shortcut && (k.key === 'a' || k.key === 'A')) {
        if (isTextField(el) && !el.isContentEditable) {
          try { el.select(); } catch (e) { /* no selection */ }
        } else {
          el.ownerDocument.execCommand('selectAll', false);
        }
        return;
      }
      if (shortcut) return;
      switch (k.key) {
        case 'Enter':
          if (el.localName === 'textarea') insertText(el, '\n');
          else if (el.isContentEditable) el.ownerDocument.execCommand('insertParagraph', false);
          else if (el.localName === 'input' && el.form) requestSubmit(el.form);
          else if (activates(el) && !['checkbox', 'radio'].includes(String(el.type).toLowerCase())) el.click();
          return;
        case ' ':
          if (activates(el)) el.click();
          else scrollPage(el, ' ', m.includes('Shift'));
          return;
        case 'Tab':
          moveFocus(el, m.includes('Shift') ? -1 : 1);
          return;
        case 'Backspace':
          if (isTextField(el)) deleteText(el, -1);
          return;
        case 'Delete':
          if (isTextField(el)) deleteText(el, 1);
          return;
        case 'Escape': {
          const dialog = el.ownerDocument.querySelector('dialog[open]');
          if (dialog && typeof dialog.close === 'function') {
            try {
              if (dialog.matches(':modal')) dialog.close();
            } catch (e) { /* no :modal */ }
          }
          return;
        }
        case 'ArrowDown': case 'ArrowUp': case 'PageDown': case 'PageUp': case 'Home': case 'End':
          if (el.localName === 'select' && !el.multiple) {
            const step = k.key === 'ArrowDown' || k.key === 'PageDown' ? 1 : k.key === 'ArrowUp' || k.key === 'PageUp' ? -1 : 0;
            const last = el.options.length - 1;
            const next = k.key === 'Home' ? 0 : k.key === 'End' ? last : Math.max(0, Math.min(last, el.selectedIndex + step));
            if (next !== el.selectedIndex) {
              el.selectedIndex = next;
              el.dispatchEvent(new Event('input', { bubbles: true }));
              fireChange(el);
            }
          } else if (!isTextField(el)) {
            scrollPage(el, k.key, false);
          }
          return;
        default:
          return;
      }
    }

    function pressOnce(el, k) {
      const win = el.ownerDocument.defaultView || window;
      const init = Object.assign({ key: k.key, code: k.code, keyCode: k.keyCode, which: k.keyCode, bubbles: true, cancelable: true, composed: true },
        modifierFlags(k.modifiers));
      const down = el.dispatchEvent(new win.KeyboardEvent('keydown', init));
      if (down) {
        if (k.text && isTextField(el)) {
          el.dispatchEvent(new win.KeyboardEvent('keypress', Object.assign({ charCode: k.text.charCodeAt(0) }, init)));
          insertText(el, k.text);
        } else {
          defaultAction(el, k);
        }
      }
      el.dispatchEvent(new win.KeyboardEvent('keyup', init));
    }

    function key(a) {
      let el;
      if (a.nid) {
        el = element(a);
        bringIntoView(el);
        if (typeof el.focus === 'function') el.focus({ preventScroll: true });
      } else {
        el = deepActive(document) || document.body;
      }
      const repeat = Math.max(1, Math.min(100, a.repeat || 1));
      setTimeout(() => {
        for (let i = 0; i < repeat; i++) pressOnce(a.nid ? el : deepActive(document) || document.body, a.key);
      }, 0);
      return { ok: true };
    }

    function chooseOptions(el, values) {
      if (el.localName !== 'select') return { error: 'not-select' };
      const wanted = values.map((v) => String(v).trim().toLowerCase());
      const opts = Array.from(el.options);
      const picked = [];
      for (const w of wanted) {
        const o = opts.find((x) => x.value.toLowerCase() === w)
          || opts.find((x) => x.label.trim().toLowerCase() === w || x.text.trim().toLowerCase() === w)
          || opts.find((x) => x.text.trim().toLowerCase().includes(w));
        if (!o) return { error: 'missing', value: w, options: opts.slice(0, 40).map((x) => x.text.trim() || x.value) };
        picked.push(o);
        if (!el.multiple) break;
      }
      for (const o of opts) o.selected = picked.includes(o);
      el.dispatchEvent(new Event('input', { bubbles: true }));
      fireChange(el);
      return { selected: picked.map((o) => o.text.trim() || o.value) };
    }

    function select(a) {
      const el = element(a);
      bringIntoView(el);
      return chooseOptions(el, a.values || []);
    }

    const truthy = (v) => v === true || ['true', '1', 'yes', 'on', 'checked'].includes(String(v).trim().toLowerCase());

    function fill(a) {
      const el = element(a);
      const info = infoOf(el);
      const value = a.value;
      bringIntoView(el);
      if (info.tag === 'select') {
        const r = chooseOptions(el, Array.isArray(value) ? value : [value]);
        if (r.error === 'missing') return { error: 'no option "' + r.value + '". Options: ' + r.options.join(' | ') };
        return { shown: r.selected.map((s) => JSON.stringify(s)).join(', ') };
      }
      const role = info.role;
      const check = info.type === 'checkbox' || info.type === 'radio' || ['checkbox', 'radio', 'switch', 'menuitemcheckbox', 'menuitemradio'].includes(role);
      if (check) {
        if (info.disabled) return { error: 'it is disabled.' };
        const want = truthy(value);
        if (!want && (info.type === 'radio' || role === 'radio')) {
          if (!info.checked) return { shown: 'unchecked' };
          return { error: 'a radio button cannot be unchecked: check another one of its group.' };
        }
        if (info.checked !== want) {
          el.click();
          if (infoOf(el).checked !== want) return { error: 'clicking did not ' + (want ? 'check' : 'uncheck') + ' it.' };
        }
        return { shown: want ? 'checked' : 'unchecked' };
      }
      if (info.type === 'file') return { error: 'file inputs cannot be filled in the browser pane: ask the user to choose the file.' };
      if (info.tag === 'input' && VALUE_TYPES.has(info.type)) {
        if (info.disabled || info.readOnly) return { error: 'it is ' + (info.disabled ? 'disabled' : 'read-only') + '.' };
        el.focus({ preventScroll: true });
        setValue(el, String(value), 'insertReplacementText', String(value));
        fireChange(el);
        return { shown: JSON.stringify(el.value) };
      }
      const field = editable(el);
      if (!field) return { error: 'it is not a form field (' + info.tag + (info.type ? ' ' + info.type : '') + ').' };
      const fieldInfo = infoOf(field);
      if (fieldInfo.disabled || fieldInfo.readOnly) return { error: 'it is ' + (fieldInfo.disabled ? 'disabled' : 'read-only') + '.' };
      field.focus({ preventScroll: true });
      clearField(field);
      insertText(field, String(value));
      if (!field.isContentEditable) fireChange(field);
      if (fieldInfo.type === 'password') return { shown: '(hidden)' };
      const shown = String(value);
      return { shown: JSON.stringify(shown.length > 80 ? shown.slice(0, 77) + '…' : shown) };
    }

    function scroll(a) {
      let el = null;
      if (a.nid) el = element(a);
      if (el && !a.direction && !a.to) {
        scrollToCenter(el);
        return { ok: true, into: true };
      }
      const doc = el ? el.ownerDocument : document;
      const box = el || doc.scrollingElement || doc.documentElement;
      const win = doc.defaultView || window;
      if (a.to === 'top') box.scrollTo({ top: 0 });
      else if (a.to === 'bottom') box.scrollTo({ top: box.scrollHeight });
      else {
        const vertical = a.direction === 'up' || a.direction === 'down';
        const size = vertical ? (el ? el.clientHeight : win.innerHeight) : (el ? el.clientWidth : win.innerWidth);
        const amount = typeof a.amount === 'number' && a.amount > 0 ? a.amount : Math.round(size * 0.8);
        const sign = a.direction === 'up' || a.direction === 'left' ? -1 : 1;
        box.scrollBy(vertical ? { top: sign * amount } : { left: sign * amount });
        return { ok: true, amount, top: Math.round(box.scrollTop), height: box.scrollHeight, view: el ? el.clientHeight : win.innerHeight };
      }
      return { ok: true, top: Math.round(box.scrollTop), height: box.scrollHeight, view: el ? el.clientHeight : win.innerHeight };
    }

    // MARK: Reading

    function readable(a) {
      const links = a.links !== false;
      const root = a.nid ? element(a) : document.querySelector('main, [role=main], article') || document.body;
      if (!root) return { text: '' };
      const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'SVG', 'CANVAS', 'IFRAME', 'OBJECT', 'EMBED', 'HEAD', 'META', 'LINK']);
      const BLOCK = /^(ADDRESS|ARTICLE|ASIDE|BLOCKQUOTE|DD|DETAILS|DIALOG|DIV|DL|DT|FIELDSET|FIGCAPTION|FIGURE|FOOTER|FORM|H[1-6]|HEADER|HR|LI|MAIN|NAV|OL|P|PRE|SECTION|SUMMARY|TABLE|TR|UL|BR|TD|TH|CAPTION|LABEL|OPTION)$/;
      const out = [];
      let line = '';
      const flush = () => {
        const t = line.replace(/[ \t ]+/g, ' ').trim();
        if (t) out.push(t);
        line = '';
      };
      const hidden = (el) => {
        if (el.hidden || attr(el, 'aria-hidden') === 'true') return true;
        const cs = styleOf(el);
        return !!cs && (cs.display === 'none' || cs.visibility === 'hidden');
      };
      const walkText = (n, depth) => {
        if (depth > 200) return;
        if (n.nodeType === 3) {
          line += n.nodeValue;
          return;
        }
        if (n.nodeType !== 1 && n.nodeType !== 11) return;
        if (n.nodeType === 1) {
          if (SKIP.has(n.tagName) || hidden(n)) return;
          if (n.tagName === 'INPUT' || n.tagName === 'TEXTAREA' || n.tagName === 'SELECT') return;
        }
        const tag = n.nodeType === 1 ? n.tagName : '';
        const block = BLOCK.test(tag);
        if (block) flush();
        if (/^H[1-6]$/.test(tag)) line += '#'.repeat(Number(tag[1])) + ' ';
        if (tag === 'LI') line += '- ';
        if (tag === 'TD' || tag === 'TH') line += '| ';
        const kids = n.shadowRoot ? Array.from(n.shadowRoot.childNodes).concat(Array.from(n.childNodes)) : Array.from(n.childNodes);
        if (tag === 'A' && links && n.href && !/^javascript:/i.test(attr(n, 'href') || '')) {
          const start = line.length;
          for (const c of kids) walkText(c, depth + 1);
          const text = line.slice(start).replace(/\s+/g, ' ').trim();
          line = line.slice(0, start) + (text ? '[' + text + '](' + n.href + ')' : '');
        } else {
          for (const c of kids) walkText(c, depth + 1);
        }
        if (block) flush();
      };
      walkText(root, 0);
      flush();
      const lines = [];
      for (const l of out) if (l !== lines[lines.length - 1]) lines.push(l);
      const title = document.title ? 'Title: ' + document.title + '\n' : '';
      return { text: title + lines.join('\n') };
    }

    function waitCheck(a) {
      const body = document.body ? document.body.innerText : '';
      if (a.text && !body.includes(a.text)) return { met: false };
      if (a.gone && body.includes(a.gone)) return { met: false };
      if (a.selector) {
        let el = null;
        try {
          el = document.querySelector(a.selector);
        } catch (e) {
          return { error: 'bad-selector' };
        }
        if (!el) return { met: false };
        const r = el.getBoundingClientRect();
        const cs = styleOf(el);
        if (!(r.width > 0 && r.height > 0) || !cs || cs.visibility === 'hidden' || cs.display === 'none') return { met: false };
      }
      return { met: true };
    }

    // The element's box in the page's coordinates (CSS pixels of the visible area), brought into view first.
    function rect(a) {
      const el = element(a);
      bringIntoView(el);
      const r = el.getBoundingClientRect();
      const o = frameOffset(el);
      return { x: r.left + o.x, y: r.top + o.y, w: r.width, h: r.height };
    }

    function viewport() {
      const root = document.scrollingElement || document.documentElement;
      return { w: window.innerWidth, h: window.innerHeight, top: Math.round(root.scrollTop), height: root.scrollHeight };
    }

    // Labels each listed element that is in view with its ref, for a screenshot; unannotate removes them.
    function annotate(a) {
      unannotate();
      const layer = document.createElement('div');
      layer.setAttribute('data-vision-annotations', '');
      layer.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483647;';
      let shown = 0;
      for (const item of a.labels || []) {
        const ref = state.byId.get(item.nid);
        const el = ref ? ref.deref() : null;
        if (!el || !el.isConnected) continue;
        const r = el.getBoundingClientRect();
        const o = frameOffset(el);
        const x = r.left + o.x;
        const y = r.top + o.y;
        if (r.width <= 0 || r.height <= 0 || x + r.width < 0 || y + r.height < 0 || x > window.innerWidth || y > window.innerHeight) continue;
        const box = document.createElement('div');
        box.style.cssText = 'position:fixed;box-sizing:border-box;border:2px solid #e11d48;border-radius:3px;' +
          'left:' + x + 'px;top:' + y + 'px;width:' + r.width + 'px;height:' + r.height + 'px;';
        const tag = document.createElement('div');
        tag.textContent = item.ref;
        tag.style.cssText = 'position:fixed;background:#e11d48;color:#fff;font:bold 11px/14px -apple-system,sans-serif;padding:0 3px;border-radius:3px;' +
          'left:' + Math.max(0, x) + 'px;top:' + Math.max(0, y - 14) + 'px;';
        layer.appendChild(box);
        layer.appendChild(tag);
        shown++;
      }
      (document.body || document.documentElement).appendChild(layer);
      return { shown };
    }

    function unannotate() {
      for (const layer of document.querySelectorAll('[data-vision-annotations]')) layer.remove();
      return { ok: true };
    }

    // Marks the element for browser_evaluate, which runs in the page's own world (it finds it by the mark).
    function mark(a) {
      const el = element(a);
      const value = Math.random().toString(36).slice(2, 12);
      el.setAttribute('data-vision-eval', value);
      return { mark: value };
    }

    const ops = { snapshot, click, hover, type, key, select, fill, scroll, readable, waitCheck, rect, viewport, annotate, unannotate, mark };

    async function run(request) {
      const fn = ops[request.op];
      if (!fn) return JSON.stringify({ doc: state.doc, error: 'unknown operation ' + request.op });
      try {
        const value = await fn(request.args || {});
        return JSON.stringify(Object.assign({ doc: state.doc }, value || {}));
      } catch (e) {
        return JSON.stringify({ doc: state.doc, error: String((e && e.message) || e) });
      }
    }

    return { run };
  })();
}
return await globalThis.__visionAgent.run(JSON.parse(payload));
"""#

    /// Runs in the page's own world at the start of every document (main frame): console messages, uncaught errors,
    /// in-page navigations and title changes, posted to the app.
    public static let pageHook = #"""
(() => {
  if (window.__visionPageHook) return;
  try {
    Object.defineProperty(window, '__visionPageHook', { value: true });
  } catch (e) {
    return;
  }
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.visionPage;
  if (!handler) return;
  const post = (message) => {
    try {
      handler.postMessage(message);
    } catch (e) { /* the page is going away */ }
  };
  const format = (value) => {
    try {
      if (typeof value === 'string') return value;
      if (value instanceof Error) return value.stack ? String(value.stack) : value.name + ': ' + value.message;
      const text = JSON.stringify(value);
      return text === undefined ? String(value) : text;
    } catch (e) {
      return String(value);
    }
  };
  for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
    const original = console[level];
    if (typeof original !== 'function') continue;
    console[level] = function (...args) {
      post({ type: 'console', level, text: args.map(format).join(' ').slice(0, 4000) });
      return original.apply(this, args);
    };
  }
  window.addEventListener('error', (event) => {
    if (event && event.message) {
      post({ type: 'console', level: 'error', text: 'Uncaught ' + event.message, source: String(event.filename || ''), line: Number(event.lineno || 0) });
    }
  });
  window.addEventListener('unhandledrejection', (event) => {
    post({ type: 'console', level: 'error', text: 'Unhandled promise rejection: ' + format(event.reason) });
  });
  const navigated = () => post({ type: 'nav' });
  for (const name of ['pushState', 'replaceState']) {
    const original = history[name];
    if (typeof original !== 'function') continue;
    history[name] = function (...args) {
      const result = original.apply(this, args);
      navigated();
      return result;
    };
  }
  window.addEventListener('popstate', navigated);
  window.addEventListener('hashchange', navigated);
  document.addEventListener('DOMContentLoaded', () => {
    post({ type: 'dom' });
    const title = document.querySelector('title');
    if (title) new MutationObserver(() => post({ type: 'title' })).observe(title, { childList: true, characterData: true, subtree: true });
  });
})();
"""#

    /// The body browser_evaluate runs in the page's own world, with the agent's script spliced in (not eval'd, so a
    /// page's content security policy doesn't stop it). `mark` finds the ref element (`BrowserScripts.agent`'s mark).
    public static func evaluate(_ script: String) -> String {
        """
        const __visionArgs = JSON.parse(payload);
        let __visionEl = null;
        if (__visionArgs.mark) {
          __visionEl = document.querySelector('[data-vision-eval="' + __visionArgs.mark + '"]');
          if (__visionEl) __visionEl.removeAttribute('data-vision-eval');
        }
        const __visionSerialize = (value) => {
          const seen = new WeakSet();
          const text = JSON.stringify(value, (key, v) => {
            if (typeof v === 'bigint') return v.toString() + 'n';
            if (typeof v === 'function') return '[function ' + (v.name || 'anonymous') + ']';
            if (typeof Node !== 'undefined' && v instanceof Node) {
              return v.nodeType === 1 ? '<' + v.localName + (v.id ? '#' + v.id : '') + '>' : '[' + v.nodeName + ']';
            }
            if (v && typeof v === 'object') {
              if (seen.has(v)) return '[circular]';
              seen.add(v);
            }
            return v;
          }, 2);
          return text === undefined ? (value === undefined ? 'undefined' : String(value)) : text;
        };
        try {
          const __visionValue = (
        \(script)
          );
          const __visionResult = typeof __visionValue === 'function' ? await __visionValue(__visionEl) : await __visionValue;
          return JSON.stringify({ result: __visionSerialize(__visionResult) });
        } catch (e) {
          return JSON.stringify({ error: String((e && e.stack) || e) });
        }
        """
    }
}
