import { describe, expect, it } from 'bun:test';

describe('HTMLRewriter HTML5 tokenizer', () => {
  it('preserves @event and :binding attributes and handles > inside quoted attribute values', async () => {
    const html = '<div class="badge" @contextmenu-action="onMenu($event)" :show="count > 0" :fn="x => x + 1">a < 5</div>';
    const seen: Array<{ tag: string; attrs: Array<[string, string]> }> = [];
    let text = '';
    const out = await new HTMLRewriter()
      .on('*', {
        element(el) {
          seen.push({ tag: el.tagName, attrs: [...el.attributes] });
        },
        text(chunk) {
          text += chunk.text;
        },
      })
      .transform(new Response(html))
      .text();

    expect(seen).toEqual([
      {
        tag: 'div',
        attrs: [
          ['class', 'badge'],
          ['@contextmenu-action', 'onMenu($event)'],
          [':show', 'count > 0'],
          [':fn', 'x => x + 1'],
        ],
      },
    ]);
    expect(text).toBe('a < 5');
    expect(out).toContain('@contextmenu-action="onMenu($event)"');
    expect(out).toContain(':show="count > 0"');
  });

  it('treats <style> and <script> bodies as RAWTEXT without corrupting sibling tags', async () => {
    const html = '<style>.a > .b { color: red; } /* <span>not a tag</span> */</style><script>if (a < b && c > d) console.log("<div>")</script><div class="root">ok</div>';
    const tags: string[] = [];
    let styleText = '';
    let scriptText = '';
    let rootText = '';
    const stack: string[] = [];
    await new HTMLRewriter()
      .on('*', {
        element(el) {
          tags.push(el.tagName);
          stack.push(el.tagName);
          el.onEndTag(() => {
            stack.pop();
          });
        },
        text(chunk) {
          const top = stack[stack.length - 1];
          if (top === 'style') styleText += chunk.text;
          else if (top === 'script') scriptText += chunk.text;
          else if (top === 'div') rootText += chunk.text;
        },
      })
      .transform(new Response(html))
      .text();

    expect(tags).toEqual(['style', 'script', 'div']);
    expect(styleText).toContain('.a > .b');
    expect(styleText).toContain('<span>not a tag</span>');
    expect(scriptText).toContain('a < b && c > d');
    expect(rootText).toBe('ok');
  });

  it('distinguishes void elements, SVG self-closing elements, and non-void HTML elements', async () => {
    const html = '<input type="text" disabled /><svg viewBox="0 0 10 10"><path d="M0 0"/><circle r="1"/></svg><div class="card"><span>hi</span></div>';
    const seen: Array<{ tag: string; selfClosing: boolean; canHaveContent: boolean }> = [];
    const closed: string[] = [];
    await new HTMLRewriter()
      .on('*', {
        element(el) {
          seen.push({ tag: el.tagName, selfClosing: el.selfClosing, canHaveContent: el.canHaveContent });
          if (el.canHaveContent) {
            el.onEndTag((end) => closed.push(end.name));
          }
        },
      })
      .transform(new Response(html))
      .text();

    expect(seen).toEqual([
      { tag: 'input', selfClosing: true, canHaveContent: false },
      { tag: 'svg', selfClosing: false, canHaveContent: true },
      { tag: 'path', selfClosing: true, canHaveContent: false },
      { tag: 'circle', selfClosing: true, canHaveContent: false },
      { tag: 'div', selfClosing: false, canHaveContent: true },
      { tag: 'span', selfClosing: false, canHaveContent: true },
    ]);
    expect(closed).toEqual(['svg', 'span', 'div']);
  });

  it('invokes wildcard text and comment handlers once per node across nested ancestors', async () => {
    const html = '<div><section><span>Ridge loop</span><!-- note --></section></div>';
    let text = '';
    const comments: string[] = [];
    await new HTMLRewriter()
      .on('*', {
        text(chunk) {
          text += chunk.text;
        },
        comments(c) {
          comments.push(c.text.trim());
        },
      })
      .transform(new Response(html))
      .text();

    expect(text).toBe('Ridge loop');
    expect(comments).toEqual(['note']);
  });

  describe('leaves what no handler changed as it was written', () => {
    const rewrite = (html: string, element: (el: any) => void, selector = '*') => new HTMLRewriter().on(selector, { element }).transform(html);
    const link = `<A  HREF='x"y'  b=1 C  d="&amp;" >q</A>`;
    const cases: Array<[string, string, (el: any) => void, string]> = [
      ['an untouched tag', link, () => {}, link],
      ['a new attribute', link, el => el.setAttribute('N', 'v'), `<A HREF='x"y' b=1 C d="&amp;" n="v">q</A>`],
      ['a changed attribute', link, el => el.setAttribute('href', 'v'), `<A HREF="v" b=1 C d="&amp;">q</A>`],
      ['a removed attribute', link, el => el.removeAttribute('b'), `<A HREF='x"y' C d="&amp;">q</A>`],
      ['a missing attribute removed', link, el => el.removeAttribute('zz'), link],
      ['a new tag name', `<A  HREF='x'>q</A >`, el => { el.tagName = 'i'; }, `<i HREF='x'>q</i>`],
      ['repeated attributes', '<a B=1 b=2 c>q</a>', el => el.removeAttribute('b'), '<a b=2 c>q</a>'],
      ['quotes and entities in a value', '<a>q</a>', el => el.setAttribute('g', `"a"&amp;<>'`), `<a g="&quot;a&quot;&amp;<>'">q</a>`],
      ['self-closing tags', '<br  a  /><svg><path  d=1 /></svg>', () => {}, '<br  a  /><svg><path  d=1 /></svg>'],
      ['a changed self-closing tag', '<br  a  />', el => el.setAttribute('z', '1'), '<br a z="1" />'],
      ['a stray end tag', '</p>x</b >', () => {}, '</p>x</b >'],
      ['content added before an end tag', '<DIV>q</DIV >', el => el.append('!'), '<DIV>q!</DIV >'],
    ];
    for (const [name, html, change, expected] of cases) it(name, () => expect(rewrite(html, change)).toBe(expected));

    it('adds no end tags for elements the page left open', () => {
      const html = '<ul><li>a</ul>z';
      expect(rewrite('<ul><li>a<li>b</ul>', () => {}, 'li')).toBe('<ul><li>a<li>b</ul>');
      expect(rewrite(html, el => el.append('!'), 'li')).toBe('<ul><li>a!</ul>z');
      expect(rewrite(html, el => el.after('!'), 'li')).toBe('<ul><li>a</ul>!z');
      expect(rewrite(html, el => el.onEndTag((tag: any) => { tag.before('?'); }), 'li')).toBe('<ul><li>a?</ul>z');
      expect(rewrite(html, el => el.setInnerContent('q'), 'li')).toBe('<ul><li>q</ul>z');
    });

    it('refuses an end tag handler where there is no end tag', () => {
      const seen: string[] = [];
      const html = '<div/><br><input/><svg><path/><g></g></svg><custom-x/>b</custom-x>';
      rewrite(html, el => {
        try { expect(el.onEndTag((tag: any) => { seen.push(`-${tag.name}`); })).toBe(el); }
        catch (error) { seen.push(`${el.tagName}: ${(error as Error).message}`); }
      }, '*');
      expect(seen).toEqual(['br: No end tag.', 'input: No end tag.', 'path: No end tag.', '-g', '-svg', '-custom-x']);
      expect(() => rewrite('<p>q</p>', el => el.onEndTag('no'), 'p')).toThrow(TypeError);
    });

    it('keeps the last end tag handler', () => {
      const seen: string[] = [];
      rewrite('<p>q</p>', el => { el.onEndTag(() => { seen.push('first'); }); el.onEndTag(() => { seen.push('last'); }); }, 'p');
      expect(seen).toEqual(['last']);
    });
  });
});
