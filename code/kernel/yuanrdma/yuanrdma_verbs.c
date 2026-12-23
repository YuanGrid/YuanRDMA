// SPDX-License-Identifier: GPL-2.0 OR BSD-2-Clause
/*
 * yuanrdma_verbs.c - ib_device_ops：查询、PD、MR（锁页写 MTT/MPT）、CQ、QP（写 QPC）、mmap。
 * 数据面（post_send/post_recv/poll_cq）全在用户态 provider 里，内核不实现。
 */
#include <linux/etherdevice.h>
#include <linux/inetdevice.h>
#include <linux/version.h>	/* LINUX_VERSION_CODE：dmabuf MR 的 API 分界（见下） */
#include <net/addrconf.h>
#include <rdma/ib_addr.h>
#include <rdma/ib_cache.h>
#include <rdma/uverbs_ioctl.h>
#include <rdma/ib_mad.h>
#include <rdma/iba.h>
/* Ubuntu 5.15.0-198 起 ib_block_iter / rdma_umem_for_each_dma_block 从 ib_umem.h 挪到 iter.h */
#if __has_include(<rdma/iter.h>)
#include <rdma/iter.h>
#endif
/*
 * dma-buf MR（GPUDirect）的两套实现，按内核版本选：
 *   6.2+    ：ib_umem_dmabuf_get_pinned()（会做 dma_buf_pin + map_pages + dma_resv 加锁），
 *             释放走 ib_umem_dmabuf_release()（会 unpin）。
 *   5.12～6.1：没有 pinned 版本，只有 ib_umem_dmabuf_get(..., ops) / map_pages / unmap_pages
 *             （5.15 实测这三个由 ib_uverbs 导出，ib_umem_dmabuf_release 不单独导出）。
 *             这里按 6.2 的 get_pinned 同样的步骤自己拼：allow_peer2peer 的动态 attach →
 *             持 resv 锁 dma_buf_pin → map_pages；释放时先 unmap + unpin，再 ib_umem_release()
 *             （它对 is_dmabuf 的 umem 做 detach / put，但这个版本的 ib_umem_dmabuf 没有 pinned
 *             字段，不会替我们 unpin）。pin 住以后 exporter 不会再移动这块内存，move_notify 只告警。
 *   exporter 要支持 pin：NVIDIA 显存要用开源内核模块（专有模块 DMA_BUF_SUPPORTED=0）。
 * 检测方式用版本号而不是 __has_include：函数声明在 5.15/6.8 的同一个头文件里都有，
 * __has_include 无法区分「只是声明存在」和「有这个函数」。
 */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 2, 0)
#define YUANRDMA_HAVE_UMEM_DMABUF_PINNED 1
#elif LINUX_VERSION_CODE >= KERNEL_VERSION(5, 12, 0) && IS_ENABLED(CONFIG_INFINIBAND_USER_MEM) && \
	IS_ENABLED(CONFIG_DMA_SHARED_BUFFER)
#define YUANRDMA_HAVE_UMEM_DMABUF_COMPAT 1
#include <linux/dma-buf.h>
#include <linux/dma-resv.h>
#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 16, 0)
MODULE_IMPORT_NS(DMA_BUF);
#endif

static void yuanrdma_dmabuf_move_notify(struct dma_buf_attachment *attach)
{
	struct ib_umem_dmabuf *umem_dmabuf = attach->importer_priv;

	/* 已 pin 的 attachment exporter 不该再要求移动；收到了只能告警（MTT 仍指向原地址） */
	ibdev_warn_ratelimited(umem_dmabuf->umem.ibdev,
			       "dma-buf move_notify on a pinned MR, ignored\n");
}

static struct dma_buf_attach_ops yuanrdma_dmabuf_attach_pinned_ops = {
	.allow_peer2peer = true,
	.move_notify = yuanrdma_dmabuf_move_notify,
};

/* 与 6.2 的 ib_umem_dmabuf_get_pinned() 同一顺序 */
static struct ib_umem_dmabuf *yuanrdma_umem_dmabuf_get_pinned(struct ib_device *device,
								unsigned long offset, size_t size,
								int fd, int access)
{
	struct ib_umem_dmabuf *umem_dmabuf;
	struct dma_buf *dmabuf;
	int err;

	umem_dmabuf = ib_umem_dmabuf_get(device, offset, size, fd, access,
					 &yuanrdma_dmabuf_attach_pinned_ops);
	if (IS_ERR(umem_dmabuf))
		return umem_dmabuf;

	dmabuf = umem_dmabuf->attach->dmabuf;
	dma_resv_lock(dmabuf->resv, NULL);
	err = dma_buf_pin(umem_dmabuf->attach);
	if (err)
		goto err_release;
	err = ib_umem_dmabuf_map_pages(umem_dmabuf);
	if (err)
		goto err_unpin;
	dma_resv_unlock(dmabuf->resv);
	return umem_dmabuf;

err_unpin:
	dma_buf_unpin(umem_dmabuf->attach);
err_release:
	dma_resv_unlock(dmabuf->resv);
	ib_umem_release(&umem_dmabuf->umem);
	return ERR_PTR(err);
}

static void yuanrdma_umem_dmabuf_release_pinned(struct ib_umem_dmabuf *umem_dmabuf)
{
	struct dma_buf *dmabuf = umem_dmabuf->attach->dmabuf;

	dma_resv_lock(dmabuf->resv, NULL);
	ib_umem_dmabuf_unmap_pages(umem_dmabuf);
	dma_buf_unpin(umem_dmabuf->attach);
	dma_resv_unlock(dmabuf->resv);
	ib_umem_release(&umem_dmabuf->umem);	/* is_dmabuf：detach + dma_buf_put + kfree */
}
#endif

/*
 * 释放一条 umem：dma-buf MR 在 6.2+ 走 ib_umem_dmabuf_release()（会 unpin + unmap），
 * 5.12～6.1 走上面的 yuanrdma_umem_dmabuf_release_pinned()（先 unmap + unpin 再 ib_umem_release）；
 * 普通锁页 MR 走 ib_umem_release()。
 * 不能在旧内核上直接调 ib_umem_dmabuf_release()：它没有单独导出，modpost 会报「undefined!」。
 */
static inline void yuanrdma_umem_put(struct ib_umem *umem, struct ib_umem_dmabuf *umem_dmabuf)
{
#if defined(YUANRDMA_HAVE_UMEM_DMABUF_PINNED)
	if (umem_dmabuf) {
		ib_umem_dmabuf_release(umem_dmabuf);
		return;
	}
#elif defined(YUANRDMA_HAVE_UMEM_DMABUF_COMPAT)
	if (umem_dmabuf) {
		yuanrdma_umem_dmabuf_release_pinned(umem_dmabuf);
		return;
	}
#endif
	ib_umem_release(umem);
}

#include "yuanrdma_driver.h"
#include "yuanrdma_abi_defs.h"

/* SQ doorbell record（yuanrdma_hw.h「SQ doorbell record」）：镜像支持（CAPS2）且 provider 认识
 * sq_dbr_offset 时默认打开；置 0 则新建的 QP 一律不分配 record 页、不置 QPC dw13（provider 照旧每次敲门铃），
 * 用于上板 A/B。只影响之后创建的 QP。 */
static bool sq_dbr = true;
module_param(sq_dbr, bool, 0644);
MODULE_PARM_DESC(sq_dbr, "SQ doorbell record：硬件忙时 provider 不敲门铃（镜像支持时默认开，0 关）");

