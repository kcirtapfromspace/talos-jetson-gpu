// SPDX-License-Identifier: GPL-2.0-only
/*
 * Minimal nvmap + nvhost-ctrl stub for Talos Linux on Jetson Orin
 * Provides /dev/nvmap and /dev/nvhost-ctrl that NvRm userspace needs.
 * Implements dma-buf export for GPU memory sharing.
 */

#include <linux/module.h>
#include <linux/miscdevice.h>
#include <linux/fs.h>
#include <linux/slab.h>
#include <linux/uaccess.h>
#include <linux/dma-buf.h>
#include <linux/dma-mapping.h>
#include <linux/idr.h>
#include <linux/mutex.h>
#include <linux/mm.h>
#include <linux/scatterlist.h>
#include <linux/vmalloc.h>
#include <linux/iosys-map.h>
#include <linux/io.h>
#include <linux/delay.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/of_address.h>
#include <linux/of_device.h>

MODULE_IMPORT_NS("DMA_BUF");

#include "nvmap_uapi.h"

#define NVMAP_HEAP_SYSMEM  (1UL << 31)
#define NVMAP_HEAP_IOVMM   (1UL << 30)

/* nvhost-ctrl IOCTL numbers */
#define NVHOST_IOCTL_MAGIC 'H'

/* ============================================================
 * NVMAP handle with page-based backing store
 * ============================================================ */
struct nvmap_handle_priv {
	u32 id;
	size_t size;
	unsigned int nr_pages;
	struct page **pages;
	struct dma_buf *dmabuf;
};

struct nvmap_client {
	struct idr handle_idr;
	struct mutex lock;
};

/* dma-buf ops for nvmap handles */
static struct sg_table *nvmap_dmabuf_map(struct dma_buf_attachment *attach,
					 enum dma_data_direction dir)
{
	struct nvmap_handle_priv *h = attach->dmabuf->priv;
	struct sg_table *sgt;
	int ents, ret;

	sgt = kzalloc(sizeof(*sgt), GFP_KERNEL);
	if (!sgt)
		return ERR_PTR(-ENOMEM);

	ret = sg_alloc_table_from_pages(sgt, h->pages, h->nr_pages,
					0, h->size, GFP_KERNEL);
	if (ret) {
		kfree(sgt);
		return ERR_PTR(ret);
	}

	/* Use DMA_ATTR_SKIP_CPU_SYNC to avoid cache maintenance hangs on ARM64.
	 * This matches real nvmap behavior. */
	ents = dma_map_sg_attrs(attach->dev, sgt->sgl, sgt->nents, dir,
				DMA_ATTR_SKIP_CPU_SYNC);
	if (ents <= 0) {
		sg_free_table(sgt);
		kfree(sgt);
		return ERR_PTR(-ENOMEM);
	}

	return sgt;
}

static void nvmap_dmabuf_unmap(struct dma_buf_attachment *attach,
			       struct sg_table *sgt,
			       enum dma_data_direction dir)
{
	dma_unmap_sg_attrs(attach->dev, sgt->sgl, sgt->nents, dir,
			   DMA_ATTR_SKIP_CPU_SYNC);
	sg_free_table(sgt);
	kfree(sgt);
}

static void nvmap_dmabuf_release(struct dma_buf *buf)
{
	/* Pages freed when handle is freed */
}

static int nvmap_dmabuf_mmap(struct dma_buf *buf, struct vm_area_struct *vma)
{
	struct nvmap_handle_priv *h = buf->priv;
	unsigned long addr = vma->vm_start;
	int i;

	for (i = 0; i < h->nr_pages && addr < vma->vm_end; i++) {
		vm_insert_page(vma, addr, h->pages[i]);
		addr += PAGE_SIZE;
	}
	return 0;
}

static int nvmap_dmabuf_vmap(struct dma_buf *buf, struct iosys_map *map)
{
	struct nvmap_handle_priv *h = buf->priv;
	void *vaddr;

	if (!h->pages)
		return -EINVAL;

	vaddr = vmap(h->pages, h->nr_pages, VM_MAP, PAGE_KERNEL);
	if (!vaddr)
		return -ENOMEM;

	iosys_map_set_vaddr(map, vaddr);
	return 0;
}

