/* SPDX-License-Identifier: GPL-2.0 */
/* Copyright (c) 2026 TechTag GmbH */
/*
 * struct ntfs_bdev over FSBlockDeviceResource.
 *
 * Uses the resource's direct read/write path, not the kernel buffer cache
 * (metadataRead/Write): the core keeps its own metadata cache and double
 * caching would only cost memory. Issue whole, block-aligned spans up to
 * the device transfer limit and only retry genuine short transfers.
 *
 * The resource requires offsets and lengths to be multiples of its logical
 * block size (FSBlockDeviceResource.blockSize). The core promises that
 * (bdev.h: page cache issues PAGE_SIZE-aligned I/O, the data path aligns
 * edges); a misaligned request is a core bug and is refused with -EINVAL
 * here rather than passed on to fail obscurely in the kernel.
 */
#import "ntfs_bdev_fskit.h"
#include "ntfsport/bdev.h"
#import <os/log.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <time.h>

@implementation FerryReadVolume
- (void)completeIOForFile:(FSItem *)file offset:(off_t)offset length:(size_t)length
                   status:(NSError *)status flags:(FSCompleteIOFlags)flags
              operationID:(FSOperationID)operationID
             replyHandler:(void (^)(NSError *))reply
{
	/* No allocation or access-time changes are needed on an immutable
	 * read. The kernel must never have obtained a writable mapping. */
	if (flags & FSCompleteIOFlagsWrite) {
		reply(fs_errorForPOSIXError(EROFS));
		return;
	}
	reply(status);
}
@end

static os_log_t bdev_log(void)
{
	static os_log_t log;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ log = os_log_create("org.example.ferry", "bdev"); });
	return log;
}

static int errno_from_nserror(NSError *err, int fallback)
{
	if (!err)
		return fallback;
	if ([err.domain isEqualToString:NSPOSIXErrorDomain] && err.code > 0 && err.code <= ELAST)
		return (int)err.code;
	return fallback;
}

/* Returns 0 when [offset, offset+count) is inside the device and aligned. */
static int check_range(struct ntfs_bdev *dev, u64 offset, size_t count, const char *what)
{
	u32 lbs = dev->logical_block_size;

	if (count == 0)
		return 0;
	if (offset > dev->size_bytes || count > dev->size_bytes - offset) {
		os_log_error(bdev_log(), "%{public}s @%llu len %zu: beyond device end (%llu)",
			     what, offset, count, dev->size_bytes);
		return -EINVAL;
	}
	if (lbs && ((offset % lbs) || (count % lbs))) {
		os_log_fault(bdev_log(), "%{public}s @%llu len %zu: not a multiple of the block size %u",
			     what, offset, count, lbs);
		return -EINVAL;
	}
	return 0;
}

/* Qingdu, 2026-12-19. Keep clocks, counters and logging off the success path. */
static ssize_t fskit_pread(struct ntfs_bdev *dev, void *buf, size_t count, u64 offset)
{
	FSBlockDeviceResource *res = (__bridge FSBlockDeviceResource *)dev->priv;
	size_t done = 0;
	int rc = check_range(dev, offset, count, "read");

	if (rc)
		return rc;
	while (done < count) {
		NSError *err = nil;
		size_t requested = count - done;
		if (dev->max_transfer && requested > dev->max_transfer)
			requested = dev->max_transfer;
		size_t n = [res readInto:(char *)buf + done
			      startingAt:(off_t)(offset + done)
				  length:requested
				   error:&err];
		if (err) {
			os_log_error(bdev_log(), "read @%llu len %zu: %{public}@", offset + done, count - done, err);
			return -errno_from_nserror(err, EIO);
		}
		if (n == 0 || n > requested || n % dev->logical_block_size) {
			os_log_error(bdev_log(), "read @%llu len %zu: invalid transfer length", offset + done, count - done);
			return -EIO;	/* no progress: treat as error rather than spin */
		}
		if (n < requested)
			os_log_info(bdev_log(), "read @%llu: partial %zu of %zu, continuing", offset + done, n, count - done);
		done += n;
	}
	return (ssize_t)done;
}

