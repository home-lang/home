#include <stdio.h>
#include <stdlib.h>

typedef struct Node {
  struct Node *left;
  struct Node *right;
} Node;

static Node *make_tree(int depth) {
  Node *node = (Node *)malloc(sizeof(Node));
  if (depth == 0) {
    node->left = NULL;
    node->right = NULL;
  } else {
    node->left = make_tree(depth - 1);
    node->right = make_tree(depth - 1);
  }
  return node;
}

static long check_tree(const Node *node) {
  if (node->left == NULL) return 1;
  return 1 + check_tree(node->left) + check_tree(node->right);
}

static void free_tree(Node *node) {
  if (node->left != NULL) {
    free_tree(node->left);
    free_tree(node->right);
  }
  free(node);
}

int main(int argc, char **argv) {
  int min_depth = 4;
  int req = argc > 1 ? atoi(argv[1]) : 15;
  int max_depth = req < min_depth + 2 ? min_depth + 2 : req;
  int stretch_depth = max_depth + 1;

  Node *stretch = make_tree(stretch_depth);
  long stretch_check = check_tree(stretch);
  free_tree(stretch);

  Node *long_lived = make_tree(max_depth);
  long total_check = 0;
  for (int depth = min_depth; depth <= max_depth; depth += 2) {
    int iterations = 1 << (max_depth - depth + min_depth);
    long check = 0;
    for (int i = 0; i < iterations; i++) {
      Node *t = make_tree(depth);
      check += check_tree(t);
      free_tree(t);
    }
    total_check += check;
  }

  long long_check = check_tree(long_lived);
  free_tree(long_lived);
  printf("%ld %ld %ld\n", stretch_check, total_check, long_check);
  return 0;
}