static void nvmap_dmabuf_vunmap(struct dma_buf *buf, struct iosys_map *map)
{
	vunmap(map->vaddr);
}

static const struct dma_buf_ops nvmap_dmabuf_ops = {
	.map_dma_buf = nvmap_dmabuf_map,
	.unmap_dma_buf = nvmap_dmabuf_unmap,
	.release = nvmap_dmabuf_release,
	.mmap = nvmap_dmabuf_mmap,
	.vmap = nvmap_dmabuf_vmap,
	.vunmap = nvmap_dmabuf_vunmap,
};

static int nvmap_alloc_pages(struct nvmap_handle_priv *h)
{
	unsigned int i;

	if (h->pages)
		return 0;

	h->nr_pages = h->size >> PAGE_SHIFT;
	h->pages = kvmalloc_array(h->nr_pages, sizeof(struct page *), GFP_KERNEL);
	if (!h->pages)
		return -ENOMEM;

	for (i = 0; i < h->nr_pages; i++) {
		h->pages[i] = alloc_page(GFP_KERNEL | __GFP_ZERO);
		if (!h->pages[i]) {
			while (i--)
				__free_page(h->pages[i]);
			kvfree(h->pages);
			h->pages = NULL;
			return -ENOMEM;
		}
	}
	return 0;
}

static void nvmap_free_pages(struct nvmap_handle_priv *h)
{
	unsigned int i;
	if (!h->pages)
		return;
	for (i = 0; i < h->nr_pages; i++)
		if (h->pages[i])
			__free_page(h->pages[i]);
	kvfree(h->pages);
}

static struct dma_buf *nvmap_export_dmabuf(struct nvmap_handle_priv *h)
{
	DEFINE_DMA_BUF_EXPORT_INFO(exp_info);

	if (h->dmabuf)
		return h->dmabuf;

	exp_info.ops = &nvmap_dmabuf_ops;
	exp_info.size = h->size;
	exp_info.flags = O_RDWR;
	exp_info.priv = h;

	h->dmabuf = dma_buf_export(&exp_info);
	return h->dmabuf;
}

/* ============================================================
 * NVMAP file operations
 * ============================================================ */
static int nvmap_open(struct inode *inode, struct file *filp)
{
	struct nvmap_client *client = kzalloc(sizeof(*client), GFP_KERNEL);
	if (!client)
		return -ENOMEM;
	idr_init(&client->handle_idr);
	mutex_init(&client->lock);
	filp->private_data = client;
	return 0;
}

static int nvmap_release(struct inode *inode, struct file *filp)
{
	struct nvmap_client *client = filp->private_data;
	struct nvmap_handle_priv *h;
	int id;

	if (!client)
		return 0;
	mutex_lock(&client->lock);
	idr_for_each_entry(&client->handle_idr, h, id) {
		if (h->dmabuf)
			dma_buf_put(h->dmabuf);
		nvmap_free_pages(h);
		kfree(h);
	}
	idr_destroy(&client->handle_idr);
	mutex_unlock(&client->lock);
	kfree(client);
	return 0;
}

