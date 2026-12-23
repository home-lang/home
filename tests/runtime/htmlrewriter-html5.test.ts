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
});