static ssize_t fskit_pwrite(struct ntfs_bdev *dev, const void *buf, size_t count, u64 offset)
{
	FSBlockDeviceResource *res = (__bridge FSBlockDeviceResource *)dev->priv;
	size_t done = 0;
	int rc;

	if (dev->read_only)
		return -EROFS;
	rc = check_range(dev, offset, count, "write");
	if (rc)
		return rc;
	while (done < count) {
		NSError *err = nil;
		size_t requested = count - done;
		if (dev->max_transfer && requested > dev->max_transfer)
			requested = dev->max_transfer;
		size_t n = [res writeFrom:(void *)((const char *)buf + done)
			       startingAt:(off_t)(offset + done)
				   length:requested
				    error:&err];
		if (err) {
			os_log_error(bdev_log(), "write @%llu len %zu: %{public}@", offset + done, count - done, err);
			return -errno_from_nserror(err, EIO);
		}
		if (n == 0 || n > requested || n % dev->logical_block_size) {
			os_log_error(bdev_log(), "write @%llu len %zu: invalid transfer length", offset + done, count - done);
			return -EIO;
		}
		if (n < requested)
			os_log_info(bdev_log(), "write @%llu: partial %zu of %zu, continuing", offset + done, n, count - done);
		done += n;
	}
	return (ssize_t)done;
}

/*
 * There is no device-cache barrier in FSKit, and this is not one.
 *
 * FSResource.h is explicit that metadataFlushWithError: "flushes data
 * previously written with delayedMetadataWriteFrom:startingAt:length:error:".
 * We never call that. Every write in this file goes through writeFrom:, the
 * direct path, deliberately -- the core keeps its own metadata cache and
 * double-caching would only cost memory. So this flushes a buffer cache we
 * never put anything into.
 *
 * The comment that used to sit here claimed metadataFlush "reaches the device's
 * write cache". That was wrong, and it cost real time: on USB devices the call
 * fails with a blanket EIO (20 failures in 45 minutes on one stick), we turned
 * that into a failed fsync, a failed sync, a failed unmount, and a successful
 * journal replay reporting itself as possible corruption. None of those
 * failures said anything about our data, because none of our data was in the
 * cache being flushed.
 *
 * So the failure is not propagated. That is not papering over a problem: the
 * call cannot tell us anything about the durability of a direct write, and
 * failing on it makes nothing safer. Apple's own FSKit FAT driver takes the
 * same posture -- msdosfs logs the error and continues, including on unmount.
 *
 * What this costs, stated plainly: fsync on this driver cannot promise the data
 * has left the device's write cache, because FSKit exposes no primitive that
 * would. Nothing in the API surface (no DKIOCSYNCHRONIZECACHE, no F_FULLFSYNC,
 * no barrier or FUA) reaches it. That is a platform limitation and it is
 * documented in fskit/README.md rather than hidden behind a success return.
 *
 * The call is kept because it is correct for the delayed path, cheap, and would
 * matter immediately if this bridge ever adopted delayedMetadataWriteFrom:.
 */
static int fskit_flush(struct ntfs_bdev *dev)
{
	FSBlockDeviceResource *res = (__bridge FSBlockDeviceResource *)dev->priv;
	NSError *err = nil;

	if (dev->read_only)
		return 0;
	if (![res metadataFlushWithError:&err]) {
		/* Once per device. It fired on every sync before, which buried
		 * the log and taught everyone to ignore it. */
		if (!dev->flush_warned) {
			dev->flush_warned = true;
			os_log_info(bdev_log(),
				    "%{public}s: metadataFlush is unavailable on this device (%{public}@). "
				    "Writes are direct and unaffected; fsync cannot confirm the device's "
				    "own write cache, which FSKit provides no way to reach.",
				    dev->name, err);
		}
	}
	return 0;
}