static long nvmap_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
	struct nvmap_client *client = filp->private_data;
	unsigned int nr = _IOC_NR(cmd);

	switch (nr) {
	case 25: { /* GET_AVAILABLE_HEAPS */
		struct nvmap_available_heaps heaps = {
			.heaps = NVMAP_HEAP_SYSMEM | NVMAP_HEAP_IOVMM,
		};
		if (copy_to_user((void __user *)arg, &heaps, sizeof(heaps)))
			return -EFAULT;
		return 0;
	}
	case 105: { /* QUERY_HEAP_PARAMS (nr=105 per uapi) */
		struct nvmap_query_heap_params params;
		struct sysinfo si;
		if (copy_from_user(&params, (void __user *)arg, sizeof(params)))
			return -EFAULT;
		si_meminfo(&si);
		params.contig = 0;
		params.total = (u64)si.totalram * PAGE_SIZE;
		params.free = (u64)si.freeram * PAGE_SIZE;
		params.largest_free_block = (u64)si.freeram * PAGE_SIZE;
		params.granule_size = PAGE_SIZE;
		if (copy_to_user((void __user *)arg, &params, sizeof(params)))
			return -EFAULT;
		return 0;
	}
	case 0:  /* CREATE */
	case 1:  /* CREATE_64 */ {
		struct nvmap_create_handle op;
		struct nvmap_handle_priv *h;
		int id;
		if (copy_from_user(&op, (void __user *)arg, sizeof(op)))
			return -EFAULT;
		h = kzalloc(sizeof(*h), GFP_KERNEL);
		if (!h) return -ENOMEM;
		h->size = PAGE_ALIGN(nr == 0 ? op.size : (size_t)op.size64);
		mutex_lock(&client->lock);
		id = idr_alloc(&client->handle_idr, h, 1, 0, GFP_KERNEL);
		mutex_unlock(&client->lock);
		if (id < 0) { kfree(h); return id; }
		h->id = id;
		op.handle = id;
		if (copy_to_user((void __user *)arg, &op, sizeof(op)))
			return -EFAULT;
		return 0;
	}
	case 3: { /* ALLOC */
		struct nvmap_alloc_handle op;
		struct nvmap_handle_priv *h;
		if (copy_from_user(&op, (void __user *)arg, sizeof(op)))
			return -EFAULT;
		mutex_lock(&client->lock);
		h = idr_find(&client->handle_idr, op.handle);
		mutex_unlock(&client->lock);
		if (!h) return -EINVAL;
		return nvmap_alloc_pages(h);
	}
	case 4: { /* FREE */
		struct nvmap_handle_priv *h;
		mutex_lock(&client->lock);
		h = idr_remove(&client->handle_idr, (u32)arg);
		mutex_unlock(&client->lock);
		if (h) {
			if (h->dmabuf)
				dma_buf_put(h->dmabuf);
			nvmap_free_pages(h);
			kfree(h);
		}
		return 0;
	}
	case 15: { /* GET_FD — export handle as dma-buf fd */
		struct nvmap_create_handle op;
		struct nvmap_handle_priv *h;
		struct dma_buf *dmabuf;
		int fd;

		if (copy_from_user(&op, (void __user *)arg, sizeof(op)))
			return -EFAULT;
		mutex_lock(&client->lock);
		h = idr_find(&client->handle_idr, op.handle);
		mutex_unlock(&client->lock);
		if (!h) return -EINVAL;

		/* Allocate pages if not yet done */
		if (!h->pages) {
			int ret = nvmap_alloc_pages(h);
			if (ret) return ret;
		}

		dmabuf = nvmap_export_dmabuf(h);
		if (IS_ERR(dmabuf))
			return PTR_ERR(dmabuf);

		/* get_dma_buf for fd reference (handle keeps its own ref) */
		get_dma_buf(dmabuf);
		fd = dma_buf_fd(dmabuf, O_CLOEXEC);
		if (fd < 0) {
			dma_buf_put(dmabuf);
			return fd;
		}

		op.fd = fd;
		if (copy_to_user((void __user *)arg, &op, sizeof(op)))
			return -EFAULT;
		return 0;
	}
	case 106: { /* DUP_HANDLE — duplicate handle with same/reduced perms */
		/* Just return the same handle - sufficient for init */
		return 0;
	}
	case 16: { /* FROM_FD — import dma-buf fd as handle */
		struct nvmap_create_handle op;
		struct nvmap_handle_priv *h;
		struct dma_buf *dmabuf;
		int id;

		if (copy_from_user(&op, (void __user *)arg, sizeof(op)))
			return -EFAULT;

		dmabuf = dma_buf_get(op.fd);
		if (IS_ERR(dmabuf))
			return PTR_ERR(dmabuf);

		h = kzalloc(sizeof(*h), GFP_KERNEL);
		if (!h) { dma_buf_put(dmabuf); return -ENOMEM; }
		h->size = dmabuf->size;
		h->dmabuf = dmabuf;

		mutex_lock(&client->lock);
		id = idr_alloc(&client->handle_idr, h, 1, 0, GFP_KERNEL);
		mutex_unlock(&client->lock);
		if (id < 0) { dma_buf_put(dmabuf); kfree(h); return id; }
		h->id = id;
		op.handle = id;
		if (copy_to_user((void __user *)arg, &op, sizeof(op)))
			return -EFAULT;
		return 0;
	}
	default:
		pr_info("nvmap_stub: unhandled nvmap ioctl nr=%u (cmd=0x%x)\n",
			nr, cmd);
		return -ENOTTY;
	}
}

