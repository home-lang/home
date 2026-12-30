const N=+(process.env.N||400000)
const ascii='const a = b.c("x") + `t` // comment\n'.repeat(Math.ceil(N/37)).slice(0,N), uni='…'+ascii.slice(1)
function sum(){let x=0;for(let i=0;i<N;i++)x=(x+i*3)&0xffff;return x}
function codes(s){let x=0;for(let i=0;i<s.length;i++)x=(x+s.charCodeAt(i))&0xffff;return x}
function chars(s){let x=0;for(let i=0;i<s.length;i++)if(s[i]==='"')x++;return x}
function isWord(c){return c>=97&&c<=122||c>=65&&c<=90||c===95||c===36||c>=48&&c<=57}
function words(s){let n=0,i=0;while(i<s.length){if(isWord(s.charCodeAt(i))){n++;while(i<s.length&&isWord(s.charCodeAt(i)))i++}else i++}return n}
function closure(s){let i=0,n=0;const next=()=>s.charCodeAt(i++);while(i<s.length)if(next()===34)n++;return n}
function arr(s){const out=[];for(let i=0;i<s.length;i++)if(s.charCodeAt(i)===32)out.push(i);return out.length}
function rx(s){let n=0;const r=/[A-Za-z_$][\w$]*|=>|\.\.\.|[^\s]/g;while(r.exec(s))n++;return n}
for(const [k,f] of Object.entries({sum,codesA:()=>codes(ascii),codesU:()=>codes(uni),charsA:()=>chars(ascii),charsU:()=>chars(uni),wordsA:()=>words(ascii),closureA:()=>closure(ascii),arrA:()=>arr(ascii),rxA:()=>rx(ascii),rxU:()=>rx(uni),slice:()=>{let n=0;for(let i=0;i<N/10;i++)n+=uni.slice(i*10,i*10+8).length;return n}})){const t=performance.now();const r=f();const d=performance.now()-t;console.log(k.padEnd(9),String(r).padEnd(8),(d*1e6/N).toFixed(1)+' ns/char')}