/* ---------------------------------------------------------------- 查询 */
static int yuanrdma_query_device(struct ib_device *ibdev, struct ib_device_attr *attributes,
				 struct ib_udata *udata)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibdev);

	if (udata->inlen || udata->outlen)
		return -EINVAL;
	memset(attributes, 0, sizeof(*attributes));
	attributes->fw_ver = yuanrdma_read(dev, YNRDMA_REG_VERSION);
	attributes->sys_image_guid = ibdev->node_guid;
	attributes->max_mr_size = (u64)YNRDMA_MAX_MTT << YNRDMA_PAGE_SHIFT;
	attributes->page_size_cap = SZ_4K;
	attributes->vendor_id = YNRDMA_PCI_VENDOR_ID;
	attributes->vendor_part_id = dev->pdev->device;
	attributes->hw_ver = dev->pdev->revision;
	attributes->max_qp = dev->max_qp;	/* 镜像的 QP 数（REG_CAPS[7:0]） */
	attributes->max_qp_wr = min(YUANRDMA_MAX_SQ_DEPTH, YUANRDMA_MAX_RQ_DEPTH) - 1;
	attributes->max_send_sge = YUANRDMA_GSI_MAX_SGE;	/* 用户态 QP 只给 1，内核 QP1 要 2（见 create_qp） */
	attributes->max_recv_sge = YUANRDMA_GSI_MAX_SGE;
	attributes->max_sge_rd = 1;
	attributes->max_cq = YNRDMA_MAX_CQ;
	attributes->max_cqe = YUANRDMA_MAX_CQ_DEPTH - 1;
	attributes->max_mr = YNRDMA_MAX_MR;
	attributes->max_pd = 65535;
	attributes->max_qp_rd_atom = 8;		/* 应答方最多 8 个在途 READ（roce_resp RDH_N = 8） */
	attributes->max_qp_init_rd_atom = 16;	/* 请求方最多 16 个在途 READ（QPC max_rd 4 bit） */
	attributes->max_res_rd_atom = 8 * dev->max_qp;
	attributes->atomic_cap = IB_ATOMIC_NONE;
	attributes->local_ca_ack_delay = 16;
	attributes->max_pkeys = 1;
	/*
	 * device_cap_flags：只声明**在代码里找得到落点**的项。这一位是 ULP 用来区分
	 * 「不支持」与「驱动忘了填」的唯一依据（NCCL、rdma_cm 与各家 perftest 都读它），
	 * 恒 0 会让它们全部走最保守的路径，`ibv_devinfo -v` 也看不出设备能做什么。
	 *
	 * 声明：
	 *   CURR_QP_STATE_MOD —— modify_qp 读 IB_QP_CUR_STATE（下面 mask 里的 cur_qp_state），
	 *     以调用方给的当前状态做状态转换校验，而不是一律假定 qp->state。
	 *   RC_RNR_NAK_GEN —— 响应侧硬件真的会生成 RNR NAK：RQ 空时回 AETH_RNR_NAK 并把
	 *     QPC 的 min_rnr_timer 编进 syndrome（roce_resp 的 ACK 分支）；请求侧按
	 *     rnr_retry / min_rnr_timer 起 RNR 定时器重发（roce_req）。两侧都在，不是空声明。
	 *
	 * 不声明（每条都能指出缺什么）：
	 *   RESIZE_MAX_WR —— 队列深度是 create_qp 时协商后回填的，没有 resize 通路。
	 *   BAD_PKEY_CNTR / BAD_QKEY_CNTR —— port_attr 的 bad_pkey_cntr / qkey_viol_cntr 恒 0，
	 *     硬件不做 P_Key / Q_Key 校验，没有计数器可报。
	 *   UD_AV_PORT_ENFORCE —— 只有 1 个端口，这道闸门没有可判的内容。
	 *   N_NOTIFY_CQ —— 「攒够 N 个完成再通知」（req_ncomp_notif）没有实现。单次通知
	 *     （req_notify_cq）由 yuanrdma_cq_event.c 软件监视 owner 位提供，不依赖这一位。
	 *   SHUTDOWN_PORT / MEM_MGT_EXTENSIONS —— 无对应实现（无 SHUTDOWN 端口操作、无 MW/FRMR）。
	 */
	attributes->device_cap_flags = IB_DEVICE_CURR_QP_STATE_MOD | IB_DEVICE_RC_RNR_NAK_GEN;
	return 0;
}

static int yuanrdma_query_port(struct ib_device *ibdev, u32 port, struct ib_port_attr *attributes)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibdev);
	bool link_up = yuanrdma_read(dev, YNRDMA_REG_STATUS) & 1;

	/* 核心已清零 attributes */
	attributes->state = link_up ? IB_PORT_ACTIVE : IB_PORT_DOWN;
	attributes->phys_state = link_up ? IB_PORT_PHYS_STATE_LINK_UP : IB_PORT_PHYS_STATE_DISABLED;
	attributes->max_mtu = IB_MTU_4096;
	attributes->active_mtu = iboe_get_mtu(dev->netdev->mtu);
	attributes->gid_tbl_len = 16;
	attributes->pkey_tbl_len = 1;
	/*
	 * IB_PORT_CM_SUP：端口支持 RDMA CM。上报它，rdma_cm 客户端才会在本端口上建连。
	 *
	 * CM 需要三条链路，现在都在：
	 *   1) QP1 的 CM MAD 收发：软件 GSI（yuanrdma_gsi.c），整帧经 eth0 收发、交付 40 B GRH；
	 *   2) comp channel：uverbs_cmd_mask 开放 CREATE_COMP_CHANNEL / REQ_NOTIFY_CQ
	 *      （librdmacm 的 ucma_create_cqs() 无条件建 comp channel，rping/ucmatose/rdma_server 都走它）；
	 *   3) 完成事件：硬件 CQ 不产生 MSI，由 yuanrdma_cq_event.c 在 arm 后用 hrtimer 监视
	 *      下一格 CQE 的 owner 位，翻转即调 comp_handler。事件延迟约一个轮询周期（默认 20 µs）。
	 */
	attributes->port_cap_flags = IB_PORT_CM_SUP;
	attributes->max_msg_sz = 0x80000000;
	attributes->bad_pkey_cntr = 0;
	attributes->qkey_viol_cntr = 0;
	attributes->lid = 0;
	attributes->sm_lid = 0;
	attributes->active_width = IB_WIDTH_4X;
	attributes->active_speed = IB_SPEED_NDR;	/* 400GbE 链路（引擎 v1 吞吐约 100 Gb/s） */
	return 0;
}

static int yuanrdma_get_port_immutable(struct ib_device *ibdev, u32 port, struct ib_port_immutable *immutable)
{
	immutable->pkey_tbl_len = 1;
	immutable->gid_tbl_len = 16;
	/* 同时声明 v1 和 v2，GID 索引与 ConnectX 习惯一致（IPv4 的 v2 在 index 3）；引擎只收发 v2 */
	immutable->core_cap_flags = RDMA_CORE_PORT_IBA_ROCE | RDMA_CORE_PORT_IBA_ROCE_UDP_ENCAP;
	immutable->max_mad_size = IB_MGMT_MAD_SIZE;
	return 0;
}

static int yuanrdma_query_pkey(struct ib_device *ibdev, u32 port, u16 index, u16 *pkey)
{
	if (index > 0)
		return -EINVAL;
	*pkey = 0xffff;
	return 0;
}

static enum rdma_link_layer yuanrdma_get_link_layer(struct ib_device *ibdev, u32 port)
{
	return IB_LINK_LAYER_ETHERNET;
}

/* 本端 IPv4 写进引擎（引擎按目的 IP 过滤收包），只支持一个 IPv4 地址。
 * 软件 GSI 的收包挂钩也按这个地址过滤，所以同时记在 dev->ipv4。 */
static int yuanrdma_add_gid(const struct ib_gid_attr *attr, void **context)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(attr->device);
	const u8 *raw = attr->gid.raw;

	if (attr->gid_type == IB_GID_TYPE_ROCE_UDP_ENCAP && ipv6_addr_v4mapped((struct in6_addr *)raw)) {
		yuanrdma_write(dev, YNRDMA_REG_IPV4, raw[12] | (raw[13] << 8) | (raw[14] << 16) | ((u32)raw[15] << 24));
		dev->ipv4 = get_unaligned_be32(&raw[12]);
	}
	return 0;
}

static int yuanrdma_del_gid(const struct ib_gid_attr *attr, void **context)
{
	return 0;
}

/* ---------------------------------------------------------------- ucontext / mmap */
static struct rdma_user_mmap_entry *yuanrdma_insert_mmap(struct yuanrdma_ucontext *context, bool is_doorbell,
							 struct yuanrdma_ring *ring, size_t length)
{
	struct yuanrdma_mmap_entry *entry = kzalloc(sizeof(*entry), GFP_KERNEL);

	if (!entry)
		return NULL;
	entry->is_doorbell = is_doorbell;
	entry->ring = ring;
	if (rdma_user_mmap_entry_insert(&context->ibucontext, &entry->rdma_entry, length)) {
		kfree(entry);
		return NULL;
	}
	return &entry->rdma_entry;
}

static int yuanrdma_alloc_ucontext(struct ib_ucontext *ibcontext, struct ib_udata *udata)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibcontext->device);
	struct yuanrdma_ucontext *context = to_yuanrdma_ucontext(ibcontext);
	struct yuanrdma_alloc_ucontext_resp response = {};
	int ret;

	mutex_init(&context->ring_lock);
	INIT_LIST_HEAD(&context->rings);
	context->doorbell_entry = yuanrdma_insert_mmap(context, true, NULL, PAGE_SIZE);
	if (!context->doorbell_entry)
		return -ENOMEM;
	response.doorbell_mmap_key = rdma_user_mmap_get_offset(context->doorbell_entry);
	response.max_qp = dev->max_qp;
	response.max_cq = YNRDMA_MAX_CQ;
	ret = ib_copy_to_udata(udata, &response, min(udata->outlen, sizeof(response)));
	if (ret)
		rdma_user_mmap_entry_remove(context->doorbell_entry);
	return ret;
}

static void yuanrdma_dealloc_ucontext(struct ib_ucontext *ibcontext)
{
	struct yuanrdma_ucontext *context = to_yuanrdma_ucontext(ibcontext);
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibcontext->device);
	struct yuanrdma_ring *ring, *next;

	rdma_user_mmap_entry_remove(context->doorbell_entry);
	list_for_each_entry_safe(ring, next, &context->rings, node) {
		dma_free_coherent(&dev->pdev->dev, ring->size, ring->cpu_address, ring->dma_address);
		kfree(ring);
	}
}

