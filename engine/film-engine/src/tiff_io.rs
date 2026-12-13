use std::fs::File;
use std::io::Write;
use std::path::Path;

use crate::color::build_icc_profile;
use crate::types::{EngineError, OutputImage16, RawImage, TiffCompression};

/// Writes a 16-bit RGB TIFF (little-endian) with embedded ICC profile (tag 34675),
/// DPI resolution tags, and either Uncompressed (1) or LZW (5) compression.
pub fn write_tiff_16bit(
    path: impl AsRef<Path>,
    img: &OutputImage16,
    compression: TiffCompression,
) -> Result<(), EngineError> {
    let bytes = encode_tiff_16bit(img, compression)?;
    let mut file = File::create(path.as_ref())
        .map_err(|e| EngineError::Io(format!("Failed to create TIFF: {}", e)))?;
    file.write_all(&bytes)
        .map_err(|e| EngineError::Io(format!("Failed to write TIFF: {}", e)))?;
    Ok(())
}

/// Writes an archival 16-bit linear raw RGB TIFF (no ICC profile baked in) with exact DPI tags.
pub fn write_raw_tiff_16bit(
    path: impl AsRef<Path>,
    img: &RawImage,
    compression: TiffCompression,
) -> Result<(), EngineError> {
    if let Some(parent) = path.as_ref().parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)
                .map_err(|e| EngineError::Io(format!("Failed to create raw TIFF dir: {}", e)))?;
        }
    }
    let bytes = encode_raw_tiff_16bit(img, compression)?;
    let mut file = File::create(path.as_ref())
        .map_err(|e| EngineError::Io(format!("Failed to create raw TIFF: {}", e)))?;
    file.write_all(&bytes)
        .map_err(|e| EngineError::Io(format!("Failed to write raw TIFF: {}", e)))?;
    Ok(())
}

/// Encodes a 16-bit RGB TIFF with embedded ICC profile into an in-memory byte vector.
pub fn encode_tiff_16bit(
    img: &OutputImage16,
    compression: TiffCompression,
) -> Result<Vec<u8>, EngineError> {
    let icc = build_icc_profile(img.color_space);
    encode_rgb16_tiff(
        img.width,
        img.height,
        img.dpi,
        &img.pixels,
        Some(&icc),
        compression,
    )
}

/// Encodes a 16-bit linear raw RGB TIFF (without an ICC profile) into an in-memory byte vector.
pub fn encode_raw_tiff_16bit(
    img: &RawImage,
    compression: TiffCompression,
) -> Result<Vec<u8>, EngineError> {
    encode_rgb16_tiff(
        img.width,
        img.height,
        img.dpi,
        &img.pixels,
        None,
        compression,
    )
}

