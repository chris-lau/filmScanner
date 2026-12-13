use crate::types::OutputColorSpace;

/// 3x3 matrix multiply for RGB triples.
#[inline]
pub fn mat3_mul(m: &[[f32; 3]; 3], v: [f32; 3]) -> [f32; 3] {
    [
        m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
        m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
        m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2],
    ]
}

/// Working Linear sRGB (D65) -> Display P3 Linear (D65).
const LINEAR_SRGB_TO_P3: [[f32; 3]; 3] = [
    [0.8224621, 0.1775380, 0.0000000],
    [0.0331942, 0.9668058, 0.0000000],
    [0.0170826, 0.0723974, 0.9105200],
];

/// Working Linear sRGB (D65) -> Adobe RGB (1998) Linear (D65).
const LINEAR_SRGB_TO_ADOBE_RGB: [[f32; 3]; 3] = [
    [0.7151522, 0.2848478, 0.0000000],
    [0.0000000, 1.0000000, 0.0000000],
    [0.0000000, 0.0411663, 0.9588337],
];

/// Standard sRGB / Display P3 opto-electronic transfer function (linear -> encoded).
#[inline]
pub fn encode_srgb_trc(c: f32) -> f32 {
    let x = c.clamp(0.0, 1.0);
    if x <= 0.0031308 {
        12.92 * x
    } else {
        1.055 * x.powf(1.0 / 2.4) - 0.055
    }
}

/// Adobe RGB (1998) gamma 2.19921875 transfer function (linear -> encoded).
#[inline]
pub fn encode_adobe_rgb_trc(c: f32) -> f32 {
    let x = c.clamp(0.0, 1.0);
    x.powf(1.0 / 2.19921875)
}

/// Convert a working linear RGB pixel into the target output color space (encoded 0.0..=1.0).
#[inline]
pub fn encode_to_output_space(linear_rgb: [f32; 3], space: OutputColorSpace) -> [f32; 3] {
    match space {
        OutputColorSpace::SRGB => [
            encode_srgb_trc(linear_rgb[0]),
            encode_srgb_trc(linear_rgb[1]),
            encode_srgb_trc(linear_rgb[2]),
        ],
        OutputColorSpace::DisplayP3 => {
            let p3 = mat3_mul(&LINEAR_SRGB_TO_P3, linear_rgb);
            [
                encode_srgb_trc(p3[0]),
                encode_srgb_trc(p3[1]),
                encode_srgb_trc(p3[2]),
            ]
        }
        OutputColorSpace::AdobeRGB => {
            let adobe = mat3_mul(&LINEAR_SRGB_TO_ADOBE_RGB, linear_rgb);
            [
                encode_adobe_rgb_trc(adobe[0]),
                encode_adobe_rgb_trc(adobe[1]),
                encode_adobe_rgb_trc(adobe[2]),
            ]
        }
    }
}