static int yuanrdma_mmap(struct ib_ucontext *ibcontext, struct vm_area_struct *vma)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibcontext->device);
	struct rdma_user_mmap_entry *rdma_entry;
	struct yuanrdma_mmap_entry *entry;
	int ret;

	rdma_entry = rdma_user_mmap_entry_get(ibcontext, vma);
	if (!rdma_entry)
		return -EINVAL;
	entry = container_of(rdma_entry, struct yuanrdma_mmap_entry, rdma_entry);
	if (entry->is_doorbell) {
		ret = rdma_user_mmap_io(ibcontext, vma, PHYS_PFN(dev->doorbell_phys), PAGE_SIZE,
					pgprot_noncached(vma->vm_page_prot), rdma_entry);
	} else {
		vma->vm_pgoff = 0;
		ret = dma_mmap_coherent(&dev->pdev->dev, vma, entry->ring->cpu_address,
					entry->ring->dma_address, entry->ring->size);
	}
	rdma_user_mmap_entry_put(rdma_entry);
	return ret;
}

static void yuanrdma_mmap_free(struct rdma_user_mmap_entry *rdma_entry)
{
	kfree(container_of(rdma_entry, struct yuanrdma_mmap_entry, rdma_entry));
}

/* 物理连续环；挂在 ucontext 上，ucontext 释放时一起释放 */
static struct yuanrdma_ring *yuanrdma_alloc_ring(struct yuanrdma_dev *dev, struct yuanrdma_ucontext *context,
						 size_t size)
{
	struct yuanrdma_ring *ring = kzalloc(sizeof(*ring), GFP_KERNEL);

	if (!ring)
		return NULL;
	ring->size = PAGE_ALIGN(size);
	ring->cpu_address = dma_alloc_coherent(&dev->pdev->dev, ring->size, &ring->dma_address, GFP_KERNEL);
	if (!ring->cpu_address) {
		kfree(ring);
		return NULL;
	}
	ring->mmap_entry = yuanrdma_insert_mmap(context, false, ring, ring->size);
	if (!ring->mmap_entry) {
		dma_free_coherent(&dev->pdev->dev, ring->size, ring->cpu_address, ring->dma_address);
		kfree(ring);
		return NULL;
	}
	mutex_lock(&context->ring_lock);
	list_add(&ring->node, &context->rings);
	mutex_unlock(&context->ring_lock);
	return ring;
}

static void yuanrdma_release_ring(struct yuanrdma_ring *ring)
{
	if (ring && ring->mmap_entry) {
		rdma_user_mmap_entry_remove(ring->mmap_entry);	/* 不再允许新 mmap；内存在 ucontext 释放时回收 */
		ring->mmap_entry = NULL;
	}
}

static int yuanrdma_alloc_index(struct yuanrdma_dev *dev, unsigned long *bitmap, unsigned int size)
{
	unsigned int index;

	spin_lock(&dev->alloc_lock);
	index = find_first_zero_bit(bitmap, size);
	if (index < size)
		set_bit(index, bitmap);
	spin_unlock(&dev->alloc_lock);
	return index < size ? (int)index : -ENOSPC;
}

static void yuanrdma_free_index(struct yuanrdma_dev *dev, unsigned long *bitmap, unsigned int index)
{
	spin_lock(&dev->alloc_lock);
	clear_bit(index, bitmap);
	spin_unlock(&dev->alloc_lock);
}
/* ---------------------------------------------------------------- PD */
static int yuanrdma_alloc_pd(struct ib_pd *ibpd, struct ib_udata *udata)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibpd->device);
	int number = yuanrdma_alloc_index(dev, dev->pd_used, 65536);

	if (number < 0)
		return number;
	to_yuanrdma_pd(ibpd)->pd_number = number;
	return 0;
}

static int yuanrdma_dealloc_pd(struct ib_pd *ibpd, struct ib_udata *udata)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibpd->device);

	yuanrdma_free_index(dev, dev->pd_used, to_yuanrdma_pd(ibpd)->pd_number);
	return 0;
}

/* ---------------------------------------------------------------- MR */
static int yuanrdma_alloc_mtt(struct yuanrdma_dev *dev, u32 count)
{
	unsigned int groups = DIV_ROUND_UP(count, YUANRDMA_MTT_GROUP);
	unsigned int total = YNRDMA_MAX_MTT / YUANRDMA_MTT_GROUP;
	unsigned long first;

	spin_lock(&dev->alloc_lock);
	first = bitmap_find_next_zero_area(dev->mtt_used, total, 0, groups, 0);
	if (first < total)
		bitmap_set(dev->mtt_used, first, groups);
	spin_unlock(&dev->alloc_lock);
	return first < total ? (int)(first * YUANRDMA_MTT_GROUP) : -ENOSPC;
}

static void yuanrdma_free_mtt(struct yuanrdma_dev *dev, u32 base, u32 count)
{
	spin_lock(&dev->alloc_lock);
	bitmap_clear(dev->mtt_used, base / YUANRDMA_MTT_GROUP, DIV_ROUND_UP(count, YUANRDMA_MTT_GROUP));
	spin_unlock(&dev->alloc_lock);
}

static u32 yuanrdma_access_bits(int access_flags)
{
	u32 bits = 0;

	if (access_flags & IB_ACCESS_LOCAL_WRITE)
		bits |= YNRDMA_ACC_LOCAL_WRITE;
	if (access_flags & IB_ACCESS_REMOTE_WRITE)
		bits |= YNRDMA_ACC_REMOTE_WRITE;
	if (access_flags & IB_ACCESS_REMOTE_READ)
		bits |= YNRDMA_ACC_REMOTE_READ;
	if (access_flags & IB_ACCESS_REMOTE_ATOMIC)
		bits |= YNRDMA_ACC_REMOTE_ATOMIC;
	return bits;
}

/* reg_user_mr / reg_user_mr_dmabuf 共同接受的 access 标志 */
static bool yuanrdma_access_supported(int access_flags)
{
	return !(access_flags & ~(IB_ACCESS_LOCAL_WRITE | IB_ACCESS_REMOTE_WRITE |
				  IB_ACCESS_REMOTE_READ | IB_ACCESS_RELAXED_ORDERING));
}

/*
 * 单个 4 KB 块 DMA 地址的可用性判定。
 *
 *   - 地址为 0：sg 项没拿到有效总线地址 —— nvidia-peermem 没加载、BAR/peer 窗口没打通、
 *     或 dma-buf 没 pin/map 成功时的典型表现。MTT 里写 0 不会在注册期报错，
 *     数据面会把读写静默发到物理地址 0，事后极难定位。
 *   - 低 12 位非 0：硬件 MTT 项只存 4 KB 页首地址，非对齐会指向错误的页。
 *   - 不小于 2^52：硬件 MTT 项只存 PA[51:12]（CAPS2[9] MTT40），写进去会被整组拒绝。probe 已把 DMA mask
 *     设成 52 位，正常走不到这里；GPU 显存（peermem / dma-buf）的 P2P 地址同样受 mask 约束。
 *
 * 纯函数、无副作用、不依赖 umem，按下面的标记可整段抽出来单独测试。
 */
/* YNRDMA_DMA_CHECK_BEGIN */
static int yuanrdma_check_dma_addr(u64 dma)
{
	if (!dma)
		return -EFAULT;
	if (dma & (SZ_4K - 1))
		return -EINVAL;
	if (dma >> YNRDMA_MTT_PA_BITS)		/* MTT40：硬件只存 PA[51:12]（probe 已把 DMA mask 设成 52 位，这里兜底） */
		return -ERANGE;
	return 0;
}
/* YNRDMA_DMA_CHECK_END */

/*
 * 注册前逐 4 KB 块校验 umem 的 DMA 地址。
 *
 * 调用点只有一个：yuanrdma_register_umem() 的入口。普通 reg_user_mr（ib_umem_get，
 * 含 nvidia-peermem 接管的 GPU 显存）与 reg_user_mr_dmabuf（ib_umem_dmabuf_get_pinned）
 * 最终都汇到那里，新增第三条注册路径也不会漏。此前只有 dmabuf 那条路有这套校验，
 * 而 peermem 走的恰恰是普通 reg_user_mr —— 正是盲区。
 *
 * rdma_umem_for_each_dma_block() 给出的地址已经按 pgsz 掩过码，pgsz=4 KB 时
 * 「非 4 KB 对齐」这一条不会触发，它是防以后把 pgsz 改小的契约检查；
 * 现场真正会命中的是「地址为 0」。
 *
 * 失败打一条 ratelimited 日志：注册失败通常跟着应用层循环重试，普通 dev_err 会刷屏。
 * src 是注册来源（普通路径的用户态地址 / dma-buf 偏移），只出现在日志里。
 */
static int yuanrdma_check_dma_blocks(struct yuanrdma_dev *dev, struct ib_umem *umem,
				     bool is_dmabuf, u64 src, u64 virtual_address)
{
	struct ib_block_iter block;
	size_t total = ib_umem_num_dma_blocks(umem, SZ_4K);
	size_t i = 0;

	rdma_umem_for_each_dma_block(umem, &block, SZ_4K) {
		u64 dma = rdma_block_iter_dma_address(&block);
		int ret = yuanrdma_check_dma_addr(dma);

		if (ret) {
			dev_err_ratelimited(&dev->pdev->dev,
					    "%s MR 第 %zu/%zu 个 4 KB 块 DMA 地址 %#llx 不可用"
					    "（src %#llx va %#llx len %#zx）：%s\n",
					    is_dmabuf ? "dmabuf" : "user", i, total,
					    dma, src, virtual_address, umem->length,
					    ret == -EFAULT ?
					    "地址为 0，nvidia-peermem 未加载或 BAR/peer 窗口未打通？" :
					    ret == -ERANGE ?
					    "不小于 2^52，硬件 MTT 只存 PA[51:12]" :
					    "不是 4 KB 页首地址，硬件 MTT 表达不了");
			return ret;
		}
		i++;
	}
	if (!i) {
		dev_err_ratelimited(&dev->pdev->dev,
				    "%s MR（src %#llx va %#llx len %#zx）一个 4 KB DMA 块都没有，"
				    "拒绝注册：MPT 长度非 0 而 MTT 为空，数据面会读到垃圾地址\n",
				    is_dmabuf ? "dmabuf" : "user", src, virtual_address,
				    umem->length);
		return -EINVAL;
	}
	return 0;
}