static const struct file_operations nvmap_fops = {
	.owner = THIS_MODULE,
	.open = nvmap_open,
	.release = nvmap_release,
	.unlocked_ioctl = nvmap_ioctl,
	.compat_ioctl = nvmap_ioctl,
};

static struct miscdevice nvmap_misc = {
	.minor = MISC_DYNAMIC_MINOR,
	.name = "nvmap",
	.fops = &nvmap_fops,
};

/* ============================================================
 * NVHOST-CTRL implementation
 * ============================================================ */
static long nvhost_ctrl_ioctl(struct file *filp, unsigned int cmd,
			      unsigned long arg)
{
	unsigned int nr = _IOC_NR(cmd);
	switch (nr) {
	case 7: { /* GET_VERSION */
		__u32 ver = 8; /* T234 */
		if (copy_to_user((void __user *)arg, &ver, sizeof(ver)))
			return -EFAULT;
		return 0;
	}
	case 1: case 8: { /* SYNCPT_READ / SYNCPT_READ_MAX */
		struct { __u32 id; __u32 value; } sp;
		if (copy_from_user(&sp, (void __user *)arg, sizeof(sp)))
			return -EFAULT;
		/* Read actual syncpoint value from host1x hardware */
		{
			void __iomem *sp_base = ioremap(0x13e60000, 0x10000);
			if (sp_base && sp.id < 1024) {
				sp.value = readl(sp_base + sp.id * 4);
				iounmap(sp_base);
			} else {
				if (sp_base)
					iounmap(sp_base);
				sp.value = 0;
			}
		}
		if (copy_to_user((void __user *)arg, &sp, sizeof(sp)))
			return -EFAULT;
		return 0;
	}
	case 2: case 3: /* SYNCPT_INCR / SYNCPT_WAIT */
		return 0;
	case 9: { /* SYNCPT_WAITEX — wait for syncpoint with timeout + return value */
		struct {
			__u32 id;
			__u32 thresh;
			__s32 timeout;
			__u32 value;
		} waitex;
		if (copy_from_user(&waitex, (void __user *)arg, sizeof(waitex)))
			return -EFAULT;
		/*
		 * Read the actual host1x syncpoint value from hardware.
		 * Host1x syncpt registers: base 0x13e00000, each syncpt at
		 * offset (0x60000 + id*4) on Tegra234 (per host1x HW TRM).
		 * Poll until value >= threshold or timeout.
		 */
		{
			void __iomem *sp_base;
			u32 sp_val;
			int loops = 0;
			int max_loops = (waitex.timeout > 0) ?
				waitex.timeout * 10 : 10000; /* ~100us per loop */

			sp_base = ioremap(0x13e60000, 0x10000);
			if (sp_base && waitex.id < 1024) {
				do {
					sp_val = readl(sp_base + waitex.id * 4);
					if ((s32)(sp_val - waitex.thresh) >= 0)
						break;
					usleep_range(50, 100);
					loops++;
				} while (loops < max_loops);
				iounmap(sp_base);
				waitex.value = sp_val;
			} else {
				if (sp_base)
					iounmap(sp_base);
				waitex.value = waitex.thresh;
			}
		}
		if (copy_to_user((void __user *)arg, &waitex, sizeof(waitex)))
			return -EFAULT;
		return 0;
	}
	case 14: { /* GET_CHARACTERISTICS */
		struct {
			__u64 buf_size;
			__u64 buf_addr;
		} ch;
		struct {
			__u64 flags;
			__u32 num_mlocks;
			__u32 num_syncpts;
			__u32 syncpts_base;
			__u32 syncpts_limit;
			__u32 num_hw_pts;
			__u32 padding;
		} chars = { 0, 16, 1024, 0, 1023, 1024, 0 };
		if (copy_from_user(&ch, (void __user *)arg, sizeof(ch)))
			return -EFAULT;
		if (ch.buf_size > 0 && ch.buf_addr) {
			size_t sz = min_t(size_t, ch.buf_size, sizeof(chars));
			if (copy_to_user((void __user *)ch.buf_addr, &chars, sz))
				return -EFAULT;
		}
		ch.buf_size = sizeof(chars);
		if (copy_to_user((void __user *)arg, &ch, sizeof(ch)))
			return -EFAULT;
		return 0;
	}
	case 16: /* POLL_FD_CREATE — just return success with fd=-1 */
		return 0;
	case 15: { /* CHECK_MODULE_SUPPORT */
		struct { __u32 module_id; __u32 value; } mod;
		if (copy_from_user(&mod, (void __user *)arg, sizeof(mod)))
			return -EFAULT;
		mod.value = 1;
		if (copy_to_user((void __user *)arg, &mod, sizeof(mod)))
			return -EFAULT;
		return 0;
	}
	default:
		pr_info("nvmap_stub: unhandled nvhost-ctrl nr=%u\n", nr);
		return -ENOTTY;
	}
}