fn encode_rgb16_tiff(
    width: u32,
    height: u32,
    dpi: f64,
    pixels: &[u16],
    icc: Option<&[u8]>,
    compression: TiffCompression,
) -> Result<Vec<u8>, EngineError> {
    let expected = (width as usize) * (height as usize) * 3;
    if pixels.len() != expected {
        return Err(EngineError::InvalidInput(
            "16-bit RGB pixel buffer length mismatch".into(),
        ));
    }

    let software = b"FilmScanner Engine 0.1\0";

    // Convert u16 samples to little-endian raw bytes
    let mut raw_bytes = Vec::with_capacity(pixels.len() * 2);
    for &sample in pixels {
        raw_bytes.extend_from_slice(&sample.to_le_bytes());
    }

    // Split into strips of ~64 rows for fast LZW compression and standard TIFF compatibility
    let rows_per_strip: u32 = 64.min(height.max(1));
    let row_bytes = (width as usize) * 3 * 2;
    let mut strips: Vec<Vec<u8>> = Vec::new();
    let mut y = 0usize;
    while y < height as usize {
        let rows = (rows_per_strip as usize).min((height as usize) - y);
        let slice = &raw_bytes[y * row_bytes..(y + rows) * row_bytes];
        let encoded = match compression {
            TiffCompression::None => slice.to_vec(),
            TiffCompression::Lzw => lzw_compress_tiff(slice),
        };
        strips.push(encoded);
        y += rows;
    }

    let strip_count = strips.len() as u32;

    // Header (8 bytes)
    let icc_len = icc.map_or(0, |b| b.len());
    let mut buf: Vec<u8> = Vec::with_capacity(raw_bytes.len() + icc_len + 4096);
    buf.extend_from_slice(b"II"); // Little-endian
    buf.extend_from_slice(&42u16.to_le_bytes()); // TIFF magic
    let ifd_offset_pos = buf.len();
    buf.extend_from_slice(&0u32.to_le_bytes()); // Placeholder for IFD0 offset

    // Write strip payloads first and record offsets + byte counts
    let mut strip_offsets = Vec::with_capacity(strips.len());
    let mut strip_byte_counts = Vec::with_capacity(strips.len());
    for strip in &strips {
        strip_offsets.push(buf.len() as u32);
        strip_byte_counts.push(strip.len() as u32);
        buf.extend_from_slice(strip);
    }
    pad_even(&mut buf);

    // Auxiliary tag payloads
    let bits_per_sample_off = buf.len() as u32;
    buf.extend_from_slice(&16u16.to_le_bytes());
    buf.extend_from_slice(&16u16.to_le_bytes());
    buf.extend_from_slice(&16u16.to_le_bytes());
    pad_even(&mut buf);

    let dpi_num = (dpi.max(1.0) * 100.0).round() as u32;
    let dpi_den = 100u32;
    let xres_off = buf.len() as u32;
    buf.extend_from_slice(&dpi_num.to_le_bytes());
    buf.extend_from_slice(&dpi_den.to_le_bytes());
    let yres_off = buf.len() as u32;
    buf.extend_from_slice(&dpi_num.to_le_bytes());
    buf.extend_from_slice(&dpi_den.to_le_bytes());

    let strip_offsets_off = if strip_count > 1 {
        let off = buf.len() as u32;
        for &o in &strip_offsets {
            buf.extend_from_slice(&o.to_le_bytes());
        }
        off
    } else {
        strip_offsets[0]
    };

    let strip_counts_off = if strip_count > 1 {
        let off = buf.len() as u32;
        for &c in &strip_byte_counts {
            buf.extend_from_slice(&c.to_le_bytes());
        }
        off
    } else {
        strip_byte_counts[0]
    };

    let software_off = buf.len() as u32;
    buf.extend_from_slice(software);
    pad_even(&mut buf);

    let icc_off = icc.map(|icc_bytes| {
        let off = buf.len() as u32;
        buf.extend_from_slice(icc_bytes);
        pad_even(&mut buf);
        off
    });

    // Patch IFD0 offset in header
    let ifd_offset = buf.len() as u32;
    buf[ifd_offset_pos..ifd_offset_pos + 4].copy_from_slice(&ifd_offset.to_le_bytes());

    let comp_val: u32 = match compression {
        TiffCompression::None => 1,
        TiffCompression::Lzw => 5,
    };

    // IFD entries MUST be sorted by ascending tag ID per TIFF 6.0 spec.
    // (tag, type, count, value_or_offset)
    // Types: 2=ASCII, 3=SHORT, 4=LONG, 5=RATIONAL, 7=UNDEFINED
    let mut entries: Vec<(u16, u16, u32, u32)> = vec![
        (256, 4, 1, width),                           // ImageWidth
        (257, 4, 1, height),                          // ImageLength
        (258, 3, 3, bits_per_sample_off),             // BitsPerSample = [16,16,16]
        (259, 3, 1, comp_val),                        // Compression (1=None, 5=LZW)
        (262, 3, 1, 2),                               // PhotometricInterpretation = RGB
        (273, 4, strip_count, strip_offsets_off),     // StripOffsets
        (277, 3, 1, 3),                               // SamplesPerPixel = 3
        (278, 4, 1, rows_per_strip),                  // RowsPerStrip
        (279, 4, strip_count, strip_counts_off),      // StripByteCounts
        (282, 5, 1, xres_off),                        // XResolution
        (283, 5, 1, yres_off),                        // YResolution
        (296, 3, 1, 2),                               // ResolutionUnit = Inch
        (305, 2, software.len() as u32, software_off),// Software
    ];
    if let (Some(icc_bytes), Some(off)) = (icc, icc_off) {
        entries.push((34675, 7, icc_bytes.len() as u32, off)); // ICCProfile
    }

    buf.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    for (tag, ty, count, val) in entries {
        buf.extend_from_slice(&tag.to_le_bytes());
        buf.extend_from_slice(&ty.to_le_bytes());
        buf.extend_from_slice(&count.to_le_bytes());
        buf.extend_from_slice(&val.to_le_bytes());
    }
    buf.extend_from_slice(&0u32.to_le_bytes()); // Next IFD = 0

    Ok(buf)
}