/*
 * 把 umem 的 DMA 页写成 MTT，返回错误码。
 *
 * 两条注册路径（锁页 ib_umem_get / dma-buf ib_umem_dmabuf_get_pinned）共用：
 *   - 页大小固定 4 KB（硬件 MTT 项 = 4 KB 页首地址，低 12 位必须为 0）；
 *   - 每 8 项凑一条 TBL_MTT 命令（YUANRDMA_MTT_GROUP），最后不满 8 项补 0 再写；
 *   - 写表失败立即返回，调用方按自己的顺序回滚。
 *
 * 地址可用性（非 0、4 KB 对齐）不在这里判：注册入口统一走
 * yuanrdma_check_dma_blocks()，本函数只负责「怎么遍历、怎么分批写」。
 */
static int yuanrdma_write_mtt(struct yuanrdma_dev *dev, struct ib_umem *umem, u32 mtt_base)
{
	struct ib_block_iter block;
	u64 entries[YUANRDMA_MTT_GROUP];
	u32 filled = 0, written = 0;
	int ret;

	rdma_umem_for_each_dma_block(umem, &block, SZ_4K) {
		entries[filled++] = rdma_block_iter_dma_address(&block);
		if (filled == YUANRDMA_MTT_GROUP) {
			ret = yuanrdma_write_table(dev, YNRDMA_CMD_TBL_MTT, mtt_base + written,
						   entries, sizeof(entries));
			if (ret)
				return ret;
			written += filled;
			filled = 0;
		}
	}
	if (filled) {
		memset(&entries[filled], 0, (YUANRDMA_MTT_GROUP - filled) * sizeof(u64));
		ret = yuanrdma_write_table(dev, YNRDMA_CMD_TBL_MTT, mtt_base + written,
					   entries, sizeof(entries));
		if (ret)
			return ret;
	}
	return 0;
}

/*
 * 两条注册路径的公共后半段：校验 DMA 地址、分配 MTT 区与 MR 索引、写 MTT、写 MPT。
 * src 是注册来源（普通路径的用户态地址 / dma-buf 偏移），只用于失败日志。
 * umem 的所有权在这里转移（成功或失败都由本函数或调用方的回滚释放）。
 */
static struct ib_mr *yuanrdma_register_umem(struct ib_pd *ibpd, struct ib_umem *umem,
					    struct ib_umem_dmabuf *umem_dmabuf,
					    u64 src, u64 length, u64 virtual_address,
					    int access_flags)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibpd->device);
	struct yuanrdma_mr *mr;
	struct ynrdma_mpt mpt = {};
	int ret, index;

	if (!yuanrdma_access_supported(access_flags)) {
		ret = -EOPNOTSUPP;
		goto release_umem;
	}
	mr = kzalloc(sizeof(*mr), GFP_KERNEL);
	if (!mr) {
		ret = -ENOMEM;
		goto release_umem;
	}
	mr->umem = umem;
	mr->umem_dmabuf = umem_dmabuf;	/* 非 dmabuf 路径传 NULL */
	/* MTT 第 0 项 = 包含 virtual_address 的那一页（硬件按 (va & ~4K) 计算页号） */
	umem->iova = virtual_address;
	mr->mtt_count = ib_umem_num_dma_blocks(umem, SZ_4K);
	if (mr->mtt_count > YNRDMA_MAX_MTT) {
		ret = -E2BIG;
		goto free_mr;
	}
	/* DMA 地址校验（非 0、4 KB 对齐）放在两处判断之后：
	 *   - 在 MTT 上限判断之后：超限的 MR（peermem 下 512 MB+ 很常见）直接报 -E2BIG，
	 *     不必先白走一遍整表——4 GB 是 100 万项，纯空转；
	 *   - 在 umem->iova = virtual_address 之后：ib_umem_num_dma_blocks() 的 total 才与
	 *     mr->mtt_count 同口径（此前 total 用的是覆盖前的 iova，dmabuf 路径会差 1）。
	 * 仍在 alloc_mtt/alloc_index 之前：失败不留半张表、不占硬件槽。
	 * 剩一次额外遍历（与 yuanrdma_write_mtt 各走一遍）；要省掉得把校验并进写表循环，
	 * 那是改公共路径，留待有实测需要时再做。 */
	ret = yuanrdma_check_dma_blocks(dev, umem, umem_dmabuf != NULL, src, virtual_address);
	if (ret)
		goto free_mr;
	ret = yuanrdma_alloc_mtt(dev, mr->mtt_count);
	if (ret < 0)
		goto free_mr;
	mr->mtt_base = ret;
	index = yuanrdma_alloc_index(dev, dev->mr_used, YNRDMA_MAX_MR);
	if (index < 0) {
		ret = index;
		goto free_mtt;
	}
	mr->mr_index = index;

	ret = yuanrdma_write_mtt(dev, umem, mr->mtt_base);
	if (ret)
		goto free_index;

	mr->ibmr.lkey = mr->ibmr.rkey = (get_random_u32() << 8) | mr->mr_index;
	mpt.dw0 = 1 | (yuanrdma_access_bits(access_flags) << 1) | (to_yuanrdma_pd(ibpd)->pd_number << 16);
	mpt.key = mr->ibmr.lkey;
	mpt.va = virtual_address;
	mpt.len = length;
	mpt.mtt_base = mr->mtt_base;
	ret = yuanrdma_write_table(dev, YNRDMA_CMD_TBL_MPT, mr->mr_index, &mpt, sizeof(mpt));
	if (ret)
		goto free_index;
	return &mr->ibmr;

free_index:
	yuanrdma_free_index(dev, dev->mr_used, mr->mr_index);
free_mtt:
	yuanrdma_free_mtt(dev, mr->mtt_base, mr->mtt_count);
free_mr:
	kfree(mr);
release_umem:
	yuanrdma_umem_put(umem, umem_dmabuf);
	return ERR_PTR(ret);
}

static struct ib_mr *yuanrdma_reg_user_mr(struct ib_pd *ibpd, u64 start, u64 length, u64 virtual_address,
					  int access_flags, struct ib_udata *udata)
{
	struct ib_umem *umem;

	if (!yuanrdma_access_supported(access_flags))
		return ERR_PTR(-EOPNOTSUPP);
	umem = ib_umem_get(ibpd->device, start, length, access_flags);
	if (IS_ERR(umem))
		return ERR_CAST(umem);
	return yuanrdma_register_umem(ibpd, umem, NULL, start, length, virtual_address, access_flags);
}

/*
 * dma-buf（GPUDirect RDMA）导入。
 *
 * 上板验证（2026-11-28，内核 5.15.0-204 + 本文件开头的兼容实现，Tesla T4 + NVIDIA 开源内核模块
 * 580.178.04，B0127 镜像）：perftest --use_cuda_dmabuf 的 write / send / read 两个方向都通，
 * NCCL（本端 GDRDMA、对端主机内存）all_reduce / sendrecv 数据校验 0 错。
 * NVIDIA 专有内核模块不支持导出 dma-buf（CU_DEVICE_ATTRIBUTE_DMA_BUF_SUPPORTED = 0），必须用开源模块。
 * 已知边界：
 *   1) exporter 拒绝 pin（如专有驱动）时 dma_buf_pin() / ib_umem_dmabuf_get() 返回错误，
 *      这里原样把它传上去，不伪造成功，不写 MPT/MTT。
 *   2) DMA 地址校验（非 0、4 KB 对齐）在 yuanrdma_register_umem() 入口做，
 *      与普通 reg_user_mr 共用同一份实现（yuanrdma_check_dma_blocks()），这里不再重复 ——
 *      两条注册路径都绕不过去。地址为 0 返回 -EFAULT（peermem/BAR 没通），
 *      未 4 KB 对齐返回 -EINVAL；宁可注册失败也不发出「DMA 写到错误物理地址」的 MPT。
 *   3) 页大小固定 4 KB；dma-buf 的 offset 必须与虚拟地址在 4 KB 内同余，否则 MTT 第 0 项
 *      对不上硬件算出的页号（硬件按 (va & ~0xfff) 索引）。
 *
 * 与 reg_user_mr 的唯一区别是 umem 的来源；后半段（MTT/MPT）共用 yuanrdma_register_umem()。
 */
#if defined(YUANRDMA_HAVE_UMEM_DMABUF_PINNED) || defined(YUANRDMA_HAVE_UMEM_DMABUF_COMPAT)
static struct ib_mr *yuanrdma_reg_user_mr_dmabuf(struct ib_pd *ibpd, u64 offset, u64 length,
						 u64 virtual_address, int fd, int access_flags,
						 struct ib_udata *udata)
{
	struct ib_umem_dmabuf *umem_dmabuf;