/// Build a valid ICC v2.1 RGB matrix-shaper profile for embedding in TIFF tag 34675.
pub fn build_icc_profile(space: OutputColorSpace) -> Vec<u8> {
    // D50-adapted Bradford XYZ primaries for each standard space.
    let (desc, r_xyz, g_xyz, b_xyz, trc_tag) = match space {
        OutputColorSpace::SRGB => (
            "sRGB IEC61966-2.1",
            [0.4360747_f64, 0.2225045, 0.0139322],
            [0.3850649_f64, 0.7168786, 0.0971045],
            [0.1430804_f64, 0.0606169, 0.7141733],
            build_srgb_curv_tag(),
        ),
        OutputColorSpace::DisplayP3 => (
            "Display P3",
            [0.5151215_f64, 0.2411957, -0.0010529],
            [0.2919769_f64, 0.6922455, 0.0418854],
            [0.1571045_f64, 0.0665741, 0.7840729],
            build_srgb_curv_tag(),
        ),
        OutputColorSpace::AdobeRGB => (
            "Adobe RGB (1998)",
            [0.6097559_f64, 0.3111243, 0.0194811],
            [0.2052401_f64, 0.6256560, 0.0608902],
            [0.1492240_f64, 0.0632197, 0.7448387],
            build_gamma_curv_tag(2.19921875),
        ),
    };

    let wtpt = build_xyz_tag([0.9642, 1.0000, 0.8249]);
    let rxyz = build_xyz_tag(r_xyz);
    let gxyz = build_xyz_tag(g_xyz);
    let bxyz = build_xyz_tag(b_xyz);
    let desc_tag = build_desc_tag(desc);
    let cprt_tag = build_text_tag("FilmScanner Engine");

    // Tag table: 9 tags (rTRC/gTRC/bTRC share the same TRC payload).
    let tags: [([u8; 4], &[u8]); 9] = [
        (*b"desc", &desc_tag),
        (*b"cprt", &cprt_tag),
        (*b"wtpt", &wtpt),
        (*b"rXYZ", &rxyz),
        (*b"gXYZ", &gxyz),
        (*b"bXYZ", &bxyz),
        (*b"rTRC", &trc_tag),
        (*b"gTRC", &trc_tag),
        (*b"bTRC", &trc_tag),
    ];

    let tag_count = tags.len() as u32;
    let header_size = 128usize;
    let table_size = 4 + tags.len() * 12;
    let mut data_offset = header_size + table_size;

    let mut offsets = Vec::with_capacity(tags.len());
    let mut payload = Vec::new();
    let mut trc_offset: Option<u32> = None;

    for (sig, bytes) in &tags {
        if *sig == *b"gTRC" || *sig == *b"bTRC" {
            offsets.push((trc_offset.unwrap(), bytes.len() as u32));
            continue;
        }
        let off = data_offset as u32;
        if *sig == *b"rTRC" {
            trc_offset = Some(off);
        }
        offsets.push((off, bytes.len() as u32));
        payload.extend_from_slice(bytes);
        while payload.len() % 4 != 0 {
            payload.push(0);
        }
        data_offset = header_size + table_size + payload.len();
    }

    let total_size = (header_size + table_size + payload.len()) as u32;
    let mut out = vec![0u8; header_size];

    // Profile size
    out[0..4].copy_from_slice(&total_size.to_be_bytes());
    // Preferred CMM
    out[4..8].copy_from_slice(b"appl");
    // Profile version 2.1.0
    out[8..12].copy_from_slice(&[0x02, 0x10, 0x00, 0x00]);
    // Device class: mntr (Display)
    out[12..16].copy_from_slice(b"mntr");
    // Color space: RGB
    out[16..20].copy_from_slice(b"RGB ");
    // PCS: XYZ
    out[20..24].copy_from_slice(b"XYZ ");
    // Signature 'acsp'
    out[36..40].copy_from_slice(b"acsp");
    // Platform 'APPL'
    out[40..44].copy_from_slice(b"APPL");
    // PCS illuminant D50 (s15Fixed16)
    out[68..72].copy_from_slice(&s15_fixed16(0.9642).to_be_bytes());
    out[72..76].copy_from_slice(&s15_fixed16(1.0000).to_be_bytes());
    out[76..80].copy_from_slice(&s15_fixed16(0.8249).to_be_bytes());

    // Tag table
    out.extend_from_slice(&tag_count.to_be_bytes());
    for ((sig, _), (off, len)) in tags.iter().zip(offsets.iter()) {
        out.extend_from_slice(sig);
        out.extend_from_slice(&off.to_be_bytes());
        out.extend_from_slice(&len.to_be_bytes());
    }
    out.extend_from_slice(&payload);
    out
}

fn s15_fixed16(v: f64) -> i32 {
    (v * 65536.0).round() as i32
}

fn build_xyz_tag(xyz: [f64; 3]) -> Vec<u8> {
    let mut v = Vec::with_capacity(20);
    v.extend_from_slice(b"XYZ ");
    v.extend_from_slice(&0u32.to_be_bytes());
    for c in xyz {
        v.extend_from_slice(&s15_fixed16(c).to_be_bytes());
    }
    v
}

fn build_gamma_curv_tag(gamma: f64) -> Vec<u8> {
    let mut v = Vec::with_capacity(14);
    v.extend_from_slice(b"curv");
    v.extend_from_slice(&0u32.to_be_bytes());
    v.extend_from_slice(&1u32.to_be_bytes());
    let u8_fixed8 = (gamma * 256.0).round() as u16;
    v.extend_from_slice(&u8_fixed8.to_be_bytes());
    v
}

fn build_srgb_curv_tag() -> Vec<u8> {
    let count: u32 = 1024;
    let mut v = Vec::with_capacity(12 + (count as usize) * 2);
    v.extend_from_slice(b"curv");
    v.extend_from_slice(&0u32.to_be_bytes());
    v.extend_from_slice(&count.to_be_bytes());
    for i in 0..count {
        let x = i as f64 / (count - 1) as f64;
        // ICC TRC maps encoded -> linear
        let linear = if x <= 0.04045 {
            x / 12.92
        } else {
            ((x + 0.055) / 1.055).powf(2.4)
        };
        let val = (linear.clamp(0.0, 1.0) * 65535.0).round() as u16;
        v.extend_from_slice(&val.to_be_bytes());
    }
    v
}

fn build_desc_tag(name: &str) -> Vec<u8> {
    let ascii_len = (name.len() + 1) as u32;
    let mut v = Vec::new();
    v.extend_from_slice(b"desc");
    v.extend_from_slice(&0u32.to_be_bytes());
    v.extend_from_slice(&ascii_len.to_be_bytes());
    v.extend_from_slice(name.as_bytes());
    v.push(0);
    // Unicode language code + count (0)
    v.extend_from_slice(&0u32.to_be_bytes());
    v.extend_from_slice(&0u32.to_be_bytes());
    // ScriptCode code (2) + count (1) + 67-byte Mac string
    v.extend_from_slice(&[0u8; 70]);
    v
}

fn build_text_tag(text: &str) -> Vec<u8> {
    let mut v = Vec::with_capacity(8 + text.len() + 1);
    v.extend_from_slice(b"text");
    v.extend_from_slice(&0u32.to_be_bytes());
    v.extend_from_slice(text.as_bytes());
    v.push(0);
    v
}
