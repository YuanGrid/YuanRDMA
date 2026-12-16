/* SPDX-License-Identifier: ((GPL-2.0 WITH Linux-syscall-note) OR BSD-2-Clause) */
/*
 * yuanrdma-abi.h - yuanrdma 内核驱动与 rdma-core provider 之间的 uverbs 私有数据。
 * 两边共用一份（provider 侧拷贝到 rdma-core 的 kernel-headers/rdma/yuanrdma-abi.h）。
 */
#ifndef YUANRDMA_ABI_USER_H
#define YUANRDMA_ABI_USER_H

#include <linux/types.h>

/* 2：CQE dw1 qp_idx 16 位、qp_table 按 max_qp 动态分配、只配 CAPS2[8] QP16 / [9] MTT40 的镜像。
 * 内核与 provider 必须配套：版本号不同时 libibverbs 不会把 provider 绑到设备上，不会按旧格式静默工作。 */
#define YUANRDMA_ABI_VERSION 2

/* alloc_ucontext 返回：doorbell 页（4 KB，非缓存映射）。
 * max_qp：镜像的 QP 数（REG_CAPS[7:0]），provider 按它开 qp_table、判 CQE 里的 qp_idx。 */
struct yuanrdma_alloc_ucontext_resp {
	__aligned_u64 doorbell_mmap_key;
	__u32 max_qp;
	__u32 max_cq;
};

/* create_cq 返回：CQ 环（物理连续，32 B/项） */
struct yuanrdma_create_cq_resp {
	__aligned_u64 ring_mmap_key;
	__u32 cq_index;
	__u32 log2_depth;
};

/* create_qp 返回：SQ 环（64 B/项）、RQ 环（32 B/项），物理连续。
 * sq_dbr_offset 非 0：SQ 的 mmap 区在环后多一页 SQ doorbell record（yuanrdma_hw.h「SQ doorbell record」），
 * 从 sq_mmap_key 映射起 sq_dbr_offset 字节处开始，整个映射长度 = sq_dbr_offset + YNRDMA_SQ_DBR_PAGE。
 * 为 0：没有 record（老镜像、内核关了、或 provider 的响应缓冲不含这个字段），照旧每次 post 敲门铃。
 * 内核按 udata->outlen 判断 provider 认不认识这个字段：老 provider 传的缓冲短，内核就不开这个功能。 */
struct yuanrdma_create_qp_resp {
	__aligned_u64 sq_mmap_key;
	__aligned_u64 rq_mmap_key;
	__u32 qp_index;
	__u32 sq_log2_depth;
	__u32 rq_log2_depth;
	__u32 max_inline_data;
	__u32 sq_dbr_offset;
	__u32 reserved;
};

#endif /* YUANRDMA_ABI_USER_H */