	if (!yuanrdma_access_supported(access_flags))
		return ERR_PTR(-EOPNOTSUPP);
	/* 非 4 KB 对齐的组合硬件表达不了（MTT 只索引 4 KB 页），在进内核 API 之前就拒掉 */
	if (offset_in_page(offset) != offset_in_page(virtual_address))
		return ERR_PTR(-EINVAL);

#ifdef YUANRDMA_HAVE_UMEM_DMABUF_PINNED
	umem_dmabuf = ib_umem_dmabuf_get_pinned(ibpd->device, offset, length, fd, access_flags);
#else
	umem_dmabuf = yuanrdma_umem_dmabuf_get_pinned(ibpd->device, offset, length, fd, access_flags);
#endif
	if (IS_ERR(umem_dmabuf))
		return ERR_CAST(umem_dmabuf);

	/* DMA 地址校验在 register_umem() 入口，与普通 reg_user_mr 共用 */
	return yuanrdma_register_umem(ibpd, &umem_dmabuf->umem, umem_dmabuf, offset, length,
				      virtual_address, access_flags);
}
#endif /* YUANRDMA_HAVE_UMEM_DMABUF_PINNED || YUANRDMA_HAVE_UMEM_DMABUF_COMPAT */

static int yuanrdma_dereg_mr(struct ib_mr *ibmr, struct ib_udata *udata)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibmr->device);
	struct yuanrdma_mr *mr = to_yuanrdma_mr(ibmr);
	struct ynrdma_mpt mpt = {};		/* valid = 0 */

	if (mr->dma_mr) {			/* get_dma_mr 的哑 MR，不碰硬件 */
		kfree(mr);
		return 0;
	}
	yuanrdma_write_table(dev, YNRDMA_CMD_TBL_MPT, mr->mr_index, &mpt, sizeof(mpt));
	yuanrdma_free_index(dev, dev->mr_used, mr->mr_index);
	yuanrdma_free_mtt(dev, mr->mtt_base, mr->mtt_count);
	yuanrdma_umem_put(mr->umem, mr->umem_dmabuf);
	kfree(mr);
	return 0;
}

/* ---------------------------------------------------------------- CQ */
static int yuanrdma_create_cq(struct ib_cq *ibcq, const struct ib_cq_init_attr *attr, struct ib_udata *udata)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibcq->device);
	struct yuanrdma_ucontext *context = rdma_udata_to_drv_context(udata, struct yuanrdma_ucontext, ibucontext);
	struct yuanrdma_cq *cq = to_yuanrdma_cq(ibcq);
	struct yuanrdma_create_cq_resp response = {};
	struct ynrdma_cqc cqc = {};
	struct yuanrdma_ring *ring;
	int index, ret;

	INIT_LIST_HEAD(&cq->arm_node);
	if (!udata)
		return yuanrdma_kernel_create_cq(cq, attr);	/* 内核 CQ（MAD 层 QP1）：纯软件，不占硬件槽 */
	if (attr->flags || attr->cqe < 1 || attr->cqe >= YUANRDMA_MAX_CQ_DEPTH)
		return -EINVAL;
	cq->log2_depth = max(order_base_2(attr->cqe + 1), 4);
	index = yuanrdma_alloc_index(dev, dev->cq_used, YNRDMA_MAX_CQ);
	if (index < 0)
		return index;
	cq->cq_index = index;
	ring = yuanrdma_alloc_ring(dev, context, sizeof(struct ynrdma_cqe) << cq->log2_depth);
	if (!ring) {
		ret = -ENOMEM;
		goto free_index;
	}
	cqc.base_lo = lower_32_bits(ring->dma_address);
	cqc.base_hi = upper_32_bits(ring->dma_address);
	cqc.dw2 = 1 | (cq->log2_depth << 1);
	ret = yuanrdma_write_table(dev, YNRDMA_CMD_TBL_CQC, cq->cq_index, &cqc, sizeof(cqc));
	if (ret)
		goto free_ring;
	cq->ring = ring;
	ibcq->cqe = (1 << cq->log2_depth) - 1;
	response.ring_mmap_key = rdma_user_mmap_get_offset(ring->mmap_entry);
	response.cq_index = cq->cq_index;
	response.log2_depth = cq->log2_depth;
	ret = ib_copy_to_udata(udata, &response, min(udata->outlen, sizeof(response)));
	if (ret)
		goto free_ring;
	return 0;

free_ring:
	yuanrdma_release_ring(ring);
free_index:
	yuanrdma_free_index(dev, dev->cq_used, cq->cq_index);
	return ret;
}