static const struct file_operations nvhost_ctrl_fops = {
	.owner = THIS_MODULE,
	.unlocked_ioctl = nvhost_ctrl_ioctl,
	.compat_ioctl = nvhost_ctrl_ioctl,
};

static struct miscdevice nvhost_ctrl_misc = {
	.minor = MISC_DYNAMIC_MINOR,
	.name = "nvhost-ctrl",
	.fops = &nvhost_ctrl_fops,
};

/* ============================================================
 * Module init/exit
 * ============================================================ */
/* ============================================================
 * GPU IOMMU setup — read MC SID and add iommus DT property
 * ============================================================ */
static void gpu_setup_iommu(void)
{
	void __iomem *mc_base;
	u32 sid_val;
	u32 gpu_sid;
	struct device_node *gpu_np, *smmu_np;
	struct property *prop;
	__be32 iommu_val[2];
	int ret;

	gpu_sid = 0;

	/*
	 * Scan MC SID override registers to find the GPU's StreamID.
	 * MC base = 0x2c00000. Override regs are at various offsets.
	 * Each override reg is 32 bits: [7:0] = SID, preceded by a
	 * security config register.
	 * Scan offsets 0x80-0xFFF looking for SID values.
	 */
	mc_base = ioremap(0x02c00000, 0x10000);
	if (mc_base) {
		int off;
		/* Dump known SID register locations from tegra234 MC driver */
		pr_info("nvmap_stub: MC SID known registers:\n");
		/* HDAR: override=0xa8, security=0xac (known working) */
		pr_info("  HDAR: ovr=0x%08x sec=0x%08x\n",
			readl(mc_base + 0xa8), readl(mc_base + 0xac));
		/* NVENC: override=0xe0, security=0xe4 */
		pr_info("  NVENC: ovr=0x%08x sec=0x%08x\n",
			readl(mc_base + 0xe0), readl(mc_base + 0xe4));

		/* Raw dump all 4-byte values from 0x80-0x200 with non-zero SID */
		pr_info("nvmap_stub: MC raw scan 0x80-0x400:\n");
		for (off = 0x80; off < 0x400; off += 4) {
			u32 val = readl(mc_base + off);
			u32 sid = val & 0xFF;
			if (sid > 0 && sid < 0x80) {
				pr_info("  MC+0x%03x = 0x%08x (SID=0x%02x)\n",
					off, val, sid);
			}
		}

		/* Also scan 0x600-0xC00 range */
		pr_info("nvmap_stub: MC raw scan 0x600-0xC00:\n");
		for (off = 0x600; off < 0xC00; off += 4) {
			u32 val = readl(mc_base + off);
			u32 sid = val & 0xFF;
			if (sid > 0 && sid < 0x80) {
				pr_info("  MC+0x%03x = 0x%08x (SID=0x%02x)\n",
					off, val, sid);
			}
		}

		iounmap(mc_base);
	}

	/*
	 * Use a "probe" SID to trigger SMMU fault and discover the real GPU SID.
	 * When GPU DMA traffic arrives with the real SID but doesn't match our
	 * configured SID, the SMMU logs a global fault with the actual SID in
	 * GFSYNR1. Check dmesg for "Unexpected global fault" after GPU power-on.
	 */
	gpu_sid = 0x01; /* Intentionally wrong — will cause SMMU fault */
	pr_info("nvmap_stub: using probe SID 0x%02x to discover real GPU SID via SMMU fault\n", gpu_sid);

	/* Find GPU and SMMU device tree nodes */
	gpu_np = of_find_node_by_path("/bus@0/gpu@17000000");
	if (!gpu_np) {
		pr_warn("nvmap_stub: GPU node not found in DT\n");
		return;
	}

	/* Use NISO1 SMMU (phandle 0x04 at 12000000) — same as host1x contexts */
	smmu_np = of_find_node_by_path("/bus@0/iommu@12000000");
	if (!smmu_np) {
		pr_warn("nvmap_stub: SMMU NISO1 node not found\n");
		of_node_put(gpu_np);
		return;
	}

	/* Add iommus property: <&smmu_niso1 gpu_sid> */
	prop = kzalloc(sizeof(*prop) + sizeof(iommu_val), GFP_KERNEL);
	if (!prop) {
		of_node_put(smmu_np);
		of_node_put(gpu_np);
		return;
	}

	iommu_val[0] = cpu_to_be32(smmu_np->phandle);
	iommu_val[1] = cpu_to_be32(gpu_sid);

	prop->name = kstrdup("iommus", GFP_KERNEL);
	prop->length = sizeof(iommu_val);
	prop->value = (void *)(prop + 1);
	memcpy(prop->value, iommu_val, sizeof(iommu_val));

	ret = of_add_property(gpu_np, prop);
	if (ret) {
		pr_warn("nvmap_stub: failed to add iommus property: %d\n", ret);
		kfree(prop->name);
		kfree(prop);
	} else {
		pr_info("nvmap_stub: added iommus=<0x%x 0x%x> to GPU node\n",
			smmu_np->phandle, gpu_sid);
	}

	of_node_put(smmu_np);

	/*
	 * Force the GPU device to re-configure DMA with the new iommus property.
	 * This calls into the IOMMU subsystem to create a domain for the GPU.
	 */
	{
		struct device *gpu_dev;

		gpu_dev = bus_find_device_by_name(&platform_bus_type, NULL,
						  "17000000.gpu");
		if (gpu_dev) {
			pr_info("nvmap_stub: re-configuring GPU DMA with IOMMU\n");
			of_dma_configure(gpu_dev, gpu_np, true);
			put_device(gpu_dev);
		}
	}

	of_node_put(gpu_np);
}

static int __init nvmap_stub_init(void)
{
	int ret;

	/* IOMMU now handled by nvgpu via host1x memory context */

	ret = misc_register(&nvmap_misc);
	if (ret) return ret;
	ret = misc_register(&nvhost_ctrl_misc);
	if (ret) { misc_deregister(&nvmap_misc); return ret; }
	pr_info("nvmap_stub: /dev/nvmap + /dev/nvhost-ctrl ready\n");
	return 0;
}

static void __exit nvmap_stub_exit(void)
{
	misc_deregister(&nvhost_ctrl_misc);
	misc_deregister(&nvmap_misc);
}

module_init(nvmap_stub_init);
module_exit(nvmap_stub_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Minimal nvmap + nvhost-ctrl for NvRm on Talos Linux");
