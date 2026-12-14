// Benchmarks Game: binary-trees (allocation and GC traversal throughput)
// Default maxDepth = 15 (pass argv[2] to override).

function makeTree(depth) {
  if (depth === 0) return { left: null, right: null };
  return { left: makeTree(depth - 1), right: makeTree(depth - 1) };
}

function checkTree(node) {
  if (node.left === null) return 1;
  return 1 + checkTree(node.left) + checkTree(node.right);
}

const minDepth = 4;
const maxDepth = Math.max(minDepth + 2, Number.parseInt(process.argv[2] ?? "15", 10));
const stretchDepth = maxDepth + 1;

const stretchCheck = checkTree(makeTree(stretchDepth));
const longLivedTree = makeTree(maxDepth);

let totalCheck = 0;
for (let depth = minDepth; depth <= maxDepth; depth += 2) {
  const iterations = 1 << (maxDepth - depth + minDepth);
  let check = 0;
  for (let i = 0; i < iterations; i++) {
    check += checkTree(makeTree(depth));
  }
  totalCheck += check;
}

const longCheck = checkTree(longLivedTree);
console.log(`${stretchCheck} ${totalCheck} ${longCheck}`);