static int yuanrdma_destroy_cq(struct ib_cq *ibcq, struct ib_udata *udata)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibcq->device);
	struct yuanrdma_cq *cq = to_yuanrdma_cq(ibcq);
	struct ynrdma_cqc cqc = {};		/* valid = 0 */

	if (cq->software) {
		yuanrdma_kernel_destroy_cq(cq);
		return 0;
	}
	yuanrdma_hw_cq_disarm(cq);		/* 先摘出轮询链表，再让硬件停写、释放环 */
	yuanrdma_write_table(dev, YNRDMA_CMD_TBL_CQC, cq->cq_index, &cqc, sizeof(cqc));
	yuanrdma_release_ring(cq->ring);
	yuanrdma_free_index(dev, dev->cq_used, cq->cq_index);
	return 0;
}
/* ---------------------------------------------------------------- QP */
static int yuanrdma_create_qp(struct ib_qp *ibqp, struct ib_qp_init_attr *init, struct ib_udata *udata)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibqp->device);
	struct yuanrdma_ucontext *context = rdma_udata_to_drv_context(udata, struct yuanrdma_ucontext, ibucontext);
	struct yuanrdma_qp *qp = to_yuanrdma_qp(ibqp);
	struct yuanrdma_create_qp_resp response = {};
	u32 sq_dbr_offset;
	int index, ret;

	/* 内核 QP1（MAD/CM 用）：软件 QP，不占硬件槽 */
	if (!udata) {
		if (init->qp_type != IB_QPT_GSI)
			return -EOPNOTSUPP;
		memset(&qp->context, 0, sizeof(qp->context));
		return yuanrdma_gsi_create_qp(qp, init);
	}
	/* UD：RC 与 UD 都支持，没有开关（2026-11-21 起）。
	 *   UD —— 软硬件契约：WQE opcode 5/6、dw9=remote_qpn、dw10=remote_qkey、
	 *         CQE dw4=src_qp、dw0[19]+dw5..dw7=IPv4 信息（provider 合成 GRH）。B6458/B6459 比特流已实测可用；
	 *         更老的比特流里 WQE 5/6 没有 case，会静默组出 RC 形态的包，
	 *         那种镜像上不要建 UD QP（见 yuanrdma_driver.h 顶部说明）。
	 *   两者都不支持 SRQ / create_flags。
	 */
	if (init->srq || init->create_flags)
		return -EOPNOTSUPP;
	if (init->qp_type != IB_QPT_RC && init->qp_type != IB_QPT_UD)
		return -EOPNOTSUPP;
	/*
	 * max_recv_sge：UD 与 RC 都只给 1。
	 * 任务书提到「UD 的 max_recv_sge 需要 2（payload + SGID）」，但 IB 语义里 UD 收到的
	 * GRH 是**拼在第一个 SGE 缓冲区的最前面**（RQ WQE 只有一片缓冲：provider 把 addr 后移 40 B
	 * 交给硬件写 payload，前 40 B 由 provider 按 CQE 的 IPv4 信息合成 GRH），
	 * 不是写进第二个 SGE。本卡 RQ WQE（yuanrdma_hw.h:238-243）也只有 addr/length/lkey 一组，
	 * 报 2 会让 provider 收 WR 时放行第二个 SGE，而硬件根本没地方写——静默丢数据。
	 * 所以这里对 UD 仍要求 <= 1，环大小检查不变。
	 */
	if (init->cap.max_send_sge > 1 || init->cap.max_recv_sge > 1 || init->cap.max_inline_data > 0 ||
	    init->cap.max_send_wr >= YUANRDMA_MAX_SQ_DEPTH || init->cap.max_recv_wr >= YUANRDMA_MAX_RQ_DEPTH)
		return -EINVAL;
	/* 环里留一个空槽区分满/空，所以深度要 > 请求的 WR 数（perftest 一次挂满 tx_depth 个） */
	qp->sq_log2_depth = max(order_base_2(init->cap.max_send_wr + 1), 2);
	qp->rq_log2_depth = max(order_base_2(init->cap.max_recv_wr + 1), 2);
	index = yuanrdma_alloc_index(dev, dev->qp_used, dev->max_qp);
	if (index < 0)
		return index;
	qp->qp_index = index;
	ibqp->qp_num = YNRDMA_QPN_BASE + qp->qp_index;

	/* SQ doorbell record：record 页紧跟 SQ 环、一起分配一起 mmap，偏移是硬件写死的公式
	 * YNRDMA_SQ_DBR_OFFSET（= max(环字节数, 4 KB)，所以环向上取整到 4 KB 后正好接上）。
	 * 只给认识 sq_dbr_offset 的 provider 开（udata->outlen 够长）：QPC 置了 dw13 后硬件会读 sq_dbr，
	 * 老 provider 不写它，读回的 0 会被当成 producer 比较，必须不开。 */
	sq_dbr_offset = 0;
	if (sq_dbr && (dev->caps2 & YNRDMA_CAPS2_SQ_DBR) &&
	    udata->outlen >= offsetofend(struct yuanrdma_create_qp_resp, sq_dbr_offset))
		sq_dbr_offset = YNRDMA_SQ_DBR_OFFSET(qp->sq_log2_depth);
	qp->sq_ring = yuanrdma_alloc_ring(dev, context,
					  sq_dbr_offset ? sq_dbr_offset + YNRDMA_SQ_DBR_PAGE
							: sizeof(struct ynrdma_sq_wqe) << qp->sq_log2_depth);
	qp->rq_ring = yuanrdma_alloc_ring(dev, context, sizeof(struct ynrdma_rq_wqe) << qp->rq_log2_depth);
	if (!qp->sq_ring || !qp->rq_ring) {
		ret = -ENOMEM;
		goto release;
	}
	/* 环的物理地址必须页对齐，record 页才在公式算出的位置；sq_dbr / sq_arm 初值 0 */
	if (sq_dbr_offset) {
		WARN_ON_ONCE(qp->sq_ring->dma_address & (YNRDMA_SQ_DBR_PAGE - 1));
		memset((u8 *)qp->sq_ring->cpu_address + sq_dbr_offset, 0, YNRDMA_SQ_DBR_PAGE);
	}
	memset(&qp->context, 0, sizeof(qp->context));
	qp->qp_type = init->qp_type;
	/* QPC dw0 的 CQ 位段：send_cq [15:6]、recv_cq [25:16]，各 10 bit。
	 * yuanrdma_alloc_index(..., YNRDMA_MAX_CQ) 分配出的 cq_index 天然落在
	 * 0..YNRDMA_MAX_CQ-1，稳稳落在 10 bit 位段内。位段宽度是 RTL 定的契约，改 CQ 数量必须
	 * 同时改 roce_pkg.sv 的 qpc_scq/qpc_rcq 与 ynrdma_qpc.dw0 注释。 */
	BUILD_BUG_ON(YNRDMA_MAX_CQ > 1024);	/* QPC dw0 的 scq/rcq 各 10 bit，超出即静默截断 */
	BUILD_BUG_ON(YNRDMA_MAX_CQ & (YNRDMA_MAX_CQ - 1));	/* 必须是 2 的幂（alloc 位图 + 位段） */
	/* dw0[29] = qp_type（1 = UD）。RTL 的 roce_req 用它校验「WQE opcode 是 UD」与
	 * 「QP 本身是 UD」是否一致；不写这一位时 RC QP 里混进 UD WQE 会直接发出 0x64。 */
	qp->context.dw0 = YNRDMA_QPS_RESET | (to_yuanrdma_cq(init->send_cq)->cq_index << 6) |
			  (to_yuanrdma_cq(init->recv_cq)->cq_index << 16) |
			  ((init->qp_type == IB_QPT_UD) ? (1u << 29) : 0u);
	qp->context.sq_base_lo = lower_32_bits(qp->sq_ring->dma_address);
	qp->context.sq_base_hi = upper_32_bits(qp->sq_ring->dma_address);
	qp->context.rq_base_lo = lower_32_bits(qp->rq_ring->dma_address);
	qp->context.rq_base_hi = upper_32_bits(qp->rq_ring->dma_address);
	qp->context.dw12 = qp->sq_log2_depth | (qp->rq_log2_depth << 4) |
			   (to_yuanrdma_pd(ibqp->pd)->pd_number << 16);
	qp->context.dw13 = sq_dbr_offset ? YNRDMA_QPC_SQ_DBR_EN : 0;
	ret = yuanrdma_write_table(dev, YNRDMA_CMD_TBL_QPC, qp->qp_index, &qp->context, sizeof(qp->context));
	if (ret)
		goto release;
	qp->state = IB_QPS_RESET;

	init->cap.max_send_wr = (1 << qp->sq_log2_depth) - 1;
	init->cap.max_recv_wr = (1 << qp->rq_log2_depth) - 1;
	init->cap.max_send_sge = 1;
	init->cap.max_recv_sge = 1;
	init->cap.max_inline_data = 0;
	response.sq_mmap_key = rdma_user_mmap_get_offset(qp->sq_ring->mmap_entry);
	response.rq_mmap_key = rdma_user_mmap_get_offset(qp->rq_ring->mmap_entry);
	response.qp_index = qp->qp_index;
	response.sq_log2_depth = qp->sq_log2_depth;
	response.rq_log2_depth = qp->rq_log2_depth;
	response.max_inline_data = 0;
	response.sq_dbr_offset = sq_dbr_offset;
	ret = ib_copy_to_udata(udata, &response, min(udata->outlen, sizeof(response)));
	if (ret)
		goto release;
	return 0;

release:
	yuanrdma_release_ring(qp->sq_ring);
	yuanrdma_release_ring(qp->rq_ring);
	yuanrdma_free_index(dev, dev->qp_used, qp->qp_index);
	return ret;
}

static u32 yuanrdma_state_code(enum ib_qp_state state)
{
	switch (state) {
	case IB_QPS_RESET: return YNRDMA_QPS_RESET;
	case IB_QPS_INIT:  return YNRDMA_QPS_INIT;
	case IB_QPS_RTR:   return YNRDMA_QPS_RTR;
	case IB_QPS_RTS:   return YNRDMA_QPS_RTS;
	default:           return YNRDMA_QPS_ERR;
	}
}

/*
 * UD 的目的 MAC 解析（阻塞，最长等 1 s 的 ARP）。
 *
 * RC 的 modify_qp(IB_QP_AV) 由 ib_core 在调驱动之前解析好 ah_attr.roce.dmac
 * （_ib_modify_qp → ib_resolve_eth_dmac），但那一步只对 connected QP 做
 * （is_qp_type_connected 不含 UD），uverbs 传下来的 UD AV 里 dmac 恒为 0。
 * 本卡 RTL 按 QPC 的 dst_mac 组以太网头，dmac 只能由驱动自己解析。
 * rdma_addr_find_l2_eth_by_grh 在 5.15 不导出，这里照它的写法直接用导出的 rdma_resolve_ip。
 */
struct yuanrdma_resolve_ctx {
	struct completion done;
	int status;
};

static void yuanrdma_resolve_done(int status, struct sockaddr *src_addr, struct rdma_dev_addr *addr,
				  void *context)
{
	struct yuanrdma_resolve_ctx *ctx = context;

	ctx->status = status;
	complete(&ctx->done);
}

static int yuanrdma_resolve_dmac(const struct ib_global_route *route, u8 *dmac)
{
	union {
		struct sockaddr_in v4;
		struct sockaddr_in6 v6;
	} src, dst;
	struct yuanrdma_resolve_ctx ctx;
	struct rdma_dev_addr dev_addr = {};
	int ret;

	rdma_gid2ip((struct sockaddr *)&src, &route->sgid_attr->gid);
	rdma_gid2ip((struct sockaddr *)&dst, &route->dgid);
	dev_addr.net = &init_net;
	dev_addr.sgid_attr = route->sgid_attr;
	init_completion(&ctx.done);
	ret = rdma_resolve_ip((struct sockaddr *)&src, (struct sockaddr *)&dst, &dev_addr, 1000,
			      yuanrdma_resolve_done, true, &ctx);
	if (ret)
		return ret;
	wait_for_completion(&ctx.done);
	if (ctx.status)
		return ctx.status;
	ether_addr_copy(dmac, dev_addr.dst_dev_addr);
	return 0;
}

