// Records how `Bun.build` treats small stylesheets. Run it with real Bun:
//   bun --no-install tests/runtime/fixtures/record-stylesheets.mjs > tests/runtime/fixtures/stylesheets.json
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

export const sources = [
  '.test { color: red\n.another { padding: 10px }', '}{color:red}', '&*#@.class{color:red}', '..double.dot{color:red}', '.{color:red}',
  '#{color:red}', '.test{color:}', '.test{:red}', '.test{color::red}', '.test{;color:red}', '.test{color:red;;;}',
  '/* unclosed comment .test{color:red}', '.test{color:red} /* unclosed', '.outer { .inner { color: red } }', '@media screen { @media print { } ',
  '@keyframes { @keyframes { } }', '@media ;', "@import url('test.css'", '@{color:red}', '@media screen and and {color:red}',
  "@import 'file' 'screen';", '@import url(;', "@import url('test.css') print", '.test{color:red\0;}', '.te\0st{color:red}', '',
  '@charset "utf-8"; a{b:c}', 'a{color:red;}}', 'a[b=c{d:e}', 'a:unknown(x){b:c}', 'a::nope{b:c}', 'a > > b{c:d}', 'a,{b:c}', ',a{b:c}',
  '@layer a, b; a{b:c}', '@supports (display:grid){a{b:c}}', '@font-face{font-family:x;src:url(data:,)}', '@unknown x{y:z}', '@unknown;',
  'a{b:c}@import "x";', '@namespace x url(y);', 'a{width:calc(1px + )}', 'a{color:rgb(1,2)}', 'a{--x:{}}', 'a{b:c)}', 'a{b:"unterminated\n}',
  'a{b:url(x y)}', '{a:b}', 'a', 'a{', 'a{b', '@media print', '@page{margin:1px}', '%{a:b}', '1a{b:c}', 'a{@media print{b:c}}',
  '@container (width>1px){a{b:c}}', '@property --x{syntax:"*";inherits:false}', '@property --x{}', '@apply x;', '@tailwind base;', 'a{@apply x;}',
  '@theme{--a:b}', '@media (min-width:{a{b:c}}', '@media (foo:bar){a{b:c}}',
  // Values: numbers, colors, shorthands and prefixes.
  'a{width:0.10px;margin:-0.5em 1e3px;opacity:.333333333;line-height:1.0}', 'a{width:1e-7px;height:123456789px;flex:0.1}',
  'a{color:#FF0000;background:RED;border-color:#aabbcc80 rgba(0,0,0,.5)}', 'a{color:hsl(120deg 100% 50%);fill:oklch(70% .1 200)}',
  'a{margin:1px 1px 1px 1px;padding-top:1px;padding-right:2px;padding-bottom:1px;padding-left:2px}', 'a{border:1px solid black;border-top:0}',
  'a{user-select:none;backdrop-filter:blur(2px);appearance:none}', 'a{inset:0;margin-inline:1px 2px}', 'a{transition:all 200ms ease-in,color .5s}',
  'a{width:calc(100% - (2 * 1px + 3px));height:min(1px,2px)}', 'a{transform:translate(0px,0) rotate(90deg)}', 'a{font:italic bold 12px/1.5 "A B",serif}',
  'a{grid-template-areas:"a b" "c d";display:grid}', 'a{background:url(x.png) no-repeat center/cover,linear-gradient(red,blue)}',
  'a{content:"\\201C é \\n";quotes:"«" "»"}', '.\\31 0\\:x{a:b}.é{c:d}', 'a:is(.b,.c):not(.d)>e~f+g h{i:j}', '.a{&:hover{b:c}.d &{e:f}@media print{g:h}}',
  '@media (min-width:1px) and (max-width:2px),print{a{b:c}}', '@media (1px<=width<=2px){a{b:c}}', '@keyframes x{from{a:b}50.5%{a:c}to{a:d}}',
  'a{color:light-dark(red,blue)}', 'a{color:var(--b,red)!important;--c: d ;--E:f}', 'a{color:red;color:blue;color:red}', 'a{}b{c:d}', '/*! kept */a{b:c}/* gone */',
  // Animations: the shorthand is reordered, and a name that looks like a keyword keeps that keyword's component.
  'a{animation:k 1s}', 'a{animation:2s;animation-name:k}', 'a{animation:k 1s ease-in 2 alternate both paused,"j" 3s}', 'a{animation:none}', 'a{animation:infinite 1s infinite}',
  'a{animation:"paused" 1s 2s steps(2,start)}', 'a{animation-name:"none",none,"initial",k}', 'a{-webkit-animation:k 1s;animation:k 1s}', 'a{animation:k 1s --t}',
  'a{animation:k 1s scroll()}', 'a{animation:var(--x)}', 'a{animation-duration:1s,200ms;animation-timing-function:ease-in-out,cubic-bezier(.1,.2,.3,.4)}',
  // Selectors.
  '::view-transition-group(a.b.c){d:e}', '::view-transition-group-children(a){b:c}', '::view-transition-old(*.x){b:c}', 'details::details-content{a:b}', 'select::picker(select){a:b}',
  'option::checkmark,select::picker-icon{a:b}', 'a:nth-child(2n+1 of .b,.c){d:e}', 'a:nth-child(2n+1 of ){d:e}', 'a:has(){b:c}', 'a:has(> b,c){d:e}', 'a:is(){b:c}', 'a:where(.b,%){c:d}',
  'a:not(){b:c}', 'a[b="c" i],a[b=c s],a[b|="d e"]{f:g}', 'a::before:hover{b:c}', 'a:nth-child(even),b:nth-child(odd),c:nth-last-of-type(-n+3){d:e}', '*|a,|b{c:d}', ':host(.a) ::slotted(b){c:d}',
  'a:lang(en,"fr"):dir(rtl){b:c}', '.a.a,.a.a{b:c}', 'A:HOVER::BEFORE{b:c}', '::-webkit-scrollbar-thumb:hover{a:b}', 'a:focus-visible{b:c}a:focus-within{b:c}',
  // Colors.
  'a{color:lab(100% 0 0);fill:oklab(0% 0 0)}', 'a{color:rgb(1 2 3/var(--a))}', 'a{color:rgba(1,2,3,var(--a))}', 'a{color:hsl(120deg 100% 50%/var(--a))}', 'a{color:color-mix(in srgb,red 150%,blue)}',
  'a{color:color-mix(in srgb,red 20%,blue)}', 'a{color:color-mix(in oklch longer hue,red,blue 30%)}', 'a{color:rgb(from red r g b/50%)}', 'a{color:color(display-p3 1 0 0/.5)}', 'a{color:hwb(120 20% 30%)}',
  'a{color:transparent;fill:currentColor;stroke:rebeccapurple}', 'a{color:rgb(none 0 0)}', 'a{background:lab(50% 60 70)}',
  // Calculations.
  'a{width:calc(NaN*1px)}', 'a{width:calc(1px/0)}', 'a{width:clamp(1px,2px,3px)}', 'a{width:clamp(5px,1vw,3px)}', 'a{width:clamp(1em,2px,3px)}', 'a{width:max(1px,2em,3px)}', 'a{width:calc(1px + 2em - 3px)}',
  'a{width:calc(1px*(2 + 3))}', 'a{width:round(up,5px,2px);height:mod(5px,3px);margin:abs(-1px) sign(-1px)}', 'a{rotate:calc(sin(45deg)*1rad)}', 'a{width:calc(var(--a)*2 + 1px)}', 'a{width:hypot(3px,4px);opacity:calc(1/2)}',
  // Backgrounds, borders and transforms.
  'a{background-image:url(a.png);background-color:red;background-position:0 0;background-size:auto;background-repeat:repeat;background-origin:padding-box;background-clip:border-box;background-attachment:scroll}',
  'a{background:red;background-clip:text}', 'a{background:url(a.png) padding-box content-box}', 'a{background-position:right 10px bottom 20px}', 'a{border-radius:1px 2px/3px;box-shadow:0 0 1px red,inset 1px 2px 3px 4px blue}',
  'a{border-top-left-radius:1px;border-top-right-radius:1px;border-bottom-left-radius:1px;border-bottom-right-radius:1px}', 'a{border-width:1px;border-style:solid;border-color:red}', 'a{border-image:url(a.png) 30 round}',
  'a{border-inline:1px solid red;border-block-start:2px dotted blue}', 'a{outline:0;outline-offset:1px}', 'a{translate:1px 2px;rotate:45deg;scale:2;transform:rotate(1deg)}', 'a{transform:rotate(1deg);translate:1px;transform:none}',
  'a{transform:matrix(1,0,0,1,0,0) scale3d(1,1,2) translateX(1px) skew(1deg)}', 'a{transform-origin:left top;perspective:1px}', 'a{mask:url(a.png) center/contain no-repeat;mask-composite:exclude}', 'a{clip-path:circle(50%);filter:drop-shadow(0 0 1px red)}',
  // Text, layout and lists.
  'a{text-shadow:1px 1px 2px red,0 0 1px blue}', 'a{text-decoration:underline dotted red;text-emphasis:dot}', 'a{font-family:Arial,"Helvetica Neue",sans-serif;font-weight:bold;font-size:12px}', 'a{font-weight:normal;font-stretch:condensed;font-style:oblique 10deg}',
  'a{letter-spacing:0;word-spacing:1px;text-indent:1em hanging;white-space:pre-wrap;overflow-wrap:anywhere}', 'a{flex-direction:column;flex-wrap:wrap;flex-grow:1;flex-shrink:0;flex-basis:auto}', 'a{flex:1 1 0%;order:1}b{flex:none}c{flex:auto}',
  'a{align-items:center;justify-content:space-between;gap:1px 2px;place-items:center start}', 'a{grid-template:"a a" 40px "b c" 1fr/1fr 2fr}', 'a{grid-area:1/2/3/4;grid-column:span 2;grid-auto-flow:row dense}', 'a{grid-template-columns:repeat(auto-fill,minmax(10px,1fr)) [x] 2px}',
  'a{overflow-x:hidden;overflow-y:hidden;text-overflow:ellipsis}', 'a{display:-webkit-box;display:flex;display:inline flex}', 'a{position:-webkit-sticky;position:sticky;top:0;right:0;bottom:0;left:0}', 'a{width:100%;min-height:-webkit-fill-available;max-width:fit-content;box-sizing:border-box}',
  'a{list-style:square inside url(a.png);cursor:url(a.cur) 1 2,pointer;resize:both}', 'a{aspect-ratio:16/9;container:x/inline-size;color-scheme:light dark}', 'a{margin:0 auto!important;margin-top:1px}', 'a{padding-inline-start:1px;padding-inline-end:1px;scroll-margin:1px 2px}',
  // Rules.
  '@media (min-width:1px){a{b:c}}@media (min-width:1px){d{e:f}}', '@media not all and (color){a{b:c}}', '@media screen,not print and (width>=1px){a{b:c}}', '@media only screen and (min-resolution:2dppx),(-webkit-min-device-pixel-ratio:1.5){a{b:c}}', '@media (min-aspect-ratio:16/9) or (hover){a{b:c}}',
  '@supports not (display:grid){a{b:c}}', '@supports (a:b) and ((c:d) or (e:f)){a{b:c}}', '@supports selector(a>b){a{b:c}}', '@supports (-webkit-user-select:none) or (user-select:none){a{b:c}}', '@layer x.y{a{b:c}}@layer{d{e:f}}',
  '@container card (min-width:1px) and style(--a:b){a{b:c}}', '@scope (.a) to (.b){c{d:e}}', '@starting-style{a{opacity:0}}', 'a{opacity:1;@starting-style{opacity:0}}', '@font-face{font-family:"A";src:url(a.woff2) format("woff2"),local("B");font-display:swap;unicode-range:U+0-7F,U+4??}',
  '@font-palette-values --x{font-family:A;base-palette:1;override-colors:0 red}', '@counter-style x{system:cyclic;symbols:"a"}', '@page :first{margin:1px;@top-left{content:"x"}}', '@property --x{syntax:"<length>";inherits:true;initial-value:1px}', '@-webkit-keyframes x{0%{a:b}100%{a:c}}@keyframes x{from{a:b}to{a:c}}',
  '@viewport{width:device-width}@-ms-viewport{width:device-width}', '@custom-media --w (min-width:1px);@media (--w){a{b:c}}', '@view-transition{navigation:auto}', '@-moz-document url-prefix(){a{b:c}}', '@media print{@media (color){a{b:c}}}', '@media print{@import "x";}',
  // Merging, nesting and tokens.
  'a{b:c}a{d:e}', 'a{b:c}d{b:c}', 'a{color:red}b{color:blue}a{color:red}', '.a{color:red}.b{color:red}.a{color:red}', 'a{b:c;&{d:e}f{g:h}}', 'a,b{& c,d &{e:f}}', '.a{.b &{c:d}+e{f:g}}', 'a{&&{b:c}}', 'a{color:red;.b{color:blue}color:green}', 'a{--a:1/ /2;--b:1* *2;--c:a/**/b}',
  'a{--x:url(a.png?b=1#c);background:url("b.svg#d")}', 'a{b:\\66 oo;c:"\\0a\\"";d:\\\\}', 'a{b:U+26;c:#zz;d:50%/2;e:a!b}', 'a{b:c!IMPORTANT;d:e! important}', 'a{b:-c;d:--e;f:+1;g:1e3;h:1E+3x;i:.5.5}', 'a{b:<!-- c -->}', '<!-- a{b:c} -->',
]

/** The parts of one build that a stylesheet's author sees. */
export async function describeBuild(options) {
  const position = log => log.position && `${log.position.line}:${log.position.column}`
  const result = await Bun.build({ throw: false, ...options })
  const logs = result.logs.map(log => ({ level: log.level, message: log.message, at: position(log) }))
  if (!result.success) return { errors: logs.filter(log => log.level === 'error') }
  return { css: await result.outputs.find(file => file.loader === 'css').text(), ...(logs.length ? { logs } : {}) }
}

if (import.meta.main) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'home-record-stylesheets-'))
  process.chdir(directory)
  const cases = []
  for (const source of sources) {
    fs.writeFileSync('x.css', source)
    const options = { entrypoints: ['./x.css'], external: ['*'] }
    cases.push({ source, plain: await describeBuild(options), minified: await describeBuild({ ...options, minify: true }), bun: await describeBuild({ ...options, target: 'bun' }) })
  }
  console.log(JSON.stringify({ bun: Bun.version, cases }, null, 1))
  process.chdir('/')
  fs.rmSync(directory, { recursive: true, force: true })
}
