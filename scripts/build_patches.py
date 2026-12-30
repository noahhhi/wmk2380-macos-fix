#!/usr/bin/env python3
"""Build patched 600-nit P3 EDID and vcgt-calibrated SDR ICC profile for WMK2380 (LG 23.8" 4K DCI-P3)."""

from __future__ import annotations

import argparse
import ctypes
from ctypes import POINTER, byref, c_bool, c_char_p, c_size_t, c_uint8, c_uint32, c_void_p
import hashlib
import math
import pathlib
import struct


def realtek_osd_to_gain(osd_val: int) -> float:
    """Convert Realtek RTD2014 SDK 0..100 OSD RGB gain (center 50 -> 0x80) to hardware D-Domain CTS multiplier."""
    if not (0 <= osd_val <= 100):
        raise ValueError(f"OSD value must be in 0..100, got {osd_val}")
    if osd_val == 50:
        return 1.0
    if osd_val < 50:
        temp = (osd_val * 128 * 10) // 50
        if (temp % 10) > 5:
            temp += 10
        raw = temp // 10
    else:
        temp = ((osd_val - 50) * (255 - 128) * 10) // 50
        if (temp % 10) > 5:
            temp += 10
        raw = 128 + (temp // 10)
    return raw / 128.0


def encode_edid_chromaticity(
    rx: float, ry: float, gx: float, gy: float, bx: float, by: float, wx: float, wy: float
) -> bytes:
    vals = [int(round(c * 1024)) for c in (rx, ry, gx, gy, bx, by, wx, wy)]
    rg_lsb = ((vals[0] & 3) << 6) | ((vals[1] & 3) << 4) | ((vals[2] & 3) << 2) | (vals[3] & 3)
    bw_lsb = ((vals[4] & 3) << 6) | ((vals[5] & 3) << 4) | ((vals[6] & 3) << 2) | (vals[7] & 3)
    msbs = [v >> 2 for v in vals]
    return bytes([rg_lsb, bw_lsb, *msbs])


def fix_edid_checksums(edid: bytearray) -> bytes:
    if len(edid) != 256:
        raise ValueError(f"Expected 256-byte EDID, got {len(edid)}")
    edid[127] = (256 - (sum(edid[:127]) % 256)) % 256
    edid[255] = (256 - (sum(edid[128:255]) % 256)) % 256
    assert sum(edid[:128]) % 256 == 0
    assert sum(edid[128:]) % 256 == 0
    return bytes(edid)


def nits_to_cta861_cv(nits: float) -> int:
    return max(1, min(255, int(round(32.0 * math.log2(nits / 50.0)))))


def patch_edid(factory_edid: bytes, target_nits: float = 600.0) -> bytes:
    edid = bytearray(factory_edid)
    # LG LM238WR2-SPE1 / LM238WR4 DCI-P3 typical primaries
    edid[0x19:0x23] = encode_edid_chromaticity(
        0.6810, 0.3120,
        0.2640, 0.6890,
        0.1520, 0.0510,
        0.3127, 0.3290,
    )
    needle = bytes.fromhex("E305C000E6060501626200")
    idx = edid.find(needle)
    if idx < 0:
        raise RuntimeError("Could not find expected CTA-861 Colorimetry + HDR Static Metadata block in factory EDID")
    cv = nits_to_cta861_cv(target_nits)
    # Enable DCI-P3 bit (0x80) alongside BT.2020 (0xC0) and update peak / max-FALL luminance code (CV=115 -> 603.7 nits)
    edid[idx : idx + len(needle)] = bytes([0xE3, 0x05, 0xC0, 0x80, 0xE6, 0x06, 0x05, 0x01, cv, cv, 0x00])
    return fix_edid_checksums(edid)


def make_desc_v2(text: str) -> bytes:
    ascii_bytes = text.encode("ascii") + b"\x00"
    utf16_units = text.encode("utf-16-be") + b"\x00\x00"
    return (
        struct.pack(">4sII", b"desc", 0, len(ascii_bytes))
        + ascii_bytes
        + struct.pack(">II", 0, len(utf16_units) // 2)
        + utf16_units
        + struct.pack(">HB67s", 0, 0, b"\x00" * 67)
    )



def make_apple_mmod(vendor: int = 0x5DAB, model: int = 0x2380, serial: int = 0x01010101, mfg_date: int = 0xDC954980) -> bytes:
    """40-byte Apple 'mmod' tag so macOS lists the profile under Recommended for WMK2380."""
    return struct.pack(">4sIIIII16s", b"mmod", 0, vendor, model, serial, mfg_date, b"\x00" * 16)

def make_vcgt_formula(r_gain: float, g_gain: float, b_gain: float) -> bytes:
    def s15f16(v: float) -> int:
        return int(round(v * 65536.0))

    return struct.pack(
        ">4sII9i",
        b"vcgt", 0, 1,
        s15f16(1.0), 0, s15f16(r_gain),
        s15f16(1.0), 0, s15f16(g_gain),
        s15f16(1.0), 0, s15f16(b_gain),
    )


def rebuild_icc(base_icc: bytes, replacements: dict[bytes, bytes]) -> bytes:
    header = bytearray(base_icc[:128])
    tag_count = struct.unpack(">I", base_icc[128:132])[0]
    tags: list[tuple[bytes, bytes]] = []
    done = set()
    for i in range(tag_count):
        sig, off, sz = struct.unpack(">4sII", base_icc[132 + i * 12 : 144 + i * 12])
        if sig in replacements:
            tags.append((sig, replacements[sig]))
            done.add(sig)
        else:
            tags.append((sig, base_icc[off : off + sz]))
    for sig, payload in replacements.items():
        if sig not in done:
            tags.append((sig, payload))

    cur_off = 128 + 4 + 12 * len(tags)
    entries, blobs = [], []
    seen: dict[bytes, tuple[int, int]] = {}
    for sig, payload in tags:
        if payload in seen:
            toff, tsz = seen[payload]
        else:
            toff, tsz = cur_off, len(payload)
            pad = (4 - (tsz % 4)) % 4
            blobs.append(payload + b"\x00" * pad)
            seen[payload] = (toff, tsz)
            cur_off += tsz + pad
        entries.append(struct.pack(">4sII", sig, toff, tsz))

    header[0:4] = struct.pack(">I", cur_off)
    header[84:100] = b"\x00" * 16
    prof = bytearray(header + struct.pack(">I", len(tags)) + b"".join(entries) + b"".join(blobs))
    for_md5 = bytearray(prof)
    for_md5[44:48] = b"\x00" * 4
    for_md5[64:68] = b"\x00" * 4
    for_md5[84:100] = b"\x00" * 16
    prof[84:100] = hashlib.md5(for_md5).digest()
    return bytes(prof)


def verify_icc_macos(icc_bytes: bytes) -> None:
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    cs = ctypes.CDLL("/System/Library/Frameworks/ColorSync.framework/ColorSync")
    cf.CFDataCreate.argtypes = [c_void_p, c_char_p, c_size_t]
    cf.CFDataCreate.restype = c_void_p
    cf.CFRelease.argtypes = [c_void_p]
    cf.CFRelease.restype = None
    cs.ColorSyncProfileCreate.argtypes = [c_void_p, POINTER(c_void_p)]
    cs.ColorSyncProfileCreate.restype = c_void_p
    cs.ColorSyncProfileVerify.argtypes = [c_void_p, POINTER(c_void_p), POINTER(c_void_p)]
    cs.ColorSyncProfileVerify.restype = c_bool

    cfd = cf.CFDataCreate(None, icc_bytes, len(icc_bytes))
    cerr = c_void_p()
    prof = cs.ColorSyncProfileCreate(cfd, byref(cerr))
    try:
        if not prof:
            raise RuntimeError("ColorSyncProfileCreate failed")
        verr, vwarn = c_void_p(), c_void_p()
        ok = cs.ColorSyncProfileVerify(prof, byref(verr), byref(vwarn))
        if not ok or verr.value or vwarn.value:
            raise RuntimeError(f"ColorSyncProfileVerify failed (ok={ok}, err={verr.value}, warn={vwarn.value})")
    finally:
        if prof:
            cf.CFRelease(prof)
        if cfd:
            cf.CFRelease(cfd)


def main() -> None:
    repo_root = pathlib.Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--rgb", nargs=3, type=int, default=[49, 47, 49], metavar=("R", "G", "B"),
                    help="Realtek OSD RGB gain values (0..100, neutral=50 50 50; default: 49 47 49)")
    ap.add_argument("--nits", type=float, default=600.0, help="Target HDR peak luminance in nits (default: 600)")
    args = ap.parse_args()

    r_osd, g_osd, b_osd = args.rgb
    gains = (realtek_osd_to_gain(r_osd), realtek_osd_to_gain(g_osd), realtek_osd_to_gain(b_osd))

    factory_edid = (repo_root / "edid" / "wmk2380_factory_edid.bin").read_bytes()
    patched_edid = patch_edid(factory_edid, target_nits=args.nits)
    edid_out = repo_root / "edid" / "wmk2380_p3_600nits_bt2020.bin"
    edid_out.write_bytes(patched_edid)

    base_icc = (repo_root / "profiles" / "WMK2380_LGD_P3_Generic_D65_Gamma2.2.icc").read_bytes()
    label = f"RGB {r_osd}-{g_osd}-{b_osd}"
    file_tag = f"RGB{r_osd}-{g_osd}-{b_osd}"
    cal_icc = rebuild_icc(base_icc, {
        b"desc": make_desc_v2(f"WMK2380 LGD P3 D65 Gamma 2.2 ({label})"),
        b"vcgt": make_vcgt_formula(*gains),
        b"mmod": make_apple_mmod(),
    })
    verify_icc_macos(cal_icc)
    icc_out = repo_root / "profiles" / f"WMK2380_LGD_P3_D65_Gamma2.2_{file_tag}.icc"
    icc_out.write_bytes(cal_icc)

    print(f"EDID written: {edid_out} (256 bytes, CV={patched_edid[0xAD]})")
    print(f"ICC written : {icc_out} ({len(cal_icc)} bytes, vcgt gains={gains[0]:.6f}, {gains[1]:.6f}, {gains[2]:.6f})")


if __name__ == "__main__":
    main()