static int yuanrdma_modify_qp(struct ib_qp *ibqp, struct ib_qp_attr *attr, int mask, struct ib_udata *udata)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibqp->device);
	struct yuanrdma_qp *qp = to_yuanrdma_qp(ibqp);
	struct ynrdma_qpc *context = &qp->context;
	enum ib_qp_state current_state = (mask & IB_QP_CUR_STATE) ? attr->cur_qp_state : qp->state;
	enum ib_qp_state new_state = (mask & IB_QP_STATE) ? attr->qp_state : current_state;
	u32 tos = (context->dw7 >> 16) & 0xff, ttl = context->dw7 >> 24;

	if (udata && udata->inlen)
		return -EOPNOTSUPP;
	if (qp->gsi)
		return yuanrdma_gsi_modify_qp(qp, attr, mask);
	/*
	 * UD 的 IB_QP_AV：驱动私有扩展，任何状态都接受（ib_core 的 qp_state_table 里 UD 没有 AV
	 * 这一项，所以这一位不交给 ib_modify_qp_is_ok 判）。
	 *
	 * 为什么需要：RTL 组 UD 帧的 Eth/IP 头取自 QPC（dst_mac_lo / dw4 / dst_ip / dw7 的 tos、ttl，
	 * roce_req 的 tx_job.dmac/dip），SQ WQE 里只有 remote_qpn 与 qkey。标准 UD 用法
	 * （rdma_cm 的 cma_ib_init_qp_attr、ud_pingpong、perftest）都不在 modify_qp 里带 AV，
	 * 目的地址只在每条 WR 的 AH 里——QPC 不写时帧发往 0.0.0.0 / 00:00:00:00:00:00、TTL 0。
	 * 直连 ConnectX 时对端照收（不按目的 IP/MAC 过滤），但它用接收到的目的 IP 0.0.0.0
	 * 查不到本端 GID，ibv_create_ah_from_wc 失败（udaddy 的 failed to create reply AH）。
	 * provider 在 post_send 发现 AH 与 QPC 当前目的地址不同、且 SQ 已排空时，用这条命令把 AH
	 * 写进 QPC（provider 的 ud_set_destination）。dmac 由下面的 yuanrdma_resolve_dmac 解析。
	 * IB_QP_PORT 一并放过：uverbs 的 modify_qp 在「带 AV、不是进 RTR」时会自动补上
	 * IB_QP_PORT（= AV 里的端口），而 UD 的 RTS→RTS 不允许 PORT，不放过就是 -EINVAL。
	 */
	if (!ib_modify_qp_is_ok(current_state, new_state, ibqp->qp_type,
				(ibqp->qp_type == IB_QPT_UD && (mask & IB_QP_AV)) ?
				(mask & ~(IB_QP_AV | IB_QP_PORT)) : mask))
		return -EINVAL;
	if (ibqp->qp_type == IB_QPT_UD && (mask & IB_QP_AV)) {
		const struct ib_global_route *route = rdma_ah_read_grh(&attr->ah_attr);
		int ret;

		if (!(rdma_ah_get_ah_flags(&attr->ah_attr) & IB_AH_GRH) || !route->sgid_attr)
			return -EINVAL;
		if (is_zero_ether_addr(attr->ah_attr.roce.dmac)) {
			ret = yuanrdma_resolve_dmac(route, attr->ah_attr.roce.dmac);
			if (ret) {
				dev_warn_ratelimited(&dev->pdev->dev, "UD QP %u：目的 %pI6 的 MAC 解析失败（%d）\n",
						     ibqp->qp_num, route->dgid.raw, ret);
				return ret;
			}
		}
	}

	/* QPC 的 pmtu 是 3 bit 的 IB 枚举，RTL 按 128 << code 换成 13 bit 字节数
	 * （roce_pkg.sv qpc_pmtu/pmtu_bytes）：code 6/7 会得到 0 字节、0 只有 128 字节，
	 * 都不是合法 path MTU，挡在这里。IB_MTU_4096 = 5 合法（需两端 netdev MTU >= 4192）。 */
	if ((mask & IB_QP_PATH_MTU) &&
	    (attr->path_mtu < IB_MTU_256 || attr->path_mtu > IB_MTU_4096))
		return -EINVAL;

	/*
	 * UD 到 RTR/RTS 却没带 IB_QP_PATH_MTU：按端口 active_mtu 兜底写 QPC。
	 *
	 * 为什么必须兜这一手（2026-11-18 B6502 实测）：
	 *   rc 路径的 modify_qp 一定带 IB_QP_AV|IB_QP_PATH_MTU，但 **UD 路径不带**——
	 *   perftest 的 perftest_resources.c:3555 只在 connection_type != UD 时才置
	 *   IBV_QP_PATH_MTU；rdma-core 的 ud_pingpong.c 压根不设。而 roce_req 的 UD 长度闸
	 *   （roce_req.sv:799 `wqe_length > pmtu_bytes(qpc_pmtu)`）读的就是 QPC 这一位段，
	 *   留 0 等于把 UD 单包上限钉死在 128 B：64/128 B 通、256 B 起全部
	 *   Local Length Error。用户看到的只是「UD 只能发 128 字节」，而根因在 QPC 没写。
	 *
	 * 选 active_mtu 而不是 max_mtu：active_mtu 来自 netdev MTU（yuanrdma_query_port
	 * 的 iboe_get_mtu），是这条链路真的能过的帧长；用 max_mtu(4096) 会在 netdev 只有
	 * 1500 时让 UD 发出 4 KB 单包，对端按 MTU 丢包——又是「看起来成功、对端收不到」。
	 * 显式给了 IB_QP_PATH_MTU 时一律以调用方为准（上面的合法性校验已挡住 6/7）。
	 */
	if (ibqp->qp_type == IB_QPT_UD &&
	    (new_state == IB_QPS_RTR || new_state == IB_QPS_RTS) &&
	    !(mask & IB_QP_PATH_MTU) && !(context->dw0 & (7u << 3))) {
		enum ib_mtu mtu = iboe_get_mtu(dev->netdev->mtu);

		if (mtu < IB_MTU_256 || mtu > IB_MTU_4096)
			mtu = IB_MTU_1024;	/* netdev 太小/异常时的保守兜底 */
		context->dw0 = (context->dw0 & ~(7u << 3)) | ((mtu & 7) << 3);
	}

	if (mask & IB_QP_ACCESS_FLAGS) {
		/* CQ 位段扩到 10 bit 后，remote_write/read/atomic 从 [18]/[19]/[20] 挪到 [26]/[27]/[28]
		 * （recv_cq 需要 [25:16] 这 10 位）。RTL 不读这三位——访问权限由 MPT 的
		 * YNRDMA_ACC_* 决定——但它们仍要与 ynrdma_qpc.dw0 的注释一致，
		 * 否则将来谁按位读 QPC 就会读到别人的字段。 */
		context->dw0 &= ~(7u << 26);
		if (attr->qp_access_flags & IB_ACCESS_REMOTE_WRITE)
			context->dw0 |= 1u << 26;
		if (attr->qp_access_flags & IB_ACCESS_REMOTE_READ)
			context->dw0 |= 1u << 27;
		if (attr->qp_access_flags & IB_ACCESS_REMOTE_ATOMIC)
			context->dw0 |= 1u << 28;
	}
	if (mask & IB_QP_PATH_MTU)
		context->dw0 = (context->dw0 & ~(7u << 3)) | ((attr->path_mtu & 7) << 3);
	/*
	 * dest_qpn 是**对端**的 QPN，只取 24 位，不按本卡的 QP 窗口判界：对端 QPN 由对端
	 * 自己分配（ConnectX-7 常见 0x100 以上的任意值），本卡窗口 [YNRDMA_QPN_BASE,
	 * YNRDMA_QPN_BASE + max_qp) 只约束本卡自己发出的 QPN。本机环回时目的 QP 由本驱动
	 * 分配，天然落在窗口内；与 mlx5 一致，modify_qp 不对 dest_qpn 做范围检查。
	 */
	if (mask & IB_QP_DEST_QPN)
		context->dest_qpn = attr->dest_qp_num & 0xffffff;
	/*
	 * UD 的 Q_Key 不落 QPC：契约规定它随每个 WQE 走（dw10），因为同一个 UD QP 允许
	 * 发往不同 Q_Key（AH 是 per-WR 的），写进 QPC 就把 per-WR 语义抹成 per-QP 了。
	 * 这里只接受 IB_QP_QKEY、不写 QPC：ib_modify_qp 到 UD 的 RTS 会带这个 mask，
	 * 拒绝它等于让 UD QP 永远起不来。发送用的值由 provider 在 post_send 里从 WR 取。
	 * 但值本身要留给 query_qp：udaddy 这类应用回包时用 ibv_query_qp(IBV_QP_QKEY) 取本端
	 * Q_Key 当作对端的 remote_qkey（create_reply_ah），不留就回 0，对端按 Q_Key 不符丢包。
	 */
	if (mask & IB_QP_QKEY)
		qp->attributes.qkey = attr->qkey;
	if (mask & IB_QP_RQ_PSN)
		context->rq_psn = attr->rq_psn & 0xffffff;
	if (mask & IB_QP_SQ_PSN)
		context->sq_psn = attr->sq_psn & 0xffffff;
	if (mask & IB_QP_AV) {
		const struct ib_global_route *route = rdma_ah_read_grh(&attr->ah_attr);
		const u8 *mac = attr->ah_attr.roce.dmac;
		const u8 *gid = route->dgid.raw;
		u32 flow_label = route->flow_label;

		if (!route->sgid_attr || route->sgid_attr->gid_type != IB_GID_TYPE_ROCE_UDP_ENCAP ||
		    !ipv6_addr_v4mapped((struct in6_addr *)gid))
			return -EOPNOTSUPP;		/* 只支持 RoCEv2 + IPv4（perftest 用 -x <v2 IPv4 GID 索引>） */
		context->dst_ip = gid[12] | (gid[13] << 8) | (gid[14] << 16) | ((u32)gid[15] << 24);
		context->dst_mac_lo = mac[0] | (mac[1] << 8) | (mac[2] << 16) | ((u32)mac[3] << 24);
		if (!flow_label)
			flow_label = rdma_calc_flow_label(ibqp->qp_num, context->dest_qpn);
		context->dw4 = mac[4] | (mac[5] << 8) |
			       ((u32)rdma_flow_label_to_udp_sport(flow_label) << 16);
		tos = route->traffic_class;
		ttl = route->hop_limit ? route->hop_limit : 64;
		if ((tos & 3) == 0)
			tos |= 2;			/* 数据包打 ECT(0) */
	}
	if (mask & IB_QP_TIMEOUT)
		context->dw7 = (context->dw7 & ~0x1fu) | (attr->timeout & 0x1f);
	if (mask & IB_QP_RETRY_CNT)
		context->dw7 = (context->dw7 & ~(7u << 5)) | ((attr->retry_cnt & 7) << 5);
	if (mask & IB_QP_RNR_RETRY)
		context->dw7 = (context->dw7 & ~(7u << 8)) | ((attr->rnr_retry & 7) << 8);
	if (mask & IB_QP_MIN_RNR_TIMER)
		context->dw7 = (context->dw7 & ~(0x1fu << 11)) | ((attr->min_rnr_timer & 0x1f) << 11);
	context->dw7 = (context->dw7 & 0xffff) | (tos << 16) | (ttl << 24);
	/* max_rd 字段 = 允许在途 READ 数 - 1 */
	if (mask & IB_QP_MAX_QP_RD_ATOMIC)
		context->dw12 = (context->dw12 & ~(0xfu << 8)) |
				((clamp_t(u32, attr->max_rd_atomic, 1, 16) - 1) << 8);
	/* 应答方 RDH 历史只有 8 条（roce_resp RDH_N = 8），max_dest 上限必须与它同源；
	 * 请求方在途数（max_rd_atomic）不受此限，仍是 16。 */
	if (mask & IB_QP_MAX_DEST_RD_ATOMIC)
		context->dw12 = (context->dw12 & ~(0xfu << 12)) |
				((clamp_t(u32, attr->max_dest_rd_atomic, 1, 8) - 1) << 12);
	context->dw0 = (context->dw0 & ~7u) | yuanrdma_state_code(new_state);

	if (yuanrdma_write_table(dev, YNRDMA_CMD_TBL_QPC, qp->qp_index, context, sizeof(*context)))
		return -EIO;
	qp->state = new_state;
	if (mask & IB_QP_AV)
		qp->attributes.ah_attr = attr->ah_attr;
	qp->attributes.path_mtu = (mask & IB_QP_PATH_MTU) ? attr->path_mtu : qp->attributes.path_mtu;
	qp->attributes.dest_qp_num = context->dest_qpn;
	qp->attributes.rq_psn = context->rq_psn;
	qp->attributes.sq_psn = context->sq_psn;
	qp->attributes.timeout = context->dw7 & 0x1f;
	qp->attributes.retry_cnt = (context->dw7 >> 5) & 7;
	qp->attributes.rnr_retry = (context->dw7 >> 8) & 7;
	qp->attributes.min_rnr_timer = (context->dw7 >> 11) & 0x1f;
	if (mask & IB_QP_ACCESS_FLAGS)
		qp->attributes.qp_access_flags = attr->qp_access_flags;
	if (mask & IB_QP_MAX_QP_RD_ATOMIC)
		qp->attributes.max_rd_atomic = attr->max_rd_atomic;
	if (mask & IB_QP_MAX_DEST_RD_ATOMIC)
		qp->attributes.max_dest_rd_atomic = clamp_t(u32, attr->max_dest_rd_atomic, 1, 8);
	/* 进 ERR：IB 规定未完成的 WQE 要以 FLUSH_ERR 完成。硬件不写冲刷 CQE，由 provider 在
	 * poll_cq 里补（qp->error，provider 在下发本命令前已置位）；这里负责「叫醒」——
	 * 已 arm 的 send/recv CQ 立即投递一次事件，否则阻塞在 ibv_get_cq_event 的线程
	 * （rping 的 cq_thread、librdmacm 的 rdma_get_*_comp）永远等不到冲刷完成。 */
	if (new_state == IB_QPS_ERR && current_state != IB_QPS_ERR) {
		yuanrdma_hw_cq_kick(to_yuanrdma_cq(ibqp->send_cq));
		if (ibqp->recv_cq && ibqp->recv_cq != ibqp->send_cq)
			yuanrdma_hw_cq_kick(to_yuanrdma_cq(ibqp->recv_cq));
	}
	return 0;
}

