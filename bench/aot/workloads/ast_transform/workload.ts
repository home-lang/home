// Allocation- and object-graph-heavy AST / JSON transformer workload (#1073).
// Models typed object creation, shape-consistent property access, recursive tree walks,
// closures, and GC nursery pressure.

class AstNode {
  kind: number;
  value: number;
  left: AstNode | null;
  right: AstNode | null;

  constructor(kind: number, value: number, left: AstNode | null, right: AstNode | null) {
    this.kind = kind;
    this.value = value;
    this.left = left;
    this.right = right;
  }
}

function buildTree(depth: number, seed: number): AstNode {
  if (depth <= 0) {
    return new AstNode(1, seed & 0xffff, null, null);
  }
  const nextA = ((seed * 1664525 + 1013904223) >>> 0);
  const nextB = ((nextA * 1664525 + 1013904223) >>> 0);
  return new AstNode(
    2 + (seed & 3),
    depth,
    buildTree(depth - 1, nextA),
    buildTree(depth - 1, nextB),
  );
}

function evalTree(node: AstNode | null): number {
  if (node === null) return 0;
  if (node.kind === 1) return node.value;
  const l = evalTree(node.left);
  const r = evalTree(node.right);
  if (node.kind === 2) return (l + r) | 0;
  if (node.kind === 3) return (l - r) | 0;
  if (node.kind === 4) return (l ^ r) | 0;
  return ((l + r + node.value) & 0x7fffffff) | 0;
}

const rounds = Number(process.env.AOT_BENCH_ROUNDS || "6");
let checksum = 0;
for (let i = 0; i < rounds; i++) {
  const root = buildTree(13, 42 + i * 17);
  checksum = (checksum + evalTree(root)) | 0;
}
console.log(`AST_TRANSFORM_OK checksum=${checksum} rounds=${rounds}`);
