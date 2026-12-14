use std::env;

struct Node {
    left: Option<Box<Node>>,
    right: Option<Box<Node>>,
}

fn make_tree(depth: u32) -> Box<Node> {
    if depth == 0 {
        Box::new(Node { left: None, right: None })
    } else {
        Box::new(Node {
            left: Some(make_tree(depth - 1)),
            right: Some(make_tree(depth - 1)),
        })
    }
}

fn check_tree(node: &Node) -> i64 {
    match (&node.left, &node.right) {
        (Some(l), Some(r)) => 1 + check_tree(l) + check_tree(r),
        _ => 1,
    }
}

fn main() {
    let min_depth = 4u32;
    let req: u32 = env::args().nth(1).and_then(|s| s.parse().ok()).unwrap_or(15);
    let max_depth = req.max(min_depth + 2);
    let stretch_depth = max_depth + 1;

    let stretch_check = check_tree(&make_tree(stretch_depth));
    let long_lived = make_tree(max_depth);

    let mut total_check = 0i64;
    let mut depth = min_depth;
    while depth <= max_depth {
        let iterations = 1u32 << (max_depth - depth + min_depth);
        let mut check = 0i64;
        for _ in 0..iterations {
            check += check_tree(&make_tree(depth));
        }
        total_check += check;
        depth += 2;
    }

    let long_check = check_tree(&long_lived);
    println!("{} {} {}", stretch_check, total_check, long_check);
}
