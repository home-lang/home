---
title: Operating Systems
description: Explore Home's experimental kernel and freestanding work, including low-level primitives, typed hardware access, and current platform limits.
---

# Operating Systems

Kernel code has no runtime underneath it. There is no allocator until you
write one, no standard library assumptions to lean on, and no operating system
to catch mistakes. Home targets that environment directly and includes an
experimental `kernel` package; native code generation and the language beneath
it are still maturing.

## Freestanding target

Home is designed so a native program does not require a collector or hosted
runtime to start. The current freestanding path is experimental, so verify the
specific architecture and code-generation features in the
[capability matrix](/docs/CAPABILITY_MATRIX).

## The kernel package

The `kernel` package is intended to group the primitives OS work needs behind
typed abstractions. Current coverage is summarized in the [status](#status)
section:

| Namespace | What it covers |
|---|---|
| `Kernel.asm` | Assembly operations and CPU control |
| `Kernel.memory` | Memory management primitives |
| `Kernel.interrupts` | Interrupt and exception handling |
| `Kernel.paging` | Page tables and virtual memory |
| `Kernel.atomic` | Atomic operations and lock-free structures |
| `Kernel.sync` | Synchronization primitives |

Port I/O is typed rather than a cast at the call site:

```zig
const value = Kernel.asm.inb(0x60);   // read from the keyboard controller
Kernel.asm.outb(0x3F8, 'A');          // write to the serial port
const data = Kernel.asm.inw(0x1F0);   // read a word from disk
```

See [kernel features](https://github.com/home-lang/home-os/blob/main/docs/KERNEL_FEATURES.md) for the full surface and
[kernel architecture](/docs/KERNEL_ARCHITECTURE) for how the pieces fit together.

## Why the type system helps here

The failure modes in kernel code are the ones a type system is good at
catching, provided the abstractions cost nothing:

**Exhaustive interrupt dispatch.** A `match` over an exception enum will not
compile with a vector unhandled, so adding a new exception type surfaces every
place that has to care.

**Errors as values.** A page-table walk that can fail returns a `Result`. There
is no unwinding through a fault handler, because there is nothing to unwind
with. See [error handling](/docs/advanced/error-handling).

**Ownership without an allocator.** Ownership is a compile-time property, so it
works the same before you have a heap as after. See
[the memory model](/docs/advanced/memory).

**Comptime tables.** Descriptor tables, page-table constants and interrupt
vectors can be built during compilation and land in the binary as data. See
[comptime](/docs/advanced/comptime).

## HomeOS

HomeOS is the operating system built on these primitives and is the main
consumer of the kernel package. It is developed at
[github.com/home-lang/homeos](https://github.com/home-lang/homeos), which is
also the best place to see the package used at scale rather than in isolation.

## Status

The kernel package targets x86_64 today. The primitives are in place; the
language underneath them is still maturing, and native code generation handles
single-entrypoint builds with module-graph bundling in progress. This is the
most experimental use case on this site, and worth treating as such. The
[capability matrix](/docs/CAPABILITY_MATRIX) is the honest reference.

## Related

- [Kernel features](https://github.com/home-lang/home-os/blob/main/docs/KERNEL_FEATURES.md)
- [Kernel architecture](/docs/KERNEL_ARCHITECTURE)
- [Memory model](/docs/advanced/memory)
- [Systems programming](/docs/use-cases/systems)