/// Minimal 16-bit RGB TIFF reader (supports Uncompressed & LZW, LE & BE) for loading linear TIFFs
/// and round-trip verification in tests. Also returns embedded ICC profile bytes if present.
pub fn decode_tiff_16bit(data: &[u8]) -> Result<(RawImage, Option<Vec<u8>>), EngineError> {
    if data.len() < 8 {
        return Err(EngineError::TiffDecode("File too short".into()));
    }
    let le = match &data[0..2] {
        b"II" => true,
        b"MM" => false,
        _ => return Err(EngineError::TiffDecode("Invalid TIFF byte order".into())),
    };
    let read_u16 = |off: usize| -> Result<u16, EngineError> {
        if off + 2 > data.len() {
            return Err(EngineError::TiffDecode("Unexpected EOF reading u16".into()));
        }
        let b = [data[off], data[off + 1]];
        Ok(if le { u16::from_le_bytes(b) } else { u16::from_be_bytes(b) })
    };
    let read_u32 = |off: usize| -> Result<u32, EngineError> {
        if off + 4 > data.len() {
            return Err(EngineError::TiffDecode("Unexpected EOF reading u32".into()));
        }
        let b = [data[off], data[off + 1], data[off + 2], data[off + 3]];
        Ok(if le { u32::from_le_bytes(b) } else { u32::from_be_bytes(b) })
    };

    if read_u16(2)? != 42 {
        return Err(EngineError::TiffDecode("Invalid TIFF magic".into()));
    }
    let ifd_off = read_u32(4)? as usize;
    let count = read_u16(ifd_off)? as usize;

    let mut width = 0u32;
    let mut height = 0u32;
    let mut compression = 1u16;
    let mut spp = 3u16;
    let mut dpi = 3200.0f64;
    let mut strip_offsets: Vec<u32> = Vec::new();
    let mut strip_counts: Vec<u32> = Vec::new();
    let mut icc_profile: Option<Vec<u8>> = None;

    for i in 0..count {
        let entry_off = ifd_off + 2 + i * 12;
        let tag = read_u16(entry_off)?;
        let ty = read_u16(entry_off + 2)?;
        let cnt = read_u32(entry_off + 4)? as usize;
        let val_off = entry_off + 8;

        let read_single_u32 = || -> Result<u32, EngineError> {
            match ty {
                3 => Ok(read_u16(val_off)? as u32),
                4 => read_u32(val_off),
                _ => read_u32(val_off),
            }
        };

        let read_u32_vec = || -> Result<Vec<u32>, EngineError> {
            if cnt == 1 {
                return Ok(vec![read_single_u32()?]);
            }
            let ptr = read_u32(val_off)? as usize;
            let mut out = Vec::with_capacity(cnt);
            for k in 0..cnt {
                if ty == 3 {
                    out.push(read_u16(ptr + k * 2)? as u32);
                } else {
                    out.push(read_u32(ptr + k * 4)?);
                }
            }
            Ok(out)
        };

        match tag {
            256 => width = read_single_u32()?,
            257 => height = read_single_u32()?,
            259 => compression = read_single_u32()? as u16,
            273 => strip_offsets = read_u32_vec()?,
            277 => spp = read_single_u32()? as u16,
            279 => strip_counts = read_u32_vec()?,
            282 => {
                let ptr = read_u32(val_off)? as usize;
                let num = read_u32(ptr)? as f64;
                let den = read_u32(ptr + 4)? as f64;
                if den > 0.0 {
                    dpi = num / den;
                }
            }
            34675 => {
                let ptr = read_u32(val_off)? as usize;
                if ptr + cnt <= data.len() {
                    icc_profile = Some(data[ptr..ptr + cnt].to_vec());
                }
            }
            _ => {}
        }
    }

    if spp != 3 {
        return Err(EngineError::TiffDecode(format!(
            "Expected 3 samples per pixel (RGB), got {}",
            spp
        )));
    }
    if strip_offsets.len() != strip_counts.len() || strip_offsets.is_empty() {
        return Err(EngineError::TiffDecode("Invalid strip table".into()));
    }

    let mut raw_bytes = Vec::with_capacity((width as usize) * (height as usize) * 6);
    for (&off, &len) in strip_offsets.iter().zip(strip_counts.iter()) {
        let start = off as usize;
        let end = start + (len as usize);
        if end > data.len() {
            return Err(EngineError::TiffDecode("Strip out of bounds".into()));
        }
        let strip = &data[start..end];
        match compression {
            1 => raw_bytes.extend_from_slice(strip),
            5 => raw_bytes.extend_from_slice(&lzw_decompress_tiff(strip)?),
            other => {
                return Err(EngineError::TiffDecode(format!(
                    "Unsupported TIFF compression {}",
                    other
                )))
            }
        }
    }

    let expected_samples = (width as usize) * (height as usize) * 3;
    if raw_bytes.len() < expected_samples * 2 {
        return Err(EngineError::TiffDecode("Decoded pixel data truncated".into()));
    }
    let mut pixels = Vec::with_capacity(expected_samples);
    for chunk in raw_bytes[..expected_samples * 2].chunks_exact(2) {
        let b = [chunk[0], chunk[1]];
        pixels.push(if le { u16::from_le_bytes(b) } else { u16::from_be_bytes(b) });
    }

    let img = RawImage::new(width, height, dpi, pixels, "TIFF File")?;
    Ok((img, icc_profile))
}

