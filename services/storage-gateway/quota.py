"""XFS project quotas on a project folder (roadmap 4.4), without xfs_quota.

A project's encrypted folder gets the XFS project id of its group (the group's gid) with the
inherit flag, so every file gocryptfs writes into it, from a session or from the gateway, counts
against one limit and a write past it fails with EDQUOT. The limit is set through quotactl_fd on the
folder itself: no block device in the container, and nothing parses xfs_quota's output.
"""

import ctypes
import fcntl
import os
import struct

# <linux/fs.h>: struct fsxattr is five u32 and 8 bytes of padding.
FS_IOC_FSGETXATTR = 0x801C581F
FS_IOC_FSSETXATTR = 0x401C5820
FSXATTR = struct.Struct("=IIIII8x")
FS_XFLAG_PROJINHERIT = 0x00000200

# <linux/dqblk_xfs.h> and <linux/quota.h>.
SYS_QUOTACTL_FD = 443  # same number on x86_64 and aarch64
PRJQUOTA = 2
Q_XGETQUOTA = (ord("X") << 8) + 3
Q_XSETQLIM = (ord("X") << 8) + 4
FS_DQUOT_VERSION = 1
FS_PROJ_QUOTA = 2
FS_DQ_BHARD = 1 << 3
BASIC_BLOCK = 512


class FsDiskQuota(ctypes.Structure):
    _fields_ = [
        ("d_version", ctypes.c_int8), ("d_flags", ctypes.c_int8), ("d_fieldmask", ctypes.c_uint16),
        ("d_id", ctypes.c_uint32),
        ("d_blk_hardlimit", ctypes.c_uint64), ("d_blk_softlimit", ctypes.c_uint64),
        ("d_ino_hardlimit", ctypes.c_uint64), ("d_ino_softlimit", ctypes.c_uint64),
        ("d_bcount", ctypes.c_uint64), ("d_icount", ctypes.c_uint64),
        ("d_itimer", ctypes.c_int32), ("d_btimer", ctypes.c_int32),
        ("d_iwarns", ctypes.c_uint16), ("d_bwarns", ctypes.c_uint16),
        ("d_itimer_hi", ctypes.c_int8), ("d_btimer_hi", ctypes.c_int8),
        ("d_rtbtimer_hi", ctypes.c_int8), ("d_padding2", ctypes.c_int8),
        ("d_rtb_hardlimit", ctypes.c_uint64), ("d_rtb_softlimit", ctypes.c_uint64),
        ("d_rtbcount", ctypes.c_uint64), ("d_rtbtimer", ctypes.c_int32),
        ("d_rtbwarns", ctypes.c_uint16), ("d_padding3", ctypes.c_int16), ("d_padding4", ctypes.c_char * 8),
    ]


_libc = ctypes.CDLL(None, use_errno=True)


def _quotactl(fd: int, cmd: int, project: int, quota: FsDiskQuota) -> None:
    command = (cmd << 8) | PRJQUOTA
    if _libc.syscall(SYS_QUOTACTL_FD, fd, command, project, ctypes.byref(quota)) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def assign(folder: str, project: int) -> None:
    """Marks the folder as project `project`, inherited by everything created inside it later."""
    fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        flags, extsize, nextents, _, cowextsize = FSXATTR.unpack(fcntl.ioctl(fd, FS_IOC_FSGETXATTR, bytes(FSXATTR.size)))
        fcntl.ioctl(fd, FS_IOC_FSSETXATTR,
                    FSXATTR.pack(flags | FS_XFLAG_PROJINHERIT, extsize, nextents, project, cowextsize))
    finally:
        os.close(fd)


def set_limit(folder: str, project: int, limit_bytes: int) -> None:
    """The hard limit of the project's blocks, rounded up to the 512-byte unit XFS counts in."""
    quota = FsDiskQuota(d_version=FS_DQUOT_VERSION, d_flags=FS_PROJ_QUOTA, d_fieldmask=FS_DQ_BHARD,
                        d_id=project, d_blk_hardlimit=-(-limit_bytes // BASIC_BLOCK))
    fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        _quotactl(fd, Q_XSETQLIM, project, quota)
    finally:
        os.close(fd)


def usage(folder: str, project: int) -> dict:
    """What XFS counts for the project: bytes used and the hard limit (0 when there is none)."""
    quota = FsDiskQuota()
    fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        _quotactl(fd, Q_XGETQUOTA, project, quota)
    finally:
        os.close(fd)
    return {"used": quota.d_bcount * BASIC_BLOCK, "limit": quota.d_blk_hardlimit * BASIC_BLOCK}
