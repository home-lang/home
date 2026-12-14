class Vec2 {
  x: number;
  y: number;

  constructor(x: number, y: number) {
    this.x = x;
    this.y = y;
  }

  dot(other: Vec2): number {
    return this.x * other.x + this.y * other.y;
  }

  scale(factor: number): Vec2 {
    return new Vec2(this.x * factor, this.y * factor);
  }

  manhattan(): number {
    let ax: number = this.x;
    if (ax < 0) {
      ax = -ax;
    }
    let ay: number = this.y;
    if (ay < 0) {
      ay = -ay;
    }
    return ax + ay;
  }
}

const a: Vec2 = new Vec2(3, 4);
const b: Vec2 = new Vec2(10, -2);
const scaled: Vec2 = a.scale(5);
console.log(a.dot(b));
console.log(scaled.x);
console.log(scaled.y);
console.log(b.manhattan());