static int yuanrdma_query_qp(struct ib_qp *ibqp, struct ib_qp_attr *attr, int mask, struct ib_qp_init_attr *init)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibqp->device);
	struct yuanrdma_qp *qp = to_yuanrdma_qp(ibqp);
	struct ynrdma_qpc hardware;

	if (qp->gsi)
		return yuanrdma_gsi_query_qp(qp, attr, mask, init);
	*attr = qp->attributes;
	attr->qp_state = qp->state;
	/* 硬件出错时自己把 state 置 ERR */
	if (!yuanrdma_read_table(dev, YNRDMA_CMD_TBL_QPC, qp->qp_index, &hardware, sizeof(hardware)) &&
	    (hardware.dw0 & 7) == YNRDMA_QPS_ERR)
		attr->qp_state = qp->state = IB_QPS_ERR;
	attr->cur_qp_state = attr->qp_state;
	attr->cap.max_send_wr = (1 << qp->sq_log2_depth) - 1;
	attr->cap.max_recv_wr = (1 << qp->rq_log2_depth) - 1;
	attr->cap.max_send_sge = 1;
	attr->cap.max_recv_sge = 1;
	attr->cap.max_inline_data = 0;
	memset(init, 0, sizeof(*init));
	init->qp_type = qp->qp_type;
	init->send_cq = ibqp->send_cq;
	init->recv_cq = ibqp->recv_cq;
	init->cap = attr->cap;
	init->sq_sig_type = IB_SIGNAL_REQ_WR;
	return 0;
}

static int yuanrdma_destroy_qp(struct ib_qp *ibqp, struct ib_udata *udata)
{
	struct yuanrdma_dev *dev = to_yuanrdma_dev(ibqp->device);
	struct yuanrdma_qp *qp = to_yuanrdma_qp(ibqp);

	if (qp->gsi) {
		yuanrdma_gsi_destroy_qp(qp);
		return 0;
	}
	qp->context.dw0 = (qp->context.dw0 & ~7u) | YNRDMA_QPS_RESET;
	yuanrdma_write_table(dev, YNRDMA_CMD_TBL_QPC, qp->qp_index, &qp->context, sizeof(qp->context));
	yuanrdma_release_ring(qp->sq_ring);
	yuanrdma_release_ring(qp->rq_ring);
	yuanrdma_free_index(dev, dev->qp_used, qp->qp_index);
	return 0;
}

/* ---------------------------------------------------------------- ops */
const struct ib_device_ops yuanrdma_device_ops = {
	.owner = THIS_MODULE,
	.driver_id = RDMA_DRIVER_UNKNOWN,
	.uverbs_abi_ver = YUANRDMA_ABI_VERSION,

	.add_gid = yuanrdma_add_gid,
	.alloc_pd = yuanrdma_alloc_pd,
	.alloc_ucontext = yuanrdma_alloc_ucontext,
	.create_ah = yuanrdma_create_ah,
	.create_cq = yuanrdma_create_cq,
	.create_qp = yuanrdma_create_qp,
	.dealloc_pd = yuanrdma_dealloc_pd,
	.dealloc_ucontext = yuanrdma_dealloc_ucontext,
	.del_gid = yuanrdma_del_gid,
	.dereg_mr = yuanrdma_dereg_mr,
	.destroy_ah = yuanrdma_destroy_ah,
	.destroy_cq = yuanrdma_destroy_cq,
	.destroy_qp = yuanrdma_destroy_qp,
	.get_dma_mr = yuanrdma_get_dma_mr,
	.get_link_layer = yuanrdma_get_link_layer,
	.get_port_immutable = yuanrdma_get_port_immutable,
	.mmap = yuanrdma_mmap,
	.mmap_free = yuanrdma_mmap_free,
	.modify_qp = yuanrdma_modify_qp,
	.poll_cq = yuanrdma_poll_cq,
	.post_recv = yuanrdma_post_recv,
	.post_send = yuanrdma_post_send,
	.query_device = yuanrdma_query_device,
	.query_pkey = yuanrdma_query_pkey,
	.query_port = yuanrdma_query_port,
	.query_qp = yuanrdma_query_qp,
	.reg_user_mr = yuanrdma_reg_user_mr,
	/*
	 * dma-buf MR（GPUDirect）：6.2+ 用 ib_umem_dmabuf_get_pinned()，5.12～6.1 用本文件开头的
	 * 兼容实现（同样先 pin 再 map）。更老的内核不注册该 op，用户态 ibv_reg_dmabuf_mr 得到
	 * -EOPNOTSUPP，与「驱动没实现」同一个可见结果，insmod 也不会因缺符号失败。
	 */
#if defined(YUANRDMA_HAVE_UMEM_DMABUF_PINNED) || defined(YUANRDMA_HAVE_UMEM_DMABUF_COMPAT)
	.reg_user_mr_dmabuf = yuanrdma_reg_user_mr_dmabuf,
#endif
	.req_notify_cq = yuanrdma_req_notify_cq,

	INIT_RDMA_OBJ_SIZE(ib_ah, yuanrdma_ah, ibah),
	INIT_RDMA_OBJ_SIZE(ib_cq, yuanrdma_cq, ibcq),
	INIT_RDMA_OBJ_SIZE(ib_pd, yuanrdma_pd, ibpd),
	INIT_RDMA_OBJ_SIZE(ib_qp, yuanrdma_qp, ibqp),
	INIT_RDMA_OBJ_SIZE(ib_ucontext, yuanrdma_ucontext, ibucontext),
};