fn pad_even(buf: &mut Vec<u8>) {
    if buf.len() % 2 != 0 {
        buf.push(0);
    }
}

/// TIFF 6.0 MSB-first variable-width LZW compressor (early-change).
fn lzw_compress_tiff(input: &[u8]) -> Vec<u8> {
    const CLEAR: u16 = 256;
    const EOI: u16 = 257;

    let mut out = Vec::with_capacity(input.len() / 2 + 16);
    let mut bit_buf: u64 = 0;
    let mut bit_cnt: u32 = 0;

    let mut emit = |code: u16, width: u32, out: &mut Vec<u8>| {
        bit_buf = (bit_buf << width) | (code as u64);
        bit_cnt += width;
        while bit_cnt >= 8 {
            bit_cnt -= 8;
            out.push(((bit_buf >> bit_cnt) & 0xFF) as u8);
        }
    };

    // Simple trie/hash table: (prefix_code, byte) -> next_code
    let mut table: std::collections::HashMap<(u16, u8), u16> =
        std::collections::HashMap::with_capacity(4096);
    let mut next_code: u16 = 258;
    let mut code_width: u32 = 9;

    emit(CLEAR, code_width, &mut out);

    if let Some(&first) = input.first() {
        let mut prefix = first as u16;
        for &b in &input[1..] {
            if let Some(&existing) = table.get(&(prefix, b)) {
                prefix = existing;
            } else {
                emit(prefix, code_width, &mut out);
                if next_code < 4095 {
                    table.insert((prefix, b), next_code);
                    next_code += 1;
                    // Encoder is 1 entry ahead of decoder, so bump after emitting when next_code == 2^width
                    if next_code == (1u16 << code_width) && code_width < 12 {
                        code_width += 1;
                    }
                } else {
                    emit(CLEAR, code_width, &mut out);
                    table.clear();
                    next_code = 258;
                    code_width = 9;
                }
                prefix = b as u16;
            }
        }
        emit(prefix, code_width, &mut out);
    }

    emit(EOI, code_width, &mut out);
    if bit_cnt > 0 {
        out.push(((bit_buf << (8 - bit_cnt)) & 0xFF) as u8);
    }
    out
}

/// TIFF 6.0 MSB-first variable-width LZW decompressor (early-change).
fn lzw_decompress_tiff(input: &[u8]) -> Result<Vec<u8>, EngineError> {
    const CLEAR: u16 = 256;
    const EOI: u16 = 257;

    let mut out = Vec::with_capacity(input.len() * 2);
    let mut table: Vec<Vec<u8>> = (0..=255u8).map(|b| vec![b]).collect();
    table.push(Vec::new()); // 256 CLEAR
    table.push(Vec::new()); // 257 EOI

    let mut bit_pos: usize = 0;
    let read_code = |bit_pos: &mut usize, width: usize| -> Option<u16> {
        if *bit_pos + width > input.len() * 8 {
            return None;
        }
        let mut val: u32 = 0;
        for _ in 0..width {
            let byte_idx = *bit_pos / 8;
            let bit_idx = 7 - (*bit_pos % 8);
            val = (val << 1) | (((input[byte_idx] >> bit_idx) & 1) as u32);
            *bit_pos += 1;
        }
        Some(val as u16)
    };

    let mut code_width = 9usize;
    let mut prev: Option<Vec<u8>> = None;

    while let Some(code) = read_code(&mut bit_pos, code_width) {
        if code == EOI {
            break;
        }
        if code == CLEAR {
            table.truncate(258);
            code_width = 9;
            prev = None;
            continue;
        }
        let entry = if (code as usize) < table.len() {
            table[code as usize].clone()
        } else if (code as usize) == table.len() {
            let mut p = prev
                .clone()
                .ok_or_else(|| EngineError::TiffDecode("Corrupt LZW stream".into()))?;
            p.push(p[0]);
            p
        } else {
            return Err(EngineError::TiffDecode(format!(
                "Invalid LZW code {}",
                code
            )));
        };

        out.extend_from_slice(&entry);
        if let Some(mut p) = prev {
            p.push(entry[0]);
            if table.len() < 4096 {
                table.push(p);
                if table.len() == (1usize << code_width) - 1 && code_width < 12 {
                    code_width += 1;
                }
            }
        }
        prev = Some(entry);
    }

    Ok(out)
}