static void fskit_close(struct ntfs_bdev *dev)
{
	ntfs_bdev_detach_mapping(dev);	/* before priv: writeback goes through it */
	if (dev->priv) {
		CFRelease(dev->priv);	/* balances CFBridgingRetain in create */
		dev->priv = NULL;
	}
	free(dev);
}

/* FSBlockDeviceResource has no TRIM/UNMAP primitive on macOS 26; the core
 * sees discard_granularity 0 and never asks. */
static const struct ntfs_bdev_ops fskit_ops = {
	.pread = fskit_pread,
	.pwrite = fskit_pwrite,
	.flush = fskit_flush,
	.discard = NULL,
	.close = fskit_close,
};

void ntfs_bdev_fskit_set_limit(struct ntfs_bdev *dev, uint32_t bytes)
{
	if (dev && dev->ops == &fskit_ops && dev->logical_block_size)
		dev->max_transfer = bytes - bytes % dev->logical_block_size;
}

struct ntfs_bdev *ntfs_bdev_fskit_create(FSBlockDeviceResource *resource)
{
	struct ntfs_bdev *dev = calloc(1, sizeof(*dev));
	if (!dev)
		return NULL;
	if (resource.blockSize == 0 || resource.blockSize > UINT32_MAX || resource.blockCount == 0 ||
	    resource.blockCount > INT64_MAX / resource.blockSize) {
		os_log_error(bdev_log(), "resource %{public}@ has no geometry", resource.BSDName);
		free(dev);
		return NULL;
	}
	dev->ops = &fskit_ops;
	dev->priv = (void *)CFBridgingRetain(resource);
	dev->logical_block_size = (u32)resource.blockSize;
	dev->physical_block_size = (u32)(resource.physicalBlockSize ?: resource.blockSize);
	dev->size_bytes = resource.blockSize * resource.blockCount;
	dev->discard_granularity = 0;
	dev->read_only = !resource.isWritable;
	strlcpy(dev->name, resource.BSDName.UTF8String ?: "?", sizeof(dev->name));
	/* Kernel code reads ahead and writes back through bd_mapping; without one
	 * ntfs_empty_logfile() dereferences NULL on the first read-write mount of
	 * a volume whose journal is not empty. */
	if (ntfs_bdev_attach_mapping(dev) != 0) {
		os_log_error(bdev_log(), "%{public}s: no device page cache", dev->name);
		fskit_close(dev);
		return NULL;
	}
	os_log_info(bdev_log(), "open %{public}s: %llu bytes, lbs %u pbs %u%s",
		    dev->name, dev->size_bytes, dev->logical_block_size,
		    dev->physical_block_size, dev->read_only ? " (ro)" : "");
	return dev;
}

void ntfs_bdev_fskit_close(struct ntfs_bdev *dev)
{
	if (dev)
		dev->ops->close(dev);
}

FSBlockDeviceResource *ntfs_bdev_fskit_resource(struct ntfs_bdev *dev)
{
	if (!dev || dev->ops != &fskit_ops)
		return nil;
	return (__bridge FSBlockDeviceResource *)dev->priv;
}

bool ntfs_bdev_fskit_set_read_only(struct ntfs_bdev *dev, bool read_only)
{
	FSBlockDeviceResource *res = ntfs_bdev_fskit_resource(dev);

	if (!res)
		return true;
	dev->read_only = read_only || !res.isWritable;
	return dev->read_only;
}

bool ntfs_bdev_fskit_is_read_only(struct ntfs_bdev *dev)
{
	return dev ? dev->read_only : true;
}

uint64_t ntfs_bdev_fskit_size_bytes(struct ntfs_bdev *dev)
{
	return dev ? dev->size_bytes : 0;
}

uint32_t ntfs_bdev_fskit_block_size(struct ntfs_bdev *dev)
{
	return dev ? dev->logical_block_size : 0;
}
