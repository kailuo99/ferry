/* SPDX-License-Identifier: GPL-2.0 */
/* Copyright (c) 2026 TechTag GmbH */
#ifndef _LINUX_SPINLOCK_H
#define _LINUX_SPINLOCK_H

#pragma push_macro("fallthrough")
#undef fallthrough
#include <os/lock.h>
#pragma pop_macro("fallthrough")
#include <linux/types.h>

/* Qingdu 2026-12-20. Only short, owner-released metadata critical sections
 * use these embedded locks. rwlock_t protects the inode size tuple alone.
 * Inode I/O and runlists retain their separate reader/writer semaphores. */
typedef os_unfair_lock spinlock_t;
typedef os_unfair_lock rwlock_t;

#define DEFINE_SPINLOCK(x) spinlock_t x = OS_UNFAIR_LOCK_INIT
#define __SPIN_LOCK_UNLOCKED(x) OS_UNFAIR_LOCK_INIT
#define DEFINE_RWLOCK(x) rwlock_t x = OS_UNFAIR_LOCK_INIT

static inline void spin_lock_init(spinlock_t *l) { *l = (spinlock_t)OS_UNFAIR_LOCK_INIT; }
static inline void spin_lock(spinlock_t *l) { os_unfair_lock_lock(l); }
static inline void spin_unlock(spinlock_t *l) { os_unfair_lock_unlock(l); }
static inline int spin_trylock(spinlock_t *l) { return os_unfair_lock_trylock(l); }
#define spin_lock_irqsave(l, flags) do { (void)(flags); spin_lock(l); } while (0)
#define spin_unlock_irqrestore(l, flags) do { (void)(flags); spin_unlock(l); } while (0)
#define spin_lock_irq(l) spin_lock(l)
#define spin_unlock_irq(l) spin_unlock(l)
#define spin_lock_bh(l) spin_lock(l)
#define spin_unlock_bh(l) spin_unlock(l)

static inline void rwlock_init(rwlock_t *l) { spin_lock_init(l); }
static inline void read_lock(rwlock_t *l) { spin_lock(l); }
static inline void read_unlock(rwlock_t *l) { spin_unlock(l); }
static inline void write_lock(rwlock_t *l) { spin_lock(l); }
static inline void write_unlock(rwlock_t *l) { spin_unlock(l); }
#define read_lock_irqsave(l, flags) do { (void)(flags); read_lock(l); } while (0)
#define read_unlock_irqrestore(l, flags) do { (void)(flags); read_unlock(l); } while (0)
#define write_lock_irqsave(l, flags) do { (void)(flags); write_lock(l); } while (0)
#define write_unlock_irqrestore(l, flags) do { (void)(flags); write_unlock(l); } while (0)

#endif /* _LINUX_SPINLOCK_H */
